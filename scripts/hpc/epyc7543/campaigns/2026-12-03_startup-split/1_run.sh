#!/usr/bin/env bash
# =============================================================================
# 1_run.sh — 計時区間の始めを並列領域ごとに分けて測る（2026-12-03_startup-split。TASK.md §2）
#
#   形は 2026-12-02_qr-gomp/1_run.sh を写した。違うところ：
#     * LD_PRELOAD は shim/rgshim.so だけ（noshim は無し）。1 回の計測 ＝ 1 プロセス
#     * plasmatest は --test=y（bench-gomp と同じ。検算は区間の後）。rep2 だけ --repeat=2
#     * スレッドは固定する（OMP_PLACES=cores OMP_PROC_BIND=close。bench-gomp の取り直しは固定なしだが、ここは固定あり）
#     * 巡（round）ごとに全条件を 1 回ずつ、条件の順を巡ごとに入れ替える（awk の srand(巡の番号)）
#     * bench-gomp の取り直しと同時に流さない：results/bench-gomp/.lock を取る（run_size.sh と同じロック）。
#       取れなければ止める。取っているあいだは run_size.sh も始まらない
#     * 他のユーザーの CPU は bench-gomp の other_cpu.py（いまの値）で、1 プロセスごとに 0.2 秒で見る
#
#   条件（1 巡）：
#     none-def・thr-def・tm-def・none-act・thr-act・tm-act × p（P_LIST）× size SIZE
#     同じ 6 種類 × p P_BIG × size SIZE_BIG（SIZE_BIG を空にすると外す）
#     rep2（warm none、待ち方 unset、--repeat=2）と noshim（shim なし）× p P_BIG × size SIZE
#     既定で 18 ＋ 6 ＋ 1 ＋ 1 ＝ 26 プロセス、30 巡で 780
#
#   使い方（plasma-bench の直下で。tmux の中で）：bash $S/1_run.sh
#   変数（既定）：P_LIST（8 16 32） P_BIG（32） SIZE（1024） SIZE_BIG（4096） NB（192） IB（48） ROUNDS（30）
#     TIMEOUT（300 秒） MAX_OTHER_CPU（100） FORCE（0） TAG（startup-split。試走は 2_estimate.sh が startup-split-trial にする）
#     devbox の試し：P_LIST=4 P_BIG=4 SIZE_BIG=2048 ROUNDS=1
#   結果：results/<TAG>_<時刻>/
#     runs.csv  raw/<tag>.txt  rg/<tag>.jsonl  meta.txt  affinity_p*.txt  run.log  loop_sec.txt  expect.txt  after.txt
#     runs.csv の列：round,kind,p,size,nb,ib,warm,wait,Time_sec,GFlops,other_cpu_before,load1_before,exit,elapsed_sec,
#                    time2_sec（rep2 の 2 回目の Time）,rg_ok（check_rg.py one の結果。noshim は空）,tag
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MACHINE=epyc7543
PB="${PLASMA_BENCH:-$PWD}"
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"

P_LIST=${P_LIST:-"8 16 32"}
P_BIG=${P_BIG:-32}
SIZE=${SIZE:-1024}
SIZE_BIG=${SIZE_BIG-4096}
NB=${NB:-192}
IB=${IB:-48}
ROUNDS=${ROUNDS:-30}
TIMEOUT=${TIMEOUT:-300}
MAX_OTHER_CPU=${MAX_OTHER_CPU:-100}
FORCE=${FORCE:-0}
TAG=${TAG:-startup-split}
MALLOC_BYTES=$(( (NB + IB * NB) * 8 ))   # PLASMA の作業領域と同じ大きさ（nb 192・ib 48 で 75264）

[ -z "${LD_PRELOAD:-}" ] || { echo "[ERROR] LD_PRELOAD=${LD_PRELOAD} が設定されている。外してから流す"; exit 1; }
hpc_setup

