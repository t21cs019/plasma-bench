#!/usr/bin/env bash
# =============================================================================
# run_size.sh — EPYC 7543 で、タイル QR のベンチマーク（nb・ib の全格子）を gomp の PLASMA で
#               1 size × 1 反復ぶん流す。止まっても同じコマンドで続きから再開する。
#
#   使い方（リポジトリの直下で。tmux の中で）:
#       bash scripts/hpc/epyc7543/campaigns/2026-12-02_bench-gomp/run_size.sh 1024 1
#       bash scripts/hpc/epyc7543/campaigns/2026-12-02_bench-gomp/run_size.sh check   # 事前確認だけ（計測しない）
#       bash scripts/hpc/epyc7543/campaigns/2026-12-02_bench-gomp/run_size.sh ab      # 検算あり・なしの GFlops の比べ（約 5 分）
#
#   検算（plasmatest の --test）：12-02 に検算あり（--test=y、過去と同じ）へ戻した。12-01〜02 は --test=n だったが、
#       検算の有無で GFlops が変わった（size 1024 で −14%、2048 で +6%）。以下の2行は 12-01 の記録：本番は --test=n（検算なし）。検算は分解の後に
#       行われ、GFlops は分解だけの時間から出るので値は変わらないはず。それを `ab` で先に確かめる。
#       代わりに、各 size・反復の最初に2点だけ --test=y で流し、pass かを確かめる（FAILED なら止める）。
#
#   格子（過去の epyc_s1_smt-off と同じ。tileQR_data の spec/plan.yaml）:
#       p = 32、nb 32〜512、ib 8〜nb/2。刻みは nb も ib も size ≤ 4096 で 4、それより大きいと 8
#       1 size・1反復の点の数：size ≤ 4096 は 3963、8192・16384 は 1022
#   測り方は scripts/hpc/lib/tileqr_sweep.sh と同じ：common.sh の関数で numactl（--cpunodebind・--membind）、
#       12-02 から OMP_PLACES・OMP_PROC_BIND は付けない（固定なし。BIND=close で前の固定あり）、`python -m plasma_perf bench tileqr --trials 1`
#       （plasmatest dgeqrf、--test=y。GFlops は分解だけの時間から出る）。
#       違いは nb を1つずつ呼ぶこと（再開と、nb ごとの他ユーザーの確認のため）だけ。
#
#   結果: results/bench-gomp/
#       epyc_s1_smt-off_gomp/epyc-gomp_size<S>_nb32-512_th32_t1_<開始の日付>_<時刻>.csv   … 終わったものだけ
#           （tileQR_data の raw_data/<config>/ にそのまま置ける名前。列 threads,size,nb,ib,GFlops）
#           同じ名前の _meta.txt・_affinity.txt・_clock.txt・_nbtimes.txt・_waits.txt
#       work/size<S>_r<REP>/   … 途中のもの（nb ごとの nbNNN.csv、run.log など）。終わっても消さない
#
#   再開: 終わった nb（work/.../nbNNN.csv）は飛ばす。途中で止まった nb は .partial を aborted/ に移して最初から。
#         正規の結果（epyc_s1_smt-off_gomp/ の CSV）は、全 nb がそろって行数が合ったときに mv で一度に置く。
#
#   上書きできる変数（devbox での試しなど。既定から変えると結果は results/bench-gomp_trial/ に入る）:
#       P（32）、NB_MIN（32）、NB_MAX（512）、STEP（size で 4 か 8）、TEST（y。n にすると試し扱い）
#       CPU_LIMIT（100。他ユーザーの合計 % がこれを超えたら待つ）、WAIT_MAX（120。1つの nb の前に待つ上限・分。超えたら止める）
#       OUT_ROOT（結果の置き場所）
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PB="$(cd "${HERE}/../../../../.." && pwd)"

CONFIG_NAME=epyc_s1_smt-off_gomp      # tileQR_data の config（raw_data/<config>/）
NODE_TAG=epyc-gomp                    # ファイル名の先頭（tileQR_data の node）。gomp で測ったことが名前で分かる
IB_MIN=8

MODE=run
if [ "${1:-}" = check ] || [ "${1:-}" = ab ] || [ "${1:-}" = bindab ]; then
    MODE=$1
    SIZE=1024; REP=0
else
    SIZE=${1:?"使い方: run_size.sh SIZE REP（例 run_size.sh 1024 1）／ run_size.sh check"}
    REP=${2:?"使い方: run_size.sh SIZE REP（例 run_size.sh 1024 1）"}
