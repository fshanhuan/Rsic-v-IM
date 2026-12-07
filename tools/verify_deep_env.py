#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""verify_deep_env.py —— 用「同一份冻结记录」交叉验证 FMT 6 全深度包络。

原理（一次抓包里同时有 FMT 4 与 FMT 6）：
    `PRE 2` → `FMT 4` → `CAP` 把记录区（n 点）**按记录顺序**连续吐成 3 帧 × 1024 点；
    紧接着 `FMT 6` → `CAP` 由软核扫**同一份**已冻结的记录，算 1024 个桶的 min/max，发 2 帧。
    两者说的是同一批样本 ⇒ PC 侧按 G = n/1024 重新分组算一遍，必须**逐桶相等**。

这条判据能抓住 J1 最阴的失败模式：软核读被 PS 抢一拍（每桶差一个点），
而帧长/CRC/收尾行全都自洽 —— 只有逐桶比对才看得见。

用法：
    python tools/verify_deep_env.py artifacts\\logs\\cap_XXXX.bin
    python tools/verify_deep_env.py cap.txt --buckets 1024 --expect-n 3072 -v

退出码：0 = 逐桶全等；1 = 有不等/帧数不对；2 = 文件里找不到成对的帧。
"""

import argparse
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import protocol as P  # noqa: E402


def scan_frames(buf):
    """在混合了文本与二进制的抓包里找帧：扫 SOF(A5 5A)，能解就收，解不了就往后挪一个字节。"""
    frames = []
    i = 0
    n = len(buf)
    while i < n - 1:
        if buf[i] == 0xA5 and buf[i + 1] == 0x5A:
            try:
                f, total = P.decode_frame(buf, i)
            except P.FrameError:
                i += 1
                continue
            except Exception:
                i += 1
                continue
            if not total or total <= 0:
                i += 1
                continue
            frames.append((i, f))
            i += total
        else:
            i += 1
    return frames


def pick(frames, env):
    out = []
    for off, f in frames:
        is_env = bool(f.get("flags", 0) & P.FLAG_ENV)
        if is_env == env:
            out.append((off, f))
    return out


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("path")
    ap.add_argument("--buckets", type=int, default=1024)
    ap.add_argument("--expect-n", type=int, default=0,
                    help="记录区点数；0 = 由 FMT 4 帧的总点数推")
    ap.add_argument("--last", action="store_true",
                    help="抓包里有多轮（例如三轮切换各一次 FMT 4/6）时，只取**最后一轮**")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args(argv)

    buf = open(a.path, "rb").read()
    frames = scan_frames(buf)
    if not frames:
        print("FAIL: 这个文件里一帧都没解出来（%s）" % a.path)
        return 2

    raw = pick(frames, env=False)
    # ★ v1.4.1：参照帧只认 **LE16 普通帧**（flags == 0）—— `FMT 2/3/5` 也是"非包络帧"，
    #   但它们不是"把记录区按顺序吐出来"的那一档：`FMT 3`（RVZ）解出来是**另一批**
    #   1024 个样本，混进来会让"记录总点数"多出 1024 的整数倍，`--expect-n` 直接判错
    #   （段 G 末尾加了一条 `FMT 3 CAP` 就踩到了）。
    skipped = len(raw)
    raw = [(off, f) for off, f in raw
           if not (int(f.get("flags", 0)) & (P.FLAG_PACK12 | P.FLAG_RVZ | P.FLAG_ETS))]
    skipped -= len(raw)
    env = pick(frames, env=True)
    print("帧统计: 非包络 %d 帧（其中 %d 帧不是 LE16 记录档，已排除）, 包络 %d 帧（共扫到 %d 帧）"
          % (len(raw), skipped, len(env), len(frames)))
    for off, f in frames:
        print("  off=%-6d seq=%-5d ns=%-4d ch=%d flags=0x%02X %s"
              % (off, f.get("seq", -1), f.get("ns", 0), f.get("ch", 0),
                 f.get("flags", 0), "ENV" if f.get("flags", 0) & P.FLAG_ENV else ""))

    if not env:
        print("FAIL: 没有包络帧（FMT 6 没生效，或这一抓包里没跑 FMT 6）")
        return 2
    if not raw:
        print("FAIL: 没有普通帧（要先跑 FMT 4 + CAP 把记录吐出来做参照）")
        return 2

    pts = []
    for off, f in raw:
        pts.extend(f.get("values", []))
    n = a.expect_n or len(pts)
    if a.expect_n and a.expect_n != len(pts):
        # ★ v1.4.0：`board_regress` 段 G 一份抓包里跑三轮 `FMT 4`+`FMT 6`（换功能），
        #   这时总点数是 3×n。`--last` 只取最后一轮 —— 默认行为**不变**（老的单轮抓包
        #   仍然走下面这条"点数不符 ⇒ FAIL"的路，不会静默切到最后一轮）。
        if a.last and len(pts) >= a.expect_n and (len(pts) % a.expect_n) == 0:
            pts = pts[-a.expect_n:]
        else:
            print("FAIL: FMT 4 一共吐了 %d 点，和 --expect-n %d 不符" % (len(pts), a.expect_n))
            return 1

    pairs = []
    for off, f in env:
        v = f.get("values", [])
        if len(v) % 2:
            print("FAIL: 包络帧长度 %d 不是偶数（不是 MIN/MAX 交错？）" % len(v))
            return 1
        pairs.extend((v[i], v[i + 1]) for i in range(0, len(v), 2))
    if a.last and a.buckets and len(pairs) > a.buckets:
        pairs = pairs[-a.buckets:]        # 同上：只取最后一轮

    buckets = a.buckets
    print("记录点数 n=%d，桶数=%d => G=%s" % (n, buckets, (n / float(buckets)) if buckets else "?"))
    if buckets <= 0 or n % buckets:
        print("FAIL: n=%d 不能被 %d 整除" % (n, buckets))
        return 1
    if len(pairs) != buckets:
        print("FAIL: 包络一共 %d 对，期望 %d 对" % (len(pairs), buckets))
        return 1

    g = n // buckets
    # 判断交错顺序：先按 (min,max) 试，若多数桶 min>max 就反过来
    as_is = sum(1 for i, (x, y) in enumerate(pairs) if x <= y)
    swapped = len(pairs) - as_is
    if swapped > as_is:
        print("注意: 包络按 (max,min) 交错，已按此解释")
        pairs = [(y, x) for (x, y) in pairs]

    bad = []
    for b in range(buckets):
        seg = pts[b * g:(b + 1) * g]
        if not seg:
            bad.append((b, None, pairs[b]))
            continue
        mn, mx = min(seg), max(seg)
        if (mn, mx) != (pairs[b][0], pairs[b][1]):
            bad.append((b, (mn, mx), pairs[b]))

    gmin = min(x for x, _ in pairs) if pairs else None
    gmax = max(y for _, y in pairs) if pairs else None
    print("包络全局: min=%s max=%s" % (gmin, gmax))
    if a.verbose and bad:
        for b, want, got in bad[:10]:
            print("  bucket %-4d 参考=%-12s 软核=%s" % (b, want, got))

    if bad:
        print("== RESULT: FAIL —— %d/%d 桶不等（前 3 个：%s）"
              % (len(bad), buckets, bad[:3]))
        return 1

    print("== RESULT: PASS —— %d/%d 桶逐桶相等（n=%d, G=%d）" % (buckets, buckets, n, g))
    return 0


if __name__ == "__main__":
    sys.exit(main())
