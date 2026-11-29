#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# SPDX-License-Identifier: MIT
"""plot_capture.py -- turn a tools/capture.py capture into a CSV + a PNG.

Why this tool exists: `tools/capture.py` writes `artifacts/logs/cap_<stamp>.bin/.txt`
and `diag/accept.py` can scan the A5 5A frames out of it, but both only give
numbers a machine can read.  This tool makes the same bytes viewable by a human
without Qt and without matplotlib (Pillow only): one panel per frame, a 12-bit
code axis, a light grid, and a per-frame min/max/mean caption.

Input:
    a `cap_*.bin` (raw port bytes; the sibling `cap_*.txt` supplies the
    `# SCAP bytes= secs= tbin= com= cmds=` header), or the `cap_*.txt`
    itself (the sibling `.bin` is used for frame parsing -- the .txt is a
    lossy utf-8 decode of the byte stream, so binary frames must be read
    from the .bin; if there is no .bin, this tool says so and exits 1).

Output:
    --csv  seq,ns,ch,idx,value,code            (one row per payload word)
    --png  >= 1200 px wide, one panel per frame, caption with min/max/mean

usage:
    python tools/plot_capture.py artifacts/logs/cap_20261129_153907.bin \
        --frames 4 --csv artifacts/demo/scope_raw.csv \
        --png artifacts/demo/scope_raw.png

exit codes: 0 ok / 2 bad input (missing, unreadable, not a capture) /
            1 nothing parsed (no CRC-good frame in the bytes).

★ ADC word layout (do not guess, read the source):
  `sw/ps/scope_v1.h` defines SCOPE_ADC_SHIFT=4 / SCOPE_ADC_MASK=0x0FFF for the
  **XADC result register** (12-bit result left-aligned in [15:4]).  But the frame
  writer `fifo_drain()` in `sw/ps/scope_v1.c` already does
  `(mmio_rd(IDX_ADC_DATA) >> SCOPE_ADC_SHIFT) & SCOPE_ADC_MASK`, so the payload
  word on the wire IS the 12-bit code, right-aligned (measured 2026-11-29:
  words 2554..2576, low nibbles vary -> definitely not left-aligned).
  This tool therefore derives `code` from the bytes and prints the rule it used:
  payload left-aligned (every word a multiple of 16 and some word > mask) =>
  code = value >> shift; otherwise code = value & mask.  Never assumed silently.

The constants themselves are read from `sw/ps/scope_v1.h` when that file is
next to this repo; the built-in fallbacks (4 / 0x0FFF) are only used when the
header cannot be read, and the stdout block always says which source won.
"""

from __future__ import annotations

import argparse
import csv
import math
import os
import re
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(_HERE)
_DIAG = os.path.join(REPO_ROOT, "diag")
if _DIAG not in sys.path:
    sys.path.insert(0, _DIAG)

import accept  # noqa: E402  diag/accept.py: frame decode + CRC (single source of truth)

TOOL = "plot_capture.py"
TOOL_VER = "0.1.0"

ADC_HEADER_REL = os.path.join("sw", "ps", "scope_v1.h")
ADC_SHIFT_DEFAULT = 4          # SCOPE_ADC_SHIFT，见 scope_v1.h
ADC_MASK_DEFAULT = 0x0FFF      # SCOPE_ADC_MASK
SOF = accept.SOF
FRAME_OVERHEAD = 13            # SCOPE_PKT_OVERHEAD：2+1+4+2+1+1 头 + 2 B CRC

# 渲染配色（tab10 前 8 色，白底可读；逐帧循环使用）
PALETTE = (
    (31, 119, 180), (214, 39, 40), (44, 160, 44), (148, 103, 189),
    (255, 127, 14), (23, 190, 207), (227, 119, 194), (140, 86, 75),
)
INK = (32, 32, 32)
MUTED = (95, 95, 95)
GRID = (226, 226, 226)
AXIS = (150, 150, 150)
PANEL = (250, 250, 250)
BG = (255, 255, 255)


class CaptureError(Exception):
    """输入不是可读的抓包（文件不存在/读不了）——对应退出码 2。"""


def say(line=""):
    """打印一行，绝不让 cp936 控制台因为非 ASCII 字节抛异常（同 capture.py）。"""
    sys.stdout.write(str(line).encode("ascii", "backslashreplace").decode("ascii") + "\n")
    sys.stdout.flush()