fi
[[ "${SIZE}" =~ ^[0-9]+$ && "${REP}" =~ ^[0-9]+$ ]] || { echo "[ERROR] SIZE と REP は数字"; exit 1; }

if [ "${SIZE}" -le 4096 ]; then STEP_DEF=4; else STEP_DEF=8; fi
P=${P:-32}; NB_MIN=${NB_MIN:-32}; NB_MAX=${NB_MAX:-512}; STEP=${STEP:-${STEP_DEF}}
CPU_LIMIT=${CPU_LIMIT:-100}; WAIT_MAX=${WAIT_MAX:-120}
BIND=${BIND:-none}   # 12-02 に固定なしへ変えた（bindab：固定ありは同じ点の回の CV 7.0%、固定なし 3.2%。平均・最適 nb は同じ）
[ "${BIND}" = none ] || [ "${BIND}" = close ] || { echo "[ERROR] BIND は none か close"; exit 1; }
TEST=${TEST:-y}   # 12-02 に検算ありへ戻した（検算なしは size 1024 で −14%、2048 で +6% と GFlops が変わった）
[ "${TEST}" = n ] || [ "${TEST}" = y ] || { echo "[ERROR] TEST は n か y"; exit 1; }

TRIAL=0
[ "${P}" = 32 ] && [ "${NB_MIN}" = 32 ] && [ "${NB_MAX}" = 512 ] && [ "${STEP}" = "${STEP_DEF}" ] && [ "${TEST}" = y ] && [ "${BIND}" = none ] || TRIAL=1
case " 1024 2048 4096 8192 16384 " in *" ${SIZE} "*) ;; *) TRIAL=1 ;; esac
if [ "${TRIAL}" = 1 ]; then
    OUT_ROOT=${OUT_ROOT:-${PB}/results/bench-gomp_trial}
    echo "[note] 本番と違う条件（P=${P} SIZE=${SIZE} NB=${NB_MIN}-${NB_MAX} STEP=${STEP} TEST=${TEST} BIND=${BIND}）。結果は ${OUT_ROOT}"
else
    OUT_ROOT=${OUT_ROOT:-${PB}/results/bench-gomp}
fi
DONE_DIR="${OUT_ROOT}/${CONFIG_NAME}"
WORK="${OUT_ROOT}/work/size${SIZE}_r${REP}"
mkdir -p "${OUT_ROOT}"

# --- 前の条件（検算なし）の結果が残っていたら止める（12-02）--------------------------
if [ "${MODE}" = run ] && [ -f "${WORK}/cond.txt" ] && { ! grep -q "test=${TEST} " "${WORK}/cond.txt" || ! grep -q "bind=${BIND} " "${WORK}/cond.txt"; }; then
    echo "[ERROR] ${WORK} は別の条件（$(cat "${WORK}/cond.txt")）の結果。TASK.md 3.0b のとおり results/bench-gomp を移してから流す"
    exit 1
fi

# --- すでに終わっていれば何もしない ---------------------------------------------
if [ "${MODE}" = run ] && [ -f "${WORK}/final_name.txt" ] && [ -f "${DONE_DIR}/$(cat "${WORK}/final_name.txt")" ]; then
    echo "[済み] size ${SIZE} r${REP}: ${DONE_DIR}/$(cat "${WORK}/final_name.txt")"
    exit 0
fi

# --- 同時に2つ流さない ----------------------------------------------------------
exec 9> "${OUT_ROOT}/.lock"
flock -n 9 || { echo "[ERROR] 別の run_size.sh が動いている（${OUT_ROOT}/.lock）。終わるのを待つ"; exit 1; }

# --- 環境（tileqr_sweep.sh と同じ関数）-------------------------------------------
export MACHINE=epyc7543
# shellcheck source=/dev/null
source "${PB}/scripts/hpc/lib/common.sh"
hpc_setup                       # cd リポジトリ、plasma-workspace の config.sh（PLASMA_TEST など）、PY、SMT
other_cpu() { python3 "${HERE}/other_cpu.py" 2; }

