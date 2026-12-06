#!/usr/bin/env bash
# =============================================================================
# 1_run.sh — 不老・弐（p = 192）で、計時区間の始めを並列領域ごとに分けて測る。スレッド固定あり・なし（2026-12-07）
#
#   EPYC 7543 の startup-split（epyc7543/campaigns/2026-12-03_startup-split/1_run.sh）を不老・弐に写した。
#   shim（rgshim.c）と check_rg.py は EPYC のディレクトリのものをそのまま使う（RG_DIR）。違うところ：
#     * MACHINE=flow。ジョブ（t1-single、1 ノード占有）の中で流す。bench-gomp のロックは無い
#     * スレッドの固定を条件に入れた：close（OMP_PLACES=cores OMP_PROC_BIND=close。11-10 の本番スイープと同じ）と
#       none（OMP_* を外す。10-31 の A/B テストの none と同じ）。numactl はどちらも --cpunodebind=0-3 --membind=0-3
#     * p は 192 だけ、size 1024 だけ。待ち方は既定（OMP_WAIT_POLICY は unset）だけ
#
#   条件（1 巡）：kind（固定 × 計時の前に温めるか × shim）
#     none-def         close  warm none       rgshim あり
#     tm-def           close  warm thrmalloc  rgshim あり（①スレッドの生成と②各スレッドの最初の malloc を区間の外に出す）
#     noshim           close  −               shim なし（本番スイープと同じ形。shim の影響の照合）
#     none-def-nobind  none   warm none       rgshim あり
#     tm-def-nobind    none   warm thrmalloc  rgshim あり
#     noshim-nobind    none   −               shim なし
#   6 条件 × ROUNDS 巡（既定 50）＝ 300 プロセス。巡ごとに条件の順を入れ替える（awk の srand(巡の番号)）
#
#   使い方：job.sh の中から呼ぶ（cd ~/Workspace/plasma-bench して MACHINE=flow bash $S/1_run.sh）
#   変数（既定）：P（192） SIZE（1024） NB（192） IB（48） ROUNDS（50） TIMEOUT（300 秒） TAG（startup-split-flow）
#   結果：results/<TAG>_<時刻>/
#     runs.csv  raw/<tag>.txt  rg/<tag>.jsonl  meta.txt  affinity_<bind>.txt  run.log  loop_sec.txt  expect.txt  after.txt
#     runs.csv の列：round,kind,bind,p,size,nb,ib,warm,wait,Time_sec,GFlops,other_cpu_before,load1_before,exit,elapsed_sec,
#                    time2_sec（空）,rg_ok（check_rg.py one の結果。noshim は空）,tag
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MACHINE=flow
PB="${PLASMA_BENCH:-$PWD}"
RG_DIR="$(cd "${HERE}/../../../epyc7543/campaigns/2026-12-03_startup-split" && pwd)"
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"

P=${P:-192}
SIZE=${SIZE:-1024}
NB=${NB:-192}
IB=${IB:-48}
ROUNDS=${ROUNDS:-50}
TIMEOUT=${TIMEOUT:-300}
TAG=${TAG:-startup-split-flow}
MALLOC_BYTES=$(( (NB + IB * NB) * 8 ))   # PLASMA の作業領域と同じ大きさ（nb 192・ib 48 で 75264）

[ -z "${LD_PRELOAD:-}" ] || { echo "[ERROR] LD_PRELOAD=${LD_PRELOAD} が設定されている。外してから流す"; exit 1; }
hpc_setup

# --- plasmatest（~/Library/plasma・~/Library/openblas・libgomp。11-24 の tau-cause と同じもの）------------
L="${HOME}/Library"
PLASMA_TEST="${L}/plasma/bin/plasmatest"
export PLASMA_TEST
LDD=$(ldd "${PLASMA_TEST}")
lib_ng=""
grep -qE 'legacy|iomp5|mkl|not found' <<< "${LDD}" && lib_ng="legacy・libiomp5・MKL を読む、または見つからないライブラリがある"
grep -E 'libplasma' <<< "${LDD}" | grep -qv "${L}/plasma/lib/" && lib_ng="libplasma が ~/Library/plasma/lib の外"
grep -E 'libopenblas' <<< "${LDD}" | grep -qv "${L}/openblas/lib/" && lib_ng="libopenblas が ~/Library/openblas/lib の外"
grep -q 'libgomp' <<< "${LDD}" || lib_ng="libgomp を読まない"
[ -n "${lib_ng}" ] && { echo "[ERROR] ${PLASMA_TEST}: ${lib_ng}。止めてユーザーに伝える"; exit 1; }
LP=$(readlink -f "$(awk '/libplasma\.so/ {print $3; exit}' <<< "${LDD}")")
RELOC=$(objdump -R "${LP}")
for s in GOMP_parallel omp_get_wtime; do
    grep -qE "JUMP_SLOT +${s}(@|$)" <<< "${RELOC}" \
        || { echo "[ERROR] ${LP} に ${s} の JUMP_SLOT が無い（横取りできない）。止めてユーザーに伝える"; exit 1; }
