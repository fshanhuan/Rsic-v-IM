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

★ FMT 5 = ETS 放大视图（flags bit5 = SCOPE_FLAG_ETS = 0x20，见 scope_v1.h）:
  `FMT 5` 的 1024 个值不是"一帧采样"，而是 **256 个相位步 × 4 个采样间隔**
  重建出来的**一个周期**。所以这种帧不按"帧内样本序号"画，而是按 **bin 序号
  0..1023** 画：横轴整个宽度 = 一个完整周期（AWG 29106 Hz 时 4.000 采样/周期
  ⇒ 1024 bin）。这类帧交给 `render_ets_png()`：>=1600 px 宽、bin 轴、并把
  `# ETS` 收尾行的 `period_bins / rms / zero / awg` 打在图上（这几个字段固件
  只写在文本里，所以从同一份抓包的 `cap_*.txt` 里抠出来）。

usage:
    python tools/plot_capture.py artifacts/logs/cap_20261129_153907.bin \
        --frames 4 --csv artifacts/demo/scope_raw.csv \
        --png artifacts/demo/scope_raw.png
    # FMT 5 单帧放大视图 + 三连测对比图（同一函数、同一坐标）
    python tools/plot_capture.py --bin artifacts/logs/cap_20261201_192745.bin \
        --out docs/图/ets_1024.png --compare-out docs/图/ets_1024_x3.png
    python tools/plot_capture.py --selftest     # offline: no board, no Qt, no PNG

exit codes: 0 ok / 2 bad input (missing, unreadable, not a capture) /
            1 nothing parsed (no CRC-good frame in the bytes) or selftest FAIL.

★ Frame decoding has exactly ONE implementation: `tools/protocol.py`'s
  `decode_frame`.  FMT 1 = LE16 (payload = ns*2 B); **FMT 2 = 12-bit packed
  (1024 samples -> 1536 B)**; **FMT 3 = RVZ-v1 compressed stream (self-describing
  length)**.  All three return 1024 12-bit samples.  This tool used to skip
  "11 + ns*2 + 2" bytes itself, which mis-parsed every FMT 2/FMT 3 frame (the
  payload is 512+ B longer/shorter) and desynchronised everything after it, so
  the decode now goes through decode_frame and no decoder logic is duplicated
  here.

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
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import protocol  # noqa: E402  tools/protocol.py: the one frame decoder (FMT 1/2/3)

TOOL = "plot_capture.py"
TOOL_VER = "0.3.0"

ADC_HEADER_REL = os.path.join("sw", "ps", "scope_v1.h")
ADC_SHIFT_DEFAULT = 4          # SCOPE_ADC_SHIFT，见 scope_v1.h
ADC_MASK_DEFAULT = 0x0FFF      # SCOPE_ADC_MASK
SOF = protocol.SOF
FRAME_OVERHEAD = protocol.OVERHEAD   # 13 = 11 B 头 + 2 B CRC16（三档共用）

# --- FMT 5 / ETS 放大视图 ----------------------------------------------------
# scope_v1.h: SCOPE_FLAG_ETS 0x20U / SCOPE_FLAG_PACK12 0x08U，FMT 5 的 payload
# 就是 1024 点 12 bit 打包（所以 flags 实测 0x28）。protocol.py 只定义了 bit0..4
# 的 FLAG_*，bit5 是固件侧的帧型标记，这里补一个（有就用 protocol 的，没有用 0x20）。
FLAG_ETS = getattr(protocol, "FLAG_ETS", 0x20)
ETS_BINS = 1024                     # 一个完整周期的 bin 数（256 相位步 × 4 采样）
ETS_SPP = 4                         # samples-per-period，`# ETS` 行的 span=
ETS_NOTE = ("1024 bin = 4 个采样间隔 = 1 个周期"
            "（AWG 29106 Hz，4.000 采样/周期）")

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
# 2b. `# ETS` 收尾行（FMT 5 的 period_bins / rms / zero / awg 只写在文本里）
# ---------------------------------------------------------------------------

_ETS_LINE_RE = re.compile(r"#\s*ETS\b([^\r\n]*)")
_ETS_TOKEN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=-?\d+$")


def parse_ets_lines(text):
    """把一段文本里所有 `# ETS k=v k=v ...` 收尾行解析成 dict 列表。

    `.txt` 是字节流的有损 utf-8 解码，`# ETS` 行往往贴在一条"二进制垃圾 + 收尾行"
    的长行尾部，所以这里整段正则扫、而不是逐行 startswith。只收
    `name=<整数>` 形状的 token，前面的垃圾字节自然被丢掉；收尾行原文另存一份在
    `_raw`（图上的"收尾行原文"就是它，含 `samples` 这种不带 `=` 的词）。
    """
    out = []
    for m in _ETS_LINE_RE.finditer(text):
        fields = {}
        for tok in m.group(1).split():
            if _ETS_TOKEN_RE.match(tok):
                key, val = tok.split("=", 1)
                fields[key] = int(val)
        if not fields:
            continue
        fields["_raw"] = ("# ETS" + m.group(1)).rstrip()
        out.append(fields)
    return out


