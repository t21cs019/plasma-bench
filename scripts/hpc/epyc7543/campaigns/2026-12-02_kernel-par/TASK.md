# 指示書：カーネルを 32 並列で測る（2026-12-02_kernel-par）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。devbox-lab の Claude が書いた。このディレクトリのスクリプトで、DTSMQR・DORMQR を p = 1・8・16・32 スレッドで同時に流したときの1回ずつの時間を測り、結果の確認までをする。**結果の解釈（速い・遅い、なぜか）はしない。** 解釈は devbox-lab 側で行う。

## 1. 背景（最小限）

- 12-01 に、4 つのカーネルを 1 コアで測った（`2026-12-01_kernel-bench`、`~/Library/Tune_SSRFB/kernel_bench`）。今回はそれを p スレッドで同時に流す
- `kernel_bench` に並列モードを足した（`native/kernel_bench/kernel_bench.c`。`-P` を付けなければ 1 コアの動作は前と同じ）
  - **indep**：各スレッドが自分専用のタイルで、1 コアと同じ測り方を同時に行う。各回の前後に barrier
  - **qrstep**：size 4096 のタイル形式の行列 1 つで、QR の K 段目の更新（DTSMQR は列ごとに上から順に、DORMQR は列ごとに 1 回）を、列を p スレッドに割り当てて一斉に行う。K = 0 と K = N/2
- OpenBLAS の「共有の表」（blas_memory_alloc／free を全スレッドで取り合う）の影響を見るため、差し替えの shim（`shim/obshim.c`、tls モード）を LD_PRELOAD したもの・しないものの両方を流す
- ib は 12-01 の 1 コアでの best ib（`ib_table.csv`）と nb/4 の 2 つ（同じなら 1 つ）
- 新しい kernel_bench は `results/kernel-par_bin/kernel_bench_par` に作る。**`~/Library` には何も入れない**

## 2. 守ること

