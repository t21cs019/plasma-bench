#!/usr/bin/env python3
"""check_rg.py — rgshim の出力（JSON Lines）を確かめる。標準ライブラリだけ。

  one      --jsonl F --warm none|thr|thrmalloc --p P [--repeat 1] [--time T]
           1 プロセスの jsonl を確かめる。ok なら終了コード 0、だめなら 1。1 行で結果を出す。
           期待：meta の found_parallel・found_wtime が 1、stamp が 2×repeat 個、
                 warm の並列領域が none で 0・thr／thrmalloc で 1、
                 計時の区間 k（stamp 2k と 2k+1 の間）の並列領域が 3 つずつ（①スレッドの生成 ②最初の malloc ③分解）、
                 最初の並列領域（warm があれば warm、無ければ①）の nthr が P。
                 → 区間の終わりまでの並列領域の数は none で 3、thr／thrmalloc で 4（指示書の期待）。
                 （--test=y なので、区間の後にも検算の並列領域が 7 つほどある。それは数えない）
  estimate --dir D --rounds 30 --max-min 30
           試走（1 巡）の loop_sec.txt から本番の見込み（× 巡の数 ＋ 2 分）を出す。
           終了コード：見込みが --max-min 分を超えたら 2、試走に失敗があれば 1。
  after    --dir D
           終わったあとの確認（TASK.md 3.4 の表）。expect.txt の行数・jsonl の数と突き合わせる。
"""
import argparse
import collections
import csv
import glob
import json
import os
import statistics
import sys


def load(path):
    meta, stamps, regs = None, [], []
    with open(path) as f:
        for line in f:
            d = json.loads(line)
            t = d.get("type")
            if t == "meta":
                meta = d
            elif t == "stamp":
                stamps.append(d)
            elif t == "region":
                regs.append(d)
    return meta, stamps, regs


