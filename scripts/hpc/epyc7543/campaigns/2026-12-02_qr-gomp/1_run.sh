#!/usr/bin/env bash
# =============================================================================
# 1_run.sh — gomp の PLASMA（~/Library/plasma、12-01 に作り直したもの）で QR を測る（2026-12-02）
#
#   土台は tileQR_data/analysis/2026-11-24_task-overhead-cause/scripts/1_run.sh（12-01 版）。変えたところ：
#     * plasmatest は ~/Library/plasma/bin/plasmatest に決め打ち。ldd で legacy・libiomp5・MKL を読まないこと、
#       libplasma・libopenblas が ~/Library/plasma/lib・~/Library/openblas/lib から来ることを確かめ、違えば止める
#     * 構成名は <過去の構成名>_gomp（epyc_s1_smt-off_gomp）。過去の epyc_s1_smt-off と混ぜない
#     * 種類に trace・tracetls・perftrace を足した（trshim.so：4つのカーネルの1回ごとの時刻）
#     * strace・IB_SWEEP は外した。ib = nb / IB_DIV（既定 4）
#     * 12-02 追記：IB_TABLE（「size nb ib」の行の表。# は注釈）を渡したときだけ、ib を表から取る。
#       表に無い (size, nb) があれば流す前に止める。渡さなければ今までどおり nb / IB_DIV
#     * 1回ごとに他のユーザーの CPU を確かめ、上限を超えていたら下がるまで待つ（30 分で止める）
#
#   全実行に obshim.so を LD_PRELOAD する（plasmatest の omp_get_wtime の時刻＝計時区間を残す）。
#   種類（KINDS）  obshim   trshim   何が取れるか
#     stamp        stamp    -        素の時間
#     pass         pass     -        alloc／free の回数・1回あたりの時間（rdtsc）
#     tls          tls      -        素の時間（OpenBLAS の共有の表をスレッドごとの作業領域に差し替え）
#     perf         stamp    -        perf の内訳（CLOCK_MONOTONIC）
#     perftls      tls      -        perf の内訳（差し替え）
#     trace        stamp    ○       タスクの時刻（スレッド・カーネル・タイルの大きさ・開始・終了）
#     tracetls     tls      ○       同（差し替え）
#     perftrace    stamp    ○       trace と perf を同じ1回で。perf script の出力を毎回残す（analyze_trace.py で振り分ける）
#   1点ごとに新しいプロセス。plasmatest は --test=n。round ごとに種類の順番をずらす。
#
#   使い方（plasma-bench の直下で。ブランチ feat/qr-gomp。tmux の中で）:
#     bash $S/1_run.sh
#   変数（既定）:
#     KINDS（stamp pass tls perf perftls trace tracetls perftrace） THREADS（32） SIZES（1024 2048 4096）
#     NB_LIST（32 64 96 128 192） ROUNDS（3） IB_DIV（4） IB_TABLE（なし） TIMEOUT（600 秒） MAX_OTHER_CPU（100） FORCE（0）
#     TAG（qr-gomp。結果のディレクトリ名に入る。試走は 2_estimate.sh が qr-gomp-trial にする）
#   結果: results/benchmark/epyc_s1_smt-off_gomp_<TAG>_<時刻>/
#     runs.csv  raw/  shim/（obshim）  perf/（reduce_perf の CSV、perftrace と round 1 の perf script）
#     trace/（<tag>.bin.gz・<tag>.json・<tag>_kern.csv・<tag>.check.txt）  meta.txt・run.log
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MACHINE=epyc7543
PB="${PLASMA_BENCH:-$PWD}"
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"

KINDS=${KINDS:-"stamp pass tls perf perftls trace tracetls perftrace"}
THREADS=${THREADS:-32}
SIZES=${SIZES:-"1024 2048 4096"}
NB_LIST=${NB_LIST:-"32 64 96 128 192"}
ROUNDS=${ROUNDS:-3}
IB_DIV=${IB_DIV:-4}
IB_TABLE=${IB_TABLE:-}
TIMEOUT=${TIMEOUT:-600}
MAX_OTHER_CPU=${MAX_OTHER_CPU:-100}
FORCE=${FORCE:-0}
TAG=${TAG:-qr-gomp}
read -r -a KIND_LIST <<< "${KINDS}"
read -r -a THREAD_LIST <<< "${THREADS}"

