#!/usr/bin/env python3
"""2_verify.py — qr-pscan の結果の確かめ（解釈はしない）。2026-12-15

使い方：python3 $S/2_verify.py <結果のディレクトリ> [--expect 行数] [--ref qr-gomp の結果のディレクトリ]
  確かめること（[NG] が 1 つでもあれば最後に「NG あり」）：
    1. 行数（--expect）、終了コード 0、Time がある、他のユーザーの CPU ≤ 100%
    2. どの種類も：計時区間の中の並列領域がちょうど 3 つ（①②③）、0 < ③ ≤ Time、
       区間の各部分（確保・①・②・③・すき間・解放）の和と Time の差が Time の 1% か 0.05 ms 以内
       （12-15 に「③ が Time の 50% 以上」から変えた。不老・弐の p 192・size 1024 では ①② が Time の半分近くになりうるため）
    3. pass：区間の中の alloc の回数 > 0
    4. perf：perf の区間と Time のずれ（rel_err）の絶対値 ≤ 0.01
    5. trace：trace が理屈と合う（trace_ok = 1）
    6. clk：ack が 1、Time × 0.99 ≤ 数えた区間 ≤ Time ＋ 2 つの ack を待った時間 ＋ 0.5 ms、GHz 1.0〜4.5
       （qr-clock の 12-14 の直しと同じ）。meta.txt が CLKCTL=none（perf stat が --control を受け付けない機種）のときは、
       プロセス全体を数えているので ack と区間の長さは確かめず、数えた区間 ≥ Time だけを見る
  注意（NG にはしない）：clk の ack を待った時間が 10 ms を超えた回（数と最大 5 行）
  情報として出すもの（NG にはしない）：p × size × nb の Time・③・GHz・C0 の中央値（stamp・clk）、
    --ref を渡すと p = 32 の stamp の Time と qr-gomp の stamp の Time の比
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
warn = []
try:
    clk_noctl = "CLKCTL=none" in (D / "meta.txt").read_text(errors="replace")
except OSError:
    clk_noctl = False
if clk_noctl:
    print("# CLKCTL=none：clk はプロセス全体を数えている（区間だけではない）")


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
    tag = f"{r['kind']} p{r['threads']} s{r['size']} nb{r['nb']} r{r['round']}"
    t = fl(r["Time_sec"])
    if r["exit"] != "0":
        NG(f"{tag}: 終了コード {r['exit']}")
    if (fl(r["other_cpu_before"]) or 0) > 100:
        NG(f"{tag}: 他のユーザーの CPU {r['other_cpu_before']}%")
    if t is None:
        NG(f"{tag}: Time が無い")
        continue
    if r["n_reg"] != "3":
        NG(f"{tag}: 計時区間の中の並列領域が {r['n_reg']} 個（期待 3）")
    r3 = fl(r["r3_ms"])
    if r3 is None or not 0 < r3 * 1e-3 <= t:
        NG(f"{tag}: ③ = {r['r3_ms']} ms、Time = {t * 1e3:.3f} ms")
    parts = [fl(r[c]) for c in ("alloc_ms", "r1_ms", "r2_ms", "r3_ms", "gap_ms", "free_ms")]
    if None in parts or abs(sum(parts) - t * 1e3) > max(0.01 * t * 1e3, 0.05):
        NG(f"{tag}: 区間の各部分の和 {sum(x or 0 for x in parts):.3f} ms と Time {t * 1e3:.3f} ms が合わない")
    if r["kind"] == "pass" and (fl(r["n_alloc"]) or 0) <= 0:
        NG(f"{tag}: alloc の回数が 0")
    if r["kind"] == "perf":
        e = fl(r["perf_rel_err"])
        if e is None or abs(e) > 0.01:
            NG(f"{tag}: perf の区間と Time のずれ {r['perf_rel_err']}")
    if r["kind"] == "trace" and r["trace_ok"] != "1":
        NG(f"{tag}: trace が理屈と合わない（trace/{r['kind']}_p{r['threads']}_s{r['size']}_nb{r['nb']}_r{r['round']}.check.txt）")
    if r["kind"] == "clk" and clk_noctl:
        win = fl(r["win_sec"])
        if win is None or win < t * 0.99:
            NG(f"{tag}: 数えた区間 {r['win_sec']} s が Time {r['Time_sec']} s より短い")
        g = fl(r["ghz_mean"])
        if g is None or not 1.0 <= g <= 4.5:
            NG(f"{tag}: GHz = {r['ghz_mean']}")
    elif r["kind"] == "clk":
        if r["enable_acked"] != "1" or r["disable_acked"] != "1":
            NG(f"{tag}: ack が来ていない（enable {r['enable_acked']}、disable {r['disable_acked']}）")
        for k in ("enable_wait_us", "disable_wait_us"):
            if (fl(r[k]) or 0) > 10000:
                # 12-15：NG から注意に変えた。待ちは Time の外（EPYC の qr-clock・qr-pscan で 3 件、13〜15 ms）。
                # p の大きい機種では数える CPU が多く、ack が遅れやすい。区間の長さは下の確かめで見ている
                warn.append(f"{tag}: {k} = {r[k]} us（10 ms 超え）")
        win = fl(r["win_sec"])
        slack = ((fl(r["enable_wait_us"]) or 0) + (fl(r["disable_wait_us"]) or 0)) * 1e-6 + 0.5e-3
        if win is None or not (t * 0.99 <= win <= t + slack):
            NG(f"{tag}: 数えた区間 {r['win_sec']} s が Time {r['Time_sec']} s 〜 Time＋{slack * 1e3:.2f} ms の外")
        g = fl(r["ghz_mean"])
        if g is None or not 1.0 <= g <= 4.5:
            NG(f"{tag}: GHz = {r['ghz_mean']}")

ref = defaultdict(list)
if a.ref:
    try:
        for r in csv.DictReader(open(Path(a.ref) / "runs.csv")):
            if r["kind"] == "stamp" and fl(r["Time_sec"]):
                ref[(r["size"], r["nb"])].append(float(r["Time_sec"]))
    except OSError:
        print(f"[warn] --ref の runs.csv が読めない: {a.ref}")
g = defaultdict(list)
for r in rows:
    g[(int(r["threads"]), int(r["size"]), int(r["nb"]), r["kind"])].append(r)


def med(rs, c):
    v = [fl(r[c]) for r in rs if fl(r[c]) is not None]
    return st.median(v) if v else None


fmt = lambda x, f="{:.3f}": f.format(x) if x is not None else "-"
print("\n# 中央値（情報）: p size nb | stamp の Time[ms]・③[ms] | tls の Time[ms] | clk の GHz・C0 | p 32 の ref の stamp との Time の比")
for (p, s, nb) in sorted({k[:3] for k in g}):
    st_ = g.get((p, s, nb, "stamp"), [])
    tl = g.get((p, s, nb, "tls"), [])
    ck = g.get((p, s, nb, "clk"), [])
    t = med(st_, "Time_sec")
    rr = ref.get((str(s), str(nb))) if p == 32 else None
    ratio = f"{t / st.median(rr):.3f}" if (t and rr) else "-"
    print(f"{p:3d} {s:5d} {nb:3d} | {fmt(t and t * 1e3, '{:.2f}')} {fmt(med(st_, 'r3_ms'), '{:.2f}')} | "
          f"{fmt((med(tl, 'Time_sec') or 0) * 1e3 or None, '{:.2f}')} | {fmt(med(ck, 'ghz_mean'))} {fmt(med(ck, 'c0_mean'))} | {ratio}")
print()
if warn:
    print(f"[注意] clk の ack の待ちが 10 ms を超えた回：{len(warn)} 件（Time の外なので NG にしない）")
    for w in warn[:5]:
        print("  ", w)
print("[完了] NG なし" if ng == 0 else f"[完了] NG あり（{ng} 件）。止めてユーザーに伝える")
