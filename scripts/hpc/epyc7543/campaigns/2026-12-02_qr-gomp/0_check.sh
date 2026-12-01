#!/usr/bin/env bash
# =============================================================================
# 0_check.sh — 流す前の確かめ（計測ではない。1〜2 分。何も変えない。shim の .so を作るだけ）
#
#   1. 他のユーザーの CPU
#   2. plasmatest が gomp のもの（~/Library/plasma）で、legacy・libiomp5・MKL を読まないこと
#   3. 4つのカーネルが libplasma_core_blas の中で PLT 経由で呼ばれること（＝LD_PRELOAD で横取りできる）
#   4. perf（-k CLOCK_MONOTONIC）が使えるか
#   5. obshim・trshim を作り、p = P（既定 32）で小さい QR に trace を付けて、呼ばれた回数が理屈と合うこと
#   最後が「[完了] NG なし」ならよい。[NG] が1つでもあれば止めてユーザーに伝える。
#   実行：cd ~/Workspace/plasma-bench && bash $S/0_check.sh   → results/qr-gomp_check_<時刻>/log.txt
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export MACHINE=epyc7543
PB="${PLASMA_BENCH:-$PWD}"
P=${P:-32}
OUT="${PB}/results/qr-gomp_check_$(date +%Y%m%d_%H%M%S)"
mkdir -p "${OUT}"
exec > >(tee "${OUT}/log.txt") 2>&1
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"
hpc_setup
L="${HOME}/Library"
PT="${L}/plasma/bin/plasmatest"
NG=0
ok() { echo "[ok] $*"; }
ng() { echo "[NG] $*"; NG=$((NG+1)); }
echo "# $(date '+%F %T') host=$(hostname) branch=$(git -C "${REPO}" branch --show-current) $(git -C "${REPO}" rev-parse --short HEAD)"

echo; echo "## 1. 他のユーザーの CPU（期待：100 以下）"
oc=$(ps -eo user:20,pcpu | awk -v me="$(id -un)" 'NR>1 && $1!=me {s+=$2} END{printf "%.0f", s+0}')
echo "other_users_cpu_pct=${oc}"; ps -eo user:20,pcpu,etime,args --sort=-pcpu | head -6
[ "${oc}" -le 100 ] && ok "他のユーザー ${oc}%" || ng "他のユーザーの CPU が ${oc}%（流さない）"

echo; echo "## 2. plasmatest（期待：~/Library/plasma・~/Library/openblas・libgomp だけ）"
[ -x "${PT}" ] || { ng "${PT} が無い"; echo "[止める]"; exit 1; }
echo "plasmatest md5 $(md5sum "${PT}" | cut -d' ' -f1)"
cat "${L}/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
LDD=$(ldd "${PT}")
grep -E 'plasma|openblas|gomp|iomp|mkl|not found' <<< "${LDD}"
grep -qE 'legacy|iomp5|mkl|not found' <<< "${LDD}" && ng "legacy・libiomp5・MKL を読む、または見つからない" || ok "legacy・libiomp5・MKL なし"
grep -E 'libplasma' <<< "${LDD}" | grep -v "${L}/plasma/lib/" > /dev/null && ng "libplasma が ~/Library/plasma/lib の外" || ok "libplasma は ~/Library/plasma/lib"
grep -E 'libopenblas' <<< "${LDD}" | grep -v "${L}/openblas/lib/" > /dev/null && ng "libopenblas が ~/Library/openblas/lib の外" || ok "libopenblas は ~/Library/openblas/lib"
grep -q libgomp <<< "${LDD}" && ok "libgomp" || ng "libgomp を読まない"
readelf -d "${PT}" | grep -E 'RPATH|RUNPATH'
[ -e "${L}/legacy-iomp" ] && echo "（~/Library/legacy-iomp はある：過去のもの。使わない）"

echo; echo "## 3. 横取りできるか（libplasma_core_blas の JUMP_SLOT と、call <...@plt> の呼び出し元）"
CORE=$(readlink -f "$(awk '/libplasma_core_blas/ {print $3}' <<< "${LDD}")")
echo "libplasma_core_blas: ${CORE}  md5 $(md5sum "${CORE}" | cut -d' ' -f1)"
RELOC=$(objdump -R "${CORE}")
DIS=$(objdump -d --no-show-raw-insn "${CORE}")
for k in dgeqrt dtsqrt dormqr dtsmqr; do
    grep -qE "JUMP_SLOT +plasma_core_${k}(@|$)" <<< "${RELOC}" && ok "JUMP_SLOT plasma_core_${k}" || ng "plasma_core_${k} の JUMP_SLOT が無い（横取りできない）"
    awk -v k="plasma_core_${k}@plt" '/^[0-9a-f]+ </ {f=$2} index($0, "<" k ">") && /call/ {print "  " f " -> " k}' <<< "${DIS}" | sort | uniq -c
    awk -v k="plasma_core_omp_${k}._omp_fn" -v c="plasma_core_${k}@plt" '/^[0-9a-f]+ </ {f=$2} index(f, k) && index($0, "<" c ">") && /call/ {n++} END {exit n ? 0 : 1}' <<< "${DIS}" \
        && ok "タスク plasma_core_omp_${k} から PLT 経由" || ng "タスク plasma_core_omp_${k} が PLT を通らない"
