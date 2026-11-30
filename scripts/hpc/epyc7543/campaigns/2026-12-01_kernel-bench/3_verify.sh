#!/usr/bin/env bash
# =============================================================================
# 3_verify.sh — gomp のものだけを読むことを確かめる（計測はしない。2〜3 分）
#   結果：results/kernel-bench_verify_<時刻>/log.txt。[NG] が1つでもあれば止める
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"
OUT="${PB}/results/kernel-bench_verify_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
L="${HOME}/Library"
PT="${L}/plasma/bin/plasmatest"
KB="${L}/Tune_SSRFB/kernel_bench"
NG=0
ok() { echo "[ok] $*"; }
ng() { echo "[NG] $*"; NG=$((NG+1)); }

for f in "${PT}" "${KB}" "${L}/Tune_SSRFB/NoFlush"; do
    [ -e "${f}" ] || { echo "（無い：${f}）"; continue; }
    echo "## ${f}  md5 $(md5sum "${f}" | cut -d' ' -f1)"
    d=$(ldd "${f}")
    grep -E 'plasma|openblas|mkl|gomp|iomp|not found' <<< "${d}"
    grep -qE 'iomp5|mkl' <<< "${d}" && ng "libiomp5 か MKL を読む" || ok "libiomp5・MKL なし"
    grep -q 'not found' <<< "${d}" && ng "見つからないライブラリ" || ok "すべて見つかる"
    grep -E 'libplasma' <<< "${d}" | grep -qv "${L}/plasma/lib" && ng "libplasma が ~/Library/plasma/lib の外" || ok "libplasma は ~/Library/plasma/lib"
    grep -E 'libopenblas' <<< "${d}" | grep -qv "${L}/openblas/lib" && ng "libopenblas が ~/Library/openblas/lib の外" || ok "libopenblas は ~/Library/openblas/lib"
    readelf -d "${f}" | grep -E 'RPATH|RUNPATH'
    readelf -d "${f}" | grep -q 'RPATH' && ok "RPATH" || ng "RPATH が無い（RUNPATH だけ）"
done
for f in "${L}"/plasma/lib/libplasma*.so.*[0-9]; do
    echo "## $(basename "${f}")"; readelf -d "${f}" | grep -E 'NEEDED|RPATH|RUNPATH'
    readelf -d "${f}" | grep -qE 'iomp5|mkl' && ng "NEEDED に libiomp5 か MKL" || ok "NEEDED に libiomp5・MKL なし"
done

echo "## LD_DEBUG=bindings（p = 4、size 512）：OpenMP の名前の結び付き先"
OMP_NUM_THREADS=4 LD_DEBUG=bindings "${PT}" dgeqrf --dim=512x512 --nb=64 --ib=16 --test=n 2> "${OUT}/bindings.txt" > /dev/null
sed -i 's/^[[:space:]]*[0-9]*:[[:space:]]*//' "${OUT}/bindings.txt"
ni=$(grep -cE '^binding file .* to [^ ]*libiomp5' "${OUT}/bindings.txt")
ng_=$(grep -cE '^binding file [^ ]*(plasma|openblas)[^ ]* .* to [^ ]*libgomp' "${OUT}/bindings.txt")
echo "libiomp5 へ ${ni} 個、plasma・openblas から libgomp へ ${ng_} 個"
[ "${ni}" = 0 ] && ok "libiomp5 へ 0" || ng "libiomp5 へ結び付いている"
[ "${ng_}" -gt 0 ] && ok "libgomp へ結び付いている" || ng "libgomp へ 0"
gzip -f "${OUT}/bindings.txt"

echo "## 正しさ（p = 32、size 1024、--test=y）"
OMP_NUM_THREADS=32 OMP_PLACES=cores OMP_PROC_BIND=close "${PT}" dgeqrf --dim=1024x1024 --nb=64 --ib=16 --test=y 2>&1 | tail -3
echo "## 参考の時間（p = 32、size 4096、nb 192、ib 48、3 回。数字は解釈しない）"
for r in 1 2 3; do
    OMP_NUM_THREADS=32 OMP_PLACES=cores OMP_PROC_BIND=close "${PT}" dgeqrf --dim=4096x4096 --nb=192 --ib=48 --test=n 2>&1 | awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print "Time=" $3, "Gflop/s=" $4; exit}'
done
echo "## kernel_bench（core 1、nb 64、ib 16、20 回）"
for k in dgeqrt dtsqrt dormqr dtsmqr; do
    OMP_NUM_THREADS=1 numactl --physcpubind=1 --membind=0 "${KB}" -k "${k}" -n 64 -i 16 -r 20 | tail -1
done
echo
[ "${NG}" = 0 ] && echo "[完了] NG なし。次は 4_sweep.sh" || echo "[止める] NG が ${NG} 個。ユーザーに伝える"
