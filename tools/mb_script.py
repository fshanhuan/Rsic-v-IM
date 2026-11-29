#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""mb_script.py -- v1 固件的"开机脚本"：打包二进制 + 生成 xsdb Tcl。

问题
----
v1 的命令邮箱 `g_jtag_line/len/req` 在 `.bss`，启动代码一上来就清零，所以
"con 之前预置命令"必被清掉；而固件跑起来以后 JTAG 又 halt 不住 A9
（`dow` / `mwr` 报 `Cannot halt processor core`），事后也写不进去。

解法
----
**`dow` 之后、`con` 之前**（核还停在复位，`mwr -force` 写得动）把脚本写进
OCM 的固定地址；固件 `main()` 在 banner 之后、轮询循环之前消费一次：

    0x0001F000  u32  magic = 0x50524353（内存里的字节 = "SCRP"）
    0x0001F004  u32  len   = 正文字节数（1..3000）
    0x0001F008  ...  正文：NUL 分隔的命令，**最后一条也以 NUL 结尾**

固件对每条命令先打 `[CMD]` 再交给同一个 `scope_exec_line()`，最后打
`[SCRIPT END <n>]` ⇒ 串口日志可以直接喂 `diag/accept.py --transport replay`。

用法
----
    # 1) 生成二进制（会打印"要写多少个字"）
    python tools/mb_script.py --build --cmd "PLCHK" --cmd "STAT" --cmd "CAP" \\
        --out artifacts/logs/script.bin

    # 2) 生成 xsdb Tcl（插到上板流程的 dow 之后、con 之前）
    python tools/mb_script.py --tcl build/v9_board.bit \\
        --out artifacts/logs/script.bin --out-tcl artifacts/logs/script.tcl

    # 只看看会写什么，不落盘
    python tools/mb_script.py --build --cmd "STAT" --dry

    # 自测（打包 / 解析 / 字节序 / 边界），退出码 0=PASS 1=FAIL
    python tools/mb_script.py --selftest

