# lib.sh — このキャンペーンのスクリプトが共通に使う関数（source して使う）
# 呼ぶ側で HERE（このディレクトリ）と PB（plasma-bench の直下）を決めておく。

BIN="${BIN:-${PB}/results/kernel-par_bin}"          # 新しい kernel_bench と obshim.so の置き場（git に入れない）
KB="${KB:-${BIN}/kernel_bench_par}"
SHIM="${SHIM:-${BIN}/obshim.so}"
IB_TABLE="${IB_TABLE:-${HERE}/ib_table.csv}"

# 他のユーザーの CPU 使用率の合計（%）
other_cpu() { ps -eo user:20,pcpu --sort=-pcpu | awk -v me="$(whoami)" 'NR>1 && $1!=me {s+=$2} END {printf "%.0f", s+0}'; }

# p スレッドに使う CPU の並び。p = 1 は 12-01 の1コアと同じ CORE（既定 1。CPU 0 は割り込みを受けやすい）、
# p > 1 は 0..p-1（L3 を共有する 4 コアの組を丸ごと使うため。0_check.sh の lscpu で組を確かめる）
cpus_for_p() { if [ "$1" = 1 ]; then echo "${CORE:-1}"; else echo "0-$(( $1 - 1 ))"; fi; }

# CPU の固定。numactl が無ければ（devbox の確かめ用）taskset で代わりにする
pin_cmd() {   # $1 = CPU の並び。結果は配列 PIN に入れる
    if command -v numactl > /dev/null; then
        local node; node=$(lscpu -p=CPU,NODE | awk -F, -v c="${1%%-*}" '!/^#/ && $1 == c {print $2}')
        PIN=(numactl --physcpubind="$1" --membind="${node:-0}")
    else
        PIN=(taskset -c "$1")
    fi
}

# nb ごとの ib：1コアでの best ib（12-01）と nb/4。同じなら1つ。$1 = kernel、$2 = nb
ibs_for() {
    local best
    best=$(awk -F, -v k="$1" -v n="$2" 'NR > 1 && $1 == k && $2 == n {print $3; exit}' "${IB_TABLE}")
    [ -n "${best}" ] || { echo "[ERROR] ${IB_TABLE} に ${1} nb ${2} が無い" >&2; return 1; }
    printf '%s\n' "${best}" "$(( $2 / 4 ))" | sort -n -u | tr '\n' ' '
}

# 実効クロックの取り方を決める。結果は CLOCK_METHOD に入れる
#   perf_percpu  : perf stat -A -C <CPU> が使える（CPU ごと。プロセスの分も取る）
#   perf_process : プロセスの分だけ（perf_event_paranoid が高いとき）
#   cpuinfo_mhz  : perf が使えない。/proc/cpuinfo の MHz を 0.5 秒ごとに別プロセスで記録する
detect_clock() {
    CLOCK_METHOD=cpuinfo_mhz; PERF_EV="cycles,task-clock"
    command -v perf > /dev/null || return 0
    local f; f=$(mktemp)
    for ev in "cycles,task-clock" "cycles:u,task-clock"; do
        if perf stat -x, -e "${ev}" -o "${f}" -- sh -c 'i=0; while [ $i -lt 20000 ]; do i=$((i+1)); done' > /dev/null 2>&1 \
           && awk -F, '$3 ~ /^cycles/ && $1 ~ /^[0-9.]+$/ {ok=1} END {exit !ok}' "${f}"; then
            CLOCK_METHOD=perf_process; PERF_EV="${ev}"
            if perf stat -x, -A -C "${CORE:-1}" -e "${ev}" -o "${f}" -- sleep 0.2 > /dev/null 2>&1 \
               && awk -F, '$4 ~ /^cycles/ && $2 ~ /^[0-9.]+$/ {ok=1} END {exit !ok}' "${f}"; then
                CLOCK_METHOD=perf_percpu
            fi
            break
        fi
    done
    rm -f "${f}"
}

# perf の出力（-x,）から GHz（cycles ÷ task-clock）。$1 = ファイル、$2 = 1 なら -A の形（先頭が CPU 列）
perf_ghz() {
    awk -F, -v a="$2" '{o = (a == 1) ? 1 : 0}
        $(3+o) ~ /^cycles/ && $(1+o) ~ /^[0-9.]+$/ {c += $(1+o)}
        $(3+o) ~ /^task-clock/ && $(1+o) ~ /^[0-9.]+$/ {t += $(1+o)}
        END {if (t > 0) printf "%.4f,%.0f,%.3f", c / (t * 1e6), c, t; else printf ",,"}' "$1"
}