done

# --- shim（0_check.sh が作ったもの。無ければ作る）--------------------------------
SO="${RG_DIR}/shim/rgshim.so"
if [ ! -f "${SO}" ] || [ "${RG_DIR}/shim/rgshim.c" -nt "${SO}" ]; then
    gcc -O2 -Wall -fPIC -shared -o "${SO}" "${RG_DIR}/shim/rgshim.c" -ldl -lpthread
fi

# 1 ノード占有なので待たない。記録だけ（他のユーザーのプロセスの CPU の合計 %）
other_cpu() { ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me && $1!="root" {s+=$2} END{printf "%.0f", s+0}'; }

# --- 条件（1 巡ぶん）："kind bind warm shim" ----------------------------------------
CONDS=(
    "none-def close none 1"
    "tm-def close thrmalloc 1"
    "noshim close - 0"
    "none-def-nobind none none 1"
    "tm-def-nobind none thrmalloc 1"
    "noshim-nobind none - 0"
)
NC=${#CONDS[@]}
NSHIM=4

OUTDIR="results/${TAG}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUTDIR}/raw" "${OUTDIR}/rg"
CSV="${OUTDIR}/runs.csv"
echo "round,kind,bind,p,size,nb,ib,warm,wait,Time_sec,GFlops,other_cpu_before,load1_before,exit,elapsed_sec,time2_sec,rg_ok,tag" > "${CSV}"
{ echo "rows=$(( NC * ROUNDS ))"; echo "jsonl=$(( NSHIM * ROUNDS ))"; echo "p_big=${P}"; echo "size=${SIZE}"; } > "${OUTDIR}/expect.txt"

hpc_select_nodes "${P}"
hpc_set_cond close bind
hpc_meta > "${OUTDIR}/meta.txt"
LIB=$(readlink -f "$(awk '/libopenblas/ {print $3}' <<< "${LDD}")")
{
    echo
    echo "# === 計測条件 ==="
    echo "P=${P} SIZE=${SIZE} NB=${NB} IB=${IB} ROUNDS=${ROUNDS} TAG=${TAG} MALLOC_BYTES=${MALLOC_BYTES}"
    echo "条件（1 巡 ${NC} 個。kind bind warm shim）:"; printf '  %s\n' "${CONDS[@]}"
    echo "固定: close = OMP_PLACES=cores OMP_PROC_BIND=close、none = OMP_PLACES・OMP_PROC_BIND を外す。OPENBLAS_NUM_THREADS=${OPENBLAS_NUM_THREADS}、OMP_WAIT_POLICY・GOMP_SPINCOUNT は unset"
    echo "numactl ${NUMACTL_ARGS[*]}（close・none 共通）"
    echo "branch: $(git -C "${REPO}" branch --show-current 2>/dev/null) $(git -C "${REPO}" rev-parse --short HEAD 2>/dev/null)"
    echo "PBS_JOBID=${PBS_JOBID:-} host=$(hostname)"
    echo "plasmatest md5: $(md5sum "${PLASMA_TEST}" | cut -d' ' -f1)"
    cat "${L}/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
    echo "libplasma: ${LP}"; md5sum "${LP}"
    grep -E 'JUMP_SLOT +(GOMP_parallel|omp_get_wtime)' <<< "${RELOC}"
    echo "libgomp: $(readlink -f "$(awk '/libgomp/ {print $3}' <<< "${LDD}")")"
    echo "THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"
    echo "libopenblas: ${LIB}"; md5sum "${LIB}"
    echo "rgshim md5: $(md5sum "${SO}" | cut -d' ' -f1)"
} >> "${OUTDIR}/meta.txt"
NARGS="${NUMACTL_ARGS[*]}"
hpc_check_cores "${P}" | tee -a "${OUTDIR}/meta.txt"
hpc_check_affinity "${P}" close "${OUTDIR}/affinity_close.txt" | tee -a "${OUTDIR}/meta.txt"
( unset OMP_PLACES OMP_PROC_BIND; hpc_check_affinity "${P}" none "${OUTDIR}/affinity_none.txt" ) | tee -a "${OUTDIR}/meta.txt"
echo "output: ${OUTDIR}"
hpc_snapshot "開始" | tee -a "${OUTDIR}/meta.txt"

# 1 プロセス。$1=round、$2 以降 = 条件の 1 行
run_one() {
    local round=$1 kind=$2 bind=$3 warm=$4 shim=$5
    local tag="${kind}_p${P}_s${SIZE}_r${round}"
    local raw="${OUTDIR}/raw/${tag}.txt" jl="${OUTDIR}/rg/${tag}.jsonl"
    local ex=0 t0 ld1 oc rgok="" t="" gf="" t2=""
    oc=$(other_cpu)
    ld1=$(cut -d' ' -f1 /proc/loadavg)
    read -r -a NUMACTL_ARGS <<< "${NARGS}"
    # OMP_NUM_THREADS は export しない（このシェルに残すと、nproc などがその値を読む）
    local -a ev=(-u LD_PRELOAD -u OMP_WAIT_POLICY -u GOMP_SPINCOUNT -u RGSHIM_OUT -u RGSHIM_WARM -u OMP_PLACES -u OMP_PROC_BIND OMP_NUM_THREADS="${P}")   # env は -u を先に
    [ "${bind}" = close ] && ev+=(OMP_PLACES=cores OMP_PROC_BIND=close)
    [ "${shim}" = 1 ] && ev+=(LD_PRELOAD="${SO}" RGSHIM_OUT="${jl}" RGSHIM_WARM="${warm}" RGSHIM_MALLOC_BYTES="${MALLOC_BYTES}")
    t0=${EPOCHREALTIME}
    timeout "${TIMEOUT}" numactl "${NUMACTL_ARGS[@]}" env "${ev[@]}" "${PLASMA_TEST}" \
        dgeqrf --dim="${SIZE}x${SIZE}" --nb="${NB}" --ib="${IB}" --test=y > "${raw}" 2>&1 || ex=$?
    local el
    el=$(awk -v a="${t0}" -v b="${EPOCHREALTIME}" 'BEGIN {printf "%.2f", b - a}')
    read -r t gf < <(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print $3, $4; exit}' "${raw}" || true)
    grep -q 'FAILED' "${raw}" && echo "[warn] 検算が FAILED: ${tag}" | tee -a "${OUTDIR}/run.log"
    [ "${ex}" -ne 0 ] && echo "[warn] 終了コード ${ex}: ${tag}" | tee -a "${OUTDIR}/run.log"
    if [ "${shim}" = 1 ]; then
        if python3 "${RG_DIR}/check_rg.py" one --jsonl "${jl}" --warm "${warm}" --p "${P}" ${t:+--time "${t}"} \
               > "${OUTDIR}/rg/${tag}.check.txt" 2>&1; then rgok=1
        else rgok=0; echo "[warn] rg が期待と違う: ${tag}（$(head -1 "${OUTDIR}/rg/${tag}.check.txt")）" | tee -a "${OUTDIR}/run.log"; fi
    fi
    echo "${round},${kind},${bind},${P},${SIZE},${NB},${IB},${warm},def,${t},${gf},${oc},${ld1},${ex},${el},${t2},${rgok},${tag}" >> "${CSV}"
    printf "r%-2d %-16s %8s s  %8s GFlops  rg %s  (%d sec)\n" "${round}" "${kind}" "${t:--}" "${gf:--}" "${rgok:--}" "${SECONDS}"
}

echo "===== start（条件 ${NC} × ${ROUNDS} 巡 ＝ $(( NC * ROUNDS )) プロセス）=====" | tee -a "${OUTDIR}/run.log"
SECONDS=0
for round in $(seq 1 "${ROUNDS}"); do
    mapfile -t ORDER < <(printf '%s\n' "${CONDS[@]}" | awk -v s="${round}" 'BEGIN {srand(s)} {printf "%.9f\t%s\n", rand(), $0}' | sort -k1,1 | cut -f2-)
    for c in "${ORDER[@]}"; do
        # shellcheck disable=SC2086
        run_one "${round}" ${c}
    done
    echo "--- round ${round} 終わり（${SECONDS} 秒）: $(uptime) ---" | tee -a "${OUTDIR}/run.log"
done
LOOP=${SECONDS}
echo "${LOOP}" > "${OUTDIR}/loop_sec.txt"
echo "===== end (${LOOP} sec) =====" | tee -a "${OUTDIR}/run.log"
hpc_snapshot "終了" | tee -a "${OUTDIR}/meta.txt"
python3 "${RG_DIR}/check_rg.py" after --dir "${OUTDIR}" 2>&1 | tee "${OUTDIR}/after.txt" || true
echo "[完了] ${OUTDIR}（TASK.md 4 節の表は after.txt）"