# --- gomp の plasmatest を読んでいるか（legacy の libiomp5・/usr/local/lib の libplasma なら止める）---
check_libs() {
    local want="${HOME}/Library/plasma/bin/plasmatest" l
    [ "$(readlink -f "${PLASMA_TEST}")" = "$(readlink -f "${want}")" ] \
        || { echo "[ERROR] PLASMA_TEST=${PLASMA_TEST} が ${want} でない"; exit 1; }
    [ -z "${LD_PRELOAD:-}" ] || { echo "[ERROR] LD_PRELOAD=${LD_PRELOAD} が設定されている。外してから流す"; exit 1; }
    l=$(ldd "${PLASMA_TEST}")
    if echo "${l}" | grep -qE 'libiomp5|libmkl|/usr/local/lib|legacy-iomp'; then
        echo "[ERROR] plasmatest が legacy（libiomp5・MKL・/usr/local/lib）を読む:"; echo "${l}"; exit 1
    fi
    echo "${l}" | grep -qE "libplasma\.so.* => ${HOME}/Library/plasma/lib/" \
        || { echo "[ERROR] libplasma が ~/Library/plasma/lib から読まれていない:"; echo "${l}"; exit 1; }
    echo "${l}" | grep -qE "libopenblas\.so.* => ${HOME}/Library/openblas/lib/" \
        || { echo "[ERROR] libopenblas が ~/Library/openblas/lib から読まれていない:"; echo "${l}"; exit 1; }
    echo "${l}" | grep -q 'libgomp' || { echo "[ERROR] libgomp を読んでいない:"; echo "${l}"; exit 1; }
    echo "[ok] plasmatest は gomp（$(echo "${l}" | grep -oE 'libgomp[^ ]* => [^ ]*')）"
}
check_libs

if [ "${SMT_TAG}" != smt-off ]; then
    if [ "${TRIAL}" = 1 ]; then echo "[note] SMT が ${SMT_TAG}（試しなので続ける）"
    else echo "[ERROR] SMT が ${SMT_TAG}。過去（epyc_s1_smt-off）と条件が違うので流さない。ユーザーに伝える"; exit 1; fi
fi

hpc_select_nodes "${P}"
hpc_set_cond "${BIND}" bind
TAG=$(hpc_cond_tag "${BIND}" bind)

# --- 事前確認だけ（check）--------------------------------------------------------
if [ "${MODE}" = check ]; then
    D="${OUT_ROOT}/check_$(date +%Y%m%d_%H%M%S)"
    mkdir -p "${D}"
    {
        hpc_meta
        echo; echo "# === 確認 ==="
        echo "other_users_cpu_pct=$(other_cpu)（合計 %、いちばん使っているユーザー）"
        hpc_check_cores "${P}"
        hpc_check_affinity "${P}" "${BIND}" "${D}/affinity.txt"
        echo "plasmatest md5: $(md5sum "$(readlink -f "${PLASMA_TEST}")" | cut -d' ' -f1)"
        cat "${HOME}/Library/plasma/README.txt" 2>/dev/null || echo "(~/Library/plasma/README.txt なし)"
        df -h "${PB}" | tail -1
        hpc_snapshot "check"
    } 2>&1 | tee "${D}/log.txt"
    echo "[完了] ${D}/log.txt"
    exit 0
fi

# --- 検算あり・なしの比べ（ab）---------------------------------------------------------
#   既定：size 1024、nb 64・128・192・256、ib 8〜nb/2（刻み 8）の 40 点を、--test=y と --test=n で交互に 3 巡。
#   巡ごとに順番を入れ替える（奇数巡 y→n、偶数巡 n→y）。比べるのは同じ (nb, ib) の GFlops。
#   変えられる（12-02 に追加。nb 128 だけ検算なしが遅かった件の確かめ）：
#     AB_SIZE（1024）、AB_NBS（"64 128 192 256"）、AB_ROUNDS（3）
if [ "${MODE}" = ab ]; then
    AB_SIZE=${AB_SIZE:-1024}; AB_NBS=${AB_NBS:-"64 128 192 256"}; AB_ROUNDS=${AB_ROUNDS:-3}
    AB_EXPECT=0; for nb in ${AB_NBS}; do AB_EXPECT=$((AB_EXPECT + $(seq 8 8 $((nb / 2)) | wc -l))); done
    D="${OUT_ROOT}/ab_s${AB_SIZE}_$(date +%Y%m%d_%H%M%S)"
    mkdir -p "${D}"
    exec > >(exec 9>&-; tee -a "${D}/log.txt") 2>&1
    hpc_meta > "${D}/meta.txt"
    echo "plasmatest md5: $(md5sum "$(readlink -f "${PLASMA_TEST}")" | cut -d' ' -f1)" >> "${D}/meta.txt"
    echo "AB_SIZE=${AB_SIZE} AB_NBS=${AB_NBS} AB_ROUNDS=${AB_ROUNDS} 点の数=${AB_EXPECT}" | tee -a "${D}/meta.txt"
    hpc_check_affinity "${P}" close "${D}/affinity.txt"
    for round in $(seq 1 "${AB_ROUNDS}"); do
        if [ $((round % 2)) = 0 ]; then order="n y"; else order="y n"; fi
        for nb in ${AB_NBS}; do
            for t in ${order}; do
                wait_o=$(other_cpu); o=${wait_o%% *}
                [ "${o}" -le "${CPU_LIMIT}" ] || { echo "[STOP] 他のユーザーの CPU が ${wait_o}%。空いてから流し直す"; exit 3; }
                numactl "${NUMACTL_ARGS[@]}" \
                    "${PY}" -m plasma_perf bench tileqr \
                        --size "${AB_SIZE}" --threads "${P}" --test "${t}" \
                        --nb-min "${nb}" --nb-max "${nb}" --ib-min 8 --step 8 \
                        --trials 1 --output "${D}/r${round}_nb${nb}_test${t}.csv" >> "${D}/points.log" 2>&1 \
                    || { echo "[ERROR] round ${round} nb ${nb} test=${t} で失敗。止める（${D}/points.log）"; exit 1; }
                echo "$(date '+%T') round ${round} nb ${nb} test=${t} other=${o}%"
            done
        done
    done
    python3 -I - "${D}" "${AB_EXPECT}" "${AB_ROUNDS}" <<'PYEOF' | tee "${D}/summary.txt"
