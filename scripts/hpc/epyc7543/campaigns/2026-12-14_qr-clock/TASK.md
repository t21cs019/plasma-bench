# 指示書：QR の計測中のクロックを記録する（2026-12-14_qr-clock）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。devbox-lab の Claude が書いた。このディレクトリのスクリプトを使って、次の 3 つをする：確かめ（0_check.sh）、本番（1_run.sh）、終わったあとの確認（2_verify.py）。**結果の解釈はしない。** 解釈は devbox-lab 側でする。

QR（12-02 の qr-gomp と同じ plasmatest・同じ条件）を流し、計時区間の中で**コアが実際に何 GHz で動いていたか**を記録する。

## 1. 背景（最小限）

- 12-02 の qr-gomp では、QR の中のカーネルの 1 回の時間が、1 コアの計測（約 3.7 GHz）より長かった。32 本を同時に動かす計測（kernel-par）では、遅れの多くがクロックの低下だった。ただし QR を流している間のクロックは測っていない。今回はそれを測る
- plasmatest・ライブラリ・条件は qr-gomp と同じ
  - plasmatest：`~/Library/plasma`（gomp）
  - 行列：size 1024・2048・4096 × nb 32・64・96・128・192（ib = nb/4）
  - p = 32、スレッド固定（close）、3 回
- 種類は 3 つ

| 種類 | obshim | trshim | perf | 取れるもの |
|---|---|---|---|---|
| clk | stamp | − | `perf stat -A -C 0-31`。計時区間だけを数える | 区間の中の、CPU ごとの平均クロックと C0 の割合 |
| clktls | tls | − | 同上 | 同上（OpenBLAS の共有の表を差し替えたとき） |
| prof | stamp | ○ | `perf record -a -C 0-31 -e cycles -c 2800000 -k CLOCK_MONOTONIC` | クロックの時間による変化と、タスクの時刻 |

- **clk・clktls で計時区間だけを数える仕組み**
  - `shim/obshim.c` は qr-gomp の obshim を写し、`OBSHIM_PERFCTL` を足したもの
  - plasmatest が 1 回目の `omp_get_wtime` を呼ぶと、obshim は perf に `enable` を送り、ack を待ってから時刻を取る
  - 2 回目では、時刻を取ってから `disable` を送る
  - perf 側は `-D -1 --control fifo:ctl,ack` で、数えない状態から始まる
- **イベントの組**
  - msr の組（`cycles,msr/aperf/,msr/mperf/,msr/tsc/`）を使う。aperf ÷ mperf × TSC の速さが、C0 にいた間のクロックになる
  - msr の組が使えなければ basic の組（`cycles,cpu-clock`）を使う。どちらにするかは 0_check.sh が決める
- trshim と `check_trace.py` は `../2026-12-02_qr-gomp/` のものをそのまま使う（写していない）

## 2. 守ること

- **共用機。** 流す前に、他のユーザーの CPU 使用率を確かめる
  - 1_run.sh も 1 回ごとに確かめる。100% を超えていれば下がるまで待ち、30 分超えたままなら止まる
  - 合計が 100% を超えていたら流さず、ユーザーに伝える。計測中にほかの重い処理を流さない
- **ほかの計測と同時に流さない。** ベンチマークの取り直し（bench-gomp）を流していないことを確かめる
- **変えない：** `~/Library`、`/usr/local`、`/opt`、`~/Download/build_*`、`~/.bashrc`、`scripts/hpc/lib/`、`../2026-12-02_qr-gomp/` の中身
  - sudo は使わない。パッケージを入れない
  - このディレクトリの `shim/*.so` は作ってよい
- **消さない。** スクリプトが `[ERROR]` か `[止める]` で止まったら、手で続きをせずユーザーに伝える
- **git**
  - ブランチ `feat/qr-clock` 以外に push しない。main にマージしない
  - 結果（`results/` の下）は git に入れない
- **スクリプトを直すとき**
  - 明らかな不具合だけ直してよい。直したらこのブランチに commit・push し、REPORT.md に書く
  - 計測の条件（size、nb、ib、p、回数、種類、plasmatest、ライブラリ、perf の取り方）は変えない。変えたくなったら止めてユーザーに聞く