# ---------------------------------------------------------------------------
# 1. ADC 码字布局：从 sw/ps/scope_v1.h 读，读不到才用兜底常量
# ---------------------------------------------------------------------------

def read_adc_layout(header_path=None):
    """返回 (shift, mask, source_text)。

    只认这两行的字面值：`#define SCOPE_ADC_SHIFT 4` / `#define SCOPE_ADC_MASK 0x0FFFU`。
    解析失败（文件不在/行被改名）就退回默认值，并把来源写清楚——不静默猜。
    """
    path = header_path or os.path.join(REPO_ROOT, ADC_HEADER_REL)
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError as exc:
        return (ADC_SHIFT_DEFAULT, ADC_MASK_DEFAULT,
                "defaults (%s unreadable: %s)" % (ADC_HEADER_REL, exc.__class__.__name__))

    m_shift = re.search(r"^\s*#define\s+SCOPE_ADC_SHIFT\s+(\d+)", text, re.M)
    m_mask = re.search(r"^\s*#define\s+SCOPE_ADC_MASK\s+0x([0-9A-Fa-f]+)", text, re.M)
    if not (m_shift and m_mask):
        return (ADC_SHIFT_DEFAULT, ADC_MASK_DEFAULT,
                "defaults (%s: define not found)" % ADC_HEADER_REL)
    return (int(m_shift.group(1)), int(m_mask.group(1), 16),
            "%s (SCOPE_ADC_SHIFT=%s, SCOPE_ADC_MASK=0x%04X)"
            % (ADC_HEADER_REL, m_shift.group(1), int(m_mask.group(1), 16)))


def detect_adc_rule(values, shift, mask):
    """按**实际字节**判断 payload 是左对齐原始寄存器还是已是 12 位码。

    返回 (shift_to_use, rule_text, left_aligned)。shift_to_use=0 表示 payload
    已经是码，直接 & mask 就够。
    """
    if not values:
        return 0, "no samples", False
    top = max(values)
    if top <= mask:
        return 0, ("max word 0x%04X (all parsed frames) <= mask 0x%04X: payload "
                   "already holds the 12-bit code (right-aligned)" % (top, mask)), False
    if all((v & 0x0F) == 0 for v in values):
        return shift, ("max word 0x%04X > mask 0x%04X and every word is a multiple "
                       "of 16: payload is the left-aligned XADC register, "
                       "code = value >> %d" % (top, mask, shift)), True
    return 0, ("max word 0x%04X > mask 0x%04X but low nibbles vary: unknown layout, "
               "masking with 0x%04X (check sw/ps/scope_v1.c fifo_drain())"
               % (top, mask, mask)), False


def adc_code(value, shift, mask):
    """payload 字 -> 12 位 ADC 码。shift=0 表示字本身就是码（& mask 防越界）。"""
    if shift:
        return (value >> shift) & mask
    return value & mask


# ---------------------------------------------------------------------------
# 2. 抓包加载：.bin 取字节、.txt 取 `# SCAP` 头（二进制帧永远从 .bin 读）
# ---------------------------------------------------------------------------

def parse_scap_header(line):
    """`# SCAP bytes=.. secs=.. tbin=.. com=.. cmds=..` -> dict。

    `cmds=` 的值里有空格（"FMT 1"），所以它必须最后切、切到行尾——与
    diag/accept.py RawCaptureTransport 的解析口径一致。
    """
    meta = {}
    if not line.startswith("# SCAP"):
        return meta
    body, _, cmds = line.partition("cmds=")
    meta["cmds"] = cmds.strip()
    for tok in body.split()[2:]:
        if "=" in tok:
            key, val = tok.split("=", 1)
            meta[key] = val
    return meta


class Capture(object):
    """一份抓包：字节流 + SCAP 头 + 从文本里读到的事实（fshw= 等）。"""

    __slots__ = ("path", "bin_path", "txt_path", "data", "meta", "facts", "notes")

    def __init__(self, path, bin_path, txt_path, data, meta, facts, notes):
        self.path = path
        self.bin_path = bin_path
        self.txt_path = txt_path
        self.data = data
        self.meta = meta
        self.facts = facts
        self.notes = notes


_TEXT_FACT_RE = re.compile(r"\bfshw=(\d+)")


