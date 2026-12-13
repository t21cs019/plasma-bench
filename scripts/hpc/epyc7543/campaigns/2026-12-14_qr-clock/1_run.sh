#!/usr/bin/env bash
# =============================================================================
# 1_run.sh — QR の計測中のクロックを記録する（2026-12-14、qr-clock）
#
#   目的：QR（gomp の ~/Library/plasma、p = 32）の計時区間の中で、コアが実際に何 GHz で動いていたかを取る。
#         1コアの計測（約 3.7 GHz）と比べて、QR の中のカーネルの遅さのうちクロックの低下の分を分けるため。
#   土台：2026-12-02_qr-gomp/1_run.sh（同じ plasmatest・同じ条件・同じ確かめ）。trshim・check_trace.py はそちらのものを使う。
#
#   種類（KINDS）  obshim   trshim   perf                                               何が取れるか
#     clk          stamp    -        perf stat -A -C 0-31、計時区間だけ（--control）     区間の中の CPU ごとの平均クロック・C0 の割合
#     clktls       tls      -        同上                                               同（OpenBLAS の共有の表を差し替え）
#     prof         stamp    ○       perf record -a -C 0-31 -e cycles -c PERIOD          クロックの時間の変化（試料の間隔）とタスクの時刻
#   clk・clktls：obshim が計時区間の始めに perf へ "enable"、終わりに "disable" を送る（OBSHIM_PERFCTL）。
#     イベントは msr の組（cycles,msr/aperf/,msr/mperf/,msr/tsc/）。使えなければ basic の組（cycles,cpu-clock）。0_check.sh で決める
#   prof：cycles を PERIOD サイクルごとに CPU ごとに記録（-k CLOCK_MONOTONIC）。同じ CPU の試料の間隔 Δt から
#     クロック ＝ PERIOD ÷ Δt（その間ずっと動いていれば）。trace（タスクの時刻）と同じ時計なので、c(t) と合わせられる
#   1点ごとに新しいプロセス。plasmatest は --test=n。round ごとに種類の順番をずらす。
#
#   使い方（plasma-bench の直下で。ブランチ feat/qr-clock。tmux の中で）:
#     bash $S/1_run.sh
#   変数（既定）:
#     KINDS（clk clktls prof） THREADS（32） SIZES（1024 2048 4096） NB_LIST（32 64 96 128 192） ROUNDS（3）
#     IB_DIV（4） EVSET（msr。0_check.sh の結果で basic にする） PERIOD（2800000） TIMEOUT（600 秒）
#     MAX_OTHER_CPU（100） FORCE（0） TAG（qr-clock）
#   結果: results/benchmark/epyc_s1_smt-off_gomp_<TAG>_<時刻>/
#     runs.csv  raw/  shim/（obshim）  perf/（clk・clktls の perf stat と CPU ごとの値、prof の perf script.gz）
#     trace/（prof の <tag>.bin.gz・<tag>.json・<tag>_kern.csv・<tag>.check.txt）  meta.txt・run.log
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
QR="$(cd "${HERE}/../2026-12-02_qr-gomp" && pwd)"
export MACHINE=epyc7543
PB="${PLASMA_BENCH:-$PWD}"
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"

KINDS=${KINDS:-"clk clktls prof"}
THREADS=${THREADS:-32}
SIZES=${SIZES:-"1024 2048 4096"}
NB_LIST=${NB_LIST:-"32 64 96 128 192"}
ROUNDS=${ROUNDS:-3}
IB_DIV=${IB_DIV:-4}
EVSET=${EVSET:-msr}
PERIOD=${PERIOD:-2800000}
TIMEOUT=${TIMEOUT:-600}
MAX_OTHER_CPU=${MAX_OTHER_CPU:-100}
FORCE=${FORCE:-0}
TAG=${TAG:-qr-clock}
read -r -a KIND_LIST <<< "${KINDS}"
read -r -a THREAD_LIST <<< "${THREADS}"
case "${EVSET}" in
    msr)   PERF_EV="cycles,msr/aperf/,msr/mperf/,msr/tsc/" ;;
    basic) PERF_EV="cycles,cpu-clock" ;;
    *) echo "[ERROR] EVSET は msr か basic"; exit 1 ;;
