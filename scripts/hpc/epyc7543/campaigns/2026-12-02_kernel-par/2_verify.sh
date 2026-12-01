#!/usr/bin/env bash
# =============================================================================
# 2_verify.sh — kernel_bench_par の確かめ（計測ではない。3〜5 分）
#   1. リンク：gomp の ~/Library/plasma・~/Library/openblas だけを読む
#   2. 正しさ（-C）：4 カーネル × indep・qrstep（K = 0 と N/2）× shim なし・あり、p = P_VERIFY（既定 32）、size 1024
#        indep  … 全スレッドの結果がスレッド 0 と同じ
#        qrstep … 1 スレッドで順に流した結果と同じ（差 0）、入力から変わっている、
#                 dormqr・dtsmqr は列ごとの 2 乗和が保たれる（相対 1e-12 以下）
#      スレッドの CPU：p 個がすべて別で、期待の CPU の並びと同じ、計測の前後で動いていない
#   3. shim：obshim の記録で blas_memory_alloc が数えられている（n_alloc > 0。shim がカーネルの BLAS 呼び出しに効いている）
#   4. クロックの取り方（perf が使えるか）
#   5. p = 1 の indep と 1 コアの結果（12-01 の ~/Library/Tune_SSRFB/kernel_bench）の比（同じ CPU、交互に 3 回）
#        期待：0.95〜1.05。0.90〜1.10 の外なら NG
#   結果：results/kernel-par_verify_<時刻>/log.txt。最後が「[完了] NG なし」ならよい
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"
OUT="${PB}/results/kernel-par_verify_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
L="${HOME}/Library"
P_VERIFY="${P_VERIFY:-32}"; SIZE_VERIFY="${SIZE_VERIFY:-1024}"
KB1="${KB1:-${L}/Tune_SSRFB/kernel_bench}"            # 12-01 の 1 コアの kernel_bench（比べる相手）
NG=0
ok() { echo "[ok] $*"; }
ng() { echo "[NG] $*"; NG=$((NG+1)); }
export OPENBLAS_NUM_THREADS=1 OMP_PLACES=cores OMP_PROC_BIND=close

[ -x "${KB}" ] || { echo "[ERROR] ${KB} が無い。先に 1_build.sh"; exit 1; }
cat "${BIN}/VERSION.txt" 2>/dev/null
o=$(other_cpu); echo "other_users_cpu_pct=${o}"
[ "${o}" -gt 100 ] && { echo "[ERROR] 他のユーザーの CPU が ${o}%。流さない。ユーザーに伝える"; exit 1; }

echo "## 1. リンク"
d=$(ldd "${KB}")
grep -E 'plasma|openblas|gomp|iomp|mkl|not found' <<< "${d}"
grep -qE 'iomp5|mkl' <<< "${d}" && ng "libiomp5 か MKL を読む" || ok "libiomp5・MKL なし"
grep -q 'not found' <<< "${d}" && ng "見つからないライブラリ" || ok "すべて見つかる"
grep -E 'libplasma' <<< "${d}" | grep -qv "${L}/plasma/lib" && ng "libplasma が ~/Library/plasma/lib の外" || ok "libplasma は ~/Library/plasma/lib"
grep -E 'libopenblas' <<< "${d}" | grep -qv "${L}/openblas/lib" && ng "libopenblas が ~/Library/openblas/lib の外" || ok "libopenblas は ~/Library/openblas/lib"