import csv, glob, os, re, statistics as st, sys
d = sys.argv[1]; expect = int(sys.argv[2]); rounds = int(sys.argv[3])
g = {}
for f in glob.glob(os.path.join(d, "r*_nb*_test*.csv")):
    m = re.search(r"r(\d+)_nb(\d+)_test([yn])", f)
    for row in csv.DictReader(open(f)):
        g.setdefault((int(row["nb"]), int(row["ib"])), {}).setdefault(m.group(3), []).append(float(row["GFlops"]))
out = open(os.path.join(d, "ab.csv"), "w")
out.write("nb,ib,median_y,median_n,ratio_n_over_y\n")
ratios, zeros, bynb = [], 0, {}
for (nb, ib), v in sorted(g.items()):
    zeros += sum(x <= 0 for x in v.get("y", []) + v.get("n", []))
    if len(v.get("y", [])) < rounds or len(v.get("n", [])) < rounds:
        print(f"[NG] nb {nb} ib {ib}: {rounds} 巡そろっていない"); continue
    my, mn = st.median(v["y"]), st.median(v["n"])
    r = mn / my if my > 0 else float("nan")
    ratios.append(r); bynb.setdefault(nb, []).append(r)
    out.write(f"{nb},{ib},{my:.4f},{mn:.4f},{r:.4f}\n")
print(f"点の数 {len(ratios)}（期待 {expect}）、欠測 {zeros}（期待 0）")
for nb, rs in sorted(bynb.items()):
    below = sum(r < 1 for r in rs)
    flag = "  ← 差あり（中央値が 5% 以上ずれる）" if abs(st.median(rs) - 1) >= 0.05 else ""
    print(f"nb {nb}: 検算なし／あり の中央値 {st.median(rs):.3f}（{min(rs):.3f}〜{max(rs):.3f}、{len(rs)} 点、1 未満 {below} 点）{flag}")
m = st.median(ratios) if ratios else float("nan")
print(f"全体: 検算なし／あり の中央値 {m:.3f}")
ok = len(ratios) == expect and zeros == 0 and abs(m - 1) <= 0.02
print("[判定] " + ("OK（中央値の差が 2% 以内）。本番を検算なしで流してよい" if ok
      else "要確認（中央値の差が 2% を超えた、または点が欠けた）。本番を流さずユーザーに伝える"))
PYEOF
    echo "[完了] ${D}/summary.txt"
    exit 0
fi

