#!/usr/bin/env python3
"""2_verify.py — qr-clock の結果の確かめ（解釈はしない）。2026-12-14

使い方：python3 $S/2_verify.py <結果のディレクトリ> [--expect 行数] [--ref qr-gomp の結果のディレクトリ]
  確かめること（[NG] が 1 つでもあれば最後に「NG あり」）：
    1. runs.csv の行数（--expect を渡したとき）、終了コードが 0、他のユーザーの CPU が 100% 以下
    2. clk・clktls：enable・disable の ack が 1、ack を待った時間 < 2 ms、
       perf が数えた区間の長さ ÷ Time が 0.97〜1.03（＝計時区間だけ数えた）、GHz が 1.0〜4.5 の間
    3. prof：試料が区間を覆っている（prof_cover = 1）、区間の中の試料が 1 つ以上、trace が理屈と合う（trace_ok = 1）
  情報として出すもの（NG にはしない）：
    種類 × size × nb の Time・GHz・C0 の中央値。--ref を渡すと、qr-gomp の stamp の Time の中央値との比
"""
import argparse
import csv
import statistics as st
from collections import defaultdict
from pathlib import Path

ap = argparse.ArgumentParser()
ap.add_argument("dir")
ap.add_argument("--expect", type=int, default=0)
ap.add_argument("--ref", default="")
a = ap.parse_args()
D = Path(a.dir)
rows = list(csv.DictReader(open(D / "runs.csv")))
ng = 0


def NG(msg):
    global ng
    ng += 1
    print("[NG]", msg)


def fl(x):
    try:
        return float(x)
    except (TypeError, ValueError):
        return None


print(f"# {D}  行数 {len(rows)}")
if a.expect and len(rows) != a.expect:
    NG(f"行数 {len(rows)}（期待 {a.expect}）")
for r in rows:
    tag = f"{r['kind']} s{r['size']} nb{r['nb']} r{r['round']}"
    if r["exit"] != "0":
        NG(f"{tag}: 終了コード {r['exit']}")
    if (fl(r["other_cpu_before"]) or 0) > 100:
        NG(f"{tag}: 他のユーザーの CPU {r['other_cpu_before']}%")
    if fl(r["Time_sec"]) is None:
        NG(f"{tag}: Time が無い")
    if r["kind"] in ("clk", "clktls"):
        if r["enable_acked"] != "1" or r["disable_acked"] != "1":
            NG(f"{tag}: ack が来ていない（enable {r['enable_acked']}、disable {r['disable_acked']}）")
        for k in ("enable_wait_us", "disable_wait_us"):
            if (fl(r[k]) or 0) > 2000:
                NG(f"{tag}: {k} = {r[k]} us（2 ms 超え）")
        wr = fl(r["win_ratio"])
        if wr is None or not 0.97 <= wr <= 1.03:
            NG(f"{tag}: 数えた区間 ÷ Time = {r['win_ratio']}（0.97〜1.03 の外）")
        g = fl(r["ghz_mean"])
        if g is None or not 1.0 <= g <= 4.5:
            NG(f"{tag}: GHz = {r['ghz_mean']}")
        if r["evset"] == "msr" and fl(r["c0_mean"]) is None:
            NG(f"{tag}: msr の組なのに C0 が無い")
    if r["kind"] == "prof":
        if r["prof_cover"] != "1":
            NG(f"{tag}: perf record の試料が計時区間を覆っていない")
        if (fl(r["prof_samples"]) or 0) <= 0:
            NG(f"{tag}: 区間の中の試料が 0")
        if r["trace_ok"] != "1":
            NG(f"{tag}: trace が理屈と合わない（trace/{r['kind']}_p{r['threads']}_s{r['size']}_nb{r['nb']}_r{r['round']}.check.txt）")

ref = {}
if a.ref:
    try:
        for r in csv.DictReader(open(Path(a.ref) / "runs.csv")):
            if r["kind"] == "stamp" and fl(r["Time_sec"]):
                ref.setdefault((r["size"], r["nb"]), []).append(float(r["Time_sec"]))
    except OSError:
        print(f"[warn] --ref の runs.csv が読めない: {a.ref}")
g = defaultdict(list)
for r in rows:
    g[(r["kind"], int(r["size"]), int(r["nb"]))].append(r)
print("\n# 中央値（情報）: kind size nb | Time[s] | GHz（平均・最小・最大）| C0 | ref の stamp との Time の比")
for (k, s, nb), rs in sorted(g.items()):
    def med(c):
        v = [fl(r[c]) for r in rs if fl(r[c]) is not None]
        return st.median(v) if v else None
    t = med("Time_sec")
    rr = ref.get((str(s), str(nb)))
    ratio = f"{t / st.median(rr):.3f}" if (t and rr) else "-"
    fmt = lambda x, f="{:.3f}": f.format(x) if x is not None else "-"
    print(f"{k:6s} {s:5d} {nb:3d} | {fmt(t, '{:.4f}')} | {fmt(med('ghz_mean'))} {fmt(med('ghz_min'))} {fmt(med('ghz_max'))} | "
          f"{fmt(med('c0_mean'))} | {ratio}")
print()
print("[完了] NG なし" if ng == 0 else f"[完了] NG あり（{ng} 件）。止めてユーザーに伝える")