# --- bench-gomp の取り直しと同時に流さない（同じロックを取る）-------------------------
LOCK_ROOT="${PB}/results/bench-gomp"
if [ -d "${LOCK_ROOT}" ]; then
    exec 9> "${LOCK_ROOT}/.lock"
    flock -n 9 || { echo "[ERROR] bench-gomp の run_size.sh（または別の計測）が動いている（${LOCK_ROOT}/.lock）。size の区切りまで待つ"; exit 1; }
    echo "[ok] ${LOCK_ROOT}/.lock を取った（このあいだ run_size.sh は始まらない。status.sh は「あり」と出す）"
else
    echo "[note] ${LOCK_ROOT} が無い（bench-gomp をまだ流していない）。ロックは取らない"
fi

# --- gomp の plasmatest だけを使う --------------------------------------------
L="${HOME}/Library"
PLASMA_TEST="${L}/plasma/bin/plasmatest"
export PLASMA_TEST
CONFIG="${CONFIG}_gomp"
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

# --- shim のビルド ------------------------------------------------------------
SO="${HERE}/shim/rgshim.so"
if [ ! -f "${SO}" ] || [ "${HERE}/shim/rgshim.c" -nt "${SO}" ]; then
    gcc -O2 -Wall -fPIC -shared -o "${SO}" "${HERE}/shim/rgshim.c" -ldl -lpthread
fi

OCPY="${HERE}/../2026-12-02_bench-gomp/other_cpu.py"
# 出力：合計 %（整数）。$1 = 測る間隔（秒）
other_cpu() {
    if [ -f "${OCPY}" ]; then python3 "${OCPY}" "$1" | awk '{print $1}'
    else ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me {s+=$2} END{printf "%.0f", s+0}'; fi
}
# 他のユーザーの CPU が上限を超えていたら、下がるまで待つ（60 秒ごと、30 分まで）。超えたままなら止める
OC=0
wait_quiet() {
    local i
    OC=$(other_cpu 0.2)
    [ "${OC}" -le "${MAX_OTHER_CPU}" ] && return 0
    [ "${FORCE}" = 1 ] && return 0
    for i in $(seq 0 30); do
        OC=$(other_cpu 2)
        [ "${OC}" -le "${MAX_OTHER_CPU}" ] && return 0
        [ "${i}" = 0 ] && { echo "[wait] 他のユーザーの CPU が ${OC}%（上限 ${MAX_OTHER_CPU}%）。下がるまで待つ" | tee -a "${OUTDIR:-.}/run.log"
                            ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6; }
        [ "${i}" -lt 30 ] && sleep 60
    done
    echo "[ERROR] 他のユーザーの CPU が 30 分 ${MAX_OTHER_CPU}% を超えたまま（${OC}%）。止める。ユーザーに伝える" | tee -a "${OUTDIR:-.}/run.log"
    exit 1
}
oc=$(other_cpu 2)
if [ "${oc}" -gt "${MAX_OTHER_CPU}" ] && [ "${FORCE}" != 1 ]; then
    echo "[ERROR] 他のユーザーの CPU 使用率の合計が ${oc}%（上限 ${MAX_OTHER_CPU}%）。共用機なので流さない。ユーザーに伝える"
    ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
    exit 1
fi

# --- 条件（1 巡ぶん）："kind warm wait p size repeat shim" ---------------------------
short_of() { case "$1" in none) echo none ;; thr) echo thr ;; thrmalloc) echo tm ;; esac; }
CONDS=()
for p in ${P_LIST}; do
    for wt in def act; do for w in none thr thrmalloc; do CONDS+=("$(short_of "${w}")-${wt} ${w} ${wt} ${p} ${SIZE} 1 1"); done; done
done
if [ -n "${SIZE_BIG}" ]; then
    for wt in def act; do for w in none thr thrmalloc; do CONDS+=("$(short_of "${w}")-${wt} ${w} ${wt} ${P_BIG} ${SIZE_BIG} 1 1"); done; done
