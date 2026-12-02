# 指示書：EPYC 7543 で、タイル QR のベンチマークを gomp の PLASMA で取り直す（2026-12-02_bench-gomp）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。devbox-lab の Claude が書いた。このディレクトリのスクリプトで、タイル QR（`plasmatest dgeqrf`）の nb・ib スイープを、過去の `epyc_s1_smt-off` と同じ格子で 5 回ずつ取り直す。**結果の解釈はしない。** 解釈は devbox-lab 側で行う。

## 1. 背景（最小限）

- 12-01 に、データを libgomp にそろえるため、EPYC 7543 に限ってベンチマークを gomp で取り直すと決めた（ほかの機種は取り直さない）
- 12-01 の `2026-12-01_kernel-bench` で、`~/Library/plasma` は PLASMA 548e0bd を GCC（libgomp）で作り直したものになった。OpenBLAS は `~/Library/openblas`（0.3.28、ZEN、libgomp）。過去の libiomp5 のものは `~/Library/legacy-iomp/`
- 格子（tileQR_data の `spec/plan.yaml`、過去と同じ）：p = 32、size 1024・2048・4096・8192・16384、nb 32〜512、ib 8〜nb/2。刻みは nb も ib も size ≤ 4096 で 4、それより大きいと 8。**1 size・1 反復の点の数は size ≤ 4096 で 3963、8192・16384 で 1022**
- 測り方は `scripts/hpc/lib/tileqr_sweep.sh`（不老・弐・AOBA で使ったもの）と同じ：`common.sh` の関数で numactl（`--cpunodebind`・`--membind`）と `OMP_PLACES=cores OMP_PROC_BIND=close`、`python -m plasma_perf bench tileqr --trials 1`（`plasmatest dgeqrf`。GFlops は分解だけの時間から出る）。違いは nb を1つずつ呼ぶことと、検算をしないこと
- **【12-02 に変更】検算ありに戻した（`--test=y`、ユーザーが決めた）。** 3.2b の確かめで、検算なしは size 1024 の nb 96〜160 で約 14% 遅く、size 2048 では約 6% 速かった（向きが size で逆）。過去・ほかの機種と同じ検算ありにそろえる。以下の段落は 12-01 の判断の記録（もう使わない）：検算（`--test`）は外す（12-01 にユーザーが決めた）。 過去は既定の `--test=y` で、時間の約 75% が検算だった。検算は分解の後に行われ、GFlops は分解の時間だけから出るので、値は変わらないはず。それを最初に `run_size.sh ab` で確かめる（3.2）。代わりに、各 size・反復の最初に2点だけ `--test=y` で流して pass かを見る（スクリプトが行う。FAILED なら止まる）
- 過去の EPYC のデータとの違い：OpenMP が libiomp5 → libgomp（意図したもの）。**スレッドの固定は、12-02 に「固定なし」に変えた**（3.2c の比べで、固定ありは同じ点の回の変動 CV 7.0%、固定なし 3.2%。平均の GFlops と最適な nb は同じ。過去の EPYC・ほかの機種と同じ固定なし）。numactl（`--cpunodebind=0 --membind=0`）は残す（NUMA ノードが 1 つなので実質なし）

## 2. 守ること

- **共用機。** スクリプトが nb ごとに他ユーザー（root を含む）の CPU 使用率を確かめ、合計が **10%**（12-03 に 100% から下げた。3.0c）を超えていれば 1 分ずつ待つ（`waits.txt` に記録）。毎朝の自動更新（apt）も避ける（3.0c）。1つの nb の前に 120 分待っても空かなければ止まる（終了コード 3）。そのときはユーザーに伝え、空いてから同じコマンドで再開する。計測中にほかの重い処理を流さない
- **変えない**：`~/Library`、`/usr/local`、`/opt`、`~/Download/build_*`、`~/.bashrc`、`scripts/hpc/lib/`。sudo は使わない。パッケージを入れない
- **消さない。** `results/bench-gomp/` の中も消さない（途中で止まった nb のファイルはスクリプトが `aborted/` に移す）
- **git：** ブランチ `feat/epyc-gomp-1202` 以外に push しない。main にマージしない。結果（`results/` の下）は git に入れない
- **スクリプトを直すとき：** 明らかな不具合だけ直してよい。直したらこのブランチに commit して push し、`REPORT.md` に書く。**計測の条件**（size、nb・ib の格子、p、スレッド固定・numactl、plasmatest とライブラリ、`--test=y`、`--trials 1`）は変えない。変えたくなったら止めてユーザーに聞く
- スクリプトが `[ERROR]` で止まったら、手で続きをせずユーザーに伝える。迷ったら止める

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
git fetch origin
git switch feat/epyc-gomp-1202          # 無ければ: git switch -c feat/epyc-gomp-1202 --track origin/feat/epyc-gomp-1202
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
| `bound: 32 cores` と `affinity (bind=none): threads=32`（固定なしなので「異なるコア集合」は 1、各スレッドが 0〜31 に動ける） | そのとおり | 止める |
| `SMT active: 0` | 0 | 1 なら止める（スクリプトも止まる） |
| `~/Library/plasma/README.txt` | 548e0bd を GCC（libgomp）で作った、とある | 止める |