def read_ets_lines(cap):
    """从同一份抓包的 `.txt` 里取 `# ETS` 行。返回 (lines, note)。"""
    if not cap.txt_path:
        return [], "no sibling .txt: # ETS fields (period_bins/rms/zero/awg) unavailable"
    try:
        with open(cap.txt_path, "r", encoding="utf-8", errors="replace") as fh:
            text = fh.read()
    except OSError as exc:
        return [], "cannot read %s: %s" % (os.path.basename(cap.txt_path), exc)
    lines = parse_ets_lines(text)
    if not lines:
        return [], ("no '# ETS' line in %s (firmware >= v3.9 prints it after each "
                    "FMT 5 CAP)" % os.path.basename(cap.txt_path))
    return lines, ""


ETS_FIELDS = ("period_bins", "rms", "zero", "awg")


def ets_field_brief(line):
    """`# ETS` dict -> 图上那一行 `period_bins=.. rms=.. zero=.. awg=..`。"""
    if not line:
        return "period_bins=? rms=? zero=? awg=? (no # ETS line)"
    return "  ".join("%s=%s" % (k, line.get(k, "?")) for k in ETS_FIELDS)


def ets_line_raw(line):
    """`# ETS` dict -> 收尾行原文形状（优先用 `_raw`，否则按键序重拼）。"""
    if not line:
        return ""
    raw = line.get("_raw")
    if raw:
        return raw
    return "# ETS " + " ".join("%s=%d" % (k, v) for k, v in line.items()
                               if isinstance(v, int))


def is_ets(flags):
    """帧头 flags 的 bit5 = FMT 5 ETS 重建视图。"""
    return bool(int(flags) & FLAG_ETS)


# ---------------------------------------------------------------------------
# 2c. 整段字节 -> 帧（只在这里调用 tools/protocol.py 的 decode_frame）
# ---------------------------------------------------------------------------

def scan_frames(data, max_ns=protocol.MAX_NS_HARD):
    """扫一整段抓包字节，返回 (frames, stats)。

    frames : protocol.decode_frame 返回的 dict（**只收 CRC 通过的**）
    stats  : {'crc_bad', 'other_bad', 'truncated', 'errors'}

    这里只负责"找 SOF + 坏帧后重同步"，帧长/CRC/三档 payload 全部交给
    decode_frame —— FMT 2/3 的 payload 不是 ns*2 字节，任何本地手写的跳过
    长度都必然把后续帧解错位（这正是本工具以前对 FMT 2/3 失效的原因）。

    重同步口径与 protocol.StreamDecoder 一致：坏 CRC 跳过两个 SOF 字节，
    其它坏帧跳一个字节。NeedMoreData 不能当场判成"尾部半帧"——payload 里
    可能正好有 A5 5A（假 SOF），所以先记下位置继续扫；收工后只有"该位置
    之后再没有任何完整帧"才算尾部半帧（truncated=1）。
    """
    frames = []
    errors = []
    starts = []
    incomplete_at = None
    crc_bad = 0
    other_bad = 0
    pos = 0
    n = len(data)
    while pos < n:
        idx = data.find(protocol.SOF, pos)
        if idx < 0:
            break
        try:
            frame, consumed = protocol.decode_frame(data, idx, max_ns=max_ns)
        except protocol.NeedMoreData as exc:
            if incomplete_at is None:
                incomplete_at = idx
                errors.append("offset %d: incomplete (%s)" % (idx, exc))
            pos = idx + 1
            continue
        except protocol.BadCRC as exc:
            crc_bad += 1
            errors.append("offset %d: %s" % (idx, exc))
            pos = idx + 2
            continue
        except protocol.FrameError as exc:
            other_bad += 1
            errors.append("offset %d: %s: %s" % (idx, type(exc).__name__, exc))
            pos = idx + 1
            continue
        frames.append(frame)
        starts.append(idx)
        pos = idx + consumed
    truncated = 1 if (incomplete_at is not None
                      and not any(s > incomplete_at for s in starts)) else 0
    return frames, {"crc_bad": crc_bad, "other_bad": other_bad,
                    "truncated": truncated, "errors": errors}


# ---------------------------------------------------------------------------
# 3. 帧 -> Series（渲染/CSV 都只认这个形状；帧是 protocol.decode_frame 的 dict）
# ---------------------------------------------------------------------------

class Series(object):
    """一帧的绘图/导出数据：解出的字 + 12 位码。

    FMT 1/ENV 的 values 是 LE16 payload 字（可能就是左对齐的 XADC 寄存器值）；
    FMT 2/3 的 values 已经是 decode_frame 解出来的 12 位样本（没有 16 位字）。
    """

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

    @property
    def ets(self):
        # SCOPE_FLAG_ETS = bit5（FMT 5）：1024 bin = 一个完整周期
        return is_ets(self.flags)

    @classmethod
    def from_values(cls, seq, ns, ch, flags, values, shift=0, mask=ADC_MASK_DEFAULT):
        vals = [int(v) for v in values]
        return cls(seq, ns, ch, flags, vals, [adc_code(v, shift, mask) for v in vals])

    @classmethod
    def from_frame(cls, frame, shift=0, mask=ADC_MASK_DEFAULT):
        """protocol.decode_frame 的 dict -> Series。"""
        return cls.from_values(frame["seq"], frame["ns"], frame["ch"],
                               frame["flags"], frame["values"], shift, mask)


