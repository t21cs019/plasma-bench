# 指示書：QR を p を変えて測る（2026-12-15_qr-pscan）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。devbox-lab の Claude が書いた。このディレクトリのスクリプトを使って、次の 3 つをする：確かめ（0_check.sh）、本番（1_run.sh）、終わったあとの確認（2_verify.py）。**結果の解釈はしない。** 解釈は devbox-lab 側でする。

**qr-clock（`feat/qr-clock`）の本番が終わってから始める。同時に流さない。**

## 1. 背景（最小限）

- 12-02 の qr-gomp と同じ plasmatest・同じ QR を、**p = 4・8・16・32** で流す
  - plasmatest：`~/Library/plasma`（gomp）
  - 行列：size 1024・2048・4096 × nb 32・64・96・128・192（ib = nb/4）
  - スレッド固定（close）、3 回
- なぜ p を変えるのか
  - 計時区間の中の各項目（計算・OpenBLAS の共有の表・libgomp・DAG の待ち）が、p によってどう変わるかを、同じ機種の中で分けたい
  - p = 4 は CCD 1 つ分。p は CCD（L3 を共有する 4 コア）の倍数にする
- 種類は 6 つ。全部の種類で、obshim が計時区間の中の並列領域 ①②③ の入りと出の時刻を取る
  - ① スレッドの生成、② 最初の malloc、③ 分解
  - obshim はこのディレクトリの版。qr-clock の obshim に、GOMP_parallel の横取りを足したもの

| 種類 | obshim | trshim | perf | 取れるもの |
|---|---|---|---|---|
| stamp | stamp | − | − | 素の時間、①②③ |
| pass | pass | − | − | 共有の表の alloc の回数・1 回の時間 |
| tls | tls | − | − | 共有の表を差し替えたときの時間 |
| perf | stamp | − | `perf record -k CLOCK_MONOTONIC -e cpu-clock` | perf の内訳。script.gz を毎回残す |
| trace | stamp | ○ | − | タスクの時刻 |
| clk | stamp | − | `perf stat -A -C 0-(p-1)`、計時区間だけ（qr-clock と同じ） | CPU ごとのクロック・C0 の割合 |

- trshim・`check_trace.py`・`reduce_perf.py` は `../2026-12-02_qr-gomp/` のものをそのまま使う
- clk の確かめは、qr-clock の 12-14 の直しと同じ。区間は Time より、最大で 2 つの ack を待った時間だけ長くてよい

## 2. 守ること

- **共用機。** 流す前に、他のユーザーの CPU 使用率を確かめる
  - 1_run.sh も 1 回ごとに確かめる。100% を超えていれば下がるまで待ち、30 分超えたままなら止まる
  - 合計が 100% を超えていたら流さず、ユーザーに伝える
- **ほかの計測と同時に流さない。** qr-clock・bench-gomp が動いていないことを確かめる（0_check.sh も plasmatest の有無を見る）
- **変えない：** `~/Library`、`/usr/local`、`/opt`、`~/Download/build_*`、`~/.bashrc`、`scripts/hpc/lib/`、ほかのキャンペーンのディレクトリの中身
  - sudo は使わない。パッケージを入れない
  - このディレクトリの `shim/*.so` は作ってよい
- **消さない。** スクリプトが `[ERROR]` か `[止める]` で止まったら、手で続きをせずユーザーに伝える
- **git**
  - ブランチ `feat/qr-pscan` 以外に push しない。main にマージしない
  - 結果（`results/` の下）は git に入れない
- **スクリプトを直すとき**
  - 明らかな不具合だけ直してよい。直したらこのブランチに commit・push し、REPORT.md に書く
  - 計測の条件（size、nb、ib、p、回数、種類、plasmatest、ライブラリ、perf の取り方）と、確かめの基準は変えない。変えたくなったら止めてユーザーに聞く