def load_capture(path):
    """读一份 cap_*.bin/.txt。返回 Capture；不可读/不存在 -> CaptureError。"""
    abspath = os.path.abspath(os.path.expanduser(str(path)))
    if not os.path.exists(abspath):
        raise CaptureError("no such file: %s" % abspath)
    if os.path.isdir(abspath):
        raise CaptureError("is a directory, not a capture: %s" % abspath)

    root, ext = os.path.splitext(abspath)
    ext = ext.lower()
    notes = []
    bin_path = txt_path = None

    if ext in (".bin", ".raw", ".dat"):
        bin_path = abspath
        if os.path.isfile(root + ".txt"):
            txt_path = root + ".txt"
    elif ext in (".txt", ".log"):
        txt_path = abspath
        if os.path.isfile(root + ".bin"):
            bin_path = root + ".bin"
    else:
        # 未知后缀：看头部有没有 SOF，有就当二进制，否则当文本
        try:
            with open(abspath, "rb") as fh:
                head = fh.read(65536)
        except OSError as exc:
            raise CaptureError("cannot read %s: %s" % (abspath, exc))
        if SOF in head:
            bin_path = abspath
            if os.path.isfile(root + ".txt"):
                txt_path = root + ".txt"
        else:
            txt_path = abspath
            if os.path.isfile(root + ".bin"):
                bin_path = root + ".bin"
            else:
                notes.append("input has no SOF in its first 64 KiB and no sibling "
                             ".bin; a .txt alone cannot carry binary frames")

    meta = {}
    facts = {}
    if txt_path:
        try:
            with open(txt_path, "r", encoding="utf-8", errors="replace") as fh:
                first = fh.readline()
                head = first + fh.read(16384)
        except OSError as exc:
            raise CaptureError("cannot read %s: %s" % (txt_path, exc))
        meta = parse_scap_header(first.rstrip("\r\n"))
        m = _TEXT_FACT_RE.search(head)
        if m:
            facts["fshw"] = int(m.group(1))

    if bin_path:
        try:
            with open(bin_path, "rb") as fh:
                data = fh.read()
        except OSError as exc:
            raise CaptureError("cannot read %s: %s" % (bin_path, exc))
    else:
        # 只有 .txt：按字节硬读。二进制帧在 .txt 里已经被 utf-8/replace 破坏，
        # 扫出来的帧数通常为 0 —— 这里不假装能救回来，交给调用方报退出码 1。
        try:
            with open(txt_path, "rb") as fh:
                data = fh.read()
        except OSError as exc:
            raise CaptureError("cannot read %s: %s" % (txt_path, exc))
        notes.append("only a .txt was available (no sibling .bin): binary frames in "
                     "a text dump are lossy, expect nothing to parse")

        # .txt 的第一行是 SCAP 头而不是流的一部分：把它剥掉，免得多一条假错误
        nl = data.find(b"\n")
        if nl >= 0 and data.startswith(b"# SCAP"):
            data = data[nl + 1:]

    if not data:
        raise CaptureError("capture is empty: %s" % abspath)
    return Capture(abspath, bin_path, txt_path, data, meta, facts, notes)


# ---------------------------------------------------------------------------
# 3. 帧 -> Series（渲染/CSV 都只认这个形状，accept.Frame 与 scope_serial 的
#    dict 都能转换成它）
# ---------------------------------------------------------------------------

class Series(object):
    """一帧的绘图/导出数据：原始 payload 字 + 12 位码。"""

    __slots__ = ("seq", "ns", "ch", "flags", "values", "codes")

    def __init__(self, seq, ns, ch, flags, values, codes):
        self.seq = int(seq)
        self.ns = int(ns)
        self.ch = int(ch)
        self.flags = int(flags)
        self.values = values
        self.codes = codes

    @property
    def env(self):
        # SCOPE_FLAG_ENV = bit0；包络帧的 payload 是 MIN/MAX 交错
        return bool(self.flags & 0x01)

    @classmethod
    def from_values(cls, seq, ns, ch, flags, values, shift=0, mask=ADC_MASK_DEFAULT):
        vals = [int(v) for v in values]
        return cls(seq, ns, ch, flags, vals, [adc_code(v, shift, mask) for v in vals])

    @classmethod
    def from_frame(cls, frame, shift=0, mask=ADC_MASK_DEFAULT):
        return cls.from_values(frame.seq, frame.ns, frame.ch, frame.flags,
                               frame.values, shift, mask)


