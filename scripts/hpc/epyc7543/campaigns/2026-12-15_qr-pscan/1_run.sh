#!/usr/bin/env bash
# =============================================================================
# 1_run.sh — QR を p を変えて測る（2026-12-15、qr-pscan）
#
#   目的：計時区間の ③（分解の並列領域）の中の各項目（計算・共有の表・libgomp・DAG の待ち）が、
#         p によってどう変わるかを、同じ機種の中で測る。機種の中では、タスク数・D と タスク数/p・平均の並列度/p が
#         いつも同じ順に並び、p の効果が分けられなかったため（tileQR_data analysis/2026-12-09_item-correlation）。
#         p は CCD（4 コア）の倍数にして、使うコアあたりの L3 をそろえる。
#   土台：2026-12-02_qr-gomp/1_run.sh と 2026-12-14_qr-clock/1_run.sh（同じ plasmatest・同じ確かめ）。
#         trshim・check_trace.py・reduce_perf.py は qr-gomp のものを使う。obshim はこのディレクトリの版（並列領域の時刻を足した）。
#
#   種類（KINDS）  obshim   trshim   perf                                          何が取れるか
#     stamp        stamp    -        -                                              素の時間、①②③の時間（全種類で取る）
#     pass         pass     -        -                                              共有の表の alloc の回数・1 回の時間（rdtsc）
#     tls          tls      -        -                                              共有の表を差し替えたときの時間
#     perf         stamp    -        perf record cpu-clock（-k CLOCK_MONOTONIC）     perf の内訳（libgomp の中も。script を毎回残す）
#     trace        stamp    ○       -                                              タスクの時刻（c(t)・DAG の待ち）
#     clk          stamp    -        perf stat -A -C 0-(p-1)、計時区間だけ           区間の中の CPU ごとのクロック・C0 の割合
#   1点ごとに新しいプロセス。plasmatest は --test=n。round ごとに種類の順番をずらす。
#
#   使い方（plasma-bench の直下で。ブランチ feat/qr-pscan。tmux の中で）:
#     EVSET=msr bash $S/1_run.sh
#   12-15 追記：AOBA・不老・弐でも同じスクリプトを使う（MACHINE=aoba|flow。既定 epyc7543）。ジョブは
#     scripts/hpc/{aoba,flow}/campaigns/2026-12-16_qr-pscan/job.sh。機種ごとに変えるのは THREADS・NB_LIST・EVSET・CLKCTL だけ
#   変数（既定）:
#     KINDS（stamp pass tls perf trace clk） THREADS（4 8 16 32） SIZES（1024 2048 4096） NB_LIST（32 64 96 128 192）
#     ROUNDS（3） IB_DIV（4） EVSET（msr | basic | auto。auto は msr の事象があれば msr） TIMEOUT（900 秒） MAX_OTHER_CPU（100） FORCE（0） TAG（qr-pscan）
#     CLKCTL（fifo | none。none は perf stat が --control を受け付けないとき：clk はプロセス全体を数える（区間だけではない））
#   結果: results/benchmark/<構成名>_gomp_<TAG>_<時刻>/（EPYC 7543 は epyc_s1_smt-off）
#     runs.csv  raw/  shim/（obshim）  perf/（perf：reduce_perf の CSV と script.gz、clk：perf stat と CPU ごとの値）
#     trace/（<tag>.bin.gz・<tag>.json・<tag>_kern.csv・<tag>.check.txt）  meta.txt・run.log・libgomp_*
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QR="$(cd "${HERE}/../2026-12-02_qr-gomp" && pwd)"
export MACHINE=${MACHINE:-epyc7543}
PB="${PLASMA_BENCH:-$PWD}"
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"