# --- スレッドの固定あり・なしの比べ（bindab。12-02 追加）--------------------------------
#   gomp・固定ありで 5 回のばらつきが大きい（size 1024 の CV 3.6〜9.4%、過去の libiomp5・固定なしは 0.4〜1.0%）。
#   固定（OMP_PLACES=cores OMP_PROC_BIND=close）の有無だけを変え、同じ点を交互に流して比べる。
#   numactl（--cpunodebind・--membind）は両方とも同じ（EPYC 7543 は NUMA ノード 1 つなので実質なし）。検算あり。
#   変えられる：BA_SIZE（1024）、BA_NBS（"64 80 96 112 128 192 256"）、BA_ROUNDS（10）。ib は 8〜nb/2 の 8 刻み
if [ "${MODE}" = bindab ]; then
    BA_SIZE=${BA_SIZE:-1024}; BA_NBS=${BA_NBS:-"64 80 96 112 128 192 256"}; BA_ROUNDS=${BA_ROUNDS:-10}
    D="${OUT_ROOT}/bindab_s${BA_SIZE}_$(date +%Y%m%d_%H%M%S)"
    mkdir -p "${D}"
    exec > >(exec 9>&-; tee -a "${D}/log.txt") 2>&1
    hpc_meta > "${D}/meta.txt"
    echo "BA_SIZE=${BA_SIZE} BA_NBS=${BA_NBS} BA_ROUNDS=${BA_ROUNDS} test=y numactl ${NUMACTL_ARGS[*]}" | tee -a "${D}/meta.txt"
    for c in close none; do
        hpc_set_cond "${c}" bind
        hpc_check_affinity "${P}" "${c}" "${D}/affinity_${c}.txt"
        echo "${c}: OMP_PLACES=${OMP_PLACES:-（なし）} OMP_PROC_BIND=${OMP_PROC_BIND:-（なし）}" | tee -a "${D}/meta.txt"
    done
    for round in $(seq 1 "${BA_ROUNDS}"); do
        if [ $((round % 2)) = 0 ]; then order="none close"; else order="close none"; fi
        for nb in ${BA_NBS}; do
            for c in ${order}; do
                wait_o=$(other_cpu); o=${wait_o%% *}
                [ "${o}" -le "${CPU_LIMIT}" ] || { echo "[STOP] 他のユーザーの CPU が ${wait_o}%。空いてから流し直す"; exit 3; }
                hpc_set_cond "${c}" bind
                numactl "${NUMACTL_ARGS[@]}" \
                    "${PY}" -m plasma_perf bench tileqr \
                        --size "${BA_SIZE}" --threads "${P}" --test y \
                        --nb-min "${nb}" --nb-max "${nb}" --ib-min 8 --step 8 \
                        --trials 1 --output "${D}/r${round}_nb${nb}_${c}.csv" >> "${D}/points.log" 2>&1 \
                    || { echo "[ERROR] round ${round} nb ${nb} ${c} で失敗。止める（${D}/points.log）"; exit 1; }
                echo "$(date '+%T') round ${round} nb ${nb} bind=${c} other=${o}%"
            done
        done
    done
    python3 -I - "${D}" "${BA_SIZE}" <<'PYEOF' | tee "${D}/summary.txt"
import csv, glob, os, re, statistics as st, sys
d, size = sys.argv[1], int(sys.argv[2])
fl = 4 / 3 * size**3 + 2 * size**2 + 14 / 3 * size
g = {}
for f in glob.glob(os.path.join(d, "r*_nb*_*.csv")):
    m = re.search(r"r(\d+)_nb(\d+)_(close|none)\.csv$", f)
    for row in csv.DictReader(open(f)):
        g.setdefault((m.group(3), int(row["nb"]), int(row["ib"])), []).append((int(m.group(1)), float(row["GFlops"])))
out = open(os.path.join(d, "bindab.csv"), "w")
out.write("bind,nb,ib,n,mean_gflops,max_gflops,cv,frac_slow10\n")
res = {}
for (c, nb, ib), v in sorted(g.items()):
    x = [gf for _, gf in v]
    t = [fl / gf / 1e9 for gf in x if gf > 0]
    tmin = min(t)
    cv = st.pstdev(x) / st.mean(x)
    slow = sum(tt > 1.10 * tmin for tt in t) / len(t)
    res[(c, nb, ib)] = (st.mean(x), max(x), cv, slow)
    out.write(f"{c},{nb},{ib},{len(x)},{st.mean(x):.4f},{max(x):.4f},{cv:.4f},{slow:.3f}\n")
print("条件ごと（全点の中央値）：同じ点の回の変動 CV、各点の最短より 10% 超遅い回の割合")
for c in ("close", "none"):
    ks = [k for k in res if k[0] == c]
    print(f"  {c:5s}: 点 {len(ks)}、CV 中央値 {st.median(res[k][2] for k in ks):.3f}、10% 超遅い {st.median(res[k][3] for k in ks):.1%}（平均 {st.mean(res[k][3] for k in ks):.1%}）")
