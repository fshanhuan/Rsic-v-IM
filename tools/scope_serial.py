#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# SPDX-License-Identifier: MIT
"""scope_serial.py -- EES331 台架示波器上位机（pyqtgraph 界面 + 无板自检）。

设计约束（SPEC §5）：
  * 模块顶层 **不 import Qt、不打开串口**，全部延迟到 main()/run_gui()；
    因此在没有 PyQt/pyqtgraph 的机器上 `--selftest` 依旧返回 0。
  * 协议解析全部在 tools/protocol.py（纯标准库、可单测）。
  * 命令经可插拔 transport 发出：默认 dry-run 只打印，接串口/邮箱换一个实现即可。

两种数据源：
  --port COM13   真串口（pyserial，延迟 import）
  --sim          内置伪造帧源（三角波/正弦/方波/噪声，带触发与包络）

常用：
  python tools/scope_serial.py --selftest
  python tools/scope_serial.py --sim --ns 256 --shape triangle
  python tools/scope_serial.py --port COM13 --transport serial
  python tools/scope_serial.py --sim --headless --frames 200 --out artifacts/cap.csv
  python tools/scope_serial.py --headless --in artifacts/logs/cap_X.bin \
         --csv artifacts/demo/scope_gui.csv --png artifacts/demo/scope_gui.png
"""

import argparse
import datetime
import math
import os
import random
import sys
import tempfile
import time

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import protocol  # noqa: E402  （同目录模块，纯标准库）

TOOL_NAME = "scope_serial.py"
TOOL_VER = "0.1.0"

FS_HW = protocol.FS_HW          # 115740 Hz = fclk/312（H1，写死带注释）
FCLK = protocol.FCLK            # 36,111,110 Hz（H1 名义值；真板实测 36,324,338）
FS_DIV = 312                    # fs = fclk/312（4×3×26，SPEC H1）；导出注释里反推 fclk 用

SHAPES = ("sine", "triangle", "square", "noise")

# ---- Y 轴自动缩放参数（缺陷 1） ---------------------------------------------
# 为什么要有这套东西：构造时写死 setYRange(-64, 4160) 而 _update_frame 只改 X，
# 于是真板抓包（码值只走 2558..2579，跨度 21 LSB）被压成屏幕中间一条平线，
# 只占面板高度 0.5%——示波器看不见波形，等于没有显示。
Y_FULL = (-64.0, 4160.0)   # 满量程（码值 0..4095 上下留一点），随时可切回来
Y_MIN_SPAN = 32.0          # 最小可视跨度(LSB)：再放大就只剩噪声毛刺
Y_PAD = 0.08               # 上下各留 8% 余量，别让波形贴着边框
Y_CONTRACT_FRAMES = 45     # 连续 N 帧都更小才收缩（≈1.5 s @30 fps）；放大是立刻的

# 控制面板上的命令（SPEC §3）；(参数类型, 最小值, 最大值, 默认值)
CMD_TABLE = {
    "RATE": ("int", 1, 256, 1),
    "NS":   ("int", 16, 1024, 256),
    "CH":   ("int", 0, 2, 0),
    "LVL":  ("int", 0, 4095, 2048),
    "PRE":  ("int", 0, 8, 0),
    "TRG":  ("flag", 0, 1, 1),
    "EDGE": ("edge", 0, 1, 0),
    "ENV":  ("flag", 0, 1, 1),
    "PROD": ("flag", 0, 2, 1),
}


class GuiUnavailable(RuntimeError):
    """没有 Qt/pyqtgraph 时抛这个，由 main() 转成人话提示 + 退出码 2。"""


# ---- 小工具 ----------------------------------------------------------------

def force_utf8_stdio():
    """Windows 控制台默认 cp936，中文日志会乱码；统一改 UTF-8。"""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass


def ensure_dir(path):
    """确保输出目录存在；失败返回 False（不抛异常，界面别因为存图崩掉）。"""
    try:
        if path and not os.path.isdir(path):
            os.makedirs(path, exist_ok=True)
        return True
    except OSError:
        return False


def timestamp():
    return datetime.datetime.now().strftime("%Y%m%d_%H%M%S")


def iso_now():
    return datetime.datetime.now().replace(microsecond=0).isoformat()


def fmt_si(value, unit="Hz"):
    """115740 -> '115.74 kHz'（5 位有效数字，别把 115740 显示成 116）。

    真板实测 fclk = 36,324,338 -> fs = 116,424，走同一条格式化成 '116.42 kHz'。
    """
    v = float(value)
    for scale, suffix in ((1e9, "G"), (1e6, "M"), (1e3, "k")):
        if abs(v) >= scale:
            return "%.5g %s%s" % (v / scale, suffix, unit)
    return "%.6g %s" % (v, unit)


def dt_us(fs):
    """一个样点的时间，单位 µs。"""
    return 1e6 / float(fs) if fs else 0.0


# ---- 数据源 ----------------------------------------------------------------