fi
CONDS+=("rep2 none def ${P_BIG} ${SIZE} 2 1" "noshim - def ${P_BIG} ${SIZE} 1 0")
NC=${#CONDS[@]}

OUTDIR="results/${TAG}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUTDIR}/raw" "${OUTDIR}/rg"
CSV="${OUTDIR}/runs.csv"
echo "round,kind,p,size,nb,ib,warm,wait,Time_sec,GFlops,other_cpu_before,load1_before,exit,elapsed_sec,time2_sec,rg_ok,tag" > "${CSV}"
{ echo "rows=$(( NC * ROUNDS ))"; echo "jsonl=$(( (NC - 1) * ROUNDS ))"; echo "p_big=${P_BIG}"; echo "size=${SIZE}"; } > "${OUTDIR}/expect.txt"

ALL_P=$(printf '%s\n' ${P_LIST} "${P_BIG}" | sort -nu | tr '\n' ' ')
MAX_P=$(printf '%s\n' ${ALL_P} | tail -n 1)
hpc_select_nodes "${MAX_P}"
hpc_set_cond close bind
hpc_meta > "${OUTDIR}/meta.txt"
LIB=$(readlink -f "$(awk '/libopenblas/ {print $3}' <<< "${LDD}")")
{
    echo
    echo "# === 計測条件 ==="
    echo "P_LIST=${P_LIST} P_BIG=${P_BIG} SIZE=${SIZE} SIZE_BIG=${SIZE_BIG} NB=${NB} IB=${IB} ROUNDS=${ROUNDS} TAG=${TAG} MALLOC_BYTES=${MALLOC_BYTES}"
    echo "条件（1 巡 ${NC} 個）:"; printf '  %s\n' "${CONDS[@]}"
    echo "固定: OMP_PLACES=cores OMP_PROC_BIND=close（hpc_set_cond close bind）、OPENBLAS_NUM_THREADS=${OPENBLAS_NUM_THREADS}、GOMP_SPINCOUNT は unset"
    echo "branch: $(git -C "${REPO}" branch --show-current 2>/dev/null) $(git -C "${REPO}" rev-parse --short HEAD 2>/dev/null)"
    echo "plasmatest md5: $(md5sum "${PLASMA_TEST}" | cut -d' ' -f1)"
    cat "${L}/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
    echo "libplasma: ${LP}"; md5sum "${LP}"
    grep -E 'JUMP_SLOT +(GOMP_parallel|omp_get_wtime)' <<< "${RELOC}"
    echo "THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"
    echo "libopenblas: ${LIB}"; md5sum "${LIB}"
    echo "rgshim md5: $(md5sum "${SO}" | cut -d' ' -f1)"
} >> "${OUTDIR}/meta.txt"
declare -A NARGS   # p ごとの numactl の引数（1 プロセスごとに lscpu・ldd を呼ばないよう、先に決めておく）
for P in ${ALL_P}; do
    hpc_select_nodes "${P}"
    hpc_set_cond close bind
    NARGS[${P}]="${NUMACTL_ARGS[*]}"
    hpc_check_cores "${P}" | tee -a "${OUTDIR}/meta.txt"
    hpc_check_affinity "${P}" close "${OUTDIR}/affinity_p${P}.txt" | tee -a "${OUTDIR}/meta.txt"
done
echo "output: ${OUTDIR}"
hpc_snapshot "開始" | tee -a "${OUTDIR}/meta.txt"

# 1 プロセス。$1=round、$2 以降 = 条件の 1 行
run_one() {
    local round=$1 kind=$2 warm=$3 wt=$4 P=$5 size=$6 rep=$7 shim=$8
    local tag="${kind}_p${P}_s${size}_r${round}"
    local raw="${OUTDIR}/raw/${tag}.txt" jl="${OUTDIR}/rg/${tag}.jsonl"
    local ex=0 t0 ld1 rgok="" t="" gf="" t2=""
    wait_quiet
    ld1=$(cut -d' ' -f1 /proc/loadavg)
    read -r -a NUMACTL_ARGS <<< "${NARGS[${P}]}"   # OMP_PLACES=cores OMP_PROC_BIND=close は hpc_set_cond が export 済み
    # OMP_NUM_THREADS は export しない（このシェルに残すと、nproc などがその値を読む）
    local -a ev=(-u LD_PRELOAD -u OMP_WAIT_POLICY -u GOMP_SPINCOUNT -u RGSHIM_OUT -u RGSHIM_WARM OMP_NUM_THREADS="${P}")   # env は -u を先に
    [ "${wt}" = act ] && ev+=(OMP_WAIT_POLICY=active)
    [ "${shim}" = 1 ] && ev+=(LD_PRELOAD="${SO}" RGSHIM_OUT="${jl}" RGSHIM_WARM="${warm}" RGSHIM_MALLOC_BYTES="${MALLOC_BYTES}")
    local -a args=(dgeqrf --dim="${size}x${size}" --nb="${NB}" --ib="${IB}" --test=y)
    [ "${rep}" -gt 1 ] && args+=(--repeat="${rep}")
    t0=${EPOCHREALTIME}
    timeout "${TIMEOUT}" numactl "${NUMACTL_ARGS[@]}" env "${ev[@]}" "${PLASMA_TEST}" "${args[@]}" > "${raw}" 2>&1 9>&- || ex=$?
    local el
    el=$(awk -v a="${t0}" -v b="${EPOCHREALTIME}" 'BEGIN {printf "%.2f", b - a}')
    read -r t gf t2 < <(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {n++; if (n == 1) {a = $3; g = $4} else if (n == 2) b = $3}
                             END {print a, g, b}' "${raw}" || true)
    grep -q 'FAILED' "${raw}" && echo "[warn] 検算が FAILED: ${tag}" | tee -a "${OUTDIR}/run.log"
    [ "${ex}" -ne 0 ] && echo "[warn] 終了コード ${ex}: ${tag}" | tee -a "${OUTDIR}/run.log"
    if [ "${shim}" = 1 ]; then
        if python3 "${HERE}/check_rg.py" one --jsonl "${jl}" --warm "${warm}" --p "${P}" --repeat "${rep}" ${t:+--time "${t}"} \
               > "${OUTDIR}/rg/${tag}.check.txt" 2>&1; then rgok=1
        else rgok=0; echo "[warn] rg が期待と違う: ${tag}（$(head -1 "${OUTDIR}/rg/${tag}.check.txt")）" | tee -a "${OUTDIR}/run.log"; fi
    fi
    echo "${round},${kind},${P},${size},${NB},${IB},${warm},${wt},${t},${gf},${OC},${ld1},${ex},${el},${t2},${rgok},${tag}" >> "${CSV}"
    printf "r%-2d %-8s p%-3d size %5d  %8s s  %8s GFlops  other_cpu %s%%  rg %s  (%d sec)\n" \
        "${round}" "${kind}" "${P}" "${size}" "${t:--}" "${gf:--}" "${OC}" "${rgok:--}" "${SECONDS}"
}

echo "===== start（条件 ${NC} × ${ROUNDS} 巡 ＝ $(( NC * ROUNDS )) プロセス）=====" | tee -a "${OUTDIR}/run.log"
SECONDS=0
for round in $(seq 1 "${ROUNDS}"); do
    mapfile -t ORDER < <(printf '%s\n' "${CONDS[@]}" | awk -v s="${round}" 'BEGIN {srand(s)} {printf "%.9f\t%s\n", rand(), $0}' | sort -k1,1 | cut -f2-)
    for c in "${ORDER[@]}"; do
        # shellcheck disable=SC2086
        run_one "${round}" ${c}
    done
    echo "--- round ${round} 終わり（${SECONDS} 秒）: $(uptime) / other_cpu=$(other_cpu 2)% ---" | tee -a "${OUTDIR}/run.log"
done
LOOP=${SECONDS}
echo "${LOOP}" > "${OUTDIR}/loop_sec.txt"
echo "===== end (${LOOP} sec) =====" | tee -a "${OUTDIR}/run.log"
hpc_snapshot "終了" | tee -a "${OUTDIR}/meta.txt"
python3 "${HERE}/check_rg.py" after --dir "${OUTDIR}" 2>&1 | tee "${OUTDIR}/after.txt" || true
echo "[完了] ${OUTDIR}（TASK.md 3.4 の表は after.txt。zip にして devbox-lab の ~/Download/epyc/ に持ち帰る）"
