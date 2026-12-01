#!/usr/bin/env python3
"""trace（trshim）から「各時刻に動いているタスクの本数」を出し、本数の多い区間と少ない区間で
カーネルの1回の時間と perf の区分を集計する（解析の下ごしらえ）。標準ライブラリだけ。

本数 c(t)：計時区間（stamp 0〜1）の中で、depth 0 のタスク（入れ子の dtsmqr は数えない）が動いている数。
区分（class）：hi（c ≥ --hi、既定 P×7/8 ＝ p 32 で 28）、lo（c ≤ --lo、既定 4）、mid（その間）
  * タスク：そのタスクが動いていた間の c(t) の時間平均で分ける（自分も 1 本に入る）
  * perf の試料：試料の時刻の c(t) で分ける。試料のスレッドがそのときタスクの中にいたか（どのカーネルか）も見る

使い方：
  1つ：python3 analyze_trace.py --trace <dir>/trace/perftrace_p32_s4096_nb32_r1 --perf <dir>/perf/perftrace_p32_s4096_nb32_r1.script.gz --threads 32 --out <prefix>
  まとめて：python3 analyze_trace.py --dir results/benchmark/epyc_s1_smt-off_gomp_qr-gomp_<時刻>
    （trace/*.json をすべて読み、perftrace は perf/<tag>.script.gz と組にする。<dir>/analysis/ に書く）
出力（1行目に tag 等の列。--dir のときは全部を縦に連結）：
  <out>_conc.csv       c ごとの時間 [ms] と割合（区間の中）
  <out>_kern_conc.csv  kernel × class：回数・平均・中央値 [us]
  <out>_perf_conc.csv  class × perf の区分 × タスクの中か（カーネル名 か between）：試料数（perf があるとき）
"""
import argparse
import bisect
import collections
import csv
import glob
import gzip
import os
import re
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from check_trace import KERNELS, load  # noqa: E402

# reduce_perf.py と同じ（perf script -F comm,tid,time,ip,sym,symoff,dso）
SMP = re.compile(r"^\s*(.+?)\s+(?:\d+/)?(\d+)\s+(\d+\.\d+):\s+([0-9a-fA-F]+)\s+(.*?)\s+\((.*)\)\s*$")


def categorize(sym, dso):
    base = os.path.basename(dso)
    if dso.startswith("[kernel") or dso == "[unknown]":
        return "kernel"
    if base.startswith(("obshim", "trshim")):
        return "shim"
    if base.startswith("libiomp5") or base.startswith("libgomp"):
        if re.search(r"task|steal|execute|alloc|queue|deque|dep_|hash|bootstrap|taskdata", sym, re.I):
            return "omp_task"
        if re.search(r"wait|yield|spin|barrier|sleep|suspend|pause|monitor|relax|flag|futex|do_spin", sym, re.I):
            return "omp_wait"
        return "omp_other"
    if base.startswith("libopenblas") or base.startswith("libmkl") or ("blas" in base and "plasma" not in base):
        if re.match(r"blas_memory_(alloc|free)", sym):
            return "blas_alloc"
        return "blas_compute"
    if base.startswith("libplasma_core_blas"):
        return "core_blas"
    if base.startswith("libplasma"):
        return "plasma"
    if re.search(r"^libc\.|^libc-|libpthread|ld-linux|ld\.so", base):
        return "libc"
    return "other_user"


class Conc:
    """区分的に一定の c(t)。T[i] から T[i+1] の間は C[i]。I[i] = ∫_{T[0]}^{T[i]} c dt"""

    def __init__(self, tasks):
        ev = collections.Counter()
        for t0, t1 in tasks:
            ev[t0] += 1
            ev[t1] -= 1
        self.T, self.C, self.I = [], [], []
        c = acc = 0
        prev = None
        for t in sorted(ev):
            if prev is not None:
                acc += c * (t - prev)
            c += ev[t]
            self.T.append(t)
            self.C.append(c)
            self.I.append(acc)
            prev = t

    def at(self, t):
        i = bisect.bisect_right(self.T, t) - 1
        return self.C[i] if i >= 0 else 0

    def integral(self, t):
        i = bisect.bisect_right(self.T, t) - 1
        if i < 0:
            return 0
        return self.I[i] + self.C[i] * (t - self.T[i])

    def mean(self, t0, t1):
        return (self.integral(t1) - self.integral(t0)) / (t1 - t0) if t1 > t0 else self.at(t0)

    def hist(self, w0, w1):
        h = collections.Counter()
        for i in range(len(self.T)):
            a = max(self.T[i], w0)
            b = min(self.T[i + 1] if i + 1 < len(self.T) else w1, w1)
            if b > a:
                h[self.C[i]] += b - a
        first = self.T[0] if self.T else w1
        if first > w0:
            h[0] += min(first, w1) - w0
        return h


