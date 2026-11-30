# 指示書：EPYC 7543 を gomp の PLASMA に切り替え、4つのカーネルを1コアで測る（2026-12-01_kernel-bench）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。devbox-lab の Claude が書いた。次の2つを、このディレクトリのスクリプトで順に行い、結果の確認までをする。**結果の解釈（どのカーネルが速いか、なぜか）はしない。** 解釈は devbox-lab 側で行う。

1. **切り替え**：今後のベンチマークは GCC（libgomp）で作った PLASMA で測る。いまの `~/Library/plasma`（libiomp5）を `~/Library/legacy-iomp/` に移し、`~/Library/plasma` に gomp の PLASMA を作る（ユーザーが 11-30〜12-01 に決めた）
2. **計測**：タイル QR の4つのカーネル（DGEQRT・DTSQRT・DORMQR・DTSMQR）を、1コアで nb・ib の全格子について測る（`kernel_bench`、約 7 時間）

## 1. 背景（最小限）

- いまの `~/Library/plasma/bin/plasmatest` は RPATH を持たず、`/usr/local/lib` の libplasma（MKL・libiomp5）と OpenBLAS 0.3.30.dev を読む。11-10〜11-25 の計測はすべてこれ
- `~/Library/openblas` は OpenBLAS 0.3.28（ZEN、libgomp）。これを作り直さずに使う
- 新しい plasmatest・kernel_bench・NoFlush は RPATH（`--disable-new-dtags`）で `~/Library/plasma/lib`・`~/Library/openblas/lib` を埋め込む。普通に呼べば gomp のものを読む
- PLASMA の版は 548e0bd（不老・弐・AOBA と同じ）
- `kernel_bench`（`native/kernel_bench/`）：NoFlush の拡張。毎回タイルを元に戻し（計時の外）、1回ずつ時間を測る（方法 B）。1回ごとの時間を残す。最後の「確かめ」で、50 回続けて測る方法 A（NoFlush と同じ）と比べる

## 2. 守ること

