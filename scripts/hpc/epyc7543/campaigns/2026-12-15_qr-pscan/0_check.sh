#!/usr/bin/env bash
# =============================================================================
# 0_check.sh — 流す前の確かめ（2026-12-15、qr-pscan。3〜5 分。何も変えない。shim の .so を作るだけ）
#
#   1. 他のユーザーの CPU、perf_event_paranoid（clk に 0 以下が要る）
#   2. lscpu の L3 の組（p = 4・8・16・32 が CCD（L3 を共有する 4 コア）の倍数になっているか、の記録）
#   3. 小さい試し：1_run.sh を p 4・32、size 1024、nb 128、1 回、6 種類で流し、2_verify.py で確かめる（12 行）
#   最後が「[完了] NG なし」ならよい。[NG] が 1 つでもあれば止めてユーザーに伝える。
#   実行：cd ~/Workspace/plasma-bench && EVSET=msr bash $S/0_check.sh   → results/qr-pscan_check_<時刻>/log.txt
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="${PLASMA_BENCH:-$PWD}"
EVSET=${EVSET:-msr}
OUT="${PB}/results/qr-pscan_check_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
NG=0
ok() { echo "[ok] $*"; }
ng() { echo "[NG] $*"; NG=$((NG+1)); }
echo "# $(date '+%F %T') host=$(hostname) branch=$(git -C "${PB}" branch --show-current) $(git -C "${PB}" rev-parse --short HEAD) EVSET=${EVSET}"

echo; echo "## 1. 他のユーザーの CPU・perf"
oc=$(ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me {s+=$2} END{printf "%.0f", s+0}')
echo "other_users_cpu_pct=${oc}"; ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
[ "${oc}" -le 100 ] && ok "他のユーザー ${oc}%" || ng "他のユーザーの CPU が ${oc}%（流さない）"
par=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null)
[ "${par:-2}" -le 0 ] && ok "perf_event_paranoid=${par}" || ng "perf_event_paranoid=${par}（clk が取れない）"
pgrep -u "$(id -un)" -x plasmatest > /dev/null && ng "plasmatest がもう動いている（ほかの計測と同時に流さない）" || ok "ほかの plasmatest は動いていない"

echo; echo "## 2. L3 の組（CPU,CORE,SOCKET,NODE,CACHE の先頭 40 行）"
lscpu -p=CPU,CORE,SOCKET,NODE,CACHE | grep -v '^#' | head -40
echo "L3 を共有する CPU の組（CPU 0〜31）："
lscpu -p=CPU,CACHE | grep -v '^#' | awk -F, '$1 < 32 {split($2, c, ":"); g[c[4]] = g[c[4]] " " $1} END {for (k in g) print "  L3 " k ":" g[k]}' | sort -t: -k2 -n

echo; echo "## 3. 小さい試し（p 4・32、size 1024、nb 128、1 回、6 種類）"
TAG=qr-pscan-check THREADS="4 32" SIZES=1024 NB_LIST=128 ROUNDS=1 EVSET="${EVSET}" bash "${HERE}/1_run.sh" || ng "1_run.sh が失敗"
D=$(ls -dt "${PB}"/results/benchmark/*_gomp_qr-pscan-check_* 2>/dev/null | head -1)
if [ -n "${D}" ]; then
    echo "結果: ${D}"
    python3 "${HERE}/2_verify.py" "${D}" --expect 12 | tee "${OUT}/verify.txt"
    grep -q "NG なし" "${OUT}/verify.txt" && ok "2_verify.py NG なし" || ng "2_verify.py に NG がある"
    cat "${D}/run.log" 2>/dev/null
else
    ng "試しの結果のディレクトリが無い"
fi
echo
[ "${NG}" = 0 ] && echo "[完了] NG なし" || echo "[完了] NG あり（${NG} 件）。止めてユーザーに伝える"
