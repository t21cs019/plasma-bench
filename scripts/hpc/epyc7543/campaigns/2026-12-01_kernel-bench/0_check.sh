#!/usr/bin/env bash
# =============================================================================
# 0_check.sh — 変える前の状態を記録する（読むだけ。何も変えない。1 分）
#   実行：cd ~/Workspace/plasma-bench && bash scripts/hpc/epyc7543/campaigns/2026-12-01_kernel-bench/0_check.sh
#   結果：results/kernel-bench_check_<時刻>/log.txt
# =============================================================================
set -uo pipefail
PB="${PLASMA_BENCH:-$PWD}"
OUT="${PB}/results/kernel-bench_check_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
L="${HOME}/Library"

md5of() { [ -e "$1" ] && echo "$(md5sum "$(readlink -f "$1")" | cut -d' ' -f1)  $(readlink -f "$1")" || echo "(なし) $1"; }

echo "## 1. 他のユーザーの CPU"
ps -eo user:20,pcpu --sort=-pcpu | awk -v me="$(whoami)" 'NR>1 && $1!=me {s+=$2} END {printf "other_users_cpu_pct=%.0f\n", s}'
ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
echo; echo "## 2. ~/Library の中身"
ls -la "${L}" "${L}"/* 2>&1 | head -60
echo; echo "## 3. legacy-iomp がまだ無いこと（期待：無い）"
[ -e "${L}/legacy-iomp" ] && echo "legacy-iomp: ある" || echo "legacy-iomp: 無い"
echo; echo "## 4. いまの plasmatest・NoFlush（期待：plasmatest の md5 は 7c9eec351fac895269ec44c5fb6a25b6）"
md5of "${L}/plasma/bin/plasmatest"
ldd "${L}/plasma/bin/plasmatest" 2>&1 | grep -E 'plasma|openblas|mkl|gomp|iomp|not found'
for f in "${L}"/Tune_SSRFB/*; do md5of "$f"; ldd "$f" 2>&1 | grep -E 'plasma|openblas|mkl|gomp|iomp|not found'; done
echo; echo "## 5. ~/Library/openblas（期待：USE_OPENMP を含み、libgomp にリンク、libiomp5 なし）"
OB="${L}/openblas/lib/libopenblas.so"
md5of "${OB}"
ldd "${OB}" | grep -E 'gomp|iomp|not found'
python3 -c "import ctypes,sys; l=ctypes.CDLL(sys.argv[1]); l.openblas_get_config.restype=ctypes.c_char_p; print('openblas_get_config:', l.openblas_get_config().decode())" "${OB}"
echo; echo "## 6. 道具（gcc・gfortran・cmake・git・python3・numactl）"
for c in gcc g++ gfortran cmake git python3 numactl; do printf '%-9s ' "$c"; command -v "$c" >/dev/null && "$c" --version 2>&1 | head -1 || echo "無い"; done
echo "CC=${CC:-} CXX=${CXX:-} FC=${FC:-} MKLROOT=${MKLROOT:-}"
echo "LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-}"
echo; echo "## 7. PLASMA のソース（期待：~/Download/build_plasma/plasma に 548e0bd がある）"
SRC="${HOME}/Download/build_plasma/plasma"
if [ -d "${SRC}/.git" ]; then
    git -C "${SRC}" log --oneline -1
    git -C "${SRC}" cat-file -e 548e0bd^{commit} 2>/dev/null && echo "548e0bd: ある" || echo "548e0bd: 無い（clone のとき取りに行く）"
else
    echo "ソースが無い：${SRC}"
fi
[ -e "${HOME}/Download/build_plasma_gomp" ] && echo "build_plasma_gomp: すでにある（期待：無い）" || echo "build_plasma_gomp: 無い"
echo; echo "## 8. 空き"
df -h "${HOME}" | tail -1
echo; echo "# 終わり。${OUT}/log.txt"