- **共用機。** 流す前に他のユーザーの CPU 使用率を確かめる（スクリプトも確かめる）。合計が 100% を超えていたら流さず、ユーザーに伝える。計測中にほかの重い処理を流さない
- **変えてよいもの：** `~/Library/plasma` と `~/Library/Tune_SSRFB` を `~/Library/legacy-iomp/` に移すこと、新しい `~/Library/plasma`・`~/Library/Tune_SSRFB`・`~/Download/build_plasma_gomp` を作ること。**これ以外は変えない**：`~/Library/openblas`、`/usr/local`、`/opt`、`~/Download/build_*`（`build_plasma_gomp` を除く）、`~/.bashrc`、`scripts/hpc/lib/`。sudo は使わない。パッケージを入れない
- **消さない。** 移すだけ。スクリプトが `[ERROR]` で止まったら、手で続きをせずユーザーに伝える
- **git：** ブランチ `feat/kernel-bench` 以外に push しない。main にマージしない。結果（`results/` の下）は git に入れない
- **スクリプトを直すとき：** 明らかな不具合だけ直してよい。直したらこのブランチに commit して push し、`REPORT.md` に書く。計測の条件（size、nb・ib の格子、N_IT、CORE、REPS、カーネル、方法、ライブラリ、PLASMA の版、リンクの仕方）は変えない。変えたくなったら止めてユーザーに聞く
- 迷ったら止める

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
git fetch origin
git switch feat/kernel-bench              # 無ければ: git switch -c feat/kernel-bench --track origin/feat/kernel-bench
git pull --ff-only
S=scripts/hpc/epyc7543/campaigns/2026-12-01_kernel-bench
df -h ~                                   # 空きが 5 GB 未満なら止める
```

### 3.1 変える前の記録（1 分。何も変えない）

```bash
bash $S/0_check.sh
```

`results/kernel-bench_check_<時刻>/log.txt` を見る。

| 節 | 期待 | 違ったら |
|---|---|---|
| 1 | `other_users_cpu_pct` が 100 以下 | 待つか、ユーザーに伝える |
| 3 | `legacy-iomp: 無い` | 止める（すでに移してある？） |
| 4 | plasmatest の md5 が `7c9eec351fac895269ec44c5fb6a25b6` | 止める |
| 5 | `openblas_get_config` に `USE_OPENMP`、ldd に libgomp、libiomp5 なし | 止める |
| 6 | gcc・g++・gfortran・cmake・git・python3・numactl がある | 止める |
| 7 | PLASMA のソースがあり 548e0bd がある（無ければ clone で取りに行くので、ネットにつながればよい）。`build_plasma_gomp: 無い` | `build_plasma_gomp` があれば止める |

### 3.2 移す（数秒）

```bash
bash $S/1_move_legacy.sh
```

最後に `[ok] legacy_env:` が4行と `[完了]` が出ればよい。`~/Library/legacy-iomp/README.txt` ができる。

### 3.3 gomp で作る（10〜20 分）

```bash
bash $S/2_build_gomp.sh
```

`[完了]` が出ればよい。ログは `results/kernel-bench_build_<時刻>.log`。cmake か make で失敗したら止めて、ログの最後の 30 行をユーザーに伝える（`~/Library/plasma` が中途半端に残っていたら、そのまま触らない）。

### 3.4 確かめる（2〜3 分。計測ではない）

```bash
bash $S/3_verify.sh
```

`results/kernel-bench_verify_<時刻>/log.txt` の最後が `[完了] NG なし` ならよい。`[NG]` が1つでもあれば止めて、その行をユーザーに伝える。正しさ（`--test=y`）が `pass` でなければ止める。参考の時間は解釈しない（そのまま写す）。

### 3.5 時間の見積もり（tmux の中で。5〜10 分）

```bash
tmux new -s kbench
STEP=32 REPS=e CHECK=0 bash $S/4_sweep.sh
```

run.log の4つのカーネルの「終わり … 秒」を足したものを T 秒とする。**本番の見込み ＝ T × 57 × 5**（STEP 32 → 4 で nb も ib も約 8 倍になり、点の数は 72 → 4084 で約 57 倍。5 回）＋確かめ 10〜20 分。見込みが 8 時間を超えるなら、流さずにユーザーに伝える。（12-01 に直した。最初の版は × 8 で誤り。12-01 の EPYC 7543 では T = 90 秒、本番は約 7 時間）

### 3.6 本番（tmux の中で。約 7 時間の見込み）

```bash
bash $S/4_sweep.sh
```

終わると `[完了] results/kernel-bench_<時刻>` が出る。途中で止まったら、そのディレクトリのまま、どこまで終わったかをユーザーに伝える（流し直さない）。

### 3.7 終わったあとの確認

| # | 確かめること | 期待 |
|---|---|---|
| 1 | `summary_<kernel>_r<1〜5>.csv` の行数（見出しを除く） | 20 個とも 4084 |
| 2 | `raw_<kernel>_r<1〜5>.csv.gz` の行数 | 20 個とも 204200（4084 × 50） |
| 3 | summary の mean・median が空や 0 の行 | 0 |
| 4 | run.log の `other_cpu=` | どれも 100 以下（超えた回があれば書く） |
| 5 | check_*.csv の行数（見出しを除く） | 4 つとも 208（nb 8 個の ib の数の合計） |
| 6 | clock.txt | 値が並んでいる（解釈しない） |
| 7 | meta.txt の終わりの `other_users_cpu_pct_end` | 100 以下 |

## 4. ユーザーに伝えること（最後に）

- 移したもの・作ったもの（`~/Library/legacy-iomp/README.txt`、`~/Library/plasma/README.txt` の中身）
- 3.4 の NG の有無と、参考の時間（写すだけ）
- 3.5 の T と見込み、3.6 の実際の時間
- 3.7 の表の結果
- 持ち帰るディレクトリ：`results/kernel-bench_check_*`・`kernel-bench_build_*.log`・`kernel-bench_verify_*`・`kernel-bench_<時刻>`（本番と見積もりの2つ）。devbox-lab の `~/Download/epyc/` に置いてもらう

## 5. REPORT.md

本番のディレクトリに `REPORT.md` を書く：手順ごとの結果（上の表）、直したスクリプト（あれば commit とともに）、気になったこと。解釈はしない。

## 6. 参考

- 前の指示書：`campaigns/2026-11-25_omp-wait-ab/TASK.md`（まだ流していない。こちらは過去の plasmatest で流す。`legacy_env.sh` が md5 で確かめる）
- 過去の DTSMQR の1コア計測：`scripts/hpc/lib/ssrfb_sweep.sh`（同じ格子、NoFlush）
