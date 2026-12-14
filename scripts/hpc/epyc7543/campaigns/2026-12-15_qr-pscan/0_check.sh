#!/usr/bin/env bash
# =============================================================================
# 0_check.sh — 流す前の確かめ（2026-12-15、qr-pscan。3〜5 分。何も変えない。shim の .so を作るだけ）
#
#   1. 他のユーザーの CPU、perf と perf_event_paranoid（clk に 0 以下が要る）
#   2. perf stat が msr の事象（aperf・mperf・tsc）と --control（計時区間だけ数える）を使えるか
#      → 使えるものを ${OUT}/env.sh に EVSET・CLKCTL として書く（AOBA・不老・弐のジョブが読む）
#   3. L3 を共有する CPU の組（sysfs から）
#   4. 小さい試し：1_run.sh を p = CHECK_THREADS（既定 "4 32"）、size 1024、nb 128、1 回、6 種類で流し、2_verify.py で確かめる
#   最後が「[完了] NG なし」ならよい。[NG] が 1 つでもあれば止めてユーザーに伝える。
#   実行：cd ~/Workspace/plasma-bench && EVSET=msr bash $S/0_check.sh   → results/qr-pscan_check_<時刻>/log.txt
#         AOBA・不老・弐は job.sh が MACHINE=aoba|flow EVSET=auto CHECK_THREADS="4 <最大の p>" で呼ぶ
#   12-15：AOBA・不老・弐でも使えるようにした（MACHINE、EVSET=auto、--control の確かめ、L3 を sysfs から）
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="${PLASMA_BENCH:-$PWD}"
export MACHINE=${MACHINE:-epyc7543}
EVSET=${EVSET:-msr}
CLKCTL=${CLKCTL:-auto}
CHECK_THREADS=${CHECK_THREADS:-"4 32"}
OUT="${PB}/results/qr-pscan_check_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
NG=0
ok() { echo "[ok] $*"; }
ng() { echo "[NG] $*"; NG=$((NG+1)); }
echo "# $(date '+%F %T') host=$(hostname) MACHINE=${MACHINE} branch=$(git -C "${PB}" branch --show-current) $(git -C "${PB}" rev-parse --short HEAD) EVSET=${EVSET} CLKCTL=${CLKCTL} CHECK_THREADS=${CHECK_THREADS}"
echo "bash ${BASH_VERSION} / $(python3 --version 2>&1)"

echo; echo "## 1. 他のユーザーの CPU・perf"
oc=$(ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me {s+=$2} END{printf "%.0f", s+0}')
echo "other_users_cpu_pct=${oc}"; ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
[ "${oc}" -le 100 ] && ok "他のユーザー ${oc}%" || ng "他のユーザーの CPU が ${oc}%（流さない）"
if command -v perf > /dev/null; then ok "perf: $(command -v perf)（$(perf --version 2>&1 | head -1)）"; else ng "perf が無い"; fi
par=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null)
[ "${par:-2}" -le 0 ] && ok "perf_event_paranoid=${par}" || ng "perf_event_paranoid=${par}（clk が取れない）"
pgrep -u "$(id -un)" -x plasmatest > /dev/null && ng "plasmatest がもう動いている（ほかの計測と同時に流さない）" || ok "ほかの plasmatest は動いていない"

echo; echo "## 2. perf stat で使えるもの"
M=/sys/bus/event_source/devices/msr/events
if ls "${M}/aperf" "${M}/mperf" "${M}/tsc" > /dev/null 2>&1 \
   && perf stat -x, -C 0 -e cycles,msr/aperf/,msr/mperf/,msr/tsc/ -- sleep 0.1 > /dev/null 2>&1; then
    has_msr=1; ok "msr の事象（aperf・mperf・tsc）が使える"
else
    has_msr=0; echo "[note] msr の事象が使えない（clk は cycles と cpu-clock で代わりにする。C0 の割合は出ない）"
fi
[ "${EVSET}" = auto ] && { [ "${has_msr}" = 1 ] && EVSET=msr || EVSET=basic; }
[ "${EVSET}" = msr ] && [ "${has_msr}" = 0 ] && ng "EVSET=msr だが msr の事象が使えない"
F=$(mktemp -d)
mkfifo "${F}/ctl" "${F}/ack"
if perf stat -x, -C 0 -e cycles -D -1 --control "fifo:${F}/ctl,${F}/ack" -o "${F}/out.csv" -- sleep 0.1 > "${F}/err.txt" 2>&1; then
    has_ctl=1; ok "perf stat が --control と -D -1 を受け付ける"
else
    has_ctl=0; echo "[note] perf stat が --control を受け付けない：$(head -2 "${F}/err.txt" | tr '\n' ' ')"
fi
rm -rf "${F}"
[ "${CLKCTL}" = auto ] && { [ "${has_ctl}" = 1 ] && CLKCTL=fifo || CLKCTL=none; }
[ "${CLKCTL}" = fifo ] && [ "${has_ctl}" = 0 ] && ng "CLKCTL=fifo だが perf stat が --control を受け付けない"
[ "${CLKCTL}" = none ] && echo "[note] CLKCTL=none：clk はプロセス全体を数える（計時区間だけではない）"
printf 'EVSET=%s\nCLKCTL=%s\n' "${EVSET}" "${CLKCTL}" > "${OUT}/env.sh"
echo "→ ${OUT}/env.sh: EVSET=${EVSET} CLKCTL=${CLKCTL}"

echo; echo "## 3. L3 を共有する CPU の組（sysfs。先頭 16 組）"
for c in /sys/devices/system/cpu/cpu[0-9]*; do
    cat "${c}/cache/index3/shared_cpu_list" 2>/dev/null
done | sort -u -t- -k1,1n | head -16 | tr '\n' ' '; echo
echo "L3 の大きさ: $(cat /sys/devices/system/cpu/cpu0/cache/index3/size 2>/dev/null)"
echo "cpufreq（cpu0）: driver=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver 2>/dev/null) governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null) related_cpus=$(cat /sys/devices/system/cpu/cpu0/cpufreq/related_cpus 2>/dev/null) boost=$(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)"

echo; echo "## 4. 小さい試し（p ${CHECK_THREADS}、size 1024、nb 128、1 回、6 種類）"
read -r -a CT <<< "${CHECK_THREADS}"
TAG=qr-pscan-check THREADS="${CHECK_THREADS}" SIZES=1024 NB_LIST=128 ROUNDS=1 EVSET="${EVSET}" CLKCTL="${CLKCTL}" \
    bash "${HERE}/1_run.sh" || ng "1_run.sh が失敗"
D=$(ls -dt "${PB}"/results/benchmark/*_gomp_qr-pscan-check_* 2>/dev/null | head -1)
if [ -n "${D}" ]; then
    echo "結果: ${D}"
    python3 "${HERE}/2_verify.py" "${D}" --expect $(( ${#CT[@]} * 6 )) | tee "${OUT}/verify.txt"
    grep -q "NG なし" "${OUT}/verify.txt" && ok "2_verify.py NG なし" || ng "2_verify.py に NG がある"
    cat "${D}/run.log" 2>/dev/null
else
    ng "試しの結果のディレクトリが無い"
fi
echo
if [ "${NG}" = 0 ]; then echo "[完了] NG なし"; exit 0; fi
echo "[完了] NG あり（${NG} 件）。止めてユーザーに伝える"
exit 1
