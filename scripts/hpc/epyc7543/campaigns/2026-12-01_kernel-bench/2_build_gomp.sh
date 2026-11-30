#!/usr/bin/env bash
# =============================================================================
# 2_build_gomp.sh — PLASMA（548e0bd）を GCC（libgomp）で作り ~/Library/plasma に入れ、
#                   NoFlush と kernel_bench も同じライブラリで作って ~/Library/Tune_SSRFB/ に入れる（10〜20 分）
#
#   OpenBLAS は ~/Library/openblas（0.3.28、USE_OPENMP、libgomp）をそのまま使う。作り直さない。
#   どれも RPATH（--disable-new-dtags）で ~/Library/plasma/lib・~/Library/openblas/lib を埋め込む。
#   RPATH は LD_LIBRARY_PATH より優先されるので、普通に plasmatest を呼べば gomp のライブラリを読む。
#   作業ディレクトリは新しく ~/Download/build_plasma_gomp を作る（~/Download/build_plasma には触らない）。
#   ログ：results/kernel-bench_build_<時刻>.log
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"
L="${HOME}/Library"
OB="${L}/openblas"
PL="${L}/plasma"
TS="${L}/Tune_SSRFB"
W="${HOME}/Download/build_plasma_gomp"
PLASMA_COMMIT="${PLASMA_COMMIT:-548e0bd}"
PLASMA_GIT_URL="https://github.com/icl-utk-edu/plasma.git"
mkdir -p "${PB}/results"
LOG="${PB}/results/kernel-bench_build_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee "${LOG}") 2>&1

[ -d "${L}/legacy-iomp/plasma" ] || { echo "[ERROR] 先に 1_move_legacy.sh を流す"; exit 1; }
[ -e "${PL}" ] && { echo "[ERROR] ${PL} がすでにある。止める"; exit 1; }
[ -e "${W}" ] && { echo "[ERROR] ${W} がすでにある。止める"; exit 1; }

echo "## OpenBLAS の確認"
cfg=$(python3 -c "import ctypes,sys; l=ctypes.CDLL(sys.argv[1]); l.openblas_get_config.restype=ctypes.c_char_p; print(l.openblas_get_config().decode())" "${OB}/lib/libopenblas.so")
echo "openblas_get_config: ${cfg}"
grep -q USE_OPENMP <<< "${cfg}" || { echo "[ERROR] USE_OPENMP でない。止める"; exit 1; }
ldd "${OB}/lib/libopenblas.so" | grep -q libgomp || { echo "[ERROR] libgomp にリンクしていない。止める"; exit 1; }
ldd "${OB}/lib/libopenblas.so" | grep -q libiomp5 && { echo "[ERROR] libiomp5 にリンクしている。止める"; exit 1; }

echo "## ソース（${PLASMA_COMMIT}）"
mkdir -p "${W}"
if [ -d "${HOME}/Download/build_plasma/plasma/.git" ]; then
    git clone -q --no-hardlinks "${HOME}/Download/build_plasma/plasma" "${W}/plasma"
else
    git clone -q "${PLASMA_GIT_URL}" "${W}/plasma"
fi
cd "${W}/plasma"
git cat-file -e "${PLASMA_COMMIT}^{commit}" 2>/dev/null || git fetch -q "${PLASMA_GIT_URL}"
git checkout -q "${PLASMA_COMMIT}"
git log --oneline -1

