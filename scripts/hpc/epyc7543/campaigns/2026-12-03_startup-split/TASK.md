# 指示書：EPYC 7543 で計時区間の始めを並列領域ごとに分けて測る（2026-12-03_startup-split）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。このディレクトリのスクリプトを流して計測し、終わったあとの確認までを行う。**結果の解釈はしない。** 解釈は devbox-lab 側で行う。

## 0. いつ流すか（大事）

- **この計測は bench-gomp の取り直し（`2026-12-02_bench-gomp/run_size.sh`）の合間、つまり size の区切りにだけ流す。** `run_size.sh` が動いているあいだは、`git pull` もこの計測もしない。流す前に必ず
  ```bash
  bash scripts/hpc/epyc7543/campaigns/2026-12-02_bench-gomp/status.sh | head -1
  ```
  で「いま流れているもの: なし」を確かめる。「あり」なら待つ
- **同時に 2 つの計測を流さない。** スクリプトは `results/bench-gomp/.lock`（run_size.sh と同じロック）を取る。取れなければ `[ERROR]`／`[止める]` で止まる。この計測が流れているあいだは run_size.sh も始まらない（status.sh は「あり」と出す）。終わったら次の size の run_size.sh を流してよい
- **この計測はスレッドを固定する（`OMP_PLACES=cores OMP_PROC_BIND=close`）。** bench-gomp の取り直しは 12-02 に固定なしに変えたが、この計測は不老・弐（固定あり）の遅れを調べるためなので固定ありのまま。固定なしとの比べは bench-gomp の bindab（TASK.md 3.2c）で済んでいる。固定を外さない
- 全部で約 15 分（試走で確かめる。30 分を超える見込みなら止める）

## 1. 何をするのか

`plasmatest dgeqrf` の計時区間（`omp_get_wtime` の 2 回の間）の中で、PLASMA は 3 つの並列領域を順に開く：
①スレッドを作る（`plasma_workspace_create` の 1 つ目）②各スレッドが最初の `malloc` をする（同 2 つ目）③分解。
LD_PRELOAD の `rgshim.so` で、それぞれの入り・出の時刻と、各スレッドが入った時刻をプロセスごとに記録する。
さらに、計時の前に並列領域を 1 回流して①（と②）を区間の外に出す条件（warm）と、待ち方（`OMP_WAIT_POLICY`）を変える。

## 2. 条件

共通：`~/Library/plasma`（gomp）の plasmatest、`OMP_PLACES=cores OMP_PROC_BIND=close`、`OPENBLAS_NUM_THREADS=1`、`numactl --cpunodebind=0 --membind=0`（2026-12-02_qr-gomp と同じ）、`--test=y`（bench-gomp と同じ。検算は区間の後）。**1 回の計測 ＝ 1 プロセス**（`--repeat` は rep2 だけ）。`GOMP_SPINCOUNT` は unset。

| 種類 | LD_PRELOAD | RGSHIM_WARM | OMP_WAIT_POLICY | p | size / nb / ib | プロセスの数 |
|---|---|---|---|---|---|---|
| none-def | rgshim.so | none | unset | 8, 16, 32 | 1024 / 192 / 48 | 30 ずつ |
| thr-def | rgshim.so | thr | unset | 8, 16, 32 | 同 | 30 ずつ |
| tm-def | rgshim.so | thrmalloc | unset | 8, 16, 32 | 同 | 30 ずつ |
| none-act・thr-act・tm-act | 同上 | 同上 | active | 8, 16, 32 | 同 | 30 ずつ |
| 上の 6 種類 | 同上 | 同上 | 同上 | 32 | 4096 / 192 / 48 | 30 ずつ |
| rep2 | rgshim.so | none | unset | 32 | 1024 / 192 / 48、`--repeat=2` | 30 |
| noshim | なし | − | unset | 32 | 1024 / 192 / 48 | 30 |

