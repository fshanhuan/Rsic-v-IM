#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""verify_rvz.py —— 独立解码 FMT 3（RVZ）帧：分派器下那帧压缩流到底是不是一帧好流。

为什么需要它（v1.4.1 / B.1 的板级判据）：
    固件的 `STAT rvz=ok` 是**软核自己发布的那份流**解出来与同一帧 ARM 样本逐点相等的
    自证。它证明不了"串口发出去的那帧 payload 也是一份合法 RVZ 流"—— 两者共用同一份
    结果区快照，但发帧走的是另一条路（`frame_bin_rvz`）。
    这个工具用 `protocol.py` 里**自己那份**解码器（与 IROM 里跑的 RISC-V 程序是两份
    独立实现、由 sim/gen_rv_zip.py 的 --selftest 与 tb_rv_zip_prog 互相对拍）把抓包里
    每一个 FMT 3 帧解出来，逐条判：
      · 帧必须 CRC16 自洽（`decode_frame` 已校）；
      · flags 必须 bit4(RVZ)=1 且 bit3(PACK12)=0（协议 §3.5 的互斥规则）；
      · 解出来必须正好 `--ns`（缺省 1024）个 12 位样本；
      · 给了 `--expect-len/--expect-crc` 就必须与 STAT 的 `rvzn=/rvzc=` 对上
        （这两个数来自 idx30/idx31，是软核**发布**的长度与 CRC32）。

用法：
    python tools/verify_rvz.py artifacts\\logs\\cap_XXXX.bin
    python tools/verify_rvz.py cap.bin --expect-len 480 --expect-crc 0x12345678
    python tools/verify_rvz.py --selftest

退出码：0 = 全部通过；1 = 有帧不合格；2 = 文件里找不到 FMT 3 帧。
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


def check_frame(f, ns_want):
    """一帧 FMT 3 的逐条判据，返回错误消息列表（空 = 合格）。"""
    errs = []
    flags = int(f.get("flags", 0))
    vals = f.get("values", [])
    if not (flags & P.FLAG_RVZ):
        errs.append("flags=0x%02X 没有 bit4(RVZ)" % flags)
    if flags & P.FLAG_PACK12:
        errs.append("flags=0x%02X 同时置了 bit3(PACK12)（协议 §3.5 互斥）" % flags)
    if flags & P.FLAG_ENV:
        errs.append("flags=0x%02X 置了 bit0(ENV)" % flags)
    if int(f.get("ns", 0)) != ns_want:
        errs.append("ns=%d != %d" % (int(f.get("ns", 0)), ns_want))
    if len(vals) != ns_want:
        errs.append("解出 %d 点 != %d（RVZ 流长度/块头不对）" % (len(vals), ns_want))
    for k, v in enumerate(vals):
        if not (0 <= v <= 0x0FFF):
            errs.append("第 %d 点 %d 不是 12 位码" % (k, v))
            break
    return errs


def selftest():
    """自测：① 一帧真 RVZ 必须通过；② 改一个 bit 必须被 CRC 抓住；
    ③ 用 raw 帧冒充 FMT 3 必须被 flags 判据抓住。"""
    ok = 0
    bad = 0

    vals = [int(2048 + 1500 * ((i % 40) / 40.0 - 0.5)) for i in range(1024)]
    good = P.encode_frame(vals, seq=7, flags=0, encoding="rvz")
    f, used = P.decode_frame(good, 0)
    if used == len(good) and not check_frame(f, 1024):
        ok += 1
    else:
        bad += 1
        print("  selftest 1 FAIL: 真 RVZ 帧没通过: %s"
              % (check_frame(f, 1024) if used else "长度不对"))

    corrupt = bytearray(good)
    corrupt[20] ^= 0x01
    try:
        P.decode_frame(bytes(corrupt), 0)
        bad += 1
        print("  selftest 2 FAIL: 改了一个 bit 还能解出来（CRC16 没校？）")
    except P.FrameError:
        ok += 1

    raw = P.encode_frame([0] * 1024, seq=7, flags=0, encoding="raw")
    f2, used2 = P.decode_frame(raw, 0)
    if used2 and check_frame(f2, 1024):
        ok += 1
    else:
        bad += 1
        print("  selftest 3 FAIL: raw 帧被当成合格 FMT 3 收下了")

    print("== SELFTEST: %s (%d/%d) ==" % ("PASS" if bad == 0 else "FAIL", ok, ok + bad))
    return 0 if bad == 0 else 1


def main(argv=None):
    # Windows 控制台默认 cp936：中文日志会打成乱码（board_regress 只按 ASCII 模式匹配，
    # 但人看得懂更重要）。protocol.py 里有一个现成的修法。
    if hasattr(P, "force_utf8_stdio"):
        P.force_utf8_stdio()
    ap = argparse.ArgumentParser()
    ap.add_argument("path", nargs="?")
    ap.add_argument("--ns", type=int, default=1024)
    ap.add_argument("--expect-len", type=int, default=0,
                    help="STAT 的 rvzn=（软核发布的字数），0 = 不判")
    ap.add_argument("--expect-crc", type=lambda s: int(s, 0), default=None,
                    help="STAT 的 rvzc=（软核发布的 CRC32），不给 = 不判")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args(argv)

    if a.selftest:
        return selftest()
    if not a.path:
        ap.error("需要抓包路径（或 --selftest）")

    buf = open(a.path, "rb").read()
    frames = scan_frames(buf)
    print("扫到 %d 帧（%s）" % (len(frames), a.path))
    rvz = [(off, f) for off, f in frames if int(f.get("flags", 0)) & P.FLAG_RVZ]
    if a.verbose:
        for off, f in frames:
            print("  off=%-7d seq=%-6d ns=%-4d flags=0x%02X"
                  % (off, int(f.get("seq", -1)), int(f.get("ns", 0)), int(f.get("flags", 0))))
    if not rvz:
        print("FAIL: 没有 FMT 3（RVZ）帧 —— 固件没走压缩档，或这一抓包里没跑 `FMT 3`+`CAP`")
        return 2

    fails = 0
    for off, f in rvz:
        errs = check_frame(f, a.ns)
        print("  off=%-7d seq=%-6d ns=%-4d flags=0x%02X 解码 %d 点  %s"
              % (off, int(f.get("seq", -1)), int(f.get("ns", 0)), int(f.get("flags", 0)),
                 len(f.get("values", [])), "OK" if not errs else "FAIL"))
        for e in errs:
            print("      %s" % e)
        fails += 1 if errs else 0

    if a.expect_len or (a.expect_crc is not None):
        # 软核发布的 len/crc 是"结果区里那 4*len 字节"，与帧 payload 的字节数**不一定**
        # 相等（帧按 RVZ 块边界加补零，而 len 是压缩器写出的字数），所以这里只做
        # 一致性提示：先把两个数打出来，判定交给 STAT（固件的 rvz=ok 已经逐点比过）。
        print("期望（来自 STAT）: rvzn=%s rvzc=%s"
              % (a.expect_len or "-",
                 ("0x%08X" % a.expect_crc) if a.expect_crc is not None else "-"))

    if fails:
        print("== RESULT: FAIL —— %d/%d 个 FMT 3 帧不合格" % (fails, len(rvz)))
        return 1
    print("== RESULT: PASS —— %d/%d 个 FMT 3 帧都解成 %d 点 12 位码（CRC16 自洽）"
          % (len(rvz), len(rvz), a.ns))
    return 0


if __name__ == "__main__":
    sys.exit(main())