KINDS=${KINDS:-"stamp pass tls perf trace clk"}
THREADS=${THREADS:-"4 8 16 32"}
SIZES=${SIZES:-"1024 2048 4096"}
NB_LIST=${NB_LIST:-"32 64 96 128 192"}
ROUNDS=${ROUNDS:-3}
IB_DIV=${IB_DIV:-4}
EVSET=${EVSET:-msr}
CLKCTL=${CLKCTL:-fifo}
TIMEOUT=${TIMEOUT:-900}
MAX_OTHER_CPU=${MAX_OTHER_CPU:-100}
FORCE=${FORCE:-0}
TAG=${TAG:-qr-pscan}
read -r -a KIND_LIST <<< "${KINDS}"
read -r -a THREAD_LIST <<< "${THREADS}"
if [ "${EVSET}" = auto ]; then
    EVSET=basic
    ls /sys/bus/event_source/devices/msr/events/aperf /sys/bus/event_source/devices/msr/events/mperf \
       /sys/bus/event_source/devices/msr/events/tsc > /dev/null 2>&1 && EVSET=msr
fi
case "${CLKCTL}" in fifo|none) ;; *) echo "[ERROR] CLKCTL は fifo か none"; exit 1 ;; esac
# bash 4（AOBA の RHEL 8）には EPOCHREALTIME が無い
now() { if [ -n "${EPOCHREALTIME:-}" ]; then echo "${EPOCHREALTIME}"; else date +%s.%N; fi; }
case "${EVSET}" in
    msr)   CLK_EV="cycles,msr/aperf/,msr/mperf/,msr/tsc/" ;;
    basic) CLK_EV="cycles,cpu-clock" ;;
    *) echo "[ERROR] EVSET は msr か basic"; exit 1 ;;
esac
for k in "${KIND_LIST[@]}"; do
    case "${k}" in stamp|pass|tls|perf|trace|clk) ;; *) echo "[ERROR] unknown kind: ${k}"; exit 1 ;; esac
done
command -v perf > /dev/null || { echo "[ERROR] perf が無い。止めてユーザーに伝える"; exit 1; }

hpc_setup
# --- gomp の plasmatest だけを使う（qr-gomp と同じ確かめ） ---------------------
L="${HOME}/Library"
PLASMA_TEST="${L}/plasma/bin/plasmatest"
export PLASMA_TEST
CONFIG="${CONFIG}_gomp"
LDD=$(ldd "${PLASMA_TEST}")
grep -E 'plasma|openblas|gomp|iomp|mkl|not found' <<< "${LDD}" || true
lib_ng=""
grep -qE 'legacy|iomp5|mkl|not found' <<< "${LDD}" && lib_ng="legacy・libiomp5・MKL を読む、または見つからないライブラリがある"
grep -E 'libplasma' <<< "${LDD}" | grep -qv "${L}/plasma/lib/" && lib_ng="libplasma が ~/Library/plasma/lib の外"
grep -E 'libopenblas' <<< "${LDD}" | grep -qv "${L}/openblas/lib/" && lib_ng="libopenblas が ~/Library/openblas/lib の外"
grep -q 'libgomp' <<< "${LDD}" || lib_ng="libgomp を読まない"
[ -n "${lib_ng}" ] && { echo "[ERROR] ${PLASMA_TEST}: ${lib_ng}。止めてユーザーに伝える"; exit 1; }
# obshim が GOMP_parallel を横取りできること（libplasma が PLT 経由で呼ぶ）
LP=$(readlink -f "$(awk '/libplasma\.so/ {print $3}' <<< "${LDD}")")
objdump -R "${LP}" | grep -qE 'JUMP_SLOT +GOMP_parallel(@|$)' \
    || { echo "[ERROR] ${LP} に GOMP_parallel の JUMP_SLOT が無い（①②③の時刻が取れない）。止めてユーザーに伝える"; exit 1; }

# --- shim のビルド（obshim はこのディレクトリの版、trshim は qr-gomp の版） ------
SO="${HERE}/shim/obshim.so"
TSO="${HERE}/shim/trshim.so"
if [ ! -f "${SO}" ] || [ "${HERE}/shim/obshim.c" -nt "${SO}" ]; then
    gcc -O2 -Wall -fPIC -shared -o "${SO}" "${HERE}/shim/obshim.c" -ldl -lpthread
fi
if [ ! -f "${TSO}" ] || [ "${QR}/shim/trshim.c" -nt "${TSO}" ]; then
    gcc -O2 -Wall -fPIC -shared -o "${TSO}" "${QR}/shim/trshim.c" -ldl -lpthread