def series_from_frames(frames, shift=0, mask=ADC_MASK_DEFAULT):
    return [Series.from_frame(f, shift, mask) for f in frames]


def sample_values(frames):
    """把若干 accept.Frame 的 payload 展平成一个整数列表（判布局用）。"""
    out = []
    for frame in frames:
        out.extend(frame.values)
    return out


# ---------------------------------------------------------------------------
# 4. 统计
# ---------------------------------------------------------------------------

def basic_stats(codes):
    """min/max/mean/std/span —— 整数求和，避免大 n 时的浮点累积误差。"""
    n = len(codes)
    if n == 0:
        return {"n": 0, "min": 0, "max": 0, "mean": 0.0, "std": 0.0, "span": 0}
    total = 0
    total_sq = 0
    lo = codes[0]
    hi = codes[0]
    for v in codes:
        total += v
        total_sq += v * v
        if v < lo:
            lo = v
        if v > hi:
            hi = v
    mean = total / float(n)
    var = total_sq / float(n) - mean * mean
    if var < 0.0:                       # 只可能是浮点舍入
        var = 0.0
    return {"n": n, "min": lo, "max": hi, "mean": mean,
            "std": math.sqrt(var), "span": hi - lo}


def flatten(series):
    out = []
    for s in series:
        out.extend(s.codes)
    return out


# ---------------------------------------------------------------------------
# 5. CSV
# ---------------------------------------------------------------------------

CSV_HEADER = ("seq", "ns", "ch", "idx", "value", "code")


def write_csv(path, series):
    """一行一个样本：seq,ns,ch,idx,value(=原始 u16 字),code(=12 位码)。

    不带 `#` 注释行：这份 CSV 是给 pandas/Excel 直接吃的，元数据在 PNG 和
    stdout 里；scope_serial.py 的 write_csv() 另有一套带注释的宽表格式。
    """
    folder = os.path.dirname(os.path.abspath(path))
    if folder and not os.path.isdir(folder):
        os.makedirs(folder, exist_ok=True)
    rows = 0
    with open(path, "w", encoding="utf-8", newline="") as fh:
        writer = csv.writer(fh, lineterminator="\n")
        writer.writerow(CSV_HEADER)
        for s in series:
            for idx, (value, code) in enumerate(zip(s.values, s.codes)):
                writer.writerow((s.seq, s.ns, s.ch, idx, value, code))
                rows += 1
    return rows


# ---------------------------------------------------------------------------
# 6. PNG（Pillow；import 推迟到这里，模块本身无第三方依赖）
# ---------------------------------------------------------------------------

_FONT_CACHE = {}


