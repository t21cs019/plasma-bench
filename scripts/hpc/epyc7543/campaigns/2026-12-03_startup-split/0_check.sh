#!/usr/bin/env bash
# =============================================================================
# 0_check.sh — 流す前の確かめ（計測ではない。1 分ほど。何も変えない。shim の .so を作るだけ）
#
#   0. bench-gomp の取り直し（run_size.sh）が動いていないこと（results/bench-gomp/.lock を取る。取れなければ止める）
#   1. 他のユーザーの CPU（いまの値。> 100% なら流さない）
#   2. plasmatest が gomp のもの（~/Library/plasma、~/Library/openblas、libgomp）で、legacy・libiomp5・MKL を読まないこと
#   3. libplasma.so に GOMP_parallel と omp_get_wtime の JUMP_SLOT があること（＝LD_PRELOAD で横取りできる）
#   4. rgshim.so を作り、p = P（既定 4）・size 1024 で warm none・thr・thrmalloc を 1 回ずつ。
#      jsonl の region が区間の終わりまでに none で 3・thr／thrmalloc で 4、最初の領域の nthr が P、found_parallel・found_wtime が 1
#   5. OMP_DISPLAY_AFFINITY=true の 1 回で、スレッドが 1 コアずつに固定されること（p = P と AFF_P（既定 32））
#   最後が「[完了] NG なし」ならよい。[NG] が1つでもあれば止めてユーザーに伝える。
#   実行：cd ~/Workspace/plasma-bench && bash $S/0_check.sh   → results/startup-split_check_<時刻>/log.txt
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MACHINE=epyc7543
PB="${PLASMA_BENCH:-$PWD}"
P=${P:-4}
AFF_P=${AFF_P:-32}
NB=${NB:-192}
IB=${IB:-48}
OUT="${PB}/results/startup-split_check_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"
hpc_setup
L="${HOME}/Library"
PT="${L}/plasma/bin/plasmatest"
NG=0
ok() { echo "[ok] $*"; }
ng() { echo "[NG] $*"; NG=$((NG+1)); }
echo "# $(date '+%F %T') host=$(hostname) branch=$(git -C "${REPO}" branch --show-current) $(git -C "${REPO}" rev-parse --short HEAD)"

echo; echo "## 0. bench-gomp の取り直しが動いていないか"
LOCK_ROOT="${PB}/results/bench-gomp"
if [ -d "${LOCK_ROOT}" ]; then
    exec 9> "${LOCK_ROOT}/.lock"
    if flock -n 9; then ok "run_size.sh は動いていない（ロックを取った。この確かめのあいだは run_size.sh も始まらない）"
    else ng "run_size.sh が動いている（${LOCK_ROOT}/.lock）。size の区切りまで待つ"; echo "[止める]"; exit 1; fi
else
    echo "（${LOCK_ROOT} が無い。bench-gomp をまだ流していない）"
fi
[ -z "${LD_PRELOAD:-}" ] && ok "LD_PRELOAD は空" || ng "LD_PRELOAD=${LD_PRELOAD} が設定されている"