def series_from_frames(frames, shift=0, mask=ADC_MASK_DEFAULT):
    return [Series.from_frame(f, shift, mask) for f in frames]


def sample_values(frames):
    """把若干帧的值展平成一个整数列表（判 ADC 字布局用）。"""
    out = []
    for frame in frames:
        out.extend(frame["values"])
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


def adjacent_rms(codes):
    """相邻 bin 差分的 rms（码）——`# ETS` 的 `rms=` 就是这个量的固件口径。

    这是"网格连续不连续"的判据：<2% vpp（vpp~2074 时 <41 码）算收敛。
    """
    if len(codes) < 2:
        return 0.0
    total = 0
    n = 0
    for a, b in zip(codes, codes[1:]):
        d = int(b) - int(a)
        total += d * d
        n += 1
    return math.sqrt(total / float(n))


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


def _font(size, bold=False, cjk=False):
    """找一个能渲染拉丁数字的 TrueType 字体；都没有就用 Pillow 内置位图字体。

    cjk=True 时优先中文字体（图上的注释是中文；msyh.ttc / simhei.ttf 在 Windows
    上都有），找不到就退回拉丁字体——文字会缺字但不会崩，图照样出得来。
    """
    key = (size, bold, cjk)
    if key in _FONT_CACHE:
        return _FONT_CACHE[key]
    from PIL import ImageFont

    if cjk:
        names = ("msyhbd.ttc", "msyh.ttc", "simhei.ttf", "simsun.ttc") if bold else \
                ("msyh.ttc", "msyhl.ttc", "simhei.ttf", "simsun.ttc")
    else:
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
    """帧 flag 位 -> 短标签（SCOPE_FLAG_ENV/TRIG/OVF/PACK12/RVZ/ETS，见 scope_v1.h §6）。"""
    if not flags:
        return ""
    names = []
    if flags & 0x01:
        names.append("ENV")
    if flags & 0x02:
        names.append("TRIG")
    if flags & 0x04:
        names.append("OVF")
    if flags & 0x08:
        names.append("PACK12")
    if flags & 0x10:
        names.append("RVZ")
    if flags & FLAG_ETS:
        names.append("ETS")
    known = 0x01 | 0x02 | 0x04 | 0x08 | 0x10 | FLAG_ETS
    if flags & ~known:
        names.append("0x%02X" % (flags & ~known))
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
# 6b. PNG（FMT 5 / ETS 放大视图专用：横轴 = bin 0..1023 = 一个完整周期）
# ---------------------------------------------------------------------------

