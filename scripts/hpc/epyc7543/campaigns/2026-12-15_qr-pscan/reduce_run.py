#!/usr/bin/env python3
"""reduce_run.py — 1 実行の結果から、runs.csv に足す列を出す（qr-pscan、2026-12-15。qr-clock の reduce_clk.py の写しに足した）

  12-15 に足したもの（どの種類でも）：
    obshim の region（GOMP_parallel の入り・出）のうち、計時区間の中のもの（after_stamps = 1）を順に ①②③ として
      n_reg（区間の中の並列領域の数。plasma_dgeqrf では 3）、alloc_ms（計時の始め〜①の入り）、r1_ms・r2_ms・r3_ms（各領域の長さ）、
      gap_ms（①の出〜②の入り と ②の出〜③の入り の和）、free_ms（③の出〜計時の終わり）
    pass のときは、区間の中（phase 1）の blas_memory_alloc の回数 n_alloc と 1 回あたりのサイクル cyc_per_alloc
    perf のときは、reduce_perf.py の <prefix>_window.json の rel_err（perf の区間と Time のずれ）→ perf_rel_err


  clk・clktls：perf stat -x, -A -C 0-31 -D -1 --control（計時区間だけ数えた CPU ごとの値）から
      msr の組（cycles,msr/aperf/,msr/mperf/,msr/tsc/）：
          区間の長さ   win  = tsc ÷ tsc_hz（CPU ごと、その平均）
          実効クロック ghz  = aperf ÷ mperf × tsc_hz（C0 にいた間の平均。AMD の MPERF は TSC と同じ速さで進む）
          C0 の割合    c0   = mperf ÷ tsc
      basic の組（cycles,cpu-clock。msr が使えないとき）：
          win = cpu-clock、ghz = cycles ÷ cpu-clock（止まっていた時間も分母に入る）、c0 は空
  prof：perf script（cpu,time,period）の行のうち、計時区間に入る試料の数と、区間を覆っているか
  どの種類でも obshim の meta（perfctl の ack・待った時間）を出す

出力（標準出力に 1 行、カンマ区切り。1_run.sh がそのまま runs.csv に足す）：列の名前は --cols で出る（COLS）
--percpu を渡すと、CPU ごとの値（cpu,ghz,c0,win_sec,cycles,aperf,mperf,tsc）をそこに書く
"""
import argparse
import gzip
import json
import statistics as st

ap = argparse.ArgumentParser()
ap.add_argument("--shim", default="")
ap.add_argument("--cols", action="store_true")
ap.add_argument("--time", type=float, default=0.0)
ap.add_argument("--perf", default="")        # clk・clktls の perf stat の出力
ap.add_argument("--script", default="")      # prof の perf script の出力（.gz）
ap.add_argument("--percpu", default="")
ap.add_argument("--window", default="")   # perf の reduce_perf.py の _window.json
a = ap.parse_args()

meta, stamps, regs, phase1 = {}, [], [], {}
try:
    for line in open(a.shim):
        r = json.loads(line)
        if r.get("type") == "meta":
            meta = r
        elif r.get("type") == "stamp":
            stamps.append(r)
        elif r.get("type") == "region":
            regs.append(r)
        elif r.get("type") == "phase" and r.get("phase") == 1:
            phase1 = r
except (OSError, ValueError):
    pass
tsc_hz = float(meta.get("tsc_hz") or 0)


COLS = ["enable_acked", "disable_acked", "enable_wait_us", "disable_wait_us", "ghz_mean", "ghz_min", "ghz_max", "c0_mean",
        "win_sec", "win_ratio", "prof_samples", "prof_cover", "n_reg", "alloc_ms", "r1_ms", "r2_ms", "r3_ms", "gap_ms", "free_ms",
        "n_alloc", "cyc_per_alloc", "perf_rel_err"]
if a.cols:
    print(",".join(COLS)); raise SystemExit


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

out.update(n_reg="", alloc_ms="", r1_ms="", r2_ms="", r3_ms="", gap_ms="", free_ms="", n_alloc="", cyc_per_alloc="", perf_rel_err="")
if len(stamps) >= 2:
    w0, w1 = stamps[0]["mono_ns"], stamps[1]["mono_ns"]
    rin = sorted((r for r in regs if r.get("after_stamps") == 1), key=lambda r: r["enter_ns"])
    out["n_reg"] = len(rin)
    if len(rin) >= 3:
        r1, r2, r3 = rin[0], rin[1], rin[-1]
        ms = lambda x: f"{x * 1e-6:.4f}"
        out.update(alloc_ms=ms(r1["enter_ns"] - w0), r1_ms=ms(r1["exit_ns"] - r1["enter_ns"]), r2_ms=ms(r2["exit_ns"] - r2["enter_ns"]),
                   r3_ms=ms(r3["exit_ns"] - r3["enter_ns"]),
                   gap_ms=ms((r2["enter_ns"] - r1["exit_ns"]) + (r3["enter_ns"] - r2["exit_ns"])), free_ms=ms(w1 - r3["exit_ns"]))
if phase1.get("n_alloc"):
    out["n_alloc"] = phase1["n_alloc"]
    out["cyc_per_alloc"] = f"{phase1['cyc_alloc'] / phase1['n_alloc']:.1f}"
if a.window:
    try:
        out["perf_rel_err"] = f"{json.load(open(a.window)).get('rel_err', ''):.5f}"
    except (OSError, ValueError, TypeError):
        pass

print(",".join(str(out[k]) for k in COLS))