echo "## PLASMA を GCC で作る"
RP="-Wl,--disable-new-dtags"
# PLASMA の CMakeLists.txt は BLA_PREFER_PKGCONFIG を ON にするので、PkgConfig を無効にすると FindBLAS が
# pkg_check_modules を呼べずに止まる（12-01 の 1 回目）。PkgConfig は有効のまま、見える .pc を
# ~/Library/openblas（0.3.28）だけにする。/usr/local の OpenBLAS 0.3.30.dev の openblas.pc を拾わないため。
env -u MKLROOT -u PKG_CONFIG_PATH PKG_CONFIG_LIBDIR="${OB}/lib/pkgconfig" CC=gcc CXX=g++ FC=gfortran cmake -S . -B build-gomp \
    -DCMAKE_C_COMPILER=gcc -DCMAKE_Fortran_COMPILER=gfortran \
    -DCMAKE_INSTALL_PREFIX="${PL}" -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_BUILD_TYPE=Release \
    -DBLAS_LIBRARIES="${OB}/lib/libopenblas.so" -DLAPACK_LIBRARIES="${OB}/lib/libopenblas.so" \
    -DCBLAS_LIBRARIES="${OB}/lib/libopenblas.so" -DLAPACKE_LIBRARIES="${OB}/lib/libopenblas.so" \
    -DCBLAS_INCLUDE_DIRS="${OB}/include" -DLAPACKE_INCLUDE_DIRS="${OB}/include" \
    -DCMAKE_INSTALL_RPATH="${PL}/lib;${OB}/lib" -DCMAKE_INSTALL_RPATH_USE_LINK_PATH=ON \
    -DCMAKE_EXE_LINKER_FLAGS="${RP}" -DCMAKE_SHARED_LINKER_FLAGS="${RP}"
echo "## cmake が選んだ BLAS・LAPACK（~/Library/openblas の外があれば止める）"
grep -E "^(BLAS|LAPACK|CBLAS|LAPACKE)[A-Za-z_]*(LIBRARIES|INCLUDE_DIRS|LIBRARY)[^=]*=" build-gomp/CMakeCache.txt | tee build-gomp/blas_choice.txt
if grep -E "=.*/" build-gomp/blas_choice.txt | grep -v "${OB}" | grep -qE "/usr/local|openblas|mkl"; then
    echo "[ERROR] ~/Library/openblas 以外の BLAS・LAPACK が選ばれた。止める"; exit 1
fi
cmake --build build-gomp -j"$(nproc)"
cmake --install build-gomp
cp include/plasma_core_blas_*.h include/core_lapack*.h "${PL}/include/"
{
    echo "PLASMA ${PLASMA_COMMIT}（$(git log -1 --format=%cd --date=short)）を GCC（libgomp）で作った。$(date '+%F %T')"
    echo "OpenBLAS: ${OB}（${cfg}）"
    echo "RPATH: ${PL}/lib;${OB}/lib（--disable-new-dtags）"
    echo "作業ディレクトリ: ${W}。作り方: plasma-bench scripts/hpc/epyc7543/campaigns/2026-12-01_kernel-bench/2_build_gomp.sh"
    echo "過去の iomp のものは ${L}/legacy-iomp/"
} > "${PL}/README.txt"

echo "## NoFlush と kernel_bench を同じライブラリで作る"
mkdir -p "${TS}"
SRC_NF="${PB}/../plasma-workspace/tune_ssrfb/NoFlush.cpp"
if [ -f "${SRC_NF}" ]; then
    g++ -m64 -fopenmp -O3 -I"${PL}/include" -I"${PL}/include/plasma" -I"${OB}/include" \
        -o "${TS}/NoFlush" "${SRC_NF}" -L"${PL}/lib" -L"${OB}/lib" -lplasma -lplasma_core_blas -lopenblas \
        ${RP} -Wl,-rpath,"${PL}/lib" -Wl,-rpath,"${OB}/lib"
else
    echo "[warn] ${SRC_NF} が無いので NoFlush は作らない（kernel_bench の -m A -t N -x random で代わりになる）"
fi
make -C "${PB}/native/kernel_bench" clean all PLASMA="${PL}" OPENBLAS="${OB}"
cp "${PB}/native/kernel_bench/build/kernel_bench" "${TS}/kernel_bench"
ls -la "${PL}/bin/plasmatest" "${TS}"
echo "[完了] 次は 3_verify.sh。ログ：${LOG}"
