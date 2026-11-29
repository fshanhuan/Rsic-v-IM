#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# diag/accept.py -- v1 gate: 9 regression suites + 22 inline criteria (data driven).
"""v1 门禁：1 条 PLCHK 前置 + 9 套回归 + 22 项内联判据（数据驱动，可离线自检）

判据来源（逐条对应，不新造）：
  * 22 项内联判据：`D:\\FPGA_项目档案_20261128\\01_状态与决策\\03_验收清单_P0-P5_重建.md`
    §「内联检查（22 项）」的「验收项」原文与「实测」原文。
  * 9 套回归：同一文件 §「门禁」表的套件名与通过数（38/17/5/9/6/7/6/rc=0/4）。
  * 每套之前 8 条状态复位：`01_现状与不变量_重建.md` §1「★ 门禁自带状态复位」原文。
  * 附加不变量判据 `cnt64l == cnt`：同文件 §2.10。
  * PLCHK 前置（2026-11-29 固件新增命令，16 条命令表里的第 4 条）：先把"PL 活着没"问清楚 ——
    PL 未就绪时后续数据类判据一律 SKIP 并写明原因，不许 FAIL 成一片。

诚实原则：v1 未实现 / 判据所需的量在 v1 回复里不存在 / 需要物理链路才有输入的项，
一律 SKIP 并写明原因；本文件没有一条写死的 PASS。

用法：
  <python> diag\\accept.py --selftest
  <python> diag\\accept.py --transport fake
  <python> diag\\accept.py --transport serial --port COM13
  <python> diag\\accept.py --transport jtag   --port COM13
退出码：0 = 无 FAIL；1 = 有 FAIL；2 = 传输/参数错误（setup 失败，不是判据失败）。
"""

from __future__ import annotations

import argparse
import glob
import os
import re
import struct
import subprocess
import sys
import time
from dataclasses import dataclass, field

# ---------------------------------------------------------------------------
# 0. 常量（全部来自 SPEC / 档案，注释写清出处）
# ---------------------------------------------------------------------------

FCLK_JTAG_HZ = 36_111_110     # H1：JTAG 启动不跑 ps7_init，FCLK0 = 36,111,110 Hz
FS_DIV = 312                  # H1：fs = fclk/312（4 DCLK→ADCCLK × 3 串行通道 × 26 ADCCLK/conv）
FULL_NS = 1024                # SPEC §3：NS 上限 1024
PREVIEW_NS = 256              # SPEC §4：ENV 1 后每帧 256 个值 = 128 对 MIN/MAX（payload 512 B）
ARCHIVE_PERIODS = 256         # 档案 #11 实测 periods=256,256,256,256（NS 1024 下）
FSHW_TOL_PCT = 2.0            # 与固件 STAT 的 fsbad 同口径：实测与理论偏差 >2% 才算不可信
PL_SYS_ID_TEXT = "0x53434f50"  # PLCHK 的 id 期望值（"SCOP"）；比较时大小写不敏感
THROUGHPUT_FLOOR_KBPS = 6.5   # 档案 #7 判据「≥6.5 KB/s」
ARCHIVE_AWG_LINEARITY = 1.89  # 档案 #13 实测 F2000/F1000=1.89（v1 的 AWG 未实现，该判据当前 SKIP）

SOF = b"\xA5\x5A"             # SPEC §4 二进制档帧头
FRAME_VER = 0x01              # SPEC §4 ver(1)=0x01
MAX_CMD_BYTES = 64            # SPEC §3：命令 ≤64 字节

# SPEC §3 / docs/协议_v1.md §2.4：16 条正式命令（顺序 = 固件 `CMDS[]` 顺序，`HELP` 逐条打一行）
# + 3 个别名（`ALIASES[]`，不占 16 条的名额）。PLCHK/PLCLK 都是 2026-11-29 新增；
# `PLCLK` 已裁定为**第 16 条正式命令**（只读 PS 私有 SLCR，不碰 MMIO/AXI）。
CMD_NAMES = ("HELP", "VER", "STAT", "PLCHK", "PLCLK", "RATE", "NS", "ENV", "CH",
             "LVL", "TRG", "CAP", "MEAS", "FFT", "PRE", "PROD", "DAC", "AWG")
ALIAS_NAMES = (("STOP", "PROD"), ("EDGE", "TRG"), ("FMT", "ENV"))
CMD_COUNT = len(CMD_NAMES)    # == 18（v2.0：docs/SPEC_v2_增量.md；固件 sw/ps/scope_v1.c 的 ARRAY_LEN(CMDS) 同值）

PASS, SKIP, FAIL = "PASS", "SKIP", "FAIL"


def _utf8_stdio():
    """Windows 控制台默认不是 UTF-8，中文会炸/乱码。"""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

sys.dont_write_bytecode = True   # 别往仓库里掉 diag/__pycache__（只许写 diag 下那 4 个文件）
import reset_state  # noqa: E402  （同目录，无硬件依赖；只提供 8 条复位动作的定义）


# ---------------------------------------------------------------------------
# 1. 帧编解码（SPEC §4）
#    A5 5A | ver=0x01 | seq(4,LE) | ns(2,LE) | ch(1) | flags(1) | payload(ns*2,LE) | crc16(2,LE)
#    crc16: CCITT-FALSE, init 0xFFFF, poly 0x1021, 覆盖 ver..payload 末尾
# ---------------------------------------------------------------------------

class FrameError(Exception):
    pass


def crc16_ccitt(data):
    """CRC-16/CCITT-FALSE（init 0xFFFF, poly 0x1021, 无反射, 无 xorout）。"""
    crc = 0xFFFF
    for byte in data:
        crc ^= byte << 8
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ 0x1021) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc


@dataclass
class Frame:
    seq: int
    ns: int
    ch: int
    flags: int
    payload: bytes
    crc_ok: bool
    crc_recv: int
    crc_calc: int

    @property
    def values(self):
        n = len(self.payload) // 2
        if n == 0:
            return []
        return list(struct.unpack("<%dH" % n, self.payload[: n * 2]))

    @property
    def envelope(self):
        return bool(self.flags & 0x01)

    @property
    def trig_frame(self):
        return bool(self.flags & 0x02)

    @property
    def overflow(self):
        return bool(self.flags & 0x04)


def parse_frame(buf, off=0):
    """解析 off 处的一帧，返回 (Frame, next_off)。数据不全/帧头不对 ⇒ FrameError。"""
    if len(buf) < off + 12:
        raise FrameError("帧头不完整（<12 B）")
    if buf[off:off + 2] != SOF:
        raise FrameError("SOF 不是 A5 5A")
    if buf[off + 2] != FRAME_VER:
        raise FrameError("ver=0x%02X 不是 0x%02X" % (buf[off + 2], FRAME_VER))
    seq, ns, ch = struct.unpack("<IHB", buf[off + 3:off + 10])
    flags = buf[off + 10]
    if ns == 0 or ns > 4096:
        raise FrameError("ns=%d 越界（1..4096）" % ns)
    body_end = off + 11 + ns * 2
    crc_end = body_end + 2
    if len(buf) < crc_end:
        raise FrameError("帧不完整：需要 %d B，只有 %d B" % (crc_end - off, len(buf) - off))
    payload = buf[off + 11:body_end]
    crc_recv = struct.unpack("<H", buf[body_end:crc_end])[0]
    crc_calc = crc16_ccitt(buf[off + 2:body_end])
    return Frame(seq, ns, ch, flags, payload, crc_recv == crc_calc, crc_recv, crc_calc), crc_end


def scan_frames(buf, want=None):
    """在字节流里扫帧，返回 (frames, errors, consumed_off)。"""
    frames, errors, off = [], [], 0
    while True:
        if want is not None and len(frames) >= want:
            break
        idx = buf.find(SOF, off)
        if idx < 0:
            off = len(buf) if not frames else off
            break
        try:
            frame, off = parse_frame(buf, idx)
            frames.append(frame)
        except FrameError as exc:
            errors.append("offset %d: %s" % (idx, exc))
            off = idx + 1
    return frames, errors, off


# ---------------------------------------------------------------------------
# 2. 传输抽象：fake / serial / jtag
# ---------------------------------------------------------------------------

class TransportError(RuntimeError):
    """传输层/BSP 级错误（打不开串口、没有 xsdb、帧读不出）——不是判据失败。"""


class SkipCheck(Exception):
    """判据在当前传输/版本下无法判定 ⇒ SKIP（带原因）。"""


def _try_send(t, cmd):
    """尽力发一条命令：回放式传输里没有这一节就跳过，**不让整条判据变 SKIP**。

    为什么需要（2026-11-29 上板后）：`STOP` 这类命令是"顺手收尾/清场"用的，
    真板抓包里不一定有；而它在 `PRE` 之前还会**帮倒忙** —— `STOP` 把 GCTL.RUN
    清 0，FIFO 不再进新样本，紧接着的 `PRE n` 抽干缓冲就 `ERR 503 fifo_timeout`
    （上板实测：PRE 8 只出 1 帧）。所以凡是"可选的清场命令"都走这里。
    """
    try:
        return t.send(cmd)
    except SkipCheck:
        return ""


class Transport:
    name = "abstract"
    supports_frames = True

    def send(self, cmd):
        raise NotImplementedError

    def read_frames(self, count, timeout=5.0):
        raise NotImplementedError

    def rewind(self):
        """把"离线回放"游标拨回开头。

        为什么需要：同一份日志会被**跑两遍**（`t_batch1` 的 checks 里就有 3/8/10，
        内联 22 项里又有这 3 条）。回放式传输是有状态的（读一条少一条），
        不拨回开头就会第二遍读到空、把好证据判成 FAIL。
        活链路（fake/serial/jtag）是 no-op：它们没有"开头"这回事。
        """
        return None

    def close(self):
        pass

    def describe(self):
        return self.name