fi
other_cpu() { ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me {s+=$2} END{printf "%.0f", s+0}'; }
wait_quiet() {
    local oc i
    [ "${FORCE}" = 1 ] && return 0
    for i in $(seq 0 30); do
        oc=$(other_cpu)
        [ "${oc}" -le "${MAX_OTHER_CPU}" ] && return 0
        [ "${i}" = 0 ] && { echo "[wait] 他のユーザーの CPU が ${oc}%（上限 ${MAX_OTHER_CPU}%）。下がるまで待つ" | tee -a "${OUTDIR:-.}/run.log"
                            ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6; }
        [ "${i}" -lt 30 ] && sleep 60
    done
    echo "[ERROR] 他のユーザーの CPU が 30 分 ${MAX_OTHER_CPU}% を超えたまま（${oc}%）。止める。ユーザーに伝える" | tee -a "${OUTDIR:-.}/run.log"
    exit 1
}
oc=$(other_cpu)
if [ "${oc}" -gt "${MAX_OTHER_CPU}" ] && [ "${FORCE}" != 1 ]; then
    echo "[ERROR] 他のユーザーの CPU 使用率の合計が ${oc}%（上限 ${MAX_OTHER_CPU}%）。共用機なので流さない。ユーザーに伝える"
    ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
    exit 1
fi
CORE=$(readlink -f "$(awk '/libplasma_core_blas/ {print $3}' <<< "${LDD}")")
if [[ " ${KIND_LIST[*]} " =~ \ trace\  ]]; then
    RELOC=$(objdump -R "${CORE}")
    for k in dgeqrt dtsqrt dormqr dtsmqr; do
        grep -qE "JUMP_SLOT +plasma_core_${k}(@|$)" <<< "${RELOC}" \
            || { echo "[ERROR] ${CORE} に plasma_core_${k} の JUMP_SLOT が無い（横取りできない）。止めてユーザーに伝える"; exit 1; }
    done
fi
# perf_event_paranoid が 2 以上なら、perf の種類はユーザー空間だけで取る（clk は -C が要るので止める）
PERF_EV=cpu-clock
if [ "$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo 2)" -ge 2 ]; then
    PERF_EV=cpu-clock:u
    [[ " ${KIND_LIST[*]} " =~ \ clk\  ]] && { echo "[ERROR] perf_event_paranoid が 2 以上で clk が取れない。止めてユーザーに伝える"; exit 1; }
fi

CONDS=()
for p in "${THREAD_LIST[@]}"; do
    for s in ${SIZES}; do for nb in ${NB_LIST}; do CONDS+=("${s} ${nb} ${p} $(( nb / IB_DIV ))"); done; done
done

OUTDIR="results/benchmark/${CONFIG}_${TAG}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUTDIR}/raw" "${OUTDIR}/shim" "${OUTDIR}/perf" "${OUTDIR}/trace"
CSV="${OUTDIR}/runs.csv"
echo "round,kind,mode,threads,size,nb,ib,Time_sec,GFlops,freq,other_cpu_before,load1_before,exit,elapsed_sec,evset,$(python3 "${HERE}/reduce_run.py" --cols),trace_ok" > "${CSV}"

MAX_P=$(printf '%s\n' "${THREAD_LIST[@]}" | sort -n | tail -n 1)
hpc_select_nodes "${MAX_P}"
hpc_meta > "${OUTDIR}/meta.txt"
LIB=$(readlink -f "$(awk '/libopenblas/ {print $3}' <<< "${LDD}")")
{
    echo
    echo "# === 計測条件 ==="
    echo "MACHINE=${MACHINE} KINDS=${KIND_LIST[*]} THREADS=${THREADS} SIZES=${SIZES} NB_LIST=${NB_LIST} ROUNDS=${ROUNDS} IB_DIV=${IB_DIV} EVSET=${EVSET} CLKCTL=${CLKCTL} CLK_EV=${CLK_EV} PERF_EV=${PERF_EV} TAG=${TAG}"
    echo "branch: $(git -C "${REPO}" branch --show-current 2>/dev/null) $(git -C "${REPO}" rev-parse --short HEAD 2>/dev/null)"
    echo "plasmatest md5: $(md5sum "${PLASMA_TEST}" | cut -d' ' -f1)"
    cat "${L}/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
    echo "perf: $(perf --version 2>&1 | head -1)"
    echo "perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null) kptr_restrict=$(cat /proc/sys/kernel/kptr_restrict 2>/dev/null)"
    echo "cpufreq: driver=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null) governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null) boost=$(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)"
    # 12-15：クロックの環境（qr-clock の「governor が下げている」という推定を機種どうしで比べるため）。
    # 使う CPU（0〜MAX_P-1）の値を、同じ値どうしまとめて出す（値 → その CPU の数）
    echo "amd_pstate status: $(cat /sys/devices/system/cpu/amd_pstate/status 2>/dev/null || echo '-')"
    echo "cpuidle: driver=$(cat /sys/devices/system/cpu/cpuidle/current_driver 2>/dev/null) governor=$(cat /sys/devices/system/cpu/cpuidle/current_governor_ro 2>/dev/null || cat /sys/devices/system/cpu/cpuidle/current_governor 2>/dev/null)"
    for f in scaling_driver scaling_governor scaling_min_freq scaling_max_freq cpuinfo_min_freq cpuinfo_max_freq \
             related_cpus affected_cpus energy_performance_preference; do
        echo "cpufreq ${f}: $(for c in $(seq 0 $(( MAX_P - 1 ))); do cat "/sys/devices/system/cpu/cpu${c}/cpufreq/${f}" 2>/dev/null || echo '-'; done \
                             | sort | uniq -c | awk '{n = $1; $1 = ""; printf "[%s ×%d] ", substr($0, 2), n}')"
    done
    command -v cpupower > /dev/null && { echo "# cpupower frequency-info"; cpupower frequency-info 2>&1 | head -30; }
    echo "THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"
    echo "libopenblas: ${LIB}"; md5sum "${LIB}"
    echo "libplasma: ${LP}"; md5sum "${LP}"
    echo "libplasma_core_blas: ${CORE}"; md5sum "${CORE}"
    echo "obshim md5: $(md5sum "${SO}" | cut -d' ' -f1)  trshim md5: $(md5sum "${TSO}" | cut -d' ' -f1)"
    echo; echo "# lscpu -p=CPU,CORE,SOCKET,NODE,CACHE"; lscpu -p=CPU,CORE,SOCKET,NODE,CACHE
} >> "${OUTDIR}/meta.txt"
# libgomp の記号と機械語（perf の [unknown] を区分けするため。qr-gomp と同じ）
GOMP=$(awk '/libgomp/ {print $3; exit}' <<< "${LDD}")
if [ -n "${GOMP}" ]; then
    GOMP=$(readlink -f "${GOMP}")
    { echo "libgomp: ${GOMP}"; md5sum "${GOMP}"; } > "${OUTDIR}/libgomp_info.txt"
    nm -D -S "${GOMP}" > "${OUTDIR}/libgomp_nm.txt" 2>&1 || true
    objdump -d --no-show-raw-insn "${GOMP}" 2>/dev/null | gzip > "${OUTDIR}/libgomp_objdump.txt.gz" || true
fi
for P in "${THREAD_LIST[@]}"; do
    hpc_select_nodes "${P}"
    hpc_set_cond close bind
    hpc_check_cores "${P}"
    hpc_check_affinity "${P}" close "${OUTDIR}/affinity_p${P}.txt"
done
echo "output: ${OUTDIR}"
hpc_snapshot "開始" | tee -a "${OUTDIR}/meta.txt"

mode_of() { case "$1" in stamp|perf|trace|clk) echo stamp ;; pass) echo pass ;; tls) echo tls ;; esac; }
maxrec_of() {   # trshim の記録の件数の見込み（qr-gomp と同じ）。$1=size $2=nb $3=ib $4=p
    local N=$(( ($1 + $2 - 1) / $2 )) ns=$(( ($2 + $3 - 1) / $3 ))
    local tsq=$(( N * (N - 1) / 2 ))
    echo $(( N + tsq * (1 + ns) + tsq + (N - 1) * N * (2 * N - 1) / 6 + $4 * 2048 + 8192 ))
}
FIFO="${OUTDIR}/.fifo"
mkdir -p "${FIFO}"

