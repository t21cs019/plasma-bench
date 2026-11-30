#!/usr/bin/env bash
# =============================================================================
# 4_sweep.sh — 4つのカーネルを1コアで、nb・ib の全格子で測る（kernel_bench、方法 B）
#
#   既定：size 4096（NoFlush の MAT_SIZE と同じ意味）、nb 32〜512（STEP 4）、ib 4〜nb/2（STEP 4）、
#         N_IT 50（1点 50 回、1回ずつの時間を残す）、CORE 1（CPU 0 は割り込みを受けやすいので避ける）、REPS 1:2:3:4:5
#   最後に確かめ（CHECK=1）：nb 32・64・96・128・192・256・384・512 の全 ib で
#         dtsmqr を方法 A（Trans・qr）、方法 A と B（NoTrans・random ＝ 過去の NoFlush と同じ呼び方）、dormqr を方法 A。
#   見積もり：STEP=32 REPS=e CHECK=0 で流し、かかった時間 × 8 × 5 が本番の目安。
#
#   結果：results/kernel-bench_<時刻>/
#     summary_<kernel>_r<rep>.csv … 1点1行（mean・median・min・max）
#     raw_<kernel>_r<rep>.csv.gz  … 1回ごとの時間（kernel,nb,ib,mode,trans,init,it,time）
#     check_*.csv(.gz)            … 確かめの分
#     timer.txt                   … 時計の細かさと空の区間の時間
#     meta.txt・clock.txt・run.log
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"
KB="${KB:-${HOME}/Library/Tune_SSRFB/kernel_bench}"
KERNELS="${KERNELS:-dgeqrt dtsqrt dormqr dtsmqr}"
REPS="${REPS:-1:2:3:4:5}"
SIZE="${SIZE:-4096}"; NB_MIN="${NB_MIN:-32}"; NB_MAX="${NB_MAX:-512}"; STEP="${STEP:-4}"; IB_MIN="${IB_MIN:-4}"
N_IT="${N_IT:-50}"; CORE="${CORE:-1}"; CHECK="${CHECK:-1}"
OUT="${PB}/results/kernel-bench_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee -a "${OUT}/run.log") 2>&1

[ -x "${KB}" ] || { echo "[ERROR] ${KB} が無い。先に 2_build_gomp.sh"; exit 1; }
ldd "${KB}" | grep -qE 'iomp5|mkl|not found' && { echo "[ERROR] kernel_bench が libiomp5・MKL を読む／足りない。3_verify.sh を見る"; exit 1; }
NODE=$(lscpu -p=CPU,NODE | awk -F, -v c="${CORE}" '!/^#/ && $1 == c {print $2}')
[ -n "${NODE}" ] || { echo "[ERROR] CPU ${CORE} が無い"; exit 1; }
NUMA=(numactl --physcpubind="${CORE}" --membind="${NODE}")
export OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1

other_cpu() { ps -eo user:20,pcpu --sort=-pcpu | awk -v me="$(whoami)" 'NR>1 && $1!=me {s+=$2} END {printf "%.0f", s}'; }
o=$(other_cpu)
[ "${o}" -gt 100 ] && { echo "[ERROR] 他のユーザーの CPU が ${o}%。流さない。ユーザーに伝える"; exit 1; }

{
    echo "date: $(date '+%F %T')  host: $(hostname)"
    echo "plasma-bench: $(git -C "${PB}" rev-parse --short HEAD)  branch: $(git -C "${PB}" branch --show-current)"
    echo "kernel_bench: ${KB}  md5 $(md5sum "${KB}" | cut -d' ' -f1)"
    ldd "${KB}" | grep -E 'plasma|openblas|gomp|iomp|mkl'
    python3 -c "import ctypes,sys; l=ctypes.CDLL(sys.argv[1]); l.openblas_get_config.restype=ctypes.c_char_p; print('openblas_get_config:', l.openblas_get_config().decode())" "${HOME}/Library/openblas/lib/libopenblas.so"
    cat "${HOME}/Library/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
    echo "KERNELS=${KERNELS} REPS=${REPS} SIZE=${SIZE} NB=${NB_MIN}-${NB_MAX} STEP=${STEP} IB_MIN=${IB_MIN} N_IT=${N_IT} CORE=${CORE} NODE=${NODE} CHECK=${CHECK}"
    echo "numactl ${NUMA[*]:1}"
    echo "other_users_cpu_pct=${o}  uptime: $(uptime)"
    echo; echo "# lscpu"; lscpu
} > "${OUT}/meta.txt"