- **共用機。** 流す前に他のユーザーの CPU 使用率を確かめる（スクリプトも確かめる）。合計が 100% を超えていたら流さず、ユーザーに伝える。計測中にほかの重い処理を流さない
- **変えないもの：** `~/Library`（中のものすべて）、`/usr/local`、`/opt`、`~/Download/build_*`、`~/.bashrc`、`scripts/hpc/lib/`。sudo は使わない。パッケージを入れない
- **消さない。** スクリプトが `[ERROR]` か `[STOP]` で止まったら、手で続きをせずユーザーに伝える
- **git：** ブランチ `feat/epyc-gomp-1202` 以外に push しない。main にマージしない。結果（`results/` の下）は git に入れない
- **スクリプトを直すとき：** 明らかな不具合だけ直してよい。直したらこのブランチに commit して push し、`REPORT.md` に書く。計測の条件（size、nb、ib、p、K、N_IT、REPS、カーネル、モード、shim、CPU の固定、ライブラリ）は変えない。変えたくなったら止めてユーザーに聞く
- 迷ったら止める

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
git fetch origin
git switch feat/epyc-gomp-1202              # 無ければ: git switch -c feat/epyc-gomp-1202 --track origin/feat/epyc-gomp-1202
git pull --ff-only
S=scripts/hpc/epyc7543/campaigns/2026-12-02_kernel-par
df -h ~                                 # 空きが 5 GB 未満なら止める
```

### 3.1 流す前の記録（1 分。何も変えない）

```bash
bash $S/0_check.sh
```

`results/kernel-par_check_<時刻>/log.txt` を見る。

| 節 | 期待 | 違ったら |
|---|---|---|
| 1 | `other_users_cpu_pct` が 100 以下 | 待つか、ユーザーに伝える |
| 2 | `CPU 0-31: 32 個、別々の CORE: 32 個`、NUMA node 1 つ、L3 の組が 8 つで、それぞれ連続した 4 CPU（0-3、4-7、…） | 止める（CPU の固定の前提が違う） |
| 3 | `~/Library/plasma/README.txt` に「GCC（libgomp）」、openblas_get_config に `USE_OPENMP` | 止める（12-01 の切り替えが済んでいない） |
| 4 | gcc・make・numactl・python3 がある。perf は無くてもよい。`CLOCK_METHOD=` の値を控える | numactl が無ければ止める |
| 5 | 空きが 5 GB 以上 | 止める |

### 3.2 作る（1 分）

```bash
bash $S/1_build.sh
```

`[完了]` が出ればよい。`results/kernel-par_bin/` に `kernel_bench_par`・`obshim.so`・`VERSION.txt`・`build.log` ができる。

### 3.3 確かめる（3〜5 分。計測ではない）

```bash
bash $S/2_verify.sh
```

`results/kernel-par_verify_<時刻>/log.txt` の最後が `[完了] NG なし` ならよい。`[NG]` が 1 つでもあれば止めて、その行をユーザーに伝える。確かめていること：リンク、4 カーネル × indep・qrstep の答え（p = 32 で、1 スレッドで順に流した結果と差が 0 か）、スレッドが CPU 0〜31 に 1 つずつ固定されているか、shim が効いているか（`n_alloc` > 0）、クロックの取り方、p = 1 の indep と 12-01 の 1 コアの比（0.95〜1.05 の外は `[warn]`、0.90〜1.10 の外は NG）。`[warn]` は数字を写して続けてよい。

**12-01 の NG（qrstep の 8 件、差 1e-15 台）への対応（12-01 夜、devbox-lab）：** 比べる相手（1 スレッドで順に流す計算）は並列領域の外で動くので、OpenMP 版の OpenBLAS が `OMP_NUM_THREADS`（32）本で計算を分け、足し算の順番が変わったと考えた。kernel_bench を直し、比べる相手だけを OpenMP 1 本で計算する（計測の部分は変えていない）。判定は「差がちょうど 0」のまま。**3.2 の `1_build.sh` からやり直す**（作り直さないと直りが入らない）。2_verify.sh の「2a. 診断」が、直した動き（既定）と前の動き（`KB_SERIAL_OMP=keep`）の差を `diag_serial_omp.txt` に書く。既定が 0 で 2 節が NG なしなら、試走に進んでよい。既定でも 0 でなければ止めて、`diag_serial_omp.txt` と NG の行をユーザーに伝える。

### 3.4 時間の見積もり（tmux の中で。5 分くらい）

```bash
tmux new -s kpar
REPS=e N_IT=10 bash $S/3_sweep.sh
```

run.log の最後に `[見積もり] … 本番の見込みの上限 = … 秒` が出る。これは試走の時間 × 50/10 × 3 で、準備の時間（行列を作るなど）も 5 倍に数えているので多めに出る。**上限が 3 時間を超えたら、流さずにユーザーに伝える。**（devbox での試しからの予想：本番は 30 分〜1 時間）

### 3.5 本番（tmux の中で）

```bash
bash $S/3_sweep.sh
```

終わると `[完了] results/kernel-par_<時刻>` が出る。`[STOP]`（他のユーザーの CPU が 30 分下がらない、または 4 時間を超えた）で止まったら、そのディレクトリのまま、どこまで終わったか（run.log の最後の `---` の行）をユーザーに伝える（流し直さない）。

### 3.6 終わったあとの確認

| # | 確かめること | 期待 |
|---|---|---|
| 1 | `summary_r<1〜3>.csv` の行数（見出しを除く） | 3 つとも 336（点 168 × shim 2） |
| 2 | `runs.csv` の行数（見出しを除く）と、`exit` 列が 0 でない行 | 1008 行、0 でない行は 0 |
| 3 | summary の mean・median・round_median が空や 0 の行 | 0 |
| 4 | `runs.csv` の `other_cpu` | どれも 100 以下（超えた行があれば数と最大を書く） |
| 5 | `raw/` | `raw_<kernel>_<mode>_<shim>_r<rep>.csv.gz` が 24 個（2 × 2 × 2 × 3） |
| 6 | `info.txt` の `cpus_start` と `cpus_end` | 同じ行の中で一致（違う行があれば数を書く） |
| 7 | 実効クロック | `clock_method` が perf_* なら runs.csv の `ghz_proc` が埋まっている。cpuinfo_mhz なら `clock_mhz.txt` に値が並んでいる（解釈しない） |
| 8 | meta.txt の終わりの `other_users_cpu_pct_end` | 100 以下 |

## 4. ユーザーに伝えること（最後に）

- 3.3 の NG の有無、`diag_serial_omp.txt` の中身（4 行、写すだけ）、`[warn]` の行と p = 1 の比（写すだけ）、`CLOCK_METHOD`
- 3.4 の試走の時間と見込み、3.5 の実際の時間
- 3.6 の表の結果
- 持ち帰るディレクトリ：`results/kernel-par_check_*`・`kernel-par_bin/`（VERSION.txt と build.log だけでよい）・`kernel-par_verify_*`・`kernel-par_<時刻>`（試走と本番の 2 つ）。devbox-lab の `~/Download/epyc/` に置いてもらう

## 5. REPORT.md

本番のディレクトリに `REPORT.md` を書く：手順ごとの結果（上の表）、直したスクリプト（あれば commit とともに）、気になったこと。解釈はしない。

## 6. 参考（devbox-lab 側の人向け）

- 出力の列は `3_sweep.sh` の先頭と `kernel_bench.c` の「並列モード」の説明にある。raw の `tile` は qrstep ではタイルの番号 `i + j*N`、`-1` の行はそのスレッドのその回の所要時間（barrier の直後から自分の列を終えるまで）。summary の `round_*` は 1 回（全スレッドの所要時間の最大）
- qrstep の N は size/nb の切り捨て（nb 96 は 42、nb 192 は 21。行列は N×nb = 4032）。列は巡回で割り当てる（スレッド t は列 j0+t, j0+t+p, …）。K = 0 でも nb 192 の DTSMQR は 20 列しかないので、p = 32 では 12 スレッドが何もしない
- shim は `~/Workspace/tileQR_data/analysis/2026-11-24_task-overhead-cause/scripts/shim/obshim.c` の写しで、omp_get_wtime の差し替えだけを外した（`-DOBSHIM_NO_WTIME`。kernel_bench の計時が共有のカウンタを取り合わないように）
- 実効クロック：perf_percpu では perf stat を 2 重にして、CPU ごと（-A -C、アイドルの時間も task-clock に入る）とプロセスの分（動いていた時間だけ）の両方を取る。perf_process はプロセスの分だけ
- p = 1 は CPU 1（12-01 と同じ）、p > 1 は CPU 0〜p-1（L3 の組を丸ごと使う）