print("nb ごと：平均の GFlops の比 none/close（各 nb で ib 最大）、CV 中央値 close / none")
for nb in sorted({k[1] for k in res}):
    bc = max(res[k][0] for k in res if k[0] == "close" and k[1] == nb)
    bn = max(res[k][0] for k in res if k[0] == "none" and k[1] == nb)
    cc = st.median(res[k][2] for k in res if k[0] == "close" and k[1] == nb)
    cn = st.median(res[k][2] for k in res if k[0] == "none" and k[1] == nb)
    print(f"  nb {nb:3d}: close {bc:7.1f}  none {bn:7.1f}  比 {bn / bc:.3f}   CV {cc:.3f} / {cn:.3f}")
for c in ("close", "none"):
    best = max(((nb, max(res[k][0] for k in res if k[0] == c and k[1] == nb)) for nb in {k[1] for k in res}), key=lambda z: z[1])
    print(f"最適（この nb の中、平均）{c}: nb {best[0]}、{best[1]:.1f} GFlops")
PYEOF
    echo "[完了] ${D}/summary.txt"
    exit 0
fi

# --- 準備（初回）・再開 ------------------------------------------------------------
mkdir -p "${WORK}" "${DONE_DIR}"
LOG="${WORK}/run.log"
exec > >(exec 9>&-; tee -a "${LOG}") 2>&1
MD5=$(md5sum "$(readlink -f "${PLASMA_TEST}")" | cut -d' ' -f1)
COND="P=${P} SIZE=${SIZE} REP=${REP} NB=${NB_MIN}-${NB_MAX} STEP=${STEP} IB_MIN=${IB_MIN} test=${TEST} bind=${BIND} trials=1"

if [ ! -f "${WORK}/stamp.txt" ]; then
    date +%Y%m%d_%H%M%S > "${WORK}/stamp.txt"
    echo "${MD5}" > "${WORK}/plasmatest.md5"
    echo "${COND}" > "${WORK}/cond.txt"
    {
        hpc_meta
        echo
        echo "# === 計測条件 ==="
        echo "${COND}"
        echo "config: ${CONFIG_NAME}（${CONFIG}_gomp）  node(ファイル名): ${NODE_TAG}  tag: ${TAG}"
        echo "OMP_PLACES=${OMP_PLACES:-（なし）} OMP_PROC_BIND=${OMP_PROC_BIND:-（なし）} KMP_AFFINITY=${KMP_AFFINITY:-（なし）}"
        echo "numactl ${NUMACTL_ARGS[*]}"
        echo "plasmatest md5: ${MD5}"
        echo "branch: $(git -C "${PB}" branch --show-current 2>/dev/null || echo '?')"
        echo "CPU_LIMIT=${CPU_LIMIT} WAIT_MAX=${WAIT_MAX}"
        echo; echo "# === ~/Library/plasma/README.txt ==="
        cat "${HOME}/Library/plasma/README.txt" 2>/dev/null || echo "(なし)"
    } > "${WORK}/meta.txt"
    AFF="${WORK}/affinity.txt"
    echo "===== 開始 size ${SIZE} r${REP}  $(date '+%F %T') ====="
else
    [ "$(cat "${WORK}/plasmatest.md5")" = "${MD5}" ] \
        || { echo "[ERROR] plasmatest が前回と違う（md5 $(cat "${WORK}/plasmatest.md5") → ${MD5}）。混ぜられないので止める"; exit 1; }
    [ "$(cat "${WORK}/cond.txt")" = "${COND}" ] \
        || { echo "[ERROR] 条件が前回と違う（$(cat "${WORK}/cond.txt") → ${COND}）。止める"; exit 1; }
    AFF="${WORK}/affinity_resume_$(date +%Y%m%d_%H%M%S).txt"
    echo "===== 再開 size ${SIZE} r${REP}  $(date '+%F %T')（済みの nb: $(ls "${WORK}"/nb[0-9]*.csv 2>/dev/null | wc -l)）====="
    echo "# === 再開 $(date '+%F %T') plasma-bench $(git -C "${PB}" rev-parse --short HEAD 2>/dev/null) ===" >> "${WORK}/meta.txt"
fi
STAMP=$(cat "${WORK}/stamp.txt")
[ -f "${WORK}/nb_times.csv" ] || echo "nb,start,sec,points,zeros,other_cpu_pct,waited_min,mean_mhz" > "${WORK}/nb_times.csv"

