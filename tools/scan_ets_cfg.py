#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""scan_ets_cfg.py —— 把历史抓包里每条 `# ETS` 与它前面的 AWG 配置对上，找 period_bins 的规律。

只读 artifacts/logs/*.txt。用途：判断 1024/512/341 是不是 AWG/节拍配置的函数
（K.1 报告 §7 的"下一步"第 2/3 条）。
"""
import glob
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

ETS = re.compile(r"# ETS phases=(\d+) span=(\d+) samples period_bins=(\d+) rms=(\d+) zero=(\d+) "
                 r"awg=(\d+) step=(\d+) delta=(\d+) p=(\d+) dN=(\d+) drop=(\d+) nlast=(\d+)")
AWG = re.compile(r"# OK AWG hz=(\d+) f=(\d+) div=(\d+) inc=0x([0-9a-fA-F]+) shape=(\d+) "
                 r"amp=(\d+) off=(\d+) mode=(\w+)")
STAT = re.compile(r"# STAT .*?period=(\d+)")


def main():
    rows = []
    for p in sorted(glob.glob(os.path.join(ROOT, "artifacts", "logs", "*.txt"))):
        text = open(p, encoding="utf-8", errors="replace").read()
        last_awg = None
        last_period = None
        for line in text.splitlines():
            m = AWG.search(line)
            if m:
                last_awg = (int(m.group(1)), m.group(8), int(m.group(3)), m.group(4))
                continue
            m = STAT.search(line)
            if m:
                last_period = int(m.group(1))
                continue
            m = ETS.search(line)
            if m:
                rows.append({
                    "cap": os.path.basename(p),
                    "awg_hz": last_awg[0] if last_awg else 0,
                    "mode": last_awg[1] if last_awg else "?",
                    "div": last_awg[2] if last_awg else 0,
                    "inc": last_awg[3] if last_awg else "?",
                    "period": last_period or 0,
                    "p": int(m.group(9)),
                    "step": int(m.group(7)),
                    "pb": int(m.group(3)),
                    "zero": int(m.group(5)),
                    "rms": int(m.group(4)),
                    "awg": int(m.group(6)),
                    "dN": int(m.group(10)),
                    "drop": int(m.group(11)),
                    "nlast": int(m.group(12)),
                })
    print("records:", len(rows))
    hdr = ("%-24s %8s %-6s %3s %9s %4s %3s %6s %5s %4s %8s %6s"
           % ("capture", "awg_hz", "mode", "div", "step", "p", "pb", "zero", "rms", "awg", "dN", "drop"))
    print(hdr)
    print("-" * len(hdr))
    for r in rows:
        print("%-24s %8d %-6s %3d %9d %4d %3d %6d %5d %4d %8d %6d"
              % (r["cap"][:24], r["awg_hz"], r["mode"], r["div"], r["step"], r["p"],
                 r["pb"], r["zero"], r["rms"], r["awg"], r["dN"], r["drop"]))
    # 汇总：按 (p, awg) 分组看 pb 分布
    print("\n== by (p, mode) ==")
    groups = {}
    for r in rows:
        groups.setdefault((r["p"], r["mode"]), []).append(r["pb"])
    for k in sorted(groups):
        vals = groups[k]
        print("p=%d mode=%-6s n=%-3d pb=%s" % (k[0], k[1], len(vals), sorted(set(vals))))
    # 周期与 p 的关系：理论 1024（1 个周期）
    print("\n== inferred periods per view (2048/pb) ==")
    for r in rows[:200]:
        print("  pb=%-5d => periods=%.2f  p=%d awg=%d mode=%s" %
              (r["pb"], 2048.0 / r["pb"] if r["pb"] else 0, r["p"], r["awg_hz"], r["mode"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