# 固定したコアのクロック（60 秒ごと）
( while :; do awk -v c="${CORE}" -v t="$(date '+%F %T')" '/^processor/ {p=$3} /^cpu MHz/ && p==c {print t, $4}' /proc/cpuinfo; sleep 60; done ) > "${OUT}/clock.txt" &
SAMPLER=$!
trap 'kill ${SAMPLER} 2>/dev/null || true' EXIT

# $1=kernel $2=summary の CSV $3=raw の CSV $4..=kernel_bench の追加の引数。NB_LIST の各 nb で ib の全格子
run_grid() {
    local k=$1 sum=$2 raw=$3; shift 3
    for nb in ${NB_LIST}; do
        "${NUMA[@]}" "${KB}" -k "${k}" -n "${nb}" -I "${IB_MIN}:$((nb / 2)):${STEP}" -s "${SIZE}" -r "${N_IT}" -o "${raw}" "$@" > "${OUT}/.tmp"
        grep '^#' "${OUT}/.tmp" | head -1 >> "${OUT}/timer.txt"
        if [ -s "${sum}" ]; then grep -v '^#' "${OUT}/.tmp" | tail -n +2 >> "${sum}"; else grep -v '^#' "${OUT}/.tmp" > "${sum}"; fi
    done
    rm -f "${OUT}/.tmp"
}

NB_LIST=$(seq "${NB_MIN}" "${STEP}" "${NB_MAX}" | tr '\n' ' ')
IFS=: read -r -a REP_LIST <<< "${REPS}"
for rep in "${REP_LIST[@]}"; do
    for k in ${KERNELS}; do
        echo "===== r${rep} ${k} 始まり $(date '+%T')  other_cpu=$(other_cpu)% ====="
        SECONDS=0
        run_grid "${k}" "${OUT}/summary_${k}_r${rep}.csv" "${OUT}/raw_${k}_r${rep}.csv"
        gzip -f "${OUT}/raw_${k}_r${rep}.csv"
        echo "===== r${rep} ${k} 終わり ${SECONDS} 秒  点の数 $(( $(wc -l < "${OUT}/summary_${k}_r${rep}.csv") - 1 )) ====="
    done
done

if [ "${CHECK}" = 1 ]; then
    NB_LIST="32 64 96 128 192 256 384 512"
    echo "===== 確かめ 始まり $(date '+%T') ====="
    run_grid dtsmqr "${OUT}/check_dtsmqr_A_T_qr.csv"     /dev/null -m A -t T -x qr
    run_grid dtsmqr "${OUT}/check_dtsmqr_A_N_random.csv" /dev/null -m A -t N -x random
    run_grid dtsmqr "${OUT}/check_dtsmqr_B_N_random.csv" "${OUT}/check_dtsmqr_B_N_random_raw.csv" -m B -t N -x random
    run_grid dormqr "${OUT}/check_dormqr_A_T_qr.csv"     /dev/null -m A -t T -x qr
    gzip -f "${OUT}/check_dtsmqr_B_N_random_raw.csv"
    echo "===== 確かめ 終わり $(date '+%T') ====="
fi
echo "other_users_cpu_pct_end=$(other_cpu)  uptime: $(uptime)" >> "${OUT}/meta.txt"
echo "[完了] ${OUT}"
