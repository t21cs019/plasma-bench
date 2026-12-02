# 指示書：gomp の PLASMA で、最適な ib の QR を測る（2026-12-02_qr-gomp の続き、TASK_bestib）

あなた（研究室の EPYC 7543 の上の Claude Code）への指示書。devbox-lab の Claude が書いた。12-01 の `TASK.md`（同じディレクトリ）と**同じスクリプト・同じ条件で、ib だけを替えて**もう一度流す。**結果の解釈はしない。**

- 12-01 は ib = nb/4 だった。今回は各 nb の最適な ib（`ib_bestib.txt`）
- `1_run.sh` に `IB_TABLE` を足した（「size nb ib」の表から ib を取る。表に無い点があれば流す前に止まる。渡さなければ今までどおり nb/4）
- ほかの条件（size 1024・2048・4096 × nb 32・64・96・128・192、p = 32、3 回、8 種類、plasmatest・ライブラリ・perf の取り方）は 12-01 と同じ

## 1. いつ流すか（2 回に分ける）

| 回 | いつ | ib | 流す size | TAG |
|---|---|---|---|---|
| **1 回目（この指示書）** | すぐ | `ib_bestib.txt`：1024・2048 は gomp の取り直しの最適な ib、4096 は過去（libiomp5）のベンチマークの最適な ib | 1024 2048 4096 | `qr-gomp-bestib` |
| 2 回目（あとで） | ベンチマークの取り直し（bench-gomp）の size 4096 が終わり、devbox-lab が最適な ib を出してから | devbox-lab が新しい表を渡す | 4096 | 別に指示する |

- **ベンチマークの取り直し（bench-gomp）と同時に流さない。** 今は size 2048 が終わったところで止まっている。この 1 回目が終わってから、size 4096 の取り直しに進む（取り直しの手順は `2026-12-02_bench-gomp/TASK.md` のまま）

## 2. 守ること

12-01 の `TASK.md` の「2. 守ること」と同じ（共用機の確認、変えないもの、消さない、迷ったら止める）。git は次のとおり：

- ブランチ `feat/qr-gomp-bestib` 以外に push しない。main にマージしない。結果（`results/` の下）は git に入れない
- 計測の条件は変えない。変えたくなったら止めてユーザーに聞く

## 3. 手順

```bash
cd ~/Workspace/plasma-bench
git fetch origin
git switch feat/qr-gomp-bestib          # 無ければ: git switch -c feat/qr-gomp-bestib --track origin/feat/qr-gomp-bestib
git pull --ff-only
S=scripts/hpc/epyc7543/campaigns/2026-12-02_qr-gomp
df -h ~                                 # 空きが 5 GB 未満なら止める
```

### 3.1 確かめ（1〜2 分）

```bash
bash $S/0_check.sh
```

12-01 の `TASK.md` の 3.1 と同じ。`[完了] NG なし` でなければ止める。

### 3.2 試走はしない

12-01 の本番は同じ点数・同じ種類で 360 秒だった（`===== end (360 sec)`）。ib が大きいほど 1 タスクあたりの BLAS の呼び出しが減るので、長くはならない見込み。**本番が 30 分を超えても終わらなければ、止めずにユーザーに伝える。**

### 3.3 本番（tmux の中で）

```bash
tmux new -s qrbestib
IB_TABLE=$S/ib_bestib.txt TAG=qr-gomp-bestib bash $S/1_run.sh
```

- 流す前に `run.log` の冒頭に `IB_TABLE=…ib_bestib.txt` と表の中身が出ることを確かめる
- 終わると `[完了] results/benchmark/epyc_s1_smt-off_gomp_qr-gomp-bestib_<時刻>` が出る。途中で止まったら、そのディレクトリのまま、どこまで終わったかをユーザーに伝える（流し直さない）

### 3.4 終わったあとの確認

12-01 の `TASK.md` の 3.4 の表と同じ（`D=results/benchmark/epyc_s1_smt-off_gomp_qr-gomp-bestib_<時刻>`。期待：360 行、exit ≠ 0 が 0、trace が理屈と合わないのが 0、check.txt 135 個すべて ok、他のユーザーの CPU が 100% 超え 0、warn・wait 0、perftrace の script 45、perf の区間のずれ 0.01 以下）。加えて：

| # | 確かめること | 期待 |
|---|---|---|
| 10 | `awk -F, 'NR>1 {print $5, $6, $7}' $D/runs.csv \| sort -u` | 15 行で、`ib_bestib.txt` の表と同じ |

## 4. ユーザーに伝えること

- 3.1 の NG の有無、3.3 の実際の時間（run.log の `===== end`）、3.4 の表の結果
- 持ち帰るディレクトリ：`results/qr-gomp_check_*`（今回の分）と `results/benchmark/epyc_s1_smt-off_gomp_qr-gomp-bestib_<時刻>`。devbox-lab の `~/Download/epyc/` に置いてもらう
- そのあと、ベンチマークの取り直しの size 4096 に進んでよいかはユーザーが決める

## 5. REPORT.md

本番のディレクトリに `REPORT.md` を書く：手順ごとの結果、直したスクリプト（あれば commit とともに）、気になったこと。解釈はしない。
