#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# diag/accept.py -- v1 gate: 9 regression suites + 22 inline criteria (data driven).
"""v1 门禁：9 套回归 + 22 项内联判据（数据驱动，可离线自检）

判据来源（逐条对应，不新造）：
  * 22 项内联判据：`D:\\FPGA_项目档案_20261128\\01_状态与决策\\03_验收清单_P0-P5_重建.md`
    §「内联检查（22 项）」的「验收项」原文与「实测」原文。
  * 9 套回归：同一文件 §「门禁」表的套件名与通过数（38/17/5/9/6/7/6/rc=0/4）。
  * 每套之前 8 条状态复位：`01_现状与不变量_重建.md` §1「★ 门禁自带状态复位」原文。
  * 附加不变量判据 `cnt64l == cnt`：同文件 §2.10。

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
PREVIEW_NS = 256              # SPEC §4：ENV 1 后每帧 256 对 MIN/MAX
ARCHIVE_PERIODS = 256         # 档案 #11 实测 periods=256,256,256,256（NS 1024 下）
FSHW_TOL = 1.0                # 档案：fshw=115740，fclk/312=115740.74 ⇒ 允许 ±1 count
THROUGHPUT_FLOOR_KBPS = 6.5   # 档案 #7 判据「≥6.5 KB/s」
ARCHIVE_AWG_LINEARITY = 1.89  # 档案 #13 实测 F2000/F1000=1.89（v1 的 AWG 未实现，该判据当前 SKIP）

SOF = b"\xA5\x5A"             # SPEC §4 二进制档帧头
FRAME_VER = 0x01              # SPEC §4 ver(1)=0x01
MAX_CMD_BYTES = 64            # SPEC §3：命令 ≤64 字节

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


class Transport:
    name = "abstract"
    supports_frames = True

    def send(self, cmd):
        raise NotImplementedError

    def read_frames(self, count, timeout=5.0):
        raise NotImplementedError

    def close(self):
        pass

    def describe(self):
        return self.name


class FakeTransport(Transport):
    """离线假设备：按 SPEC §3/§4 应答，默认出一帧正常的锯齿波。

    它的唯一用途是让判定逻辑、协议解析、复位流程能在没有板子的情况下跑起来；
    `--transport fake` 的 PASS **不是**上板结论（见 README）。
    faults 供 --selftest 注入错误，证明"坏数据确实会被判 FAIL"。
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
        if op == "STAT":
            fshw = 100_000 if "fshw" in self.faults else self.fclk // FS_DIV
            return ("# STAT fclk=%d fshw=%d fs=%d rate=%d ns=%d ch=%d trg=%d lvl=%d cnt=%d ovf=0 run=%d"
                    % (self.fclk, fshw, fshw // max(self.rate, 1), self.rate, self.ns,
                       self.ch, self.trg, self.lvl, self.cnt, 1 if self.prod else 0))
        if op == "HELP":
            return "# HELP STAT / RATE / NS / ENV / CH / LVL / TRG / EDGE / CAP / PRE / PROD / STOP / DAC / AWG / VER / HELP"
        # v1 命令集之外（SPEC §3 硬上限 14 条）：DDS / DACW / CALFS / BODE / FFT / THD /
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


def get_transport(kind, port=None):
    """按名字造传输；fake 可离线跑，serial/jtag 缺依赖或缺板时抛 TransportError。"""
    kind = (kind or "fake").lower()
    if kind == "fake":
        return FakeTransport()
    if kind == "serial":
        return SerialTransport(port)
    if kind == "jtag":
        return JtagTransport(port)
    raise TransportError("未知传输 %r（只有 fake / serial / jtag）" % kind)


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


# ---- 可实现项 -------------------------------------------------------------