# $1 = shim（none|tls）$2 = p、残りは kernel_bench の引数。出力は ${OUT}/last.txt
runkb() {
    local shim=$1 p=$2; shift 2
    local cpus; cpus=$(cpus_for_p "${p}"); pin_cmd "${cpus}"
    local -a pre=()
    [ "${shim}" = tls ] && pre=(env LD_PRELOAD="${SHIM}" OBSHIM_MODE=tls OBSHIM_OUT="${OUT}/obshim_last.jsonl")
    OMP_NUM_THREADS="${p}" "${PIN[@]}" "${pre[@]}" "${KB}" "$@" -p "${p}" > "${OUT}/last.txt" 2>&1
}
# 期待の CPU の並び（"0-31" → "0;1;...;31"）
expect_cpus() { local a=${1%%-*} b=${1##*-}; seq -s';' "${a}" "${b}"; }

echo; echo "## 2a. 診断（12-01 の NG の原因）：比べる相手を OMP 1 本で計算するか（既定）、前のまま p 本か（KB_SERIAL_OMP=keep）"
echo "#   期待：既定は 0。keep は 0 でない（1e-15 台）かもしれない。keep の値は判定に使わず、書き写すだけ"
for k in dormqr dtsmqr; do
    for e in default keep; do
        KB_SERIAL_OMP=${e} runkb none "${P_VERIFY}" -k "${k}" -n 64 -i 16 -s "${SIZE_VERIFY}" -r 3 -P qrstep -K 0 -C
        echo "${k} K=0 serial=${e}: $(grep -oE 'serial_omp_threads=[0-9]+' "${OUT}/last.txt") $(grep -oE 'max_abs_diff_vs_serial=[^ ]+' "${OUT}/last.txt")"
    done
done | tee "${OUT}/diag_serial_omp.txt"

echo; echo "## 2. 正しさ（p = ${P_VERIFY}、size ${SIZE_VERIFY}、nb 64、ib 16、-C）"
N=$(( SIZE_VERIFY / 64 ))
for k in dgeqrt dtsqrt dormqr dtsmqr; do
  for shim in none tls; do
    for mk in "indep 0" "qrstep 0" "qrstep $(( N / 2 ))"; do
        read -r mode K <<< "${mk}"
        tag="${k} ${mode} K=${K} shim=${shim}"
        runkb "${shim}" "${P_VERIFY}" -k "${k}" -n 64 -i 16 -s "${SIZE_VERIFY}" -r 3 -P "${mode}" -K "${K}" -C
        ex=$?
        cat "${OUT}/last.txt" >> "${OUT}/correctness.txt"
        [ "${ex}" = 0 ] || { ng "${tag}: 終了コード ${ex}"; tail -3 "${OUT}/last.txt"; continue; }
        if [ "${mode}" = indep ]; then
            grep -q 'max_abs_diff_vs_thread0=0.000e+00' "${OUT}/last.txt" && ok "${tag}: スレッド 0 と同じ" || ng "${tag}: スレッド 0 と違う"
        else
            l=$(grep 'max_abs_diff_vs_serial' "${OUT}/last.txt")
            grep -q 'max_abs_diff_vs_serial=0.000e+00 max_abs_diff_T=0.000e+00' <<< "${l}" && ok "${tag}: 順に流した結果と同じ" || ng "${tag}: 順に流した結果と違う: ${l}"
            awk '{for (i = 1; i <= NF; i++) if ($i ~ /^changed_from_input=/) {split($i, a, "="); exit !(a[2] + 0 > 0)}}' <<< "${l}" \
                && ok "${tag}: 入力から変わっている" || ng "${tag}: 入力から変わっていない"
            if [ "${k}" = dormqr ] || [ "${k}" = dtsmqr ]; then
                r=$(sed -n 's/.*max_rel_change_colnorm2=\([^ ]*\).*/\1/p' "${OUT}/last.txt")
                awk -v r="${r}" 'BEGIN {exit !(r != "" && r + 0 < 1e-12)}' && ok "${tag}: 2 乗和が保たれる（${r}）" || ng "${tag}: 2 乗和が保たれない（${r}）"
            fi
        fi
        cs=$(sed -n 's/^# cpus_start=\([^ ]*\) cpus_end=\(.*\)$/\1 \2/p' "${OUT}/last.txt")
        read -r c0 c1 <<< "${cs}"
        ex_c=$(expect_cpus "$(cpus_for_p "${P_VERIFY}")")
        s0=$(tr ';' '\n' <<< "${c0}" | sort -n | tr '\n' ';' | sed 's/;$//')
        [ "${s0}" = "${ex_c}" ] && [ "${c0}" = "${c1}" ] && ok "${tag}: CPU ${c0}" || ng "${tag}: CPU が期待と違う（start ${c0} end ${c1}、期待 ${ex_c}）"
        if [ "${shim}" = tls ] && { [ "${k}" = dormqr ] || [ "${k}" = dtsmqr ]; }; then
            na=$(grep -o '"n_alloc":[0-9]*' "${OUT}/obshim_last.jsonl" | head -1 | cut -d: -f2)
            [ "${na:-0}" -gt 0 ] && ok "${tag}: obshim n_alloc=${na}" || ng "${tag}: obshim が数えていない（n_alloc=${na:-なし}）"
        fi
    done
  done
done

echo; echo "## 3. obshim の記録の例（最後の分）"
head -c 600 "${OUT}/obshim_last.jsonl"; echo

echo; echo "## 4. クロックの取り方"
detect_clock
echo "CLOCK_METHOD=${CLOCK_METHOD} PERF_EV=${PERF_EV}"
if [ "${CLOCK_METHOD}" != cpuinfo_mhz ]; then
    cpus=$(cpus_for_p "${P_VERIFY}"); pin_cmd "${cpus}"
    A=(); [ "${CLOCK_METHOD}" = perf_percpu ] && A=(-A -C "${cpus}")
    OMP_NUM_THREADS="${P_VERIFY}" perf stat -x, "${A[@]}" -e "${PERF_EV}" -o "${OUT}/perf_try.csv" -- \
        "${PIN[@]}" "${KB}" -k dtsmqr -n 64 -i 16 -s 4096 -r 20 -P qrstep -p "${P_VERIFY}" > /dev/null
    echo "GHz,cycles,task_clock_ms = $(perf_ghz "${OUT}/perf_try.csv" "$([ "${CLOCK_METHOD}" = perf_percpu ] && echo 1 || echo 0)")"
fi

echo; echo "## 5. p = 1 の indep と 1 コア（CPU $(cpus_for_p 1)、N_IT 50、中央値の比 = indep ÷ 1 コア）"
[ -x "${KB1}" ] || { echo "[warn] ${KB1} が無いので、kernel_bench_par の 1 コアの動作（コードは 12-01 と同じ）と比べる"; KB1="${KB}"; }
for k in dtsmqr dormqr; do for nb in 64 192; do
    ib=$(awk -F, -v k="${k}" -v n="${nb}" 'NR > 1 && $1 == k && $2 == n {print $3; exit}' "${IB_TABLE}")   # 1 コアの best ib
    for r in 1 2 3; do
        pin_cmd "$(cpus_for_p 1)"
        a=$(OMP_NUM_THREADS=1 "${PIN[@]}" "${KB1}" -k "${k}" -n "${nb}" -i "${ib}" -r 50 | tail -1 | cut -d, -f10)
        b=$(OMP_NUM_THREADS=1 "${PIN[@]}" "${KB}" -k "${k}" -n "${nb}" -i "${ib}" -r 50 -P indep -p 1 | tail -1 | cut -d, -f14)
        q=$(awk -v a="${a}" -v b="${b}" 'BEGIN {if (a > 0) printf "%.4f", b / a}')
        echo "${k} nb ${nb} ib ${ib} r${r}: 1core ${a}  indep_p1 ${b}  比 ${q}"
        awk -v q="${q}" 'BEGIN {exit !(q >= 0.90 && q <= 1.10)}' || ng "${k} nb ${nb} r${r}: 比 ${q} が 0.90〜1.10 の外"
        awk -v q="${q}" 'BEGIN {exit !(q >= 0.95 && q <= 1.05)}' || echo "[warn] ${k} nb ${nb} r${r}: 比 ${q} が 0.95〜1.05 の外"
    done
done; done
rm -f "${OUT}/last.txt"
gzip -f "${OUT}/correctness.txt"
echo
[ "${NG}" = 0 ] && echo "[完了] NG なし。次は 3_sweep.sh（見積もり）" || echo "[止める] NG が ${NG} 個。ユーザーに伝える"
