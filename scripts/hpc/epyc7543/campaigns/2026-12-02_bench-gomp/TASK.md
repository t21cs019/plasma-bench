# 指示書：EPYC 7543 で、タイル QR のベンチマークを gomp の PLASMA で取り直す（2026-12-02_bench-gomp）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。devbox-lab の Claude が書いた。このディレクトリのスクリプトで、タイル QR（`plasmatest dgeqrf`）の nb・ib スイープを、過去の `epyc_s1_smt-off` と同じ格子で 5 回ずつ取り直す。**結果の解釈はしない。** 解釈は devbox-lab 側で行う。

## 1. 背景（最小限）

- 12-01 に、データを libgomp にそろえるため、EPYC 7543 に限ってベンチマークを gomp で取り直すと決めた（ほかの機種は取り直さない）
- 12-01 の `2026-12-01_kernel-bench` で、`~/Library/plasma` は PLASMA 548e0bd を GCC（libgomp）で作り直したものになった。OpenBLAS は `~/Library/openblas`（0.3.28、ZEN、libgomp）。過去の libiomp5 のものは `~/Library/legacy-iomp/`
- 格子（tileQR_data の `spec/plan.yaml`、過去と同じ）：p = 32、size 1024・2048・4096・8192・16384、nb 32〜512、ib 8〜nb/2。刻みは nb も ib も size ≤ 4096 で 4、それより大きいと 8。**1 size・1 反復の点の数は size ≤ 4096 で 3963、8192・16384 で 1022**
- 測り方は `scripts/hpc/lib/tileqr_sweep.sh`（不老・弐・AOBA で使ったもの）と同じ：`common.sh` の関数で numactl（`--cpunodebind`・`--membind`）と `OMP_PLACES=cores OMP_PROC_BIND=close`、`python -m plasma_perf bench tileqr --trials 1`（`plasmatest dgeqrf`、`--test` は既定の y。GFlops は分解だけの時間から出る）。違いは nb を1つずつ呼ぶことだけ（再開と、nb ごとの他ユーザーの確認のため）
- 過去の EPYC のデータとの違い：OpenMP が libiomp5 → libgomp、スレッド固定（過去は固定なしだったと思われる）。この2つは意図したもの

## 2. 守ること

