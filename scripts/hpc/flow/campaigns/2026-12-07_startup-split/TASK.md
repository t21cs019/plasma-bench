# 手順書：不老・弐で計時区間の始めを分けて測る（スレッド固定あり・なし）（2026-12-07_startup-split）

不老・弐（Type I、p = 192）で 1 ジョブを流し、結果を devbox-lab に持ち帰るまでの手順。**結果の解釈はしない。** 解釈は devbox-lab で行う。

## 0. なぜ流すか

- 不老・弐の本番スイープ（11-10、スレッド固定あり）では、同じ条件の 5 回が 2 つのかたまりに分かれる。約 13〜15 ms の遅れが、約 4 回に 3 回入る（`tileQR_data/analysis/2026-11-10_flow2-sweep-check/report.md`）
- 候補は、計時区間の中の ①スレッドの生成 と ②各スレッドの最初の malloc（`analysis/2026-12-02_flow-variance-cause/`）。EPYC 7543 の startup-split（12-02）では、①②とも p にほぼ比例した（p = 192 に外挿すると約 10.5 ms ＋ 5.6 ms）
- この計測で次の 2 つを確かめる
  1. ①②を計時の前に済ませると（tm）、遅いかたまりが消えるか
  2. スレッドを固定しない（none）ときにも、2 つのかたまりがあるか（10-31 の A/B テストは 1 点 5 回しかなく、分からなかった）
- 12-02 のゼミで、不老・弐は自由に使ってよいことになった（ポイントの使用は 3%）

## 1. 条件

共通：`~/Library/plasma` の plasmatest（11-24 の tau-cause と同じもの。libgomp）、p = 192、`numactl --cpunodebind=0-3 --membind=0-3`（ソケット 0）、size 1024、nb 192、ib 48、`--test=y`、`OPENBLAS_NUM_THREADS=1`、`OMP_WAIT_POLICY`・`GOMP_SPINCOUNT` は unset。**1 回の計測 ＝ 1 プロセス。**

| 種類 | スレッドの固定 | 計時の前に温める | shim | プロセスの数 |
|---|---|---|---|---|
| none-def | あり（`OMP_PLACES=cores OMP_PROC_BIND=close`） | なし | rgshim | 50 |
| tm-def | あり | ①②を済ませる（thrmalloc） | rgshim | 50 |
| noshim | あり | − | なし | 50 |
| none-def-nobind | なし（`OMP_PLACES`・`OMP_PROC_BIND` を外す） | なし | rgshim | 50 |
| tm-def-nobind | なし | ①②を済ませる | rgshim | 50 |
| noshim-nobind | なし | − | なし | 50 |

- 計 **300 プロセス**。50 巡で、各巡に全条件を 1 回ずつ、条件の順を巡ごとに入れ替える
- size 1024・nb 192・ib 48 は、本番スイープで 2 つのかたまりがはっきり見える点（11-10 の 1024/192/48 の 5 回は 18.4・21.7・32.1・33.7・41.3 ms）。EPYC 7543 の startup-split とも同じ
- shim（`rgshim.c`）と確かめのスクリプト（`check_rg.py`）は、EPYC の `scripts/hpc/epyc7543/campaigns/2026-12-03_startup-split/` のものをそのまま使う
- 見込み：10〜20 分（devbox の p = 4 では 1 プロセス 0.13 秒）。`t1-single`（1 ノード占有）、walltime 1 時間

## 2. 投入

不老・弐のログインノードで：

```bash
cd ~/Workspace/plasma-bench
git status --short                # 変更が残っていれば止めて伝える
git fetch origin
git switch feat/flow-startup-split   # 無ければ: git switch -c feat/flow-startup-split --track origin/feat/flow-startup-split
git pull --ff-only
git log -1 --oneline
S=scripts/hpc/flow/campaigns/2026-12-07_startup-split
qsub $S/job.sh
```

- ジョブは最初に `0_check.sh` を流す（1〜2 分）。`[NG]` があると本番を流さずに終わる。
  - 確かめる内容：plasmatest のライブラリ、`GOMP_parallel`・`omp_get_wtime` を横取りできるか、shim を作れるか、p = 192 で固定あり・なし × 温める・温めないを 1 回ずつ流したときの領域の数、固定ありで 192 本が 1 コアずつになっているか
- 本番は `1_run.sh`（300 プロセス）。巡の数を変えるなら `qsub -v ROUNDS=30 $S/job.sh`
- 状態は `qstat`、ジョブの出力は `startup_split.o<ジョブ番号>`

## 3. 終わったら

ジョブの出力の最後が `[完了] results/startup-split-flow_<時刻>` で、その前に `[確認] すべて期待どおり` が出ていればよい。

`[STOP] 0_check.sh reported NG` で終わった場合は、`results/startup-split-flow_check_<時刻>/log.txt` の `[NG]` の行を伝える。直してもう一度流すかは devbox-lab で決める。

## 4. 終わったあとの確認（`after.txt` に出る表）

| # | 確かめること | 期待 |
|---|---|---|
| 1 | runs.csv の行数 | 300 |
| 2 | exit ≠ 0 か Time が空 | 0 |
| 3 | rg_ok = 0 | 0 |
| 4 | `rg/*.jsonl` の数 | 200 |
| 5 | rgshim の Time と plasmatest の Time の差が 1% を超える | 0 |
| 6 | 他のユーザーの CPU > 100% | 0 |
| 7 | run.log の `[warn]`・`[wait]` | 0（あれば行を写す） |
| − | noshim / none-def の Time の中央値の比 | 書くだけ |

`meta.txt` の `affinity (bind=close)` が `threads=192, 異なるコア集合=192`、`affinity (bind=none)` が `threads=192` であることも書き写す。

## 5. 持ち帰り

```bash
cd ~/Workspace/plasma-bench/results
tar czf startup-split-flow_<時刻>.tgz startup-split-flow_<時刻> startup-split-flow_check_<時刻>
```

ジョブの出力 `startup_split.o<ジョブ番号>` も添えて、devbox-lab の `~/Download/flow/` に置く。`show_point` の Used も控えておく。

## 6. 守ること

- 計測の条件（p、size、nb、ib、numactl、`--test=y`、shim）は変えない。変えたくなったら止めて聞く
- スクリプトが `[ERROR]` で止まったら、手で続きをせずに伝える
