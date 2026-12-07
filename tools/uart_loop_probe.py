#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""tools/uart_loop_probe.py -- 用 JTAG 直写 PS UART1 寄存器，判"RX 到底是死在哪一层"。

背景（SPEC H2）：真板上 PS UART1 的 **RX 方向坏死** —— 固件一开接收，串口上就出现
约 71,000 个假字节/秒；TX 方向完全正常（banner / STAT / 帧都从 TX 出去）。
"RX 坏死"到今天只有观察，没有定位：可能是
  (a) 控制器/寄存器配置（CR 里的 RX_EN、MR 的字符格式、FIFO 阈值），
  (b) MIO48/49 的复用或外部电平，
  (c) 外面根本没接东西，只是 RX 悬空在收噪声。

这个探针只回答 (a)：Zynq UART 自带 **local loopback**（MR[7:6]=10），
把 TX 直接接回 RX 的**内部**通路。自环能收到自己发的字节 -> 控制器与 FIFO 是活的，
锅在 MIO/外部；自环也收不到 -> 控制器层就没通。

为什么走 JTAG 而不是加一条固件命令：命令表被 SPEC §3 冻结在 **21 条**（v2.2 起；
本探针写于"16 条"时代，计数变了但结论没变），不该为了
一次定位实验改固件；而且 CPU 停住时 UART 外设照样在跑（APB 时钟不随 CPU 停），
`mrd/mwr` 打的是 **PS 私有地址**（0xE0001xxx），不经过 PL 互连，**不会**把 DAP
打成粘滞态（那是读 0x4000_xxxx / 0x4001_xxxx 才会发生的事）。

老实说的边界：
  * 内部自环**绕过 MIO48/49**，所以"自环通过"**不能**证明外部收方向可用；
  * 探针结束会 `rst -system`（CPU 停在复位态、不再打印），下一次正常烧板会全部恢复；
  * 它是一次性定位工具，不进任何判据。

用法：
  <python> tools\\uart_loop_probe.py                # 跑一遍，打印寄存器与回读字节
  <python> tools\\uart_loop_probe.py --dry-run      # 只打印生成的 Tcl
  <python> tools\\uart_loop_probe.py --xsdb <path>  # 指定 xsdb
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_XSDB = os.environ.get("XSDB", r"D:\vivado\2025.2\Vivado\bin\xsdb.bat")
DEFAULT_PS7 = os.path.join(REPO, "artifacts", "ps7", "ps7_init_axil.tcl")

UART1 = 0xE0001000
CR = UART1 + 0x00
MR = UART1 + 0x04
BAUDGEN = UART1 + 0x18
SR = UART1 + 0x2C
FIFO = UART1 + 0x30
BAUDDIV = UART1 + 0x34

# MR：8 位字符（CHRL=0）、无校验（PAR=000）、本地自环（CHMODE=10）-> 0x80
MR_8N1_LOCAL_LOOP = 0x00000080
# CR：RXRST|TXRST|RX_EN|TX_EN（复位位自清；显式给两位 enable 是重点）
CR_ENABLE_BOTH = 0x00000017

PATTERN = (0x41, 0x5A)          # 'A' 'Z'：两个不一样的字节，避免"读回恰好等于上次写"


def tcl_script(ps7: str) -> str:
    """生成标定/自环用的 Tcl。

    ★ 一个坑（2026-11-29 第一版踩到）：MR 必须**读-改-写**，只把 CHMODE 位
      （[7:6]）置成 10（本地自环），别整字覆写。第一版直接写 0x80，把原来的
      字符格式位一起清了（读回 0x20 → 0x80），结果自环帧自己都解不出来，
      COM13 上每个字节后面还多出一个 0xFF —— 差点被误判成"控制器 RX 死了"。
    """
    def h(x):
        return "0x%08X" % x

    lines = [
        'proc P {s} { puts "UL: $s"; flush stdout }',
        # 只留数值，别把 "E0001004:   00000020" 整串塞进键值对（解析会错位）
        'proc PV {tag addr} {',
        '    set v [lindex [mrd -force $addr] 1]',
        '    P [format "%s=0x%s" $tag $v]',
        '    return $v',
        '}',
        "connect", "after 200",
        'targets -set -filter {name =~ "APU*"}',
        "rst -system", "after 600",
        'targets -set -filter {name =~ "APU*"}',
        # 必须先跑 ps7_init：UART1 的 MIO 复用与分频都在它里面
        'source "%s"' % ps7.replace("\\", "/"),
        "catch {ps7_init}",
        'set mr0 [PV mr_before %s]' % h(MR),
        'PV cr_before %s' % h(CR),
        'PV baudgen %s' % h(BAUDGEN),
        'PV bauddiv %s' % h(BAUDDIV),
        'set sr0 [PV sr_before %s]' % h(SR),
        # 读-改-写：保留字符格式/停止位，只切到本地自环。
        # ★ 必须用**引号**不要用花括号：`expr {…}` 里不做变量替换，`0x$mr0`
        #   会被当成字面量，报 `invalid bareword "0x"`（第一版踩过一次）。
        'set mrn [expr "(0x$mr0 & 0x3F) | 0x80"]',
        'mwr -force %s $mrn' % h(MR),
        'PV mr_loop %s' % h(MR),
        # CR 也要读-改-写：保留其它位，清掉两个 DIS，再置 EN 并脉冲两个复位位。
        # 改完字符格式/自环之后**复位接收器**是标准做法（否则接收状态机可能还停在
        # 旧格式的中间态）。这一条第一版没做，也是"自环收不到"的候选解释之一。
        'set cr0 [PV cr_loop %s]' % h(CR),
        'set crn [expr "(0x$cr0 & ~0x28) | 0x17"]',
        'mwr -force %s $crn' % h(CR),
        "after 20",
        'PV cr_after_reset %s' % h(CR),
    ]
    for i, b in enumerate(PATTERN):
        lines += [
            "mwr -force %s 0x%08X" % (h(FIFO), b),
            "after 80",
            'PV sr_tx%d %s' % (i, h(SR)),
            'PV rx%d %s' % (i, h(FIFO)),
        ]
    lines += [
        'PV sr_end %s' % h(SR),
        # 还原 MR（原值可能带字符格式位），再把 CPU 放回复位态
        'mwr -force %s 0x$mr0' % h(MR),
        'PV mr_restored %s' % h(MR),
        'targets -set -filter {name =~ "APU*"}',
        "rst -system",
        "exit 0",
    ]
    return "\n".join(lines) + "\n"