### 3.2 検算あり・なしの比べ（約 5 分）、最初の1本（約 10 分）と、見積もりの直し

```bash
tmux new -s bench          # 以降は tmux の中で
bash $S/run_size.sh ab
```

size 1024、nb 64・128・192・256、ib 8〜nb/2（刻み 8）の 40 点を、`--test=y` と `--test=n` で交互に 3 巡流し、同じ点の GFlops の中央値を比べる。結果は `results/bench-gomp/ab_<時刻>/summary.txt`。

| 確かめること | 期待 | 違ったら |
|---|---|---|
| `点の数 40、欠測 0` | そのとおり | 止めてユーザーに伝える |
| `[判定] OK`（全体の中央値の比が 0.98〜1.02） | OK | **本番を流さず**、summary.txt をそのままユーザーに伝える |

（devbox の 4 コアで試したときは、全体の中央値の比が 1.000 だった。点ごとのばらつきは大きいので、点ごとの比は解釈しない）

OK なら、最初の1本を流す。

```bash
bash $S/run_size.sh 1024 1
bash $S/status.sh
```

はじめに `[ok] 検算の確かめ: 2 点 pass` が出て、最後に `[完了] size 1024 r1: …（3963 点、欠測 0、… 秒、待ち 0 分）` が出ればよい。`status.sh` が「済みの分: 実時間 / 見積もり → 倍率」と、倍率で直した size ごとの1反復の時間を出す。**以降の予定はこの直した時間で立てる**（2048・4096 が終わるたびに `status.sh` で倍率を見直す）。倍率が 0.5 未満か 2 を超えたら、ユーザーに伝えてから先に進む。

### 3.0c 【12-03・最初にこれ】共用機の負荷と毎朝の自動更新への備え（スクリプトの直し。条件は変えない）

**何が起きたか。** 12-02 06:56 に、size 2048 r2 の nb 92〜108 の計測が、`apt-daily-upgrade.timer`（毎朝の自動更新、unattended-upgrade）と重なり、GFlops がほかの回の約半分になった。そのとき他ユーザーの CPU は nb 92 で 99%、nb 96〜108 で 23〜26% で、前の上限（100%）の内側だったので、スクリプトは待たずに流した（確かめは各 nb の前に1回だけだった）。**この nb 92〜108 は EPYC の Claude が手で取り直し（`results/bench-gomp_redo_2048r2_nb92-108`、README つき）、devbox-lab で取り直しに差し替えた。**

```bash
git pull --ff-only       # 12-03 の版。流れている本が無いとき（status.sh の「いま流れているもの: なし」）に
```

直したこと（`run_size.sh`。cond.txt の条件の文字列は変えていないので、途中の本もそのまま再開できる）：

