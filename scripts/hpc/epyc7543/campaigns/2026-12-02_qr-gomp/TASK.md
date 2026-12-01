# 指示書：gomp の PLASMA で QR を測り、タスクの時刻を記録する（2026-12-02_qr-gomp）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。devbox-lab の Claude が書いた。このディレクトリのスクリプトで、確かめ → 試走と見積もり → 本番 → 終わったあとの確認 までをする。**結果の解釈はしない。** 解釈は devbox-lab 側で行う。

1. **QR の計測**：12-01 に作り直した `~/Library/plasma`（gomp）の plasmatest で、size 1024・2048・4096 × nb 32・64・96・128・192（ib = nb/4）、p = 32、3 回。種類は stamp・pass・tls・perf・perftls（11-24 と同じ）
2. **タスクの時刻（trace）**：新しい種類 trace・tracetls・perftrace。4つのカーネルの1回ごとの開始・終了の時刻を記録する

## 1. 背景（最小限）

- 12-01 から `~/Library/plasma` は PLASMA 548e0bd を GCC（libgomp）で作ったもの。OpenBLAS は `~/Library/openblas`（0.3.28、libgomp）。RPATH で読む。過去の libiomp5 のものは `~/Library/legacy-iomp/`（使わない）
- 構成名は `epyc_s1_smt-off_gomp`。過去の `epyc_s1_smt-off`（libiomp5）と混ぜない
- 全実行に `shim/obshim.so` を LD_PRELOAD する（11-24 と同じ。計時区間の時刻を残す。pass は alloc／free を数え、tls は OpenBLAS の共有の表を差し替える）
- trace 系は、さらに `shim/trshim.so` を LD_PRELOAD する。libplasma_core_blas の中のタスクが PLT 経由で呼ぶ `plasma_core_dgeqrt`・`dtsqrt`・`dormqr`・`dtsmqr` を横取りして、1回ごとに（スレッド、カーネル、タイルの大きさ、開始・終了の CLOCK_MONOTONIC）を記録する。呼ばれた回数が理屈（N = size/nb のとき dgeqrt N、dtsqrt・dormqr N(N−1)/2、dtsmqr (N−1)N(2N−1)/6）と合うかを毎回確かめる（`check_trace.py`）
- perftrace は trace と perf を同じ1回で取る（後で「同時に動くタスクの本数」で perf の試料を分けるため）

| 種類 | obshim | trshim | 取れるもの |
|---|---|---|---|
| stamp | stamp | − | 素の時間 |
| pass | pass | − | alloc／free の回数・時間 |
| tls | tls | − | 差し替えたときの時間 |
| perf | stamp | − | perf の内訳 |
| perftls | tls | − | perf の内訳（差し替え） |
| trace | stamp | ○ | タスクの時刻 |
| tracetls | tls | ○ | タスクの時刻（差し替え） |
| perftrace | stamp | ○ | タスクの時刻と perf を同時に |

## 2. 守ること

