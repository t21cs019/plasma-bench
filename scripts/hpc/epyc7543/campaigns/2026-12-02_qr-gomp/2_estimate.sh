#!/usr/bin/env bash
# =============================================================================
# 2_estimate.sh — 試走して本番の見込み時間と trace のオーバーヘッドを出す（tmux の中で。見込み 5〜15 分）
#
#   1. 試走：1_run.sh を全種類・size 1024 2048 4096・nb 32 192・1 回（TAG=qr-gomp-trial）
#   2. オーバーヘッド：stamp と trace を交互に 5 回、size 1024 4096・nb 32 192（TAG=qr-gomp-ovh）
#   3. estimate.py：見込み ＝ 試走の elapsed の合計 × 5/2 × 3 ＋ 2 分。HOURS_MAX（既定 3）を超えたら [止める]
#   結果：results/benchmark/epyc_s1_smt-off_gomp_qr-gomp-{trial,ovh}_<時刻>/ と、その trial の中の estimate.txt
#   実行：cd ~/Workspace/plasma-bench && bash $S/2_estimate.sh
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="${PLASMA_BENCH:-$PWD}"
HOURS_MAX=${HOURS_MAX:-3}
cd "${PB}"

TAG=qr-gomp-trial ROUNDS=1 NB_LIST="32 192" bash "${HERE}/1_run.sh"
TRIAL=$(ls -dt results/benchmark/*_qr-gomp-trial_* | head -1)
TAG=qr-gomp-ovh KINDS="stamp trace" SIZES="1024 4096" NB_LIST="32 192" ROUNDS=5 bash "${HERE}/1_run.sh"
OVH=$(ls -dt results/benchmark/*_qr-gomp-ovh_* | head -1)

set +e
python3 "${HERE}/estimate.py" --trial "${TRIAL}" --ovh "${OVH}" --hours-max "${HOURS_MAX}" 2>&1 | tee "${TRIAL}/estimate.txt"
st=${PIPESTATUS[0]}
echo "試走: ${TRIAL}  オーバーヘッド: ${OVH}"
exit "${st}"
