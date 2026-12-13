#!/usr/bin/env bash
# =============================================================================
# 0_check.sh — 流す前の確かめ（2026-12-14、qr-clock。2〜3 分。何も変えない。shim の .so を作るだけ）
#
#   1. 他のユーザーの CPU、perf の版と perf_event_paranoid、cpufreq の設定
#   2. msr のイベント（msr/aperf/・msr/mperf/・msr/tsc/）が CPU ごとに数えられるか → EVSET を決める（msr か basic）
#   3. perf stat の --control（fifo）と -D -1 が使えるか
#   4. 小さい試し：1_run.sh を size 2048・nb 128・1 回・3 種類で流し、2_verify.py で確かめる
#      （計時区間だけを数えられたか、perf record の試料と trace が区間を覆うか）
#   最後が「[完了] NG なし」ならよい。[NG] が 1 つでもあれば止めてユーザーに伝える。
#   実行：cd ~/Workspace/plasma-bench && bash $S/0_check.sh   → results/qr-clock_check_<時刻>/log.txt
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="${PLASMA_BENCH:-$PWD}"
OUT="${PB}/results/qr-clock_check_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
NG=0
ok() { echo "[ok] $*"; }
ng() { echo "[NG] $*"; NG=$((NG+1)); }
echo "# $(date '+%F %T') host=$(hostname) branch=$(git -C "${PB}" branch --show-current) $(git -C "${PB}" rev-parse --short HEAD)"

echo; echo "## 1. 他のユーザーの CPU・perf・cpufreq"
oc=$(ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me {s+=$2} END{printf "%.0f", s+0}')
echo "other_users_cpu_pct=${oc}"; ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
[ "${oc}" -le 100 ] && ok "他のユーザー ${oc}%" || ng "他のユーザーの CPU が ${oc}%（流さない）"
command -v perf > /dev/null && ok "$(perf --version)" || { ng "perf が無い"; echo "[止める]"; exit 1; }
par=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null)
echo "perf_event_paranoid=${par}"
[ "${par:-2}" -le 0 ] && ok "CPU ごとに数えられる（paranoid ${par}）" || ng "perf_event_paranoid が ${par}（-a・-C が使えない。12-02 の kernel-par では 0 だった）"
for f in scaling_driver scaling_governor cpuinfo_max_freq cpuinfo_min_freq base_frequency; do
    echo "cpu0 ${f}=$(cat /sys/devices/system/cpu/cpu0/cpufreq/${f} 2>/dev/null)"
done
echo "boost=$(cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null)"
ls /sys/bus/event_source/devices/ | tr '\n' ' '; echo
ls /sys/bus/event_source/devices/msr/events/ 2>/dev/null | tr '\n' ' '; echo

echo; echo "## 2. msr のイベント（期待：aperf・mperf・tsc が数字で出る）"
EVSET=basic
f="${OUT}/msr_test.csv"
if perf stat -x, -A -C 0-1 -e cycles,msr/aperf/,msr/mperf/,msr/tsc/ -o "${f}" -- sleep 0.2 > /dev/null 2>&1 \
   && [ "$(awk -F, '$4 ~ /^msr\/(aperf|mperf|tsc)\// && $2 ~ /^[0-9.]+$/ {n++} END {print n+0}' "${f}")" -ge 6 ]; then
    EVSET=msr; ok "msr の組が使える → EVSET=msr"
else
    echo "[warn] msr の組が使えない → EVSET=basic（cycles,cpu-clock。C0 の割合は取れず、止まっていた時間も分母に入る）"
fi
cat "${f}" 2>/dev/null

echo; echo "## 3. --control（fifo）と -D -1"
fd="${OUT}/.fifo"; mkdir -p "${fd}"; mkfifo "${fd}/ctl" "${fd}/ack"
# 数え始めを送らなければ 0（<not counted>）、送れば数える
perf stat -x, -C 0 -e cycles -D -1 --control "fifo:${fd}/ctl,${fd}/ack" -o "${OUT}/ctl_off.csv" -- sleep 0.3 > /dev/null 2>&1
rc1=$?
( sleep 0.1; exec 3<> "${fd}/ctl" 4<> "${fd}/ack"; echo enable >&3; head -c 4 <&4 > "${OUT}/ctl_ack.txt" ) &
bgpid=$!
perf stat -x, -C 0 -e cycles -D -1 --control "fifo:${fd}/ctl,${fd}/ack" -o "${OUT}/ctl_on.csv" -- sleep 0.3 > /dev/null 2>&1
rc2=$?; wait "${bgpid}"   # 引数なしの wait は exec > >(tee) の tee も待ってしまい止まる（bash 5.1）
rm -rf "${fd}"
echo "--- 送らない（rc ${rc1}）"; cat "${OUT}/ctl_off.csv"
echo "--- enable を送る（rc ${rc2}）、ack: $(cat "${OUT}/ctl_ack.txt" 2>/dev/null)"; cat "${OUT}/ctl_on.csv"
off=$(awk -F, '$3 ~ /^cycles/ && $1 ~ /^[0-9.]+$/ {print $1}' "${OUT}/ctl_off.csv")
on=$(awk -F, '$3 ~ /^cycles/ && $1 ~ /^[0-9.]+$/ {print $1}' "${OUT}/ctl_on.csv")
[ "${rc1}" = 0 ] && [ "${rc2}" = 0 ] && ok "--control と -D -1 を受け付けた" || ng "--control か -D -1 を受け付けない（perf の版が古い）"
[ -z "${off}" ] || [ "${off%.*}" = 0 ] && ok "送らなければ数えない（${off:-not counted}）" || ng "送らないのに数えた（${off}）"
[ -n "${on}" ] && [ "${on%.*}" -gt 0 ] && ok "enable で数え始めた（${on}）" || ng "enable を送っても数えない"
grep -q ack "${OUT}/ctl_ack.txt" 2>/dev/null && ok "ack が返った" || ng "ack が返らない"
[ "${NG}" -gt 0 ] && { echo; echo "[完了] NG あり（${NG} 件）。ここで止めてユーザーに伝える（4 は流さない）"; exit 1; }

echo; echo "## 4. 小さい試し（size 2048・nb 128・1 回・clk clktls prof、EVSET=${EVSET}）"
TAG=qr-clock-check SIZES=2048 NB_LIST=128 ROUNDS=1 EVSET="${EVSET}" bash "${HERE}/1_run.sh" || ng "1_run.sh が失敗"
D=$(ls -dt "${PB}"/results/benchmark/*_gomp_qr-clock-check_* 2>/dev/null | head -1)
if [ -n "${D}" ]; then
    echo "結果: ${D}"
    python3 "${HERE}/2_verify.py" "${D}" --expect 3 | tee "${OUT}/verify.txt"
    grep -q "NG なし" "${OUT}/verify.txt" && ok "2_verify.py NG なし" || ng "2_verify.py に NG がある"
    cat "${D}/run.log" 2>/dev/null
else
    ng "試しの結果のディレクトリが無い"
fi

echo; echo "EVSET=${EVSET}（本番はこれを渡す）"
[ "${NG}" = 0 ] && echo "[完了] NG なし" || echo "[完了] NG あり（${NG} 件）。止めてユーザーに伝える"