# 待つ・止める（各 nb の前）。結果は WAITED（分）と OTHER（%）
wait_for_cpu() {
    local nb=$1 o
    WAITED=0
    while :; do
        o=$(other_cpu)
        OTHER=${o%% *}
        [ "${OTHER}" -le "${CPU_LIMIT}" ] && break
        if [ "${WAITED}" -ge "${WAIT_MAX}" ]; then
            echo "$(date '+%F %T') nb=${nb} other=${o} 待ち ${WAITED} 分で上限。止める" >> "${WORK}/waits.txt"
            echo "[STOP] 他のユーザーの CPU が ${o}%（${WAITED} 分待った）。止める。空いたら同じコマンドで再開する"
            exit 3
        fi
        echo "$(date '+%F %T') nb=${nb} other=${o} 1 分待つ（${WAITED} 分め）" | tee -a "${WORK}/waits.txt"
        sleep 60
        WAITED=$((WAITED + 1))
    done
}

wait_for_cpu "${NB_MIN}"

# 検算の代わりの確かめ（初回だけ）：この size で2点を --test=y で流し、pass かを見る。GFlops は使わない
if [ ! -f "${WORK}/test_check.txt" ]; then
    for nbib in "128 32" "256 64"; do
        set -- ${nbib}
        line=$(numactl "${NUMACTL_ARGS[@]}" env OMP_NUM_THREADS="${P}" "${PLASMA_TEST}" dgeqrf \
                   --dim="${SIZE}x${SIZE}" --nb="$1" --ib="$2" --test=y 2>&1 | grep -E '^ +(pass|FAILED) ' || true)
        echo "nb=$1 ib=$2: ${line:-（結果の行なし）}" >> "${WORK}/test_check.txt.tmp"
        case "${line}" in
            *pass*) ;;
            *) cat "${WORK}/test_check.txt.tmp"
               echo "[ERROR] 検算（--test=y）が pass にならない（nb $1 ib $2）。ビルドを疑う。止めてユーザーに伝える"; exit 1 ;;
        esac
    done
    mv "${WORK}/test_check.txt.tmp" "${WORK}/test_check.txt"
    { echo; echo "# === 検算の確かめ（--test=y、2点）==="; cat "${WORK}/test_check.txt"; } >> "${WORK}/meta.txt"
    echo "[ok] 検算の確かめ: $(grep -c pass "${WORK}/test_check.txt") 点 pass"
fi
hpc_snapshot "開始" >> "${WORK}/meta.txt"
hpc_check_cores "${P}" | tee -a "${WORK}/meta.txt"
hpc_check_affinity "${P}" "${BIND}" "${AFF}"