- 迷ったら止める

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
git fetch origin
git switch feat/qr-clock          # 無ければ: git switch -c feat/qr-clock --track origin/feat/qr-clock
git pull --ff-only
S=scripts/hpc/epyc7543/campaigns/2026-12-14_qr-clock
df -h ~                           # 空きが 5 GB 未満なら止める
```

### 3.1 確かめ（2〜3 分。小さい試しを含む）

```bash
bash $S/0_check.sh
```

- 何をするか
  - 1：perf の版、`perf_event_paranoid`（12-02 の kernel-par では 0）、cpufreq の設定を記録する
  - 2：msr のイベントが使えるかを見て、EVSET を決める
  - 3：`--control` と `-D -1` が使えるか（送らなければ数えない・enable で数え始める・ack が返る）
  - 4：小さい試し（size 2048・nb 128・1 回・3 種類）を流し、2_verify.py で確かめる
- **最後が `[完了] NG なし` でなければ止めて、ユーザーに `results/qr-clock_check_<時刻>/log.txt` を見せる**
- 最後の行近くの `EVSET=…` を本番で使う

### 3.2 本番（tmux の中で。10〜20 分の見込み）

```bash
tmux new -s qrclock
EVSET=<3.1 の値> bash $S/1_run.sh
```

- 135 実行（15 点 × 3 種類 × 3 回）
  - 12-02 の qr-gomp は 360 実行で 360 秒だった
  - prof は perf record と perf script の分だけ長い
- **1 時間を超えても終わらなければ、止めずにユーザーに伝える**
- 終わると `[完了] results/benchmark/epyc_s1_smt-off_gomp_qr-clock_<時刻>` が出る
- 途中で止まったら、そのディレクトリのまま、どこまで終わったかをユーザーに伝える（流し直さない）

### 3.3 終わったあとの確認

```bash
D=results/benchmark/epyc_s1_smt-off_gomp_qr-clock_<時刻>
R=$(ls -d results/benchmark/epyc_s1_smt-off_gomp_qr-gomp_2026120* 2>/dev/null | head -1)   # 12-01 の qr-gomp（あれば）
python3 $S/2_verify.py $D --expect 135 ${R:+--ref $R} | tee $D/verify.txt
grep -c '\[warn\]\|\[wait\]' $D/run.log
ls $D/trace/*.check.txt | wc -l          # 45
ls $D/perf/prof_*.script.gz | wc -l      # 45
du -sh $D
```

- 期待
  - 2_verify.py が `[完了] NG なし`（12-14 に clk・clktls の区間の確かめを直した：区間は Time より、最大で 2 つの ack を待った時間だけ長くてよい。ack を待つ上限は 10 ms）
  - warn・wait が 0（あれば行を写す）
  - check.txt と script.gz がそれぞれ 45 個
- 2_verify.py の「中央値（情報）」の表は、REPORT.md に写す（解釈はしない）
- `--ref` を渡すと、qr-gomp の stamp との Time の比も出る
  - perf と obshim を付けたせいで遅くなっていないかの目安になる
  - 1 から大きく離れていたら、REPORT.md の「気になったこと」に書く

## 4. ユーザーに伝えること（最後に）

- 3.1 の結果
  - NG の有無、EVSET
  - perf の版と paranoid、cpufreq の設定（driver・governor・boost）
- 3.2 の実際の時間（run.log の `===== end`）
- 3.3 の結果
- 持ち帰るディレクトリ：`results/qr-clock_check_*`、`results/benchmark/epyc_s1_smt-off_gomp_qr-clock-check_*`、`results/benchmark/epyc_s1_smt-off_gomp_qr-clock_<時刻>`（本番）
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
  - `1_run.sh`：土台は `../2026-12-02_qr-gomp/1_run.sh`
  - `2_verify.py`
  - `reduce_clk.py`：1 実行の perf の出力から runs.csv の列を作る
  - `shim/obshim.c`：qr-gomp の版に `OBSHIM_PERFCTL` と、meta の `mono0_ns` を足したもの
- devbox-lab で確かめたこと
  - obshim の fifo のやりとり。perf の代わりの応答役に、計時区間の始めに enable、終わりに disable が届き、ack が返った。ack を待った時間は 0.03〜0.12 ms
  - 偽物の perf と numactl で、1_run.sh を p = 4・size 512 で最後まで流した。trace の確かめも通った
  - reduce_clk.py を、作った入力で確かめた
- **devbox-lab で確かめていないこと（devbox に perf が無い）**
  - 本物の perf の `--control`・`-D -1`・msr のイベント
  - `perf stat -A -x,` の出力の形
  - `perf script -F cpu,time,period,event --ns` の行の形（reduce_clk.py は `[003] 123.456789012: 2800000 cycles:` を読む）
  - 0_check.sh の 3・4 が、EPYC での最初の確かめになる。prof の行の形が違って `prof_samples` が 0 になったときだけ、reduce_clk.py の読み取りを直してよい（REPORT.md に書く）
