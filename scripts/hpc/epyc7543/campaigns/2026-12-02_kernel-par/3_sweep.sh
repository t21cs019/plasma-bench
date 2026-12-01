#!/usr/bin/env bash
# =============================================================================
# 3_sweep.sh — カーネルを p 並列で測る（kernel_bench_par、方法 B）
#
#   既定の条件：
#     KERNELS  dtsmqr dormqr          MODES  indep qrstep        SIZE 4096   N_IT 50   REPS 1:2:3
#     NB_LIST  64 96 128 192          ib     1 コアの best ib（12-01、ib_table.csv）と nb/4（同じなら 1 つ）
#     P_LIST   1 8 16 32              KS     0 mid（qrstep だけ。mid = N/2、N = SIZE/nb の切り捨て。indep は K なし）
#     SHIMS    none tls               （tls = obshim.so を LD_PRELOAD。スレッドごとの作業領域）
#   1 点ごとに新しいプロセス。CPU の固定：p = 1 は CPU 1（12-01 の 1 コアと同じ）、p > 1 は CPU 0..p-1。
#     numactl --physcpubind --membind ＋ OMP_PLACES=cores OMP_PROC_BIND=close、OPENBLAS_NUM_THREADS=1。
#   shim のなし・ありは同じ条件で続けて流し、順番は回ごとに入れ替える。
#   実効クロック：perf stat（cycles・task-clock）。perf が使えなければ /proc/cpuinfo の MHz を 0.5 秒ごとに記録。
#     どちらを使ったかは meta.txt と runs.csv の clock_method。
#
#   見積もり（試走）：REPS=e N_IT=10 bash 3_sweep.sh。run.log の最後に見込みが出る。
#   止める条項：他のユーザーの CPU が 100% を超えたら始めない。途中で超えたら 1 分ごとに 30 分まで待ち、
#     それでも超えていれば止める。始めてから MAX_HOURS（既定 4）時間を超えたら、次の点に進まずに止める。
#
#   結果：results/kernel-par_<時刻>/
#     summary_r<rep>.csv          … 1 点 1 行（shim,rep, の後に kernel_bench の出力：kernel,mode,p,nb,ib,size,K,N,n_it,
#                                   trans,init,n_calls,mean,median,min,max,round_mean,round_median,round_min,round_max）
#     raw/raw_<kernel>_<mode>_<shim>_r<rep>.csv.gz … 1 回ごと（kernel,mode,p,nb,ib,K,thread,it,tile,time）
#     runs.csv                    … 1 点ごとの実行の記録（時刻・他のユーザーの CPU・終了コード・実効クロック）
#     info.txt                    … kernel_bench の # 行（スレッドの CPU、qrstep の形）
#     perf/ ・ clock_mhz.txt      … 実効クロックの元の数字
#     obshim/                     … obshim の記録（alloc の回数など。jsonl.gz）
#     meta.txt・run.log
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"
# shellcheck source=lib.sh
source "${HERE}/lib.sh"
KERNELS="${KERNELS:-dtsmqr dormqr}"; MODES="${MODES:-indep qrstep}"
NB_LIST="${NB_LIST:-64 96 128 192}"; P_LIST="${P_LIST:-1 8 16 32}"; KS="${KS:-0 mid}"; SHIMS="${SHIMS:-none tls}"
SIZE="${SIZE:-4096}"; N_IT="${N_IT:-50}"; REPS="${REPS:-1:2:3}"
MAX_HOURS="${MAX_HOURS:-4}"; TIMEOUT="${TIMEOUT:-600}"; MAX_OTHER_CPU="${MAX_OTHER_CPU:-100}"
OUT="${PB}/results/kernel-par_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}/raw" "${OUT}/perf" "${OUT}/obshim"
exec > >(tee -a "${OUT}/run.log") 2>&1