def _font(size, bold=False):
    """找一个能渲染拉丁数字的 TrueType 字体；都没有就用 Pillow 内置位图字体。"""
    key = (size, bold)
    if key in _FONT_CACHE:
        return _FONT_CACHE[key]
    from PIL import ImageFont

    names = ("segoeuib.ttf", "arialbd.ttf", "DejaVuSans-Bold.ttf") if bold else \
            ("segoeui.ttf", "arial.ttf", "DejaVuSans.ttf")
    font = None
    for name in names:
        for base in ("", os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts")):
            candidate = os.path.join(base, name) if base else name
            try:
                font = ImageFont.truetype(candidate, size)
                break
            except (OSError, ValueError):
                continue
        if font is not None:
            break
    if font is None:
        try:
            font = ImageFont.load_default(size=size)
        except TypeError:               # Pillow < 10.1 没有 size 参数
            font = ImageFont.load_default()
    _FONT_CACHE[key] = font
    return font


def _blend(color, ratio):
    """与白色混合（ratio=0 原色，1 全白），用来画包络填充。"""
    return tuple(int(c + (255 - c) * ratio) for c in color)


def _flag_text(flags):
    """帧 flag 位 -> 短标签（SCOPE_FLAG_ENV/TRIG/OVF，见 scope_v1.h §6）。"""
    if not flags:
        return ""
    names = []
    if flags & 0x01:
        names.append("ENV")
    if flags & 0x02:
        names.append("TRIG")
    if flags & 0x04:
        names.append("OVF")
    if flags & ~0x07:
        names.append("0x%02X" % (flags & ~0x07))
    return "   flags=0x%02X(%s)" % (flags, "|".join(names) if names else "?")


def render_png(path, series, title=None, footer=(), width=1400, panel_h=200):
    """画 PNG：每帧一个面板，纵向堆叠。返回 (width, height)。"""
    if not series:
        raise ValueError("no frames to draw")
    from PIL import Image, ImageDraw

    width = max(1200, int(width))
    left, right, top = 96, 36, 96
    label_h, gap = 22, 30          # gap 里放 x 轴刻度
    footer_h = (24 * len(footer) + 8) if footer else 0
    height = top + len(series) * (label_h + panel_h + gap) + footer_h + 28

    img = Image.new("RGB", (width, height), BG)
    d = ImageDraw.Draw(img)

    f_title = _font(23, bold=True)
    f_sub = _font(14)
    f_cap = _font(14)
    f_tick = _font(12)
    f_foot = _font(13)

    head = title or "EES-331 capture: %s" % os.path.basename(str(path))
    d.text((left, 20), head, font=f_title, fill=INK)
    n_samples = sum(len(s.codes) for s in series)
    d.text((left, 56),
           "%d frame(s), %d samples, vertical axis = 12-bit ADC code, "
           "horizontal axis = sample / envelope-bucket index within the frame"
           % (len(series), n_samples), font=f_sub, fill=MUTED)

    # 所有面板共用一个 y 范围：帧之间可以直接比高低（同一路 ADC，量纲一致）
    all_codes = flatten(series)
    lo = min(all_codes)
    hi = max(all_codes)
    if hi - lo < 8:                       # 死平/极窄：别把噪声放大成满屏
        mid = (lo + hi) / 2.0
        lo, hi = int(mid - 4), int(mid + 4)
    pad = max(1, int(round((hi - lo) * 0.08)))
    ymin, ymax = lo - pad, hi + pad
    div = 8

    for pi, s in enumerate(series):
        color = PALETTE[pi % len(PALETTE)]
        base_y = top + pi * (label_h + panel_h + gap)
        plot_y0 = base_y + label_h
        plot_y1 = plot_y0 + panel_h
        px0, px1 = left, width - right
        pw, ph = float(px1 - px0), float(plot_y1 - plot_y0)
        # x 轴点数：普通帧 = ns 个样本；包络帧 = ns/2 个 MIN/MAX 桶（帧头的 ns
        # 字段仍是 payload 字数 256，直接拿它当横轴会让 128 个桶只占半屏）
        nx = max(1, len(s.codes) // 2 if s.env else len(s.codes))
        # 本帧自己的 x 刻度（帧长可能不同，网格必须跟数据同尺度）
        xticks = sorted(set(int(round(k * (nx - 1) / float(div)))
                            for k in range(div + 1)))

        # 帧说明（seq / ns / min / max / mean / std）：这就是"per-frame caption"
        d.rectangle([px0 - 20, base_y + 4, px0 - 8, base_y + 16], fill=color)
        d.text((px0, base_y),
               "frame %d/%d   seq=%d   ns=%d   ch=%d   min=%d   max=%d   "
               "mean=%.2f   std=%.2f   span=%d%s"
               % (pi + 1, len(series), s.seq, s.ns, s.ch,
                  min(s.codes), max(s.codes),
                  sum(s.codes) / float(len(s.codes)), basic_stats(s.codes)["std"],
                  max(s.codes) - min(s.codes),
                  _flag_text(s.flags) + ("   env=%d pairs" % nx if s.env else "")),
               font=f_cap, fill=INK)

        d.rectangle([px0, plot_y0, px1, plot_y1], fill=PANEL, outline=AXIS)
        for k in range(5):
            gy = ymin + (ymax - ymin) * k / 4.0
            y = plot_y1 - (gy - ymin) / float(ymax - ymin) * ph
            d.line([(px0, y), (px1, y)], fill=GRID)
            d.text((px0 - 8, y), "%d" % int(round(gy)), font=f_tick,
                   fill=MUTED, anchor="rm")
        for idx in xticks:
            x = px0 + (idx / float(max(1, nx - 1))) * (pw - 1)
            d.line([(x, plot_y0), (x, plot_y1)], fill=GRID)
            d.text((x, plot_y1 + 3), str(idx), font=f_tick, fill=MUTED, anchor="ma")

        def to_x(i):
            if nx <= 1:
                return px0
            return px0 + (i / float(nx - 1)) * (pw - 1)

        def to_y(code):
            return plot_y1 - (code - ymin) / float(ymax - ymin) * ph

        if s.env and len(s.codes) >= 2:
            # 包络帧：payload = MIN,MAX 交错 → 填一条带 + 两条边界线
            mins = s.codes[0::2]
            maxs = s.codes[1::2]
            if len(mins) == len(maxs) and mins:
                xs = [to_x(i) for i in range(len(mins))]
                band = [(x, to_y(m)) for x, m in zip(xs, mins)]
                band += [(x, to_y(m)) for x, m in reversed(list(zip(xs, maxs)))]
                d.polygon([(x, y) for x, y in band], fill=_blend(color, 0.75))
                d.line([(x, to_y(m)) for x, m in zip(xs, mins)], fill=color, width=1)
                d.line([(x, to_y(m)) for x, m in zip(xs, maxs)], fill=color, width=1)
        else:
            pts = [(to_x(i), to_y(c)) for i, c in enumerate(s.codes)]
            if len(pts) == 1:
                d.ellipse([pts[0][0] - 2, pts[0][1] - 2, pts[0][0] + 2, pts[0][1] + 2],
                          fill=color)
            else:
                d.line(pts, fill=color, width=2, joint="curve")

    if footer:
        fy = top + len(series) * (label_h + panel_h + gap) + 4
        for line in footer:
            d.text((left, fy), str(line), font=f_foot, fill=MUTED)
            fy += 24

    folder = os.path.dirname(os.path.abspath(path))
    if folder and not os.path.isdir(folder):
        os.makedirs(folder, exist_ok=True)
    img.save(path, "PNG")
    return width, height


# ---------------------------------------------------------------------------
# 7. CLI
# ---------------------------------------------------------------------------

def _is_incomplete(error_text):
    """accept.parse_frame 的"帧不完整"两类错误 = 数据被截断在 EOF。

    只用于把"尾部半帧"从"线上坏帧"里分出来，所以匹配的是 diag/accept.py
    里 FrameError 的稳定措辞（"帧头不完整" / "帧不完整"）。
    """
    return "不完整" in error_text


def _fmt_span(cap, frames, series):
    """组装 PNG 底部说明行（纯 ASCII，字体/控制台都安全）。"""
    stats = basic_stats(flatten(series))
    lines = ["frames: %d drawn / %d parsed from %s"
             % (len(series), len(frames), os.path.basename(cap.path))]
    lines.append("codes : min=%d  max=%d  mean=%.2f  std=%.2f  span=%d LSB"
                 % (stats["min"], stats["max"], stats["mean"], stats["std"],
                    stats["span"]))
    return lines


def build_link_lines(cap, frames, bin_bytes):
    """`# SCAP` 头 -> 链路事实行（KB/s 只算二进制段，frames/s 也一样）。"""
    meta = cap.meta
    if not meta:
        return []
    out = ["link  : bytes=%s secs=%s tbin=%s com=%s"
           % (meta.get("bytes", "?"), meta.get("secs", "?"),
              meta.get("tbin", "?"), meta.get("com", "?"))]
    try:
        secs = float(meta.get("secs", "nan"))
        tbin = float(meta.get("tbin", "nan"))
    except ValueError:
        return out
    bin_secs = secs - tbin
    if bin_secs > 0 and bin_bytes > 0:
        kbps = bin_bytes / bin_secs / 1024.0
        fps = len(frames) / bin_secs
        out.append("link  : binary segment %d frame bytes / %.3f s = %.2f KB/s, "
                   "%.2f frames/s" % (bin_bytes, bin_secs, kbps, fps))
    else:
        out.append("link  : binary segment duration n/a (secs=%s tbin=%s)"
                   % (meta.get("secs", "?"), meta.get("tbin", "?")))
    return out


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog=TOOL,
        description="Turn a tools/capture.py capture into a CSV and/or a PNG "
                    "(Pillow only, no Qt, no matplotlib).")
    parser.add_argument("capture", help="cap_*.bin or cap_*.txt (sibling .txt/.bin "
                                        "supplies the header/frames)")
    parser.add_argument("--frames", type=int, default=4, metavar="N",
                        help="frames to export/draw, 0 = all (default: %(default)s)")
    parser.add_argument("--csv", dest="csv_path", default=None, metavar="OUT.CSV",
                        help="write one row per sample: seq,ns,ch,idx,value,code")
    parser.add_argument("--png", dest="png_path", default=None, metavar="OUT.PNG",
                        help="write the stacked-panel PNG")
    parser.add_argument("--title", default=None, help="PNG heading (default: file name)")
    args = parser.parse_args(argv)

    if args.frames < 0:
        say("error: --frames must be >= 0 (0 = all)")
        return 2

    try:
        cap = load_capture(args.capture)
    except CaptureError as exc:
        say("error: %s" % exc)
        return 2

    for note in cap.notes:
        say("[note  ] %s" % note)

    frames, errors, _consumed = accept.scan_frames(cap.data)
    truncated = sum(1 for e in errors if _is_incomplete(e))
    other_bad = len(errors) - truncated
    good = [f for f in frames if f.crc_ok]
    crc_bad = len(frames) - len(good)

    if not good:
        say("[frames] 0 usable frames: parsed=%d crc_bad=%d truncated_tail=%d "
            "other_scan_errors=%d bytes=%d"
            % (len(frames), crc_bad, truncated, other_bad, len(cap.data)))
        if cap.txt_path and not cap.bin_path:
            say("hint   : pass the sibling .bin -- a .txt is a lossy utf-8 decode "
                "of the byte stream, so binary frames cannot be recovered from it")
        return 1

    shift_hdr, mask_hdr, layout_src = read_adc_layout()
    all_values = sample_values(good)
    shift, rule, _left = detect_adc_rule(all_values, shift_hdr, mask_hdr)

    used = good if args.frames == 0 else good[:args.frames]
    series = series_from_frames(used, shift, mask_hdr)
    codes = flatten(series)
    stats = basic_stats(codes)

    bin_bytes = sum(FRAME_OVERHEAD + 2 * f.ns for f in good)

    say("[capture] %s" % cap.path)
    say("[frames ] %d used / %d parsed / %d crc-bad / %d truncated tail skipped "
        "/ %d other scan errors"
        % (len(used), len(frames), crc_bad, truncated, other_bad))
    say("[layout ] ns=%s ch=%s flags=%s%s"
        % ("/".join(str(x) for x in sorted(set(s.ns for s in series))),
           "/".join(str(x) for x in sorted(set(s.ch for s in series))),
           "/".join("0x%02X" % x for x in sorted(set(s.flags for s in series))),
           " (ENV envelope: MIN/MAX interleaved)" if any(s.env for s in series) else ""))
    say("[samples] %d" % stats["n"])
    say("[codes  ] min=%d max=%d mean=%.2f std=%.2f span=%d  (0x%03X..0x%03X)"
        % (stats["min"], stats["max"], stats["mean"], stats["std"], stats["span"],
           stats["min"], stats["max"]))
    say("[words  ] min=%d max=%d  (raw 16-bit payload word, same order)"
        % (min(min(s.values) for s in series), max(max(s.values) for s in series)))
    say("[adc    ] %s" % rule)
    say("[adc    ] constants from %s" % layout_src)
    if "fshw" in cap.facts:
        fshw = cap.facts["fshw"]
        ns0 = used[0].ns
        say("[board  ] fshw=%d Sa/s (from capture text) -> %.2f ms per %d-sample frame"
            % (fshw, 1000.0 * ns0 / fshw, ns0))
    for line in build_link_lines(cap, good, bin_bytes):
        say(line)

    if args.csv_path:
        try:
            rows = write_csv(args.csv_path, series)
        except OSError as exc:
            say("error: cannot write CSV %s: %s" % (args.csv_path, exc))
            return 2
        say("[csv    ] %s (%d rows, %d frames)"
            % (os.path.abspath(args.csv_path), rows, len(series)))

    if args.png_path:
        footer = _fmt_span(cap, frames, series)
        footer += build_link_lines(cap, good, bin_bytes)
        footer.append("adc   : %s" % rule)
        footer.append("crc   : %d crc-bad dropped, %d truncated tail skipped"
                      % (crc_bad, truncated))
        try:
            w, h = render_png(args.png_path, series,
                              title=args.title or "EES-331 capture: %s"
                              % os.path.basename(cap.path),
                              footer=footer)
        except (OSError, ValueError) as exc:
            say("error: cannot write PNG %s: %s" % (args.png_path, exc))
            return 2
        say("[png    ] %s (%d x %d px, %d panel(s))"
            % (os.path.abspath(args.png_path), w, h, len(series)))

    return 0


if __name__ == "__main__":
    sys.exit(main())