def check_one(path, warm, p, repeat=1, time=None):
    """(ok, 説明, 区間の時間のリスト[秒]) を返す"""
    if not os.path.exists(path):
        return False, "jsonl が無い", []
    try:
        meta, stamps, regs = load(path)
    except (OSError, ValueError) as e:
        return False, f"読めない（{e}）", []
    ng = []
    if not meta:
        return False, "meta が無い", []
    if meta.get("found_parallel") != 1 or meta.get("found_wtime") != 1:
        ng.append(f"found_parallel={meta.get('found_parallel')} found_wtime={meta.get('found_wtime')}")
    if meta.get("warm") != warm:
        ng.append(f"warm={meta.get('warm')}（期待 {warm}）")
    if len(stamps) != 2 * repeat:
        ng.append(f"stamp {len(stamps)} 個（期待 {2 * repeat}）")
    nwarm = sum(1 for r in regs if r["warm"] == 1)
    if nwarm != (0 if warm == "none" else 1):
        ng.append(f"warm の領域 {nwarm} 個")
    per = []
    for k in range(repeat):
        per.append(sum(1 for r in regs if r["warm"] == 0 and r["after_stamps"] == 2 * k + 1))
    if any(n != 3 for n in per):
        ng.append(f"区間ごとの領域 {per}（期待 3 ずつ）")
    n_upto_end = sum(1 for r in regs if r["after_stamps"] <= 1)
    first = next((r for r in regs if r["warm"] == 1), None) or next((r for r in regs if r["after_stamps"] == 1), None)
    nthr = first["nthr"] if first else -1
    if nthr != p:
        ng.append(f"最初の領域の nthr={nthr}（期待 {p}）")
    dts = [stamps[2 * k + 1]["wtime"] - stamps[2 * k]["wtime"] for k in range(len(stamps) // 2)]
    msg = f"region {n_upto_end}（区間の終わりまで）・区間ごと {per}・nthr {nthr}・stamp {len(stamps)}"
    if dts:
        msg += f"・Time(stamp) {dts[0]:.4f}"
        if time:
            rel = (dts[0] - time) / time
            msg += f"（plasmatest {time:.4f}、差 {rel * 100:+.2f}%）"
    if ng:
        return False, msg + " / NG: " + "; ".join(ng), dts
    return True, msg, dts


def rows(d):
    with open(os.path.join(d, "runs.csv")) as f:
        return list(csv.DictReader(f))


def cmd_one(a):
    ok, msg, _ = check_one(a.jsonl, a.warm, a.p, a.repeat, a.time)
    print(("[rg] ok " if ok else "[rg] NG ") + msg)
    sys.exit(0 if ok else 1)


def bad_rows(rs):
    out = []
    for r in rs:
        if r["exit"] != "0" or not r["Time_sec"] or r["rg_ok"] == "0":
            out.append(f"r{r['round']} {r['kind']} p{r['p']} size {r['size']}: exit={r['exit']} Time={r['Time_sec']} rg_ok={r['rg_ok']}")
    return out


def cmd_estimate(a):
    rs = rows(a.dir)
    loop = float(open(os.path.join(a.dir, "loop_sec.txt")).read().split()[0])
    est = loop * a.rounds + 120
    print(f"## 試走 {a.dir}")
    print(f"プロセス {len(rs)} 個、1 巡 {loop:.0f} 秒（elapsed の合計 {sum(float(r['elapsed_sec']) for r in rs):.0f} 秒）")
    by = collections.defaultdict(float)
    for r in rs:
        by[f"size {r['size']}"] += float(r["elapsed_sec"])
    for k, v in sorted(by.items()):
        print(f"  {k:10s} {v:7.1f} 秒")
    print(f"本番の見込み = {loop:.0f} × {a.rounds} ＋ 120 = {est:.0f} 秒 ＝ {est / 60:.1f} 分")
    bad = bad_rows(rs)
    for b in bad:
        print(f"[NG] {b}")
    if est / 60 > a.max_min:
        print(f"[止める] 見込み {est / 60:.1f} 分が {a.max_min:.0f} 分を超える。本番は流さずユーザーに伝える")
        sys.exit(2)
    if bad:
        print("[止める] 試走に失敗がある。ユーザーに伝える")
        sys.exit(1)
    print(f"[ok] 見込み {est / 60:.1f} 分（{a.max_min:.0f} 分以下）")


def cmd_after(a):
    d = a.dir
    rs = rows(d)
    exp = dict(line.strip().split("=", 1) for line in open(os.path.join(d, "expect.txt")) if "=" in line)
    n_rows, n_jsonl = int(exp["rows"]), int(exp["jsonl"])
    p_big, size = exp["p_big"], exp["size"]
    res = []
    res.append(("runs.csv の行数", len(rs), n_rows, len(rs) == n_rows))
    nb = len([r for r in rs if r["exit"] != "0" or not r["Time_sec"]])
    res.append(("exit ≠ 0 か Time が空", nb, 0, nb == 0))
    ng = len([r for r in rs if r["rg_ok"] == "0"])
    res.append(("rg_ok = 0（region の数・nthr などが期待と違う）", ng, 0, ng == 0))
    nj = len(glob.glob(os.path.join(d, "rg", "*.jsonl")))
    res.append(("rg/*.jsonl の数", nj, n_jsonl, nj == n_jsonl))
    # rgshim の Time（stamp の差）と plasmatest の Time
    rels = []
    for r in rs:
        if r["kind"] == "noshim" or not r["Time_sec"]:
            continue
        try:
            _, stamps, _ = load(os.path.join(d, "rg", r["tag"] + ".jsonl"))
        except (OSError, ValueError):
            continue
        ts = [float(r["Time_sec"])] + ([float(r["time2_sec"])] if r.get("time2_sec") else [])
        for k, t in enumerate(ts):
            if len(stamps) >= 2 * k + 2 and t > 0:
                rels.append(((stamps[2 * k + 1]["wtime"] - stamps[2 * k]["wtime"]) - t) / t)
    nover = len([x for x in rels if abs(x) > 0.01])
    mx = max((abs(x) for x in rels), default=float("nan"))
    res.append((f"Time(stamp) と plasmatest の Time の差が 1% を超える（{len(rels)} 区間、最大 {mx * 100:.2f}%）", nover, 0, nover == 0))
    no = len([r for r in rs if r["other_cpu_before"] and float(r["other_cpu_before"]) > 100])
    res.append(("流す前の他のユーザーの CPU > 100%", no, 0, no == 0))
    nw = 0
    if os.path.exists(os.path.join(d, "run.log")):
        nw = sum(1 for line in open(os.path.join(d, "run.log")) if "[warn]" in line or "[wait]" in line)
    res.append(("run.log の [warn]・[wait]", nw, 0, nw == 0))
    print(f"## 終わったあとの確認 {d}")
    print("| # | 確かめること | 値 | 期待 | |")
    print("|---|---|---|---|---|")
    for i, (k, v, e, ok) in enumerate(res, 1):
        print(f"| {i} | {k} | {v} | {e} | {'ok' if ok else 'NG'} |")

    def med(kind):
        xs = [float(r["Time_sec"]) for r in rs if r["kind"] == kind and r["p"] == p_big and r["size"] == size and r["Time_sec"]]
        return (statistics.median(xs), len(xs)) if xs else (None, 0)

    (m0, n0), (m1, n1) = med("none-def"), med("noshim")
    if m0 and m1:
        print(f"\nnoshim / none-def（p {p_big}、size {size}）の Time の中央値: {m1:.4f} / {m0:.4f} = {m1 / m0:.3f}（n = {n1}, {n0}）")
    else:
        print(f"\nnoshim / none-def（p {p_big}、size {size}）: 行が無い")
    if any(not ok for *_, ok in res):
        print("[確認] NG がある。行をユーザーに伝える")
        sys.exit(1)
    print("[確認] すべて期待どおり")


ap = argparse.ArgumentParser()
sp = ap.add_subparsers(dest="cmd", required=True)
o = sp.add_parser("one")
o.add_argument("--jsonl", required=True)
o.add_argument("--warm", required=True, choices=["none", "thr", "thrmalloc"])
o.add_argument("--p", type=int, required=True)
o.add_argument("--repeat", type=int, default=1)
o.add_argument("--time", type=float)
o.set_defaults(f=cmd_one)
e = sp.add_parser("estimate")
e.add_argument("--dir", required=True)
e.add_argument("--rounds", type=int, default=30)
e.add_argument("--max-min", type=float, default=30)
e.set_defaults(f=cmd_estimate)
f = sp.add_parser("after")
f.add_argument("--dir", required=True)
f.set_defaults(f=cmd_after)
a = ap.parse_args()
a.f(a)
