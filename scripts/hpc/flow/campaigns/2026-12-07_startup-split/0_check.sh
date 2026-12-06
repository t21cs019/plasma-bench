#!/usr/bin/env bash
# =============================================================================
# 0_check.sh — 本番の前の確かめ（job.sh が最初に流す。1〜2 分。計測ではない）
#
#   1. plasmatest が ~/Library/plasma・~/Library/openblas・libgomp のもので、legacy・libiomp5・MKL を読まないこと
#   2. libplasma.so に GOMP_parallel と omp_get_wtime の JUMP_SLOT があること（＝LD_PRELOAD で横取りできる）
#   3. rgshim.so を作り（EPYC の startup-split の shim をそのまま使う）、p = P（192）・size 1024 で
#      固定 close・none × warm none・thrmalloc を 1 回ずつ。check_rg.py one が ok（region の数、最初の領域の nthr = P）
#   4. 固定 close で 192 本のスレッドが 1 コアずつに固定されること。none は記録だけ
#   最後が「[完了] NG なし」なら終了コード 0。NG があれば 1（job.sh は本番を流さずに終わる）
#   結果：results/startup-split-flow_check_<時刻>/log.txt
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MACHINE=flow
PB="${PLASMA_BENCH:-$PWD}"
RG_DIR="$(cd "${HERE}/../../../epyc7543/campaigns/2026-12-03_startup-split" && pwd)"
P=${P:-192}
NB=${NB:-192}
IB=${IB:-48}
OUT="${PB}/results/startup-split-flow_check_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"
hpc_setup
L="${HOME}/Library"
PT="${L}/plasma/bin/plasmatest"
PLASMA_TEST="${PT}"
NG=0
ok() { echo "[ok] $*"; }
ng() { echo "[NG] $*"; NG=$((NG+1)); }
echo "# $(date '+%F %T') host=$(hostname) PBS_JOBID=${PBS_JOBID:-} branch=$(git -C "${REPO}" branch --show-current) $(git -C "${REPO}" rev-parse --short HEAD)"
[ -z "${LD_PRELOAD:-}" ] && ok "LD_PRELOAD は空" || ng "LD_PRELOAD=${LD_PRELOAD} が設定されている"

echo; echo "## 1. plasmatest（期待：~/Library/plasma・~/Library/openblas・libgomp だけ）"
[ -x "${PT}" ] || { ng "${PT} が無い"; echo "[止める]"; exit 1; }
echo "plasmatest md5 $(md5sum "${PT}" | cut -d' ' -f1)"
LDD=$(ldd "${PT}")
grep -E 'plasma|openblas|gomp|iomp|mkl|not found' <<< "${LDD}"
grep -qE 'legacy|iomp5|mkl|not found' <<< "${LDD}" && ng "legacy・libiomp5・MKL を読む、または見つからない" || ok "legacy・libiomp5・MKL なし"
grep -E 'libplasma' <<< "${LDD}" | grep -v "${L}/plasma/lib/" > /dev/null && ng "libplasma が ~/Library/plasma/lib の外" || ok "libplasma は ~/Library/plasma/lib"
grep -E 'libopenblas' <<< "${LDD}" | grep -v "${L}/openblas/lib/" > /dev/null && ng "libopenblas が ~/Library/openblas/lib の外" || ok "libopenblas は ~/Library/openblas/lib"
grep -q libgomp <<< "${LDD}" && ok "libgomp" || ng "libgomp を読まない"

echo; echo "## 2. 横取りできるか（libplasma.so の JUMP_SLOT）"
LP=$(readlink -f "$(awk '/libplasma\.so/ {print $3; exit}' <<< "${LDD}")")
echo "libplasma.so: ${LP}  md5 $(md5sum "${LP}" | cut -d' ' -f1)"
RELOC=$(objdump -R "${LP}")
for s in GOMP_parallel omp_get_wtime; do
    grep -E "JUMP_SLOT +${s}(@|$)" <<< "${RELOC}" && ok "JUMP_SLOT ${s}" || ng "${s} の JUMP_SLOT が無い（横取りできない）"
done

echo; echo "## 3. rgshim を作り、p = ${P}・size 1024 で 固定 × warm ごとに 1 回"
SO="${RG_DIR}/shim/rgshim.so"
gcc -O2 -Wall -fPIC -shared -o "${SO}" "${RG_DIR}/shim/rgshim.c" -ldl -lpthread && ok "build rgshim.so（md5 $(md5sum "${SO}" | cut -d' ' -f1)）" || { ng "build rgshim.so"; echo "[止める]"; exit 1; }
hpc_select_nodes "${P}"
hpc_set_cond close bind
MB=$(( (NB + IB * NB) * 8 ))
for bind in close none; do
    for w in none thrmalloc; do
        jl="${OUT}/rg_${bind}_${w}_p${P}.jsonl"
        ev=(-u OMP_WAIT_POLICY -u GOMP_SPINCOUNT -u OMP_PLACES -u OMP_PROC_BIND)
        [ "${bind}" = close ] && ev+=(OMP_PLACES=cores OMP_PROC_BIND=close)
        OMP_NUM_THREADS="${P}" numactl "${NUMACTL_ARGS[@]}" env "${ev[@]}" LD_PRELOAD="${SO}" RGSHIM_OUT="${jl}" \
            RGSHIM_WARM="${w}" RGSHIM_MALLOC_BYTES="${MB}" "${PT}" dgeqrf --dim=1024x1024 --nb="${NB}" --ib="${IB}" --test=y \
            > "${OUT}/rg_${bind}_${w}_p${P}.raw.txt" 2>&1
        t=$(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print $3; exit}' "${OUT}/rg_${bind}_${w}_p${P}.raw.txt")
        grep -q 'pass' "${OUT}/rg_${bind}_${w}_p${P}.raw.txt" || ng "検算が pass でない（${bind} warm ${w}）"
        echo "${bind} warm ${w}: Time=${t:-?}"
        python3 "${RG_DIR}/check_rg.py" one --jsonl "${jl}" --warm "${w}" --p "${P}" ${t:+--time "${t}"} \
            && ok "region（${bind} warm ${w}）" || ng "region が期待と違う（${bind} warm ${w}）"
    done
done

echo; echo "## 4. 固定（OMP_DISPLAY_AFFINITY=true の 1 回）"
hpc_check_cores "${P}"
( hpc_check_affinity "${P}" close "${OUT}/affinity_close.txt" ) && ok "close：p = ${P} は 1 コアずつに固定" || ng "close の固定（${OUT}/affinity_close.txt）"
grep '^AFFINITY level=1 ' "${OUT}/affinity_close.txt" | head -3
( unset OMP_PLACES OMP_PROC_BIND; hpc_check_affinity "${P}" none "${OUT}/affinity_none.txt" )
grep '^AFFINITY level=1 ' "${OUT}/affinity_none.txt" | head -3

echo
if [ "${NG}" = 0 ]; then echo "[完了] NG なし"; exit 0; fi
echo "[止める] NG が ${NG} 個。本番は流さない。ユーザーに伝える"
exit 1