1. **上限を下げた**：`CPU_LIMIT` の既定を 100 → **10**（普段は 1〜8%）。待つ動き（1 分ずつ、`WAIT_MAX`＝120 分で止まる）は同じ
2. **毎朝の自動更新を避ける**：各 nb の前に、(a) `apt-daily-upgrade.service`・`apt-daily.service`・`unattended-upgrade`・`dpkg` が動いていれば待つ。(b) `apt-daily-upgrade.timer`・`apt-daily.timer` の次の時刻（`systemctl show -p NextElapseUSecRealtime`）が、その nb の終わる見込みより前なら、更新が動き出して止まるまで待つ（時刻を過ぎても動かないときは、その時刻＋80 分まで。ランダムの遅れが最大 60 分あるため）。nb の見込みは、同じ size の終わった nb の時間（`nb_times.csv`）から、無ければ 15 分。sudo は使わない。systemctl で timer が読めない機械では (b) を飛ばして `[note]` を出す。待ったことは `waits.txt` に理由つきで残る。**自動更新で待つのは上限なし**（更新が済めば進む。止まらない）
3. **計測中の負荷も記録する**：各 nb の最中に、裏で 10 秒ごとに他ユーザーの CPU と更新の有無を記録（`monitor.txt`）。`nb_times.csv` に列 `other_cpu_max_during`（その nb の間の最大 %）と `apt_during`（前後・最中に更新が動いたら 1）を足した（前の版で始めた本を再開すると、前の行は空）
4. **要確認の nb**：計測中の最大が上限（10%）を超えた nb、前後・最中に更新が動いた nb を `work/size<S>_r<R>/suspect_nb.txt`（nb・開始・理由のタブ区切り）に書く。データはそのまま残す（流し直さない）。終わりの表示と `status.sh` の列「要確認nb」に数が出る。正規の結果の横に `_suspect.txt` も置く
5. **取り直し**：`bash $S/run_size.sh redo SIZE REP` で、その本の要確認の nb だけを同じ条件で流し直す。結果は `work/size<S>_r<R>/redo/nbNNN.csv` と、`results/bench-gomp/epyc_s1_smt-off_gomp_redo/epyc-gomp_size<S>_nb<a>-<b>_redo_th32_t1_<時刻>.csv`（と `_replaces.txt`：元のファイル名・取り直した nb の一覧・理由、`_meta.txt`・`_nbtimes.txt`・`_clock.txt`・`_affinity.txt`・`_waits.txt`）。**元の CSV・work は変えない。** 差し替えは devbox-lab で行う。取り直しがまた要確認なら採らずに `redo/aborted/` に移して終了コード 4（空いているときに同じコマンドでもう一度）。元の本が終わっていないと流せない

**取り直しの進め方。** 1 つの size の 5 本が終わったら `status.sh` の「要確認nb」を見て、あれば各本を `run_size.sh redo SIZE REP` で取り直してから伝える（数と理由を `suspect_nb.txt` から書き写す）。数が多い（1 本で 10 nb を超える）ときは、取り直す前に伝える。

**長い本（8192・16384）の注意。** 毎朝 06 時台（ランダムで〜07 時）に自動更新が動く。上の仕組みで避けるが、夜に始めて朝をまたぐと、更新が終わるまで（ふつう数分〜十数分、見込みの長い nb ではその nb の時間ぶん前から）待ちが入る。待ちは `waits.txt` に残り、計測には重ならない。

### 3.0b 【12-02・2 回目・済み】固定ありの結果を移す（消さない）

3.2c（bindab）の結果で、スレッドを固定しないことにした。固定ありで測った分（検算ありの size 1024 の 5 本、size 2048 の r1、bindab）を移し、size 1024 から固定なしで流し直す。

```bash
# いま run_size.sh が動いていないこと（bash $S/status.sh の「いま流れているもの: なし」）を確かめてから
git pull --ff-only                                         # 固定なしにした版
mv results/bench-gomp results/bench-gomp_bindclose_20261202   # 消さずに名前を変えるだけ
bash $S/run_size.sh check                                  # affinity (bind=none) を確かめる
for r in 1 2 3 4 5; do bash $S/run_size.sh 1024 $r || break; done
bash $S/status.sh
```

移さずに流すと、スクリプトが「別の条件（…）の結果」と言って止まる。**size 1024 の 5 本が終わったら止めて伝える**（size ごとに区切るのは同じ）。3.2・3.2b・3.2c は済んだので流さない。

### 3.0 【12-02 済み】検算なしの結果を移す（消さない）

```bash
git pull --ff-only                                   # 検算ありに戻した版
mv results/bench-gomp results/bench-gomp_testn_20261202   # 検算なしの size 1024 の 5 本と ab。消さずに名前を変えるだけ
bash $S/run_size.sh check
```

移さずに流すと、スクリプトが「別の条件（test=n）の結果」と言って止まる。そのあとは 3.3 の順に、**size 1024 の 1〜5 から検算ありで**流す（3.2 の ab と 3.2b は済んだので流さない）。size ごとに区切るのは同じ（1つの size の 5 本が終わったら止めて伝える）。

### 3.2c 【12-02・size 2048 の前にこれ】スレッドの固定あり・なしの比べ（10 分ほど）

検算ありの size 1024 で、5 回のばらつきが過去より 4〜10 倍大きかった（CV 3.6〜9.4%、過去の libiomp5・固定なしは 0.4〜1.0%）。原因が固定（`OMP_PLACES=cores OMP_PROC_BIND=close`）かを確かめる。固定の有無だけを変え、同じ点を交互に 10 巡流す（size 1024、nb 64・80・96・112・128・192・256、ib 8〜nb/2 の 8 刻み、検算あり）。