esac
for k in "${KIND_LIST[@]}"; do
    case "${k}" in clk|clktls|prof) ;; *) echo "[ERROR] unknown kind: ${k}"; exit 1 ;; esac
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
if [[ " ${KIND_LIST[*]} " =~ \ prof\  ]]; then
    RELOC=$(objdump -R "${CORE}")
    for k in dgeqrt dtsqrt dormqr dtsmqr; do
        grep -qE "JUMP_SLOT +plasma_core_${k}(@|$)" <<< "${RELOC}" \
            || { echo "[ERROR] ${CORE} に plasma_core_${k} の JUMP_SLOT が無い（横取りできない）。止めてユーザーに伝える"; exit 1; }
    done
fi

CONDS=()
for p in "${THREAD_LIST[@]}"; do
    for s in ${SIZES}; do for nb in ${NB_LIST}; do CONDS+=("${s} ${nb} ${p} $(( nb / IB_DIV ))"); done; done
done

OUTDIR="results/benchmark/${CONFIG}_${TAG}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUTDIR}/raw" "${OUTDIR}/shim" "${OUTDIR}/perf" "${OUTDIR}/trace"
CSV="${OUTDIR}/runs.csv"
echo "round,kind,mode,threads,size,nb,ib,Time_sec,GFlops,other_cpu_before,load1_before,exit,elapsed_sec,evset,enable_acked,disable_acked,enable_wait_us,disable_wait_us,ghz_mean,ghz_min,ghz_max,c0_mean,win_sec,win_ratio,prof_samples,prof_cover,trace_ok" > "${CSV}"

MAX_P=$(printf '%s\n' "${THREAD_LIST[@]}" | sort -n | tail -n 1)
hpc_select_nodes "${MAX_P}"
hpc_meta > "${OUTDIR}/meta.txt"
LIB=$(readlink -f "$(awk '/libopenblas/ {print $3}' <<< "${LDD}")")
{
    echo
    echo "# === 計測条件 ==="
    echo "KINDS=${KIND_LIST[*]} THREADS=${THREADS} SIZES=${SIZES} NB_LIST=${NB_LIST} ROUNDS=${ROUNDS} IB_DIV=${IB_DIV} EVSET=${EVSET} PERF_EV=${PERF_EV} PERIOD=${PERIOD} TAG=${TAG}"
    echo "branch: $(git -C "${REPO}" branch --show-current 2>/dev/null) $(git -C "${REPO}" rev-parse --short HEAD 2>/dev/null)"
    echo "plasmatest md5: $(md5sum "${PLASMA_TEST}" | cut -d' ' -f1)"
    cat "${L}/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
    echo "perf: $(perf --version 2>&1 | head -1)"
    echo "perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null)"
    echo "cpufreq: driver=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null) governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null) boost=$(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)"
    echo "cpuinfo_max_freq=$(cat /sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq 2>/dev/null) base_frequency=$(cat /sys/devices/system/cpu/cpu0/cpufreq/base_frequency 2>/dev/null)"
    echo "THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"
    echo "libopenblas: ${LIB}"; md5sum "${LIB}"
    echo "libplasma_core_blas: ${CORE}"; md5sum "${CORE}"
    echo "obshim md5: $(md5sum "${SO}" | cut -d' ' -f1)  trshim md5: $(md5sum "${TSO}" | cut -d' ' -f1)"
} >> "${OUTDIR}/meta.txt"
for P in "${THREAD_LIST[@]}"; do
    hpc_select_nodes "${P}"
    hpc_set_cond close bind
    hpc_check_cores "${P}"
    hpc_check_affinity "${P}" close "${OUTDIR}/affinity_p${P}.txt"
done
echo "output: ${OUTDIR}"
hpc_snapshot "開始" | tee -a "${OUTDIR}/meta.txt"