- **共用機。** スクリプトが nb ごとに他ユーザー（root を含む）の CPU 使用率を確かめ、合計が 100% を超えていれば 1 分ずつ待つ（`waits.txt` に記録）。1つの nb の前に 120 分待っても空かなければ止まる（終了コード 3）。そのときはユーザーに伝え、空いてから同じコマンドで再開する。計測中にほかの重い処理を流さない
- **変えない**：`~/Library`、`/usr/local`、`/opt`、`~/Download/build_*`、`~/.bashrc`、`scripts/hpc/lib/`。sudo は使わない。パッケージを入れない
- **消さない。** `results/bench-gomp/` の中も消さない（途中で止まった nb のファイルはスクリプトが `aborted/` に移す）
- **git：** ブランチ `feat/bench-gomp` 以外に push しない。main にマージしない。結果（`results/` の下）は git に入れない
- **スクリプトを直すとき：** 明らかな不具合だけ直してよい。直したらこのブランチに commit して push し、`REPORT.md` に書く。**計測の条件**（size、nb・ib の格子、p、スレッド固定・numactl、plasmatest とライブラリ、`--test`、`--trials 1`）は変えない。変えたくなったら止めてユーザーに聞く
- スクリプトが `[ERROR]` で止まったら、手で続きをせずユーザーに伝える。迷ったら止める

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
git fetch origin
git switch feat/bench-gomp              # 無ければ: git switch -c feat/bench-gomp --track origin/feat/bench-gomp
git pull --ff-only
S=scripts/hpc/epyc7543/campaigns/2026-12-02_bench-gomp
df -h ~                                 # 空きが 2 GB 未満なら止める（結果は全部で数十 MB）
```

### 3.1 事前確認（1 分。計測しない）

```bash
bash $S/run_size.sh check
```

`results/bench-gomp/check_<時刻>/log.txt` を見る。

| 確かめること | 期待 | 違ったら |
|---|---|---|
| `[ok] plasmatest は gomp` | 出る（libplasma は `~/Library/plasma/lib`、libopenblas は `~/Library/openblas/lib`、libgomp、libiomp5・MKL・`/usr/local/lib` なし） | `[ERROR]` なら止める |
| `other_users_cpu_pct` | 100 以下 | 待つか、ユーザーに伝える |
| `bound: 32 cores` と `affinity … threads=32, 異なるコア集合=32` | そのとおり | 止める |
| `SMT active: 0` | 0 | 1 なら止める（スクリプトも止まる） |
| `~/Library/plasma/README.txt` | 548e0bd を GCC（libgomp）で作った、とある | 止める |

### 3.2 最初の1本（約 20 分）と、見積もりの直し

```bash
tmux new -s bench          # 以降は tmux の中で
bash $S/run_size.sh 1024 1
bash $S/status.sh
```

最後に `[完了] size 1024 r1: …（3963 点、欠測 0、… 秒、待ち 0 分）` が出ればよい。`status.sh` が「済みの分: 実時間 / 見積もり → 倍率」と、倍率で直した size ごとの1反復の時間を出す。**以降の予定はこの直した時間で立てる**（size が大きいほど検算の割合が変わるので、2048・4096 が終わるたびに `status.sh` で倍率を見直す）。倍率が 0.5 未満か 2 を超えたら、ユーザーに伝えてから先に進む。

### 3.3 勧める順

1 回 ＝ 1 size × 1 反復。1 本ずつ流す（同時に2本は流せない。スクリプトが止める）。

| 順 | コマンド | 1本の見積もり | 本数 | 計 |
|---|---|---|---|---|
| 1 | `run_size.sh 1024 1`〜`5` | 0.3 時間 | 5 | 1.5 時間 |
| 2 | `run_size.sh 2048 1`〜`5` | 0.7 時間 | 5 | 3.5 時間 |
| 3 | `run_size.sh 4096 1`〜`5` | 1.8 時間 | 5 | 9 時間 |
| 4 | `run_size.sh 8192 1`〜`5` | 2.0 時間 | 5 | 10 時間 |
| 5 | `run_size.sh 16384 1`〜`5` | 12.3 時間 | 5 | 61 時間 |
| | | **1反復の合計 17.0 時間** | | **合計 85 時間** |

短いものは続けて流してよい（例 `for r in 2 3 4 5; do bash $S/run_size.sh 1024 $r || break; done`）。**16384 は 1 本が半日かかるので、機械が長く空いているとき（夜・週末）に 1 本ずつ**流す。途中で止まっても、同じコマンドで終わった nb を飛ばして続きから流れる（止まった nb は最初から）。終わったものを流すと `[済み]` と出て何もしない。

### 3.4 見積もりの出し方（参考）

1点の時間 ＝ 分解 ＋ 検算（`--test=y`）＋ 1回の固定分。

- 分解：4/3·size³ / (GFlops·10⁹)。GFlops は過去の EPYC（`tileQR_data/raw/qr_sweep/epyc_s1_smt-off/`、5 反復の平均）。1反復の合計 F は 1024: 178 秒、2048: 430、4096: 1077、8192: 1218、16384: 8470
- 検算：分解の約 3.5 倍（devbox の 4 コアで 3.4〜3.7 倍、不老・弐の記録から約 3 倍）。中身は dorgqr・dormqr・dsyrk と、1 スレッドの dlange など
- 固定分：0.05 秒 ＋ 2.2×10⁻⁸·size² 秒（行列を作る dlarnv など。devbox の --test=n で測った）

| size | 点の数 | 分解 F | 固定分 | 1反復（--test=y） | 参考：--test=n なら |
|---|---|---|---|---|---|
| 1024 | 3963 | 178 秒 | 290 秒 | 1091 秒（0.30 時間） | 0.13 時間 |
| 2048 | 3963 | 430 | 564 | 2499（0.69） | 0.28 |
| 4096 | 3963 | 1077 | 1661 | 6507（1.81） | 0.76 |
| 8192 | 1022 | 1218 | 1560 | 7041（1.96） | 0.77 |
| 16384 | 1022 | 8470 | 6087 | 44202（12.3） | 4.0 |
| 合計 | | | | 17.0 時間（× 5 ＝ 85 時間） | 6.0 時間（× 5 ＝ 30 時間） |

過去の EPYC の size 1024（5 反復、10-27 08:09 開始。続く 2048 が 09:57 開始）から逆算すると1反復 約 1290 秒で、この式（1091 秒）より 2 割ほど長い（libiomp5 のころ）。`--test=n` は条件を変えることになるので使わない（列は参考）。

## 4. 終わったあとの確認

```bash
bash $S/status.sh
```

| # | 確かめること | 期待 |
|---|---|---|
| 1 | `status.sh` の状態 | 25 本とも `済` |
| 2 | 行数（見出しを除く） | size 1024・2048・4096 は 3963、8192・16384 は 1022（過去と同じ点の数） |
| 3 | 欠測（GFlops が 0 の行） | どれも 0（あれば size・r・nb・ib を書く。測り直さない） |
| 4 | `results/bench-gomp/epyc_s1_smt-off_gomp/*.csv` の数 | 25 |
| 5 | 各 `_waits.txt` | 無いか、待った分が書いてある（合計の分を書く） |
| 6 | 各 `_nbtimes.txt` の `other_cpu_pct` | どれも 100 以下 |
| 7 | 各 `_meta.txt` の `other_users_cpu_pct_end`、`再開` の行の数 | 書き写す |
| 8 | `_clock.txt` | 値が並んでいる（解釈しない） |
| 9 | `_affinity.txt` | `AFFINITY level=1` が 32 行、コアがすべて違う |

## 5. ユーザーに伝えること・持ち帰るもの

- 3.1 の結果、3.2 の 1024 r1 の実時間と倍率、全体の実時間（`status.sh` の表をそのまま）
- 4 の表の結果、止まった・再開したこと（あれば）
- 持ち帰るディレクトリ：`results/bench-gomp/`（`epyc_s1_smt-off_gomp/`・`work/`・`check_*` をすべて）。devbox-lab の `~/Download/epyc/` に置いてもらう
- `epyc_s1_smt-off_gomp/` の CSV は、tileQR_data の `raw_data/epyc_s1_smt-off_gomp/` にそのまま置ける名前（`epyc-gomp_size<S>_nb32-512_th32_t1_<開始の日付>_<時刻>.csv`）。取り込みは devbox-lab 側で行う

## 6. REPORT.md

`results/bench-gomp/REPORT.md` を書く：手順ごとの結果（上の表）、直したスクリプト（あれば commit とともに）、気になったこと。解釈はしない。

## 7. ファイル

- `run_size.sh SIZE REP` … 1 size × 1 反復。`run_size.sh check` は事前確認だけ
- `status.sh` … どれが終わったか、見積もりの倍率
- `other_cpu.py` … 他ユーザーの CPU 使用率（/proc を 2 秒あけて2回読む。ps の %CPU は起動からの平均なので使わない）
- 結果の中身：`work/size<S>_r<REP>/` に nb ごとの `nbNNN.csv`、`nb_times.csv`（nb ごとの時間・他ユーザー・待ち・MHz）、`clock.txt`（60 秒ごと）、`meta.txt`、`affinity*.txt`、`run.log`、`points.log`。全部そろうと `epyc_s1_smt-off_gomp/` に正規の名前で置く