```bash
git pull --ff-only
bash $S/run_size.sh bindab
```

`results/bench-gomp/bindab_s1024_<時刻>/summary.txt` ができる。**終わったら止めて、summary.txt をそのままユーザーに伝え、`bindab_s1024_*` を持ち帰ってもらう。size 2048 は devbox-lab で見てから決める**（固定なしに変える可能性がある）。`affinity_none.txt` で、固定なしのスレッドが特定のコアに縛られていないこと（各スレッドが 0〜31 の全部に動ける）を書き写す。

### 3.2b 【12-02 済み】検算あり・なしの差の確かめ（5 分ほど。2048 はまだ流さない）

size 1024 の `ab` で、**nb 128 だけ検算なしが検算ありより 10〜15% 遅かった**（3 巡とも。nb 64・192・256 は差なし。本番の 1024 の nb 128 も検算なしの値に近い）。検算ありのときだけ計時の前に行列の控え（8 MB）を確保するので、メモリの位置の違いかもしれない（推定）。size 2048 に進む前に、範囲と回数を増やして確かめる。

```bash
git pull --ff-only                       # ab の size・nb・回数を変えられるようにした版
AB_SIZE=1024 AB_NBS="96 112 120 128 136 144 160" AB_ROUNDS=5 bash $S/run_size.sh ab
AB_SIZE=2048 AB_NBS="96 128 192 256" AB_ROUNDS=5 bash $S/run_size.sh ab
```

それぞれ `results/bench-gomp/ab_s<SIZE>_<時刻>/summary.txt` ができる。**2つ終わったら止めて、summary.txt を2つそのままユーザーに伝え、`ab_s*` のディレクトリを持ち帰ってもらう。** 判定（OK・要確認）にかかわらず、size 2048 の本番は devbox-lab で見てから決める（検算ありに戻す可能性がある）。

### 3.3 勧める順

1 回 ＝ 1 size × 1 反復。1 本ずつ流す（同時に2本は流せない。スクリプトが止める）。

| 順 | コマンド | 1本の見積もり | 本数 | 計 |
|---|---|---|---|---|
| 1 | `run_size.sh 1024 1`〜`5` | 0.30 時間 | 5 | 1.5 時間 |
| 2 | `run_size.sh 2048 1`〜`5` | 0.69 時間 | 5 | 3.5 時間 |
| 3 | `run_size.sh 4096 1`〜`5` | 1.8 時間 | 5 | 9 時間 |
| 4 | `run_size.sh 8192 1`〜`5` | 2.0 時間 | 5 | 10 時間 |
| 5 | `run_size.sh 16384 1`〜`5` | 12.3 時間 | 5 | 61 時間 |
| | | **1反復の合計 17.0 時間（式の見積もり）** | | **合計 85 時間（式）。12-02 の実測からは 35〜50 時間の見込み** |

短いものは続けて流してよい（例 `for r in 1 2 3 4 5; do bash $S/run_size.sh 2048 $r || break; done`）。**12-02 に、続けて流すと次の本が「別の run_size.sh が動いている」で止まる不具合を直した**（クロックを記録する裏の処理がロックを持ったままだった）。`git pull --ff-only` で直った版にすれば、あいだを空けなくてよい。**16384 は 1 本が数時間〜半日かかるので、機械が長く空いているとき（夜・週末）に 1 本ずつ**流す。

**size ごとに区切る。** 1つの size の 5 本が終わったら、そこで止めてユーザーに伝える（4・5 の確認をその size について行い、`results/bench-gomp/` を持ち帰ってもらう）。devbox-lab 側でデータを確かめてから、次の size に進む。途中で止まっても、同じコマンドで終わった nb を飛ばして続きから流れる（止まった nb は最初から）。終わったものを流すと `[済み]` と出て何もしない。

### 3.4 見積もりの出し方（参考）

1点の時間 ＝ 分解 ＋ 検算（`--test=y`）＋ 1回の固定分。

- 12-02 から検算あり（`--test=y`）。下の表の「--test=y（本番）」の列が本番の見積もり（「--test=n」の列は 12-01〜02 の検算なしのときの値）
- 分解：4/3·size³ / (GFlops·10⁹)。GFlops は過去の EPYC（`tileQR_data/raw/qr_sweep/epyc_s1_smt-off/`、5 反復の平均）。1反復の合計 F は 1024: 178 秒、2048: 430、4096: 1077、8192: 1218、16384: 8470
- 検算：分解の約 3.5 倍（devbox の 4 コアで 3.4〜3.7 倍、不老・弐の記録から約 3 倍）。中身は dorgqr・dormqr・dsyrk と、1 スレッドの dlange など
- 固定分：0.05 秒 ＋ 2.2×10⁻⁸·size² 秒（行列を作る dlarnv など。devbox の --test=n で測った）