hpc_setup
# --- gomp の plasmatest だけを使う --------------------------------------------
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

# --- shim のビルド ------------------------------------------------------------
SO="${HERE}/shim/obshim.so"
TSO="${HERE}/shim/trshim.so"
for s in obshim trshim; do
    if [ ! -f "${HERE}/shim/${s}.so" ] || [ "${HERE}/shim/${s}.c" -nt "${HERE}/shim/${s}.so" ]; then
        gcc -O2 -Wall -fPIC -shared -o "${HERE}/shim/${s}.so" "${HERE}/shim/${s}.c" -ldl -lpthread
    fi
done
other_cpu() { ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me {s+=$2} END{printf "%.0f", s+0}'; }
# 他のユーザーの CPU が上限を超えていたら、下がるまで待つ（60 秒ごと、30 分まで）。超えたままなら止める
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
# perf が無ければ、perf を含む種類を外して続ける
KL=()
for k in "${KIND_LIST[@]}"; do
    case "${k}" in
        stamp|pass|tls|trace|tracetls) KL+=("${k}") ;;
        perf|perftls|perftrace) if command -v perf > /dev/null; then KL+=("${k}"); else echo "[warn] perf が無いので ${k} を外す"; fi ;;
        *) echo "[ERROR] unknown kind: ${k}"; exit 1 ;;
    esac
done
KIND_LIST=("${KL[@]}")
# trace を含むなら、4つのカーネルが PLT 経由で呼ばれること（＝LD_PRELOAD で横取りできること）を確かめる
CORE=$(readlink -f "$(awk '/libplasma_core_blas/ {print $3}' <<< "${LDD}")")
if [[ " ${KIND_LIST[*]} " =~ \ (trace|tracetls|perftrace)\  ]]; then
    RELOC=$(objdump -R "${CORE}")
    for k in dgeqrt dtsqrt dormqr dtsmqr; do
        grep -qE "JUMP_SLOT +plasma_core_${k}(@|$)" <<< "${RELOC}" \
            || { echo "[ERROR] ${CORE} に plasma_core_${k} の JUMP_SLOT が無い（横取りできない）。止めてユーザーに伝える"; exit 1; }
    done
fi

# perf_event_paranoid が 2 以上（一般ユーザーはカーネルの試料を取れない）なら、ユーザー空間だけで取る
PERF_EV=cpu-clock
[ "$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo 2)" -ge 2 ] && PERF_EV=cpu-clock:u

CONDS=()
for p in "${THREAD_LIST[@]}"; do
    for s in ${SIZES}; do for nb in ${NB_LIST}; do
        if [ -n "${IB_TABLE}" ]; then
            ib=$(awk -v s="${s}" -v nb="${nb}" '!/^#/ && NF >= 3 && $1 == s && $2 == nb {print $3; exit}' "${IB_TABLE}")
            [ -n "${ib}" ] || { echo "[ERROR] IB_TABLE（${IB_TABLE}）に size ${s} nb ${nb} が無い。止めてユーザーに伝える"; exit 1; }
        else
            ib=$(( nb / IB_DIV ))
        fi
        CONDS+=("${s} ${nb} ${p} ${ib}")
    done; done
done

OUTDIR="results/benchmark/${CONFIG}_${TAG}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUTDIR}/raw" "${OUTDIR}/shim" "${OUTDIR}/perf" "${OUTDIR}/trace"
CSV="${OUTDIR}/runs.csv"
echo "round,kind,mode,threads,size,nb,ib,Time_sec,GFlops,freq,other_cpu_before,load1_before,exit,elapsed_sec,trace_ok" > "${CSV}"