# クロック（60 秒ごと。全 CPU の平均・最小・最大 MHz）
mhz_now() { awk '/^cpu MHz/ {s += $4; n++; if (!mn || $4 < mn) mn = $4; if ($4 > mx) mx = $4}
                 END {if (n) printf "%.0f %.0f %.0f", s / n, mn, mx}' /proc/cpuinfo; }
[ -f "${WORK}/clock.txt" ] || echo "# 時刻 平均MHz 最小 最大（全 CPU、60 秒ごと）" > "${WORK}/clock.txt"
# fd 9（.lock）を閉じてから回す。閉じないと、本体が終わったあとも sleep がロックを最大 60 秒持ち、
# 続けて流した次の run_size.sh が「別の run_size.sh が動いている」で止まる（12-02 に EPYC で起きた）
# 12-02 2 回目の直し：sleep が stderr（tee へのパイプ）も持っていたので、tee が最大 60 秒残ってロックを持っていた。
# 裏の処理は stderr も閉じ、tee の側でも fd 9 を閉じ、終わるときは子の sleep も止める
( exec 9>&- 2>/dev/null; while :; do echo "$(date '+%F %T') $(mhz_now)"; sleep 60; done ) >> "${WORK}/clock.txt" &
SAMPLER=$!
trap 'pkill -P ${SAMPLER} 2>/dev/null; kill ${SAMPLER} 2>/dev/null || true' EXIT

# --- nb ごとに流す ----------------------------------------------------------------
mkdir -p "${WORK}/aborted"
TOTAL_EXPECT=0
for nb in $(seq "${NB_MIN}" "${STEP}" "${NB_MAX}"); do
    nexp=$(seq "${IB_MIN}" "${STEP}" $((nb / 2)) | wc -l)
    TOTAL_EXPECT=$((TOTAL_EXPECT + nexp))
    f="${WORK}/nb$(printf %03d "${nb}").csv"
    [ -f "${f}" ] && continue
    part="${f%.csv}.partial"
    if [ -e "${part}" ]; then
        mv "${part}" "${WORK}/aborted/$(basename "${part}")_$(date +%Y%m%d_%H%M%S)"
        echo "[note] 途中で止まった nb ${nb} のファイルを aborted/ に移した（${nb} は最初から）"
    fi

    wait_for_cpu "${nb}"
    t0=$(date '+%F %T'); e0=${EPOCHREALTIME}; rc=0
    numactl "${NUMACTL_ARGS[@]}" \
        "${PY}" -m plasma_perf bench tileqr \
            --size "${SIZE}" --threads "${P}" \
            --nb-min "${nb}" --nb-max "${nb}" --ib-min "${IB_MIN}" --step "${STEP}" \
            --test "${TEST}" --trials 1 --output "${part}" > "${WORK}/.nb.out" 2>&1 || rc=$?
    sec=$(awk -v a="${e0}" -v b="${EPOCHREALTIME}" 'BEGIN {printf "%.1f", b - a}')
    cat "${WORK}/.nb.out" >> "${WORK}/points.log"
    if [ "${rc}" -ne 0 ]; then
        tail -20 "${WORK}/.nb.out"
        echo "[ERROR] nb ${nb} で plasma_perf が終了コード ${rc}。止める（同じコマンドで nb ${nb} から再開できる）"
        exit 1
    fi
    rows=$(( $(wc -l < "${part}") - 1 ))
    if [ "${rows}" -ne "${nexp}" ]; then
        echo "[ERROR] nb ${nb} の行数 ${rows} が ${nexp} でない。止める（${part} を見る）"
        exit 1
    fi
    zeros=$(awk -F, 'NR > 1 && $5 + 0 <= 0' "${part}" | wc -l)
    mv "${part}" "${f}"
    echo "${nb},${t0},${sec},${rows},${zeros},${OTHER},${WAITED},$(mhz_now | cut -d' ' -f1)" >> "${WORK}/nb_times.csv"
    echo "$(date '+%T') nb=${nb} ${rows} 点 ${sec} 秒 欠測 ${zeros}  other=${OTHER}% 待ち ${WAITED} 分"
done

# --- まとめて正規の名前で置く ----------------------------------------------------------
hpc_snapshot "終了" >> "${WORK}/meta.txt"
NAME="${NODE_TAG}_size${SIZE}_nb${NB_MIN}-${NB_MAX}_th${P}_t1_${STAMP}.csv"
TMP="${WORK}/.final.csv"
first=1
for nb in $(seq "${NB_MIN}" "${STEP}" "${NB_MAX}"); do
    f="${WORK}/nb$(printf %03d "${nb}").csv"
    if [ "${first}" = 1 ]; then cat "${f}" > "${TMP}"; first=0; else tail -n +2 "${f}" >> "${TMP}"; fi
done
rows=$(( $(wc -l < "${TMP}") - 1 ))
[ "${rows}" -eq "${TOTAL_EXPECT}" ] || { echo "[ERROR] 合わせた行数 ${rows} が ${TOTAL_EXPECT} でない。止める"; exit 1; }
sum_sec=$(awk -F, 'NR > 1 {s += $3} END {printf "%.0f", s}' "${WORK}/nb_times.csv")
sum_wait=$(awk -F, 'NR > 1 {s += $7} END {print s + 0}' "${WORK}/nb_times.csv")
zeros=$(awk -F, 'NR > 1 && $5 + 0 <= 0' "${TMP}" | wc -l)
{
    echo "# === まとめ $(date '+%F %T') ==="
    echo "rows=${rows} zeros=${zeros} 計測の時間（nb の合計）=${sum_sec} 秒 待ち=${sum_wait} 分"
    echo "other_users_cpu_pct_end=$(other_cpu)"
} >> "${WORK}/meta.txt"
B="${DONE_DIR}/${NAME%.csv}"
cp "${WORK}/meta.txt" "${B}_meta.txt"
cp "${WORK}/affinity.txt" "${B}_affinity.txt"
cp "${WORK}/clock.txt" "${B}_clock.txt"
cp "${WORK}/nb_times.csv" "${B}_nbtimes.txt"
cp "${WORK}/test_check.txt" "${B}_testcheck.txt"
[ -f "${WORK}/waits.txt" ] && cp "${WORK}/waits.txt" "${B}_waits.txt"
mv "${TMP}" "${DONE_DIR}/${NAME}"
echo "${NAME}" > "${WORK}/final_name.txt"
rm -f "${WORK}/.nb.out"
echo "[完了] size ${SIZE} r${REP}: ${DONE_DIR}/${NAME}（${rows} 点、欠測 ${zeros}、${sum_sec} 秒、待ち ${sum_wait} 分）"