def render_ets_png(path, series, ets_lines=None, title=None, subtitle=None,
                   footer=(), width=1800, panel_h=340, bins=ETS_BINS,
                   dpi=144, note=ETS_NOTE):
    """画 FMT 5（ETS）帧：每帧一个面板、**所有面板共用同一坐标**。

    和 `render_png()` 的区别（这是这个函数存在的理由）：
      - 横轴是 **bin 序号 0..1023**，不是一个周期里的"第几个样本"——FMT 5 的
        1024 个值本来就是 ETS 重建的一个周期（256 相位步 × 4 采样间隔）；
      - 面板标题带 `# ETS` 收尾行的 `period_bins / rms / zero / awg`（固件只把
        这四个字段写进 .txt，所以调用方用 `read_ets_lines()` 读好传进来）；
      - 默认 1800 px 宽 × 多面板、144 dpi：1024 点三角波要看得清一个 bin 的
        台阶，1600×600 是下限，这里给得更宽裕。

    单帧调用 = 一张放大视图；三帧调用 = 三连测对比图（同一函数、同一坐标，
    所以"三帧几乎逐位一致"在图上是可判的，不是嘴上说的）。返回 (w, h)。
    """
    if not series:
        raise ValueError("no ETS frames to draw")
    from PIL import Image, ImageDraw

    width = max(1600, int(width))
    left, right = 124, 44
    label_h, gap = 48, 62          # 两行面板说明 / x 刻度 + 轴标题
    top = 168
    footer_h = (26 * len(footer) + 10) if footer else 0
    height = top + len(series) * (label_h + panel_h + gap) + footer_h + 34

    img = Image.new("RGB", (width, height), BG)
    d = ImageDraw.Draw(img)

    f_title = _font(26, bold=True, cjk=True)
    f_sub = _font(15, cjk=True)
    f_cap = _font(14, cjk=True)
    f_key = _font(15, bold=True, cjk=True)
    f_tick = _font(13)
    f_foot = _font(13, cjk=True)

    head = title or "EES-331 FMT 5 (ETS 放大视图): %s" % os.path.basename(str(path))
    sub = subtitle or note
    d.text((left, 20), head, font=f_title, fill=INK)
    d.rectangle([left - 8, 56, left + 8, 130], fill=_blend(PALETTE[0], 0.82))
    d.text((left + 18, 54), sub, font=f_sub, fill=INK)
    d.text((left + 18, 80),
           "横轴 = bin 序号 0..%d（%d bin = 一个完整周期，bin 间距 = 1/4 个采样间隔）；"
           "纵轴 = 12 位 ADC 码 (0..4095)" % (bins - 1, bins),
           font=f_sub, fill=MUTED)
    d.text((left + 18, 108),
           "面板标题里的 period_bins / rms / zero / awg 取自同一份抓包的 `# ETS` "
           "收尾行；rms_adj = 本帧相邻 bin 差分 rms（固件 rms 的离线复算）",
           font=f_sub, fill=MUTED)

    # 共用 y 范围：三帧是同一路 ADC 的同一档 AWG，必须能直接比高低
    all_codes = flatten(series)
    lo, hi = min(all_codes), max(all_codes)
    if hi - lo < 8:
        mid = (lo + hi) / 2.0
        lo, hi = int(mid - 4), int(mid + 4)
    pad = max(1, int(round((hi - lo) * 0.08)))
    ymin, ymax = lo - pad, hi + pad

    # 固定 bin 刻度：每 128 bin 一条（1024/8），最后一个 bin 单独标出来
    xticks = [k for k in range(0, bins, 128)]
    if (bins - 1) not in xticks:
        xticks.append(bins - 1)

    for pi, s in enumerate(series):
        color = PALETTE[pi % len(PALETTE)]
        base_y = top + pi * (label_h + panel_h + gap)
        plot_y0 = base_y + label_h
        plot_y1 = plot_y0 + panel_h
        px0, px1 = left, width - right
        pw, ph = float(px1 - px0), float(plot_y1 - plot_y0)
        codes = s.codes
        nx = max(1, min(bins, len(codes)))

        line = None
        if ets_lines:
            if pi < len(ets_lines):
                line = ets_lines[pi]
        stats = basic_stats(codes)
        rms_adj = adjacent_rms(codes)
        period = line.get("period_bins") if line else None
        d.rectangle([px0 - 20, base_y + 6, px0 - 8, base_y + 18], fill=color)
        d.text((px0, base_y + 1),
               "frame %d/%d   seq=%d   ns=%d   ch=%d   flags=0x%02X(%s)   "
               "min=%d   max=%d   mean=%.1f   rms_adj=%.1f   bins=%d%s"
               % (pi + 1, len(series), s.seq, s.ns, s.ch, s.flags,
                  "|".join(_flag_names(s.flags)) or "?", stats["min"], stats["max"],
                  stats["mean"], rms_adj, nx,
                  "   period_bins=%s" % period if period is not None else ""),
               font=f_cap, fill=INK)
        d.text((px0, base_y + 25), ets_field_brief(line), font=f_key, fill=color)

        d.rectangle([px0, plot_y0, px1, plot_y1], fill=PANEL, outline=AXIS)
        for k in range(5):
            gy = ymin + (ymax - ymin) * k / 4.0
            y = plot_y1 - (gy - ymin) / float(ymax - ymin) * ph
            d.line([(px0, y), (px1, y)], fill=GRID)
            d.text((px0 - 10, y), "%d" % int(round(gy)), font=f_tick,
                   fill=MUTED, anchor="rm")
        for idx in xticks:
            x = px0 + (idx / float(max(1, bins - 1))) * (pw - 1)
            d.line([(x, plot_y0), (x, plot_y1)], fill=GRID)
            d.text((x, plot_y1 + 5), str(idx), font=f_tick, fill=MUTED, anchor="ma")

        def to_x(i, _px0=px0, _pw=pw):
            if bins <= 1:
                return _px0
            return _px0 + (i / float(bins - 1)) * (_pw - 1)

        def to_y(code, _plot_y1=plot_y1, _ph=ph):
            return _plot_y1 - (code - ymin) / float(ymax - ymin) * _ph

        pts = [(to_x(i), to_y(c)) for i, c in enumerate(codes[:nx])]
        if len(pts) == 1:
            d.ellipse([pts[0][0] - 2, pts[0][1] - 2, pts[0][0] + 2, pts[0][1] + 2],
                      fill=color)
        else:
            d.line(pts, fill=color, width=2, joint="curve")

        # 峰/谷标出来：人眼核对"三角波、峰 ≈2887、谷 ≈523"要靠它
        imax = max(range(nx), key=lambda i: codes[i])
        imin = min(range(nx), key=lambda i: codes[i])
        for i, tag in ((imax, "peak"), (imin, "valley")):
            cx, cy = to_x(i), to_y(codes[i])
            d.ellipse([cx - 3, cy - 3, cx + 3, cy + 3], fill=color)
            tx = min(max(cx + 8, px0 + 4), px1 - 4)
            ty = cy - 20 if tag == "peak" else cy + 6
            ty = min(max(ty, plot_y0 + 2), plot_y1 - 18)
            d.text((tx, ty), "%s %d @ bin %d" % (tag, codes[i], i),
                   font=f_tick, fill=color)

        d.text(((px0 + px1) / 2.0, plot_y1 + 26),
               "bin 序号（0..%d，一个完整周期；每格 128 bin = 一个 256 相位块）"
               % (bins - 1), font=f_sub, fill=MUTED, anchor="ma")

    if footer:
        fy = top + len(series) * (label_h + panel_h + gap) + 2
        for line in footer:
            d.text((left, fy), str(line), font=f_foot, fill=MUTED)
            fy += 26

    folder = os.path.dirname(os.path.abspath(path))
    if folder and not os.path.isdir(folder):
        os.makedirs(folder, exist_ok=True)
    img.save(path, "PNG", dpi=(dpi, dpi))
    return width, height