MAX_P=$(printf '%s\n' "${THREAD_LIST[@]}" | sort -n | tail -n 1)
hpc_select_nodes "${MAX_P}"
hpc_meta > "${OUTDIR}/meta.txt"
LIB=$(readlink -f "$(awk '/libopenblas/ {print $3}' <<< "${LDD}")")
{
    echo
    echo "# === 計測条件 ==="
    echo "KINDS=${KIND_LIST[*]} THREADS=${THREADS} SIZES=${SIZES} NB_LIST=${NB_LIST} ROUNDS=${ROUNDS} IB_DIV=${IB_DIV} IB_TABLE=${IB_TABLE:-なし} TAG=${TAG}"
    [ -n "${IB_TABLE}" ] && { echo "--- IB_TABLE"; cat "${IB_TABLE}"; }
    echo "branch: $(git -C "${REPO}" branch --show-current 2>/dev/null)"
    echo "plasmatest md5: $(md5sum "${PLASMA_TEST}" | cut -d' ' -f1)"
    cat "${L}/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
    echo "perf: $(perf --version 2>&1 | head -1)"
    echo "perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null) kptr_restrict=$(cat /proc/sys/kernel/kptr_restrict 2>/dev/null) PERF_EV=${PERF_EV}"
    echo "THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"
    echo "libopenblas: ${LIB}"; md5sum "${LIB}"
    python3 -c "import ctypes,sys; l=ctypes.CDLL(sys.argv[1]); l.openblas_get_config.restype=ctypes.c_char_p; print('openblas_get_config:', l.openblas_get_config().decode())" "${LIB}"
    readelf -d "${LIB}" | grep NEEDED
    echo "libplasma_core_blas: ${CORE}"; md5sum "${CORE}"
    echo "obshim md5: $(md5sum "${SO}" | cut -d' ' -f1)  trshim md5: $(md5sum "${TSO}" | cut -d' ' -f1)"
} >> "${OUTDIR}/meta.txt"
# alloc／free の機械語（perf の命令の位置 sym+off と突き合わせる）
nm -D -S "${LIB}" | awk '$4 ~ /^blas_memory_(alloc|free)$/ {print $1, $2, $4}' | while read -r addr size name; do
    s=$((16#${addr})); e=$((s + 16#${size}))
    echo "### ${name} 0x${addr} size 0x${size}"
    objdump -d --no-show-raw-insn --start-address=${s} --stop-address=${e} "${LIB}" | awk 'NR > 6'
done > "${OUTDIR}/objdump_blas_memory.txt" 2>&1 || true
# libgomp の記号と機械語（perf の [unknown] を GOMP_task からの位置で区分けするため）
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

mode_of() { case "$1" in stamp|perf|trace|perftrace) echo stamp ;; pass) echo pass ;; tls|perftls|tracetls) echo tls ;; esac; }
# trshim の記録の件数の見込み（入れ子も含め、余裕を持たせる）。$1=size $2=nb $3=ib $4=p
maxrec_of() {
    local N=$(( ($1 + $2 - 1) / $2 )) ns=$(( ($2 + $3 - 1) / $3 ))
    local tsq=$(( N * (N - 1) / 2 ))
    echo $(( N + tsq * (1 + ns) + tsq + (N - 1) * N * (2 * N - 1) / 6 + $4 * 2048 + 8192 ))
}