echo; echo "## 1. 他のユーザーの CPU（いまの値、期待：100 以下）"
OCPY="${HERE}/../2026-12-02_bench-gomp/other_cpu.py"
if [ -f "${OCPY}" ]; then oc_line=$(python3 "${OCPY}" 2); else oc_line=$(ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me {s+=$2} END{printf "%.0f", s+0}'); fi
oc=${oc_line%% *}
echo "other_users_cpu_pct=${oc_line}"; ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
[ "${oc}" -le 100 ] && ok "他のユーザー ${oc}%" || ng "他のユーザーの CPU が ${oc}%（流さない）"

echo; echo "## 2. plasmatest（期待：~/Library/plasma・~/Library/openblas・libgomp だけ）"
[ -x "${PT}" ] || { ng "${PT} が無い"; echo "[止める]"; exit 1; }
echo "plasmatest md5 $(md5sum "${PT}" | cut -d' ' -f1)"
cat "${L}/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
LDD=$(ldd "${PT}")
grep -E 'plasma|openblas|gomp|iomp|mkl|not found' <<< "${LDD}"
grep -qE 'legacy|iomp5|mkl|not found' <<< "${LDD}" && ng "legacy・libiomp5・MKL を読む、または見つからない" || ok "legacy・libiomp5・MKL なし"
grep -E 'libplasma' <<< "${LDD}" | grep -v "${L}/plasma/lib/" > /dev/null && ng "libplasma が ~/Library/plasma/lib の外" || ok "libplasma は ~/Library/plasma/lib"
grep -E 'libopenblas' <<< "${LDD}" | grep -v "${L}/openblas/lib/" > /dev/null && ng "libopenblas が ~/Library/openblas/lib の外" || ok "libopenblas は ~/Library/openblas/lib"
grep -q libgomp <<< "${LDD}" && ok "libgomp" || ng "libgomp を読まない"

echo; echo "## 3. 横取りできるか（libplasma.so の JUMP_SLOT）"
LP=$(readlink -f "$(awk '/libplasma\.so/ {print $3; exit}' <<< "${LDD}")")
echo "libplasma.so: ${LP}  md5 $(md5sum "${LP}" | cut -d' ' -f1)"
RELOC=$(objdump -R "${LP}")
for s in GOMP_parallel omp_get_wtime; do
    grep -E "JUMP_SLOT +${s}(@|$)" <<< "${RELOC}" && ok "JUMP_SLOT ${s}" || ng "${s} の JUMP_SLOT が無い（横取りできない）"
done

echo; echo "## 4. rgshim を作り、p = ${P}・size 1024 で warm ごとに 1 回"
SO="${HERE}/shim/rgshim.so"
gcc -O2 -Wall -fPIC -shared -o "${SO}" "${HERE}/shim/rgshim.c" -ldl -lpthread && ok "build rgshim.so（md5 $(md5sum "${SO}" | cut -d' ' -f1)）" || ng "build rgshim.so"
hpc_select_nodes "${P}"
hpc_set_cond close bind
MB=$(( (NB + IB * NB) * 8 ))
for w in none thr thrmalloc; do
    jl="${OUT}/rg_${w}_p${P}.jsonl"
    OMP_NUM_THREADS="${P}" numactl "${NUMACTL_ARGS[@]}" env -u OMP_WAIT_POLICY -u GOMP_SPINCOUNT LD_PRELOAD="${SO}" RGSHIM_OUT="${jl}" \
        RGSHIM_WARM="${w}" RGSHIM_MALLOC_BYTES="${MB}" "${PT}" dgeqrf --dim=1024x1024 --nb="${NB}" --ib="${IB}" --test=y \
        > "${OUT}/rg_${w}_p${P}.raw.txt" 2>&1 9>&-
    t=$(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print $3; exit}' "${OUT}/rg_${w}_p${P}.raw.txt")
    grep -q 'pass' "${OUT}/rg_${w}_p${P}.raw.txt" || ng "検算が pass でない（warm ${w}）"
    echo "warm ${w}: Time=${t:-?}"
    python3 "${HERE}/check_rg.py" one --jsonl "${jl}" --warm "${w}" --p "${P}" ${t:+--time "${t}"} \
        && ok "region（warm ${w}）" || ng "region が期待と違う（warm ${w}）"
    head -1 "${jl}" 2>/dev/null
done

echo; echo "## 5. 固定（OMP_DISPLAY_AFFINITY=true の 1 回）"
for p in $(printf '%s\n' "${P}" "${AFF_P}" | sort -nu); do
    if [ "${p}" -gt "$(nproc)" ]; then echo "（p = ${p} はこの機械のコア $(nproc) を超えるので飛ばす）"; continue; fi
    hpc_select_nodes "${p}"
    hpc_set_cond close bind
    echo "p = ${p}: OMP_PLACES=${OMP_PLACES:-} OMP_PROC_BIND=${OMP_PROC_BIND:-} numactl ${NUMACTL_ARGS[*]}"
    hpc_check_cores "${p}"
    ( hpc_check_affinity "${p}" close "${OUT}/affinity_p${p}.txt" ) 9>&- && ok "p = ${p} は 1 コアずつに固定" || ng "p = ${p} の固定（${OUT}/affinity_p${p}.txt）"
    grep '^AFFINITY level=1 ' "${OUT}/affinity_p${p}.txt" | head -4
done

echo; echo "## 6. 空き"
df -h "${PB}" | tail -1
echo
[ "${NG}" = 0 ] && echo "[完了] NG なし。次は 2_estimate.sh" || echo "[止める] NG が ${NG} 個。ユーザーに伝える"