def klass(c, hi, lo):
    return "hi" if c >= hi else "lo" if c <= lo else "mid"


def analyze(prefix, perf, threads, hi, lo, tag):
    meta, recs = load(prefix)
    st = meta["stamps"]
    w0, w1 = st[0]["mono_ns"], st[1]["mono_ns"]
    tasks = [r for r in recs if r[9] == 0 and w0 <= r[0] <= w1]
    conc = Conc([(r[0], r[1]) for r in tasks])

    h = conc.hist(w0, w1)
    rows_c = [[tag, c, f"{v * 1e-6:.4f}", f"{v / (w1 - w0):.5f}"] for c, v in sorted(h.items())]

    d = collections.defaultdict(list)
    for r in tasks:
        d[(KERNELS[r[8] - 1], klass(conc.mean(r[0], r[1]), hi, lo))].append((r[1] - r[0]) * 1e-3)
    rows_k = []
    for k in KERNELS:
        for cl in ("hi", "mid", "lo"):
            v = d.get((k, cl))
            if v:
                rows_k.append([tag, k, cl, len(v), f"{statistics.fmean(v):.3f}", f"{statistics.median(v):.3f}"])

    rows_p = []
    if perf:
        tid2thr = {t["tid"]: t["thr"] for t in meta["threads"]}
        per = collections.defaultdict(list)       # thr -> [(t0, t1, kern)]
        for r in tasks:
            per[r[6]].append((r[0], r[1], r[8]))
        starts = {}
        for k in per:
            per[k].sort()
            starts[k] = [x[0] for x in per[k]]
        cnt = collections.Counter()
        op = gzip.open if perf.endswith(".gz") else open
        with op(perf, "rt", errors="replace") as f:
            for line in f:
                m = SMP.match(line)
                if not m:
                    continue
                t = round(float(m.group(3)) * 1e9)
                if not (w0 <= t <= w1):
                    continue
                tid = int(m.group(2))
                sym = m.group(5).strip().partition("+")[0]
                cat = categorize(sym, m.group(6))
                where = "between"
                thr = tid2thr.get(tid)
                if thr is None:
                    where = "no_task_thread"
                elif thr in per:
                    i = bisect.bisect_right(starts[thr], t) - 1
                    if i >= 0 and per[thr][i][1] >= t:
                        where = KERNELS[per[thr][i][2] - 1]
                cnt[(klass(conc.at(t), hi, lo), cat, where)] += 1
        rows_p = [[tag, cl, cat, wh, n] for (cl, cat, wh), n in sorted(cnt.items())]
    return rows_c, rows_k, rows_p


def write(path, head, rows, mode):
    new = mode == "w" or not os.path.exists(path)
    with open(path, mode, newline="") as f:
        w = csv.writer(f)
        if new:
            w.writerow(head)
        w.writerows(rows)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--trace")
    ap.add_argument("--perf")
    ap.add_argument("--dir")
    ap.add_argument("--threads", type=int, default=32)
    ap.add_argument("--hi", type=int)
    ap.add_argument("--lo", type=int, default=4)
    ap.add_argument("--out")
    a = ap.parse_args()

    jobs = []
    if a.dir:
        out = a.out or os.path.join(a.dir, "analysis", "trace")
        os.makedirs(os.path.dirname(out), exist_ok=True)
        for j in sorted(glob.glob(os.path.join(a.dir, "trace", "*.json"))):
            tag = os.path.basename(j)[:-5]
            pf = os.path.join(a.dir, "perf", tag + ".script.gz")
            jobs.append((j[:-5], pf if os.path.exists(pf) else None, tag))
    elif a.trace:
        out = a.out or a.trace
        jobs.append((a.trace, a.perf, os.path.basename(a.trace)))
    else:
        ap.error("--trace か --dir")

    heads = (["tag", "conc", "ms", "frac"], ["tag", "kernel", "class", "n", "mean_us", "median_us"],
             ["tag", "class", "cat", "where", "samples"])
    names = ("_conc.csv", "_kern_conc.csv", "_perf_conc.csv")
    for i, (pre, pf, tag) in enumerate(jobs):
        p = int(re.search(r"_p(\d+)_", tag).group(1)) if re.search(r"_p(\d+)_", tag) else a.threads
        h = a.hi if a.hi else max(1, p * 7 // 8)
        res = analyze(pre, pf, p, h, a.lo, tag)
        for name, head, rows in zip(names, heads, res):
            if rows or i == 0:
                write(out + name, head, rows, "w" if i == 0 else "a")
        print(f"[analyze_trace] {tag} hi>={h} lo<={a.lo} tasks={sum(int(r[3]) for r in res[1])}"
              f" perf={'yes' if pf else 'no'}")
    print(f"[analyze_trace] -> {out}{{{','.join(names)}}}")


if __name__ == "__main__":
    main()