# 1 実行。$1=kind $2=round $3=size $4=nb $5=p $6=ib
run_one() {
    local kind=$1 round=$2 size=$3 nb=$4 P=$5 ib=$6 mode
    mode=$(mode_of "${kind}")
    local tag="${kind}_p${P}_s${size}_nb${nb}_r${round}"
    local raw="${OUTDIR}/raw/${tag}.txt" sj="${OUTDIR}/shim/${tag}.jsonl" tp="${OUTDIR}/trace/${tag}"
    local ex=0 t0 tok="" oc1 ld1 cpus freq=""
    t0=$(now)
    wait_quiet
    oc1=$(other_cpu); ld1=$(cut -d' ' -f1 /proc/loadavg)
    hpc_select_nodes "${P}"
    hpc_set_cond close bind
    export OMP_NUM_THREADS="${P}"
    # clk で数える CPU：固定（close）で使う先頭の P 個（numactl が許す CPU の番号順。SMT なし）
    cpus=$(numactl "${NUMACTL_ARGS[@]}" --show | awk -v p="${P}" '/^physcpubind:/ {s = $2; for (i = 3; i <= p + 1 && i <= NF; i++) s = s "," $i; print s}')
    local pre="${SO}" ctl=""
    [ "${kind}" = trace ] && pre="${SO} ${TSO}"
    if [ "${kind}" = clk ] && [ "${CLKCTL}" = fifo ]; then
        rm -f "${FIFO}/ctl" "${FIFO}/ack"; mkfifo "${FIFO}/ctl" "${FIFO}/ack"
        ctl="${FIFO}/ctl,${FIFO}/ack"
    fi
    local -a cmd=(numactl "${NUMACTL_ARGS[@]}" env LD_PRELOAD="${pre}" OBSHIM_MODE="${mode}" OBSHIM_OUT="${sj}"
                  OBSHIM_PERFCTL="${ctl}" TRSHIM_OUT="${tp}" TRSHIM_MAXREC="$(maxrec_of "${size}" "${nb}" "${ib}" "${P}")"
                  "${PLASMA_TEST}" dgeqrf --dim="${size}x${size}" --nb="${nb}" --ib="${ib}" --test=n)
    local ps="${OUTDIR}/perf/${tag}.stat.csv" pd="${OUTDIR}/perf/${tag}.data"
    case "${kind}" in
        stamp|pass|tls|trace)
            timeout "${TIMEOUT}" "${cmd[@]}" > "${raw}" 2>&1 || ex=$? ;;
        clk)
            if [ "${CLKCTL}" = fifo ]; then
                timeout "${TIMEOUT}" perf stat -x, -A -C "${cpus}" -e "${CLK_EV}" -D -1 \
                    --control "fifo:${FIFO}/ctl,${FIFO}/ack" -o "${ps}" -- "${cmd[@]}" > "${raw}" 2>&1 || ex=$?
            else
                timeout "${TIMEOUT}" perf stat -x, -A -C "${cpus}" -e "${CLK_EV}" \
                    -o "${ps}" -- "${cmd[@]}" > "${raw}" 2>&1 || ex=$?
            fi ;;
        perf)
            # 試料の間隔：qr-gomp と同じ決め方（短い実行は細かく）
            if   [ "${size}" -le 2048 ]; then freq=9999
            elif [ "${nb}" -le 64 ]; then freq=999; else freq=1999; fi
            # p が 32 を超えるときは、試料の総数が p = 32 と同じくらいになるよう間隔を広げる（不老・弐の p 192 で script が大きくなりすぎないように）
            [ "${P}" -gt 32 ] && freq=$(( freq * 32 / P ))
            [ "${freq}" -lt 99 ] && freq=99
            timeout "${TIMEOUT}" perf record -k CLOCK_MONOTONIC -e "${PERF_EV}" -F "${freq}" -o "${pd}" -- "${cmd[@]}" \
                > "${raw}" 2> "${OUTDIR}/perf/${tag}.rec.txt" || ex=$? ;;
    esac
    local t gf
    read -r t gf < <(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print $3, $4; exit}' "${raw}" || true)
    local -a rargs=(--shim "${sj}" --time "${t:-0}")
    case "${kind}" in
        clk) rargs+=(--perf "${ps}" --percpu "${OUTDIR}/perf/${tag}.percpu.csv") ;;
        perf)
            # script を毎回残す（libgomp の中の内訳を devbox-lab で分けるため）
            perf script -i "${pd}" --ns --show-task-events -F comm,tid,time,ip,sym,symoff,dso 2> "${OUTDIR}/perf/${tag}.script.err" \
                | tee >(gzip -c > "${OUTDIR}/perf/${tag}.script.gz") \
                | python3 "${QR}/reduce_perf.py" --shim "${sj}" --threads "${P}" --time "${t:-0}" --freq "${freq}" \
                      --out "${OUTDIR}/perf/${tag}" || echo "[warn] reduce_perf 失敗: ${tag}" | tee -a "${OUTDIR}/run.log"
            rm -f "${pd}"
            rargs+=(--window "${OUTDIR}/perf/${tag}_window.json") ;;
    esac
    local red ncol
    ncol=$(python3 "${HERE}/reduce_run.py" --cols | awk -F, '{print NF}')
    red=$(python3 "${HERE}/reduce_run.py" "${rargs[@]}" 2>> "${OUTDIR}/run.log") \
        || { red=$(printf '%*s' $(( ncol - 1 )) '' | tr ' ' ','); echo "[warn] reduce_run 失敗: ${tag}" | tee -a "${OUTDIR}/run.log"; }
    if [ "${kind}" = trace ]; then
        if [ -f "${tp}.json" ]; then
            if python3 "${QR}/check_trace.py" --prefix "${tp}" --size "${size}" --nb "${nb}" --ib "${ib}" \
                   --time "${t:-0}" --out "${tp}" > "${tp}.check.txt" 2>&1; then tok=1; else tok=0
                echo "[warn] trace が理屈と合わない: ${tag}（$(head -1 "${tp}.check.txt")）" | tee -a "${OUTDIR}/run.log"; fi
            gzip -f "${tp}.bin"
        else tok=0; echo "[warn] trace の出力が無い: ${tag}" | tee -a "${OUTDIR}/run.log"; fi
    fi
    [ "${ex}" -ne 0 ] && echo "[warn] 終了コード ${ex}: ${tag}" | tee -a "${OUTDIR}/run.log"
    echo "${round},${kind},${mode},${P},${size},${nb},${ib},${t:-},${gf:-},${freq},${oc1},${ld1},${ex},$(awk -v a="${t0}" -v b="$(now)" 'BEGIN {printf "%.2f", b - a}'),${EVSET},${red},${tok}" >> "${CSV}"
    local r3
    r3=$(cut -d, -f17 <<< "${red}")
    printf "r%d %-5s p%-3d size %5d nb %3d  %8s s  %8s GFlops  ③ %-9s ms  other_cpu %s%%  trace %s  (%d sec)\n" \
        "${round}" "${kind}" "${P}" "${size}" "${nb}" "${t:--}" "${gf:--}" "${r3:--}" "${oc1}" "${tok:--}" "${SECONDS}"
}

echo "===== start（条件 ${#CONDS[@]} × 種類 ${#KIND_LIST[@]} × ${ROUNDS} 回）====="
SECONDS=0
nk=${#KIND_LIST[@]}
for round in $(seq 1 "${ROUNDS}"); do
    for c in "${CONDS[@]}"; do
        read -r size nb P ib <<< "${c}"
        for i in $(seq 0 $(( nk - 1 ))); do
            run_one "${KIND_LIST[$(( (i + round) % nk ))]}" "${round}" "${size}" "${nb}" "${P}" "${ib}"
        done
    done
    echo "--- round ${round} 終わり（${SECONDS} 秒）: $(uptime) / other_cpu=$(other_cpu)% ---" | tee -a "${OUTDIR}/run.log"
done
rm -rf "${FIFO}"
echo "===== end (${SECONDS} sec) =====" | tee -a "${OUTDIR}/run.log"
hpc_snapshot "終了" | tee -a "${OUTDIR}/meta.txt"
echo "[完了] ${OUTDIR}（ディレクトリごと devbox-lab の ~/Download/epyc/ に持ち帰る。perf.data は消してある）"
