#!/usr/bin/env python3
"""reduce_clk.py — 1 実行の結果から、runs.csv に足す列を出す（qr-clock、2026-12-14）

  clk・clktls：perf stat -x, -A -C 0-31 -D -1 --control（計時区間だけ数えた CPU ごとの値）から
      msr の組（cycles,msr/aperf/,msr/mperf/,msr/tsc/）：
          区間の長さ   win  = tsc ÷ tsc_hz（CPU ごと、その平均）
          実効クロック ghz  = aperf ÷ mperf × tsc_hz（C0 にいた間の平均。AMD の MPERF は TSC と同じ速さで進む）
          C0 の割合    c0   = mperf ÷ tsc
      basic の組（cycles,cpu-clock。msr が使えないとき）：
          win = cpu-clock、ghz = cycles ÷ cpu-clock（止まっていた時間も分母に入る）、c0 は空
  prof：perf script（cpu,time,period）の行のうち、計時区間に入る試料の数と、区間を覆っているか
  どの種類でも obshim の meta（perfctl の ack・待った時間）を出す

出力（標準出力に 1 行、カンマ区切り。1_run.sh がそのまま runs.csv に足す）：
  enable_acked,disable_acked,enable_wait_us,disable_wait_us,ghz_mean,ghz_min,ghz_max,c0_mean,win_sec,win_ratio,prof_samples,prof_cover
--percpu を渡すと、CPU ごとの値（cpu,ghz,c0,win_sec,cycles,aperf,mperf,tsc）をそこに書く
"""
import argparse
import gzip
import json
import statistics as st

ap = argparse.ArgumentParser()
ap.add_argument("--shim", required=True)
ap.add_argument("--time", type=float, default=0.0)
ap.add_argument("--perf", default="")        # clk・clktls の perf stat の出力
ap.add_argument("--script", default="")      # prof の perf script の出力（.gz）
ap.add_argument("--percpu", default="")
a = ap.parse_args()

meta, stamps = {}, []
try:
    for line in open(a.shim):
        r = json.loads(line)
        if r.get("type") == "meta":
            meta = r
        elif r.get("type") == "stamp":
            stamps.append(r)
except (OSError, ValueError):
    pass
tsc_hz = float(meta.get("tsc_hz") or 0)


def f(x, fmt="{:.4f}"):
    return "" if x is None else fmt.format(x)


out = dict(enable_acked=meta.get("enable_acked", ""), disable_acked=meta.get("disable_acked", ""),
           enable_wait_us=f(meta.get("enable_wait_ns", 0) * 1e-3, "{:.1f}") if meta.get("perfctl") else "",
           disable_wait_us=f(meta.get("disable_wait_ns", 0) * 1e-3, "{:.1f}") if meta.get("perfctl") else "",
           ghz_mean="", ghz_min="", ghz_max="", c0_mean="", win_sec="", win_ratio="", prof_samples="", prof_cover="")

if a.perf:
    cpu = {}
    try:
        for line in open(a.perf):
            p = line.strip().split(",")
            if len(p) < 4 or not p[0].startswith("CPU"):
                continue
            try:
                v = float(p[1])
            except ValueError:
                continue
            cpu.setdefault(p[0], {})[p[3].split(":")[0]] = v
    except OSError:
        cpu = {}
    rows = []
    for c, d in sorted(cpu.items(), key=lambda kv: int(kv[0][3:])):
        if all(k in d for k in ("msr/aperf/", "msr/mperf/", "msr/tsc/")) and tsc_hz and d["msr/tsc/"] and d["msr/mperf/"]:
            win = d["msr/tsc/"] / tsc_hz
            rows.append(dict(cpu=c, ghz=d["msr/aperf/"] / d["msr/mperf/"] * tsc_hz * 1e-9, c0=d["msr/mperf/"] / d["msr/tsc/"],
                             win_sec=win, cycles=d.get("cycles"), aperf=d["msr/aperf/"], mperf=d["msr/mperf/"], tsc=d["msr/tsc/"]))
        elif "cycles" in d and d.get("cpu-clock"):
            win = d["cpu-clock"] * 1e-3
            rows.append(dict(cpu=c, ghz=d["cycles"] / (win * 1e9), c0=None, win_sec=win, cycles=d["cycles"],
                             aperf=None, mperf=None, tsc=None))
    if rows:
        g = [r["ghz"] for r in rows]
        out.update(ghz_mean=f(st.fmean(g)), ghz_min=f(min(g)), ghz_max=f(max(g)),
                   win_sec=f(st.fmean(r["win_sec"] for r in rows), "{:.6f}"))
        c0 = [r["c0"] for r in rows if r["c0"] is not None]
        if c0:
            out["c0_mean"] = f(st.fmean(c0))
        if a.time > 0:
            out["win_ratio"] = f(st.fmean(r["win_sec"] for r in rows) / a.time)
        if a.percpu:
            with open(a.percpu, "w") as w:
                keys = ["cpu", "ghz", "c0", "win_sec", "cycles", "aperf", "mperf", "tsc"]
                w.write(",".join(keys) + "\n")
                for r in rows:
                    w.write(",".join("" if r[k] is None else str(r[k]) for k in keys) + "\n")

if a.script and len(stamps) >= 2:
    w0, w1 = stamps[0]["mono_ns"], stamps[1]["mono_ns"]
    n, tmin, tmax = 0, None, None
    try:
        with gzip.open(a.script, "rt", errors="replace") as fh:
            for line in fh:
                # 形：  [003] 111760.957076410:    2800000 cycles:
                p = line.split()
                if len(p) < 3 or not p[0].startswith("["):
                    continue
                try:
                    t = round(float(p[1].rstrip(":")) * 1e9)
                except ValueError:
                    continue
                tmin = t if tmin is None else min(tmin, t)
                tmax = t if tmax is None else max(tmax, t)
                if w0 <= t <= w1:
                    n += 1
    except OSError:
        pass
    out["prof_samples"] = n
    out["prof_cover"] = int(tmin is not None and tmin <= w0 and tmax >= w1)

print(",".join(str(out[k]) for k in ["enable_acked", "disable_acked", "enable_wait_us", "disable_wait_us", "ghz_mean",
                                     "ghz_min", "ghz_max", "c0_mean", "win_sec", "win_ratio", "prof_samples", "prof_cover"]))