mode_of() { case "$1" in clk|prof) echo stamp ;; clktls) echo tls ;; esac; }
# trshim の記録の件数の見込み（qr-gomp と同じ）。$1=size $2=nb $3=ib $4=p
maxrec_of() {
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
    local ex=0 t0=${EPOCHREALTIME} tok="" oc1 ld1 cpus
    wait_quiet
    oc1=$(other_cpu); ld1=$(cut -d' ' -f1 /proc/loadavg)
    hpc_select_nodes "${P}"
    hpc_set_cond close bind
    export OMP_NUM_THREADS="${P}"
    cpus="0-$(( P - 1 ))"
    local pre="${SO}" ctl=""
    [ "${kind}" = prof ] && pre="${SO} ${TSO}"
    if [ "${kind}" != prof ]; then
        rm -f "${FIFO}/ctl" "${FIFO}/ack"; mkfifo "${FIFO}/ctl" "${FIFO}/ack"
        ctl="${FIFO}/ctl,${FIFO}/ack"
    fi
    local -a cmd=(numactl "${NUMACTL_ARGS[@]}" env LD_PRELOAD="${pre}" OBSHIM_MODE="${mode}" OBSHIM_OUT="${sj}"
                  OBSHIM_PERFCTL="${ctl}" TRSHIM_OUT="${tp}" TRSHIM_MAXREC="$(maxrec_of "${size}" "${nb}" "${ib}" "${P}")"
                  "${PLASMA_TEST}" dgeqrf --dim="${size}x${size}" --nb="${nb}" --ib="${ib}" --test=n)
    local ps="${OUTDIR}/perf/${tag}.stat.csv" pd="${OUTDIR}/perf/${tag}.data" sg="${OUTDIR}/perf/${tag}.script.gz"
    case "${kind}" in
        clk|clktls)
            timeout "${TIMEOUT}" perf stat -x, -A -C "${cpus}" -e "${PERF_EV}" -D -1 \
                --control "fifo:${FIFO}/ctl,${FIFO}/ack" -o "${ps}" -- "${cmd[@]}" > "${raw}" 2>&1 || ex=$? ;;
        prof)
            timeout "${TIMEOUT}" perf record -a -C "${cpus}" -e cycles -c "${PERIOD}" -k CLOCK_MONOTONIC -o "${pd}" -- "${cmd[@]}" \
                > "${raw}" 2> "${OUTDIR}/perf/${tag}.rec.txt" || ex=$?
            perf script -i "${pd}" --ns -F cpu,time,period,event 2> "${OUTDIR}/perf/${tag}.script.err" | gzip -c > "${sg}" || true
            rm -f "${pd}" ;;
    esac
    local t gf
    read -r t gf < <(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print $3, $4; exit}' "${raw}" || true)
    local -a rargs=(--shim "${sj}" --time "${t:-0}")
    case "${kind}" in
        clk|clktls) rargs+=(--perf "${ps}" --percpu "${OUTDIR}/perf/${tag}.percpu.csv") ;;
        prof)       rargs+=(--script "${sg}") ;;
    esac
    local red
    red=$(python3 "${HERE}/reduce_clk.py" "${rargs[@]}" 2>> "${OUTDIR}/run.log") \
        || { red=",,,,,,,,,,,"; echo "[warn] reduce_clk 失敗: ${tag}" | tee -a "${OUTDIR}/run.log"; }
    if [ "${kind}" = prof ]; then
        if [ -f "${tp}.json" ]; then
            if python3 "${QR}/check_trace.py" --prefix "${tp}" --size "${size}" --nb "${nb}" --ib "${ib}" \
                   --time "${t:-0}" --out "${tp}" > "${tp}.check.txt" 2>&1; then tok=1; else tok=0
                echo "[warn] trace が理屈と合わない: ${tag}（$(head -1 "${tp}.check.txt")）" | tee -a "${OUTDIR}/run.log"; fi
            gzip -f "${tp}.bin"
        else tok=0; echo "[warn] trace の出力が無い: ${tag}" | tee -a "${OUTDIR}/run.log"; fi
    fi
    [ "${ex}" -ne 0 ] && echo "[warn] 終了コード ${ex}: ${tag}" | tee -a "${OUTDIR}/run.log"
    echo "${round},${kind},${mode},${P},${size},${nb},${ib},${t:-},${gf:-},${oc1},${ld1},${ex},$(awk -v a="${t0}" -v b="${EPOCHREALTIME}" 'BEGIN {printf "%.2f", b - a}'),${EVSET},${red},${tok}" >> "${CSV}"
    IFS=, read -r _ _ _ _ g _ _ c0 _ wr ns _ <<< "${red}"
    printf "r%d %-6s p%-3d size %5d nb %3d  %8s s  %8s GFlops  GHz %-6s C0 %-6s win/Time %-6s prof %-6s trace %s  (%d sec)\n" \
        "${round}" "${kind}" "${P}" "${size}" "${nb}" "${t:--}" "${gf:--}" "${g:--}" "${c0:--}" "${wr:--}" "${ns:--}" "${tok:--}" "${SECONDS}"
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