[ -x "${KB}" ] || { echo "[ERROR] ${KB} が無い。先に 1_build.sh"; exit 1; }
[ -f "${SHIM}" ] || { echo "[ERROR] ${SHIM} が無い。先に 1_build.sh"; exit 1; }
ldd "${KB}" | grep -qE 'iomp5|mkl|not found' && { echo "[ERROR] kernel_bench_par が libiomp5・MKL を読む／足りない。2_verify.sh を見る"; exit 1; }
command -v numactl > /dev/null || echo "[warn] numactl が無い。taskset で固定する（devbox の確かめ用。EPYC では起きないはず）"
o=$(other_cpu)
[ "${o}" -gt "${MAX_OTHER_CPU}" ] && { echo "[ERROR] 他のユーザーの CPU が ${o}%。流さない。ユーザーに伝える"; exit 1; }
export OPENBLAS_NUM_THREADS=1 OMP_PLACES=cores OMP_PROC_BIND=close
detect_clock

# 条件の一覧（1 行 = kernel nb ib p mode K）。回ごとに同じ順
CONDS=()
for k in ${KERNELS}; do
    for nb in ${NB_LIST}; do
        N=$(( SIZE / nb ))
        for ib in $(ibs_for "${k}" "${nb}"); do
            for p in ${P_LIST}; do
                for mode in ${MODES}; do
                    if [ "${mode}" = indep ]; then CONDS+=("${k} ${nb} ${ib} ${p} indep 0"); continue; fi
                    for K in ${KS}; do
                        [ "${K}" = mid ] && K=$(( N / 2 ))
                        CONDS+=("${k} ${nb} ${ib} ${p} qrstep ${K}")
                    done
                done
            done
        done
    done