def _flag_names(flags):
    """flags -> ["PACK12","ETS",...]，给面板标题用（短，不带 0xNN）。"""
    out = []
    if flags & 0x01:
        out.append("ENV")
    if flags & 0x02:
        out.append("TRIG")
    if flags & 0x04:
        out.append("OVF")
    if flags & 0x08:
        out.append("PACK12")
    if flags & 0x10:
        out.append("RVZ")
    if flags & FLAG_ETS:
        out.append("ETS")
    return out


# ---------------------------------------------------------------------------
# 7. CLI
# ---------------------------------------------------------------------------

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


# ---------------------------------------------------------------------------
# 8. 自测（离线：不需要板子、不需要 Qt、不画图、不碰串口）
# ---------------------------------------------------------------------------

def _wave_tri(n=protocol.RVZ_NS, step=5):
    """确定性 12 位三角波（纯整数，跨机器逐点相同；二阶差分很小）。"""
    out = []
    v = 0
    d = step
    for _ in range(n):
        out.append(v & 0xFFF)
        v += d
        if v >= 4095:
            v = 4095
            d = -step
        elif v <= 0:
            v = 0
            d = step
    return out


def _wave_ramp(n=protocol.RVZ_NS, step=3):
    """确定性 12 位锯齿（纯整数；只在回绕处有几个大残差）。"""
    return [(i * step) & 0xFFF for i in range(n)]


