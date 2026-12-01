#!/usr/bin/env python3
"""試走の結果から本番の見込み時間と、trace のオーバーヘッドを出す。標準ライブラリだけ。

使い方：python3 estimate.py --trial <試走の dir> --ovh <オーバーヘッドの dir> [--nb-main 5 --rounds-main 3 --hours-max 3]

見込み：試走（全種類、nb 2 個、1 回）の elapsed の合計 × (本番の nb の数 / 試走の nb の数) × 本番の回数 ＋ 準備 2 分。
  試走の nb は 32 と 192（両端）。nb 32 がいちばん長いので、本番の見込みはやや多めに出る。
オーバーヘッド：同じ点で stamp と trace を交互に流した Time の中央値の比（trace / stamp）。
  試走からは tracetls / tls と perftrace / perf の比も出す（1 回ずつなので参考）。
終了コード：見込みが --hours-max を超えたら 2、試走に失敗（exit ≠ 0・Time が空・trace が理屈と合わない）があれば 1。
"""
import argparse
import collections
import csv
import os
import statistics
import sys

ap = argparse.ArgumentParser()
ap.add_argument("--trial", required=True)
ap.add_argument("--ovh", required=True)
ap.add_argument("--nb-main", type=int, default=5)
ap.add_argument("--rounds-main", type=int, default=3)
ap.add_argument("--hours-max", type=float, default=3.0)
a = ap.parse_args()


def rows(d):
    return list(csv.DictReader(open(os.path.join(d, "runs.csv"))))


bad = []
tr = rows(a.trial)
for r in tr:
    if r["exit"] != "0" or not r["Time_sec"] or r["trace_ok"] == "0":
        bad.append(f"試走 {r['kind']} size {r['size']} nb {r['nb']}: exit={r['exit']} Time={r['Time_sec']} trace_ok={r['trace_ok']}")
nb_trial = len({r["nb"] for r in tr})
by_kind = collections.defaultdict(float)
for r in tr:
    by_kind[r["kind"]] += float(r["elapsed_sec"])
tot = sum(by_kind.values())
est = tot * a.nb_main / nb_trial * a.rounds_main + 120
print(f"## 試走 {a.trial}")
print(f"実行 {len(tr)} 回、elapsed の合計 {tot:.0f} 秒（nb {nb_trial} 個、1 回）")
for k, v in sorted(by_kind.items(), key=lambda x: -x[1]):
    print(f"  {k:10s} {v:7.1f} 秒")
print(f"本番の見込み = {tot:.0f} × {a.nb_main}/{nb_trial} × {a.rounds_main} ＋ 120 = {est:.0f} 秒 ＝ {est / 3600:.2f} 時間")

print(f"\n## trace のオーバーヘッド {a.ovh}（Time の中央値、trace / stamp）")
ov = rows(a.ovh)
g = collections.defaultdict(list)
for r in ov:
    if r["Time_sec"]:
        g[(int(r["size"]), int(r["nb"]), r["kind"])].append(float(r["Time_sec"]))
    if r["exit"] != "0" or r["trace_ok"] == "0":
        bad.append(f"オーバーヘッド {r['kind']} size {r['size']} nb {r['nb']} r{r['round']}: exit={r['exit']} trace_ok={r['trace_ok']}")
print(f"{'size':>5} {'nb':>4} {'n':>3} {'stamp':>9} {'trace':>9} {'ratio':>7}")
for (s, nb) in sorted({(k[0], k[1]) for k in g}):
    a0, a1 = g.get((s, nb, "stamp"), []), g.get((s, nb, "trace"), [])
    if a0 and a1:
        m0, m1 = statistics.median(a0), statistics.median(a1)
        print(f"{s:5d} {nb:4d} {min(len(a0), len(a1)):3d} {m0:9.4f} {m1:9.4f} {m1 / m0:7.3f}")

print("\n## 試走の比（1 回ずつ。参考）")
t = {(int(r["size"]), int(r["nb"]), r["kind"]): float(r["Time_sec"]) for r in tr if r["Time_sec"]}
for num, den in (("trace", "stamp"), ("tracetls", "tls"), ("perftrace", "perf"), ("perf", "stamp")):
    xs = [f"{s}/{nb}:{t[(s, nb, num)] / t[(s, nb, den)]:.3f}" for (s, nb) in sorted({(k[0], k[1]) for k in t})
          if (s, nb, num) in t and (s, nb, den) in t]
    if xs:
        print(f"  {num}/{den}: " + " ".join(xs))

for b in bad:
    print(f"[NG] {b}")
if est / 3600 > a.hours_max:
    print(f"[止める] 見込み {est / 3600:.2f} 時間が {a.hours_max} 時間を超える。本番は流さずユーザーに伝える")
    sys.exit(2)
if bad:
    print("[止める] 試走に失敗がある。ユーザーに伝える")
    sys.exit(1)
print(f"[ok] 見込み {est / 3600:.2f} 時間（{a.hours_max} 時間以下）")
