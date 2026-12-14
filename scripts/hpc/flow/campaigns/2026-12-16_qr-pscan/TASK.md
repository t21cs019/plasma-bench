# 手順書：不老・弐で QR を p を変えて測る（2026-12-16_qr-pscan）

不老・弐（Type I、ソケット 0）でジョブを 1 本流し、結果を devbox-lab に持ち帰るまでの手順。**結果の解釈はしない。** 解釈は devbox-lab で行う。

## 0. なぜ流すか

- 計時区間の ③（分解の並列領域）の中の各項目（計算・OpenBLAS の共有の表・libgomp・DAG の待ち）が p でどう変わるかを、機種ごとに分けて測る
  - 機種の中では、タスク数・D・タスク数/p・平均の並列度/p がいつも同じ順に並ぶので、p を変えないと効果が分けられない（`tileQR_data/analysis/2026-12-09_item-correlation`）
- 研究室の EPYC 7543 では 12-14 に p = 4・8・16・32 で流した（`2026-12-15_qr-pscan`）。同じスクリプトを使い、AOBA と不老・弐でも流す
- 12-02 のゼミで、不老・弐は自由に使ってよいことになった（大きなジョブは規模を先に示す）。この計測の規模は 12-15 にユーザーに示し、了承を得た

## 1. 条件

スクリプトは `scripts/hpc/epyc7543/campaigns/2026-12-15_qr-pscan/`（EPYC 7543 と同じもの）。12-15 に、AOBA と不老・弐で動くように直した。

| 項目 | 値 |
|---|---|
| plasmatest | `~/Library/plasma`（libgomp。11-24 の tau-cause と同じもの） |
| p | 4・8・16・48・96・192 |
| NUMA ノード | p が収まるだけ使う。p ≤ 48 はノード 0、p = 96 は 0〜1、p = 192 は 0〜3 |
| スレッドの固定 | `OMP_PLACES=cores OMP_PROC_BIND=close` |
| size | 1024・2048・4096 |
| nb | 64・96・128・192・256（EPYC の 32 は外し、256 を足した） |
| ib | nb/4 |
| 種類 | stamp・pass・tls・perf・trace・clk の 6 つ |
| 回数 | 3 回 |
| 合計 | 6 × 3 × 5 × 6 × 3 ＝ **1620 回** |

- nb 32 を外した理由：過去のスイープの size 4096・p 192 では 1 回 38 秒かかり、perf の記録も大きくなりすぎる
- perf の試料の間隔は、p が 32 を超えると 32/p 倍に広げる。試料の総数が p = 32 と同じくらいになるように
- clk（CPU ごとのクロック）は、0_check.sh が使えるものを自分で選ぶ
  - msr の事象（aperf・mperf・tsc）が使えれば使う。使えなければ cycles と cpu-clock
  - `perf stat --control` が使えれば、計時区間だけを数える。使えなければ、プロセス全体を数える
- meta.txt に、クロックの環境（governor・cpufreq のドライバ・boost・`related_cpus`・周波数の上限と下限）を書く
- 見込み：30〜40 分。`t1-single`（1 ノード占有）、walltime 2 時間

## 2. 投入

不老・弐のログインノードで：

```bash
cd ~/Workspace/plasma-bench
git status --short                # 変更が残っていれば止めて伝える
git fetch origin
git switch feat/qr-pscan-hpc      # 無ければ: git switch -c feat/qr-pscan-hpc --track origin/feat/qr-pscan-hpc
git pull --ff-only
git log -1 --oneline
qsub scripts/hpc/flow/campaigns/2026-12-16_qr-pscan/job.sh
```

- 投入の前に、メンテナンスの予定を確かめる。2 時間以内にかかるなら投入しない
- ジョブは最初に `0_check.sh` を流す（2〜3 分）。`[NG]` があると、本番を流さずに `[STOP]` で終わる
  - 0_check.sh で確かめること
    - perf・`perf_event_paranoid`
    - msr の事象と `--control` が使えるか
    - p = 4・192、size 1024、nb 128 を 6 種類流して、`2_verify.py` で確かめる
- 状態は `qstat`。ジョブの出力は `qr_pscan.o<ジョブ番号>`

## 3. 終わったら

ジョブの出力の最後に `[DONE] results/benchmark/flow2-t1_s1_smt-off_gomp_qr-pscan_<時刻>` が出ていればよい。その前に、`verify.txt` の最後の 8 行が出る。

| # | 確かめること | 期待 |
|---|---|---|
| 1 | `verify.txt` の最後の行 | `[完了] NG なし` |
| 2 | runs.csv の行数（見出しを除く） | 1620 |
| 3 | run.log の `[warn]`・`[wait]` | 0（あれば行を写す） |
| 4 | `[注意] clk の ack の待ち…` | 書き写すだけ（Time の外なので NG ではない） |

あわせて書き写すもの：

- meta.txt の `MACHINE=… EVSET=… CLKCTL=…` の行
- meta.txt の `cpufreq …` の行
- `affinity_p192.txt` の要約（`threads=192, 異なるコア集合=192`）

`[STOP] 0_check.sh reported NG` で終わったとき：

- `results/qr-pscan_check_<時刻>/log.txt` の `[NG]` の行を伝える
- 直してもう一度流すかは、devbox-lab で決める

## 4. 持ち帰り

```bash
cd ~/Workspace/plasma-bench/results
tar czf qr-pscan-flow_<時刻>.tgz benchmark/flow2-t1_s1_smt-off_gomp_qr-pscan_<時刻> \
    benchmark/flow2-t1_s1_smt-off_gomp_qr-pscan-check_<時刻> qr-pscan_check_<時刻>
```

- ジョブの出力 `qr_pscan.o<ジョブ番号>` も添えて、devbox-lab の `~/Download/flow/` に置く
- `show_point` の Used も控えておく（流す前と後）

## 5. 守ること

- 計測の条件（p、size、nb、ib、numactl、種類、回数、plasmatest）は変えない。変えたくなったら止めて聞く
- スクリプトが `[ERROR]` で止まったら、手で続きをせずに伝える
- 結果（`results/` の下）は git に入れない。`feat/qr-pscan-hpc` 以外に push しない
