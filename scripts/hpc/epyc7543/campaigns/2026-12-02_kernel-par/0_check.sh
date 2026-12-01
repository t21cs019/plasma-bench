#!/usr/bin/env bash
# =============================================================================
# 0_check.sh — 流す前の状態を記録する（読むだけ。何も変えない。1 分）
#   実行：cd ~/Workspace/plasma-bench && bash scripts/hpc/epyc7543/campaigns/2026-12-02_kernel-par/0_check.sh
#   結果：results/kernel-par_check_<時刻>/log.txt
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"
OUT="${PB}/results/kernel-par_check_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
L="${HOME}/Library"

echo "## 1. 他のユーザーの CPU（期待：100 以下）"
echo "other_users_cpu_pct=$(other_cpu)"
ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
echo; echo "## 2. CPU の並び（期待：CPU 0〜31 がすべて別の CORE、NODE は 1 つ、L3 は 4 CPU ずつ 8 組）"
lscpu | grep -E '^(Model name|CPU\(s\)|Thread\(s\) per core|Core\(s\) per socket|Socket\(s\)|NUMA node|L3)'
lscpu -p=CPU,CORE,SOCKET,NODE,CACHE | grep -v '^#' > "${OUT}/lscpu_p.txt"
awk -F, '$1 < 32 {c[$2]++; n++} END {u = 0; for (k in c) u++; printf "CPU 0-31: %d 個、別々の CORE: %d 個\n", n, u}' "${OUT}/lscpu_p.txt"
echo "L3 の組（CACHE 列の最後 → その組の CPU）："
awk -F, '{split($5, a, ":"); l3 = a[length(a)]; g[l3] = g[l3] (g[l3] == "" ? "" : " ") $1} END {for (k in g) print "  L3 " k ": " g[k]}' "${OUT}/lscpu_p.txt" | sort -t: -k1,1V | head -20
echo; echo "## 3. ライブラリ（期待：~/Library/plasma は 12-01 の gomp のもの、openblas は USE_OPENMP）"
cat "${L}/plasma/README.txt" 2>/dev/null || echo "[warn] ~/Library/plasma/README.txt が無い（12-01 の切り替えが済んでいない？）"
python3 -c "import ctypes,sys; l=ctypes.CDLL(sys.argv[1]); l.openblas_get_config.restype=ctypes.c_char_p; print('openblas_get_config:', l.openblas_get_config().decode())" "${L}/openblas/lib/libopenblas.so"
ls -la "${L}/Tune_SSRFB/" 2>&1
echo; echo "## 4. 道具（gcc・make・numactl・python3。perf は無くてもよい）"
for c in gcc make numactl python3 perf; do printf '%-8s ' "$c"; command -v "$c" > /dev/null && "$c" --version 2>&1 | head -1 || echo "無い"; done
echo "perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null)"
detect_clock
echo "クロックの取り方：CLOCK_METHOD=${CLOCK_METHOD} PERF_EV=${PERF_EV}"
echo "LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-}  LD_PRELOAD=${LD_PRELOAD:-}  OMP_*: $(env | grep -E '^(OMP|GOMP|OPENBLAS)_' | tr '\n' ' ')"
echo; echo "## 5. 空き（期待：5 GB 以上）"
df -h "${HOME}" | tail -1
echo; echo "# 終わり。${OUT}/log.txt"