def c03_stat_fshw(t, ctx):
    """#3 STAT 报硬件采样率（fs = fclk/312，不用弹 FIFO）。"""
    reply = t.send("STAT")
    if not reply.upper().startswith("# STAT"):
        return False, "STAT 回复不以 '# STAT' 开头：%r" % reply
    kv = parse_kv(reply)
    if "fclk" not in kv or "fshw" not in kv:
        return False, "STAT 缺 fclk/fshw 字段（SPEC §3 要求）：%r" % reply
    fclk, fshw = int(kv["fclk"]), int(kv["fshw"])
    expect = fclk / float(FS_DIV)
    if abs(fshw - expect) > FSHW_TOL:
        return False, "fshw=%d 但 fclk/%d=%.2f（差 %.2f，判据 ±%.0f）" % (
            fshw, FS_DIV, expect, abs(fshw - expect), FSHW_TOL)
    if "fs" in kv:
        rate = int(kv.get("rate", "1") or 1)
        fs = int(kv["fs"])
        if abs(fs - fshw / float(max(rate, 1))) > 1:
            return False, "fs=%d 与 fshw/rate=%d 不一致" % (fs, fshw // max(rate, 1))
    return True, "fshw=%d fclk=%d fclk/%d=%d" % (fshw, fclk, FS_DIV, int(expect))


def c08_prod1_crc(t, ctx):
    """#8 `PROD 1` 出帧 + CRC。"""
    t.send("FMT 1")   # v1 固件默认 FMT 0 = CSV 档；二进制档才是 SPEC §4 的帧
    t.send("ENV 0")
    t.send("NS %d" % FULL_NS)
    t.send("PROD 1")
    frames = t.read_frames(16, timeout=12.0)
    t.send("STOP")
    if len(frames) < 16:
        return False, "PROD 1 只收到 %d/16 帧" % len(frames)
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
    """#10 `PRE 4` 返回 4 帧。"""
    t.send("STOP")
    t.send("FMT 1")
    t.send("ENV 0")
    t.send("NS %d" % FULL_NS)
    t.send("PRE 4")
    frames = t.read_frames(4, timeout=10.0)
    if len(frames) < 4:
        return False, "PRE 4 只返回 %d 帧" % len(frames)
    bad = [f for f in frames if not f.crc_ok]
    if bad:
        return False, "PRE 4 有 %d/4 帧 CRC 失败" % len(bad)
    seqs = [f.seq for f in frames]
    if len(set(seqs)) != len(seqs):
        return False, "PRE 4 的 seq 有重复：%s（连续历史帧应各不相同）" % seqs
    return True, "4 帧 bad=0 seq=%s" % seqs


def c07_throughput(t, ctx):
    """#7 控制台吞吐 ≥6.5 KB/s（需要真实链路，fake 无时序意义 ⇒ 自动 SKIP）。"""
    t.send("STOP")
    t.send("FMT 1")   # v1 固件默认 0 = CSV 档；测吞吐必须走二进制档（SPEC §4）
    t.send("ENV 1")   # 预览档：每帧 256 对 MIN/MAX（512 B），与档案 10.50 KB/s 同一档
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


# ---- 22 项总表 ------------------------------------------------------------
# 每条的 title/expect 是档案原文（照抄），impl/reason 是本框架对 v1 的诚实判定。

INLINE = (
    Criterion(1, "软核帧内特征与 ARM 完全一致（10 项，`t9_phase.py`）",
              "# FEATX mismatch=0 items=10 (min/max/sum/zc/zcf/zcl/above/almn/almf/trig)",
              "skip", "v1 命令集（SPEC §3，硬上限 14 条）没有 FEATX；软核特征块与 t9_phase.py 都不在 v1 交付范围"),
    Criterion(2, "`PROD 2` 自动打开 PL 块门控（软件影子）", "blk=1",
              "skip", "v1 没有寄存器读回命令，idx38 bit3 的软件影子无法观测；SPEC §3 的 STAT 字段集也不含 blk"),
    Criterion(3, "`STAT` 报硬件采样率（`fs = fclk/312`，不用弹 FIFO）",
              "fshw=115740 fclk=36111110 fclk/312=115740",
              "impl", fn=c03_stat_fshw),
    Criterion(4, "`PROD 2` 下 `CALFS` 被拒绝（保护软核的帧）",
              "# WARN PROD 2 下 FIFO 归软核，CALFS 会破坏它；看 STAT 的 f…",
              "skip", "`CALFS` 不在 v1 命令集（SPEC §3 明确 CAL/AUTOCAL 第二轮再加）"),
    Criterion(5, "`STAT` 有 `duty=` / `gap=`", "duty=4.7 gap=60",
              "skip", "v1 的 STAT 字段集（SPEC §3）不含 duty=/gap=；这两个量属 11-22 的 WiFi/console 口径"),
    Criterion(6, "`WIFI GAP 60` 生效", "gap=60",
              "skip", "`WIFI` 不在 v1（SPEC §3 禁止出现 WIFI），没有可写的 gap 入口"),
    Criterion(7, "控制台吞吐 ≥6.5 KB/s", "10.50 KB/s (5.18 fps), crc bad=0",
              "impl", fn=c07_throughput, transports=("serial",), needs_frames=True,
              reason="判据的输入是真实链路的字节流速率；fake 传输没有物理时序，测出来没有意义"),
    Criterion(8, "`PROD 1` 出帧 + CRC", "16 帧 5.32 fps",
              "impl", fn=c08_prod1_crc, needs_frames=True),
    Criterion(9, "`PROD 1` 占空比 ≥50%", "duty=96.7",
              "skip", "duty 与 #5 同一口径（v1 无 duty= 字段，duty 是 console 发送占空比）"),
    Criterion(10, "`PRE 4` 返回 4 帧", "4 帧 bad=0",
              "impl", fn=c10_pre4, needs_frames=True),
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
              "skip", "alm/almn 来自软核特征块（FEATX 那一套），v1 的 STAT/MEAS 都没有这两个字段"),
    Criterion(17, "报警可关闭", "alm=0",
              "skip", "同 #16：v1 没有 ALM 字段/命令"),
    Criterion(18, "安全态计数存在（粘滞）", "pst=0",
              "skip", "`pst` 是 11-22 固件的安全态粘滞计数，v1 没有该字段"),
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

# 附加不变量判据（来自 01_现状与不变量 §2.10，不属于那 22 项，单独一组更诚实）
INVARIANTS = (
    Criterion(101, "`cnt64l == cnt`（低半段逐拍跟硬件一致）", "—（档案 §2.10 要求，无实测值）",
              "skip", "v1 的 STAT（SPEC §3）只报 `cnt=`，没有 cnt64h/cnt64l；64 位计数视图是 11-22 固件的功能"),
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
    for criterion in INLINE:
        result = run_one(criterion, transport, ctx)
        group.results.append(result)
        print_result(result)
    print(group.line())
    return group


def run_suite(suite, transport, ctx, profile):
    group = Group(suite.name, archive_total=suite.archive_total, archive_note=suite.archive_note)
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
    print("EES331 v1 accept gate —— 9 套回归 + %d 项内联判据" % len(INLINE))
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

    # --- 7.3 周期计数算法自证 ---------------------------------------------
    saw = [(i % 4) * 1024 + 3 for i in range(FULL_NS)]
    check("4 点/周期 × 1024 点 ⇒ periods=256（#11 的算法口径）",
          count_periods(saw) == ARCHIVE_PERIODS, "得到 %d" % count_periods(saw))
    check("全 DC 帧 periods=0", count_periods([2048] * FULL_NS) == 0)
    check("半周期噪声不会瞎数（差 <8 counts 视为平线）",
          count_periods([2048, 2050, 2049, 2051] * 16) == 0)

    # --- 7.4 fshw 判据的两个方向 ------------------------------------------
    ok_stat = "# STAT fclk=36111110 fshw=115740 fs=115740 rate=1 ns=1024 ch=0 trg=0 lvl=2048 cnt=0 ovf=0 run=1"
    good_ok, detail = c03_stat_fshw(_stub_transport(ok_stat), {})
    check("fshw == fclk/312 判 PASS", good_ok, detail)
    bad_stat = ok_stat.replace("fshw=115740", "fshw=100000")
    bad_ok, detail = c03_stat_fshw(_stub_transport(bad_stat), {})
    check("fshw 偏离 fclk/312 判 FAIL", not bad_ok, detail)
    edge_stat = ok_stat.replace("fshw=115740", "fshw=115742")
    edge_ok, detail = c03_stat_fshw(_stub_transport(edge_stat), {})
    check("fshw 差 2 count（超 ±1）判 FAIL", not edge_ok, detail)

    # --- 7.5 好 fake 跑全量：可实现项必须 PASS ----------------------------
    ctx = {"fclk": FCLK_JTAG_HZ}
    transport = FakeTransport()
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
    parser.add_argument("--transport", choices=("fake", "serial", "jtag"), default=None,
                        help="传输（默认 fake：离线自检用；上板用 serial/jtag）")
    parser.add_argument("--port", default=None, help="串口（如 COM13）；位置参数也接受")
    parser.add_argument("port_positional", nargs="?", default=None, help="兼容 accept.py --all COM13 的写法")
    parser.add_argument("--all", action="store_true", help="兼容旧用法（= 跑全部，默认就是全部）")
    parser.add_argument("--profile", choices=("v1", "legacy"), default="v1",
                        help="复位 profile：v1（默认，跳过 v1 没有的命令）/ legacy（档案原样 8 条）")
    parser.add_argument("--only", default=None,
                        help="只跑指定分组，逗号分隔：t_batch1,inline,invariants")
    parser.add_argument("--selftest", action="store_true", help="无硬件、无板子：验证判定逻辑本身")
    parser.add_argument("--fault", action="append", default=[],
                        choices=("crc", "fshw", "pre_short", "no_frames"),
                        help="只对 fake 有效：注入故障，用来确认闸门真的会红（退出码 1）")
    args = parser.parse_args(argv)

    if args.selftest:
        return selftest()

    port = args.port or args.port_positional
    kind = args.transport or ("serial" if port else "fake")
    try:
        if kind == "fake" and args.fault:
            transport = FakeTransport(faults=args.fault)
        else:
            transport = get_transport(kind, port)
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
    except TransportError as exc:
        print("错误：%s" % exc, file=sys.stderr)
        return 2
    finally:
        transport.close()

    total = print_summary(groups, transport)
    return 1 if total[2] else 0


if __name__ == "__main__":
    sys.exit(main())
