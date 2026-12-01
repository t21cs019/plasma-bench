#!/usr/bin/env bash
# =============================================================================
# 2_estimate.sh — 試走（全条件 1 巡）して本番の見込み時間を出す（tmux の中で。1 分ほど）
#
#   1. 試走：1_run.sh を ROUNDS=1・TAG=startup-split-trial で（ほかの変数はそのまま渡る）
#   2. 見込み ＝ 1 巡の時間（loop_sec.txt）× 本番の巡の数（ROUNDS、既定 30）＋ 2 分。MAX_MIN（既定 30）分を超えたら [止める]
#   結果：results/startup-split-trial_<時刻>/ と、その中の estimate.txt
#   実行：cd ~/Workspace/plasma-bench && bash $S/2_estimate.sh
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="${PLASMA_BENCH:-$PWD}"
ROUNDS_MAIN=${ROUNDS:-30}
MAX_MIN=${MAX_MIN:-30}
cd "${PB}"

TAG=startup-split-trial ROUNDS=1 bash "${HERE}/1_run.sh"
TRIAL=$(ls -dt results/startup-split-trial_* | head -1)

set +e
python3 "${HERE}/check_rg.py" estimate --dir "${TRIAL}" --rounds "${ROUNDS_MAIN}" --max-min "${MAX_MIN}" 2>&1 | tee "${TRIAL}/estimate.txt"
st=${PIPESTATUS[0]}
echo "試走: ${TRIAL}"
exit "${st}"
