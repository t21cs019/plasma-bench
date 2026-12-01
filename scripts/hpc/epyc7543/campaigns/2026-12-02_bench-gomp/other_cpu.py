#!/usr/bin/env python3
"""other_cpu.py — 自分以外のユーザー（root を含む）の CPU 使用率の合計を、いまの値で出す。

/proc/<pid>/stat の utime+stime を INTERVAL 秒（既定 2）あけて2回読み、差を取る。
ps の %CPU はプロセスが始まってからの平均なので、いま重いかどうかが分かりにくい。そのため使わない。
出力（1行）: <合計%> <いちばん使っているユーザー>:<%>   例 "135 alice:120"
"""
import os
import sys
import time

INTERVAL = float(sys.argv[1]) if len(sys.argv) > 1 else 2.0
ME = os.getuid()
TCK = os.sysconf("SC_CLK_TCK")


def sample():
    out = {}
    for d in os.listdir("/proc"):
        if not d.isdigit():
            continue
        try:
            uid = os.stat(f"/proc/{d}").st_uid
            with open(f"/proc/{d}/stat") as f:
                s = f.read()
            # comm に空白や括弧が入ることがあるので、最後の ")" の後ろから数える
            fields = s[s.rindex(")") + 2:].split()
            out[d] = (uid, int(fields[11]) + int(fields[12]))  # utime, stime
        except (OSError, ValueError, IndexError):
            continue
    return out


a = sample()
t0 = time.monotonic()
time.sleep(INTERVAL)
b = sample()
dt = time.monotonic() - t0

per_uid = {}
for pid, (uid, ticks) in b.items():
    if uid == ME or pid not in a:
        continue
    d = ticks - a[pid][1]
    if d > 0:
        per_uid[uid] = per_uid.get(uid, 0) + d
pct = {u: 100.0 * t / TCK / dt for u, t in per_uid.items()}
total = sum(pct.values())
top = ""
if pct:
    u = max(pct, key=pct.get)
    try:
        import pwd
        name = pwd.getpwuid(u).pw_name
    except (KeyError, ImportError):
        name = str(u)
    top = f"{name}:{pct[u]:.0f}"
print(f"{total:.0f} {top}".strip())
