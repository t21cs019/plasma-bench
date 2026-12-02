#!/usr/bin/env bash
# =============================================================================
# status.sh — どの size・反復が終わったかを一目で見る（読むだけ）。見積もりも直して出す
#   使い方: bash scripts/hpc/epyc7543/campaigns/2026-12-02_bench-gomp/status.sh [結果の置き場所]
#           （既定 results/bench-gomp。devbox の試しは results/bench-gomp_trial）
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"
OUT_ROOT=${1:-${PB}/results/bench-gomp}
DONE_DIR="${OUT_ROOT}/epyc_s1_smt-off_gomp"

# TASK.md の見積もり（秒、1 size・1反復、--test=y）。過去の EPYC の GFlops から出したもの（12-02 に検算ありへ戻した）
declare -A EST=([1024]=1091 [2048]=2499 [4096]=6507 [8192]=7041 [16384]=44202)
declare -A NPT=([1024]=3963 [2048]=3963 [4096]=3963 [8192]=1022 [16384]=1022)
declare -A NNB=([1024]=121 [2048]=121 [4096]=121 [8192]=61 [16384]=61)

[ -d "${OUT_ROOT}" ] || { echo "まだ何もない: ${OUT_ROOT}"; exit 0; }
if flock -n "${OUT_ROOT}/.lock" true 2>/dev/null; then echo "いま流れているもの: なし"
else echo "いま流れているもの: あり（$(ls -t "${OUT_ROOT}"/work/*/run.log 2>/dev/null | head -1 | xargs -r dirname | xargs -r basename)）"; fi
echo

hm() { awk -v s="$1" 'BEGIN {printf "%d:%02d", s / 3600, (s % 3600) / 60}'; }

printf '%-6s %-4s %-14s %6s %5s %8s %8s %6s  %s\n' size rep 状態 行数 欠測 実時間 見積もり 待ち分 要確認nb
act_sum=0; est_sum=0; remain=0; sus_sum=0; sus_left=0
# 要確認の nb（work/.../suspect_nb.txt。同じ nb は1つと数える）と、取り直し（redo）が済んだか
sus_col() {
    local w=$1 n
    SUS="-"
    [ -s "${w}/suspect_nb.txt" ] || return 0
    n=$(awk -F'\t' '$1 ~ /^[0-9]+$/ {print $1}' "${w}/suspect_nb.txt" | sort -u | wc -l)
    sus_sum=$((sus_sum + n))
    if [ -f "${w}/redo/final_name.txt" ] && [ -f "${OUT_ROOT}/epyc_s1_smt-off_gomp_redo/$(cat "${w}/redo/final_name.txt")" ]; then SUS="${n}（取り直し済）"
    else sus_left=$((sus_left + n)); SUS="${n}"; fi
}
for s in 1024 2048 4096 8192 16384; do
    for r in 1 2 3 4 5; do
        w="${OUT_ROOT}/work/size${s}_r${r}"
        rows="-"; zeros="-"; t="-"; wait="-"
        if [ -f "${w}/final_name.txt" ] && [ -f "${DONE_DIR}/$(cat "${w}/final_name.txt")" ]; then
            f="${DONE_DIR}/$(cat "${w}/final_name.txt")"
            st="済"
            rows=$(( $(wc -l < "${f}") - 1 ))
            zeros=$(awk -F, 'NR > 1 && $5 + 0 <= 0' "${f}" | wc -l)
            [ "${rows}" -eq "${NPT[$s]}" ] || st="済*(格子外)"   # 試し（nb を絞ったもの）。倍率に入れない
        elif [ -d "${w}" ]; then
            st="途中 $(ls "${w}"/nb[0-9]*.csv 2>/dev/null | wc -l)/${NNB[$s]}nb"
            remain=$((remain + EST[$s]))
        else
            st="未"
            remain=$((remain + EST[$s]))
        fi
        if [ -f "${w}/nb_times.csv" ]; then
            sec=$(awk -F, 'NR > 1 {s += $3} END {printf "%.0f", s}' "${w}/nb_times.csv")
            wait=$(awk -F, 'NR > 1 {s += $7} END {print s + 0}' "${w}/nb_times.csv")
            t=$(hm "${sec}")
            if [ "${st}" = 済 ]; then act_sum=$((act_sum + sec)); est_sum=$((est_sum + EST[$s])); fi
        fi
        sus_col "${w}"
        printf '%-6s %-4s %-14s %6s %5s %8s %8s %6s  %s\n' "${s}" "r${r}" "${st}" "${rows}" "${zeros}" "${t}" "$(hm "${EST[$s]}")" "${wait}" "${SUS}"
    done
done
echo
echo "期待の行数: size 1024・2048・4096 は ${NPT[1024]}、8192・16384 は ${NPT[8192]}。欠測は 0 が期待"
echo "要確認の nb（計測中に他ユーザーの CPU が上限を超えた・自動更新が動いた）: 計 ${sus_sum}、取り直しが済んでいないもの ${sus_left}"
echo "  （理由は work/size<S>_r<R>/suspect_nb.txt。終わった本は run_size.sh redo S R で取り直せる）"
if [ "${est_sum}" -gt 0 ]; then
    awk -v a="${act_sum}" -v e="${est_sum}" -v r="${remain}" 'BEGIN {
        k = a / e
        printf "済みの分: 実時間 %.1f 時間 / 見積もり %.1f 時間 → 倍率 %.2f\n", a / 3600, e / 3600, k
        printf "残り（未・途中の全体）: 見積もり %.1f 時間 → 倍率で直すと %.1f 時間\n", r / 3600, r * k / 3600
        printf "size ごとの1反復（直したもの）: 1024 %.1f h, 2048 %.1f h, 4096 %.1f h, 8192 %.1f h, 16384 %.1f h\n",
            1091 * k / 3600, 2499 * k / 3600, 6507 * k / 3600, 7041 * k / 3600, 44202 * k / 3600
    }'
else
    awk -v r="${remain}" 'BEGIN {printf "残り: 見積もり %.1f 時間（まだ直していない。size 1024 r1 が終わると倍率が出る）\n", r / 3600}'
fi
# 試し（上の格子に無い work/）
other=$(ls -d "${OUT_ROOT}"/work/*/ 2>/dev/null | grep -vE '/size(1024|2048|4096|8192|16384)_r[1-5]/$' || true)
if [ -n "${other}" ]; then
    echo; echo "格子の外の work/:"
    for w in ${other}; do
        n=$(ls "${w}"nb[0-9]*.csv 2>/dev/null | wc -l)
        fin=$([ -f "${w}final_name.txt" ] && cat "${w}final_name.txt" || echo "（まだ）")
        sus_col "${w%/}"
        echo "  $(basename "${w}")  nb ${n} 個  正規の名前: ${fin}  要確認の nb: ${SUS}"
    done
fi