def selftest():
    """FMT 2 / FMT 3 / FMT 5(ETS) 的离线自测。

    帧由 `protocol.encode_frame(..., encoding="pack12"/"rvz")` 生成，再由
    `protocol.decode_frame`（经 scan_frames）解回，**逐点**与原始样本比对；
    顺带验三档混流、坏 CRC 重同步、尾部半帧、FMT 1 不回归，以及 FMT 5 的
    bit5 识别 / `# ETS` 收尾行解析（图上那四个字段的唯一来源）。
    最后一行固定 `== RESULT: n pass / 0 fail ==`。
    """
    results = []

    def check(name, cond, detail=""):
        results.append(bool(cond))
        say("[%s] %-46s %s" % ("PASS" if cond else "FAIL", name, detail))

    tri = _wave_tri()
    ramp = _wave_ramp()
    built = {}

    for tag, vals in (("tri", tri), ("ramp", ramp)):
        # --- FMT 2：1024 点 12 bit 打包 => payload 1536 B、整帧 1549 B ---
        f2 = protocol.encode_frame(vals, seq=11, ch=1, encoding="pack12")
        want_len = protocol.OVERHEAD + 1536
        check("FMT2 %s: frame is %d B" % (tag, want_len), len(f2) == want_len,
              "len=%d" % len(f2))
        d2, used2 = protocol.decode_frame(f2)
        diff2 = sum(1 for a, b in zip(vals, d2["values"]) if a != b)
        check("FMT2 %s: 1024/1024 samples equal" % tag,
              used2 == len(f2) and diff2 == 0 and len(d2["values"]) == 1024
              and d2["is_pack12"] and d2["ns"] == 1024,
              "ns=%d diff=%d payload=%d" % (d2["ns"], diff2, d2["payload_len"]))

        # --- FMT 3：RVZ-v1（长度自描述），必须比 FMT 2 小，否则压缩没意义 ---
        f3 = protocol.encode_frame(vals, seq=12, ch=1, encoding="rvz")
        d3, used3 = protocol.decode_frame(f3)
        diff3 = sum(1 for a, b in zip(vals, d3["values"]) if a != b)
        check("FMT3 %s: 1024/1024 samples equal" % tag,
              used3 == len(f3) and diff3 == 0 and len(d3["values"]) == 1024
              and d3["is_rvz"] and d3["ns"] == 1024,
              "ns=%d diff=%d payload=%d" % (d3["ns"], diff3, d3["payload_len"]))
        check("FMT3 %s: stream shorter than FMT2" % tag,
              d3["payload_len"] < 1536,
              "payload=%d B < 1536 B" % d3["payload_len"])
        built[tag] = (f2, f3)

    f2 = built["tri"][0]

    # --- 三档混流：文本 + FMT 2 + 文本 + FMT 3 + 文本 ---
    blob = (b"# OK FMT 2\r\n" + f2 + b"# SCAP bytes=1549\r\n"
            + built["ramp"][1] + b"# OK STAT\r\n")
    got, st = scan_frames(blob)
    check("mixed stream: text + FMT2 + text + FMT3",
          [f["encoding"] for f in got] == ["pack12", "rvz"]
          and got[0]["values"] == tri and got[1]["values"] == ramp
          and st["crc_bad"] == 0 and st["truncated"] == 0,
          "frames=%d enc=%s bad=%d" % (len(got), [f["encoding"] for f in got],
                                       st["crc_bad"] + st["other_bad"]))

    # --- 坏 CRC：本帧丢掉，后面的帧仍然要找到（重同步） ---
    corrupt = bytearray(f2)
    corrupt[20] ^= 0x01                       # pack12 payload 里翻一位
    got, st = scan_frames(bytes(corrupt) + built["ramp"][1])
    check("bad CRC dropped, next FMT3 still decoded",
          len(got) == 1 and got[0]["encoding"] == "rvz"
          and got[0]["values"] == ramp and st["crc_bad"] == 1,
          "frames=%d crc_bad=%d" % (len(got), st["crc_bad"]))

    # --- 尾部半帧：0 帧 + truncated=1（半帧不算坏帧） ---
    got, st = scan_frames(f2[:-7])
    check("truncated tail counted, no bogus frame",
          not got and st["truncated"] == 1 and st["crc_bad"] == 0,
          "frames=%d truncated=%d" % (len(got), st["truncated"]))

    # --- FMT 1 不回归 ---
    f1 = protocol.encode_frame(tri, seq=9, encoding="raw")
    got, st = scan_frames(f1 + b"# OK\r\n")
    check("FMT1 (LE16) still decodes",
          len(got) == 1 and got[0]["values"] == tri and got[0]["encoding"] == "raw",
          "len=%d ns=%d" % (len(f1), got[0]["ns"] if got else -1))

    # --- FMT 5 / ETS：flags bit5 识别 + `# ETS` 收尾行解析 ---
    s_ets = Series.from_values(1, protocol.RVZ_NS, 0,
                               FLAG_ETS | protocol.FLAG_PACK12, tri)
    s_pack = Series.from_values(1, protocol.RVZ_NS, 0, protocol.FLAG_PACK12, tri)
    check("flags bit5 (0x%02X) marks a FMT 5 ETS frame" % FLAG_ETS,
          s_ets.ets and not s_pack.ets and s_ets.flags == 0x28,
          "0x28->ets=%s  0x08->ets=%s" % (s_ets.ets, s_pack.ets))

    # 收尾行样例取**真板 v3.10** 的那一条（docs\上板记录_v1.md §17.8）：
    #   `dN=266220 drop=5100 rms=18…19` —— v3.10 修掉"对齐后又重读序号"之后
    #   每帧边界恒定丢 20 个样本（5100 = 20×255）。
    #   （v3.9 的同一测试是 `dN=267240 rms=22…24`、**没有** drop=，见 §17.5；
    #     两个数是两版，别混着引用。）
    sample = (u"1796124418.033356\t\x00\x01 garbage bytes"
              u"# ETS phases=256 span=4 samples period_bins=1024 rms=19 zero=2 "
              u"awg=1 step=4194304 delta=4194304 p=4 dN=266220 drop=5100 nlast=1024\r\n")
    parsed = parse_ets_lines(sample)
    check("# ETS closing line -> period_bins/rms/zero/awg",
          len(parsed) == 1
          and [parsed[0].get(k) for k in ETS_FIELDS] == [1024, 19, 2, 1],
          "%s" % ([parsed[0].get(k) for k in ETS_FIELDS] if parsed else "no line"))
    check("# ETS closing line keeps drop= (v3.10 frame-boundary drains)",
          bool(parsed) and parsed[0].get("drop") == 5100
          and parsed[0].get("dN") == 266220,
          "drop=%s dN=%s" % (parsed[0].get("drop") if parsed else "?",
                             parsed[0].get("dN") if parsed else "?"))
    check("# ETS raw line keeps the firmware key order",
          bool(parsed) and ets_line_raw(parsed[0]).startswith(
              "# ETS phases=256 span=4 samples period_bins=1024"),
          ets_line_raw(parsed[0]) if parsed else "")

    # --- 相邻 bin 差分 rms（`# ETS rms=` 的离线复算）：三角波 step=5 -> ~5 ---
    check("adjacent_rms(tri step=5) == 5.0", abs(adjacent_rms(tri) - 5.0) < 0.2,
          "%.3f" % adjacent_rms(tri))

    ok = sum(1 for r in results if r)
    fail = len(results) - ok
    say("-" * 66)
    say("== RESULT: %d pass / %d fail ==" % (ok, fail))
    return 0 if fail == 0 else 1


def _ets_selection(sel, n):
    """`--ets-frame 0|2|all` -> 索引列表；越界返回 None。"""
    text = str(sel).strip().lower()
    if text == "all":
        return list(range(n))
    k = int(text)
    if k < 0 or k >= n:
        return None
    return [k]


