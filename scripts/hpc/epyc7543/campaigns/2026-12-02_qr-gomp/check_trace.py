#!/usr/bin/env python3
"""trshim の出力（<prefix>.json・<prefix>.bin）を確かめ、カーネルごとの1回の時間をまとめる。標準ライブラリだけ。

確かめること：
  * 4つのカーネルの本物が見つかったか（dlsym）、記録の取りこぼし（dropped）が 0 か
  * 呼ばれた回数（depth 0）が理屈と合うか。正方行列 size、タイル nb、ib のとき、N = ceil(size/nb)：
      dgeqrt N、dtsqrt N(N-1)/2、dormqr N(N-1)/2、dtsmqr (N-1)N(2N-1)/6
      （一般に K = min(MT, NT) として Σ_{k<K} 1、(MT-1-k)、(NT-1-k)、(MT-1-k)(NT-1-k)）
    入れ子（dtsqrt の中の dtsmqr）は dtsqrt の数 × (ceil(nb/ib) - 1)
  * 計時区間（stamp 0〜1）の長さが plasmatest の Time と合うか、全部のタスクが区間の中で始まったか
出力（--out を付けたとき）：<out>_kern.csv（カーネルごと：回数・平均・中央値・最小・最大 [us]、depth 0、区間の中）
終了コード：合わなければ 1。

使い方：python3 check_trace.py --prefix <TRSHIM_OUT> --size 1024 --nb 96 --ib 24 [--time 0.0224] [--out <prefix>]
"""
import argparse
import csv
import gzip
import json
import os
import math
import struct
import sys

KERNELS = ["dgeqrt", "dtsqrt", "dormqr", "dtsmqr"]
REC = struct.Struct("<QQHHHHHHBB2x")   # t0, t1, m, n, k, aux, thr, cpu, kern, depth


def load(prefix):
    """(meta, records)。records は (t0, t1, m, n, k, aux, thr, cpu, kern, depth) のリスト。kern は 1..4"""
    meta = json.load(open(prefix + ".json"))
    path = prefix + ".bin"
    opener = open
    if not os.path.exists(path) and os.path.exists(path + ".gz"):
        path, opener = path + ".gz", gzip.open
    with opener(path, "rb") as f:
        hdr = f.read(64)
        if hdr[:8] != b"TRSHIM01":
            raise SystemExit(f"[check_trace] 見出しが違う: {prefix}.bin")
        rs, nrec, _mono0 = struct.unpack_from("<QQQ", hdr, 8)
        if rs != REC.size:
            raise SystemExit(f"[check_trace] レコードの大きさ {rs} != {REC.size}")
        data = f.read()
    recs = list(REC.iter_unpack(data))
    if len(recs) != nrec:
        raise SystemExit(f"[check_trace] 件数 {len(recs)} != 見出し {nrec}")
    return meta, recs


def expected(size, nb, ib):
    mt = nt = math.ceil(size / nb)
    K = min(mt, nt)
    e = dict(dgeqrt=K,
             dtsqrt=sum(mt - 1 - k for k in range(K)),
             dormqr=sum(nt - 1 - k for k in range(K)),
             dtsmqr=sum((mt - 1 - k) * (nt - 1 - k) for k in range(K)))
    e["nested"] = e["dtsqrt"] * (math.ceil(nb / ib) - 1)
    return e


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--prefix", required=True)
    ap.add_argument("--size", type=int, required=True)
    ap.add_argument("--nb", type=int, required=True)
    ap.add_argument("--ib", type=int, required=True)
    ap.add_argument("--time", type=float, default=0.0, help="plasmatest の Time [s]")
    ap.add_argument("--out")
    a = ap.parse_args()

    meta, recs = load(a.prefix)
    e = expected(a.size, a.nb, a.ib)
    bad = []
    if not all(meta["found"].values()):
        bad.append(f"見つからない本物: {meta['found']}")
    if meta["dropped"]:
        bad.append(f"取りこぼし {meta['dropped']}（TRSHIM_MAXREC を増やす）")
    ks = meta["kernels"]
    for k in KERNELS:
        if ks[k]["n"] != e[k]:
            bad.append(f"{k} {ks[k]['n']} != 理屈 {e[k]}")
    if ks["dtsmqr"]["n_nested"] != e["nested"]:
        bad.append(f"dtsmqr 入れ子 {ks['dtsmqr']['n_nested']} != 理屈 {e['nested']}")
    st = meta["stamps"]
    win = None
    if len(st) >= 2:
        s0, s1 = st[0]["mono_ns"], st[1]["mono_ns"]
        win = (s1 - s0) * 1e-9
        for k in KERNELS:
            if ks[k]["n_in_window"] != ks[k]["n"]:
                bad.append(f"{k} 区間の外で始まったものがある（中 {ks[k]['n_in_window']} / {ks[k]['n']}）")
        if a.time > 0 and abs(win - a.time) > max(0.01 * a.time, 1e-4):   # Time は小数 4 桁で出る
            bad.append(f"区間 {win:.6f}s と Time {a.time}s が 1%（かつ 0.1 ms）より違う")
    else:
        bad.append("stamp が 2 個未満")
        s0, s1 = 0, 1 << 63

    # 記録そのものの数（depth 0）も、json の数と合うか
    cnt = {k: 0 for k in KERNELS}
    durs = {k: [] for k in KERNELS}
    for r in recs:
        if r[9] == 0:
            k = KERNELS[r[8] - 1]
            cnt[k] += 1
            if s0 <= r[0] <= s1:
                durs[k].append((r[1] - r[0]) * 1e-3)
    for k in KERNELS:
        if cnt[k] != ks[k]["n"]:
            bad.append(f"{k} の記録 {cnt[k]} != 数 {ks[k]['n']}")

    if a.out:
        with open(a.out + "_kern.csv", "w", newline="") as f:
            w = csv.writer(f)
            w.writerow(["kernel", "n", "mean_us", "median_us", "min_us", "max_us", "sum_ms"])
            for k in KERNELS:
                d = sorted(durs[k])
                if d:
                    w.writerow([k, len(d), f"{sum(d) / len(d):.3f}", f"{d[len(d) // 2]:.3f}", f"{d[0]:.3f}",
                                f"{d[-1]:.3f}", f"{sum(d) * 1e-3:.3f}"])
    cs = " ".join(f"{k[1:]}={ks[k]['n']}/{e[k]}" for k in KERNELS)
    wt = f"{win:.4f}s" if win is not None else "-"
    print(f"[check_trace] {'ok' if not bad else 'NG'}  {cs} nested={ks['dtsmqr']['n_nested']}/{e['nested']}"
          f"  window={wt} Time={a.time}  rec={meta['nrec']} threads={meta['threads_seen']}")
    for b in bad:
        print(f"[check_trace]   {b}")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