done
IFS=: read -r -a REP_LIST <<< "${REPS}"
read -r -a SHIM_LIST <<< "${SHIMS}"
NRUN=$(( ${#CONDS[@]} * ${#SHIM_LIST[@]} * ${#REP_LIST[@]} ))

{
    echo "date: $(date '+%F %T')  host: $(hostname)"
    echo "plasma-bench: $(git -C "${PB}" rev-parse --short HEAD)  branch: $(git -C "${PB}" branch --show-current)"
    cat "${BIN}/VERSION.txt" 2>/dev/null
    echo "kernel_bench_par: ${KB}  md5 $(md5sum "${KB}" | cut -d' ' -f1)"
    echo "obshim.so: ${SHIM}  md5 $(md5sum "${SHIM}" | cut -d' ' -f1)"
    ldd "${KB}" | grep -E 'plasma|openblas|gomp|iomp|mkl'
    python3 -c "import ctypes,sys; l=ctypes.CDLL(sys.argv[1]); l.openblas_get_config.restype=ctypes.c_char_p; print('openblas_get_config:', l.openblas_get_config().decode())" "${HOME}/Library/openblas/lib/libopenblas.so" || true
    cat "${HOME}/Library/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
    echo "KERNELS=${KERNELS} MODES=${MODES} NB_LIST=${NB_LIST} P_LIST=${P_LIST} KS=${KS} SHIMS=${SHIMS}"
    echo "SIZE=${SIZE} N_IT=${N_IT} REPS=${REPS} MAX_HOURS=${MAX_HOURS} TIMEOUT=${TIMEOUT} 点の数（1 回）=${#CONDS[@]} 実行の数=${NRUN}"
    echo "CPU: p=1 は $(cpus_for_p 1)、p>1 は 0..p-1。OMP_PLACES=${OMP_PLACES} OMP_PROC_BIND=${OMP_PROC_BIND} OPENBLAS_NUM_THREADS=${OPENBLAS_NUM_THREADS}"
    echo "clock_method=${CLOCK_METHOD} PERF_EV=${PERF_EV} perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null)"
    echo "THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null)"
    echo "other_users_cpu_pct=${o}  uptime: $(uptime)"
    echo "# ib の表（ib_table.csv の使う行）"
    for k in ${KERNELS}; do for nb in ${NB_LIST}; do grep -E "^${k},${nb}," "${IB_TABLE}"; done; done
    echo; echo "# lscpu"; lscpu
    echo; echo "# lscpu -p=CPU,CORE,SOCKET,NODE,CACHE"; lscpu -p=CPU,CORE,SOCKET,NODE,CACHE
} > "${OUT}/meta.txt"

SAMPLER=""
if [ "${CLOCK_METHOD}" = cpuinfo_mhz ]; then
    # 代わり：使う CPU（0..最大の p-1 と p=1 の CPU）の MHz を 0.5 秒ごとに（時刻は UNIX 秒）
    MAXP=$(printf '%s\n' ${P_LIST} | sort -n | tail -1)
    ( while :; do
        awk -v t="$(date +%s.%N)" -v m="${MAXP}" '/^processor/ {p=$3} /^cpu MHz/ && p < m {printf "%s %d %s\n", t, p, $4}' /proc/cpuinfo
        sleep 0.5
      done ) > "${OUT}/clock_mhz.txt" &
    SAMPLER=$!
fi
trap '[ -n "${SAMPLER}" ] && kill ${SAMPLER} 2>/dev/null || true' EXIT

echo "rep,kernel,mode,p,nb,ib,K,shim,cpus,t_start,t_end,elapsed_s,other_cpu,exit,clock_method,ghz_proc,cycles_proc,task_clock_ms_proc,ghz_percpu,cycles_percpu,task_clock_ms_percpu" > "${OUT}/runs.csv"
KH="kernel,mode,p,nb,ib,size,K,N,n_it,trans,init,n_calls,mean,median,min,max,round_mean,round_median,round_min,round_max"

# 他のユーザーの CPU が多いときは待つ（1 分ごと、30 分まで）。それでも多ければ止める
wait_quiet() {
    local n=0 c
    while c=$(other_cpu); [ "${c}" -gt "${MAX_OTHER_CPU}" ]; do
        [ "${n}" -ge 30 ] && { echo "[STOP] 他のユーザーの CPU が ${c}% のまま 30 分。ここで止める（ここまでの結果は ${OUT}）"; exit 2; }
        echo "[wait] 他のユーザーの CPU が ${c}%。1 分待つ（${n}/30）"; sleep 60; n=$((n+1))
    done
}

# 1 点。$1 = rep、$2 = shim、$3.. = kernel nb ib p mode K
run_one() {
    local rep=$1 shim=$2 k=$3 nb=$4 ib=$5 p=$6 mode=$7 K=$8
    local cpus tag ex=0 t0 t1 oc
    cpus=$(cpus_for_p "${p}"); pin_cmd "${cpus}"
    tag="${k}_${mode}_p${p}_nb${nb}_ib${ib}_K${K}_${shim}_r${rep}"
    local -a pre=() perf1=() perf2=()
    [ "${shim}" = tls ] && pre=(env LD_PRELOAD="${SHIM}" OBSHIM_MODE=tls OBSHIM_OUT="${OUT}/obshim/${tag}.jsonl")
    case "${CLOCK_METHOD}" in
        perf_percpu)  perf1=(perf stat -x, -A -C "${cpus}" -e "${PERF_EV}" -o "${OUT}/perf/${tag}_percpu.csv" --)
                      perf2=(perf stat -x, -e "${PERF_EV}" -o "${OUT}/perf/${tag}_proc.csv" --) ;;
        perf_process) perf2=(perf stat -x, -e "${PERF_EV}" -o "${OUT}/perf/${tag}_proc.csv" --) ;;
    esac
    oc=$(other_cpu)
    t0=$(date +%s.%N)
    OMP_NUM_THREADS="${p}" timeout "${TIMEOUT}" "${perf1[@]}" "${perf2[@]}" "${PIN[@]}" "${pre[@]}" \
        "${KB}" -k "${k}" -n "${nb}" -i "${ib}" -s "${SIZE}" -r "${N_IT}" -P "${mode}" -p "${p}" -K "${K}" \
        -o "${OUT}/raw/raw_${k}_${mode}_${shim}_r${rep}.csv" > "${OUT}/.last" 2>&1 || ex=$?
    t1=$(date +%s.%N)
    local sum="${OUT}/summary_r${rep}.csv"
    [ -s "${sum}" ] || echo "shim,rep,${KH}" > "${sum}"
    grep -E "^${k},${mode}," "${OUT}/.last" | sed "s/^/${shim},${rep},/" >> "${sum}" || true
    sed "s/^/${tag} /" "${OUT}/.last" | grep -E "^${tag} (#|error)" >> "${OUT}/info.txt" || true
    local gp=",," gc=",,"
    [ -f "${OUT}/perf/${tag}_proc.csv" ] && gp=$(perf_ghz "${OUT}/perf/${tag}_proc.csv" 0)
    [ -f "${OUT}/perf/${tag}_percpu.csv" ] && gc=$(perf_ghz "${OUT}/perf/${tag}_percpu.csv" 1)
    echo "${rep},${k},${mode},${p},${nb},${ib},${K},${shim},${cpus},${t0},${t1},$(awk -v a="${t0}" -v b="${t1}" 'BEGIN {printf "%.2f", b - a}'),${oc},${ex},${CLOCK_METHOD},${gp},${gc}" >> "${OUT}/runs.csv"
    [ "${ex}" = 0 ] || { echo "[warn] 終了コード ${ex}: ${tag}"; tail -3 "${OUT}/.last"; }
}

echo "===== 始まり $(date '+%T')  点の数 ${#CONDS[@]} × shim ${#SHIM_LIST[@]} × 回 ${#REP_LIST[@]} = ${NRUN} 実行  clock_method=${CLOCK_METHOD} ====="
SECONDS=0
done_runs=0
for ri in "${!REP_LIST[@]}"; do
    rep=${REP_LIST[$ri]}
    if [ $(( ri % 2 )) = 0 ]; then order=("${SHIM_LIST[@]}"); else order=(); for (( s=${#SHIM_LIST[@]}-1; s>=0; s-- )); do order+=("${SHIM_LIST[$s]}"); done; fi
    echo "===== r${rep} 始まり $(date '+%T')  other_cpu=$(other_cpu)%  shim の順 ${order[*]} ====="
    prev=""
    for c in "${CONDS[@]}"; do
        read -r k nb ib p mode K <<< "${c}"
        if [ "${k} ${nb}" != "${prev}" ]; then
            wait_quiet
            echo "--- r${rep} ${k} nb ${nb}  $(date '+%T')  経過 ${SECONDS} 秒  済み ${done_runs}/${NRUN}  other_cpu=$(other_cpu)%"
            prev="${k} ${nb}"
        fi
        if [ "${SECONDS}" -gt $(( MAX_HOURS * 3600 )) ]; then
            echo "[STOP] ${MAX_HOURS} 時間を超えた。ここで止める（済み ${done_runs}/${NRUN}。結果は ${OUT}）"; exit 3
        fi
        for shim in "${order[@]}"; do
            run_one "${rep}" "${shim}" ${c}
            done_runs=$((done_runs + 1))
        done
    done
    for f in "${OUT}"/raw/raw_*_r"${rep}".csv; do [ -f "${f}" ] && gzip -f "${f}"; done
    echo "===== r${rep} 終わり $(date '+%T')  経過 ${SECONDS} 秒 ====="
done
for f in "${OUT}"/obshim/*.jsonl; do [ -f "${f}" ] && gzip -f "${f}"; done
rm -f "${OUT}/.last"
echo "other_users_cpu_pct_end=$(other_cpu)  uptime: $(uptime)" >> "${OUT}/meta.txt"
echo "===== 終わり ${SECONDS} 秒（${done_runs} 実行）====="
if [ "${N_IT}" != 50 ] || [ "${#REP_LIST[@]}" != 3 ]; then
    # 見積もり：1 実行の時間は「準備」＋「N_IT に比例する分」。上限として全体が N_IT に比例するとみなす
    awk -v t="${SECONDS}" -v n="${N_IT}" -v r="${#REP_LIST[@]}" 'BEGIN {
        u = t * (50 / n) * (3 / r);
        printf "[見積もり] この試走 %d 秒。本番（N_IT 50、3 回）の見込みの上限 = %d 秒 × 50/%d × 3/%d = %.0f 秒（%.1f 時間）\n", t, t, n, r, u, u / 3600 }'
fi
echo "[完了] ${OUT}"