纯标准库，Python 3.7+。地址必须和 `sw/ps/scope_v1.h` §4b 保持一致。
"""

from __future__ import annotations

import argparse
import os
import struct
import sys

# ---- 固定布局（与 sw/ps/scope_v1.h §4b 一一对应，改一处要改两处）------------
SCRIPT_ADDR = 0x0001F000
SCRIPT_MAGIC = 0x50524353          # 内存里的字节序 = "SCRP"
LEN_ADDR = SCRIPT_ADDR + 0x4
BODY_ADDR = SCRIPT_ADDR + 0x8
MAX_LEN = 3000                     # 正文字节数上限
MAX_CMDS = 64                      # 命令条数上限
LINE_MAX = 63                      # 固件 SCOPE_LINE_MAX - 1

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_OUT = os.path.join(ROOT, "artifacts", "logs", "script.bin")


class ScriptError(ValueError):
    """脚本不合规（命令太长 / 条数太多 / magic 不对 / 文件被截断……）。"""


# ---------------------------------------------------------------------------
# 打包与解析
# ---------------------------------------------------------------------------
def build_body(cmds):
    """命令列表 -> NUL 分隔的正文（每条命令后面都有一个 NUL，含最后一条）。"""
    if not cmds:
        raise ScriptError("至少给一条 --cmd")
    if len(cmds) > MAX_CMDS:
        raise ScriptError("命令 %d 条，超过固件上限 %d" % (len(cmds), MAX_CMDS))

    out = bytearray()
    for cmd in cmds:
        try:
            raw = cmd.encode("ascii")
        except UnicodeEncodeError:
            raise ScriptError("命令必须是 ASCII：%r" % cmd) from None
        if raw == b"":
            raise ScriptError("空命令")
        if b"\x00" in raw:
            raise ScriptError("命令里不能有 NUL：%r" % cmd)
        if (b"\r" in raw) or (b"\n" in raw):
            raise ScriptError("一条 --cmd 只能是一行，不能带换行：%r" % cmd)
        if len(raw) > LINE_MAX:
            raise ScriptError("命令 %r 有 %d 字节，超过一行上限 %d"
                              % (cmd, len(raw), LINE_MAX))
        out += raw + b"\x00"

    if len(out) > MAX_LEN:
        raise ScriptError("正文 %d 字节，超过上限 %d" % (len(out), MAX_LEN))
    return bytes(out)


def build_blob(cmds):
    """命令列表 -> 完整二进制：magic(LE) + len(LE) + 正文。"""
    body = build_body(cmds)
    return struct.pack("<II", SCRIPT_MAGIC, len(body)) + body


def parse_blob(blob):
    """二进制 -> (magic, len, [命令...])；不合规抛 ScriptError。"""
    if len(blob) < 8:
        raise ScriptError("不足 8 字节：连 magic + len 都不全")

    magic, length = struct.unpack("<II", blob[:8])
    if magic != SCRIPT_MAGIC:
        raise ScriptError("magic=0x%08X，不是 0x%08X（字节序/地址写错了？）"
                          % (magic, SCRIPT_MAGIC))
    if (length == 0) or (length > MAX_LEN):
        raise ScriptError("len=%d 越界（1..%d）" % (length, MAX_LEN))
    if len(blob) < 8 + length:
        raise ScriptError("文件被截断：len=%d，正文只有 %d 字节"
                          % (length, len(blob) - 8))

    body = blob[8:8 + length]
    if body[-1] != 0:
        raise ScriptError("正文最后一个字节不是 NUL（命令不是 NUL 分隔的？）")

    parts = body.split(b"\x00")[:-1]
    if any(p == b"" for p in parts):
        raise ScriptError("正文里有空条目（连续两个 NUL）")
    if len(parts) > MAX_CMDS:
        raise ScriptError("正文里 %d 条命令，超过上限 %d" % (len(parts), MAX_CMDS))

    cmds = []
    for part in parts:
        if len(part) > LINE_MAX:
            raise ScriptError("有一条命令 %d 字节，超过一行上限 %d"
                              % (len(part), LINE_MAX))
        cmds.append(part.decode("ascii"))

    # 逐字节回写校验：正文必须正好是"命令 + NUL"的规范拼法
    if build_body(cmds) != body:
        raise ScriptError("正文不是规范的 NUL 分隔格式")
    return magic, length, cmds


# ---------------------------------------------------------------------------
# 32 位字打包（mwr 一次写一个字，固件按字节取）
# ---------------------------------------------------------------------------
def pack_words(data):
    """字节串 -> u32 小端字列表（最后一字补 0）。"""
    words = []
    for i in range(0, len(data), 4):
        chunk = data[i:i + 4]
        if len(chunk) < 4:
            chunk = chunk + b"\x00" * (4 - len(chunk))
        words.append(int.from_bytes(chunk, "little"))
    return words


def unpack_words(words, nbytes):
    """u32 小端字列表 -> 原字节串（截到 nbytes，验证往返一致用）。"""
    return b"".join(w.to_bytes(4, "little") for w in words)[:nbytes]


def word_stats(length):
    """(正文一个字一个字的个数, 总共要写几个字 = 正文 + len + magic)。"""
    body_words = (length + 3) // 4
    return body_words, body_words + 2


# ---------------------------------------------------------------------------
# xsdb Tcl
# ---------------------------------------------------------------------------
def build_tcl(bit_path, blob):
    """生成一段 xsdb Tcl：connect / 选 APU / 逐字写正文 / 写 len / 最后写 magic。

    为什么最后写 magic：它是"提交点"。前面任何一次 mwr 失败，magic 都不会
    落成 "SCRP"，固件就按"没有脚本"静默跳过，不会执行半截。
    """
    _magic, length, cmds = parse_blob(blob)
    body = blob[8:8 + length]
    body_words, total = word_stats(length)
    # Tcl 文件保持纯 ASCII（Vivado 的 Tcl 控制台编码不一定是 UTF-8）：
    # 位流路径只出现在注释里，非 ASCII 字符替换掉即可，不影响功能。
    safe_bit = bit_path.encode("ascii", "replace").decode("ascii")

    lines = [
        "# mb_script.py: v1 boot script for OCM 0x%08X" % SCRIPT_ADDR,
        "# bit: %s" % safe_bit,
        "# Run this AFTER 'dow' and BEFORE 'con': the A9 must still be held",
        "# in reset. Once it runs, xsdb 'mwr' is refused (Cannot halt core).",
        "# Order: body words -> len -> magic (the magic write is the commit).",
        "connect",
        'targets -set -filter {name =~ "APU*"}',
    ]
    for i, word in enumerate(pack_words(body)):
        lines.append("mwr -force 0x%08X 0x%08X" % (BODY_ADDR + 4 * i, word))
    lines.append("mwr -force 0x%08X 0x%08X" % (LEN_ADDR, length))
    lines.append("mwr -force 0x%08X 0x%08X" % (SCRIPT_ADDR, SCRIPT_MAGIC))
    lines.append('puts "MBSCRIPT: committed %d bytes / %d cmds (%d words)"'
                 % (length, len(cmds), total))
    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# 输出辅助
# ---------------------------------------------------------------------------
def hexdump(data, width=16):
    lines = []
    for off in range(0, len(data), width):
        chunk = data[off:off + width]
        hexpart = " ".join("%02X" % b for b in chunk)
        ascii_part = "".join(chr(b) if 32 <= b < 127 else "." for b in chunk)
        lines.append("%04X  %-*s  %s" % (off, width * 3 - 1, hexpart, ascii_part))
    return "\n".join(lines)


def print_summary(blob, stream=sys.stdout):
    magic, length, cmds = parse_blob(blob)
    body_words, total = word_stats(length)
    print("[mb] script : %d cmds, %d B body: %s"
          % (len(cmds), length, " | ".join(cmds)), file=stream)
    print("[mb] header : magic=0x%08X @0x%08X  len=0x%08X (%d) @0x%08X"
          % (magic, SCRIPT_ADDR, length, length, LEN_ADDR), file=stream)
    print("[mb] words  : %d total = %d body words @0x%08X + len + magic"
          % (total, body_words, BODY_ADDR), file=stream)


def read_blob(path):
    try:
        with open(path, "rb") as fh:
            blob = fh.read()
    except OSError as exc:
        raise ScriptError("读不了 %s：%s" % (path, exc)) from None
    parse_blob(blob)
    return blob


# ---------------------------------------------------------------------------
# 自测
# ---------------------------------------------------------------------------
def selftest():
    checks = []

    def check(name, ok):
        checks.append(bool(ok))
        print("  %s %s" % ("ok  " if ok else "FAIL", name))

    def rejects(fn, *args):
        try:
            fn(*args)
        except ScriptError:
            return True
        return False

    print("== mb_script.py selftest ==")
    cmds = ["STAT", "PLCHK", "CAP"]
    blob = build_blob(cmds)
    body = blob[8:]
    expect = b"STAT\x00PLCHK\x00CAP\x00"

    # --- 字节序：magic 在内存里必须是 53 43 52 50（"SCRP"），len 小端 ---
    check("magic 字节 = 53 43 52 50 (LE \"SCRP\")",
          blob[:4] == bytes([0x53, 0x43, 0x52, 0x50]))
    check("magic 按 <I 解析回 0x50524353",
          struct.unpack("<I", blob[:4])[0] == SCRIPT_MAGIC)
    check("len 字段 = 正文字节数",
          struct.unpack("<I", blob[4:8])[0] == len(body))
    check("len 字段小端 = %s" % len(body).to_bytes(4, "little").hex(),
          blob[4:8] == len(body).to_bytes(4, "little"))

    # --- 正文逐字节 ---
    check("正文逐字节 = b'STAT\\0PLCHK\\0CAP\\0'", body == expect)

    # --- 解析回来再比一次 ---
    magic, length, parsed = parse_blob(blob)
    check("parse: magic/len 一致",
          magic == SCRIPT_MAGIC and length == len(body))
    check("parse: 命令逐条还原", parsed == cmds)

    # --- 32 位字往返 ---
    words = pack_words(body)
    check("字个数 = ceil(%d/4) = 4" % len(body), len(words) == 4)
    check("字拼回正文逐字节一致", unpack_words(words, len(body)) == body)
    check("总字数 = 正文 4 + len + magic = 6", word_stats(len(body)) == (4, 6))

    # --- 边界：固件会判成 bad hdr 的那些，这里先在生成端拦住 ---
    check("拒绝 64 字节命令（固件一行最多 63）", rejects(build_body, ["X" * 64]))
    check("拒绝 65 条命令", rejects(build_body, ["A"] * 65))
    check("拒绝正文 >3000 B", rejects(build_body, ["A" * 60] * 64))
    check("拒绝空命令", rejects(build_body, [""]))
    check("拒绝命令里的 NUL", rejects(build_body, ["ST\x00AT"]))
    check("拒绝坏 magic", rejects(parse_blob,
                                  struct.pack("<II", 0xDEADBEEF, 4) + b"A\x00B\x00"))
    check("拒绝被截断的正文", rejects(parse_blob, blob[:10]))
    check("拒绝末尾没有 NUL", rejects(parse_blob,
                                      struct.pack("<II", SCRIPT_MAGIC, 4) + b"STAT"))

    # --- Tcl ---
    tcl = build_tcl("dummy.bit", blob)
    mwr_lines = [ln for ln in tcl.splitlines() if ln.startswith("mwr -force ")]
    mwr_addrs = [int(ln.split()[2], 16) for ln in mwr_lines]
    check("Tcl 有 connect", "connect" in tcl)
    check("Tcl 选 APU", 'targets -set -filter {name =~ "APU*"}' in tcl)
    check("Tcl 先写正文、再写 len、最后写 magic",
          tcl.index("0x0001F008") < tcl.index("0x0001F004")
          < tcl.index("0x0001F000 0x%08X" % SCRIPT_MAGIC))
    check("Tcl 共 6 行 mwr = 4 正文 + len + magic", len(mwr_lines) == 6)
    check("Tcl 正文 4 字地址连续 @0x1F008",
          mwr_addrs[:4] == [BODY_ADDR + 4 * k for k in range(4)])
    check("Tcl 第 5/6 行 = len / magic",
          mwr_addrs[4:] == [LEN_ADDR, SCRIPT_ADDR])

    npass = sum(1 for ok in checks if ok)
    print("== %s (%d/%d) ==" % ("PASS" if npass == len(checks) else "FAIL",
                               npass, len(checks)))
    return 0 if npass == len(checks) else 1


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
def script_for_tcl(args):
    """--tcl 的输入优先级：--cmd（现打包） > --bin > --out/默认路径上已有的文件。"""
    if args.cmd:
        return build_blob(args.cmd)
    if args.bin:
        return read_blob(args.bin)
    out = args.out or DEFAULT_OUT
    if os.path.exists(out):
        return read_blob(out)
    raise ScriptError("没有脚本可写：给 --cmd ...，或 --bin/--out 指向已生成的 script.bin")


def main(argv=None):
    ap = argparse.ArgumentParser(
        prog="mb_script.py",
        description="v1 固件开机脚本：打包 OCM 二进制 / 生成 xsdb Tcl / 自测",
    )
    ap.add_argument("--build", action="store_true",
                    help="生成脚本二进制（magic + len + NUL 分隔正文）")
    ap.add_argument("--tcl", metavar="BIT",
                    help="生成 xsdb Tcl（BIT 是位流路径，只写进注释；在 dow 之后、con 之前执行）")
    ap.add_argument("--selftest", action="store_true",
                    help="打包/解析/字节序/边界自测，退出码 0=PASS 1=FAIL")
    ap.add_argument("--cmd", action="append", default=[], metavar="CMD",
                    help="一条命令，可重复（最多 64 条 / 正文 3000 B / 单条 63 B）")
    ap.add_argument("--bin", metavar="PATH", help="读现成的脚本二进制（给 --tcl 用）")
    ap.add_argument("--out", metavar="PATH",
                    help="二进制输出路径（默认 %s）" % DEFAULT_OUT)
    ap.add_argument("--out-tcl", metavar="PATH",
                    help="Tcl 输出路径（不给就打到 stdout）")
    ap.add_argument("--dry", action="store_true", help="只打印，不写任何文件")
    args = ap.parse_args(argv)

    if args.selftest:
        return selftest()

    if args.build and args.tcl:
        ap.error("--build 和 --tcl 一次只做一件")
    if not args.build and not args.tcl:
        ap.error("要 --build / --tcl / --selftest 之一")

    try:
        if args.build:
            blob = build_blob(args.cmd)
            out = args.out or DEFAULT_OUT
            print_summary(blob)
            if args.dry:
                print("[mb] dry    : 不写文件（本来会写 %s，%d B）" % (out, len(blob)))
                print(hexdump(blob))
                return 0
            os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
            with open(out, "wb") as fh:
                fh.write(blob)
            print("[mb] wrote  : %s (%d B)" % (out, len(blob)))
            return 0

        # --tcl
        blob = script_for_tcl(args)
        tcl = build_tcl(args.tcl, blob)
        if args.out_tcl and not args.dry:
            os.makedirs(os.path.dirname(os.path.abspath(args.out_tcl)), exist_ok=True)
            with open(args.out_tcl, "w", encoding="ascii", newline="\n") as fh:
                fh.write(tcl)
            print_summary(blob)
            print("[mb] wrote  : %s (%d Tcl lines, %d B script)"
                  % (args.out_tcl, tcl.count("\n"), len(blob)))
            return 0

        # stdout 只放 Tcl，摘要走 stderr，方便 `... > script.tcl`
        print_summary(blob, stream=sys.stderr)
        if args.dry:
            print("[mb] dry    : 只打印，不写文件", file=sys.stderr)
        sys.stdout.write(tcl)
        return 0
    except ScriptError as exc:
        print("[mb] ERROR: %s" % exc, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