class FakeTransport(Transport):
    """离线假设备：按 SPEC §3/§4 应答，默认出一帧正常的锯齿波。

    它的唯一用途是让判定逻辑、协议解析、复位流程能在没有板子的情况下跑起来；
    `--transport fake` 的 PASS **不是**上板结论（见 README）。
    faults 供 --selftest 注入错误，证明"坏数据确实会被判 FAIL"；
    `pl_down` 让 PLCHK 回 `# ERR 500 pl_not_ready`，用来验证"PL 未就绪 ⇒ 数据类判据 SKIP"。
    """

    name = "fake"

    def __init__(self, faults=(), fclk=FCLK_JTAG_HZ):
        self.faults = set(faults)
        self.fclk = fclk
        self.rate = 1
        self.ns = FULL_NS
        self.ch = 0
        self.trg = 0
        self.lvl = 2048
        self.env = 0
        self.prod = 0
        self.seq = 0
        self.cnt = 0
        self.sent = []

    # ---- 文本命令 ----
    def send(self, cmd):
        cmd = cmd.strip()
        self.sent.append(cmd)
        toks = cmd.upper().split()
        if not toks:
            return "# ERR 1 empty"
        op = toks[0]

        if op == "STOP":
            self.prod = 0
            return "# OK STOP"
        if op == "PROD":
            self.prod = int(toks[1], 0)
            return "# OK PROD %d" % self.prod
        if op == "DAC":
            return "# OK DAC %d" % int(toks[1], 0)
        if op == "AWG":
            # v1 固件 fn_awg 直接返回未实现（编码待 docs/寄存器表_v1，不猜编码）——假设备照做
            return "# ERR 4 not_impl (AWG encoding pending docs/regmap_v1)"
        if op == "FMT":
            self.fmt = int(toks[1], 0)
            return "# OK FMT %d" % self.fmt
        if op == "LVL":
            self.lvl = int(toks[1], 0)
            return "# OK LVL %d" % self.lvl
        if op == "TRG":
            self.trg = int(toks[1], 0)
            return "# OK TRG %d" % self.trg
        if op == "EDGE":
            return "# OK EDGE rising" if toks[1] in ("R", "RISING") else "# OK EDGE falling"
        if op == "RATE":
            self.rate = int(toks[1], 0)
            return "# OK RATE %d fs=%d" % (self.rate, self.fclk // FS_DIV // self.rate)
        if op == "NS":
            self.ns = int(toks[1], 0)
            return "# OK NS %d" % self.ns
        if op == "ENV":
            self.env = int(toks[1], 0)
            return "# OK ENV %d" % self.env
        if op == "CH":
            self.ch = int(toks[1], 0)
            return "# OK CH %d" % self.ch
        if op == "VER":
            return "# VER fw=0.1.0 bit=b0 xdc=v1"
        if op == "PLCHK":
            # 2026-11-29 固件形状：# PLCHK id=0x53434f50 ver=0x00010001 ok=1 cnt=.. st=0x.. lvl=..
            if "pl_down" in self.faults:
                return "# ERR 500 pl_not_ready id=0x00000000"
            return ("# PLCHK id=0x53434f50 ver=0x00010001 ok=1 cnt=%d st=0x00000004 lvl=%d"
                    % (self.cnt, max(self.ns // 4, 0)))
        if op == "PLCLK":
            # 第 16 条正式命令：只读 SLCR（FCLK0/LVL/RST），不碰 MMIO/AXI ⇒ 没有失败路径。
            # 形状照固件 fn_plclk：一行、8 位小写十六进制、act=0 才追加 warn=clkoff。
            if "clkoff" in self.faults:
                return ("# PLCLK clk=0x00003c01 act=0 div0=1 div1=60 sel=0 "
                        "lvl=0x00000000 rst=0x00000000 warn=clkoff")
            return ("# PLCLK clk=0x01000121 act=1 div0=33 div1=1 sel=0 "
                    "lvl=0x0000000f rst=0x00000000")
        if op == "STAT":
            fshw = 100_000 if "fshw" in self.faults else self.fclk // FS_DIV
            return ("# STAT fclk=%d fshw=%d fs=%d rate=%d ns=%d ch=%d trg=%d lvl=%d cnt=%d ovf=0 "
                    "run=%d env=%d fmt=%d dbg=0x00000004/%d"
                    % (self.fclk, fshw, fshw // max(self.rate, 1), self.rate, self.ns,
                       self.ch, self.trg, self.lvl, self.cnt, 1 if self.prod else 0,
                       self.env, 0, max(self.ns // 4, 0)))
        if op == "HELP":
            # 固件 fn_help 的形状：每条命令一行 `# HELP <NAME> <说明>`，再 3 行别名
            lines = ["# HELP %s ..." % name for name in CMD_NAMES]
            lines += ["# HELP %s (alias of %s)" % (name, target) for name, target in ALIAS_NAMES]
            return "\n".join(lines)
        # v1 命令集之外（SPEC §3 硬上限 16 条）：DDS / DACW / CALFS / BODE / FFT / THD /
        # CAL / AUTOCAL / WIFI / RVLOAD / FEATX / MEAS 全部不存在
        return "# ERR 2 unknown_cmd %s" % op

    # ---- 二进制帧 ----
    def _values(self, ns, k):
        """v1 的 DAC 只能写静态电平（`DAC 0..255`），`AWG` 未实现 ⇒ 帧内容恒定。

        判据不该依赖"帧内容会变"，所以假设备就出 DC；帧数/CRC/seq 仍然是真的。
        """
        return [1840] * ns

    def _frame_bytes(self, ns, k, flags=0):
        vals = self._values(ns, k)
        payload = struct.pack("<%dH" % ns, *vals)
        body = bytes([FRAME_VER]) + struct.pack("<IHB", k, ns, self.ch) + bytes([flags]) + payload
        raw = SOF + body + struct.pack("<H", crc16_ccitt(body))
        if "crc" in self.faults:
            bad = bytearray(raw)
            bad[-3] ^= 0xFF                        # 破坏 payload 末字节 ⇒ CRC 对不上
            raw = bytes(bad)
        return raw

    def read_frames(self, count, timeout=5.0):
        if "no_frames" in self.faults:
            return []
        n = count - 1 if "pre_short" in self.faults else count
        buf = b""
        for _ in range(max(n, 0)):
            self.cnt += 1
            buf += self._frame_bytes(self.ns, self.seq)
            self.seq += 1
        frames, _errors, _off = scan_frames(buf, want=n)
        return frames

    def describe(self):
        return "fake（内置应答表，离线）" + (
            "" if not self.faults else " faults=%s" % ",".join(sorted(self.faults)))


class SerialTransport(Transport):
    """真实串口（pyserial 延迟到 __init__ 里 import：SPEC §5 不许模块加载时开串口）。

    H2：PS UART1 收方向坏死 ⇒ 命令应走 JTAG 邮箱；本传输把命令写串口，
    只在「PL UART / 修好的链路 / USB-TTL 直连」下可用。回复走 UART1 TX。
    """

    name = "serial"

    def __init__(self, port, baud=115200, timeout=2.0):
        if not port:
            raise TransportError("serial 传输需要 --port COMxx（H2：回复走 UART1 TX，历史是 COM13）")
        try:
            import serial  # 延迟 import
        except Exception as exc:  # pragma: no cover - 环境相关
            raise TransportError("serial 传输需要 pyserial：<python> -m pip install pyserial（%s）" % exc)
        self.port = port
        try:
            self._ser = serial.Serial(port, baud, timeout=timeout)
        except Exception as exc:
            raise TransportError(
                "打不开串口 %s：%s\n"
                "  检查：板子上电了吗？COM 号对吗（设备管理器）？有别的程序占着吗？"
                "没板子请用 --transport fake" % (port, exc))
        self._buf = b""

    def read_line(self, timeout=3.0):
        """读一条 `# ` 开头的回复；超时返回空串。"""
        deadline = time.time() + timeout
        while time.time() < deadline:
            raw = self._ser.readline()
            if not raw:
                continue
            line = raw.decode("utf-8", "replace").rstrip("\r\n")
            if line.startswith("#"):
                return line
        return ""

    def send(self, cmd):
        data = cmd.encode("ascii")
        if len(data) > MAX_CMD_BYTES:
            raise TransportError("命令 %r 超过 %d 字节上限（SPEC §3）" % (cmd, MAX_CMD_BYTES))
        self._ser.reset_input_buffer()
        self._ser.write(data + b"\n")
        self._ser.flush()
        line = self.read_line(3.0)
        if line:
            return line
        raise TransportError("命令 %r 没有回复（3 s 超时）" % cmd)

    def read_frames(self, count, timeout=8.0):
        deadline = time.time() + timeout
        frames = []
        while len(frames) < count and time.time() < deadline:
            chunk = self._ser.read(4096)
            if chunk:
                self._buf += chunk
            frames, _errors, off = scan_frames(self._buf, want=count)
            if off:
                self._buf = self._buf[off:]
        if not frames:
            raise TransportError(
                "%.1f s 内没收到任何合法帧。检查：FMT 1（v1 默认 0=CSV 档）、ENV 0、NS、PROD/PRE，"
                "以及波特率 115200 8N1" % timeout)
        return frames

    def close(self):
        try:
            self._ser.close()
        except Exception:
            pass

    def describe(self):
        return "serial %s @115200 8N1" % self.port


def find_xsdb():
    """找 xsdb(.bat)：$env:XSDB → PATH → 常见 Vivado 安装路径。"""
    candidates = []
    env = os.environ.get("XSDB")
    if env:
        candidates.append(env)
    for name in ("xsdb", "xsdb.bat"):
        hit = None
        for d in os.environ.get("PATH", "").split(os.pathsep):
            if not d:
                continue
            p = os.path.join(d, name)
            if os.path.isfile(p):
                hit = p
                break
        if hit:
            candidates.append(hit)
    for pattern in (r"C:\Xilinx\Vivado\*\bin\xsdb.bat",
                    r"D:\Xilinx\Vivado\*\bin\xsdb.bat",
                    r"D:\vivado\*\Vivado\bin\xsdb.bat",
                    r"D:\vivado\Vivado\bin\xsdb.bat",
                    r"C:\Program Files\Xilinx\Vivado\*\bin\xsdb.bat"):
        candidates.extend(sorted(glob.glob(pattern), reverse=True))
    for path in candidates:
        if path and os.path.isfile(path):
            return path
    return None


class JtagTransport(Transport):
    """JTAG 邮箱命令通道（H2 的官方绕行路径）。

    ★ 未实测：本机没有 xsdb、也没有板子，所以本类只保证"没装/没配时给出清晰错误"。
      信箱三符号地址在 11-22 里是每次从 `sw/build/ps/*.map` 现读的（写死过一次就踩坑），
      v1 的 map 还没有 ⇒ 必须用环境变量显式给：
        SCOPE_MAILBOX_LINE / SCOPE_MAILBOX_LEN / SCOPE_MAILBOX_REQ（十六进制或十进制）。
      回复走 UART1 TX ⇒ 必须同时给 --port 才能读到回复。
      二进制帧抓取依赖同一条 UART，本框架不实现 jtag 下的帧读取（判据会自动 SKIP）。
    """

    name = "jtag"
    supports_frames = False

    def __init__(self, port=None):
        self.xsdb = find_xsdb()
        if not self.xsdb:
            raise TransportError(
                "jtag 传输需要 xsdb，但没找到：设 $env:XSDB=<...\\xsdb.bat>，"
                "或把 Vivado 的 bin 加进 PATH。本机没装 Vivado ⇒ 只能用 --transport fake")
        missing = [k for k in ("SCOPE_MAILBOX_LINE", "SCOPE_MAILBOX_LEN", "SCOPE_MAILBOX_REQ")
                   if not os.environ.get(k)]
        if missing:
            raise TransportError(
                "jtag 传输缺邮箱地址：%s。三个地址要从 sw/build/ps/*.map 现读"
                "（g_jtag_line / g_jtag_len / g_jtag_req），用环境变量给出。" % ", ".join(missing))
        self.line = int(os.environ["SCOPE_MAILBOX_LINE"], 0)
        self.length = int(os.environ["SCOPE_MAILBOX_LEN"], 0)
        self.req = int(os.environ["SCOPE_MAILBOX_REQ"], 0)
        if not port:
            raise TransportError("jtag 传输还要 --port COMxx：命令进邮箱，回复从 UART1 TX 出来")
        self._reply = SerialTransport(port)

    def send(self, cmd):
        data = cmd.encode("ascii")
        if len(data) > MAX_CMD_BYTES:
            raise TransportError("命令 %r 超过 %d 字节上限（SPEC §3）" % (cmd, MAX_CMD_BYTES))
        words = [data[i:i + 4].ljust(4, b"\0") for i in range(0, len(data), 4)]
        tcl = ["connect", 'targets -set -filter {name =~ "*Cortex-A9*"}']
        for i, word in enumerate(words):
            tcl.append("mwr -force 0x%X 0x%08X" % (self.line + i * 4, int.from_bytes(word, "little")))
        tcl.append("mwr -force 0x%X %d" % (self.length, len(data)))
        tcl.append("mwr -force 0x%X 1" % self.req)          # 最后写，等于"提交"
        tcl.append("exit")
        script = os.path.join(_scratch_dir(), "jtag_mailbox.tcl")
        with open(script, "w", encoding="utf-8") as fh:
            fh.write("\n".join(tcl) + "\n")
        proc = subprocess.run([self.xsdb, script], capture_output=True, text=True, timeout=60)
        if proc.returncode != 0:
            raise TransportError("xsdb 执行失败（rc=%d）：%s"
                                 % (proc.returncode, (proc.stderr or proc.stdout).strip()[:400]))
        line = self._reply.read_line(3.0)
        if not line:
            raise TransportError("邮箱写入成功（xsdb rc=0），但 3 s 内 UART 上没有回复："
                                 "确认板子在跑、回复确实走 UART1 TX、COM 号没写错")
        return line

    def read_frames(self, count, timeout=5.0):
        raise TransportError("本框架的 jtag 传输不支持二进制帧抓取（帧走 UART1 TX，"
                             "需要第二条 pyserial 链路；用 --transport serial）")

    def close(self):
        self._reply.close()

    def describe(self):
        return "jtag via %s（邮箱 + UART 回复，未实测）" % os.path.basename(self.xsdb)


def _scratch_dir():
    import tempfile
    d = os.path.join(tempfile.gettempdir(), "ees331_diag")
    os.makedirs(d, exist_ok=True)
    return d


class ReplayTransport(Transport):
    """离线重放：把 `tools/probe.py --log` / `post_power.py --phase all` 抓到的会话当成一台"设备"。

    用途：**板子不在手边时**把已经抓下来的真实会话重新判一遍（改判据/改解析后不必再上板）。
    它只回放抓到的内容：日志里没有的命令返回空串（判据会按 SKIP 处理），CSV 帧会被重新编码成
    二进制帧喂给 read_frames，所以帧类判据也能跑。

    诚实性：`--transport replay` 的 PASS 只证明"这份日志通过了这套判据"，
    **不是**"板子现在通过"——README 与 print_header 里都会写明。
    """

    name = "replay"
    supports_frames = True
    can_send = False          # 只能读日志/抓包，不能下发 ⇒ reset_state 会整组 skip（不是 FAIL）

    SEC = re.compile(r"^\[([^\]]+)\]$")

    def __init__(self, path):
        if not path or not os.path.exists(path):
            raise TransportError("replay 传输需要 --replay-file <日志路径>")
        self.path = path
        self.sections = {}
        self.cursors = {}
        self.frames_done = {}
        cur = "__banner__"
        self.sections[cur] = []
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            for raw in f:
                line = raw.rstrip("\r\n")
                m = self.SEC.match(line.strip())
                if m:
                    cur = m.group(1).strip().upper()
                    self.sections.setdefault(cur, [])
                    continue
                self.sections[cur].append(line)
        for k in self.sections:
            self.cursors[k] = 0
            self.frames_done[k] = 0

    def _lines(self, cmd):
        return self.sections.get(cmd.strip().upper(), [])

    def send(self, cmd):
        key = cmd.strip().upper()
        if key not in self.sections:
            # 这份日志里根本没记录过这条命令 ⇒ 判据无法判定（不是 FAIL）。
            raise SkipCheck("replay 日志里没有 %r 的记录（抓日志时没发过这条命令）" % cmd.strip())
        lines = self._lines(key)
        i = self.cursors.get(key, 0)
        while i < len(lines):
            ln = lines[i].strip()
            i += 1
            if ln.startswith("#"):
                self.cursors[key] = i
                return ln
        self.cursors[key] = i
        return ""

    def read_frames(self, count, timeout=5.0):
        """把该小节里的 CAP CSV 行重新编成二进制帧，返回 scan_frames 的结果。"""
        key = None
        for k in ("CAP", "PRE"):
            if self.sections.get(k):
                key = k
                break
        if key is None:
            return []
        lines = self.sections[key]
        start = self.frames_done[key]
        buf = b""
        got = 0
        i = start
        while i < len(lines) and got < max(count, 0):
            ln = lines[i].strip()
            i += 1
            if not ln.upper().startswith("CAP "):
                continue
            try:
                toks = ln.split()
                seq = int(toks[1])
                vals = [int(x) for x in toks[3].split(",")] if len(toks) > 3 else []
            except (IndexError, ValueError):
                continue
            body = bytes([FRAME_VER]) + struct.pack("<IHB", seq, len(vals), 0) + bytes([0x00]) + \
                b"".join(struct.pack("<H", v & 0xFFFF) for v in vals)
            buf += SOF + body + struct.pack("<H", crc16_ccitt(body))
            got += 1
        self.frames_done[key] = i
        frames, _errors, _off = scan_frames(buf, want=got)
        return frames

    def describe(self):
        return "replay（离线重放 %s）" % os.path.basename(self.path)

    def rewind(self):
        for k in self.cursors:
            self.cursors[k] = 0
        for k in self.frames_done:
            self.frames_done[k] = 0


class RawCaptureTransport(Transport):
    """离线重放**原始抓包**：文本行与 FMT 1 二进制帧混在一起的真实串口字节流。

    为什么需要（2026-11-29 上板之后加的）：EES-331 的 PS UART1 **RX 是坏的**
    （RX 读回来是噪声，71k 假字节/s），命令只能靠 `tools/boot_script` 那一套、
    在 `dow` 与 `con` 之间把命令预置进 OCM 0x1F000 一次性下发。所以一份真实
    会话长得像：

        # BOOT scope_v1 ...            （文本 banner）
        [PLCHK]  # PLCHK id=... ok=1   （文本，逐命令分段）
        [PROD 1] <A5 5A 帧><A5 5A 帧>...  （二进制，FMT 1 连续出帧）

    `ReplayTransport` 只认文本 CSV 行，吃不下二进制段 ⇒ #8/#10 在**真板证据**
    上无法判定。这里直接扫字节：`[名字]` 切小节给 `send()`，`scan_frames()`
    扫 SOF 帧给 `read_frames()`，首行 `# SCAP bytes=/secs=/tbin=` 给 #7 算
    真实链路吞吐（字节数 ÷ 主机墙钟时长，不依赖板上的时基）。

    诚实性：`--transport raw` 的 PASS 只证明"**这份抓包**通过了判据"，
    **不是**"板子此刻通过"——和 replay 一样，print_header 会写明。
    """

    name = "raw"
    supports_frames = True
    can_send = False          # 只能读日志/抓包，不能下发 ⇒ reset_state 会整组 skip（不是 FAIL）

    # 小节标记：[NAME] 后面允许**空格**再换行（固件打的是 "[PLCHK]\r\n"，但手工
    # 整理的日志常有尾随空格），名字里允许空格（"FMT 1"/"PROD 1"）。
    HDR = re.compile(rb"\[([A-Za-z0-9][^\]\r\n]{0,30})\][ \t]*\r?\n")

    def __init__(self, path):
        if not path or not os.path.exists(path):
            raise TransportError("raw 传输需要 --replay-file <抓包路径>")
        low = path.lower()
        self.raw_path = path[:-4] + ".bin" if low.endswith(".txt") else path
        self.txt_path = path if low.endswith(".txt") else path[:-4] + ".txt"
        if not os.path.exists(self.raw_path):
            raise TransportError("raw 传输找不到二进制抓包：%s" % self.raw_path)
        with open(self.raw_path, "rb") as f:
            self.raw = f.read()
        self.meta = {}
        if os.path.exists(self.txt_path):
            with open(self.txt_path, "r", encoding="utf-8", errors="replace") as f:
                first = f.readline()
            if first.startswith("# SCAP"):
                # `cmds=` 的值里有空格（"FMT 1"），所以它以"到行尾"为准，
                # 其它 k=v 一律不含空格。别用一个 `split()` 把两者混着切。
                body, _, cmds = first.partition("cmds=")
                self.meta["cmds"] = cmds.strip()
                for tok in body.split()[2:]:
                    if "=" in tok:
                        k, v = tok.split("=", 1)
                        self.meta[k] = v
        self.sections = {}
        self.cursors = {}
        # 名字归一化必须与 send() 一致（连续空白压成一个空格、转大写），
        # 否则 `[PROD  1]`（双空格）永远匹配不上 `send("PROD 1")`。
        marks = [(m.start(), m.end(),
                  " ".join(m.group(1).decode("ascii", "replace").split()).upper())
                 for m in self.HDR.finditer(self.raw)]
        self.sections["__banner__"] = self._text(0, marks[0][0] if marks else len(self.raw))
        for i, (_s, e, name) in enumerate(marks):
            end = marks[i + 1][0] if i + 1 < len(marks) else len(self.raw)
            self.sections.setdefault(name, []).extend(self._text(e, end))
        for k in self.sections:
            self.cursors[k] = 0
        self._frames = None
        self._frame_ends = None
        self._scan_errors = None
        self._frame_idx = 0
        # 上一次 read_frames() 窗口里"线上坏帧"的条数（结构坏 = parse_frame 抛错）。
        # c08/c10 必须看它：只数好帧会把"线上夹着坏帧"判成 PASS。
        self.window_errors = 0
        self.window_error_msgs = []

    def _text(self, lo, hi):
        blob = self.raw[lo:hi]
        return [ln.strip("\r") for ln in blob.decode("ascii", "replace").split("\n")]

    def send(self, cmd):
        key = " ".join(cmd.split()).upper()
        if key not in self.sections:
            raise SkipCheck("raw 抓包里没有 [%s] 段（抓的时候没下发过这条命令）" % key)
        lines = self.sections[key]
        i = self.cursors.get(key, 0)
        while i < len(lines):
            ln = lines[i].strip()
            i += 1
            # 二进制段会被解成乱码行，只认以 # 开头的回包行
            if ln.startswith("#"):
                self.cursors[key] = i
                return ln
        self.cursors[key] = i
        return ""

    def _scan(self):
        """扫一遍抓包，留下每帧的**结束偏移**和坏帧位置。

        不直接用 `scan_frames()` 的原因：它把 errors 丢掉、也不给每帧结束偏移，
        于是"线上坏了一帧"和"根本没发那一帧"没法区分。这里自己走一遍。
        """
        if self._frames is not None:
            return
        frames, ends, errs = [], [], []
        off = 0
        while True:
            idx = self.raw.find(SOF, off)
            if idx < 0:
                break
            try:
                frame, off = parse_frame(self.raw, idx)
                frames.append(frame)
                ends.append(off)
            except FrameError as exc:
                errs.append((idx, str(exc)))
                off = idx + 1
        self._frames = frames
        self._frame_ends = ends
        self._scan_errors = errs

    def read_frames(self, count, timeout=5.0):
        self._scan()
        lo = self._frame_idx
        hi = lo + max(count, 0)
        got = self._frames[lo:hi]
        self._frame_idx = hi
        # 本次窗口覆盖 [上帧结束, 末帧结束) —— 落在这里面的坏帧要报给判据
        start_off = self._frame_ends[lo - 1] if lo > 0 else 0
        end_off = self._frame_ends[hi - 1] if (hi - 1) < len(self._frame_ends) else len(self.raw)
        self.window_error_msgs = [m for (o, m) in (self._scan_errors or [])
                                  if start_off <= o < end_off]
        self.window_errors = len(self.window_error_msgs)
        return got

    def rewind(self):
        """每跑一组判据就从头回放（见 Transport.rewind 的说明）。"""
        for k in self.cursors:
            self.cursors[k] = 0
        self._frame_idx = 0
        self.window_errors = 0
        self.window_error_msgs = []

    def link_stats(self):
        """真实链路吞吐：**二进制出帧那一段**的字节数 ÷ 同一段的主机墙钟时长。

        口径要说清（否则数字很好看但没意义）：
          · 起点 = 第一个 SOF 字节；终点 = **最后一帧的结束偏移**（不是文件末尾 ——
            尾部的 `[STOP]`/`[PROD 1]` 回显是文本，混进来会把吞吐抬高）；
          · 时长 = `secs - tbin`（主机墙钟，抓包脚本记的），`tbin=0` 也合法
            （第一帧就在抓包起点）；只有 `secs<=0` 或与 `tbin` 矛盾时才判"没有元数据"。
        """
        secs = float(self.meta.get("secs", "0") or 0)
        if secs <= 0:
            return None
        try:
            tbin = float(self.meta.get("tbin", "0") or 0)
        except ValueError:
            tbin = 0.0
        if not (0.0 <= tbin < secs):
            tbin = 0.0
        self._scan()
        if not self._frame_ends:
            return None
        first = self.raw.find(SOF)
        if first < 0:
            return None
        nbytes = self._frame_ends[-1] - first
        dur = secs - tbin
        if nbytes <= 0 or dur <= 0:
            return None
        return nbytes / 1024.0 / dur

    def describe(self):
        return "raw（离线重放原始抓包 %s，%d B，secs=%s）" % (
            os.path.basename(self.raw_path), len(self.raw), self.meta.get("secs", "?"))


def get_transport(kind, port=None, replay_file=None):
    """按名字造传输；fake 可离线跑，serial/jtag 缺依赖或缺板时抛 TransportError。"""
    kind = (kind or "fake").lower()
    if kind == "fake":
        return FakeTransport()
    if kind == "serial":
        return SerialTransport(port)
    if kind == "jtag":
        return JtagTransport(port)
    if kind == "replay":
        return ReplayTransport(replay_file)
    if kind == "raw":
        return RawCaptureTransport(replay_file)
    raise TransportError("未知传输 %r（只有 fake / serial / jtag / replay / raw）" % kind)


# ---------------------------------------------------------------------------
# 3. 小工具：回复字段、周期计数、频率换算
# ---------------------------------------------------------------------------

def parse_kv(reply):
    """'# STAT k=v k=v' → {'k': 'v'}。"""
    out = {}
    for tok in reply.split():
        if "=" in tok:
            key, _, val = tok.partition("=")
            out[key] = val
    return out


def count_periods(values):
    """数一帧里穿过中值（(min+max)/2）的上升次数 = 完整周期数。

    先确认 min/max 差得开（≥8 counts），否则返回 0（DC/平线）。
    这是 `t_m3.py` 的 `period_of()` 同一口径：从原始数据自己算，不信仪表的读数。
    """
    if not values:
        return 0
    lo, hi = min(values), max(values)
    if hi - lo < 8:
        return 0
    mid = (lo + hi) / 2.0
    count = 0
    prev = values[-1]
    for val in values:
        if prev < mid <= val:
            count += 1
        prev = val
    return count


def measure_hz(frames, fclk):
    """用帧内周期数换算频率：periods_per_frame * fs / ns。

    当前只有 #11（周期数）与将来 AWG 落地后的 #13 需要它；v1 判据表里没有启用它的条目，
    但 `--selftest` 会调用它自证算法（见 #11 的 SKIP 原因）。
    """
    hz = []
    for frame in frames:
        periods = count_periods(frame.values)
        if periods <= 0 or frame.ns <= 0:
            hz.append(0.0)
        else:
            hz.append(periods * (fclk / float(FS_DIV)) / frame.ns)
    return hz


def _fmt(values, fmt="%.1f", limit=8):
    return "[" + ", ".join(fmt % v for v in values[:limit]) + (
        "" if len(values) <= limit else ", ...") + "]"


# ---------------------------------------------------------------------------
# 4. 22 项内联判据（判据原文逐条照抄档案；impl 标记诚实）
# ---------------------------------------------------------------------------

@dataclass
class Criterion:
    cid: int
    title: str            # 档案「验收项」原文
    expect: str           # 档案「实测」原文
    impl: str             # "impl" | "skip"
    reason: str = ""      # skip 原因（必填）
    fn: object = None     # fn(transport, ctx) -> (ok, detail)
    transports: tuple = ()  # 允许的传输名；空 = 全部
    needs_frames: bool = False
    needs_pl: bool = False  # 数据类判据：PLCHK 未 ok=1 时直接 SKIP（不 FAIL 成一片）


# ---- 可实现项 -------------------------------------------------------------

def c00_plchk(t, ctx):
    """前言判据：`PLCHK` 回 `ok=1`（PL 活着、SYS_ID 是 "SCOP"）。

    为什么放在所有数据类判据之前：PL 没配上 / 位流是旧的 / AXI 从口被复位按住时，
    `STAT` 会报 fshw=0、`PROD`/`PRE` 一帧都出不来 —— 那些症状不是"数据判据失败"，
    而是"板子还没到能判数据的状态"。所以这里判一次，失败就让下游 SKIP 并写原因，
    避免一次上板看到七八条红色 FAIL 却不知道根因在哪。

    成功形状（固件原文）：`# PLCHK id=0x53434f50 ver=0x00010001 ok=1 ...`
    失败形状：`# ERR 500 pl_not_ready id=0x........`
    """
    reply = t.send("PLCHK")
    if not reply.upper().startswith("# PLCHK"):
        if "pl_not_ready" in reply:
            return False, "PLCHK 回 %r ⇒ PL 未就绪：先查位流 / ps7_init / FCLK0，别急着看数据判据" % reply
        return False, ("PLCHK 没有正常回复：%r（固件可能不是带 PLCHK 的 v1 版，"
                       "或命令通道不通）" % reply)
    kv = parse_kv(reply)
    ident = kv.get("id", "?")
    ver = kv.get("ver", "?")
    if kv.get("ok") != "1":
        return False, "PLCHK 回 ok=%s（id=%s ver=%s）：PL 侧自检没过" % (kv.get("ok"), ident, ver)
    if ident.lower() != PL_SYS_ID_TEXT:
        return False, "PLCHK ok=1 但 id=%s ≠ 0x53434F50（读到别的位流窗口了？）" % ident
    return True, "PLCHK ok=1 id=%s ver=%s" % (ident, ver)


def c03_stat_fshw(t, ctx):
    """#3 STAT 报硬件采样率（`fshw` 是**实测值**，与理论 fclk/312 偏差 ≤2%）。

    2026-11-29 起固件的 `fshw=` 来自"两次读 idx40、200 ms 窗口"的真实测量，
    不再是 fclk/312 那个常量；同时固件自己用 2% 判 `fsbad=1`。
    所以判据也按 2% 判（旧的"±1 count"是拿理论值验理论值的循环论证，已作废），
    这样门禁口径与固件自报口径一致，不会互相打脸。
    """
    reply = t.send("STAT")
    if not reply.upper().startswith("# STAT"):
        return False, "STAT 回复不以 '# STAT' 开头：%r" % reply
    kv = parse_kv(reply)
    if "fclk" not in kv or "fshw" not in kv:
        return False, "STAT 缺 fclk/fshw 字段（SPEC §3 要求）：%r" % reply
    fclk, fshw = int(kv["fclk"]), int(kv["fshw"])
    expect = fclk / float(FS_DIV)
    tol = expect * FSHW_TOL_PCT / 100.0
    if abs(fshw - expect) > tol:
        return False, "fshw=%d 与 fclk/%d=%.2f 偏差 %.2f（%.2f%%），超 ±%.0f%%" % (
            fshw, FS_DIV, expect, abs(fshw - expect),
            abs(fshw - expect) * 100.0 / expect, FSHW_TOL_PCT)
    if "fs" in kv:
        # 固件的 fs= 是**理论值** fclk/(312*rate)（现算），不是 fshw/rate；
        # 实测 fshw 允许偏 2%，所以这里也按 2% 比，不能再用 ±1 count。
        rate = max(int(kv.get("rate", "1") or 1), 1)
        fs = int(kv["fs"])
        fs_expect = fclk / float(FS_DIV * rate)
        fs_tol = max(1.0, fs_expect * FSHW_TOL_PCT / 100.0)
        if abs(fs - fs_expect) > fs_tol:
            return False, "fs=%d 与理论 fclk/(312×%d)=%.2f 偏差 %.2f，超 ±%.0f%%" % (
                fs, rate, fs_expect, abs(fs - fs_expect), FSHW_TOL_PCT)
    detail = "fshw=%d fclk=%d fclk/%d=%.0f（偏 %.2f%%，容差 %.0f%%）" % (
        fshw, fclk, FS_DIV, expect, abs(fshw - expect) * 100.0 / expect, FSHW_TOL_PCT)
    if kv.get("fsbad") == "1":
        detail += "；固件同时报 fsbad=1（它按 fclk/(312×rate) 判，rate≠1 时也会置位）"
    if "dbg" in kv:
        detail += " dbg=%s" % kv["dbg"]
    return True, detail


def c08_prod1_crc(t, ctx):
    """#8 `PROD 1` 出帧 + CRC。"""
    t.send("FMT 1")   # v1 固件默认 FMT 0 = CSV 档；二进制档才是 SPEC §4 的帧
    t.send("ENV 0")
    t.send("NS %d" % FULL_NS)
    t.send("PROD 1")
    frames = t.read_frames(16, timeout=12.0)
    _try_send(t, "STOP")          # 收尾清场；没有这一节也不影响判定
    if len(frames) < 16:
        return False, "PROD 1 只收到 %d/16 帧" % len(frames)
    # 线上坏帧：结构坏到 parse_frame 都解析不出来的那些（replay/raw 才会报）。
    # 只数"好帧够 16"会把"线上夹着坏帧"判成 PASS —— 那不是诚实结论。
    nerr = getattr(t, "window_errors", 0)
    if nerr:
        return False, "这段帧流里有 %d 个解析不了的坏帧（首个：%s）" % (
            nerr, (getattr(t, "window_error_msgs", []) or ["?"])[0])
    bad = [f for f in frames if not f.crc_ok]
    if bad:
        first = bad[0]
        return False, "%d/16 帧 CRC 失败（首帧 seq=%d：收到 0x%04X，计算 0x%04X）" % (
            len(bad), first.seq, first.crc_recv, first.crc_calc)
    wrong = [f for f in frames if f.ns != FULL_NS or len(f.payload) != 2 * FULL_NS]
    if wrong:
        return False, "%d 帧长度不是 ns=%d（SPEC §4）" % (len(wrong), FULL_NS)
    seqs = [f.seq for f in frames]
    return True, "16 帧 crc ok, ns=%d, seq %d..%d" % (frames[0].ns, seqs[0], seqs[-1])


def c10_pre4(t, ctx):
    """#10 `PRE 4` 返回 4 帧。

    ★ 这里**不许**先发 `STOP`（2026-11-29 上板踩到）：`STOP` 把 GCTL.RUN 清 0，
    FIFO 不再进新样本，`PRE n` 抽干已有缓冲后立刻 `ERR 503 fifo_timeout`
    （实测 PRE 8 只出 1 帧）。要清场就在判据**之后**清。
    """
    _try_send(t, "STOP")
    t.send("FMT 1")
    t.send("ENV 0")
    t.send("NS %d" % FULL_NS)
    t.send("PRE 4")
    frames = t.read_frames(4, timeout=10.0)
    if len(frames) < 4:
        return False, "PRE 4 只返回 %d 帧" % len(frames)
    nerr = getattr(t, "window_errors", 0)
    if nerr:
        return False, "PRE 4 的帧流里有 %d 个解析不了的坏帧" % nerr
    bad = [f for f in frames if not f.crc_ok]
    if bad:
        return False, "PRE 4 有 %d/4 帧 CRC 失败" % len(bad)
    seqs = [f.seq for f in frames]
    if len(set(seqs)) != len(seqs):
        return False, "PRE 4 的 seq 有重复：%s（连续历史帧应各不相同）" % seqs
    return True, "4 帧 bad=0 seq=%s" % seqs


def c07_throughput(t, ctx):
    """#7 控制台吞吐 ≥6.5 KB/s。

    三种来源，口径都是"真实链路字节速率"：
      · serial：现场测（唯一能交互发命令的路径）
      · raw   ：抓包首行 `# SCAP bytes=/secs=/tbin=` 里主机墙钟记下的字节速率
      · fake/replay：没有物理时序 ⇒ SKIP（无意义，不许充数）
    """
    stats = getattr(t, "link_stats", None)
    if callable(stats):
        kbps = stats()
        if kbps is None:
            raise SkipCheck("这份 raw 抓包没有 # SCAP 元数据（抓包脚本未记录 bytes/secs/tbin）")
        if kbps < THROUGHPUT_FLOOR_KBPS:
            return False, "%.2f KB/s，低于 %.1f KB/s" % (kbps, THROUGHPUT_FLOOR_KBPS)
        return True, "%.2f KB/s（原始抓包：二进制段字节数 ÷ 主机墙钟，下限 %.1f KB/s）" % (
            kbps, THROUGHPUT_FLOOR_KBPS)

    t.send("STOP")
    t.send("FMT 1")   # v1 固件默认 0 = CSV 档；测吞吐必须走二进制档（SPEC §4）
    t.send("ENV 1")   # 预览档：每帧 256 个值 = 128 对 MIN/MAX（512 B payload），与档案 10.50 KB/s 同一档
    t.send("PROD 1")
    t0 = time.time()
    total = 0
    frames = 0
    try:
        while time.time() - t0 < 3.0:
            got = t.read_frames(4, timeout=3.0)
            if not got:
                break
            frames += len(got)
            total += sum(13 + len(f.payload) for f in got)
    finally:
        t.send("STOP")
    elapsed = max(time.time() - t0, 1e-6)
    kbps = total / 1024.0 / elapsed
    if kbps < THROUGHPUT_FLOOR_KBPS:
        return False, "%.2f KB/s (%.2f fps)，低于 %.1f KB/s" % (kbps, frames / elapsed, THROUGHPUT_FLOOR_KBPS)
    return True, "%.2f KB/s (%.2f fps)" % (kbps, frames / elapsed)


# ---------------------------------------------------------------------------
# 4c. v2 判据实现：从 STAT 的**尾部新字段**判断（v2.0 固件起才有）
# ---------------------------------------------------------------------------
# 设计约定：老抓包（v1 固件的 STAT 没有这些字段）不是"判据失败"，而是
# **SkipCheck** —— 那台固件根本没实现这个量。这样两份 v1 夹具的 PASS/SKIP 计数
# 保持原样，CI 里钉死的 PASS id 集合也不会因为"新增了判据"而误报。

def _stat_v2(t, n=8):
    """取一串 STAT 回包（按抓包/活链路的顺序），要求至少两行。"""
    series = _stat_series(t, n)
    if len(series) < 2:
        raise SkipCheck("STAT 回包少于 2 行（判据需要前后对比）")
    if any("duty" not in kv for kv in series):
        raise SkipCheck("STAT 没有 duty=/gap=/alm= 等 v2 尾部字段"
                        "（抓包来自 v1 固件，还没实现这些量）")
    return series


def _as_int(kv, key, default=None):
    v = kv.get(key)
    if v is None or v == "":
        return default
    try:
        return int(v)
    except ValueError:
        return default


def c05_stat_duty_gap(t, ctx):
    """#5 `STAT` 有 `duty=` / `gap=`（链路占空比与帧间空闲）。"""
    series = _stat_v2(t)
    for kv in series:
        duty = _as_int(kv, "duty", -1)
        gap = _as_int(kv, "gap", -1)
        if not (0 <= duty <= 100):
            return False, "duty=%r 不在 0..100（STAT: %s）" % (kv.get("duty"), _kv_brief(kv))
        if gap < 0:
            return False, "gap=%r 为负（STAT: %s）" % (kv.get("gap"), _kv_brief(kv))
    duties = [_as_int(kv, "duty", 0) for kv in series]
    gaps = [_as_int(kv, "gap", 0) for kv in series]
    return True, "duty=%s gap=%s（%d 行 STAT，全部可解析且在范围内）" % (
        duties, gaps, len(series))


def c09_prod_duty(t, ctx):
    """#9 `PROD 1`（连续出帧）时占空比 ≥50%。"""
    series = _stat_v2(t)
    duties = [_as_int(kv, "duty", 0) for kv in series]
    best = max(duties) if duties else 0
    if best < 50:
        return False, "整段抓包里最大 duty=%d%%，没有出现「连续出帧」的高占空比（duty=%s）" % (
            best, duties)
    return True, "最大 duty=%d%%（duty=%s）；连续出帧时链路接近跑满" % (best, duties)


def c16_alarm_triggered(t, ctx):
    """#16 越界触发报警：电平落在噪声带里时 `alm=1` 且 `almn>0`。"""
    series = _stat_v2(t)
    hits = [(kv.get("alm"), kv.get("almn")) for kv in series
            if _as_int(kv, "alm", 0) == 1 and _as_int(kv, "almn", 0) > 0]
    if not hits:
        return False, "没有一行 STAT 出现 alm=1 且 almn>0（alm/almn=%s）" % (
            [(kv.get("alm"), kv.get("almn")) for kv in series])
    return True, "出现 %d 行 alm=1 且 almn>0（首个 almn=%s）" % (len(hits), hits[0][1])


def c17_alarm_clearable(t, ctx):
    """#17 报警可关闭：一次 `LVL` 重装之后 `alm` 回到 0。"""
    series = _stat_v2(t)
    alms = [_as_int(kv, "alm", 0) for kv in series]
    if 1 not in alms:
        raise SkipCheck("抓包里没有 alm=1 的行，无从判「能不能关掉」（先给 #16 造一次报警）")
    last_one = max(i for i, a in enumerate(alms) if a == 1)
    after = [a for a in alms[last_one + 1:]]
    if not after:
        raise SkipCheck("alm=1 之后没有 STAT 行，判不了「关掉之后回没回 0」")
    if any(a != 0 for a in after):
        return False, "重装之后 alm 仍是 1（alm 序列=%s）" % alms
    return True, "alm 序列=%s：报过一次，重装后回到 0" % alms


def c18_pst_sticky(t, ctx):
    """#18 安全态计数存在（粘滞）：`pst` 单调不减且确实计过数。"""
    series = _stat_v2(t)
    pst = [_as_int(kv, "pst", None) for kv in series]
    if any(v is None for v in pst):
        return False, "有 STAT 行缺 pst=（pst=%s）" % pst
    if any(b < a for a, b in zip(pst, pst[1:])):
        return False, "pst 不是单调不减：%s（粘滞计数不该回头）" % pst
    if max(pst) == 0:
        return False, "pst 全程为 0：抓包里没有一次「不可信帧」（要么是空跑，要么计数没接）"
    return True, "pst=%s（单调不减，最大 %d）" % (pst, max(pst))


def c101_cnt64(t, ctx):
    """#101 `cnt64l == cnt`（64 位视图的低半段与硬件计数逐位一致）。"""
    series = _stat_series(t, 8)
    if len(series) < 1:
        raise SkipCheck("抓包里没有 STAT 回包")
    if any("cnt64l" not in kv for kv in series):
        raise SkipCheck("STAT 没有 cnt64l= 字段（v2.0 固件起才有 64 位视图）")
    bad = []
    for kv in series:
        cnt = _as_int(kv, "cnt", None)
        lo = _as_int(kv, "cnt64l", None)
        if cnt is None or lo is None or cnt != lo:
            bad.append((kv.get("cnt"), kv.get("cnt64l")))
    if bad:
        return False, "%d 行 cnt64l != cnt（首例 cnt/cnt64l=%s）" % (len(bad), bad[0])
    his = [_as_int(kv, "cnt64h", 0) for kv in series]
    return True, "%d 行全部 cnt64l == cnt，cnt64h=%s" % (len(series), his)


def _kv_brief(kv):
    keys = ("fclk", "fshw", "cnt", "lvl", "duty", "gap", "alm", "almn", "pst")
    return " ".join("%s=%s" % (k, kv[k]) for k in keys if k in kv)



# ---- 22 项总表 ------------------------------------------------------------
# 每条的 title/expect 是档案原文（照抄），impl/reason 是本框架对 v1 的诚实判定。

INLINE = (
    Criterion(1, "软核帧内特征与 ARM 完全一致（10 项，`t9_phase.py`）",
              "# FEATX mismatch=0 items=10 (min/max/sum/zc/zcf/zcl/above/almn/almf/trig)",
              "skip", "v1 命令集（SPEC §3，硬上限 16 条）没有 FEATX；软核特征块与 t9_phase.py 都不在 v1 交付范围"),
    Criterion(2, "`PROD 2` 自动打开 PL 块门控（软件影子）", "blk=1",
              "skip", "v1 没有寄存器读回命令，idx38 bit3 的软件影子无法观测；SPEC §3 的 STAT 字段集也不含 blk"),
    Criterion(3, "`STAT` 报硬件采样率（`fs = fclk/312`，不用弹 FIFO）",
              "fshw=115740 fclk=36111110 fclk/312=115740",
              "impl", fn=c03_stat_fshw, needs_pl=True),
    Criterion(4, "`PROD 2` 下 `CALFS` 被拒绝（保护软核的帧）",
              "# WARN PROD 2 下 FIFO 归软核，CALFS 会破坏它；看 STAT 的 f…",
              "skip", "`CALFS` 不在 v1 命令集（SPEC §3 明确 CAL/AUTOCAL 第二轮再加）"),
    Criterion(5, "`STAT` 有 `duty=` / `gap=`", "duty=4.7 gap=60",
              "impl", fn=c05_stat_duty_gap, transports=("raw", "replay"),
              reason="v2.0 固件把 duty=/gap= 追加在 STAT 尾部（SPEC_v2_增量 §1）；"
                     "老抓包没有这些字段 ⇒ SKIP，不是 FAIL"),
    Criterion(6, "`WIFI GAP 60` 生效", "gap=60",
              "skip", "`WIFI` 不在 v1（SPEC §3 禁止出现 WIFI），没有可写的 gap 入口"),
    Criterion(7, "控制台吞吐 ≥6.5 KB/s", "10.50 KB/s (5.18 fps), crc bad=0",
              "impl", fn=c07_throughput, transports=("serial", "raw"), needs_frames=True, needs_pl=True,
              reason="判据的输入是真实链路的字节流速率；fake 传输没有物理时序，测出来没有意义；"
                     "真板上 PS UART1 的 RX 是坏的（读回噪声），命令只能走 boot-script 预置，"
                     "所以真板证据只可能以 raw 抓包的形式存在（# SCAP 里带主机墙钟时长）"),
    Criterion(8, "`PROD 1` 出帧 + CRC", "16 帧 5.32 fps",
              "impl", fn=c08_prod1_crc, needs_frames=True, needs_pl=True),
    Criterion(9, "`PROD 1` 占空比 ≥50%", "duty=96.7",
              "impl", fn=c09_prod_duty, transports=("raw", "replay"),
              reason="同 #5 的口径，判「连续出帧期间最大 duty ≥ 50%」"),
    Criterion(10, "`PRE 4` 返回 4 帧", "4 帧 bad=0",
              "impl", fn=c10_pre4, needs_frames=True, needs_pl=True),
    Criterion(11, "每帧是完整三角波", "periods=256,256,256,256",
              "skip", "periods=256 的输入前提是 11-22 的默认锯齿 DAC（`DACW 0` = saw/full/no-offset/no-div）；"
                      "v1 没有 DACW，`DAC 0..255` 只能出静态电平，256 周期无法复现。周期计数算法已在"
                      "--selftest 里用合成 4 点/周期波形自证（能数出 256），等 v1 有波形发生器后再启用"),
    Criterion(12, "四帧内容不同（连续历史）", "首点 =[3186, 3184, 3185, 3186]",
              "skip", "v1 的 `AWG` 未实现（sw/ps/scope_v1.c:fn_awg 直接返回 ERR_NOT_IMPL，"
                      "编码待 docs/寄存器表_v1），DAC 只能写静态电平 ⇒ 四帧内容必然相同，"
                      "判据的输入前提不成立；`PRE 4` 的帧数与 seq 递增由 #10 判"),
    Criterion(13, "AWG 线性度 `F2000/F1000 ≈ 2.0`", "1017 Hz / 1920 Hz → 1.89",
              "skip", "v1 的 `AWG` 未实现（fn_awg → ERR_NOT_IMPL），给不出 F1000/F2000 两档输出；"
                      "等寄存器表定下 idx22 编码再启用（届时用 `count_periods` 从帧内自己算频率）"),
    Criterion(14, "`BODE` 返回 8 个频点", "8 点",
              "skip", "`BODE` 不在 v1（SPEC §3 禁止出现 BODE，第二轮再加）"),
    Criterion(15, "幅频单调滚降", "首点=80528 末点=5718",
              "skip", "依赖 `BODE`（#14），v1 没有"),
    Criterion(16, "越界触发报警", "alm=1 almn=133",
              "impl", fn=c16_alarm_triggered, transports=("raw", "replay"),
              reason="v2.0 固件在 STAT 尾部给 alm=/almn=（越界判定在固件侧，SPEC_v2_增量 §1）"),
    Criterion(17, "报警可关闭", "alm=0",
              "impl", fn=c17_alarm_clearable, transports=("raw", "replay"),
              reason="报警由 `LVL` 重装（写 ALM_CTL.clr）清掉，再看 alm 回 0"),
    Criterion(18, "安全态计数存在（粘滞）", "pst=0",
              "impl", fn=c18_pst_sticky, transports=("raw", "replay"),
              reason="pst = 「抓帧时 FIFO 已溢出」的累计帧数，粘滞不清（SPEC_v2_增量 §1）"),
    Criterion(19, "软核 magic 可见", "rv=53434f50",
              "skip", "v1 的 `VER` 只报 fw/bit/xdc 三件套（SPEC §3），rv/magic 属软核，不在 v1"),
    Criterion(20, "软核在发布帧（`plseq` 增长）", "plseq 5722 -> 6115（+393）",
              "skip", "plseq 是软核发布帧的序号，v1 没有软核发布通路，也没有该字段"),
    Criterion(21, "`PROD 2` 帧里有真实数据（非 0 平线）", "22 帧 峰峰=3178 均值=1839 period=40.0",
              "skip", "同 #12：v1 的 `AWG` 未实现、DAC 只能写静态电平 ⇒ 帧是平线，"
                      "`PROD 2` 的帧数与 CRC 由 #8/#10 同一套收发通路覆盖；峰峰/周期要等波形发生器落地"),
    Criterion(22, "`RVLOAD` 写 IROM 后新程序在跑（`FEATVER`）", "featver=0x46540001",
              "skip", "`RVLOAD` 不在 v1（SPEC §3 明确 RVLOAD 第二轮再加），没有热加载通路"),
)

INLINE_BY_ID = {c.cid: c for c in INLINE}

# PLCHK 前置判据（不属于档案的 22 项；它是"能不能开始判数据"的闸门，单独一组）
PL_PRECHECK = Criterion(
    0, "PLCHK 前置：PL 就绪（`id=0x53434F50` 且 `ok=1`）",
    "# PLCHK id=0x53434f50 ver=0x00010001 ok=1",
    "impl", fn=c00_plchk,
    reason="PLCHK 是 2026-11-29 固件新增命令（16 条命令表里的第 4 条）；它是所有数据类判据的输入前提")

# 附加不变量判据（来自 01_现状与不变量 §2.10，不属于那 22 项，单独一组更诚实）
INVARIANTS = (
    Criterion(101, "`cnt64l == cnt`（低半段逐拍跟硬件一致）", "—（档案 §2.10 要求，无实测值）",
              "impl", fn=c101_cnt64, transports=("raw", "replay"),
              reason="v2.0 固件把 cnt64l 定义为「与同一次 STAT 的 cnt 逐位相等」，"
                     "cnt64h 数 idx40 的回绕（SPEC_v2_增量 §1）"),
)


# ---------------------------------------------------------------------------
# 4b. v1 原生判据（**不在**档案那 22 项内）
# ---------------------------------------------------------------------------
# 为什么单独一组：22 项是丢失项目的功能集，v1 有 18 项永远判不了（见 §7.6 的对照表）。
# 但 v1 **自己**也有必须守住的承诺（触发链路真的在跑、抽点真的不改变转换率），
# 这些在档案里根本没写，所以既不能算进 22 项，也不该没有门禁。这里单开一组，
# 明确标注"v1 原生"，不冒充档案判据。
# 判定来源：真板抓包（`--transport raw`）。活链路暂时发不出命令（PS UART1 RX 坏死），
# 所以这一组只在回放抓包上判定 —— 这是传输能力的限制，不是判据的缺陷。

def _plchk_series(t, n=6):
    """把抓包里连续的 `# PLCHK` 回包依次取出来。

    ★ 先 `rewind()`：回放式传输的游标是**有状态**的，前一条判据读走的行不会
    回来；不拨回开头的话，第二条依赖同一批回包的判据只会看到空（上板实测：
    #5 读完 STAT 游标，#9/#16/#17/#18 全变成 "STAT 回包少于 2 行"）。
    活链路上 `rewind()` 是 no-op，所以这行对 serial/jtag 没有副作用。
    """
    t.rewind()
    out = []
    for _ in range(n):
        reply = t.send("PLCHK")
        if not reply:
            break
        if not reply.upper().startswith("# PLCHK"):
            raise SkipCheck("PLCHK 回包形状不对：%r" % reply)
        out.append(parse_kv(reply))
    return out


def _stat_series(t, n=6):
    t.rewind()      # 同上：每条判据各自从头读一遍抓包
    out = []
    for _ in range(n):
        reply = t.send("STAT")
        if not reply:
            break
        if not reply.upper().startswith("# STAT"):
            raise SkipCheck("STAT 回包形状不对：%r" % reply)
        out.append(parse_kv(reply))
    return out


def c102_trigger_chain(t, ctx):
    """v1 原生：触发链路在硬件里真的跑（TRIG_CNT 涨、关掉就停）。

    为什么需要它：`TRG`/`LVL`/`EDGE` 写完到底有没有进到 PL，v1 **没有任何命令**
    能看见 —— `STAT trg=` 只是软件影子。2026-11-29 给 `PLCHK` 追加了
    `trig=`(idx45) 与 `tcnt=`(idx46) 才第一次有观测口。判据就是拿这个窗口：
    抓包里应当有"触发开 → 涨 → 触发关 → 不涨"的连续 PLCHK 记录。
    """
    series = _plchk_series(t)
    if len(series) < 3:
        raise SkipCheck("抓包里 PLCHK 少于 3 次（需要'触发中/关触发后'的连续记录）")
    if any("tcnt" not in kv for kv in series):
        raise SkipCheck("PLCHK 没有 tcnt= 字段（固件早于 2026-11-29 的 PLCHK 扩展）")
    tcnt = [int(kv["tcnt"]) for kv in series]
    grew = [b - a for a, b in zip(tcnt, tcnt[1:])]
    peak = max(grew)
    if peak < 50:
        return False, "开触发的那一秒里 TRIG_CNT 只涨了 %d（tcnt=%s）：触发链路没在跑" % (
            peak, tcnt)
    # 关触发后的残量：**不是 0 才正常**。文字通道里 `PLCHK` 的采样发生在回包开头，
    # 而 `TRG 0` 要等这条回包发完（~90 字符 ≈ 8 ms）才执行，中间仍在触发。
    # 上板实测 980 → 991（+11，约 11 ms 的量）。所以判据是"残量 << 开触发时的增长"，
    # 容差取 max(20, peak/10)：既能放过这条通道开销，又能抓住"根本没关掉"（残量≈peak）。
    resid = grew[-1]
    tol = max(20, peak // 10)
    if resid > tol:
        return False, "关触发之后 TRIG_CNT 还在涨：+%d（tcnt=%s，开触发时 +%d/s，容差 %d）" % (
            resid, tcnt, peak, tol)
    trig = [kv.get("trig", "?") for kv in series]
    return True, "tcnt=%s（Δ=%s；关触发后残 +%d ≤ 容差 %d），trig=%s" % (
        tcnt, grew, resid, tol, trig)


def c103_rate_decimation(t, ctx):
    """v1 原生：RATE_DIV 只抽点，不改变转换率。

    为什么必须钉住：idx40 数的是**转换次数**，抽点发生在"转换 → FIFO"之间，
    所以 `fshw` 与 rate 无关、`fs` 才随 rate 缩小。以前固件把 rate 乘进 fsbad
    判据里，rate=2 会报一个 100% 的假偏差 —— 上板当场撞到（2026-11-29）。
    这条判据就是那个 bug 的回归钉子：抓包里 rate=1 与 rate>1 的两次 STAT 必须
    同时满足 fshw 不漂、fs 按 rate 缩、且**不许**出现 fsbad。
    """
    series = _stat_series(t)
    if len(series) < 2:
        raise SkipCheck("抓包里 STAT 少于 2 次（需要 rate=1 与 rate>1 各一次）")
    base = next((kv for kv in series if int(kv.get("rate", "1")) == 1), None)
    other = next((kv for kv in series if int(kv.get("rate", "1")) > 1), None)
    if base is None or other is None:
        raise SkipCheck("抓包里没有 rate=1 与 rate>1 的对照（有 %s）"
                        % [kv.get("rate") for kv in series])
    f1, f2 = int(base["fshw"]), int(other["fshw"])
    if f1 <= 0 or f2 <= 0:
        raise SkipCheck("抓包里的 fshw=0（抓的时候还没测到速率）")
    tol = f1 * FSHW_TOL_PCT / 100.0
    if abs(f2 - f1) > tol:
        return False, "fshw 随 rate 变了：rate=%s→%d，rate=%s→%d（抽点不该改转换率）" % (
            base.get("rate"), f1, other.get("rate"), f2)
    fclk = int(other.get("fclk", "0") or 0)
    rate = int(other["rate"])
    if fclk > 0 and "fs" in other:
        want = fclk / float(FS_DIV * rate)
        got = int(other["fs"])
        if abs(got - want) > max(1.0, want * FSHW_TOL_PCT / 100.0):
            return False, "rate=%d 时 fs=%d，与 fclk/(%d×%d)=%.0f 不符" % (
                rate, got, FS_DIV, rate, want)
    bad = [kv.get("rate") for kv in (base, other) if kv.get("fsbad") == "1"]
    if bad:
        return False, "rate=%s 时报了 fsbad=1（把 rate 乘进判据的老 bug）" % bad
    return True, "fshw %d→%d（rate %s→%s，不随抽点变），fs %s→%s（按 rate 缩小），无 fsbad" % (
        f1, f2, base.get("rate"), other.get("rate"), base.get("fs"), other.get("fs"))


V1_NATIVE = (
    Criterion(102, "触发链路：开触发后 `TRIG_CNT` 增长、关触发后停止（idx45/46）",
              "tcnt 增长 Δ>0，关触发后 Δ=0",
              "impl", fn=c102_trigger_chain, transports=("raw", "replay"),
              reason="v1 原生判据（不在档案 22 项内）；活链路发不出命令，只能在真板抓包上判定"),
    Criterion(103, "`RATE` 抽点不改变转换率（`fshw` 不随 rate 漂、`fs` 按 rate 缩）",
              "fshw 两次相差 <=2%，fs = fclk/(312×rate)，无 fsbad",
              "impl", fn=c103_rate_decimation, transports=("raw", "replay"),
              reason="v1 原生判据（不在档案 22 项内）；钉 2026-11-29 修掉的'把 rate 乘进 fsbad' bug"),
)


# ---------------------------------------------------------------------------
# 5. 9 套回归（套件名与通过数照抄档案；逐项判据原文未幸存，只复现可复用的子集）
# ---------------------------------------------------------------------------

@dataclass
class Suite:
    name: str
    archive_total: int          # 档案里的通过数
    archive_note: str           # 档案里的摘要原文
    checks: tuple = ()          # 本框架能复现的内联判据 id
    gap_reason: str = ""        # 不可复现部分的原因


SUITES = (
    Suite("t_batch1", 38, "== t_batch1: 38 PASS / 0 FAIL ==",
          (3, 8, 10),
          "档案只留了套件汇总（38 PASS），逐项判据原文随原文件丢失；"
          "本框架只复用内联表里与之同源的 3 条，其余 35 项无法复现"
          "（其中 #12/#21 这一类的输入前提要 v1 有波形发生器）"),
    Suite("t_batch2", 17, "== t_batch2: 17 PASS / 0 FAIL ==",
          (),
          "逐项判据原文缺失，且 t_batch2 的历史判据依赖 `PROD 2` 真实数据 / MEAS / WIFI："
          "v1 的 AWG 未实现（帧只能是平线）、MEAS 与 WIFI 也不在命令集 ⇒ 17 项无一条可在 v1 判定"),
    Suite("t_fft", 5, "== t_fft: 5 PASS / 0 FAIL ==",
          (),
          "`FFT` 不在 v1 命令集（SPEC §3 禁止出现 FFT）；该套件整体不可执行"),
    Suite("t_m3", 9, "[TM3] status=PASS (9 pass / 0 fail)",
          (),
          "M3 的 9 项围绕 `DACW`/`SINE`/形状/分频/占空比这一族命令，v1 只留了 `AWG` 且 `fn_awg` 返回"
          " ERR_NOT_IMPL（编码待寄存器表）⇒ 9 项在 v1 无对应命令，一条也判不了"),
    Suite("t_bode", 6, "[TBODE] status=PASS (6 pass / 0 fail)",
          (),
          "`BODE` 不在 v1（SPEC §3 禁止）；该套件整体不可执行"),
    Suite("t_meas", 7, "[TMEAS] status=PASS (7 pass / 0 fail)",
          (),
          "`MEAS`（vpp/过零）不在 v1 命令集；该套件整体不可执行"),
    Suite("t_cal", 6, "[TCAL] status=PASS (6 pass / 0 fail)",
          (),
          "`CAL`/`AUTOCAL` 不在 v1（SPEC §3 禁止）；逐通道标定要外部标准源，v1 也没有标定槽"),
    Suite("t6_gui", 1, "rc=0",
          (),
          "t6_gui 是 GUI 自动测试（rc=0）；GUI 不在 v1 交付范围（SPEC §0：PC 伴生软件另行交付）"),
    Suite("t09_thd_offline", 4, "== t09_thd_offline: 4 PASS / 0 FAIL ==",
          (),
          "`THD` 不在 v1（SPEC §3 禁止）；且离线 THD 依赖 t09 记录链路，v1 无该数据源"),
)


# ---------------------------------------------------------------------------
# 6. 执行 / 判定 / 报告
# ---------------------------------------------------------------------------

@dataclass
class Result:
    cid: int
    status: str
    detail: str
    criterion: object = None


@dataclass
class Group:
    name: str
    results: list = field(default_factory=list)
    archive_total: int = 0
    archive_note: str = ""
    reset_line: str = ""

    def counts(self):
        n_pass = sum(1 for r in self.results if r.status == PASS)
        n_skip = sum(1 for r in self.results if r.status == SKIP)
        n_fail = sum(1 for r in self.results if r.status == FAIL)
        return n_pass, n_skip, n_fail

    def verdict(self):
        n_pass, n_skip, n_fail = self.counts()
        if n_fail:
            return FAIL
        if n_pass == 0 or n_skip:
            return SKIP
        return PASS

    def line(self):
        n_pass, n_skip, n_fail = self.counts()
        return "== %s: %d PASS / %d SKIP / %d FAIL ==" % (self.name, n_pass, n_skip, n_fail)


def run_one(criterion, transport, ctx):
    if criterion.impl != "impl":
        return Result(criterion.cid, SKIP, criterion.reason, criterion)
    if criterion.needs_pl and not ctx.get("pl_ready", True):
        # PL 未就绪时别把下游数据判据刷成一片 FAIL：根因在 PLCHK，SKIP 并写明。
        return Result(criterion.cid, SKIP,
                      "PL 未就绪 ⇒ 数据类判据 SKIP；%s"
                      % ctx.get("pl_detail", "未执行 PLCHK"), criterion)
    if criterion.needs_frames and not transport.supports_frames:
        return Result(criterion.cid, SKIP, "jtag 传输不支持二进制帧抓取（帧走 UART1 TX，需第二条链路）", criterion)
    if criterion.transports and transport.name not in criterion.transports:
        if criterion.reason:
            return Result(criterion.cid, SKIP, criterion.reason, criterion)
        return Result(criterion.cid, SKIP, "本判据只在 %s 传输下有输入" % "/".join(criterion.transports), criterion)
    try:
        ok, detail = criterion.fn(transport, ctx)
    except SkipCheck as exc:
        return Result(criterion.cid, SKIP, str(exc), criterion)
    except TransportError as exc:
        return Result(criterion.cid, FAIL, "传输错误：%s" % exc, criterion)
    except Exception as exc:  # 判据自身的 bug 也要看得见，不能吞掉
        return Result(criterion.cid, FAIL, "判据执行异常：%r" % exc, criterion)
    return Result(criterion.cid, PASS if ok else FAIL, detail, criterion)


def print_result(result):
    mark = result.status.ljust(4)
    cid = "#%d" % result.cid if result.criterion is not None else "   "
    title = result.criterion.title if result.criterion is not None else ""
    print("  [%s] %-4s %s" % (mark, cid, title))
    if result.detail:
        print("           %s" % result.detail)


def run_inline(transport, ctx, out=sys.stdout):
    group = Group("inline", archive_total=len(INLINE))
    transport.rewind()
    for criterion in INLINE:
        result = run_one(criterion, transport, ctx)
        group.results.append(result)
        print_result(result)
    print(group.line())
    return group


def run_suite(suite, transport, ctx, profile):
    group = Group(suite.name, archive_total=suite.archive_total, archive_note=suite.archive_note)
    transport.rewind()
    reset = reset_state.perform(transport, profile=profile, quiet=True)
    group.reset_line = reset.summary()
    print("== %s:reset: %s  %s ==" % (suite.name, PASS if reset.ok else FAIL, reset.summary()))
    for cid in suite.checks:
        result = run_one(INLINE_BY_ID[cid], transport, ctx)
        group.results.append(result)
        print_result(result)
    covered = len(suite.checks)
    uncovered = max(suite.archive_total - covered, 0)
    if uncovered:
        group.results.extend(Result(-covered - i, SKIP, suite.gap_reason) for i in range(uncovered))
        print("  [SKIP] 未覆盖 %d 项：%s" % (uncovered, suite.gap_reason))
    print(group.line())
    return group


def print_header(transport, profile, ctx):
    print("=" * 78)
    print("EES331 v1 accept gate —— 1 条 PLCHK 前置 + 9 套回归 + %d 项内联判据" % len(INLINE))
    print("传输  : %s" % transport.describe())
    print("复位  : profile=%s（%d 条）" % (profile, len(reset_state.RESET_COMMANDS)))
    print("fclk  : %d Hz（H1，JTAG 启动）；fs = fclk/%d = %d Sa/s"
          % (ctx["fclk"], FS_DIV, ctx["fclk"] // FS_DIV))
    if transport.name == "fake":
        print("!! fake 传输：下面所有 PASS 只证明判定逻辑可执行，**不构成上板验收结论**。")
        print("!! 上板结论必须用 --transport serial --port COMxx 重跑。")
    print("=" * 78)


def print_summary(groups, transport):
    print("")
    print("=" * 78)
    print("%-16s %5s %5s %5s  %-6s %s" % ("分组", "PASS", "SKIP", "FAIL", "判定", "档案"))
    print("-" * 78)
    total = [0, 0, 0]
    for group in groups:
        n_pass, n_skip, n_fail = group.counts()
        total[0] += n_pass
        total[1] += n_skip
        total[2] += n_fail
        print("%-16s %5d %5d %5d  %-6s %s"
              % (group.name, n_pass, n_skip, n_fail, group.verdict(), group.archive_note))
    print("-" * 78)
    print("%-16s %5d %5d %5d  %-6s" % ("合计", total[0], total[1], total[2],
                                       FAIL if total[2] else (SKIP if total[1] else PASS)))
    print("=" * 78)
    if transport.name == "fake":
        print("提醒：本次是 fake 传输，SKIP/PASS 都不是上板证据（SPEC §6 只要求 --selftest 退出码 0）。")
    if total[2]:
        print("结论：有 %d 项 FAIL —— 退出码 1。" % total[2])
    else:
        print("结论：无 FAIL（%d PASS / %d SKIP）—— 退出码 0；SKIP 项的原因见上面逐条输出。" % (total[0], total[1]))
    return total


# ---------------------------------------------------------------------------
# 7. --selftest：证明"判定逻辑本身正确"（含故意注入坏帧）
# ---------------------------------------------------------------------------

def _stub_transport(reply):
    class Stub(Transport):
        name = "serial"

        def send(self, cmd):
            return reply
    return Stub()


def selftest():
    print("== accept.py selftest：先证明判定逻辑会判 PASS，再证明坏数据会判 FAIL ==")
    ok = True

    def check(name, condition, detail=""):
        nonlocal ok
        if condition:
            print("  [ok]   %s" % name)
        else:
            ok = False
            print("  [FAIL] %s%s" % (name, ("  <- " + detail) if detail else ""))

    # --- 7.1 编解码器自证 -------------------------------------------------
    check("CRC-16/CCITT-FALSE 标准校验值 (\"123456789\" -> 0x29B1)",
          crc16_ccitt(b"123456789") == 0x29B1, "得到 0x%04X" % crc16_ccitt(b"123456789"))

    good = FakeTransport()
    good.ns = FULL_NS
    raw = good._frame_bytes(FULL_NS, 0)
    frame, end = parse_frame(raw, 0)
    check("好帧能解析且 CRC 通过", frame.crc_ok and end == len(raw), "crc_ok=%s end=%d/%d"
          % (frame.crc_ok, end, len(raw)))
    # SPEC §4：A5 5A(2) + ver(1) + seq(4) + ns(2) + ch(1) + flags(1) = 11 B 帧头，+ payload + crc(2)
    check("帧长度符合 SPEC §4（13 + ns*2）", len(raw) == 13 + FULL_NS * 2, "len=%d" % len(raw))
    corrupted = bytearray(raw)
    corrupted[-3] ^= 0xFF
    bad_frame, _ = parse_frame(bytes(corrupted), 0)
    check("坏帧被识别为 CRC 失败（不会静默通过）", not bad_frame.crc_ok)

    # --- 7.2 判据表完整性 --------------------------------------------------
    ids = [c.cid for c in INLINE]
    check("内联判据共 22 项", len(INLINE) == 22, "实际 %d" % len(INLINE))
    check("判据编号 1..22 无重复", ids == list(range(1, 23)), str(ids))
    check("每条 SKIP 都写了原因", all(c.reason.strip() for c in INLINE if c.impl == "skip"),
          "有 SKIP 项原因为空")
    check("每条 impl 都有可调用的 fn", all(callable(c.fn) for c in INLINE if c.impl == "impl"))
    check("9 套回归都在表里", len(SUITES) == 9, "实际 %d" % len(SUITES))
    check("套件覆盖数不超过档案通过数",
          all(len(s.checks) <= s.archive_total for s in SUITES))
    check("8 条复位动作齐全", len(reset_state.RESET_COMMANDS) == 8)

    # --- 7.2b HELP 与命令表条数：18 条正式命令 + 3 个别名 ---------------
    # 固件自带同样三条判据（sw/ps/scope_v1.c 的 host-test：ARRAY_LEN(CMDS) == 18U、
    # 输出里有 `# HELP PLCHK ` / `# HELP PLCLK ` / `alias of PROD`），两边口径必须同值。
    # v2.0：16 → 18（加 MEAS/FFT，见 docs/SPEC_v2_增量.md §2），只动这个计数，判据逻辑不变。
    help_reply = FakeTransport().send("HELP")
    help_lines = help_reply.splitlines()
    cmd_lines = [ln for ln in help_lines if ln.startswith("# HELP ") and "(alias of" not in ln]
    alias_lines = [ln for ln in help_lines if "(alias of" in ln]
    check("HELP 列出 18 条正式命令（= 固件 ARRAY_LEN(CMDS) == 18）",
          len(cmd_lines) == CMD_COUNT == 18, "实际 %d 行 / CMD_COUNT=%d" % (len(cmd_lines), CMD_COUNT))
    check("HELP 输出里有 '# HELP PLCHK ' 与 '# HELP PLCLK ' 两行（PLCLK 是第 16 条正式命令）",
          "# HELP PLCHK " in help_reply and "# HELP PLCLK " in help_reply)
    check("HELP 另有 3 行别名，不占 16 条的名额",
          len(alias_lines) == len(ALIAS_NAMES) == 3
          and all("alias of" in ln for ln in alias_lines), "实际 %d 行" % len(alias_lines))
    plclk = FakeTransport().send("PLCLK")
    plclk_kv = parse_kv(plclk)
    check("PLCLK 回复是只读诊断一行（clk/act/div0/div1/sel/lvl/rst 齐全，act=1 无 warn）",
          plclk.startswith("# PLCLK ")
          and all(k in plclk_kv for k in ("clk", "act", "div0", "div1", "sel", "lvl", "rst"))
          and "warn" not in plclk_kv, plclk)
    clkoff = FakeTransport(faults=("clkoff",)).send("PLCLK")
    check("PLCLK act=0 时行尾追加 warn=clkoff",
          clkoff.endswith(" warn=clkoff") and parse_kv(clkoff).get("act") == "0", clkoff)
    check("PLCHK 前置判据是可实现的（impl + fn）",
          PL_PRECHECK.impl == "impl" and callable(PL_PRECHECK.fn))
    check("数据类判据挂 needs_pl 的正好是 #3/#7/#8/#10",
          sorted(c.cid for c in INLINE if c.needs_pl) == [3, 7, 8, 10],
          str(sorted(c.cid for c in INLINE if c.needs_pl)))
    check("数据类判据都要求帧（needs_pl ⊆ needs_frames ∪ {#3 STAT}）",
          all(c.needs_frames or c.cid == 3 for c in INLINE if c.needs_pl),
          str([c.cid for c in INLINE if c.needs_pl and not c.needs_frames]))

    # --- 7.3 周期计数算法自证 ---------------------------------------------
    saw = [(i % 4) * 1024 + 3 for i in range(FULL_NS)]
    check("4 点/周期 × 1024 点 ⇒ periods=256（#11 的算法口径）",
          count_periods(saw) == ARCHIVE_PERIODS, "得到 %d" % count_periods(saw))
    check("全 DC 帧 periods=0", count_periods([2048] * FULL_NS) == 0)
    check("半周期噪声不会瞎数（差 <8 counts 视为平线）",
          count_periods([2048, 2050, 2049, 2051] * 16) == 0)

    # --- 7.4 fshw 判据：±2%（与固件 `fsbad` 同口径，旧的 ±1 count 已作废）----
    ok_stat = ("# STAT fclk=36111110 fshw=115740 fs=115740 rate=1 ns=1024 ch=0 trg=0 "
               "lvl=2048 cnt=0 ovf=0 run=1 env=0 fmt=0 dbg=0x00000004/256")
    good_ok, detail = c03_stat_fshw(_stub_transport(ok_stat), {})
    check("fshw == fclk/312 判 PASS", good_ok, detail)
    near_stat = ok_stat.replace("fshw=115740", "fshw=117000")          # +1.09%
    near_ok, detail = c03_stat_fshw(_stub_transport(near_stat), {})
    check("fshw 偏 1.1%（±2% 内）判 PASS（旧的 ±1 count 会误杀实测值）", near_ok, detail)
    bad_stat = ok_stat.replace("fshw=115740", "fshw=100000")           # -13.6%
    bad_ok, detail = c03_stat_fshw(_stub_transport(bad_stat), {})
    check("fshw 偏离 fclk/312 超 2% 判 FAIL", not bad_ok, detail)
    over_stat = ok_stat.replace("fshw=115740", "fshw=118100")          # +2.04%
    over_ok, detail = c03_stat_fshw(_stub_transport(over_stat), {})
    check("fshw 偏 2.04%（刚超 ±2%）判 FAIL", not over_ok, detail)
    fsbad_ok, detail = c03_stat_fshw(_stub_transport(ok_stat + " fsbad=1"), {})
    check("STAT 带 fsbad=1 时不静默：detail 里点名（rate≠1 时固件也会置它）",
          fsbad_ok and "fsbad=1" in detail, detail)

    # --- 7.4b PLCHK 前置：ok=1 才算就绪；未就绪 ⇒ 数据类判据 SKIP ------------
    pl_ok, detail = c00_plchk(
        _stub_transport("# PLCHK id=0x53434f50 ver=0x00010001 ok=1 full=0 ovf=0 cnt=12"), {})
    check("PLCHK ok=1 判 PASS", pl_ok, detail)
    pl_notready, detail = c00_plchk(_stub_transport("# ERR 500 pl_not_ready id=0x00000000"), {})
    check("PLCHK 回 pl_not_ready 判 FAIL 且 detail 指向 PL",
          (not pl_notready) and "PL" in detail, detail)
    pl_wrong_id, detail = c00_plchk(
        _stub_transport("# PLCHK id=0x00000000 ver=0x00010001 ok=1"), {})
    check("PLCHK ok=1 但 id ≠ 0x53434F50 判 FAIL", not pl_wrong_id, detail)
    pl_404, detail = c00_plchk(_stub_transport("# ERR 2 unknown_cmd PLCHK"), {})
    check("没有 PLCHK 命令（404）判 FAIL 且点名 PLCHK", (not pl_404) and "PLCHK" in detail, detail)
    ctx_no_pl = {"fclk": FCLK_JTAG_HZ, "pl_ready": False,
                 "pl_detail": "PLCHK 回 # ERR 500 pl_not_ready"}
    gated = [run_one(INLINE_BY_ID[cid], FakeTransport(), ctx_no_pl) for cid in (3, 8, 10)]
    check("PL 未就绪 ⇒ #3/#8/#10 判 SKIP（不 FAIL 成一片）",
          all(r.status == SKIP for r in gated), str([(r.cid, r.status) for r in gated]))
    check("这些 SKIP 的原因点名 PLCHK", all("PLCHK" in r.detail for r in gated),
          "; ".join(r.detail[:40] for r in gated))
    down = FakeTransport(faults=("pl_down",))
    down_ctx = {"fclk": FCLK_JTAG_HZ}
    down_pre = run_one(PL_PRECHECK, down, down_ctx)
    down_ctx["pl_ready"] = (down_pre.status == PASS)
    down_ctx["pl_detail"] = down_pre.detail
    down_res = {c.cid: run_one(c, down, down_ctx) for c in INLINE}
    check("PL 挂了（pl_down）的 fake：PLCHK FAIL、数据类 SKIP、没有 FAIL 雪崩",
          down_pre.status == FAIL and down_res[3].status == SKIP
          and down_res[8].status == SKIP and down_res[10].status == SKIP
          and not any(r.status == FAIL for r in down_res.values()),
          "PLCHK=%s #3=%s #8=%s #10=%s" % (down_pre.status, down_res[3].status,
                                           down_res[8].status, down_res[10].status))

    # --- 7.5 好 fake 跑全量：可实现项必须 PASS ----------------------------
    ctx = {"fclk": FCLK_JTAG_HZ}
    transport = FakeTransport()
    pre = run_one(PL_PRECHECK, transport, ctx)
    ctx["pl_ready"] = (pre.status == PASS)
    ctx["pl_detail"] = pre.detail
    check("好 fake：PLCHK 前置判 PASS（数据类判据不因此被 SKIP）",
          pre.status == PASS, "%s / %s" % (pre.status, pre.detail))
    results = {c.cid: run_one(c, transport, ctx) for c in INLINE}
    # 只有"在本次传输下真的有输入"的可实现项才该 PASS；需要真实链路的（#7/#13）必须 SKIP
    implemented = [c.cid for c in INLINE if c.impl == "impl"
                   and (not c.transports or transport.name in c.transports)]
    gated = [c.cid for c in INLINE if c.impl == "impl" and c.transports
             and transport.name not in c.transports]
    n_fail = sum(1 for r in results.values() if r.status == FAIL)
    check("好 fake：全量 22 项无 FAIL", n_fail == 0, "FAIL=%d" % n_fail)
    for cid in implemented:
        if results[cid].status != PASS:
            check("#%d 期望 PASS，实际 %s" % (cid, results[cid].status), False, results[cid].detail)
    check("好 fake：可实现项（%d 条）全部 PASS" % len(implemented),
          all(results[cid].status == PASS for cid in implemented))
    check("好 fake：需要真实链路的项（%s）判 SKIP 且给得出原因"
          % ",".join("#%d" % c for c in gated),
          all(results[cid].status == SKIP and results[cid].detail for cid in gated))
    check("好 fake：22 项计数自洽（PASS+SKIP+FAIL=22）",
          sum(1 for r in results.values() if r.status in (PASS, SKIP, FAIL)) == 22)
    check("SKIP 不会被算成 PASS", sum(1 for r in results.values() if r.status == PASS) == len(implemented))

    # --- 7.6 故障注入：坏数据必须判 FAIL ----------------------------------
    faults = (
        (("crc",), 8, "CRC 坏帧"),
        (("fshw",), 3, "fshw 偏离"),
        (("pre_short",), 10, "PRE 4 只回 3 帧"),
        (("no_frames",), 8, "一帧都没有"),
        (("no_frames",), 10, "PRE 4 一帧都没有"),
    )
    for fault, cid, label in faults:
        injected = FakeTransport(faults=fault)
        result = run_one(INLINE_BY_ID[cid], injected, ctx)
        check("注入 %s ⇒ #%d 判 FAIL" % (label, cid), result.status == FAIL,
              "%s / %s" % (result.status, result.detail))

    # v1 判不了的项即使遇到坏数据也只能 SKIP —— 不许因为"数据不满足"就冒充判过或判错
    for cid in (11, 12, 13, 21):
        res = run_one(INLINE_BY_ID[cid], FakeTransport(faults=("crc",)), ctx)
        check("#%d 在 v1 恒为 SKIP（不会被坏数据顶成 PASS/FAIL）" % cid, res.status == SKIP, res.status)
    check("#12/#13/#21 的 SKIP 原因里点名 AWG 未实现",
          all("AWG" in INLINE_BY_ID[cid].reason for cid in (12, 13, 21)),
          "; ".join(INLINE_BY_ID[cid].reason[:20] for cid in (12, 13, 21)))

    # --- 7.7 套件判定规则 ------------------------------------------------
    partial = Group("partial", archive_total=38)
    partial.results = [Result(3, PASS, ""), Result(4, SKIP, "x")]
    check("有 SKIP 的套件判 SKIP（不许拿部分覆盖冒充 PASS）", partial.verdict() == SKIP,
          partial.verdict())
    clean = Group("clean", archive_total=2)
    clean.results = [Result(3, PASS, ""), Result(4, PASS, "")]
    check("全覆盖且全 PASS 的套件判 PASS", clean.verdict() == PASS, clean.verdict())
    failing = Group("failing", archive_total=2)
    failing.results = [Result(3, PASS, ""), Result(4, FAIL, "")]
    check("有 FAIL 的套件判 FAIL（FAIL 优先于 SKIP）", failing.verdict() == FAIL, failing.verdict())
    check("计数行格式是 '== name: N PASS / M SKIP / K FAIL =='",
          failing.line() == "== failing: 1 PASS / 0 SKIP / 1 FAIL ==", failing.line())

    # --- 7.8 复位流程 ----------------------------------------------------
    legacy = reset_state.perform(FakeTransport(), profile="legacy", quiet=True)
    check("legacy profile 的 8 条复位在 v1 假设备上会 FAIL（DDS/DACW 不存在）",
          not legacy.ok, legacy.summary())
    check("复位失败会点名到具体命令", "DDS OFF" in legacy.summary(), legacy.summary())
    v1res = reset_state.perform(FakeTransport(), profile="v1", quiet=True)
    check("v1 profile 复位全通（6 条执行 + 2 条显式跳过：DDS OFF / AWG OFF）",
          v1res.ok and v1res.executed == 6 and v1res.skipped == 2,
          "%s（executed=%d skipped=%d）" % (v1res.summary(), v1res.executed, v1res.skipped))
    check("v1 profile 跳过项都给得出原因",
          all(s.reason for s in v1res.steps if s.skipped), v1res.summary())
    err = reset_state.perform(_stub_transport("# ERR 3 bad"), profile="v1", quiet=True)
    check("复位命令回 '# ERR' ⇒ 判失败", not err.ok, err.summary())
    ack = reset_state.perform(_stub_transport("# ACK DDS OFF"), profile="legacy", quiet=True)
    check("复位命令回 '# ACK' 也算确认（见 03_验收清单 的 reset PASS 记录）", ack.ok, ack.summary())

    # --- 7.9 传输错误必须给出清晰原因 ------------------------------------
    try:
        get_transport("nope")
        check("未知传输名报错", False)
    except TransportError as exc:
        check("未知传输名报错：%s" % str(exc)[:48], True)
    try:
        SerialTransport("")
        check("serial 没给 --port 时报错", False)
    except TransportError as exc:
        check("serial 没给 --port 时报错", "COM" in str(exc), str(exc)[:60])
    if find_xsdb() is None:
        try:
            get_transport("jtag", port="COM13")
            check("缺 xsdb 时 jtag 报错", False)
        except TransportError as exc:
            check("缺 xsdb 时 jtag 给出清晰错误", "xsdb" in str(exc), str(exc)[:60])
    elif all(os.environ.get(k) for k in ("SCOPE_MAILBOX_LINE", "SCOPE_MAILBOX_LEN", "SCOPE_MAILBOX_REQ")):
        print("  [skip] 邮箱地址已配置：跳过「缺邮箱地址」这条断言")
    else:
        try:
            get_transport("jtag", port="COM13")
            check("缺邮箱地址时 jtag 报错", False)
        except TransportError as exc:
            check("有 xsdb 但缺邮箱三符号地址时 jtag 给出清晰错误",
                  "邮箱" in str(exc) or "SCOPE_MAILBOX" in str(exc), str(exc)[:80])

    print("")
    print("== accept selftest: %s ==" % ("PASS（判定逻辑两侧都验过）" if ok else "FAIL —— 判定逻辑有 bug"))
    return 0 if ok else 1


# ---------------------------------------------------------------------------
# 8. main
# ---------------------------------------------------------------------------

def main(argv=None):
    _utf8_stdio()
    parser = argparse.ArgumentParser(
        prog="accept.py",
        description="v1 门禁：9 套回归 + 22 项内联判据（判据原文来自 03_验收清单_P0-P5_重建.md）")
    parser.add_argument("--transport", choices=("fake", "serial", "jtag", "replay", "raw"), default=None,
                        help="传输（默认 fake：离线自检用；上板用 serial/jtag；"
                             "replay=文本会话离线重判；raw=原始抓包离线重判）")
    parser.add_argument("--port", default=None, help="串口（如 COM13）；位置参数也接受")
    parser.add_argument("--replay-file", dest="replay_file", default=None,
                        help="--transport replay/raw 的输入：replay=文本会话日志，"
                             "raw=tools/capture.py 抓的 cap_*.bin/.txt（含 # SCAP 元数据）")
    parser.add_argument("port_positional", nargs="?", default=None, help="兼容 accept.py --all COM13 的写法")
    parser.add_argument("--all", action="store_true", help="兼容旧用法（= 跑全部，默认就是全部）")
    parser.add_argument("--profile", choices=("v1", "legacy"), default="v1",
                        help="复位 profile：v1（默认，跳过 v1 没有的命令）/ legacy（档案原样 8 条）")
    parser.add_argument("--only", default=None,
                        help="只跑指定分组，逗号分隔：t_batch1,inline,invariants")
    parser.add_argument("--selftest", action="store_true", help="无硬件、无板子：验证判定逻辑本身")
    parser.add_argument("--fault", action="append", default=[],
                        choices=("crc", "fshw", "pre_short", "no_frames", "pl_down", "clkoff"),
                        help="只对 fake 有效：注入故障，用来确认闸门真的会红（退出码 1）；"
                             "pl_down = PLCHK 报未就绪；clkoff = PLCLK 报 act=0 warn=clkoff")
    args = parser.parse_args(argv)

    if args.selftest:
        return selftest()

    port = args.port or args.port_positional
    kind = args.transport or ("serial" if port else "fake")
    try:
        if kind == "fake" and args.fault:
            transport = FakeTransport(faults=args.fault)
        else:
            transport = get_transport(kind, port, args.replay_file)
    except TransportError as exc:
        print("错误：%s" % exc, file=sys.stderr)
        return 2

    ctx = {"fclk": FCLK_JTAG_HZ}
    wanted = None
    if args.only:
        wanted = {x.strip() for x in args.only.split(",") if x.strip()}

    print_header(transport, args.profile, ctx)
    groups = []
    try:
        pre = run_one(PL_PRECHECK, transport, ctx)
        ctx["pl_ready"] = (pre.status == PASS)
        ctx["pl_detail"] = pre.detail
        print("== plchk: %s ==" % pre.status)
        print_result(pre)
        if pre.status != PASS:
            print("!! PL 未就绪 ⇒ 数据类判据（#3/#7/#8/#10）将判 SKIP 并写明原因，"
                  "不再逐条 FAIL；先修 PL（位流 / ps7_init / FCLK0）。")
        if not wanted or "plchk" in wanted:
            groups.append(Group("plchk", results=[pre], archive_total=1,
                                archive_note="PLCHK 前置（16 条命令表里的第 4 条）"))
        for suite in SUITES:
            if wanted and suite.name not in wanted:
                continue
            groups.append(run_suite(suite, transport, ctx, args.profile))
        if not wanted or "inline" in wanted:
            reset = reset_state.perform(transport, profile=args.profile, quiet=True)
            print("== inline:reset: %s  %s ==" % (PASS if reset.ok else FAIL, reset.summary()))
            groups.append(run_inline(transport, ctx))
        if not wanted or "invariants" in wanted:
            group = Group("invariants", archive_total=len(INVARIANTS))
            for criterion in INVARIANTS:
                result = run_one(criterion, transport, ctx)
                group.results.append(result)
                print_result(result)
            print(group.line())
            groups.append(group)
        if not wanted or "v1native" in wanted:
            transport.rewind()
            group = Group("v1native", archive_total=len(V1_NATIVE),
                          archive_note="v1 原生判据（不在档案 22 项内）")
            for criterion in V1_NATIVE:
                result = run_one(criterion, transport, ctx)
                group.results.append(result)
                print_result(result)
            print(group.line())
            groups.append(group)
    except TransportError as exc:
        print("错误：%s" % exc, file=sys.stderr)
        return 2
    finally:
        transport.close()

    total = print_summary(groups, transport)
    return 1 if total[2] else 0


if __name__ == "__main__":
    sys.exit(main())