done
LP=$(readlink -f "$(awk '/libplasma\.so/ {print $3}' <<< "${LDD}")")
echo "（参考）libplasma.so の中の call <plasma_core_d{geqrt,tsqrt,ormqr,tsmqr}@plt>: $(objdump -d --no-show-raw-insn "${LP}" | grep -cE 'call.*<plasma_core_d(geqrt|tsqrt|ormqr|tsmqr)@plt>') 個（タスクの中身は libplasma_core_blas にあるので 0 でよい）"

echo; echo "## 4. perf"
PERF_OK=0
if command -v perf > /dev/null; then
    perf --version
    echo "perf_event_paranoid=$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null) kptr_restrict=$(cat /proc/sys/kernel/kptr_restrict 2>/dev/null)"
    PEV=cpu-clock; [ "$(cat /proc/sys/kernel/perf_event_paranoid 2>/dev/null || echo 2)" -ge 2 ] && PEV=cpu-clock:u
    perf record -k CLOCK_MONOTONIC -e "${PEV}" -F 999 -o "${OUT}/p.data" -- sh -c 'i=0; while [ $i -lt 200000 ]; do i=$((i+1)); done' > "${OUT}/perf_rec.txt" 2>&1 \
        && { ok "perf record -k CLOCK_MONOTONIC（${PEV}）"; PERF_OK=1; } || ng "perf record が失敗（${OUT}/perf_rec.txt）"
    perf script -i "${OUT}/p.data" -F comm,tid,time,ip,sym,symoff,dso 2>/dev/null | head -2
    echo "monotonic now: $(awk '{print $1}' /proc/uptime)（perf の time 列がこれに近い桁なら CLOCK_MONOTONIC）"
    rm -f "${OUT}/p.data"
else
    echo "perf が無い（perf・perftls・perftrace は 1_run.sh が外す）"
fi

echo; echo "## 5. shim を作り、小さい QR で trace を確かめる（p = ${P}）"
for s in obshim trshim; do
    gcc -O2 -Wall -fPIC -shared -o "${HERE}/shim/${s}.so" "${HERE}/shim/${s}.c" -ldl -lpthread && ok "build ${s}.so" || ng "build ${s}.so"
done
hpc_select_nodes "${P}"
hpc_set_cond close bind
export OMP_NUM_THREADS="${P}"
for c in "1024 64 16 stamp" "1024 96 24 tls" "2048 192 48 stamp"; do
    read -r s nb ib m <<< "${c}"
    tp="${OUT}/trace_s${s}_nb${nb}_${m}"
    numactl "${NUMACTL_ARGS[@]}" env LD_PRELOAD="${HERE}/shim/obshim.so ${HERE}/shim/trshim.so" OBSHIM_MODE="${m}" OBSHIM_OUT="${tp}.obshim.jsonl" \
        TRSHIM_OUT="${tp}" "${PT}" dgeqrf --dim="${s}x${s}" --nb="${nb}" --ib="${ib}" --test=n > "${tp}.raw.txt" 2>&1
    t=$(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print $3; exit}' "${tp}.raw.txt")
    echo "size ${s} nb ${nb} ib ${ib} obshim=${m}: Time=${t:-?}"
    python3 "${HERE}/check_trace.py" --prefix "${tp}" --size "${s}" --nb "${nb}" --ib "${ib}" --time "${t:-0}" --out "${tp}" \
        && ok "trace の回数が理屈と合う（size ${s} nb ${nb}）" || ng "trace が理屈と合わない（size ${s} nb ${nb}）"
    grep -o '"threads_seen":[0-9]*' "${tp}.json"
    [ -f "${tp}.bin" ] && gzip -f "${tp}.bin"
done
if [ "${PERF_OK}" = 1 ]; then
    echo "### perftrace の試し（size 1024 nb 64）"
    tp="${OUT}/perftrace_s1024_nb64"
    perf record -k CLOCK_MONOTONIC -e "${PEV}" -F 9999 -o "${OUT}/p.data" -- numactl "${NUMACTL_ARGS[@]}" env LD_PRELOAD="${HERE}/shim/obshim.so ${HERE}/shim/trshim.so" \
        OBSHIM_MODE=stamp OBSHIM_OUT="${tp}.obshim.jsonl" TRSHIM_OUT="${tp}" "${PT}" dgeqrf --dim=1024x1024 --nb=64 --ib=16 --test=n > "${tp}.raw.txt" 2> "${tp}.rec.txt"
    t=$(awk '$3 ~ /^[0-9]+\.[0-9]+$/ && $4 ~ /^[0-9]+\.[0-9]+$/ {print $3; exit}' "${tp}.raw.txt")
    perf script -i "${OUT}/p.data" --ns --show-task-events -F comm,tid,time,ip,sym,symoff,dso 2>/dev/null | gzip > "${tp}.script.gz"
    rm -f "${OUT}/p.data"
    python3 "${HERE}/check_trace.py" --prefix "${tp}" --size 1024 --nb 64 --ib 16 --time "${t:-0}" && ok "perftrace の trace" || ng "perftrace の trace"
    gzip -f "${tp}.bin"
    python3 "${HERE}/analyze_trace.py" --trace "${tp}" --perf "${tp}.script.gz" --threads "${P}" --out "${tp}" \
        && ok "analyze_trace.py（perf の振り分け）" || ng "analyze_trace.py が失敗"
fi

echo; echo "## 6. 空き"
df -h "${PB}" | tail -1
echo
[ "${NG}" = 0 ] && echo "[完了] NG なし。次は 2_estimate.sh" || echo "[止める] NG が ${NG} 個。ユーザーに伝える"