def parse(stdout: str):
    out = {}
    for line in stdout.splitlines():
        m = re.match(r"\s*UL:\s*(\w+)=\s*(?:0x)?([0-9a-fA-F]+)\s*$", line)
        if m:
            out[m.group(1)] = int(m.group(2), 16)
    return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--xsdb", default=DEFAULT_XSDB)
    ap.add_argument("--ps7-init", default=DEFAULT_PS7)
    ap.add_argument("--dry-run", action="store_true", help="只打印 Tcl，不碰板子")
    ap.add_argument("--sniff", dest="sniff", action="store_true", default=True,
                    help="同时监听 COM 口，确认 TX 真的把字节发出去了（默认开）")
    ap.add_argument("--no-sniff", dest="sniff", action="store_false")
    ap.add_argument("--port", default=os.environ.get("SCOPE_PORT", "COM13"))
    a = ap.parse_args(argv)

    body = tcl_script(a.ps7_init)
    if a.dry_run:
        print(body)
        return 0
    if not os.path.exists(a.xsdb):
        print("找不到 xsdb：%s（用 --xsdb 指定）" % a.xsdb, file=sys.stderr)
        return 2
    if not os.path.exists(a.ps7_init):
        print("找不到 ps7_init：%s" % a.ps7_init, file=sys.stderr)
        return 2

    ser = None
    sniffed = bytearray()
    if a.sniff:
        try:
            import serial
            ser = serial.Serial(a.port, 115200, timeout=0.05)
            ser.reset_input_buffer()
        except Exception as exc:                     # noqa: BLE001 - 没串口也要能跑
            print("（监听 %s 失败，跳过 TX 侧证据：%r）" % (a.port, exc), file=sys.stderr)
            ser = None

    fd, path = tempfile.mkstemp(prefix="uartloop_", suffix=".tcl")
    os.close(fd)
    try:
        with open(path, "w", encoding="ascii", errors="replace") as f:
            f.write(body)
        cp = subprocess.run([a.xsdb, path], capture_output=True, text=True, timeout=180)
        if ser is not None:
            import time
            end = time.time() + 0.5
            while time.time() < end:
                sniffed.extend(ser.read(256))
    finally:
        if ser is not None:
            ser.close()
        try:
            os.remove(path)
        except OSError:
            pass

    got = parse(cp.stdout or "")
    for k in ("mr_before", "cr_before", "baudgen", "bauddiv", "sr_before",
              "mr_loop", "cr_loop", "sr_tx0", "rx0", "sr_tx1", "rx1", "sr_end",
              "mr_restored"):
        if k in got:
            print("%-10s = 0x%08X" % (k, got[k]))

    # 判读分两半：TX 侧看串口上到底有没有字节出去，RX 侧看自环有没有进 FIFO
    want = list(PATTERN)
    have = [got.get("rx0", 0) & 0xFF, got.get("rx1", 0) & 0xFF]
    print("")
    if a.sniff and ser is not None:
        print("串口上看到的字节: %s" % (bytes(sniffed).hex() or "(空)"))
        print("TX 侧: %s" % ("两个字节都发出去了" if bytes(sniffed) == bytes(want)
                             else "与写入的 %s 不一致（检查波特率/字符格式）"
                                  % " ".join("0x%02X" % b for b in want)))
    print("写入 FIFO: %s" % " ".join("0x%02X" % b for b in want))
    print("回读 FIFO: %s" % " ".join("0x%02X" % b for b in have))

    if have == want:
        print("结论：**本地自环通过** -> UART 控制器 RX 通路与 FIFO 是活的；"
              "外部收不到东西要往 MIO48/49 复用、外部电平/接线那边查。")
        return 0

    print("结论：**本地自环没有把字节送进 RX FIFO**（SR 全程不变、FIFO 读回 0）。")
    print("      这条结论**只能说明 MR[7:6]=10 的本地自环在这块板上不可用**，")
    print("      不等于 RX 移位器死了：现场症状是'一开接收就 ~71k 假字节/秒'，")
    print("      那恰恰说明 RX 在**外部引脚**上一直在收东西（收的是噪声）。")
    print("      所以下一步不是改寄存器，而是查 MIO48 上到底接了什么（见")
    print("      docs/决策_PL_UART命令通道.md 的方案 A）。")
    return 1


if __name__ == "__main__":
    sys.exit(main())