# 1 実行。$1=kind $2=round $3=size $4=nb $5=p $6=ib
run_one() {
    local kind=$1 round=$2 size=$3 nb=$4 P=$5 ib=$6 mode
    mode=$(mode_of "${kind}")
    local tag="${kind}_p${P}_s${size}_nb${nb}_r${round}"
    local raw="${OUTDIR}/raw/${tag}.txt" sj="${OUTDIR}/shim/${tag}.jsonl" tp="${OUTDIR}/trace/${tag}"
    local freq="" ex=0 t0=${EPOCHREALTIME} tok=""
    local oc1 ld1
    wait_quiet
    oc1=$(other_cpu); ld1=$(cut -d' ' -f1 /proc/loadavg)
    hpc_select_nodes "${P}"
    hpc_set_cond close bind
    export OMP_NUM_THREADS="${P}"
    local pre="${SO}"
    case "${kind}" in trace|tracetls|perftrace) pre="${SO} ${TSO}" ;; esac
    local -a cmd=(numactl "${NUMACTL_ARGS[@]}" env LD_PRELOAD="${pre}" OBSHIM_MODE="${mode}" OBSHIM_OUT="${sj}"
                  TRSHIM_OUT="${tp}" TRSHIM_MAXREC="$(maxrec_of "${size}" "${nb}" "${ib}" "${P}")"
                  "${PLASMA_TEST}" dgeqrf --dim="${size}x${size}" --nb="${nb}" --ib="${ib}" --test=n)
    local pd="${OUTDIR}/perf/${tag}.data"
    case "${kind}" in
        stamp|pass|tls|trace|tracetls)
            timeout "${TIMEOUT}" "${cmd[@]}" > "${raw}" 2>&1 || ex=$? ;;
        perf|perftls|perftrace)
            # 試料の間隔：短い実行（size ≤ 2048）は細かく
            if   [ "${size}" -le 2048 ]; then freq=9999
            elif [ "${nb}" -le 64 ]; then freq=999; else freq=1999; fi
            [ "${P}" -ge 64 ] && freq=$(( freq / 2 ))
            timeout "${TIMEOUT}" perf record -k CLOCK_MONOTONIC -e "${PERF_EV}" -F "${freq}" -o "${pd}" -- "${cmd[@]}" \
                > "${raw}" 2> "${OUTDIR}/perf/${tag}.rec.txt" || ex=$? ;;
    esac
    local t gf
    read -r t gf < <(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print $3, $4; exit}' "${raw}" || true)
    case "${kind}" in
        perf|perftls|perftrace)
            local keep=0 ns=()
            [ "${round}" = 1 ] && keep=1
            # perftrace は毎回残し、時刻を ns で出す（タスクは nb 32 で 10 us 程度なので、既定の us では粗い）
            [ "${kind}" = perftrace ] && { keep=1; ns=(--ns); }
            perf script -i "${pd}" "${ns[@]}" --show-task-events -F comm,tid,time,ip,sym,symoff,dso 2> "${OUTDIR}/perf/${tag}.script.err" \
                | tee >( [ "${keep}" = 1 ] && gzip -c > "${OUTDIR}/perf/${tag}.script.gz" || cat > /dev/null ) \
                | python3 "${HERE}/reduce_perf.py" --shim "${sj}" --threads "${P}" --time "${t:-0}" --freq "${freq}" \
                      --out "${OUTDIR}/perf/${tag}" || echo "[warn] reduce 失敗: ${tag}" | tee -a "${OUTDIR}/run.log"
            rm -f "${pd}" ;;
    esac
    case "${kind}" in
        trace|tracetls|perftrace)
            if [ -f "${tp}.json" ]; then
                if python3 "${HERE}/check_trace.py" --prefix "${tp}" --size "${size}" --nb "${nb}" --ib "${ib}" \
                       --time "${t:-0}" --out "${tp}" > "${tp}.check.txt" 2>&1; then tok=1; else tok=0
                    echo "[warn] trace が理屈と合わない: ${tag}（$(head -1 "${tp}.check.txt")）" | tee -a "${OUTDIR}/run.log"; fi
                gzip -f "${tp}.bin"
            else tok=0; echo "[warn] trace の出力が無い: ${tag}" | tee -a "${OUTDIR}/run.log"; fi ;;
    esac
    [ "${ex}" -ne 0 ] && echo "[warn] 終了コード ${ex}: ${tag}" | tee -a "${OUTDIR}/run.log"
    echo "${round},${kind},${mode},${P},${size},${nb},${ib},${t:-},${gf:-},${freq},${oc1},${ld1},${ex},$(awk -v a="${t0}" -v b="${EPOCHREALTIME}" 'BEGIN {printf "%.2f", b - a}'),${tok}" >> "${CSV}"
    printf "r%d %-9s p%-3d size %5d nb %3d  %8s s  %8s GFlops  other_cpu %s%%  trace %s  (%d sec)\n" \
        "${round}" "${kind}" "${P}" "${size}" "${nb}" "${t:--}" "${gf:--}" "${oc1}" "${tok:--}" "${SECONDS}"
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
echo "===== end (${SECONDS} sec) =====" | tee -a "${OUTDIR}/run.log"
hpc_snapshot "終了" | tee -a "${OUTDIR}/meta.txt"
echo "[完了] ${OUTDIR}（ディレクトリごと devbox-lab の ~/Download/epyc/ に持ち帰る。perf.data は消してある）"