def _ets_footer(cap, series, lines, crc_bad, truncated, rule, selection, total):
    """ETS 图的底部说明：数据来自哪个文件、收尾行原文、轴口径。"""
    name = os.path.basename(cap.bin_path or cap.path)
    out = ["data  : %s   (%d ETS frame(s) drawn, selection=%s of %d)"
           % (name, len(series), selection, total)]
    for k, line in enumerate(lines):
        if line:
            out.append("收尾行 %d: %s" % (k, ets_line_raw(line)))
    out.append("figure: x = bin 0..%d = ONE period (4.000 samples/period, AWG 29106 Hz)"
               % (ETS_BINS - 1))
    out.append("adc   : %s" % rule)
    out.append("crc   : %d crc-bad dropped, %d truncated tail skipped"
               % (crc_bad, truncated))
    return out


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog=TOOL,
        description="Turn a tools/capture.py capture into a CSV and/or a PNG "
                    "(Pillow only, no Qt, no matplotlib).")
    parser.add_argument("capture", nargs="?", help="cap_*.bin or cap_*.txt (sibling "
                                                  ".txt/.bin supplies the header/frames)")
    parser.add_argument("--bin", dest="bin_path", default=None, metavar="CAP.BIN",
                        help="same as the positional capture path (named form; useful "
                             "when the path is a long artifacts/logs/cap_*.bin)")
    parser.add_argument("--frames", type=int, default=4, metavar="N",
                        help="frames to export/draw, 0 = all (default: %(default)s)")
    parser.add_argument("--csv", dest="csv_path", default=None, metavar="OUT.CSV",
                        help="write one row per sample: seq,ns,ch,idx,value,code")
    parser.add_argument("--png", dest="png_path", default=None, metavar="OUT.PNG",
                        help="write the stacked-panel PNG")
    parser.add_argument("--out", dest="out_path", default=None, metavar="OUT.PNG",
                        help="alias for --png; on a FMT 5 capture this draws the "
                             "ETS (bin-axis) figure instead of the generic one")
    parser.add_argument("--ets", action="store_true",
                        help="draw only frames whose flags carry bit5 (FMT 5/ETS); "
                             "auto-enabled when every parsed frame is an ETS frame")
    parser.add_argument("--ets-frame", dest="ets_frame", default="0", metavar="N|all",
                        help="which ETS frame --out draws, 0-based, 'all' = every "
                             "frame (default: %(default)s)")
    parser.add_argument("--compare-out", dest="compare_path", default=None,
                        metavar="OUT.PNG",
                        help="also draw every ETS frame into ONE shared-axis PNG "
                             "(three-run consistency check)")
    parser.add_argument("--title", default=None, help="PNG heading (default: file name)")
    parser.add_argument("--selftest", action="store_true",
                        help="offline self-test: FMT 2 / FMT 3 round-trip through "
                             "tools/protocol.py plus the ETS helpers (no board, no "
                             "Qt, no PNG)")
    args = parser.parse_args(argv)

    if args.selftest:
        return selftest()

    capture_path = args.bin_path or args.capture
    if not capture_path:
        say("error: a capture path is required (positional or --bin), or use --selftest")
        return 2
    png_path = args.out_path or args.png_path
    if args.out_path and args.png_path and \
            os.path.abspath(args.out_path) != os.path.abspath(args.png_path):
        say("error: --png and --out name different files; they are the same output")
        return 2
    if args.frames < 0:
        say("error: --frames must be >= 0 (0 = all)")
        return 2
    if args.ets_frame.lower() not in ("all",) and not re.match(r"^-?\d+$", args.ets_frame):
        say("error: --ets-frame takes a 0-based index or 'all', got %r" % args.ets_frame)
        return 2

    try:
        cap = load_capture(capture_path)
    except CaptureError as exc:
        say("error: %s" % exc)
        return 2

    for note in cap.notes:
        say("[note  ] %s" % note)

    good, scan = scan_frames(cap.data)
    crc_bad = scan["crc_bad"]
    truncated = scan["truncated"]
    other_bad = scan["other_bad"]
    parsed = len(good) + crc_bad

    if not good:
        say("[frames] 0 usable frames: parsed=%d crc_bad=%d truncated_tail=%d "
            "other_scan_errors=%d bytes=%d"
            % (parsed, crc_bad, truncated, other_bad, len(cap.data)))
        if cap.txt_path and not cap.bin_path:
            say("hint   : pass the sibling .bin -- a .txt is a lossy utf-8 decode "
                "of the byte stream, so binary frames cannot be recovered from it")
        return 1

    shift_hdr, mask_hdr, layout_src = read_adc_layout()
    all_values = sample_values(good)
    shift, rule, _left = detect_adc_rule(all_values, shift_hdr, mask_hdr)

    used = good if args.frames == 0 else good[:args.frames]
    series = series_from_frames(used, shift, mask_hdr)
    if args.ets:
        # 只要 ETS 帧（flags bit5）：混合抓包里把 FMT 1/2/3 帧滤掉再画
        keep = [i for i, s in enumerate(series) if s.ets]
        if not keep:
            say("error: --ets given but none of the %d used frame(s) carries flags "
                "bit5 (0x%02X)" % (len(series), FLAG_ETS))
            return 1
        used = [used[i] for i in keep]
        series = [series[i] for i in keep]
    ets_series = [s for s in series if s.ets]
    draw_ets = bool(ets_series) and (args.ets or len(ets_series) == len(series))
    codes = flatten(series)
    stats = basic_stats(codes)

    bin_bytes = sum(FRAME_OVERHEAD + f["payload_len"] for f in good)

    say("[capture] %s" % cap.path)
    say("[frames ] %d used / %d parsed / %d crc-bad / %d truncated tail skipped "
        "/ %d other scan errors"
        % (len(used), parsed, crc_bad, truncated, other_bad))
    say("[layout ] ns=%s ch=%s flags=%s%s"
        % ("/".join(str(x) for x in sorted(set(s.ns for s in series))),
           "/".join(str(x) for x in sorted(set(s.ch for s in series))),
           "/".join("0x%02X" % x for x in sorted(set(s.flags for s in series))),
           " (ENV envelope: MIN/MAX interleaved)" if any(s.env for s in series) else ""))
    say("[fmt    ] %s  (payload bytes: %s)"
        % ("/".join(sorted(set(f["encoding"] for f in used))),
           "/".join(str(x) for x in sorted(set(f["payload_len"] for f in used)))))
    if ets_series:
        say("[ets    ] flags bit5 (0x%02X) on %d/%d frame(s) -> FMT 5 ETS view: "
            "x axis = bin 0..%d, whole axis = ONE period (%s)"
            % (FLAG_ETS, len(ets_series), len(series), ETS_BINS - 1, ETS_NOTE))
    say("[samples] %d" % stats["n"])
    say("[codes  ] min=%d max=%d mean=%.2f std=%.2f span=%d  (0x%03X..0x%03X)"
        % (stats["min"], stats["max"], stats["mean"], stats["std"], stats["span"],
           stats["min"], stats["max"]))
    say("[words  ] min=%d max=%d  (FMT 1: raw 16-bit payload word; FMT 2/3: decoded "
        "12-bit sample, same order)"
        % (min(min(s.values) for s in series), max(max(s.values) for s in series)))
    say("[adc    ] %s" % rule)
    say("[adc    ] constants from %s" % layout_src)
    if "fshw" in cap.facts:
        fshw = cap.facts["fshw"]
        ns0 = used[0]["ns"]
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

    ets_lines = []
    if draw_ets:
        ets_lines, ets_note = read_ets_lines(cap)
        if ets_note:
            say("[ets    ] %s" % ets_note)
        if len(ets_lines) != len(ets_series):
            say("[ets    ] warning: %d frame(s) vs %d '# ETS' line(s); per-panel "
                "fields may not line up" % (len(ets_series), len(ets_lines)))
        for k, s in enumerate(ets_series):
            line = ets_lines[k] if k < len(ets_lines) else None
            say("[ets    ] frame %d: seq=%d %s" % (k, s.seq, ets_field_brief(line)))

    if args.png_path or args.out_path:
        png_path = args.out_path or args.png_path
        try:
            if draw_ets:
                chosen_idx = _ets_selection(args.ets_frame, len(ets_series))
                if chosen_idx is None:
                    say("error: --ets-frame %r out of range (have %d ETS frame(s)); "
                        "use 0..%d or 'all'"
                        % (args.ets_frame, len(ets_series), len(ets_series) - 1))
                    return 2
                chosen = [ets_series[i] for i in chosen_idx]
                chosen_lines = [ets_lines[i] if i < len(ets_lines) else None
                                for i in chosen_idx]
                footer = _ets_footer(cap, chosen, chosen_lines, crc_bad, truncated,
                                     rule, args.ets_frame, len(ets_series))
                w, h = render_ets_png(png_path, chosen, chosen_lines,
                                      title=args.title or
                                      "EES-331 FMT 5 (ETS 放大视图): %s"
                                      % os.path.basename(cap.path),
                                      footer=footer)
            else:
                if args.out_path:
                    say("[ets    ] no ETS frame in this capture: --out falls back to "
                        "the generic (sample-index) figure")
                footer = _fmt_span(cap, good, series)
                footer += build_link_lines(cap, good, bin_bytes)
                footer.append("adc   : %s" % rule)
                footer.append("crc   : %d crc-bad dropped, %d truncated tail skipped"
                              % (crc_bad, truncated))
                w, h = render_png(png_path, series,
                                  title=args.title or "EES-331 capture: %s"
                                  % os.path.basename(cap.path),
                                  footer=footer)
        except (OSError, ValueError) as exc:
            say("error: cannot write PNG %s: %s" % (png_path, exc))
            return 2
        say("[png    ] %s (%d x %d px, %d panel(s), %s)"
            % (os.path.abspath(png_path), w, h, len(chosen if draw_ets else series),
               "ETS bin axis, 144 dpi" if draw_ets else "sample-index axis"))

    if args.compare_path:
        if not ets_series:
            say("error: --compare-out needs at least one ETS frame (flags bit5)")
            return 1
        if not ets_lines:
            ets_lines, ets_note = read_ets_lines(cap)
            if ets_note:
                say("[ets    ] %s" % ets_note)
        all_idx = list(range(len(ets_series)))
        compare_lines = [ets_lines[i] if i < len(ets_lines) else None for i in all_idx]
        footer = _ets_footer(cap, ets_series, compare_lines, crc_bad, truncated,
                             rule, "all", len(ets_series))
        try:
            w, h = render_ets_png(args.compare_path, ets_series, compare_lines,
                                  title=args.title or
                                  "EES-331 FMT 5 (ETS) x%d: %s"
                                  % (len(ets_series), os.path.basename(cap.path)),
                                  footer=footer)
        except (OSError, ValueError) as exc:
            say("error: cannot write PNG %s: %s" % (args.compare_path, exc))
            return 2
        say("[png    ] %s (%d x %d px, %d panels, shared axes)"
            % (os.path.abspath(args.compare_path), w, h, len(ets_series)))

    return 0


if __name__ == "__main__":
    sys.exit(main())