| size | 点の数 | 分解 F | 固定分 | 1反復（--test=n、12-02 まで） | --test=y（本番） |
|---|---|---|---|---|---|
| 1024 | 3963 | 178 秒 | 290 秒 | 468 秒（0.13 時間） | 0.30 時間 |
| 2048 | 3963 | 430 | 564 | 994（0.28） | 0.69 |
| 4096 | 3963 | 1077 | 1661 | 2738（0.76） | 1.81 |
| 8192 | 1022 | 1218 | 1560 | 2778（0.77） | 1.96 |
| 16384 | 1022 | 8470 | 6087 | 14557（4.0） | 12.3 |
| 合計 | | | | 6.0 時間（× 5 ＝ 30 時間） | 17.0 時間（× 5 ＝ 85 時間） |

過去の EPYC の size 1024（5 反復、10-27 08:09 開始。続く 2048 が 09:57 開始）から逆算すると1反復 約 1290 秒（`--test=y`）で、この式（1091 秒）より 2 割ほど長い（libiomp5 のころ）。`status.sh` の倍率で直す。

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
| 6 | 各 `_nbtimes.txt` の `other_cpu_pct`・`other_cpu_max_during` | `other_cpu_pct` はどれも 10 以下（12-03 より前に流した分は 100 以下）。`other_cpu_max_during` が 10 を超えた nb は要確認に入っている |
| 6b | `status.sh` の「要確認nb」、各 `_suspect.txt` | 無いか、すべて `run_size.sh redo` で取り直し済（数と理由を書き写す） |
| 7 | 各 `_meta.txt` の `other_users_cpu_pct_end`、`再開` の行の数 | 書き写す |
| 8 | `_clock.txt` | 値が並んでいる（解釈しない） |
| 9 | `_affinity.txt` | `AFFINITY level=1` が 32 行、どれも `cpus=0-31`（固定なし） |
| 10 | `_testcheck.txt` | 2 行とも `pass` |

## 5. ユーザーに伝えること・持ち帰るもの

- 3.1 の結果、3.2 の `ab` の summary.txt（そのまま）と 1024 r1 の実時間と倍率、全体の実時間（`status.sh` の表をそのまま）
- 4 の表の結果、止まった・再開したこと（あれば）
- 持ち帰るディレクトリ：`results/bench-gomp/`（`epyc_s1_smt-off_gomp/`・`epyc_s1_smt-off_gomp_redo/`・`work/`・`check_*` をすべて）。devbox-lab の `~/Download/epyc/` に置いてもらう
- `epyc_s1_smt-off_gomp/` の CSV は、tileQR_data の `raw_data/epyc_s1_smt-off_gomp/` にそのまま置ける名前（`epyc-gomp_size<S>_nb32-512_th32_t1_<開始の日付>_<時刻>.csv`）。取り込みは devbox-lab 側で行う

## 6. REPORT.md

`results/bench-gomp/REPORT.md` を書く：手順ごとの結果（上の表）、直したスクリプト（あれば commit とともに）、気になったこと。解釈はしない。

## 7. ファイル

- `run_size.sh SIZE REP` … 1 size × 1 反復（`--test=y`。12-02 に戻した）。`run_size.sh check` は事前確認だけ。`run_size.sh ab` は検算あり・なしの比べ
- `run_size.sh redo SIZE REP` … 要確認の nb だけを取り直す（12-03 追加。3.0c）
- `status.sh` … どれが終わったか、見積もりの倍率、要確認の nb の数
- `other_cpu.py` … 他ユーザーの CPU 使用率（/proc を 2 秒あけて2回読む。ps の %CPU は起動からの平均なので使わない）
- 結果の中身：`work/size<S>_r<REP>/` に nb ごとの `nbNNN.csv`、`nb_times.csv`（nb ごとの時間・他ユーザー（前と最中の最大）・待ち・MHz・自動更新）、`suspect_nb.txt`（要確認の nb）、`monitor.txt`（計測中 10 秒ごと）、`waits.txt`、`redo/`（取り直し）、`clock.txt`（60 秒ごと）、`meta.txt`、`affinity*.txt`、`run.log`、`points.log`。全部そろうと `epyc_s1_smt-off_gomp/` に正規の名前で置く
