#!/usr/bin/env bash
# =============================================================================
# 1_build.sh — 並列モードを足した kernel_bench と obshim.so を作る（1 分）
#   ~/Library には何も入れない。置き場は results/kernel-par_bin/（git に入れない）：
#     kernel_bench_par … native/kernel_bench（このブランチ）を ~/Library/plasma・~/Library/openblas に RPATH でリンク
#     obshim.so        … shim/obshim.c を -DOBSHIM_NO_WTIME で（omp_get_wtime は差し替えない）
#   12-01 の ~/Library/Tune_SSRFB/kernel_bench は上書きしない。
#   すでに results/kernel-par_bin があれば、消さずに kernel-par_bin.old_<時刻> に移してから作る。
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"
L="${HOME}/Library"
mkdir -p "${PB}/results"
if [ -e "${BIN}" ]; then
    mv "${BIN}" "${BIN}.old_$(date +%Y%m%d_%H%M%S)"
    echo "[info] 前の ${BIN} を .old_<時刻> に移した"
fi
mkdir -p "${BIN}"
exec > >(tee "${BIN}/build.log") 2>&1

[ -f "${L}/plasma/lib/libplasma_core_blas.so" ] || { echo "[ERROR] ${L}/plasma に PLASMA が無い。止める"; exit 1; }
make -C "${PB}/native/kernel_bench" clean all PLASMA="${L}/plasma" OPENBLAS="${L}/openblas" BUILD="${BIN}/build"
cp "${BIN}/build/kernel_bench" "${KB}"
gcc -O2 -Wall -fPIC -shared -DOBSHIM_NO_WTIME -o "${SHIM}" "${HERE}/shim/obshim.c" -ldl -lpthread
nm -D "${SHIM}" | grep -q ' T omp_get_wtime' && { echo "[ERROR] obshim.so が omp_get_wtime を差し替えている。止める"; exit 1; }
{
    echo "plasma-bench: $(git -C "${PB}" rev-parse --short HEAD)  branch: $(git -C "${PB}" branch --show-current)  $(date '+%F %T')"
    echo "kernel_bench_par md5 $(md5sum "${KB}" | cut -d' ' -f1)"
    echo "obshim.so        md5 $(md5sum "${SHIM}" | cut -d' ' -f1)"
} | tee "${BIN}/VERSION.txt"
ldd "${KB}" | grep -E 'plasma|openblas|gomp|iomp|mkl|not found'
echo "[完了] ${BIN}。次は 2_verify.sh"