- **共用機。** 流す前に他のユーザーの CPU 使用率を確かめる（スクリプトも確かめる。1_run.sh は1回ごとに確かめ、100% を超えていたら下がるまで待ち、30 分超えたままなら止まる）。合計が 100% を超えていたら流さず、ユーザーに伝える。計測中にほかの重い処理を流さない
- **変えない：** `~/Library`、`/usr/local`、`/opt`、`~/Download/build_*`、`~/.bashrc`、`scripts/hpc/lib/`。sudo は使わない。パッケージを入れない。（このディレクトリの `shim/*.so` を作るのはよい）
- **消さない。** スクリプトが `[ERROR]` か `[止める]` で止まったら、手で続きをせずユーザーに伝える
- **git：** ブランチ `feat/epyc-gomp-1202` 以外に push しない。main にマージしない。結果（`results/` の下）は git に入れない
- **スクリプトを直すとき：** 明らかな不具合だけ直してよい。直したらこのブランチに commit して push し、`REPORT.md` に書く。計測の条件（size、nb、ib、p、回数、種類、plasmatest、ライブラリ、perf の取り方）は変えない。変えたくなったら止めてユーザーに聞く
- 迷ったら止める

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
git fetch origin
git switch feat/epyc-gomp-1202                   # 無ければ: git switch -c feat/epyc-gomp-1202 --track origin/feat/epyc-gomp-1202
git pull --ff-only
S=scripts/hpc/epyc7543/campaigns/2026-12-02_qr-gomp
df -h ~                                   # 空きが 5 GB 未満なら止める
```

### 3.1 確かめ（1〜2 分。計測ではない）

```bash
bash $S/0_check.sh
```

`results/qr-gomp_check_<時刻>/log.txt` の最後が `[完了] NG なし` ならよい。`[NG]` が1つでもあれば止めて、その行をユーザーに伝える。

| 節 | 期待 | 違ったら |
|---|---|---|
| 1 | 他のユーザー 100% 以下 | 待つか、ユーザーに伝える |
| 2 | ldd に `~/Library/plasma/lib`・`~/Library/openblas/lib`・libgomp。legacy・libiomp5・MKL なし | 止める |
| 3 | 4つとも `JUMP_SLOT` と「タスク … から PLT 経由」が ok（＝横取りできる） | 止める（別の方法は無い。ユーザーに伝える） |
| 4 | perf record が ok。time 列が /proc/uptime に近い桁 | perf が無い・失敗なら、それを伝える（1_run.sh は perf 系を外して流れるが、流す前に聞く） |
| 5 | `[check_trace] ok` が 3 つ（perf があれば perftrace の分も入れて 4 つ）、`threads_seen` が 32、analyze_trace.py が ok | 止める |

### 3.2 試走と見積もり（tmux の中で。5〜15 分）

```bash
tmux new -s qrgomp
bash $S/2_estimate.sh
```

1_run.sh を2回流す（試走：全種類・nb 32 と 192・1 回、オーバーヘッド：stamp と trace を交互に 5 回）。最後に `estimate.py` が見込みを出す（試走の elapsed の合計 × 5/2 × 3 ＋ 2 分。nb 32 がいちばん長いので多めに出る）。

- 最後が `[ok] 見込み X 時間` なら 3.3 へ
- **`[止める]` が出たら（見込みが 3 時間を超えた、または試走に失敗がある）流さずにユーザーに伝える**
- 「trace のオーバーヘッド」の表の ratio（trace / stamp の Time の中央値）をそのまま写す。1.05 を超える点があれば、本番の前にユーザーに伝える（止めて聞く）

### 3.3 本番（tmux の中で）

```bash
bash $S/1_run.sh
```

終わると `[完了] results/benchmark/epyc_s1_smt-off_gomp_qr-gomp_<時刻>` が出る。途中で止まったら、そのディレクトリのまま、どこまで終わったかをユーザーに伝える（流し直さない）。

### 3.4 終わったあとの確認

`D=results/benchmark/epyc_s1_smt-off_gomp_qr-gomp_<時刻>` として：

| # | 確かめること | 期待 |
|---|---|---|
| 1 | `tail -n +2 $D/runs.csv \| wc -l` | 360（15 点 × 8 種類 × 3 回） |
| 2 | `awk -F, 'NR>1 && ($13!=0 \|\| $8=="")' $D/runs.csv \| wc -l`（exit ≠ 0 か Time が空） | 0 |
| 3 | `awk -F, 'NR>1 && $15=="0"' $D/runs.csv \| wc -l`（trace が理屈と合わない） | 0 |
| 4 | `grep -L '\[check_trace\] ok' $D/trace/*.check.txt \| wc -l` | 0（`ls $D/trace/*.check.txt \| wc -l` は 135） |
| 5 | `awk -F, 'NR>1 && $11>100' $D/runs.csv \| wc -l`（流す前の他のユーザーの CPU） | 0（あれば行を書く） |
| 6 | `grep -c '\[warn\]\|\[wait\]' $D/run.log` | 0（あれば行を写す） |
| 7 | `ls $D/perf/perftrace_*.script.gz \| wc -l` | 45 |
| 8 | `grep -h rel_err $D/perf/*_window.json \| sort -t: -k2 -g \| sed -n '1p;$p'`（perf の区間と Time のずれ） | 絶対値が 0.01 以下 |
| 9 | `du -sh $D` | 書くだけ（数百 MB の見込み） |

## 4. ユーザーに伝えること（最後に）

- 3.1 の NG の有無、3 の横取りの結果、4 の perf の状態
- 3.2 の見込みと、オーバーヘッドの表（写すだけ）、3.3 の実際の時間（run.log の `===== end`）
- 3.4 の表の結果
- 持ち帰るディレクトリ：`results/qr-gomp_check_*`・`results/benchmark/epyc_s1_smt-off_gomp_qr-gomp-trial_*`・`…_qr-gomp-ovh_*`・`…_qr-gomp_<時刻>`（本番）。devbox-lab の `~/Download/epyc/` に置いてもらう

## 5. REPORT.md

本番のディレクトリに `REPORT.md` を書く：手順ごとの結果（上の表）、直したスクリプト（あれば commit とともに）、気になったこと。解釈はしない。

## 6. 参考（devbox-lab 側のメモ）

- ファイル：`0_check.sh`・`1_run.sh`（土台は tileQR_data の `analysis/2026-11-24_task-overhead-cause/scripts/1_run.sh` の 12-01 版）・`2_estimate.sh`・`estimate.py`・`check_trace.py`・`reduce_perf.py`（同じ所から写した）・`analyze_trace.py`（devbox-lab で使う：`python3 analyze_trace.py --dir $D` で「同時に動くタスクの本数」ごとの集計）・`shim/obshim.c`（写した）・`shim/trshim.c`（新しい）
- devbox-lab（i5-7400、4 コア、perf なし、numactl なし）で確かめたこと：trshim のビルド、`~/Library/plasma` の plasmatest（gomp）に LD_PRELOAD して size 512〜4096 で呼ばれた回数が理屈と合うこと（入れ子の dtsmqr も）、obshim との鎖（stamp が両方に出る）、0_check.sh・1_run.sh・2_estimate.sh を p = 4 で最後まで（numactl は偽物で代用）。trace / stamp の Time の比は p = 4 で 0.97〜1.01（ばらつきの範囲）
- **devbox-lab で確かめていないこと：perf を含む種類（perf・perftls・perftrace）。** perf script の読み取り（`analyze_trace.py` の perf の振り分け）は作り物の入力でだけ試した。EPYC 7543 では 0_check.sh の 5 節の perftrace の試しが最初の確認になる
- trace のファイル：`trace/<tag>.bin.gz`（1 件 32 バイト：t0・t1 [ns]、m・n・k・aux、thr、cpu、kern 1..4、depth）と `<tag>.json`（stamp・スレッドの表 thr→tid・数）。読み方は `check_trace.py` の `load()`