class SimSource(object):
    """伪造帧源：无板演示 / 自测。

    波形按 `period` 个样点循环；触发打开时每帧都从相位 0 起（等价于稳定触发），
    关闭时帧起点随采样连续推进（波形会"跑"，用来验证游标/触发标记是否真的在动）。
    """

    def __init__(self, ns=256, shape="triangle", env=False, ch=0, fmt="bin",
                 noise=6.0, period=64, level=2048, trigger=True, amp=1200.0,
                 seed=1234, fs=FS_HW):
        if shape not in SHAPES:
            raise ValueError("未知波形 %r，可选 %s" % (shape, "/".join(SHAPES)))
        if fmt not in ("bin", "csv"):
            raise ValueError("未知仿真格式 %r" % fmt)
        self.ns = int(ns)
        self.shape = shape
        self.env = bool(env)
        self.ch = int(ch)
        self.fmt = fmt
        self.noise = float(noise)
        self.period = max(4, int(period))
        self.level = int(level)
        self.trigger = bool(trigger)
        self.amp = float(amp)
        self.fs = int(fs)
        self.rng = random.Random(seed)
        self.seq = 0
        self.cursor = 0          # 下一帧的起始样点（用于非触发模式漂移）

    # -- 波形 --
    def _wave(self, phase):
        if self.shape == "sine":
            return math.sin(2.0 * math.pi * phase)
        if self.shape == "triangle":
            # 0 -> +1 -> 0 -> -1 -> 0 的对称三角波
            return 4.0 * abs(phase - 0.5) - 1.0
        if self.shape == "square":
            return 1.0 if phase < 0.5 else -1.0
        return 0.0

    def _sample(self, k):
        phase = (k % self.period) / float(self.period)
        val = self.level + self.amp * self._wave(phase)
        if self.noise:
            val += self.rng.gauss(0.0, self.noise)
        return max(0, min(4095, int(round(val))))

    def frame_values(self):
        """生成一帧的 payload 值列表（ENV 时为交错 min,max）。"""
        if self.trigger:
            start = 0                              # 触发锁定：每帧同相位
        else:
            start = self.cursor
            self.cursor += self.ns
        if not self.env:
            return [self._sample(start + i) for i in range(self.ns)]

        bins = max(2, self.ns // 2)                # 128 对 -> 256 个 LE16 = 512 B
        span = max(1, self.ns // bins)
        vals = []
        for b in range(bins):
            lo, hi = 4095, 0
            for i in range(span):
                v = self._sample(start + b * span + i)
                lo = min(lo, v)
                hi = max(hi, v)
            vals.append(lo)
            vals.append(hi)
        return vals

    def generate_frame(self):
        """返回与 protocol.decode_frame 同构的 frame dict（便于 model 统一处理）。"""
        vals = self.frame_values()
        flags = 0
        if self.env:
            flags |= protocol.FLAG_ENV
        if self.trigger:
            flags |= protocol.FLAG_TRIG
        frame = {
            "ver": protocol.FRAME_VER,
            "seq": self.seq & 0xFFFFFFFF,
            "ns": len(vals),
            "ch": self.ch,
            "flags": flags,
            "values": list(vals),
            "is_env": bool(flags & protocol.FLAG_ENV),
            "is_trigger": bool(flags & protocol.FLAG_TRIG),
            "is_overflow": False,
            "crc_ok": True,
            "source": "sim",
        }
        self.seq += 1
        return frame

    def read(self, n=65536, max_frames=4):
        """吐出字节流（GUI 的定时器每 tick 调一次）。"""
        out = bytearray()
        budget = max(1, int(n))
        for _ in range(max_frames):
            frame = self.generate_frame()
            if self.fmt == "csv":
                out.extend(protocol.csv_frame(frame["seq"], frame["values"])
                           .encode("ascii"))
            else:
                out.extend(protocol.encode_frame(frame["values"], seq=frame["seq"],
                                                 ch=frame["ch"], flags=frame["flags"]))
            if len(out) >= budget:
                break
        return bytes(out)

    def close(self):
        pass

    def describe(self):
        return "sim(ns=%d shape=%s env=%d fmt=%s trg=%d noise=%.1f)" % (
            self.ns, self.shape, self.env, self.fmt, self.trigger, self.noise)


class SerialSource(object):
    """真串口数据源。pyserial 只在 open() 里 import（模块加载不碰硬件）。"""

    def __init__(self, port, baud=115200, timeout=0.02, read_size=65536):
        self.port = port
        self.baud = int(baud)
        self.timeout = float(timeout)
        self.read_size = int(read_size)
        self._ser = None

    def open(self):
        try:
            import serial                      # 延迟 import：无 pyserial 也能 --selftest
        except ImportError:
            raise GuiUnavailable(
                "没有 pyserial：%s -m pip install pyserial\n"
                "  或者先用 --sim 演示界面。" % sys.executable)
        try:
            self._ser = serial.Serial(self.port, self.baud, timeout=self.timeout,
                                     write_timeout=0.5)
        except Exception as exc:
            raise GuiUnavailable(
                "打不开串口 %s（%s）。\n"
                "  检查：板子插了没 / 端口号对不对（设备管理器）/ 有没有被别的"
                "串口工具占用。\n  无板演示：--sim" % (self.port, exc))
        return self

    @property
    def is_open(self):
        return self._ser is not None and getattr(self._ser, "is_open", False)

    def read(self, n=65536):
        if self._ser is None:
            return b""
        try:
            waiting = self._ser.in_waiting
            return self._ser.read(min(waiting or 1, int(n)))
        except Exception as exc:               # 拔线/占用：别让界面崩掉
            print("[serial] read 失败: %s" % exc)
            return b""

    def write(self, data):
        if self._ser is None:
            return False
        if isinstance(data, str):
            data = data.encode("ascii", "replace")
        try:
            self._ser.write(data)
            return True
        except Exception as exc:
            print("[serial] write 失败: %s" % exc)
            return False

    def close(self):
        try:
            if self._ser is not None:
                self._ser.close()
        except Exception:
            pass
        self._ser = None

    def describe(self):
        return "serial(%s @ %d 8N1)" % (self.port, self.baud)


def make_source(args):
    """按命令行造数据源。"""
    if args.sim:
        return SimSource(ns=args.ns, shape=args.shape, env=args.env,
                         ch=args.ch, fmt=args.sim_format, noise=args.noise,
                         period=args.period, trigger=not args.no_trigger,
                         fs=args.fs)
    if args.port:
        src = SerialSource(args.port, args.baud)
        src.open()
        return src
    raise SystemExit("需要 --sim 或 --port COM13（--help 看用法）")


# ---- 命令通道（可插拔 transport） ------------------------------------------

class Transport(object):
    """命令发送口的基类。send(cmd, *args) 返回 True 表示"交出去了"。"""

    name = "base"

    def send(self, cmd, *args):
        raise NotImplementedError

    def close(self):
        pass

    def describe(self):
        return self.name


class DryRunTransport(Transport):
    """默认实现：只打印，不发。接板前用它验证命令拼装。"""

    name = "dry"

    def __init__(self, echo=None):
        self.echo = echo or (lambda s: print(s))
        self.sent = []

    def send(self, cmd, *args):
        line = protocol.build_command(cmd, *args)
        self.sent.append(line)
        self.echo("[dry-run] %s" % line)
        return True

    def describe(self):
        return "dry-run（只打印不发送）"


class SerialTransport(Transport):
    """把命令写到 UART1 TX。注意 H2：PS UART1 **收方向坏死**，

    所以真机上这条路径只适合"PL UART 路径"或调试；正式命令走 JTAG 邮箱。
    """

    name = "serial"

    def __init__(self, source, echo=None, warn_once=True):
        if not isinstance(source, SerialSource):
            raise ValueError("SerialTransport 需要 SerialSource")
        self.source = source
        self.echo = echo
        self._warned = False
        self._warn_once = warn_once

    def send(self, cmd, *args):
        line = protocol.build_command(cmd, *args)
        if self._warn_once and not self._warned:
            print("[transport] 注意 H2：PS UART1 收方向坏死，串口发命令不可靠；"
                  "真机请走 JTAG 邮箱。")
            self._warned = True
        ok = self.source.write(line + "\n")
        if self.echo:
            self.echo("[tx] %s  (%s)" % (line, "ok" if ok else "FAILED"))
        return ok

    def describe(self):
        return "serial(%s)" % self.source.port


class MailboxTransport(Transport):
    """JTAG 邮箱通道占位实现。

    真机路径是 xsdb 写 `g_jtag_line[64]/len/req`（H2），需要 S3 固件给出
    这三个符号的地址/基址。地址没定之前这里只做"看得见的失败"，不臆造寄存器。
    """

    name = "mailbox"

    def __init__(self, xsdb=None, echo=None):
        self.xsdb = xsdb
        self.echo = echo
        self.unsent = []

    def send(self, cmd, *args):
        line = protocol.build_command(cmd, *args)
        self.unsent.append(line)
        msg = ("[mailbox] 未实现：需要 S3 固件 g_jtag_line[]/len/req 的地址；"
               "命令 %r 已排队但未发送。" % line)
        if self.echo:
            self.echo(msg)
        else:
            print(msg)
        return False

    def describe(self):
        return "jtag-mailbox（未实现，占位）"


def make_transport(args, source):
    if args.transport == "dry":
        return DryRunTransport()
    if args.transport == "serial":
        if not isinstance(source, SerialSource):
            raise SystemExit("--transport serial 需要同时给 --port COM13")
        return SerialTransport(source)
    if args.transport == "mailbox":
        return MailboxTransport(xsdb=args.xsdb)
    raise SystemExit("未知 transport %r" % args.transport)


# ---- 模型（无 Qt，可单测） --------------------------------------------------

class ScopeModel(object):
    """把字节流变成"最新一帧 + 统计"。界面只读这里，不自己解析。"""

    def __init__(self, fs=FS_HW, keep=512):
        self.decoder = protocol.StreamDecoder()
        self.fs = int(fs)
        # fs 从哪来的（缺陷 4）："nominal" = 没人报过，只是 --fs 的默认常量；
        # "fs" / "fclk" = 板子某一行实测报的。界面必须能区分，
        # 否则 115740 和实测 116425 差 0.59%（每样点 8.64 µs vs 8.589 µs）看不出来。
        self.fs_source = "nominal"
        self.fclk = None           # 板子报的实测 fclk（STAT/PLCLK），CSV 元数据要用
        self.rate = 1
        self.ns = 0
        self.ch = 0
        # 板子回读的触发/包络/格式/溢出（缺陷 2）。None = 还没从 STAT 看到过，
        # 不能拿"面板默认值"冒充实测值（以前 model.trigger 写死 0、
        # 导出时 level 直接抄面板 2048，真板却是 lvl=2560 trg=0）。
        self.trigger = None
        self.env = None
        self.fmt = None
        self.ovf_stat = None
        self.stat_seen = False
        self.edge = "R"
        self.level = 2048
        # ADC 溢出统计（缺陷 3）：真板 frames 的 flags 会带 0x04，以前直接丢掉。
        self.ovf_frames = 0
        self.ovf_run = 0
        self.ovf_events = []
        self.frame = None
        self.frames_ok = 0
        self.keep = int(keep)
        self.captured = []
        self.replies = []
        self._times = []
        self.last_seq = None
        self.seq_gaps = 0

    # -- 统计 --
    def fps(self, now=None):
        now = time.time() if now is None else now
        cutoff = now - 1.0
        while self._times and self._times[0] < cutoff:
            del self._times[0]
        return float(len(self._times))

    @property
    def bad_frames(self):
        return self.decoder.bad_frames

    @property
    def bad_crc(self):
        return self.decoder.bad_crc

    # -- 入口 --
    def feed(self, data):
        """喂字节，返回本次新增的帧列表（可能为空）。"""
        new_frames = []
        for ev in self.decoder.feed(data):
            kind = ev["type"]
            if kind == "frame":
                frame = ev["frame"]
                frame["source"] = "bin"
                self._on_frame(frame)
                new_frames.append(frame)
            elif kind == "csv":
                if ev.get("ok"):
                    frame = {
                        "ver": 0, "seq": ev["seq"], "ns": ev["n"], "ch": self.ch,
                        "flags": 0, "values": ev["values"],
                        "is_env": False, "is_trigger": False, "is_overflow": False,
                        "crc_ok": False, "source": "csv",
                    }
                    self._on_frame(frame)
                    new_frames.append(frame)
            elif kind == "reply":
                self._on_reply(ev)
            elif kind == "text":
                self.replies.append(ev.get("text", ""))
        return new_frames

    def _on_frame(self, frame):
        if self.last_seq is not None:
            expect = (self.last_seq + 1) & 0xFFFFFFFF
            if frame["seq"] != expect:
                self.seq_gaps += 1
        self.last_seq = frame["seq"]
        self.ns = frame["ns"]
        self.frame = frame
        self.frames_ok += 1
        self._note_overflow(frame)
        now = time.time()
        self._times.append(now)
        if len(self._times) > 4096:
            del self._times[:-2048]
        self.captured.append(frame)
        if len(self.captured) > self.keep:
            del self.captured[:-self.keep]

    def _note_overflow(self, frame):
        """统计溢出帧，并只在**状态变化**时记一条事件（缺陷 3）。

        为什么只记跳变：真板抓包里 29 帧有 5 帧带 flags=0x04，逐帧打日志会把
        日志控件刷满，反而看不到"从哪一帧开始溢出、到哪一帧结束"。
        """
        if frame.get("is_overflow"):
            self.ovf_frames += 1
            self.ovf_run += 1
            if self.ovf_run == 1:
                self.ovf_events.append(
                    "ADC 溢出：seq=#%d flags=0x%02X 起连续溢出（STAT ovf=%s）"
                    % (frame["seq"], int(frame.get("flags", 0)), self.ovf_stat))
        elif self.ovf_run:
            self.ovf_events.append(
                "ADC 溢出结束：上一段连续 %d 帧带 OVF，seq=#%d 起正常（累计 %d 帧）"
                % (self.ovf_run, frame["seq"], self.ovf_frames))
            self.ovf_run = 0
        if len(self.ovf_events) > 16:
            del self.ovf_events[:-16]

    def _on_reply(self, ev):
        kv = ev.get("kv", {})
        # ---- 时间基准（缺陷 4）：任何一行带了实测 fs=/fclk= 都要用上 ----
        if isinstance(kv.get("fs"), int):
            self.fs = kv["fs"]
            self.fs_source = "fs"
        elif isinstance(kv.get("fclk"), int) and kv["fclk"] > 0:
            # 只报 fclk 时按 SPEC H1 自己推：fs = fclk/312
            # （36,324,722/312 = 116,425，和 STAT 的 fs= 对得上）
            self.fs = kv["fclk"] // FS_DIV
            self.fs_source = "fclk"
        if isinstance(kv.get("fclk"), int) and kv["fclk"] > 0:
            self.fclk = kv["fclk"]
        if isinstance(kv.get("edge"), str) and kv["edge"].upper() in ("R", "F"):
            self.edge = kv["edge"].upper()
        if "rate" in kv and isinstance(kv["rate"], int):
            self.rate = kv["rate"]
        if "ns" in kv and isinstance(kv["ns"], int):
            self.ns = kv["ns"]
        if "ch" in kv and isinstance(kv["ch"], int):
            self.ch = kv["ch"]
        # ---- STAT 的板子状态（缺陷 2）----
        # 只认 kind == "stat"：`# PLCHK ... lvl=1024` 也带 lvl=，但那是寄存器
        # 视角的另一个量，抄进 LVL 输入框会把面板改成 1024，属于"自造数据"。
        if ev.get("kind") == "stat":
            self.stat_seen = True
            if isinstance(kv.get("lvl"), int):
                self.level = kv["lvl"]
            if isinstance(kv.get("trg"), int):
                self.trigger = kv["trg"]
            if isinstance(kv.get("env"), int):
                self.env = kv["env"]
            if isinstance(kv.get("fmt"), int):
                self.fmt = kv["fmt"]
            if isinstance(kv.get("ovf"), int):
                self.ovf_stat = kv["ovf"]
        if ev.get("kind") == "err":
            self.replies.append("# ERR %s %s" % (ev.get("code"), ev.get("msg")))
        else:
            self.replies.append(ev.get("raw", ""))
        if len(self.replies) > 32:
            del self.replies[:-32]

    def reset_stats(self):
        self.decoder = protocol.StreamDecoder()
        self._times = []
        self.last_seq = None
        self.seq_gaps = 0
        self.ovf_frames = 0
        self.ovf_run = 0
        self.ovf_events = []


# ---- 状态栏文本（无 Qt，可单测） ---------------------------------------------

def status_line(model, transport_name=""):
    """拼状态栏那一行（纯字符串，不碰 Qt，所以能在测试里直接断言）。

    ★ 为什么单独抽出来（缺陷 4/3）：
      * 时间基准必须标出"名义 vs 实测"：没收到任何 fs=/fclk= 时 fs 仍是
        --fs 默认的 115.74 kHz，不标出来就会被当成实测量去算 Δt / CSV t_us；
      * 溢出必须**始终有一格** `ovf=n/总帧数`，一旦非 0 再加 `OVF!` 记号，
        否则上次那种"帧 flags=0x04 但界面什么都不说"还是会发生。
    """
    parts = [
        "fps=%.1f" % model.fps(),
        "bad=%d(CRC %d)" % (model.bad_frames, model.bad_crc),
    ]
    fs_txt = fmt_si(model.fs)
    if model.fs_source == "nominal":
        fs_txt += "(名义)"        # 只是 --fs 的默认常量，没被板子确认过
    elif model.fs_source == "fclk":
        fs_txt += "(由fclk推算)"
    parts.append("fs=%s" % fs_txt)
    parts += [
        "ns=%d" % model.ns,
        "seq=%s" % ("#%d" % model.frame["seq"] if model.frame else "-"),
        "ENV" if (model.frame and model.frame.get("is_env")) else "RAW",
        "ovf=%d/%d%s" % (model.ovf_frames, model.frames_ok,
                         " OVF!" if (model.ovf_frames or model.ovf_stat) else ""),
    ]
    if transport_name:
        parts.append(transport_name)
    return "  ".join(parts)


# ---- CSV 导出（无 Qt） ------------------------------------------------------

def write_csv(path, frames, meta=None, fs=FS_HW):
    """写 CSV：`#` 元数据注释行 + 表头 + 数据。

    全是普通帧 -> seq,idx,t_us,adc
    全是包络帧 -> seq,bin,t_us,min,max
    混合      -> seq,idx,t_us,adc,role（role = raw/min/max）
    返回 (行数, 格式名)。
    """
    meta = dict(meta or {})
    frames = [f for f in frames if f and f.get("values")]
    if not frames:
        raise ValueError("没有可导出的帧")
    any_env = any(f.get("is_env") for f in frames)
    all_env = all(f.get("is_env") for f in frames)
    mixed = any_env and not all_env
    if all_env:
        fmt = "env"
    elif mixed:
        fmt = "long"
    else:
        fmt = "raw"

    d = dt_us(fs)
    lines = []
    lines.append("# %s v%s CSV 导出" % (TOOL_NAME, TOOL_VER))
    lines.append("# exported_at=%s" % iso_now())
    lines.append("# source=%s" % meta.get("source", "?"))
    # ★ fclk 也要优先用**实测值**：真板 `STAT` 报的是实测 fclk（2026-11-29 起），
    #   `FCLK` 只是兜底常量（36,111,110）。以前这里固定打常量，会出现
    #   "fclk=36111110 但 fs=116424"这种自相矛盾的行（116424×312=36,324,288）。
    lines.append("# fclk=%d fs=%d rate=%s ns=%s ch=%s env=%s"
                 % (meta.get("fclk") or (int(fs) * FS_DIV if fs else FCLK),
                    meta.get("fs", fs),
                    meta.get("rate", 1), meta.get("ns", frames[-1]["ns"]),
                    meta.get("ch", 0), 1 if any_env else 0))
    lines.append("# trigger=%s edge=%s level=%s pre=%s"
                 % (meta.get("trigger", "?"), meta.get("edge", "?"),
                    meta.get("level", "?"), meta.get("pre", 0)))
    # ★ 元数据来源要写在文件里（缺陷 2）：真板 STAT 说 lvl=2560 trg=0，而面板
    #   默认是 2048/1；以前这里直接抄面板，导出的 CSV 因此在说谎。现在抄流里的
    #   真值，并把"抄的是流还是面板"写进注释，事后可复查。
    if meta.get("meta_src"):
        lines.append("# meta_src=%s" % meta["meta_src"])
    lines.append("# frames=%d bad_frames=%d protocol=v1"
                 % (len(frames), meta.get("bad_frames", 0)))
    lines.append("# 值域 0..4095 LSB；t_us = idx * 1e6/fs")
    if mixed:
        lines.append("# 注意：本次捕获同时含普通帧与包络帧，采用长表 role=raw/min/max")
    if fmt == "raw":
        lines.append("seq,idx,t_us,adc")
    elif fmt == "env":
        lines.append("seq,bin,t_us,min,max")
    else:
        lines.append("seq,idx,t_us,adc,role")

    rows = 0
    for frame in frames:
        seq = frame["seq"]
        vals = frame["values"]
        if fmt == "raw":
            for i, v in enumerate(vals):
                lines.append("%d,%d,%.6f,%d" % (seq, i, i * d, v))
                rows += 1
        elif fmt == "env":
            try:
                mins, maxs = protocol.split_envelope(vals)
            except ValueError:
                continue
            for b in range(len(mins)):
                lines.append("%d,%d,%.6f,%d,%d" % (seq, b, b * d, mins[b], maxs[b]))
                rows += 1
        else:
            if frame.get("is_env"):
                try:
                    mins, maxs = protocol.split_envelope(vals)
                except ValueError:
                    continue
                for b in range(len(mins)):
                    lines.append("%d,%d,%.6f,%d,min" % (seq, b, b * d, mins[b]))
                    lines.append("%d,%d,%.6f,%d,max" % (seq, b, b * d, maxs[b]))
                    rows += 2
            else:
                for i, v in enumerate(vals):
                    lines.append("%d,%d,%.6f,%d,raw" % (seq, i, i * d, v))
                    rows += 1

    ensure_dir(os.path.dirname(os.path.abspath(path)))
    # utf-8-sig：带 BOM，Excel（中文 Windows 按 ANSI 打开）才不会把中文注释行打乱
    with open(path, "w", encoding="utf-8-sig", newline="\n") as fh:
        fh.write("\n".join(lines) + "\n")
    return rows, fmt


def read_csv(path):
    """自测用：把导出的 CSV 读回来（返回 (meta_dict, header_list, rows)）。"""
    meta = {}
    header = None
    rows = []
    with open(path, "r", encoding="utf-8-sig") as fh:
        for line in fh:
            line = line.rstrip("\n")
            if not line:
                continue
            if line.startswith("#"):
                # 一行里可能有多个 k=v，全部收下
                for tok in line[1:].split():
                    if "=" in tok:
                        k, _, v = tok.partition("=")
                        if k:
                            meta[k.strip()] = v.strip()
                continue
            if header is None:
                header = line.split(",")
                continue
            rows.append(line.split(","))
    return meta, header, rows


# ---- FFT（numpy 可选） -----------------------------------------------------

def _numpy():
    try:
        import numpy
        return numpy
    except ImportError:
        raise RuntimeError(
            "没有 numpy，FFT 不可用：%s -m pip install numpy" % sys.executable)


def fft_spectrum(values, fs, remove_mean=True):
    """返回 (freqs, mags)。加 Hann 窗，幅度归一化到"单边峰值 LSB"。"""
    np = _numpy()
    arr = np.asarray(values, dtype=float)
    if arr.size < 8:
        raise ValueError("点数太少（%d），FFT 没意义" % arr.size)
    if remove_mean:
        arr = arr - arr.mean()
    win = np.hanning(arr.size)
    spec = np.fft.rfft(arr * win)
    mag = np.abs(spec) * 2.0 / max(1e-12, win.sum())
    freq = np.fft.rfftfreq(arr.size, d=1.0 / float(fs))
    return freq, mag


def fft_peak(freqs, mags, min_bin=1):
    """返回 (峰值频率, 峰值幅度)。min_bin 用来跳过 DC 附近的泄漏。"""
    n = len(mags)
    if n <= min_bin:
        return 0.0, 0.0
    best = min_bin
    for i in range(min_bin, n):
        if mags[i] > mags[best]:
            best = i
    return float(freqs[best]), float(mags[best])


# ---- 无界面：headless 抓取 --------------------------------------------------

def headless_capture(args):
    """不开界面跑一遍：sim -> 解析 -> 统计 -> CSV。用它在无显示/无板环境验链路。"""
    source = make_source(args)
    model = ScopeModel(fs=args.fs)
    target = max(1, int(args.frames))
    deadline = time.time() + max(5.0, target / 5.0)
    got = 0
    while got < target and time.time() < deadline:
        new = model.feed(source.read(65536))
        got += len(new)
    source.close()

    frame = model.frame
    if frame is None:
        print("[headless] 没有收到任何帧")
        return 1
    captured = model.captured[:target]
    out = args.out
    if out is None:
        ensure_dir(args.out_dir)
        out = os.path.join(args.out_dir, "scope_capture_%s.csv" % timestamp())
    rows, fmt = write_csv(out, captured, {
        "source": source.describe(), "fs": model.fs, "rate": model.rate,
        "ns": model.ns, "ch": model.ch, "trigger": 1 if args.no_trigger is False else 0,
        "edge": "R", "level": args.level, "pre": args.pre,
        "bad_frames": model.bad_frames,
    }, fs=model.fs)
    print("[headless] frames=%d 总点数=%d ns=%d fs=%d bad=%d fmt=%s"
          % (len(captured), sum(len(f["values"]) for f in captured), model.ns,
             model.fs, model.bad_frames, fmt))
    print("[headless] CSV -> %s（%d 行数据）" % (out, rows))
    return 0 if (len(captured) == target and model.bad_frames == 0) else 1


def headless_from_capture(args):
    """`--headless --in <cap>`：把真板抓包灌进上位机自己的解析链，再导 CSV/PNG。

    分工（为什么不整条都复用）：
      * **解析**本来就是纯标准库（protocol.StreamDecoder -> ScopeModel），
        界面上那条"串口字节 -> 帧"的路和这里**是同一段代码**，所以
        `model.feed(cap.data)` 能证明"上位机吃得下真板帧"。
      * **导出**直接调界面"导出"按钮用的 write_csv()，CSV 格式与界面上手点
        出来的完全一致。
      * **渲染**拿不出来：波形面板是 pyqtgraph/Qt 的，没有 Qt 就没有绘图路径
        （本模块顶层不许 import Qt，否则 --selftest 就废了）。所以 PNG 交给
        tools/plot_capture.py 的 Pillow 渲染器，喂给它的是**已经过
        ScopeModel 的帧**——PNG 只是证据，解析链才是被证明的那一段。
    """
    import plot_capture      # 同目录；无 Qt/无硬件依赖，顶层只 import accept

    try:
        cap = plot_capture.load_capture(args.in_path)
    except plot_capture.CaptureError as exc:
        print("[headless] %s" % exc, file=sys.stderr)
        return 2
    fs = args.fs
    if "fshw" in cap.facts and args.fs == FS_HW:
        # 没显式 --fs 时用抓包里 banner/STAT 的实测 fshw，别把旧常量 115740
        # 写进真板 CSV 的 t_us 列（2026-11-29 实测 116424，差 0.6%）。
        fs = cap.facts["fshw"]
    model = ScopeModel(fs=fs)
    target = max(1, int(args.frames))
    frames = []
    step = 997               # 怪异的切片边界：顺便验证跨块拼帧（和 --selftest 同套路）
    for i in range(0, len(cap.data), step):
        frames.extend(model.feed(cap.data[i:i + step]))
        if len(frames) >= target:
            break
    frames = [f for f in frames[:target] if f.get("values")]

    if not frames:
        print("[headless] 抓包里没有解出任何帧（bad_frames=%d bad_crc=%d）"
              % (model.bad_frames, model.bad_crc))
        return 1

    # 缺陷 4 的同一件事：流里只要有一行报过 fs=/fclk=，就按实测值算 t_us，
    # 而不是 115740 这个名义常量（差 0.59%）。显式 --fs 仍然优先。
    if args.fs == FS_HW and model.fs_source != "nominal":
        fs = model.fs

    n_csv = sum(1 for f in frames if f.get("source") == "csv")
    print("[headless] %s -> %d 帧（ns=%d fs=%d bad_frames=%d bad_crc=%d gaps=%d；"
          "CSV 档文本行 %d 帧 / A5 5A 二进制 %d 帧）"
          % (os.path.basename(cap.path), len(frames), model.ns, fs,
             model.bad_frames, model.bad_crc, model.seq_gaps,
             n_csv, len(frames) - n_csv))

    meta = {
        "source": "capture:%s" % os.path.basename(cap.path),
        "fs": fs, "rate": model.rate, "ns": model.ns, "ch": model.ch,
        "trigger": (model.trigger if model.stat_seen and model.trigger is not None else 1),
        "edge": model.edge,
        "level": (model.level if model.stat_seen else args.level),
        "pre": args.pre,
        "fclk": model.fclk,
        "meta_src": "stream(STAT)" if model.stat_seen else "panel",
        "bad_frames": model.bad_frames,
    }
    csv_path = args.csv_path or args.out
    if csv_path is None:
        ensure_dir(args.out_dir)
        csv_path = os.path.join(args.out_dir, "scope_capture_%s.csv" % timestamp())
    rows, fmt = write_csv(csv_path, frames, meta, fs=fs)
    print("[headless] CSV -> %s（%d 行，fmt=%s，write_csv()）" % (csv_path, rows, fmt))

    if args.png_path:
        series = [plot_capture.Series.from_values(
            f["seq"], f["ns"], f["ch"], int(f.get("flags", 0)), f["values"])
            for f in frames]
        footer = [
            "frames: %d from %s via ScopeModel.feed() (protocol.StreamDecoder)"
            % (len(frames), os.path.basename(cap.path)),
            "mix   : %d CSV-mode text frame(s) / %d A5 5A binary frame(s)"
            % (n_csv, len(frames) - n_csv),
            "csv   : %s (%d rows, scope_serial.write_csv)"
            % (os.path.basename(csv_path), rows),
        ]
        w, h = plot_capture.render_png(
            args.png_path, series,
            title="EES-331 via scope_serial.py --headless --in: %s"
            % os.path.basename(cap.path),
            footer=footer)
        print("[headless] PNG -> %s（%d x %d px，plot_capture.render_png）"
              % (args.png_path, w, h))
    return 0


# ---- 自测（无 Qt、无硬件） --------------------------------------------------

def selftest(args=None):
    """sim 200 帧 -> 解析 -> 包络抽取 -> CRC -> 断言。返回 0/1。"""
    fails = []
    passed = [0]
    tmpdir = tempfile.mkdtemp(prefix="scope_selftest_")

    def check(name, cond, detail=""):
        if cond:
            passed[0] += 1
            print("[PASS] %-42s %s" % (name, detail))
        else:
            print("[FAIL] %-42s %s" % (name, detail))
            fails.append(name)

    # 1. 200 帧二进制 + 触发：分片喂入，坏帧必须为 0、点数必须对
    sim = SimSource(ns=256, shape="triangle", env=False, fmt="bin", trigger=True,
                    noise=3.0)
    model = ScopeModel(fs=FS_HW)
    blob = b"".join(sim.read(65536, max_frames=1) for _ in range(200))
    frames = []
    step = 97                        # 故意用怪异的切片边界
    for i in range(0, len(blob), step):
        frames.extend(model.feed(blob[i:i + step]))
    points = sum(len(f["values"]) for f in frames)
    check("200 帧全部解出", len(frames) == 200, "frames=%d" % len(frames))
    check("坏帧 = 0", model.bad_frames == 0 and model.bad_crc == 0,
          "bad=%d bad_crc=%d" % (model.bad_frames, model.bad_crc))
    check("点数正确 ns*200", points == 256 * 200 and all(len(f["values"]) == 256
                                                        for f in frames),
          "points=%d" % points)
    check("seq 连续无缺口", model.seq_gaps == 0 and frames[-1]["seq"] == 199,
          "gaps=%d last_seq=%d" % (model.seq_gaps, frames[-1]["seq"]))
    check("触发帧标志", all(f["is_trigger"] for f in frames))

    # 2. CRC：每帧按 SPEC 重算，必须和自己收到的 CRC 一致（独立复算，不信解码器）
    bad_crc = 0
    for raw_frame, frame in zip(_split_raw(blob), frames):
        want = protocol.crc16_ccitt(raw_frame[2:-2])
        got = int.from_bytes(raw_frame[-2:], "little")
        if want != got:
            bad_crc += 1
    check("CRC 独立复算一致", bad_crc == 0, "mismatch=%d" % bad_crc)

    # 3. 坏帧注入：改 3 个 CRC -> 计数 3，且后面的好帧照常解出
    good = protocol.encode_frame([1] * 8, seq=1000)
    corrupt = bytearray(good)
    corrupt[-1] ^= 0xFF
    dec = protocol.StreamDecoder()
    ev = dec.feed(bytes(corrupt) * 3 + good)
    check("注入 3 个坏 CRC", dec.bad_crc == 3 and len(ev) == 1
          and ev[0]["frame"]["seq"] == 1000,
          "bad_crc=%d events=%d" % (dec.bad_crc, len(ev)))

    # 4. 包络：ENV 帧 -> 交错 MIN/MAX -> 拆分，min<=max 且对数 = ns/2
    sim_env = SimSource(ns=256, env=True, fmt="bin", trigger=True, noise=2.0)
    env_model = ScopeModel(fs=FS_HW)
    env_frames = []
    env_blob = b"".join(sim_env.read(65536, max_frames=1) for _ in range(50))
    for i in range(0, len(env_blob), 13):
        env_frames.extend(env_model.feed(env_blob[i:i + 13]))
    pairs = []
    ok_pairs = True
    for f in env_frames:
        if not f["is_env"]:
            ok_pairs = False
            continue
        mins, maxs = protocol.split_envelope(f["values"])
        pairs.append(len(mins))
        if len(mins) != 128 or any(a > b for a, b in zip(mins, maxs)):
            ok_pairs = False
    check("包络 50 帧 flag 正确", len(env_frames) == 50
          and all(f["is_env"] for f in env_frames), "frames=%d" % len(env_frames))
    check("包络拆分 128 对且 min<=max", ok_pairs and pairs and set(pairs) == {128},
          "pairs=%s" % (sorted(set(pairs)) if pairs else "[]"))

    # 5. 包络值确实"包住"原始波形（下包络 <= 上包络，幅度有起伏）
    span = 0
    if env_frames:
        span = max(env_frames[0]["values"][1::2]) - min(env_frames[0]["values"][0::2])
    check("包络有动态范围", bool(env_frames) and span > 500, "span=%d" % span)

    # 6. CSV 档数据源同样能解（Serial Studio 用）
    sim_csv = SimSource(ns=64, fmt="csv", trigger=True, noise=1.0)
    csv_model = ScopeModel(fs=FS_HW)
    csv_blob = b"".join(sim_csv.read(65536, max_frames=1) for _ in range(30))
    csv_frames = csv_model.feed(csv_blob)
    check("CSV 档 30 帧", len(csv_frames) == 30
          and all(len(f["values"]) == 64 for f in csv_frames),
          "frames=%d" % len(csv_frames))

    # 7. CSV 导出：元数据注释行 + 表头 + 行数
    raw_path = os.path.join(tmpdir, "raw.csv")
    rows, fmt = write_csv(raw_path, model.captured[:50], {
        "source": "selftest", "fs": FS_HW, "ns": 256, "bad_frames": 0,
    }, fs=FS_HW)
    meta, header, data = read_csv(raw_path)
    check("CSV 表头/元数据", header == ["seq", "idx", "t_us", "adc"]
          and meta.get("fs") == str(FS_HW) and meta.get("frames") == "50",
          "header=%s meta.fs=%s" % (header, meta.get("fs")))
    check("CSV 行数 = 50*256", rows == 50 * 256 and len(data) == rows,
          "rows=%d" % rows)
    check("CSV 首行数值", data[0] == ["0", "0", "0.000000",
                                    str(model.captured[0]["values"][0])], str(data[0]))

    env_path = os.path.join(tmpdir, "env.csv")
    erows, efmt = write_csv(env_path, env_frames[:10], {"source": "selftest-env"},
                            fs=FS_HW)
    emeta, eheader, edata = read_csv(env_path)
    check("包络 CSV 宽表 min,max", efmt == "env" and eheader == ["seq", "bin", "t_us",
                                                                 "min", "max"]
          and erows == 10 * 128, "fmt=%s rows=%d" % (efmt, erows))

    # 8. FFT（有 numpy 才算；没有就 SKIP，不判失败）
    try:
        freqs, mags = fft_spectrum(model.captured[0]["values"], FS_HW)
        peak_f, peak_a = fft_peak(freqs, mags)
        # 三角波 period=64 样点 -> 115740/64 = 1808.4 Hz
        expect = FS_HW / 64.0
        check("FFT 峰值落在 1/64*fs", abs(peak_f - expect) < expect * 0.15 and peak_a > 100,
              "peak=%.1f Hz (expect %.1f) amp=%.0f" % (peak_f, expect, peak_a))
    except RuntimeError as exc:
        print("[SKIP] %-42s %s" % ("FFT（numpy 未安装）", exc))

    # 9. transport：dry-run 只打印，命令拼装正确
    import io
    from contextlib import redirect_stdout
    buf = io.StringIO()
    tp = DryRunTransport()
    with redirect_stdout(buf):
        tp.send("rate", 2)
        tp.send("EDGE", "F")
    text = buf.getvalue()
    check("dry-run 打印命令", "[dry-run] RATE 2" in text and "[dry-run] EDGE F" in text,
          repr(text.strip().replace("\n", " | ")))
    mb = MailboxTransport()
    with redirect_stdout(io.StringIO()):
        ok = mb.send("STOP")
    check("mailbox 未实现时明确返回 False", ok is False and mb.unsent == ["STOP"])

    # 10. 模型统计：fps 有值、坏帧计数为 0
    check("fps>0 / bad=0", model.fps() >= 0 and model.bad_frames == 0,
          "fps=%.1f" % model.fps())

    # 行数/表头/元数据已验；清掉临时目录
    import shutil
    shutil.rmtree(tmpdir, ignore_errors=True)

    print("-" * 70)
    print("检查项：%d 过 / %d 失败" % (passed[0], len(fails)))
    if fails:
        print("scope_serial.py 自测失败：%s" % ", ".join(fails))
        return 1
    print("scope_serial.py 自测全部通过（无 Qt、无硬件依赖）")
    return 0


def _split_raw(blob):
    """把二进制流切成原始帧字节（自测用，独立于解码器实现）。"""
    out = []
    pos = 0
    n = len(blob)
    while pos + 11 <= n:
        if blob[pos] != 0xA5 or blob[pos + 1] != 0x5A:
            pos += 1
            continue
        ns = int.from_bytes(blob[pos + 7:pos + 9], "little")
        total = 11 + ns * 2 + 2
        if pos + total > n:
            break
        out.append(blob[pos:pos + total])
        pos += total
    return out


# ---- 界面（Qt 只在这里 import） ---------------------------------------------

def _load_qt():
    try:
        import pyqtgraph as pg
        from pyqtgraph.Qt import QtCore, QtGui, QtWidgets
    except Exception as exc:
        raise GuiUnavailable(
            "界面需要 pyqtgraph + PyQt5，当前导入失败：%s\n"
            "  安装：%s -m pip install pyqtgraph PyQt5"
            % (exc, sys.executable))
    return pg, QtCore, QtGui, QtWidgets


def run_gui(args):
    pg, QtCore, QtGui, QtWidgets = _load_qt()

    source = make_source(args)
    model = ScopeModel(fs=args.fs)
    transport = make_transport(args, source)
    env_mode = bool(args.env)

    class ScopeWindow(QtWidgets.QMainWindow):
        def __init__(self):
            super(ScopeWindow, self).__init__()
            self.setWindowTitle("EES331 scope -- %s" % source.describe())
            # 1300 宽：给顶部那行游标读数留够位置（读数比按钮长得多）
            self.resize(1300, 760)
            self.fs = model.fs
            self.ns = args.ns
            self.frame = None
            self._y = []
            self.env_mode = env_mode
            self.cursor_text_cache = ""
            self.transport = transport
            # 自动 Y（缺陷 1）：默认开；操作员手动缩放 Y 或点"满量程 Y"后自动关。
            self.auto_y = True
            self._y_hold = 0        # 连续多少帧"想把 Y 缩得更小"（抑制每帧抖动）
            self._y_snap = True     # 下一帧立刻贴合（构造/恢复/换帧长时）

            # ---- 顶部：读数 + 动作 ----
            top = QtWidgets.QHBoxLayout()
            self.meas = QtWidgets.QLabel("游标：把两条竖线拖到想看的位置")
            self.meas.setStyleSheet("font-family: Consolas; font-size: 12pt;")
            # 读数越长（µs/ΔV/"夹到"提示）越不该把窗口撑宽：横向 sizeHint 设为
            # Ignored，长出来的部分由布局裁切，完整文字放在 tooltip 里。
            self.meas.setMinimumWidth(200)
            self.meas.setSizePolicy(QtWidgets.QSizePolicy.Ignored,
                                    QtWidgets.QSizePolicy.Preferred)
            top.addWidget(self.meas, 1)
            for text, slot in (("导出 CSV", self.on_export),
                               ("FFT", self.on_fft),
                               ("截图", self.on_shot),
                               ("清屏", self.on_clear)):
                btn = QtWidgets.QPushButton(text)
                btn.clicked.connect(slot)
                top.addWidget(btn)

            # ---- 波形 ----
            self.gw = pg.GraphicsLayoutWidget()
            self.plot = self.gw.addPlot(row=0, col=0)
            self.plot.showGrid(x=True, y=True, alpha=0.35)
            self.plot.setLabel("bottom", "样点 idx")
            self.plot.setLabel("left", "ADC (LSB)")
            self.plot.setYRange(Y_FULL[0], Y_FULL[1], padding=0)
            # 操作员自己拖/滚 Y 轴时立刻让出控制权（缺陷 1：自动缩放不许抢手动缩放）。
            # sigRangeChangedManually 只在**用户交互**时发（pyqtgraph ViewBox），
            # 程序里的 setYRange 不会触发，所以这里不会自己把自己关掉。
            self.plot.getViewBox().sigRangeChangedManually.connect(self.on_view_manual)
            self.curve = self.plot.plot(pen=pg.mkPen("#20d0ff", width=1),
                                        name="wave")
            # 包络：两条曲线 + 之间填充
            self.env_min = self.plot.plot(pen=pg.mkPen("#ffd020", width=1))
            self.env_max = self.plot.plot(pen=pg.mkPen("#ff7020", width=1))
            self.env_fill = pg.FillBetweenItem(self.env_min, self.env_max,
                                               brush=pg.mkBrush(255, 180, 40, 60))
            self.plot.addItem(self.env_fill)
            self._set_env_visible(False)

            # 触发位置标记（缺陷 5）：协议头不带触发偏移，帧里也没有 FLAG_TRIG 时
            # 这里根本没有"触发点"可画；所以默认先藏起来，只在真的收到带标志的帧
            # 才显示（以前它一直画在 --trig-pos，看起来像实测位置，其实是装饰）。
            self.trg_line = pg.InfiniteLine(pos=0.0, angle=90, movable=False,
                                            pen=pg.mkPen("#ff40a0", width=1,
                                                         style=QtCore.Qt.DashLine),
                                            label="TRG(帧标志)",
                                            labelOpts={"position": 0.92,
                                                       "color": "#ff40a0"})
            self.trg_line.setToolTip("帧头 flags.bit1（FLAG_TRIG）实测触发帧；"
                                     "协议头不带触发偏移，位置来自 --trig-pos")
            self.plot.addItem(self.trg_line)
            self.trg_line.hide()

            # 两条游标
            self.cursors = []
            for color, pos in (("#ffe040", 64), ("#40ff90", 160)):
                line = pg.InfiniteLine(pos=pos, angle=90, movable=True,
                                       pen=pg.mkPen(color, width=2),
                                       hoverPen=pg.mkPen("#ffffff", width=2))
                line.sigPositionChanged.connect(self.on_cursor_moved)
                self.plot.addItem(line)
                self.cursors.append(line)

            # FFT 子图（默认隐藏）
            self.fft_plot = self.gw.addPlot(row=1, col=0)
            self.fft_plot.setLabel("bottom", "Hz")
            self.fft_plot.setLabel("left", "LSB")
            self.fft_plot.showGrid(x=True, y=True, alpha=0.3)
            self.fft_curve = self.fft_plot.plot(pen=pg.mkPen("#c060ff", width=1))
            self.fft_plot.setVisible(False)

            # ---- 控制面板 ----
            grid = QtWidgets.QGridLayout()
            self.spins = {}
            # 每行的来源小标签：板 = 板子 STAT 回读，设 = 本地面板设的（缺陷 2）
            self.badges = {}
            col = 0
            for name in ("RATE", "NS", "CH", "LVL", "PRE"):
                kind, lo, hi, default = CMD_TABLE[name]
                box = QtWidgets.QWidget()
                lay = QtWidgets.QHBoxLayout(box)
                lay.setContentsMargins(0, 0, 0, 0)
                lay.setSpacing(2)
                spin = QtWidgets.QSpinBox()
                spin.setRange(lo, hi)
                spin.setValue({"NS": args.ns, "LVL": args.level, "CH": args.ch}
                              .get(name, default))
                if name == "NS":
                    spin.setSingleStep(16)
                self.spins[name] = spin
                btn = QtWidgets.QPushButton("SET")
                btn.setToolTip("发送 %s <当前值>" % name)
                btn.clicked.connect(lambda _checked=False, n=name: self.on_param(n))
                badge = self._new_badge("设")
                self.badges[name] = badge
                lay.addWidget(QtWidgets.QLabel(name))
                lay.addWidget(spin)
                lay.addWidget(badge)
                lay.addWidget(btn)
                grid.addWidget(box, 0, col)
                col += 1

            self.btn_trg = QtWidgets.QPushButton("TRG 1")
            self.btn_trg.setCheckable(True)
            self.btn_trg.setChecked(not args.no_trigger)
            self.btn_trg.toggled.connect(self.on_trg)
            grid.addWidget(self.btn_trg, 0, col)
            self.badges["TRG"] = self._new_badge("设")
            grid.addWidget(self.badges["TRG"], 0, col + 1)
            col += 2
            self.btn_edge = QtWidgets.QPushButton("EDGE R")
            self.btn_edge.clicked.connect(self.on_edge)
            grid.addWidget(self.btn_edge, 0, col)
            col += 1
            self.btn_env = QtWidgets.QPushButton("ENV 1" if env_mode else "ENV 0")
            self.btn_env.clicked.connect(self.on_env)
            grid.addWidget(self.btn_env, 0, col)
            self.badges["ENV"] = self._new_badge("设")
            grid.addWidget(self.badges["ENV"], 0, col + 1)

            # 图例 + Y 轴三件套（缺陷 1）：同一行放，别去挤顶部的游标读数，
            # 也别把底部那行命令按钮挤宽。
            yrow = QtWidgets.QHBoxLayout()
            self.lbl_legend = QtWidgets.QLabel(
                "面板值来源：板=板子 STAT 回读（只显示，不再发命令） · 设=本地面板设定")
            self.lbl_legend.setStyleSheet("color:#666; font-size: 9pt;")
            yrow.addWidget(self.lbl_legend, 1)
            self.chk_auto_y = QtWidgets.QCheckBox("自动 Y")
            self.chk_auto_y.setChecked(True)
            self.chk_auto_y.setToolTip("按当前帧幅度自动缩放 Y 轴（手动拖 Y 会自动关掉）")
            self.chk_auto_y.toggled.connect(self.on_auto_y)
            yrow.addWidget(self.chk_auto_y)
            self.btn_yfit = QtWidgets.QPushButton("恢复 Y")
            self.btn_yfit.setToolTip("重新打开自动 Y 并立刻贴合当前帧（手动缩放后点这个）")
            self.btn_yfit.clicked.connect(self.on_y_fit)
            yrow.addWidget(self.btn_yfit)
            self.btn_yfull = QtWidgets.QPushButton("满量程 Y")
            self.btn_yfull.setToolTip("切回 -64..4160 满量程（0..4095 全码域）")
            self.btn_yfull.clicked.connect(self.on_y_full)
            yrow.addWidget(self.btn_yfull)
            grid.addLayout(yrow, 1, 0, 1, max(1, col + 2))

            row1 = QtWidgets.QHBoxLayout()
            for text, slot in (("CAP", self.on_cap),
                               ("PROD 1", self.on_prod),
                               ("STOP", self.on_stop)):
                btn = QtWidgets.QPushButton(text)
                btn.clicked.connect(slot)
                row1.addWidget(btn)
            self.cmd_edit = QtWidgets.QLineEdit()
            self.cmd_edit.setPlaceholderText("手敲命令（SPEC §3），回车发送")
            self.cmd_edit.returnPressed.connect(self.on_cmd_enter)
            row1.addWidget(self.cmd_edit, 1)

            # ---- 日志 ----
            self.log = QtWidgets.QPlainTextEdit()
            self.log.setReadOnly(True)
            self.log.setMaximumBlockCount(300)
            self.log.setFixedHeight(96)
            self.log.setStyleSheet("font-family: Consolas; font-size: 9pt;")

            central = QtWidgets.QWidget()
            lay = QtWidgets.QVBoxLayout(central)
            lay.addLayout(top)
            lay.addWidget(self.gw, 1)
            lay.addLayout(grid)
            lay.addLayout(row1)
            lay.addWidget(self.log)
            self.setCentralWidget(central)

            self.status = self.statusBar()
            self.lbl_status = QtWidgets.QLabel("等待数据…")
            self.lbl_status.setStyleSheet("font-family: Consolas;")
            # 状态栏变长（加了 ovf=/OVF!/fs(名义)）也不许把窗口撑宽
            self.lbl_status.setMinimumWidth(160)
            self.lbl_status.setSizePolicy(QtWidgets.QSizePolicy.Ignored,
                                          QtWidgets.QSizePolicy.Preferred)
            self.status.addWidget(self.lbl_status, 1)

            self._log("transport: %s" % transport.describe())
            self._log("source: %s" % source.describe())
            if isinstance(transport, DryRunTransport):
                self._log("当前是 dry-run：命令只打印，不发到板子（--transport serial 才真发）")

            self.timer = QtCore.QTimer(self)
            self.timer.timeout.connect(self.on_tick)
            self.timer.start(30)
            self._last_status = 0.0

        # -- 小工具 --
        def _log(self, text):
            self.log.appendPlainText(text)

        def _send(self, cmd, *cargs):
            ok = transport.send(cmd, *cargs)
            self._log("%s %s %s" % ("[tx]" if ok else "[tx-fail]", cmd,
                                    " ".join(str(a) for a in cargs)))
            return ok

        def _set_env_visible(self, visible):
            self.env_min.setVisible(visible)
            self.env_max.setVisible(visible)
            self.env_fill.setVisible(visible)
            if visible:
                self.env_fill.setVisible(True)

        # -- "板/设"来源标签（缺陷 2）--
        def _new_badge(self, text):
            """每行一个小标签：板=板子 STAT 回读，设=本地面板设定。"""
            badge = QtWidgets.QLabel(text)
            badge.setFixedWidth(14)
            badge.setAlignment(QtCore.Qt.AlignCenter)
            self._paint_badge(badge, text)
            return badge

        @staticmethod
        def _paint_badge(badge, text):
            if text == "板":
                badge.setStyleSheet("font-size:9pt;color:#1a7f37;font-weight:bold;")
                badge.setToolTip("值来自板子 STAT 回读（只显示，不会因此发命令）")
            else:
                badge.setStyleSheet("font-size:9pt;color:#b06000;")
                badge.setToolTip("值是你刚在面板上设的（还没被板子回读确认）")

        def _set_badge(self, name, text):
            badge = self.badges.get(name)
            if badge is not None and badge.text() != text:
                badge.setText(text)
                self._paint_badge(badge, text)

        def _sync_panel_from_stream(self):
            """把板子 STAT 回读值写回控件，**不发任何命令**（缺陷 2）。

            之前 `_on_reply` 只吃 fs/rate/ns/ch，lvl/trg/env/fmt 全丢；真板明明
            报 ns=1024 lvl=2560 trg=0，面板却停在 --ns 256 / --level 2048，
            按一下 `SET NS` 就把板子重新配成 256 点，CSV 元数据也跟着说谎。
            """
            if not model.stat_seen:
                return
            changed = []
            for name, want in (("RATE", model.rate), ("NS", model.ns),
                               ("CH", model.ch), ("LVL", model.level)):
                spin = self.spins.get(name)
                if spin is None or want is None:
                    continue
                if spin.value() != int(want):
                    # blockSignals 只是防"同步 -> 命令"的回环；面板 spin 本来也
                    # 没连 valueChanged，但显式挡住更安全。
                    spin.blockSignals(True)
                    spin.setValue(int(want))
                    spin.blockSignals(False)
                    changed.append("%s=%d" % (name, int(want)))
                self._set_badge(name, "板")
            if model.trigger is not None:
                want = bool(model.trigger)
                if self.btn_trg.isChecked() != want:
                    # 可勾选按钮必须挡信号，否则 setChecked 会触发 on_trg -> 发命令
                    self.btn_trg.blockSignals(True)
                    self.btn_trg.setChecked(want)
                    self.btn_trg.blockSignals(False)
                    changed.append("TRG=%d" % int(want))
                self.btn_trg.setText("TRG %d" % int(want))
                self._set_badge("TRG", "板")
            if model.env is not None:
                want = bool(model.env)
                if self.env_mode != want:
                    self.env_mode = want
                    changed.append("ENV=%d" % int(want))
                self.btn_env.setText("ENV %d" % int(want))
                self._set_badge("ENV", "板")
            if changed:
                self._log("< STAT 回读同步面板：%s（未发命令）" % " ".join(changed))

        # -- Y 轴自动缩放（缺陷 1）--
        def on_auto_y(self, checked):
            self.auto_y = bool(checked)
            if self.auto_y:
                self._y_hold = 0
                self._y_snap = True
                self._fit_y_now()
                self._log("自动 Y 开：按当前帧幅度缩放")
            else:
                self._log("自动 Y 关：Y 轴听你的（点『恢复 Y』回到自动）")

        def on_y_fit(self):
            """恢复 Y：重新打开自动并立刻贴合当前帧（手动缩放后的出口）。"""
            self._y_hold = 0
            if not self.chk_auto_y.isChecked():
                self.chk_auto_y.blockSignals(True)
                self.chk_auto_y.setChecked(True)
                self.chk_auto_y.blockSignals(False)
            self.auto_y = True
            self._fit_y_now()

        def on_y_full(self):
            """满量程 Y：保留 -64..4160 这个"看得见全部码域"的视角。"""
            self.auto_y = False
            if self.chk_auto_y.isChecked():
                self.chk_auto_y.blockSignals(True)
                self.chk_auto_y.setChecked(False)
                self.chk_auto_y.blockSignals(False)
            self.plot.setYRange(Y_FULL[0], Y_FULL[1], padding=0)
            self._log("Y 轴切到满量程 %d..%d LSB（自动 Y 已关）"
                      % (int(Y_FULL[0]), int(Y_FULL[1])))

        def on_view_manual(self, axes):
            """用户拖/滚了视图：别抢操作员的缩放（缺陷 1）。"""
            try:
                touched_y = bool(axes[1])
            except (TypeError, IndexError):
                touched_y = True
            if touched_y and self.auto_y:
                self.auto_y = False
                if self.chk_auto_y.isChecked():
                    self.chk_auto_y.blockSignals(True)
                    self.chk_auto_y.setChecked(False)
                    self.chk_auto_y.blockSignals(False)
                self._log("检测到手动缩放 Y：自动 Y 已关（点『恢复 Y』重新自动）")

        def _fit_y_now(self):
            """立刻按当前帧（含包络上下包）适配一次 Y。"""
            if not self._y:
                self.plot.setYRange(Y_FULL[0], Y_FULL[1], padding=0)
                return
            self._y_hold = 0
            self._apply_y(min(self._y), max(self._y), force=True)

        def _apply_y(self, lo, hi, force=False):
            """把 Y 轴凑到 [lo, hi]（带余量）。

            放大（展开）立刻生效；缩小要连续 Y_CONTRACT_FRAMES 帧都更小才动，
            否则真板 21 LSB 的波形会每帧上下抖一下（缺陷 1 的"抖动"要求）。
            """
            if not self.auto_y and not force:
                return
            lo, hi = float(lo), float(hi)
            if hi - lo < Y_MIN_SPAN:            # 跨度太小 -> 只剩噪声毛刺
                mid = 0.5 * (lo + hi)
                lo, hi = mid - Y_MIN_SPAN / 2.0, mid + Y_MIN_SPAN / 2.0
            pad = (hi - lo) * Y_PAD
            want_lo, want_hi = lo - pad, hi + pad
            if force or self._y_snap:
                # 构造后第一帧 / 点『恢复 Y』/ 换了帧长：立刻贴合，别等 45 帧
                self._y_snap = False
                self._y_hold = 0
                self.plot.setYRange(want_lo, want_hi, padding=0)
                return
            cur = self.plot.viewRange()[1]
            cur_lo, cur_hi = float(cur[0]), float(cur[1])
            wider = (want_hi - want_lo) >= (cur_hi - cur_lo)
            outside = want_lo < cur_lo or want_hi > cur_hi
            if wider or outside:
                self._y_hold = 0
                self.plot.setYRange(want_lo, want_hi, padding=0)
                return
            self._y_hold += 1
            if self._y_hold >= Y_CONTRACT_FRAMES:
                self._y_hold = 0
                self.plot.setYRange(want_lo, want_hi, padding=0)

        # -- 定时拉数据 --
        def on_tick(self):
            data = source.read(65536)
            frames = model.feed(data)
            if model.replies:
                for line in model.replies[-3:]:
                    if line:
                        self._log("< %s" % line)
                model.replies = []
            if model.ovf_events:               # 溢出只在跳变时打一行（缺陷 3）
                for line in model.ovf_events:
                    self._log("! %s" % line)
                model.ovf_events = []
            if model.stat_seen:
                self._sync_panel_from_stream()
            if frames:
                self._update_frame(frames[-1])
            now = time.time()
            if now - self._last_status > 0.25:
                self._last_status = now
                self._update_status()

        def _update_frame(self, frame):
            self.frame = frame
            self.fs = model.fs
            self.ns = frame["ns"]
            vals = frame["values"]
            if frame.get("is_env"):
                mins, maxs = protocol.split_envelope(vals)
                x = list(range(len(mins)))
                self.curve.setData([], [])
                self.env_min.setData(x, mins)
                self.env_max.setData(x, maxs)
                self._set_env_visible(True)
                n = len(mins)
                self.plot.setLabel("bottom", "包络 bin（%d 对 MIN/MAX）" % n)
                self._y = maxs
                y_lo, y_hi = min(mins), max(maxs)
            else:
                x = list(range(len(vals)))
                self._set_env_visible(False)
                self.curve.setData(x, vals)
                n = len(vals)
                self.plot.setLabel("bottom", "样点 idx")
                self._y = vals
                y_lo, y_hi = min(vals), max(vals)
            # 只在帧长变化时重设 X 范围，别把用户手动缩放每帧都清掉
            if getattr(self, "_xn", None) != n:
                self.plot.setXRange(0, max(1, n - 1), padding=0)
                self._xn = n
                self._y_snap = True            # 帧长变了，Y 也重新贴合一次
            if self._y:
                self._apply_y(y_lo, y_hi)
            # 触发标记（缺陷 5）：只有帧头真的带 FLAG_TRIG 才画；STAT 说 trg=0
            # 也一律不画。以前无条件按 --trig-pos 摆一条，压根不是实测位置。
            if frame.get("is_trigger") and model.trigger != 0:
                self.trg_line.setPos(args.trig_pos * max(1, n - 1))
                self.trg_line.show()
            else:
                self.trg_line.hide()
            self.on_cursor_moved()

        def _update_status(self):
            self.lbl_status.setText(status_line(model, transport.describe()))
            if model.ovf_frames or model.ovf_stat:
                # 溢出时整条状态栏标红：真板 flags=0x04 以前界面上完全看不到
                self.lbl_status.setStyleSheet(
                    "font-family: Consolas; color:#ffffff; background:#a02020;")
            else:
                self.lbl_status.setStyleSheet("font-family: Consolas;")

        # -- 游标读数 --
        def on_cursor_moved(self, *_args):
            if not self._y:
                return
            a = self.cursors[0].value()
            b = self.cursors[1].value()
            n = len(self._y)
            ia = max(0, min(n - 1, int(round(a))))
            ib = max(0, min(n - 1, int(round(b))))
            clamped = (int(round(a)) != ia) or (int(round(b)) != ib)
            lo, hi = min(ia, ib), max(ia, ib)
            if ia == ib:
                # 短帧（例如 --ns 16）两条游标会夹到同一个样点：老实说 Δt 不知道，
                # 不要拿 0 样点去算出一个像模像样的 "Δt = 0.0 µs"（以前就是这样）。
                txt = ("游标  A=#%d  B=#%d   Δt = —（同一采样点，n=%d）   ΔV = 0 LSB"
                       % (lo, hi, n))
            else:
                dv = self._y[hi] - self._y[lo]
                dt = (hi - lo) * dt_us(self.fs)
                txt = ("游标  A=#%d (%+.1f µs)  B=#%d (%+.1f µs)   "
                       "Δt = %.1f µs / %d 样点   ΔV = %+d LSB"
                       % (lo, lo * dt_us(self.fs), hi, hi * dt_us(self.fs), dt,
                          hi - lo, dv))
            if clamped:
                txt += "   ［游标夹到 0..%d，本帧只有 %d 点］" % (n - 1, n)
            self.meas.setText(txt)
            self.meas.setToolTip(txt)       # 标签被裁切时鼠标一悬停还能看全

        # -- 命令 --
        def on_param(self, name):
            """把 spinbox 的值作为命令发出去（RATE/NS/CH/LVL/PRE）。"""
            self._set_badge(name, "设")     # 面板值 -> 还没被板子 STAT 回读确认
            self._send(name, self.spins[name].value())

        def on_cap(self):
            self._send("CAP")

        def on_prod(self):
            self._send("PROD", 1)

        def on_stop(self):
            self._send("STOP")

        def on_trg(self, checked):
            self.btn_trg.setText("TRG 1" if checked else "TRG 0")
            self._set_badge("TRG", "设")
            self._send("TRG", 1 if checked else 0)

        def on_edge(self):
            cur = "R" if self.btn_edge.text().endswith("R") else "F"
            nxt = "F" if cur == "R" else "R"
            self.btn_edge.setText("EDGE %s" % nxt)
            self._send("EDGE", nxt)

        def on_env(self):
            self.env_mode = not self.env_mode
            self.btn_env.setText("ENV 1" if self.env_mode else "ENV 0")
            self._set_badge("ENV", "设")
            self._send("ENV", 1 if self.env_mode else 0)

        def on_cmd_enter(self):
            text = self.cmd_edit.text().strip()
            if not text:
                return
            parts = text.split()
            self._send(parts[0].upper(), *parts[1:])
            self.cmd_edit.clear()

        # -- 数据动作 --
        def _export_meta(self):
            """导出元数据：收到过 STAT 就用**流里的真值**，没收到才退回面板值（缺陷 2）。

            以前固定抄面板：真板 STAT 明明 lvl=2560 trg=0，CSV 却写
            `level=2048 trigger=1`（面板默认值），导出文件在说谎。
            PRE 是纯发命令用的、STAT 不带，只能取面板值。
            """
            base = {
                "source": source.describe(), "fs": model.fs,
                "rate": model.rate, "ns": model.ns, "ch": model.ch,
                "pre": self.spins["PRE"].value(),
                "bad_frames": model.bad_frames,
            }
            if model.stat_seen:
                # STAT 没带 trg= 的极端情况下才退回面板勾选状态
                trg = model.trigger
                base.update({
                    "trigger": (1 if trg else 0) if trg is not None
                               else (1 if self.btn_trg.isChecked() else 0),
                    "edge": model.edge,
                    "level": model.level,
                    "fclk": model.fclk,
                    "meta_src": "stream(STAT)",
                })
            else:
                base.update({
                    "trigger": 1 if self.btn_trg.isChecked() else 0,
                    "edge": "R" if self.btn_edge.text().endswith("R") else "F",
                    "level": self.spins["LVL"].value(),
                    "fclk": model.fclk,
                    "meta_src": "panel",
                })
            return base

        def on_export(self):
            frames = model.captured
            if not frames:
                self._log("没有数据可导出（先 CAP 或等几帧）")
                return
            path = os.path.join(args.out_dir,
                                "scope_capture_%s.csv" % timestamp())
            try:
                meta = self._export_meta()
                rows, fmt = write_csv(path, frames, meta, fs=model.fs)
            except Exception as exc:
                self._log("导出失败：%s" % exc)
                return
            self._log("导出 %d 帧 / %d 行 (%s) -> %s  [元数据来源 %s]"
                      % (len(frames), rows, fmt, path, meta.get("meta_src")))

        def on_fft(self):
            if not self.frame or self.frame.get("is_env"):
                self._log("FFT 需要普通帧（ENV 0）")
                return
            try:
                freqs, mags = fft_spectrum(self.frame["values"], self.fs)
            except Exception as exc:
                self._log("FFT 不可用：%s" % exc)
                return
            visible = not self.fft_plot.isVisible()
            self.fft_plot.setVisible(visible)
            if not visible:
                return
            self.fft_curve.setData(list(freqs), list(mags))
            peak_f, peak_a = fft_peak(freqs, mags)
            self._log("FFT 峰值 %.1f Hz (%.0f LSB)，1/Δt=%.1f Hz"
                      % (peak_f, peak_a, self.fs))

        def on_shot(self):
            ensure_dir(args.out_dir)
            path = os.path.join(args.out_dir, "scope_shot_%s.png" % timestamp())
            ok = self.grab().save(path)
            self._log("截图 %s -> %s" % ("成功" if ok else "失败", path))

        def on_clear(self):
            model.captured = []
            self.curve.setData([], [])
            self._set_env_visible(False)
            self._log("清空已捕获数据")

        def closeEvent(self, event):
            self.timer.stop()
            try:
                transport.close()
            finally:
                source.close()
            event.accept()

    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(sys.argv[:1])
    win = ScopeWindow()
    win.show()

    if args.shot:
        def _grab():
            path = args.shot
            ensure_dir(os.path.dirname(os.path.abspath(path)))
            print("[shot] 状态栏: %s" % win.lbl_status.text())
            print("[shot] 游标:   %s" % win.meas.text())
            ok = bool(win.grab().save(path))
            print("[shot] 截图 %s -> %s" % ("成功" if ok else "失败", path))
            if args.autoquit:
                win.close()

        QtCore.QTimer.singleShot(int(max(0.0, args.shot_delay) * 1000), _grab)
    if args.autoquit and args.autoquit > 0:
        QtCore.QTimer.singleShot(int(args.autoquit * 1000), win.close)
    run = getattr(app, "exec", None) or getattr(app, "exec_")
    return run()


# ---- 命令行 ----------------------------------------------------------------

def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="scope_serial.py",
        description="EES331 台架示波器上位机（pyqtgraph）。模块顶层不 import Qt。",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""例子：
  python tools/scope_serial.py --sim
  python tools/scope_serial.py --sim --shape triangle --ns 1024 --env
  python tools/scope_serial.py --port COM13 --transport serial
  python tools/scope_serial.py --selftest
  python tools/scope_serial.py --sim --headless --frames 200
""")
    src = p.add_argument_group("数据源")
    src.add_argument("--sim", action="store_true", help="用内置伪造帧源（无板演示）")
    src.add_argument("--port", default=None, metavar="COMn",
                     help="真串口，例如 COM13")
    src.add_argument("--baud", type=int, default=115200)
    src.add_argument("--sim-format", choices=("bin", "csv"), default="bin",
                     help="仿真源发二进制帧还是 CSV 帧（默认 bin）")
    src.add_argument("--shape", choices=SHAPES, default="triangle")
    src.add_argument("--period", type=int, default=64, help="波形周期（样点）")
    src.add_argument("--noise", type=float, default=6.0, help="噪声 sigma（LSB）")
    src.add_argument("--no-trigger", action="store_true",
                     help="仿真源不模拟触发（波形会跑）")
    src.add_argument("--fs", type=int, default=FS_HW,
                     help="采样率，默认 %d（=fclk/312）" % FS_HW)

    cfg = p.add_argument_group("帧/显示配置")
    cfg.add_argument("--ns", type=int, default=256, help="仿真帧长")
    cfg.add_argument("--ch", type=int, default=0, choices=(0, 1, 2))
    cfg.add_argument("--level", type=int, default=2048, help="仿真/触发电平")
    cfg.add_argument("--pre", type=int, default=0, help="PRE 预触发帧数（仅命令用）")
    cfg.add_argument("--env", action="store_true", help="从包络模式开始（ENV 1）")
    cfg.add_argument("--trig-pos", type=float, default=0.5,
                     help="触发标记在帧内的位置比例（默认 0.5；协议头不带触发偏移）")
    cfg.add_argument("--transport", choices=("dry", "serial", "mailbox"),
                     default="dry", help="命令通道，默认 dry-run 只打印")
    cfg.add_argument("--xsdb", default=r"D:\vivado\2025.2\Vivado\bin\xsdb.bat",
                     help="mailbox transport 的 xsdb 路径（占位用）")
    cfg.add_argument("--out-dir", default="artifacts", help="CSV/截图输出目录")
    cfg.add_argument("--autoquit", type=float, default=0.0,
                     help="秒数后自动关窗（自检/演示用）")
    cfg.add_argument("--shot", default=None,
                     help="自动截图到该路径（配合 --autoquit 做无头验证）")
    cfg.add_argument("--shot-delay", type=float, default=1.0,
                     help="截图前等待秒数（默认 1.0）")
    cfg.add_argument("--offscreen", action="store_true",
                     help="用 Qt offscreen 平台（无显示器时验证界面能否构建）")

    act = p.add_argument_group("动作")
    act.add_argument("--selftest", action="store_true", help="无 Qt/无硬件自检")
    act.add_argument("--headless", action="store_true", help="不开界面跑 N 帧并导 CSV")
    act.add_argument("--frames", type=int, default=200, help="headless 抓取帧数")
    act.add_argument("--out", default=None, help="headless 输出 CSV 路径")
    act.add_argument("--in", dest="in_path", default=None, metavar="CAPTURE",
                     help="headless 的输入改用真板抓包（cap_*.bin/.txt，"
                          "tools/capture.py 的产物），隐含 --headless")
    act.add_argument("--csv", dest="csv_path", default=None, metavar="OUT.CSV",
                     help="--in 模式的 CSV 路径（同 --out；走 write_csv()）")
    act.add_argument("--png", dest="png_path", default=None, metavar="OUT.PNG",
                     help="--in 模式额外出一张 PNG（交给 tools/plot_capture.py 画）")
    return p.parse_args(argv)


def main(argv=None):
    force_utf8_stdio()
    args = parse_args(argv)
    if args.sim and args.port:
        print("--sim 和 --port 只能二选一", file=sys.stderr)
        return 2
    if args.in_path and (args.sim or args.port):
        print("--in 与 --sim/--port 只能二选一", file=sys.stderr)
        return 2
    if args.selftest:
        return selftest(args)
    if args.in_path:
        args.headless = True       # --in 本身就是"不开界面对着一份抓包跑"
    if args.headless:
        if args.in_path:
            try:
                return headless_from_capture(args)
            except GuiUnavailable as exc:
                print("\n[数据源不可用] %s\n" % exc, file=sys.stderr)
                return 2
        if not args.sim and not args.port:
            print("--headless 需要 --sim / --port / --in", file=sys.stderr)
            return 2
        try:
            return headless_capture(args)
        except GuiUnavailable as exc:
            print("\n[数据源不可用] %s\n" % exc, file=sys.stderr)
            return 2
    if not args.sim and not args.port:
        print("需要数据源：--sim（无板演示）或 --port COM13（真串口）。", file=sys.stderr)
        print("  例：python tools/scope_serial.py --sim", file=sys.stderr)
        print("  自检：python tools/scope_serial.py --selftest", file=sys.stderr)
        return 2
    if args.offscreen:
        os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    try:
        return run_gui(args)
    except GuiUnavailable as exc:
        print("\n[启动失败] %s\n" % exc, file=sys.stderr)
        print("  无界面替代：--selftest / --headless --frames 200", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