- 迷ったら止める

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
git fetch origin
git switch feat/qr-pscan          # 無ければ: git switch -c feat/qr-pscan --track origin/feat/qr-pscan
git pull --ff-only
S=scripts/hpc/epyc7543/campaigns/2026-12-15_qr-pscan
df -h ~                           # 空きが 20 GB 未満なら止める
```

### 3.1 確かめ（3〜5 分。小さい試しを含む）

```bash
EVSET=msr bash $S/0_check.sh
```

- 何をするか
  - 1：他のユーザーの CPU、`perf_event_paranoid`、ほかの plasmatest が動いていないか
  - 2：L3 の組を記録する
  - 3：小さい試し（p 4・32、size 1024、nb 128、1 回、6 種類 ＝ 12 行）を流し、2_verify.py で確かめる
- **最後が `[完了] NG なし` でなければ止めて、ユーザーに `results/qr-pscan_check_<時刻>/log.txt` を見せる**

### 3.2 本番（tmux の中で。1〜2 時間の見込み）

```bash
tmux new -s qrpscan
EVSET=msr bash $S/1_run.sh
```

- 1,080 実行（4 p × 15 点 × 6 種類 × 3 回）
  - いちばん長いのは p = 4・size 4096・nb 32（1 回 10 秒前後の見込み）
- **3 時間を超えても終わらなければ、止めずにユーザーに伝える**
- 終わると `[完了] results/benchmark/epyc_s1_smt-off_gomp_qr-pscan_<時刻>` が出る
- 途中で止まったら、そのディレクトリのまま、どこまで終わったかをユーザーに伝える（流し直さない）

### 3.3 終わったあとの確認

```bash
D=results/benchmark/epyc_s1_smt-off_gomp_qr-pscan_<時刻>
R=$(ls -d results/benchmark/epyc_s1_smt-off_gomp_qr-gomp_2026120* 2>/dev/null | head -1)   # 12-01 の qr-gomp（あれば）
python3 $S/2_verify.py $D --expect 1080 ${R:+--ref $R} | tee $D/verify.txt
grep -c '\[warn\]\|\[wait\]' $D/run.log
ls $D/trace/*.check.txt | wc -l          # 180
ls $D/perf/perf_*.script.gz | wc -l      # 180
du -sh $D
```

- 期待
  - 2_verify.py が `[完了] NG なし`
  - warn・wait が 0（あれば行を写す）
  - check.txt と script.gz がそれぞれ 180 個
- 2_verify.py の「中央値（情報）」の表は、REPORT.md に写す（解釈はしない）
- `--ref` の比（p = 32 の stamp と 12-01 の qr-gomp の stamp の Time の比）が 1 から大きく離れていたら、REPORT.md の「気になったこと」に書く

## 4. ユーザーに伝えること（最後に）

- 3.1 の NG の有無と、L3 の組（p = 4 が L3 1 つ分になっているか）
- 3.2 の実際の時間（run.log の `===== end`）
- 3.3 の結果
- 持ち帰るディレクトリ：`results/qr-pscan_check_*`、`results/benchmark/epyc_s1_smt-off_gomp_qr-pscan-check_*`、`results/benchmark/epyc_s1_smt-off_gomp_qr-pscan_<時刻>`（本番）
  - devbox-lab の `~/Download/epyc/` に置いてもらう（zip にしてよい）

## 5. REPORT.md

本番のディレクトリに `REPORT.md` を書く。解釈はしない。中身は次のとおり。

- 手順ごとの結果
- 2_verify.py の中央値の表
- 直したスクリプトがあれば、その commit
- 気になったこと

## 6. 参考（devbox-lab 側のメモ）

- ファイル
  - `0_check.sh`
  - `1_run.sh`：qr-gomp と qr-clock の 1_run.sh を合わせたもの
  - `2_verify.py`
  - `reduce_run.py`：qr-clock の reduce_clk.py に、①②③・alloc の回数・perf の区間のずれの列を足したもの
  - `shim/obshim.c`：qr-clock の版に GOMP_parallel の横取りを足したもの
- devbox-lab で確かめたこと
  - obshim の ①②③ の記録：plasmatest（p = 4、size 1024）で計時区間の中に 3 つ出た
  - stamp・pass・tls・perf・trace の 5 種類を、p = 2・4、size 512 で最後まで流した。perf と numactl は偽物で代用した。2_verify.py は NG なし
- devbox-lab で確かめていないこと
  - 本物の perf での perf・clk の種類（clk は qr-clock の EPYC での試しで動いた）
  - p < 32 のときの `perf stat -C 0-(p-1)`