- 計 540 ＋ 180 ＋ 30 ＋ 30 ＝ **780 プロセス**
- 順番：30 巡（round）。各巡で全条件を 1 回ずつ、条件の順を巡ごとに入れ替える（時間とともに変わるものが条件に偏らないように）
- `RGSHIM_MALLOC_BYTES` は (nb + ib·nb)·8 ＝ 75264（PLASMA の作業領域と同じ大きさ）
- 記録：runs.csv（round, kind, p, size, nb, ib, warm, wait, Time_sec, GFlops, other_cpu_before, load1_before, exit, elapsed_sec、それに time2_sec（rep2 の 2 回目の Time）, rg_ok（jsonl の確かめ。noshim は空）, tag）と、プロセスごとの `rg/<tag>.jsonl`
- `--test=y` なので、区間の後にも検算の並列領域が開く（jsonl の region は none で 10 個ほど）。「region の数」は区間の終わりまでのもの（`after_stamps` ≤ 1）を数える

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
bash scripts/hpc/epyc7543/campaigns/2026-12-02_bench-gomp/status.sh | head -1   # 「なし」でなければ待つ（0 節）
git fetch origin
git switch feat/epyc-gomp-1202                   # 無ければ: git switch -c feat/epyc-gomp-1202 --track origin/feat/epyc-gomp-1202
git pull --ff-only
S=scripts/hpc/epyc7543/campaigns/2026-12-03_startup-split
df -h ~                                   # 空きが 2 GB 未満なら止める
```

### 3.1 確かめ（1 分ほど。計測ではない）

```bash
bash $S/0_check.sh
```

`results/startup-split_check_<時刻>/log.txt` の最後が `[完了] NG なし` ならよい。`[NG]` が 1 つでもあれば止めて、その行をユーザーに伝える。

| 節 | 期待 |
|---|---|
| 0 | run_size.sh が動いていない（ロックが取れる）、LD_PRELOAD が空 |
| 1 | 他のユーザーの CPU（いまの値）100% 以下 |
| 2 | ldd に `~/Library/plasma/lib`・`~/Library/openblas/lib`・libgomp。legacy・libiomp5・MKL なし |
| 3 | `objdump -R libplasma.so` に `GOMP_parallel` と `omp_get_wtime` の JUMP_SLOT |
| 4 | rgshim.so のビルド。p = 4 で warm none・thr・thrmalloc の試走 1 回ずつ：region（区間の終わりまで）が none で 3・thr／thrmalloc で 4、①の nthr が 4、`found_parallel`・`found_wtime` が 1（`[rg] ok` の行） |
| 5 | `OMP_DISPLAY_AFFINITY=true` の 1 回で、p = 4 と 32 のスレッドが 1 コアずつに固定（`threads=P, 異なるコア集合=P`） |

### 3.2 試走と見積もり（tmux の中で。1〜2 分）

```bash
tmux new -s startup
bash $S/2_estimate.sh
```

全条件 1 巡（26 プロセス）を `results/startup-split-trial_<時刻>/` に流し、1 巡の時間 × 30 ＋ 2 分を見込みとして出す。

- 最後が `[ok] 見込み X 分` なら 3.3 へ
- **`[止める]` が出たら（見込みが 30 分を超えた、または試走に失敗がある）流さずにユーザーに伝える**

### 3.3 本番（同じ tmux の中で）

```bash
bash $S/1_run.sh
```

30 巡（780 プロセス）。終わると `[完了] results/startup-split_<時刻>` が出る。途中で止まったら、そのディレクトリのまま、どこまで終わったかをユーザーに伝える（流し直さない）。終わったら run_size.sh の次の size を流してよい（ユーザーに言われていれば）。

### 3.4 終わったあとの確認

1_run.sh が最後に `check_rg.py after` を流し、表を `results/startup-split_<時刻>/after.txt` に書く（手で流すなら `python3 $S/check_rg.py after --dir results/startup-split_<時刻>`）。

| # | 確かめること | 期待 |
|---|---|---|
| 1 | runs.csv の行数 | 780 |
| 2 | exit ≠ 0 か Time が空 | 0 |
| 3 | rg_ok = 0（region の数・nthr などが期待と違う） | 0 |
| 4 | `rg/*.jsonl` の数 | 750 |
| 5 | rgshim の Time（stamp の差）と plasmatest の Time の差が 1% を超える | 0 |
| 6 | 流す前の他のユーザーの CPU > 100% | 0（あれば行を書く） |
| 7 | run.log の `[warn]`・`[wait]` | 0（あれば行を写す） |
| − | noshim / none-def（p 32、size 1024）の Time の中央値の比 | 書くだけ |

### 3.5 持ち帰り

3 つのディレクトリを 1 つの zip にする（zip が無ければ `tar czf`）：

```bash
cd ~/Workspace/plasma-bench/results
zip -qr startup-split_<時刻>.zip startup-split_<時刻> startup-split-trial_<時刻> startup-split_check_<時刻>
```

ユーザーに、zip を devbox-lab の `~/Download/epyc/` に持ち帰ってもらうよう伝える。

## 4. 守ること

- **共用機。** 流す前に他のユーザーの CPU 使用率を確かめる（スクリプトも 1 プロセスごとに確かめ、100% を超えていたら下がるまで待ち、30 分超えたままなら止まる）。計測中にほかの重い処理を流さない
- **bench-gomp の取り直しと重ねない**（0 節）。`2026-12-02_bench-gomp/` の中のファイルは変えない
- **変えない：** `~/Library`、`/usr/local`、`/opt`、`~/Download/build_*`、`~/.bashrc`、`scripts/hpc/lib/`。sudo は使わない。パッケージを入れない。（このディレクトリの `shim/rgshim.so` を作るのはよい）
- **消さない。** スクリプトが `[ERROR]` か `[止める]` で止まったら、手で続きをせずユーザーに伝える
- **git：** ブランチ `feat/epyc-gomp-1202` 以外に push しない。main にマージしない。結果（`results/` の下）は git に入れない
- **スクリプトを直すとき：** 明らかな不具合だけ直してよい。直したらこのブランチに commit して push し、`REPORT.md` に書く。計測の条件（種類、p、size・nb・ib、巡の数、スレッドの固定、`--test=y`、plasmatest、ライブラリ）は変えない。変えたくなったら止めてユーザーに聞く
- 迷ったら止める

## 5. 見込みと、結果で分かること（devbox 側の解釈の予定。EPYC では書かない）

- 時間：size 1024 は 1 プロセス約 0.3〜0.5 秒 × 600、size 4096 は約 2〜3 秒 × 180（検算つき）。**約 15 分**（試走で確かめる）
- 分かること
  - ①（スレッドの生成）と②（最初の malloc）の時間が、p = 8・16・32 でどう増えるか（p に比例か、それより速いか）。p = 192 への外挿は目安にとどめる
  - warm で①②を区間の外に出すと、区間の時間と、その回ごとのばらつき・遅い裾がどれだけ減るか。thr と thrmalloc の差が②の分
  - 待ち方（active）で①②や裾が変わるか
  - rep2 の 2 回目と tm-def が同じなら、「`--repeat` の 2 回目 ≒ ①②を外に出したもの」と言える（不老・弐で `--repeat` を使う相談の材料）
- 分からないこと：不老・弐の 2 つの水準そのもの（EPYC の p = 32 では出ない）。それを見るには、同じ shim で不老・弐の 1 ジョブ（p = 192、none-def と tm-def を各 30 プロセス、size 1024）が要る（有償。司令塔で相談）

## 6. REPORT.md

本番のディレクトリに `REPORT.md` を書く：手順ごとの結果（3.1 の NG の有無、3.2 の見込み、3.3 の実際の時間（run.log の `===== end`）、3.4 の表を写したもの）、直したスクリプト（あれば commit とともに）、気になったこと。解釈はしない。

## 7. 参考（devbox-lab 側のメモ）

- ファイル：`shim/rgshim.c`（tileQR_data の `analysis/2026-12-02_flow-variance-cause/design/shim/` から写した）、`0_check.sh`・`1_run.sh`・`2_estimate.sh`（2026-12-02_qr-gomp の形を写した）、`check_rg.py`（jsonl の確かめ・見込み・終わったあとの表）。根拠は同じ analysis の `RESULT.md` §4
- 変数で条件を小さくできる（devbox の試し用）：`P_LIST`（8 16 32）・`P_BIG`（32）・`SIZE`（1024）・`SIZE_BIG`（4096。空で外す）・`ROUNDS`（30）、0_check.sh は `P`（4）・`AFF_P`（32）。**EPYC では既定のまま流す**
- devbox-lab（i5-7400、4 コア、perf なし、numactl なし）で確かめたこと：rgshim のビルド、`bash -n`、0_check.sh を p = 4 で最後まで（numactl は偽物で代用）、2_estimate.sh と 1_run.sh を `P_LIST="2 4" P_BIG=4 SIZE_BIG=2048 ROUNDS=2` で最後まで（runs.csv 40 行・17 列、jsonl 38 個、rg_ok すべて 1、Time の差は最大 0.22%）、results/bench-gomp/.lock を持たれていると 0_check.sh・1_run.sh が止まること、1_run.sh が流れているあいだ status.sh が「あり」と出し、終わると「なし」に戻ること
- **devbox-lab で確かめていないこと：** p = 8・16・32、size 4096、本物の numactl（`hpc_select_nodes` のノードの選び方）、EPYC での時間
