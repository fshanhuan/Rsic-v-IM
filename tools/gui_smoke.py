#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# SPDX-License-Identifier: MIT
"""gui_smoke.py -- 证明 pyqtgraph **界面本身**能建、能吃真板帧、能画出像素。

为什么需要这个脚本（它补的是别的工具的空白）：
  * `--selftest`      只证明解析（无 Qt）；
  * `--headless`      只证明 ScopeModel + write_csv（无 Qt）；
  * `plot_capture.py` 的 PNG 是 Pillow 自己的渲染器画的，**不经过 Qt**。
  `run_gui()` 里那个 `ScopeWindow`（约 340 行 Qt 代码）以前从没被构造过，
  所以"界面能起来"一直只是人工看屏幕的结论。这里用 Qt 的 offscreen 平台把
  **同一个** `ScopeWindow`、**同一条** `on_tick -> model.feed -> _update_frame`
  路径跑起来，然后 `window.grab()` 存一张真图。

为什么不重写界面代码（关键）：
  `ScopeWindow` 是 `run_gui()` 内部的局部类，无法 import。所以本脚本的做法是
  **照常调用 `run_gui(args)`**，只替换三个接缝：

    scope_serial.make_source  -> FixtureSource：把 diag/fixtures 的原始串口字节
                                 按 4 KB 切片吐出来，等价于串口 read()
    scope_serial.ScopeModel   -> 记录实例的子类（这样才拿得到 frames_ok/bad_crc）
    QApplication.exec_        -> SmokeApp 覆盖：进 Qt 事件循环之前先跑断言，
                                 不到几秒就返回，不阻塞 CI

  窗口、布局、pyqtgraph 曲线、状态栏、游标读数全部是**产品代码**建的；测试里
  没有一处在重新实现界面。`QT_QPA_PLATFORM=offscreen` 在 import PyQt5 之前设置。

用法：
  python tools/gui_smoke.py
  python tools/gui_smoke.py --png artifacts/demo/gui_smoke.png --timeout 20
退出码：全部检查通过 0；有检查失败 1；缺 PyQt5/pyqtgraph 时打印 SKIP 并返回 0
（CI 上没有 Qt 的机器不该因此变红，但 SKIP 会大声打出来，不会被当成 PASS）。

本脚本同时钉住 2026-11-29 修掉的五个产品缺陷（每个都既有正例也有反例，
免得"改一改又悄悄退回去"）：
  1. Y 轴自动缩放：喂完真板帧后 Y 范围必须包住该帧 min/max；手动缩放后
     自动 Y 必须让位（反例）；『满量程 Y』必须回到 -64..4160；收缩必须等
     多帧（反例：一帧更窄就立刻缩 = 每帧抖动）。
  2. 控制面板从 STAT 回读：NS/LVL/CH spin 必须等于抓包 STAT 的值、来源标签
     必须是"板"、回读不许发命令；CSV 元数据的 level/trigger 必须来自流
     （反例：把面板值改成错的，导出的 CSV 仍然写板子的真值）。
  3. 溢出可见：状态栏必须出现 ovf=n/总数 与 OVF! 记号、日志必须有跳变行；
     反例：不带 FLAG_OVF 的帧不许出现 OVF!，也不许产生溢出事件。
  4. 时间基准：窗口 fs 必须是 STAT 的实测值而不是 --fs 常量；反例：没有
     fs=/fclk= 的流必须标 (名义)，只有 fclk= 时必须按 fclk/312 推算。
  5. 触发标记：帧里没有 FLAG_TRIG 时隐藏（STAT trg=0）；一旦真有一帧带标志
     必须还能显示（正例），否则这个修复会退化成"永远不显示"。
  另有游标诚实读数：两条游标落在同一采样点时 Δt 必须是 "—"，不能是 0.0 µs。

2026-11-30 追加（GUI 跟上固件 v0.2.0 与真波形）：
  6. STAT 按**名字**解析：老 v1 行（只有 v1 字段）不崩、v2 十一个尾字段逐个
     对上、rv/featver 按 0x%08x 显示、未知尾字段（urx/urxe/urxr）保留且不
     破坏已知字段、plseq 显示两次刷新之间的增量。
  7. 真波形：`real_20261129_222209.bin` 里 PRE 4/CAP/PROD 1 的帧是 0..3176
     码的真三角波。曲线点数/逐点值/峰峰值/均值必须等于**独立解码**的输入，
     标题带 seq/ns/ch，频率用 count_periods 同口径并且和抓包自己的 AWG 2000
     对得上；Y 量程必须从这一帧的数据来（两组幅度差 10 倍的帧，量程要跟着变）。

2026-11-30 追加（GUI 终于能改板子设置）：
  8. 第二遍 `run_gui(--transport mailbox)` + 假 link（没有 xsdb、没有串口）：
     窗口照建、状态栏带上 `mailbox(COM13 line=0x3308)`（地址是从回放的
     **真板 banner** 字节里自动抓的）、`NS` 旋钮的命令经后台 worker 到
     `link.send()`（`[tx] ... (queued)`）、回包进入日志、关窗停 worker 且
     link 只 close 一次。
"""

import argparse
import hashlib
import os
import re
import sys
import tempfile
import threading
import time
import traceback

# ---- 必须在 import PyQt5 之前 -------------------------------------------------
os.environ["QT_QPA_PLATFORM"] = "offscreen"
os.environ.setdefault("QT_LOGGING_RULES", "*.debug=false")
# PyQt5 的 wheel 不带字体（Qt5 从 5.15 起不再随包发字体）。offscreen 平台上
# 字体库为空 -> 截图里所有文字变成空白（几何/曲线照画），证据图就没法看了。
# 有系统字体目录就指过去；这不是改程序，只是让截图能读出坐标轴和按钮。
_FONT_DIR = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts")
if os.path.isdir(_FONT_DIR):
    os.environ.setdefault("QT_QPA_FONTDIR", _FONT_DIR)

_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.dirname(_HERE)
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

FIXTURE_DIR = os.path.join(_ROOT, "diag", "fixtures")
FIXTURE_MAIN = os.path.join(FIXTURE_DIR, "real_20261129_153907.bin")
FIXTURE_APPEND = os.path.join(FIXTURE_DIR, "real_20261129_150312.bin")
# v0.2.0 的两份关键抓包（core_e3 / core_e4）：
#   * 222209：PRE 4 + CAP + PROD 1 的帧是 0..3176 码的**真三角波**（AWG 2000 Hz），
#     STAT 已经带 duty/gap/alm/almn/pst/cnt64/blk（但还没有 rv/plseq/featver）。
#   * 235014：软核桥上线，STAT 末尾多了 rv=0x53434f50 / plseq / featver=0x46540001，
#     plseq 从 95 涨到 570（这份抓包没有帧，正好只验 STAT 那一栏）。
FIXTURE_WAVE = os.path.join(FIXTURE_DIR, "real_20261129_222209.bin")
FIXTURE_RV = os.path.join(FIXTURE_DIR, "real_20261129_235014.bin")
DEFAULT_PNG = os.path.join(_ROOT, "artifacts", "demo", "gui_smoke.png")
# 同一张图另存一份给报告用（缺陷修完的"波形终于占满面板"证据）
FIXED_PNG = os.path.join(_ROOT, "artifacts", "demo", "gui_fixed.png")

READ_CHUNK = 4096        # 模拟串口一次 read() 的量：跨块拼帧也顺便走一遍
MIN_FRAMES = 4           # 少于 4 帧说明界面根本没在吃数据

_CHECKS = []


def check(name, cond, detail=""):
    """记一条断言。detail 只做展示，不参与判定。"""
    ok = bool(cond)
    _CHECKS.append((name, ok))
    print("[%s] %-44s %s" % ("PASS" if ok else "FAIL", name, detail))
    return ok


def force_utf8_stdio():
    """Windows 控制台默认 cp936，中文日志会乱码；本脚本自己（不依赖 scope_serial 的）先改掉，
    因为 SKIP 分支在 import scope_serial 之前就要打中文。"""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass


# ---- 把抓包伪装成串口 ---------------------------------------------------------

class FixtureSource(object):
    """把 `diag/fixtures/*.bin`（真板原始串口字节）当成一个串口：

    * `read(n)` 每次最多吐 READ_CHUNK 字节 —— 和 `SerialSource.read()` 的语义一致，
      所以 `on_tick` 里的 `model.feed(data)` 会真的跨块拼帧；
    * `append(path)` 之后继续吐下一个文件 —— 用来验证"界面能接着吃第二份抓包"。
    """

    def __init__(self, paths=(), chunk=READ_CHUNK):
        self.chunk = int(chunk)
        self._blobs = []          # [(basename, bytes)]
        self._blob_i = 0
        self._pos = 0
        self.bytes_out = 0
        self.read_calls = 0
        self._closed = False
        self.held = bool(paths)   # 先压住不吐字节，好抓一张"还没数据"的基线图
        for p in paths:
            self.append(p)

    def resume(self):
        self.held = False

    def append(self, path):
        with open(path, "rb") as fh:
            blob = fh.read()
        self._blobs.append((os.path.basename(path), blob))
        self._closed = False
        return blob

    def read(self, n=65536):
        self.read_calls += 1
        if self.held:
            return b""            # 界面停在"等待数据…"，基线截图用
        want = max(1, min(int(n), self.chunk))
        while self._blob_i < len(self._blobs):
            blob = self._blobs[self._blob_i][1]
            if self._pos < len(blob):
                chunk = blob[self._pos:self._pos + want]
                self._pos += len(chunk)
                self.bytes_out += len(chunk)
                return chunk
            self._blob_i += 1
            self._pos = 0
        return b""

    @property
    def exhausted(self):
        return self._blob_i >= len(self._blobs)

    def is_open(self):
        return not self._closed

    def close(self):
        self._closed = True

    def describe(self):
        names = ", ".join(name for name, _ in self._blobs) or "(empty)"
        return "fixture-replay(%s)" % names


class FakeMailboxLink(object):
    """假 JtagLink：有 start/send/close 表面，但不碰 xsdb、也不碰串口。

    真 JtagLink 是"一个常驻 xsdb + 一个常驻串口读线程"；这里只记录 GUI 到底
    把哪些命令交出来了，并像固件那样回一行 `# OK ...`，让 transport 的事件
    通道（GUI 日志）也被真的走一遍。没有这块，mailbox 的 GUI 路径只能靠人看。
    """

    def __init__(self, port, line, ln, req, xsdb=None):
        self.port = port
        self.addr = (line, ln, req)
        self.xsdb = xsdb
        self.started = 0
        self.closed = 0
        self._sent = []
        self._lock = threading.Lock()

    def start(self):
        self.started += 1

    def send(self, cmd):
        with self._lock:
            self._sent.append(cmd)
        return ("# OK %s\n" % cmd).encode("ascii")

    def close(self):
        self.closed += 1

    def snapshot(self):
        with self._lock:
            return list(self._sent)


# ---- Qt 小工具 ----------------------------------------------------------------

def settle(app, seconds=0.2):
    """只转事件循环，不 sleep 死等。"""
    end = time.time() + seconds
    while time.time() < end:
        app.processEvents()
        time.sleep(0.008)


def pump(app, until, timeout=10.0):
    """转事件循环直到 until() 为真或超时；返回 until() 的最终值。"""
    deadline = time.time() + timeout
    while time.time() < deadline:
        app.processEvents()
        if until():
            return True
        time.sleep(0.008)
    app.processEvents()
    return until()


def grab_png(QtCore, QtGui, win):
    """window.grab() -> (QPixmap, PNG bytes, sha256)。PNG 编码走 Qt 自己，避免依赖 PIL。"""
    pix = win.grab()
    buf = QtCore.QBuffer()
    buf.open(QtCore.QIODevice.WriteOnly)
    pix.save(buf, "PNG")
    data = bytes(buf.data())
    buf.close()
    return pix, data, hashlib.sha256(data).hexdigest()


def nonempty_lines(text):
    return [ln for ln in text.splitlines() if ln.strip()]


def last_stat_kv(replies, ss):
    """抓包里最后一条 `# STAT` 的 kv（用产品解析器，不在这里重新写一份）。"""
    for line in reversed(replies):
        ev = ss.protocol.parse_reply(line)
        if ev.get("kind") == "stat":
            return ev.get("kv", {}), line.strip()
    return {}, ""


def frame_from_values(ss, values, seq=9000, flags=0):
    """用产品协议的 encode+decode 造一帧（和真板帧同构），喂给界面用。"""
    raw = ss.protocol.encode_frame(values, seq=seq, flags=flags)
    frame, _ = ss.protocol.decode_frame(raw)
    frame["source"] = "smoke"
    return frame


def decode_fixture(ss, path, chunk=READ_CHUNK):
    """独立解码一份抓包，返回 (frames, stat_lines)。

    刻意**不经过**窗口/model/RecordingModel：这是"输入"的真值，用来和界面上
    真正画出来的曲线逐点比。解码器仍是产品代码（protocol.StreamDecoder），
    但走的是另一条实例，所以"界面把帧画错/画少"能被它抓出来。
    """
    with open(path, "rb") as fh:
        blob = fh.read()
    dec = ss.protocol.StreamDecoder()
    frames, stats = [], []
    for i in range(0, len(blob), chunk):
        for ev in dec.feed(blob[i:i + chunk]):
            if ev["type"] == "frame":
                frames.append(ev["frame"])
            elif ev["type"] == "reply" and ev.get("kind") == "stat":
                stats.append(ev["raw"])
    return frames, stats


def ramp(center, amp, n=1024, period=64):
    """造一帧整数三角波（不依赖 numpy）：中心 center、幅度 amp 码。"""
    out = []
    for i in range(n):
        ph = (i % period) / float(period)
        out.append(int(round(center + amp * (4.0 * abs(ph - 0.5) - 1.0))))
    return out


def y_contains(win, lo, hi):
    """当前 Y 轴范围是否包住 [lo, hi]。"""
    y = win.plot.viewRange()[1]
    return y[0] <= lo and y[1] >= hi


def report_panel_vs_stream(win, model, replies, ss):
    """只打印、不判定：控制面板/坐标轴/时间基准和真板数据对不对得上（人工复核线索）。"""
    y_rng = win.plot.viewRange()[1]
    vals = list(model.frame["values"]) if model.frame else []
    print("[info] 窗口几何: %dx%d" % (win.width(), win.height()))
    print("[info] 波形 Y 轴范围: %.1f .. %.1f LSB（自动 Y=%s，点『恢复 Y』可重贴合）"
          % (y_rng[0], y_rng[1], "开" if win.auto_y else "关"))
    if vals:
        span = max(vals) - min(vals)
        print("[info] 真板这一帧的幅度: min=%d max=%d 跨度=%d LSB -> 占 Y 轴的 %.1f%%"
              % (min(vals), max(vals), span,
                 100.0 * span / max(1e-9, y_rng[1] - y_rng[0])))
    spins = getattr(win, "spins", {})
    badges = getattr(win, "badges", {})

    def spin(name):
        return spins[name].value() if name in spins else "-"

    def badge(name):
        return badges[name].text() if name in badges else "-"

    print("[info] 面板 vs 数据流: NS spin=%s / 流 ns=%d；CH spin=%s / 流 ch=%s；"
          "LVL spin=%s / model.level=%s；来源标签 NS=%s LVL=%s TRG=%s"
          % (spin("NS"), model.ns, spin("CH"), model.ch, spin("LVL"), model.level,
             badge("NS"), badge("LVL"), badge("TRG")))
    kv, stat = last_stat_kv(replies, ss)
    print("[info] 抓包里最后一条 STAT: %s" % (stat or "(没收到)"))
    print("[info] 时间基准: fs=%d（来源=%s；--fs 默认常量=%d；STAT 的 fs=%s / fclk=%s）"
          % (model.fs, model.fs_source, ss.FS_HW, kv.get("fs"), kv.get("fclk")))
    print("[info] 溢出: 帧 ovf=%d/%d 帧，STAT ovf=%s，日志跳变行=%d 条"
          % (model.ovf_frames, model.frames_ok, model.ovf_stat,
             sum(1 for ln in nonempty_lines(win.log.toPlainText())
                 if "ADC 溢出" in ln)))
    print("[info] 触发标记: %s"
          % ("显示 @%.1f" % win.trg_line.value() if win.trg_line.isVisible()
             else "隐藏（没有帧带 FLAG_TRIG；STAT trg=%s）" % kv.get("trg")))


# ---- 断言脚本（在 Qt 事件循环"里面"跑） ----------------------------------------

def run_scenario(app, ctx):
    QtCore, QtGui, QtWidgets = ctx["QtCore"], ctx["QtGui"], ctx["QtWidgets"]
    source, models = ctx["source"], ctx["models"]
    png_path, timeout = ctx["png"], ctx["timeout"]

    check("Qt 平台是 offscreen（真的没有显示器）",
          app.platformName() == "offscreen", "platformName=%r" % app.platformName())
    nfams = len(QtGui.QFontDatabase().families())
    print("[info] 字体数据库: %d 个 family（0 则截图里文字会是空的，只是证据图难看，"
          "不影响断言）" % nfams)

    settle(app, 0.35)
    wins = [w for w in app.topLevelWidgets() if isinstance(w, QtWidgets.QMainWindow)]
    if not check("run_gui() 建出了主窗口（ScopeWindow 真的被构造）", len(wins) == 1,
                 "找到 %d 个 QMainWindow" % len(wins)):
        return
    win = wins[0]
    ctx["main_win"] = win          # mailbox 场景要能分辨"哪一个是第二个窗口"

    sh = win.sizeHint()
    check("窗口 sizeHint 非零", sh.width() > 0 and sh.height() > 0,
          "sizeHint=%dx%d 实际=%dx%d" % (sh.width(), sh.height(),
                                         win.width(), win.height()))
    check("绘图区已布局（gw 宽 > 400）",
          win.gw.width() > 400 and win.gw.height() > 200,
          "gw=%dx%d" % (win.gw.width(), win.gw.height()))

    if not check("ScopeModel 实例已创建", len(models) == 1, "记录到 %d 个" % len(models)):
        return
    model = models[0]

    # 基线：此时 source 还空，界面应该是"等待数据…"的空白图
    pix0, data0, hash0 = grab_png(QtCore, QtGui, win)
    baseline_text = win.lbl_status.text()
    print("[info] 喂数据前状态栏: %s" % baseline_text)
    print("[info] 喂数据前 grab(): %dx%d, PNG %d B" % (pix0.width(), pix0.height(), len(data0)))

    # ---- 第一次喂：真板抓包 B ------------------------------------------------
    source.resume()
    print("[info] 开始回放 %s（%d B，%d B/次 read）"
          % (os.path.basename(FIXTURE_MAIN), os.path.getsize(FIXTURE_MAIN), source.chunk))
    got = pump(app, lambda: model.frames_ok >= MIN_FRAMES, timeout=timeout)
    check("喂真板字节后 model.frames_ok >= %d" % MIN_FRAMES, got and model.frames_ok >= MIN_FRAMES,
          "frames_ok=%d（%.1f KB 已喂）" % (model.frames_ok, source.bytes_out / 1024.0))
    check("第一次喂：bad_crc == 0", model.bad_crc == 0,
          "bad_crc=%d bad_frames=%d seq_gaps=%d"
          % (model.bad_crc, model.bad_frames, model.seq_gaps))
    check("第一次喂：抓包里每帧都是 ns=1024 / 1024 个样点",
          model.ns == 1024 and all(f["ns"] == 1024 and len(f["values"]) == 1024
                                   for f in model.captured),
          "model.ns=%d 帧数=%d" % (model.ns, len(model.captured)))
    print("[info] 第一次喂后 model: frames_ok=%d bad_frames=%d bad_crc=%d gaps=%d "
          "ns=%d fs=%d captured=%d"
          % (model.frames_ok, model.bad_frames, model.bad_crc, model.seq_gaps,
             model.ns, model.fs, len(model.captured)))

    # 让它把这份抓包吃完（最后一帧才是完整 1024 点；exhausted 说明最后一块字节已喂进）
    pump(app, lambda: source.exhausted, timeout=timeout)
    settle(app, 0.3)

    # ---- 图上的东西是不是真的被 setData 了 -----------------------------------
    xs, ys = win.curve.getData()
    xs = [] if xs is None else list(xs)
    ys = [] if ys is None else list(ys)
    last_vals = list(model.frame["values"]) if model.frame else []
    check("curve.setData() 的点数 == 最后一帧样点数",
          len(ys) == 1024 and len(xs) == 1024,
          "x=%d 点 y=%d 点" % (len(xs), len(ys)))
    check("画的就是解码出来的那一帧（逐点相等）", ys == last_vals,
          "seq=#%s 前 3 点=%s" % (model.frame["seq"] if model.frame else "-", ys[:3]))
    check("x 轴是 0..ns-1", bool(xs) and xs[0] == 0 and xs[-1] == 1023,
          "x[0]=%s x[-1]=%s" % (xs[0] if xs else None, xs[-1] if xs else None))

    items = list(win.plot.listDataItems())
    names = []
    for it in items:
        fn = getattr(it, "name", None)
        nm = fn() if callable(fn) else None
        names.append(nm or type(it).__name__)
    check("波形面板有 3 条数据曲线（raw + env_min + env_max）",
          len(items) >= 3, "%d 条: %s" % (len(items), names))
    check("主曲线画笔已设置", win.curve.opts.get("pen") is not None,
          "pen=%r" % (win.curve.opts.get("pen"),))
    check("ENV 0 帧：包络曲线/填充是隐藏的",
          not win.env_min.isVisible() and not win.env_max.isVisible()
          and not win.env_fill.isVisible(), "env_min.env 包络隐藏")
    check("波形面板条目齐全（3 曲线 + 包络填充 + 触发线 + 2 游标）",
          len(win.plot.items) >= 6, "plot.items=%d" % len(win.plot.items))

    ss = ctx["ss"]
    status = win.lbl_status.text()
    loglines = nonempty_lines(win.log.toPlainText())
    stat_kv, stat_line = last_stat_kv(ctx["replies"], ss)
    print("[info] 抓包 STAT: %s" % (stat_line or "(没收到)"))
    check("抓包里解析出了 STAT（缺陷 2/3/4/5 都靠它）",
          bool(stat_kv) and model.stat_seen, "kv=%s" % stat_kv)

    # ---- v0.2.0：STAT 按名字解析（153907 是**老 v1 固件**抓包）---------------
    # 这条抓包的 STAT 只有 v1 字段（没有 duty/alm/.../featver）。以前按位置切
    # 尾字段的写法在这里就会 KeyError/IndexError；界面必须照常活着，那一栏显示
    # '—' 而不是臆造 0。
    pump(app, lambda: "—" in win.lbl_stat.text(), timeout=5.0)
    check("老 v1 STAT（只有 v1 字段）：v2 尾字段全部解析成 None，不崩",
          model.stat_seen
          and all(model.stat.get(n) is None for n in ss.STAT_V2_FIELDS)
          and model.stat_v2 is False,
          "present=%s" % sorted(model.stat.get("present") or []))
    check("老 v1 STAT：已知字段照样解析对（lvl/ns/ch/cnt）",
          model.stat.get("lvl") == stat_kv.get("lvl")
          and model.stat.get("ns") == 1024 and model.stat.get("ch") == 0
          and model.stat.get("cnt") == stat_kv.get("cnt"),
          "lvl=%s ns=%s ch=%s cnt=%s"
          % (model.stat.get("lvl"), model.stat.get("ns"),
             model.stat.get("ch"), model.stat.get("cnt")))
    v1_label = win.lbl_stat.text()
    check("老 v1 STAT：固件状态栏照常显示，六个 v2 值都是 '—' 且标 (v1 STAT)",
          v1_label.count("—") >= 7 and "(v1 STAT" in v1_label,
          v1_label)

    # ---- 缺陷 5：触发标记不许是装饰 ------------------------------------------
    label_txt = ""
    trg_label = getattr(win.trg_line, "label", None)
    if trg_label is not None:
        label_txt = getattr(trg_label, "format", "") or ""
        if not label_txt:
            try:
                label_txt = trg_label.textItem.toPlainText()
            except Exception:
                pass
    check("触发标记的标签写明了它是什么（帧标志，不是实测位置）",
          "帧标志" in label_txt, "label=%r" % label_txt)
    check("没有 FLAG_TRIG 的帧 + STAT trg=0：触发标记隐藏",
          (not win.trg_line.isVisible()) and (not model.frame.get("is_trigger"))
          and stat_kv.get("trg") == 0,
          "visible=%s frame.is_trigger=%s STAT trg=%s"
          % (win.trg_line.isVisible(), model.frame.get("is_trigger"), stat_kv.get("trg")))
    # 正例：万一真有一帧带 FLAG_TRIG，标记必须还能显示（否则修成"永不显示"也能过）
    trig_frame = frame_from_values(ss, [1000, 2000, 3000, 1500] * 4, seq=9100,
                                   flags=ss.protocol.FLAG_TRIG)
    saved_trg = model.trigger
    model.trigger = 1
    win._update_frame(trig_frame)
    settle(app, 0.05)
    check("反例的正例：帧带 FLAG_TRIG 时标记回到 --trig-pos 显示",
          win.trg_line.isVisible()
          and abs(win.trg_line.value() - 0.5 * (len(trig_frame["values"]) - 1)) < 1.0,
          "visible=%s value=%.1f" % (win.trg_line.isVisible(), win.trg_line.value()))
    model.trigger = saved_trg
    win._update_frame(model.frame)
    settle(app, 0.05)
    check("回到没有标志的真板帧：标记又隐藏", not win.trg_line.isVisible(),
          "visible=%s" % win.trg_line.isVisible())

    # ---- 缺陷 2：控制面板跟着板子 STAT 回读走 --------------------------------
    def spin(name):
        return win.spins[name].value()

    check("面板 NS == STAT 的 ns（不是 --ns 256）",
          spin("NS") == stat_kv.get("ns") and spin("NS") == 1024,
          "NS spin=%d STAT ns=%s" % (spin("NS"), stat_kv.get("ns")))
    check("面板 LVL == STAT 的 lvl（不是 --level 2048）",
          spin("LVL") == stat_kv.get("lvl") and spin("LVL") != 2048,
          "LVL spin=%d STAT lvl=%s" % (spin("LVL"), stat_kv.get("lvl")))
    check("面板 CH/RATE == STAT 的 ch/rate",
          spin("CH") == stat_kv.get("ch") and spin("RATE") == stat_kv.get("rate"),
          "CH=%d RATE=%d" % (spin("CH"), spin("RATE")))
    check("TRG 按钮勾选状态 == STAT trg=0（板子在关触发）",
          win.btn_trg.isChecked() == bool(stat_kv.get("trg")) and win.btn_trg.text() == "触发开关 · 关",
          "checked=%s text=%s" % (win.btn_trg.isChecked(), win.btn_trg.text()))
    check("来源标签：NS/LVL 是『板』，STAT 不带的 PRE 还是『设』",
          win.badges["NS"].text() == "板" and win.badges["LVL"].text() == "板"
          and win.badges["PRE"].text() == "设",
          "NS=%s LVL=%s PRE=%s" % (win.badges["NS"].text(),
                                   win.badges["LVL"].text(), win.badges["PRE"].text()))
    tx = [ln for ln in loglines if ln.startswith("[tx")]
    check("面板同步没有发任何命令（不是靠 SET 把值改回去的）", not tx,
          "%d 条 [tx]: %s" % (len(tx), " | ".join(tx[:3])))

    panel_labels = {widget.text() for widget in win.findChildren(QtWidgets.QLabel)}
    expected_labels = {"抽取倍率", "每帧采样点数", "输入通道", "触发电平", "预触发帧数"}
    check("采集设置和纵轴控件显示中文术语",
          expected_labels <= panel_labels
          and win.btn_env.text().startswith("包络显示")
          and win.chk_auto_y.text() == "纵轴自动缩放"
          and win.btn_yfit.text() == "恢复纵轴自动缩放"
          and win.btn_yfull.text() == "纵轴满量程显示",
          "缺少采集标签：%s" % sorted(expected_labels - panel_labels))
    win.btn_edge.click()
    falls = win.btn_edge.text() == "触发边沿 · 下降沿"
    win.btn_edge.click()
    check("触发边沿显示中文，仍发送协议参数 F/R",
          falls and win.btn_edge.text() == "触发边沿 · 上升沿"
          and win.transport.sent[-2:] == ["EDGE F", "EDGE R"],
          "发送：%r" % win.transport.sent[-2:])

    # ---- 缺陷 4：时间基准不是 --fs 常量 --------------------------------------
    check("窗口/模型 fs == STAT 实测 fs（不是 115740）",
          model.fs == stat_kv.get("fs") and win.fs == model.fs
          and model.fs != ss.FS_HW and model.fclk == stat_kv.get("fclk"),
          "model.fs=%d win.fs=%d STAT fs=%s fclk=%s"
          % (model.fs, win.fs, stat_kv.get("fs"), stat_kv.get("fclk")))
    check("fs 来源标成 fs=（实测），状态栏没有『名义』字样",
          model.fs_source == "fs" and "(名义)" not in status,
          "fs_source=%s status=%s" % (model.fs_source, status))
    # 反例：没有 fs=/fclk= 的流必须老实说"名义"
    m_nom = ctx["ModelCls"]()
    m_nom.feed(ss.protocol.encode_frame([1] * 8, seq=1))
    check("反例：没收到 fs=/fclk= 时状态栏标『名义』",
          m_nom.fs == ss.FS_HW and m_nom.fs_source == "nominal"
          and "(名义)" in ss.status_line(m_nom),
          ss.status_line(m_nom))
    # 只报 fclk 时按 SPEC H1 自己推 fs = fclk/312
    m_clk = ctx["ModelCls"]()
    m_clk.feed(ss.protocol.encode_frame([1] * 8, seq=1))
    m_clk.feed(b"# STAT fclk=36324722 lvl=2560 trg=0 ovf=0\n")
    check("反例：只有 fclk= 时按 fclk/312 推算 fs",
          m_clk.fs == 36324722 // ss.FS_DIV and m_clk.fs_source == "fclk"
          and "fclk推算" in ss.status_line(m_clk),
          "fs=%d src=%s" % (m_clk.fs, m_clk.fs_source))

    # ---- 缺陷 3：ADC 溢出必须看得见 ------------------------------------------
    ovf_cap = sum(1 for f in model.captured if f.get("is_overflow"))
    check("模型统计了溢出帧（>=1 且和 captured 里数得出来的一致）",
          model.ovf_frames >= 1 and model.ovf_frames == ovf_cap,
          "ovf_frames=%d captured 里=%d/%d" % (model.ovf_frames, ovf_cap,
                                               len(model.captured)))
    check("状态栏有 ovf=n/总帧数，且非 0 时带 OVF! 记号并标红",
          ("ovf=%d/%d" % (model.ovf_frames, model.frames_ok)) in status
          and "OVF!" in status
          and "background" in win.lbl_status.styleSheet(),
          status)
    ovf_logs = [ln for ln in loglines if "ADC 溢出" in ln]
    check("溢出只在状态跳变时写日志（0 < 行数 << 帧数）",
          0 < len(ovf_logs) < model.frames_ok,
          "%d 行溢出日志 / %d 帧：%s" % (len(ovf_logs), model.frames_ok,
                                        " | ".join(ovf_logs[:2])))
    # 反例：不带 FLAG_OVF 的帧既不许计数、也不许出现 OVF! 记号
    m_ok = ctx["ModelCls"]()
    m_ok.feed(ss.protocol.encode_frame([2048] * 8, seq=1))
    check("反例：没有 FLAG_OVF 的帧不计数、不产生事件、没有 OVF! 记号",
          m_ok.ovf_frames == 0 and not m_ok.ovf_events
          and "OVF!" not in ss.status_line(m_ok)
          and "ovf=0/1" in ss.status_line(m_ok),
          ss.status_line(m_ok))
    m_ovf = ctx["ModelCls"]()
    m_ovf.feed(ss.protocol.encode_frame([2048] * 8, seq=1,
                                        flags=ss.protocol.FLAG_OVF))
    check("正例：带 FLAG_OVF 的帧计数 + 记一条跳变事件",
          m_ovf.ovf_frames == 1 and len(m_ovf.ovf_events) == 1
          and "OVF!" in ss.status_line(m_ovf),
          "ovf=%d events=%d" % (m_ovf.ovf_frames, len(m_ovf.ovf_events)))

    # ---- 缺陷 1：Y 轴自动缩放 ------------------------------------------------
    full_span = ss.Y_FULL[1] - ss.Y_FULL[0]
    y0, y1 = win.plot.viewRange()[1]
    check("自动 Y 默认开（复选框勾着）",
          win.auto_y and win.chk_auto_y.isChecked(),
          "auto_y=%s checked=%s" % (win.auto_y, win.chk_auto_y.isChecked()))
    check("Y 范围包住真板帧的 min/max（以前是 -64..4160 的一条平线）",
          y_contains(win, min(last_vals), max(last_vals)),
          "Y=%.1f..%.1f 帧 min/max=%d/%d" % (y0, y1, min(last_vals), max(last_vals)))
    check("Y 范围不再是满量程（波形撑满面板而不是压成一线）",
          (y1 - y0) < 0.25 * full_span,
          "Y 跨度=%.1f LSB / 满量程 %.0f" % (y1 - y0, full_span))

    # 反例：操作员手动拖了 Y，自动缩放必须让位，之后也不许抢回来
    vb = win.plot.getViewBox()
    vb.setYRange(0.0, 100.0, padding=0)
    vb.sigRangeChangedManually.emit([False, True])      # 等价于用户拖/滚 Y 轴
    settle(app, 0.05)
    check("手动缩放 Y 后『自动 Y』自动关掉（不跟操作员抢）",
          (not win.auto_y) and (not win.chk_auto_y.isChecked()),
          "auto_y=%s checked=%s" % (win.auto_y, win.chk_auto_y.isChecked()))
    for _ in range(3):
        win._update_frame(model.frame)
    settle(app, 0.05)
    y_man = win.plot.viewRange()[1]
    check("自动 Y 关掉以后后续帧不会把手动范围抢回去",
          abs(y_man[0] - 0.0) < 1.0 and abs(y_man[1] - 100.0) < 1.0,
          "Y=%.1f..%.1f（手动设的 0..100）" % (y_man[0], y_man[1]))

    # 正例：『恢复 Y』立刻贴合；『满量程 Y』随时能切回全码域
    win.btn_yfit.click()
    settle(app, 0.05)
    check("『恢复 Y』重新打开自动并立刻贴合当前帧",
          win.auto_y and win.chk_auto_y.isChecked()
          and y_contains(win, min(last_vals), max(last_vals)),
          "Y=%.1f..%.1f" % tuple(win.plot.viewRange()[1]))
    win.btn_yfull.click()
    y_full = win.plot.viewRange()[1]
    check("『满量程 Y』切回 %d..%d（full-scale 一直可用）" % ss.Y_FULL,
          abs(y_full[0] - ss.Y_FULL[0]) < 1.0 and abs(y_full[1] - ss.Y_FULL[1]) < 1.0
          and not win.auto_y,
          "Y=%.1f..%.1f" % (y_full[0], y_full[1]))
    win.btn_yfit.click()
    settle(app, 0.05)

    # 抖动抑制：帧长不变但更窄的帧不许马上把 Y 缩下来（否则每帧都在跳）
    narrow = frame_from_values(ss, [2560 + (i % 3) for i in range(1024)], seq=9200)
    for _ in range(5):
        win._update_frame(narrow)
    settle(app, 0.05)
    y_n = win.plot.viewRange()[1]
    check("更窄的帧几帧之内不会缩 Y（放大立刻、缩小要等 %d 帧）"
          % ss.Y_CONTRACT_FRAMES,
          y_contains(win, 2560, 2562) and (y_n[1] - y_n[0]) > 20.0,
          "Y=%.1f..%.1f（等宽 1024，换了幅度）" % (y_n[0], y_n[1]))
    # 反过来：更宽的帧必须立刻展开（不能等到收缩窗口）
    wide = frame_from_values(ss, [0, 4095] * 512, seq=9300)
    win._update_frame(wide)
    check("更宽的帧立刻把 Y 展开（不拖拍）", y_contains(win, 0, 4095),
          "Y=%.1f..%.1f" % tuple(win.plot.viewRange()[1]))
    win._update_frame(model.frame)
    win.btn_yfit.click()          # 回到真板帧的贴合范围，给下面的截图用
    settle(app, 0.05)
    check("恢复后 Y 又贴合真板帧（截图/读数基于同一状态）",
          y_contains(win, min(last_vals), max(last_vals))
          and (win.plot.viewRange()[1][1] - win.plot.viewRange()[1][0]) < 0.25 * full_span,
          "Y=%.1f..%.1f" % tuple(win.plot.viewRange()[1]))

    # ---- 次要缺陷：短帧游标读数要诚实 ----------------------------------------
    win.cursors[0].setValue(1023.0)
    win.cursors[1].setValue(1023.0)
    settle(app, 0.05)
    txt_same = win.meas.text()
    check("两条游标同一采样点：Δt 显示 —，不是 0.0 µs",
          "Δt = —" in txt_same and "Δt = 0.0" not in txt_same, txt_same)
    win.cursors[0].setValue(5000.0)      # 超出帧长 -> 夹到 n-1，且要如实说
    win.cursors[1].setValue(5000.0)
    settle(app, 0.05)
    check("游标越界被夹住，读数里如实提示", "游标夹到" in win.meas.text(),
          win.meas.text())
    win.cursors[0].setValue(64.0)
    win.cursors[1].setValue(160.0)
    settle(app, 0.05)

    # ---- 缺陷 2（后半）：CSV 元数据来自流，不是面板 --------------------------
    # 故意把面板改成错的：如果导出还抄面板，下面两条会失败
    win.spins["LVL"].setValue(1234)
    win.btn_trg.blockSignals(True)
    win.btn_trg.setChecked(True)
    win.btn_trg.blockSignals(False)
    win.on_export()
    m = re.search(r"-> (\S+\.csv)", win.log.toPlainText())
    csv_out = m.group(1) if m else ""
    check("导出按钮真的写出了 CSV", bool(csv_out) and os.path.exists(csv_out),
          csv_out or "(日志里没有路径)")
    csv_meta = ss.read_csv(csv_out)[0] if csv_out and os.path.exists(csv_out) else {}
    check("CSV level 来自流（STAT lvl=%s），不是面板默认 2048 / 故意改的 1234"
          % stat_kv.get("lvl"),
          csv_meta.get("level") == str(stat_kv.get("lvl"))
          and csv_meta.get("level") not in ("2048", "1234"),
          "CSV level=%s" % csv_meta.get("level"))
    check("CSV trigger 来自流（STAT trg=%s），不是面板勾上的 1"
          % stat_kv.get("trg"),
          csv_meta.get("trigger") == str(stat_kv.get("trg"))
          and csv_meta.get("trigger") != "1",
          "CSV trigger=%s" % csv_meta.get("trigger"))
    check("CSV 注释里写明了元数据来源 stream(STAT)",
          csv_meta.get("meta_src") == "stream(STAT)"
          and csv_meta.get("fclk") == str(stat_kv.get("fclk")),
          "meta_src=%s fclk=%s" % (csv_meta.get("meta_src"), csv_meta.get("fclk")))

    # 面板被改错之后，板子再回读一次必须把面板拉回真值，并把标签翻回『板』
    win._sync_panel_from_stream()
    check("板子再回读一次：被改错的面板值被拉回 2560 / TRG 0",
          spin("LVL") == stat_kv.get("lvl") and not win.btn_trg.isChecked()
          and win.badges["LVL"].text() == "板",
          "LVL=%d TRG=%s badge=%s" % (spin("LVL"), win.btn_trg.isChecked(),
                                      win.badges["LVL"].text()))
    # 反例：按 SET 之后该行必须标『设』（值是你刚设的，不再冒充板子值）
    win.on_param("NS")
    check("按 SET 后该行来源标签变成『设』，且命令确实发出去了",
          win.badges["NS"].text() == "设" and "[tx] NS" in win.log.toPlainText(),
          "badge=%s" % win.badges["NS"].text())
    win._sync_panel_from_stream()
    check("下一次 STAT 回读又翻回『板』", win.badges["NS"].text() == "板",
          "badge=%s" % win.badges["NS"].text())

    # ---- 收尾读数 ------------------------------------------------------------
    status = win.lbl_status.text()
    print("[info] 状态栏: %s" % status)
    print("[info] 游标读数: %s" % win.meas.text())
    check("状态栏被 _update_status() 更新过",
          ("fps=" in status) and ("bad=0(CRC 0)" in status) and ("fs=" in status)
          and ("ns=1024" in status), status)
    check("游标读数被 on_cursor_moved() 更新过（含 Δt/ΔV）",
          ("Δt" in win.meas.text()) and ("ΔV" in win.meas.text()), win.meas.text())
    report_panel_vs_stream(win, model, ctx["replies"], ss)

    loglines = nonempty_lines(win.log.toPlainText())
    print("[info] 日志控件前 3 行: %s" % " | ".join(loglines[:3]))
    check("日志控件被 _log() 写过（transport/source 握手行在）",
          any("transport:" in ln for ln in loglines)
          and any("source:" in ln for ln in loglines), "%d 行日志" % len(loglines))
    print("[info] 界面自己发出的命令（窗口刚建好、用户没点任何按钮时）: %s"
          % (" | ".join(ln for ln in loglines if ln.startswith("[tx]")) or "无"))

    # ---- 抓图落盘 -----------------------------------------------------------
    pix1, data1, hash1 = grab_png(QtCore, QtGui, win)
    check("喂数据后 grab() 渲染变了（空白图 -> 有波形）",
          hash1 != hash0 and len(data1) != len(data0),
          "baseline PNG %d B / now %d B" % (len(data0), len(data1)))

    ensure_dir(os.path.dirname(png_path))
    ok_save = bool(pix1.save(png_path))
    size = os.path.getsize(png_path) if os.path.exists(png_path) else 0
    img = QtGui.QImage(png_path)
    with open(png_path, "rb") as fh:
        magic = fh.read(8)
    check("window.grab() 存成 PNG 成功", ok_save and magic == b"\x89PNG\r\n\x1a\n",
          "magic=%r" % magic)
    # 同一张图另存 artifacts/demo/gui_fixed.png：修复后的证据图
    fixed_path = ctx.get("fixed_png") or ""
    if fixed_path:
        ensure_dir(os.path.dirname(fixed_path))
    fixed_ok = bool(fixed_path) and pix1.save(fixed_path)
    fixed_size = os.path.getsize(fixed_path) if fixed_ok else 0
    ctx["fixed"] = {"path": fixed_path, "bytes": fixed_size,
                    "wh": (pix1.width(), pix1.height())}
    check("修复后的证据图 gui_fixed.png 已落盘（和 grab() 同尺寸）",
          fixed_ok and fixed_size > 20 * 1024,
          "%s %d B %dx%d" % (fixed_path, fixed_size, pix1.width(), pix1.height()))
    check("PNG 不是空图（> 20 KB）", size > 20 * 1024, "%d B" % size)
    check("PNG 像素尺寸 > 400x400",
          (not img.isNull()) and img.width() > 400 and img.height() > 400,
          "%dx%d" % (img.width(), img.height()))
    check("落盘 PNG 的尺寸 == window.grab() 的尺寸（存的就是这张图）",
          img.width() == pix1.width() and img.height() == pix1.height(),
          "grab=%dx%d file=%dx%d" % (pix1.width(), pix1.height(),
                                     img.width(), img.height()))

    # ---- 第二次喂：追加另一份真板抓包 ---------------------------------------
    frames_before = model.frames_ok
    captured_before = len(model.captured)
    blob2 = source.append(FIXTURE_APPEND)
    print("[info] 追加回放 %s（%d B）" % (os.path.basename(FIXTURE_APPEND), len(blob2)))
    grew = pump(app, lambda: model.frames_ok >= frames_before + MIN_FRAMES, timeout=timeout)
    pump(app, lambda: source.exhausted, timeout=timeout)
    settle(app, 0.3)
    check("第二次喂（追加抓包）没有崩、帧数继续长",
          grew and model.frames_ok >= frames_before + MIN_FRAMES,
          "frames_ok %d -> %d，captured %d -> %d"
          % (frames_before, model.frames_ok, captured_before, len(model.captured)))
    check("第二次喂后窗口还在、还能抓图",
          win.isVisible() and grab_png(QtCore, QtGui, win)[0].width() > 400,
          "窗口 %dx%d，状态栏: %s" % (win.width(), win.height(), win.lbl_status.text()))
    print("[info] 第二次喂后 model: frames_ok=%d bad_frames=%d bad_crc=%d gaps=%d "
          "ns=%d fs=%d"
          % (model.frames_ok, model.bad_frames, model.bad_crc, model.seq_gaps,
             model.ns, model.fs))
    if model.bad_crc or model.bad_frames:
        print("[warn] 两份抓包在字节层面首尾相接处产生了解码器重同步残帧："
              "bad_frames=%d bad_crc=%d（真实串口是连续流，不会有这个接缝；"
              "这里只是把两个独立文件硬接起来，属于回放方式，不是界面 bug）"
              % (model.bad_frames, model.bad_crc))

    pix2, data2, hash2 = grab_png(QtCore, QtGui, win)
    check("追加后渲染又变了（第二份抓包真的进了图）", hash2 != hash1,
          "PNG %d B -> %d B" % (len(data1), len(data2)))

    # ======================================================================
    # v0.2.0 软核 STAT：235014 的 STAT 末尾有 rv / plseq / featver
    # （放在真波形之前喂：这份抓包没有模拟波形，只有 4 个 CSV 文本帧 + 3 行 STAT，
    #  真波形要留到最后当"最后一帧"，截图/状态栏才对得上。）
    # ======================================================================
    _, rv_stat_lines = decode_fixture(ss, FIXTURE_RV)
    want_rv = ss.parse_stat(rv_stat_lines[-1])
    print("[info] 235014 最后一行 STAT: %s" % want_rv["raw"])
    source.append(FIXTURE_RV)
    pump(app, lambda: source.exhausted, timeout=timeout)
    pump(app, lambda: "plseq=570" in win.lbl_stat.text(), timeout=5.0)
    settle(app, 0.2)

    want_v2 = {"duty": 100, "gap": 1, "alm": 1, "almn": 7168, "pst": 6,
               "cnt64h": 0, "cnt64l": 258927, "blk": 0, "rv": 0x53434F50,
               "plseq": 570, "featver": 0x46540001}
    check("真板 v2 STAT（235014）：十一个尾字段按名字全部解析正确",
          all(model.stat.get(k) == v for k, v in want_v2.items()),
          "偏差=%s" % {k: model.stat.get(k) for k, v in want_v2.items()
                       if model.stat.get(k) != v})
    check("rv 按 0x%08x 显示（0x53434f50 = 'SCOP'）",
          ss.fmt_stat_hex(model.stat, "rv") == "0x53434f50"
          and "rv=0x53434f50" in win.lbl_stat.text(),
          "fmt=%s label=%s" % (ss.fmt_stat_hex(model.stat, "rv"),
                               win.lbl_stat.text()))
    check("featver 按 0x%08x 显示",
          ss.fmt_stat_hex(model.stat, "featver") == "0x46540001"
          and "featver=0x46540001" in win.lbl_stat.text(),
          "fmt=%s" % ss.fmt_stat_hex(model.stat, "featver"))
    check("plseq 显示两次刷新之间的增量（366 -> 570 = +204）",
          model.plseq == 570 and model.plseq_delta == 204
          and "plseq=570(+204)" in win.lbl_stat.text(),
          "plseq=%s delta=%s label=%s"
          % (model.plseq, model.plseq_delta, win.lbl_stat.text()))
    check("固件状态栏显示 blk/alm/almn/pst 真值（不是面板默认值）",
          "blk=0" in win.lbl_stat.text() and "alm=1/7168" in win.lbl_stat.text()
          and "pst=6" in win.lbl_stat.text(),
          win.lbl_stat.text())

    # 未知尾字段：明天固件会追加 urx/urxe/urxr。解析要保留、界面照常显示、已知字段不变。
    saved = (model.stat, model.stat_line, model.plseq_delta)
    fut_line = rv_stat_lines[-1] + " urx=1 urxe=0 urxr=0"
    model.stat = ss.parse_stat(fut_line)
    model.plseq_delta = 0
    win._update_stat_label()
    fut_label = win.lbl_stat.text()
    check("未知尾字段（urx/urxe/urxr）保留在 unknown 里，已知字段不受影响",
          model.stat.get("unknown") == {"urx": "1", "urxe": "0", "urxr": "0"}
          and model.stat.get("alm") == 1
          and model.stat.get("featver") == 0x46540001,
          "unknown=%s alm=%s" % (model.stat.get("unknown"),
                                 model.stat.get("alm")))
    check("未知尾字段出现在固件状态栏末尾（+urx=1 ...），界面不崩",
          "+urx=1" in fut_label and "+urxe=0" in fut_label
          and "+urxr=0" in fut_label and "rv=0x53434f50" in fut_label,
          fut_label)
    check("未知尾字段在 tooltip 里能看全（STAT 原文）",
          "urx=1" in win.lbl_stat.toolTip() and "urxe=0" in win.lbl_stat.toolTip(),
          win.lbl_stat.toolTip()[-80:])
    model.stat, model.stat_line, model.plseq_delta = saved
    win._update_stat_label()

    # ======================================================================
    # v0.2.0 真波形：222209 里 PRE 4 / CAP / PROD 1 的帧是 0..3176 码的真三角波
    # ======================================================================
    wave_frames, wave_stat_lines = decode_fixture(ss, FIXTURE_WAVE)
    want_wave = wave_frames[-1]
    want_vals = list(want_wave["values"])
    want_pp = max(want_vals) - min(want_vals)
    want_mean = sum(want_vals) / float(len(want_vals))
    want_periods = ss.count_periods(want_vals)
    print("[info] 真波形输入（独立解码 %s）：%d 帧，最后一帧 seq=#%d ns=%d "
          "min=%d max=%d pp=%d mean=%.1f periods=%d"
          % (os.path.basename(FIXTURE_WAVE), len(wave_frames), want_wave["seq"],
             want_wave["ns"], min(want_vals), max(want_vals), want_pp, want_mean,
             want_periods))
    if not check("222209 抓包里真的解出了带波形的帧（输入非空、pp > 3000）",
                 len(wave_frames) >= 4 and want_pp > 3000,
                 "%d 帧 pp=%d" % (len(wave_frames), want_pp)):
        return

    frames_before_wave = model.frames_ok
    blob3 = source.append(FIXTURE_WAVE)
    print("[info] 追加回放 %s（%d B）" % (os.path.basename(FIXTURE_WAVE), len(blob3)))
    pump(app, lambda: model.frames_ok > frames_before_wave, timeout=timeout)
    pump(app, lambda: source.exhausted, timeout=timeout)
    settle(app, 0.3)

    check("真波形帧进到界面：model.frame 就是抓包里最后一帧",
          model.frame is not None and model.frame["seq"] == want_wave["seq"]
          and list(model.frame["values"]) == want_vals,
          "model.frame seq=%s（期望 #%d）"
          % (model.frame["seq"] if model.frame else None, want_wave["seq"]))
    xs_w, ys_w = win.curve.getData()
    ys_w = [] if ys_w is None else list(ys_w)
    check("真波形画出来的点数 == 输入点数（%d）" % len(want_vals),
          len(ys_w) == len(want_vals), "curve=%d 点 输入=%d 点"
          % (len(ys_w), len(want_vals)))
    check("真波形逐点等于输入（不是平线/噪声，也没被重采样）",
          ys_w == want_vals,
          "前 3 点=%s 输入前 3 点=%s" % (ys_w[:3], want_vals[:3]))
    check("真波形峰峰值 == 输入 max-min（%d LSB，> 3000 才算真有波形）" % want_pp,
          win.wave_stats.get("vpp") == want_pp and want_pp > 3000,
          "GUI pp=%s 输入 pp=%d" % (win.wave_stats.get("vpp"), want_pp))
    check("真波形均值 == 输入均值（%.2f LSB）" % want_mean,
          abs((win.wave_stats.get("mean") or 0.0) - want_mean) < 1e-6,
          "GUI mean=%s 输入 mean=%.4f"
          % (win.wave_stats.get("mean"), want_mean))

    title = win.wave_title
    print("[info] 波形标题: %s" % title)
    print("[info] 波形 Y 轴: %.1f .. %.1f LSB"
          % tuple(win.plot.viewRange()[1]))
    check("波形标题带 seq / ns / ch",
          ("seq=#%d" % want_wave["seq"]) in title
          and ("ns=%d" % want_wave["ns"]) in title
          and ("ch=%d" % want_wave["ch"]) in title,
          title)
    check("波形标题带峰峰值/均值/频率",
          ("Vpp=%d LSB" % want_pp) in title and ("mean=%.1f LSB" % want_mean) in title
          and ("周期/帧" in title),
          title)
    want_hz = want_periods * model.fs / float(want_wave["ns"])
    check("频率用 count_periods 同口径（%d 周期/帧 -> %s）"
          % (want_periods, ss.fmt_si(want_hz)),
          win.wave_stats.get("periods") == want_periods
          and abs((win.wave_stats.get("hz") or 0.0) - want_hz) < 1e-6
          and ("f=%s" % ss.fmt_si(want_hz)) in title,
          "periods=%s hz=%s title=%s"
          % (win.wave_stats.get("periods"), win.wave_stats.get("hz"), title))
    check("频率和抓包自己那条 `OK AWG hz=2000` 相符（差 < 10%，不是自己证自己）",
          abs(want_hz - 2000.0) / 2000.0 < 0.10,
          "%.1f Hz vs AWG 2000 Hz" % want_hz)

    y_wave = win.plot.viewRange()[1]
    span_wave = y_wave[1] - y_wave[0]
    full_span = ss.Y_FULL[1] - ss.Y_FULL[0]
    check("Y 量程从这一帧的数据来：包住 min/max、约等于 pp*1.16、不是满量程",
          y_wave[0] <= min(want_vals) and y_wave[1] >= max(want_vals)
          and 1.10 * want_pp < span_wave < 1.30 * want_pp
          and span_wave < 0.95 * full_span,
          "Y=%.1f..%.1f span=%.1f pp=%d 满量程=%.0f"
          % (y_wave[0], y_wave[1], span_wave, want_pp, full_span))

    # 真板 STAT 里的 v2 字段（222209 只到 blk=，没有 rv/plseq/featver）
    pump(app, lambda: "blk=" in win.lbl_stat.text(), timeout=5.0)
    wave_stat = ss.parse_stat(wave_stat_lines[-1])
    check("真板 STAT（222209）：duty/gap/alm/almn/pst/cnt64h/cnt64l/blk 都对",
          (wave_stat["duty"], wave_stat["gap"], wave_stat["alm"],
           wave_stat["almn"], wave_stat["pst"], wave_stat["cnt64h"],
           wave_stat["cnt64l"], wave_stat["blk"]) == (72, 2, 1, 45079, 20, 1, 49222, 0),
          "alm=%s almn=%s pst=%s cnt64l=%s blk=%s"
          % (wave_stat["alm"], wave_stat["almn"], wave_stat["pst"],
             wave_stat["cnt64l"], wave_stat["blk"]))
    check("真板 STAT（222209）：界面显示 blk/alm+almn/pst，缺的 rv/plseq/featver 显示 '—'",
          "blk=0" in win.lbl_stat.text() and "alm=1/45079" in win.lbl_stat.text()
          and "pst=20" in win.lbl_stat.text() and "rv=—" in win.lbl_stat.text()
          and "plseq=—" in win.lbl_stat.text(),
          win.lbl_stat.text())

    # ======================================================================
    # Y 轴自适应：两组幅度差 10 倍的帧，量程必须跟着变（老 bug 回归）
    # ======================================================================
    pp_small, pp_big = 300, 3000
    small_frame = frame_from_values(ss, ramp(2048, 150), seq=9400)
    big_frame = frame_from_values(ss, ramp(2048, 1500), seq=9401)
    win.btn_yfit.click()
    for _ in range(ss.Y_CONTRACT_FRAMES + 10):
        win._update_frame(small_frame)
    settle(app, 0.05)
    y_small = win.plot.viewRange()[1]
    span_small = y_small[1] - y_small[0]
    check("10x 幅度：小幅度帧（pp=%d）把 Y 量程收到 pp 附近" % pp_small,
          y_small[0] <= 1898 and y_small[1] >= 2198
          and 1.10 * pp_small < span_small < 1.30 * pp_small,
          "Y=%.1f..%.1f span=%.1f" % (y_small[0], y_small[1], span_small))
    win._update_frame(big_frame)
    settle(app, 0.05)
    y_big = win.plot.viewRange()[1]
    span_big = y_big[1] - y_big[0]
    check("10x 幅度：大幅度帧（pp=%d）一次就展开（立刻，不等收缩窗口）" % pp_big,
          y_big[0] <= 548 and y_big[1] >= 3548
          and 1.10 * pp_big < span_big < 1.30 * pp_big
          and span_big > 8.0 * span_small,
          "Y=%.1f..%.1f span=%.1f（小帧 span=%.1f）"
          % (y_big[0], y_big[1], span_big, span_small))
    for _ in range(ss.Y_CONTRACT_FRAMES + 10):
        win._update_frame(small_frame)
    settle(app, 0.05)
    y_back = win.plot.viewRange()[1]
    span_back = y_back[1] - y_back[0]
    check("10x 幅度：回到小幅度帧 %d 帧后 Y 又收回小量程（量程真的跟着数据走）"
          % (ss.Y_CONTRACT_FRAMES + 10),
          abs(span_back - span_small) < 5.0
          and y_back[0] <= 1898 and y_back[1] >= 2198,
          "Y=%.1f..%.1f span=%.1f（应回到 %.1f）"
          % (y_back[0], y_back[1], span_back, span_small))

    # 收尾：模型里最后一帧就是真波形（235014 在它之前喂，只多出几个 CSV 文本帧），
    # 所以这里自然回到真波形；再让板子"再报一遍" 235014 的那两条 STAT（真机 STAT
    # 本来就是轮询的），证据图上就能同时有：
    #   真波形（seq=#11）+ 完整 v2 状态栏（rv=0x53434f50 / plseq=570(+204) / featver）。
    # 注：夹具里没有一份抓包同时具备"模拟波形"和"软核 rv"（222209 在软核桥之前），
    # 所以这张证据图是两份真板抓包的组合，报告里写明了来源。
    win._update_frame(model.frame)
    win.btn_yfit.click()
    for line in rv_stat_lines[-2:]:
        model.feed(("%s\n" % line).encode("ascii"))
    pump(app, lambda: "featver=0x46540001" in win.lbl_stat.text(), timeout=5.0)
    settle(app, 0.15)
    xs_end, ys_end = win.curve.getData()
    ys_end = [] if ys_end is None else list(ys_end)
    check("最终画面：真波形（seq=#11）与完整 v2 状态栏（rv/plseq/featver）同屏",
          ys_end == want_vals
          and ("seq=#%d" % want_wave["seq"]) in win.wave_title
          and "rv=0x53434f50" in win.lbl_stat.text()
          and "plseq=570(+204)" in win.lbl_stat.text()
          and "featver=0x46540001" in win.lbl_stat.text(),
          "title=%s | label=%s" % (win.wave_title, win.lbl_stat.text()))
    check("v2 场景跑完窗口还在、还能抓图（没被 STAT/波形改动搞崩）",
          win.isVisible() and grab_png(QtCore, QtGui, win)[0].width() > 400,
          "窗口 %dx%d 状态栏: %s" % (win.width(), win.height(),
                                     win.lbl_status.text()))
    pix_end, _data_end, hash_end = grab_png(QtCore, QtGui, win)
    ok_end = bool(pix_end.save(png_path))
    if ctx.get("fixed_png"):
        ensure_dir(os.path.dirname(ctx["fixed_png"]))
        pix_end.save(ctx["fixed_png"])
    end_size = os.path.getsize(png_path) if os.path.exists(png_path) else 0
    check("最终证据图覆盖落盘（v2 真波形 + 固件状态栏，> 20 KB）",
          ok_end and end_size > 20 * 1024,
          "%s %d B %dx%d（sha256 %s）"
          % (png_path, end_size, pix_end.width(), pix_end.height(),
             hash_end[:12]))
    ctx["end_img"] = {"bytes": end_size, "wh": (pix_end.width(), pix_end.height()),
                      "hash": hash_end}

    # ---- 关窗：定时器和数据源要收干净 ---------------------------------------
    win.close()
    settle(app, 0.2)
    check("关窗触发 closeEvent（定时器已停、数据源已关）",
          not win.timer.isActive() and not source.is_open(),
          "timer.isActive()=%s source.is_open()=%s"
          % (win.timer.isActive(), source.is_open()))

    end_img = ctx.get("end_img") or {}
    ctx["final"] = {"frames_ok": model.frames_ok, "bad_crc": model.bad_crc,
                    "bad_frames": model.bad_frames, "ns": model.ns, "fs": model.fs,
                    "png": png_path,
                    "png_bytes": end_img.get("bytes", size),
                    "png_wh": end_img.get("wh", (img.width(), img.height())),
                    "hash0": hash0, "hash1": hash1, "hash2": hash2,
                    "plseq": model.plseq, "rv": model.stat.get("rv")}


# ---- 装配（替换三个接缝，然后照常调 run_gui） ----------------------------------

def run_mailbox_scenario(app, ctx):
    """第二次 run_gui：--transport mailbox + 假 link，证明 GUI 旋钮真的入队。

    不碰硬件：link 是 FakeMailboxLink（没有 xsdb、没有串口）；地址也不是
    --mb-* 给的，而是从 FixtureSource 回放的**真板 banner** 里自动抓的 ——
    和现场"先开 GUI、后复位板子"的路径一致。
    """
    QtCore, QtGui, QtWidgets = ctx["QtCore"], ctx["QtGui"], ctx["QtWidgets"]
    source = ctx["mailbox_source"]
    fake_links = ctx["fake_links"]
    timeout = ctx["timeout"]
    ss = ctx["ss"]

    source.resume()
    settle(app, 0.35)
    main_win = ctx.get("main_win")
    wins = [w for w in app.topLevelWidgets()
            if isinstance(w, QtWidgets.QMainWindow) and w is not main_win]
    if not check("mailbox 场景：第二次 run_gui 建出了新窗口", bool(wins),
                 "新增 QMainWindow=%d" % len(wins)):
        return
    win = wins[-1]
    transport = win.transport

    check("mailbox 场景：窗口用的是 MailboxTransport（不是 dry/serial）",
          isinstance(transport, ss.MailboxTransport),
          type(transport).__name__)

    # 地址来自串口流里的 banner：命令行没给 --mb-*
    got_addr = pump(app, lambda: "line=0x3308" in win.lbl_status.text(),
                    timeout=timeout)
    check("mailbox 场景：状态栏带 transport 名 + 自动抓到的地址",
          got_addr and "mailbox(COM13 line=0x3308)" in win.lbl_status.text(),
          win.lbl_status.text()[:120])
    log0 = win.log.toPlainText()
    check("mailbox 场景：启动时地址还没到，日志如实写 no addresses yet",
          "mailbox(no addresses yet)" in log0,
          " | ".join(ln for ln in log0.splitlines() if "mailbox" in ln)[:120])

    # GUI 旋钮 -> 有界队列 -> 后台 worker -> link.send()
    win.spins["NS"].setValue(512)
    win.on_param("NS")
    got_send = pump(app, lambda: any(l.snapshot() for l in fake_links),
                    timeout=timeout)
    sent = fake_links[0].snapshot() if fake_links else []
    check("mailbox 场景：旋钮命令经 worker 到达 link（NS 512，顺序不乱）",
          got_send and sent == ["NS 512"], "sent=%r" % (sent,))
    check("mailbox 场景：日志写 queued（入队 != 板子已收到）",
          "[tx] NS 512 (queued)" in win.log.toPlainText(),
          " | ".join(ln for ln in win.log.toPlainText().splitlines()
                     if "[tx]" in ln)[:120])
    got_reply = pump(app, lambda: "# OK NS 512" in win.log.toPlainText(),
                     timeout=timeout)
    check("mailbox 场景：link 的回包进入 GUI 日志（事件通道通了）", got_reply,
          " | ".join(ln for ln in win.log.toPlainText().splitlines()
                     if "[mb]" in ln)[:120])

    # 关窗：worker 停、link 只 close 一次
    win.close()
    settle(app, 0.2)
    thread = transport._thread
    stopped = thread is None or not thread.is_alive()
    transport.close()                 # 再关一次：必须无害、且不会第二次 close link
    check("mailbox 场景：关窗停 worker，link 只 close 一次（可重入）",
          stopped and fake_links and fake_links[0].closed == 1,
          "alive=%s links=%d closed=%s"
          % (not stopped, len(fake_links),
             fake_links[0].closed if fake_links else "-"))
    check("mailbox 场景：关闭后 send 返回 False（不往死队列塞）",
          transport.send("STOP") is False, "")


def install_hooks(scope_serial, source, mailbox_source, models, replies, fake_links):
    real_model = scope_serial.ScopeModel
    real_transport = scope_serial.make_transport

    class RecordingModel(real_model):
        """只是记下实例和回复行，行为 100% 继承产品代码。

        为什么要截 `_on_reply`：界面的 `on_tick` 把 `model.replies` 消费掉就清空，
        事后再读什么都看不到；这里留一份只读副本，好让下面的 [info] 打印
        "抓包里的 STAT 说了什么" 与 "界面显示什么" 的对照。
        """

        def __init__(self, *a, **k):
            real_model.__init__(self, *a, **k)
            models.append(self)

        def _on_reply(self, ev):
            raw = ev.get("raw") or ""
            if raw:
                replies.append(raw)
            real_model._on_reply(self, ev)

    def make_transport(args, src):
        if args.transport == "mailbox":
            def make_link(*a, **k):
                link = FakeMailboxLink(*a, **k)
                fake_links.append(link)
                return link
            # 真的 MailboxTransport（线程/队列/地址逻辑全是产品代码），只有
            # link 被换成假的。不给 --mb-*，让地址走 banner 自动发现。
            return scope_serial.MailboxTransport(
                port=args.port,
                mb_line=args.mb_line, mb_len=args.mb_len, mb_req=args.mb_req,
                capture_path=args.mb_from_capture,
                link_factory=make_link,
            )
        return real_transport(args, src)

    scope_serial.ScopeModel = RecordingModel
    scope_serial.make_source = lambda args: (mailbox_source
                                             if args.transport == "mailbox" else source)
    scope_serial.make_transport = make_transport
    # 还回**真**类：断言里造的"反例模型"不该被 RecordingModel 记进 replies/models，
    # 否则后面 last_stat_kv() 会读到测试自己灌的那条 STAT。
    return real_model


def ensure_dir(path):
    if path and not os.path.isdir(path):
        try:
            os.makedirs(path, exist_ok=True)
        except OSError:
            pass


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="gui_smoke.py",
        description="offscreen 下构造 scope_serial.run_gui() 的真实 pyqtgraph 界面并抓图。")
    p.add_argument("--png", default=DEFAULT_PNG, help="截图输出路径（默认 %s）" % DEFAULT_PNG)
    p.add_argument("--fixed-png", default=FIXED_PNG,
                   help="修复后证据图的另存路径（默认 %s）" % FIXED_PNG)
    p.add_argument("--timeout", type=float, default=15.0, help="单次等待帧的上限秒数")
    return p.parse_args(argv)


def main(argv=None):
    force_utf8_stdio()
    args = parse_args(argv)

    # ---- 缺 Qt 的机器：大声 SKIP，返回 0（不伪装成 PASS） -------------------
    try:
        import pyqtgraph as pg
        from pyqtgraph.Qt import QtCore, QtGui, QtWidgets
    except Exception as exc:
        print("!" * 78)
        print("SKIP: Qt/pyqtgraph not available")
        print("  import 失败：%s" % exc)
        print("  这不是 PASS —— 本机没有 Qt，界面完全没有被验证过。")
        print("!" * 78)
        return 0

    try:
        import scope_serial as ss
    except Exception as exc:
        print("FAIL: scope_serial.py 无法导入 —— 这不是『缺 Qt 的 SKIP』，"
              "是产品代码/环境坏了：%s" % exc)
        return 1

    for path in (FIXTURE_MAIN, FIXTURE_APPEND, FIXTURE_WAVE, FIXTURE_RV):
        if not os.path.exists(path):
            print("FAIL: 缺抓包 %s（diag/fixtures 应随仓库一起提交）" % path)
            return 1

    print("== gui_smoke: offscreen Qt %s / pyqtgraph %s / %s =="
          % (QtCore.qVersion(), pg.__version__, pg.Qt.QT_LIB))
    print("[info] png -> %s" % os.path.abspath(args.png))
    print("[info] 修复证据图 -> %s" % os.path.abspath(args.fixed_png))

    source = FixtureSource([FIXTURE_MAIN])
    mailbox_source = FixtureSource([FIXTURE_MAIN])   # 第二次 run_gui 用，单独一份
    models = []
    replies = []
    fake_links = []
    real_model = install_hooks(ss, source, mailbox_source, models, replies, fake_links)

    # 第一遍：用"接真板"那套参数起界面（默认 --ns 256 / --level 2048 / --fs 115740），
    # 只有数据源和命令通道被换掉：source -> 抓包回放，transport 仍是 dry-run。
    # 第二遍：--transport mailbox + 假 link，走真的 MailboxTransport（线程/队列/
    # banner 自动发现地址），只把 xsdb 那一半换成记录用的假 link。
    # --out-dir 指向临时目录：导出按钮会把 CSV 写到这里，别往 CWD（可能是 C:\）
    # 或仓库里丢文件。
    tmpdir = tempfile.mkdtemp(prefix="gui_smoke_")
    run_args = ss.parse_args(["--port", "COM13", "--out-dir", tmpdir])
    mailbox_args = ss.parse_args(["--port", "COM13", "--transport", "mailbox",
                                  "--out-dir", tmpdir])
    print("[info] run_gui(args): --port COM13 --out-dir %s"
          "（source 被换成抓包回放，transport=dry-run）" % tmpdir)
    print("[info] run_gui(args): --port COM13 --transport mailbox"
          "（source 被换成抓包回放，link 换成 FakeMailboxLink，不碰 xsdb/串口）")

    ctx = {"QtCore": QtCore, "QtGui": QtGui, "QtWidgets": QtWidgets,
           "source": source, "mailbox_source": mailbox_source,
           "models": models, "replies": replies, "ss": ss,
           "fake_links": fake_links, "main_win": None,
           "ModelCls": real_model,
           "png": os.path.abspath(args.png),
           "fixed_png": os.path.abspath(args.fixed_png),
           "timeout": args.timeout, "final": None, "fixed": None}

    class SmokeApp(QtWidgets.QApplication):
        """把 exec_ 换成"跑断言再返回 0"，这样 run_gui() 不会真的进事件循环。

        scenario 在两次 run_gui 之间切换：第一遍是完整的 dry-run 场景，第二遍
        是 mailbox 场景。用同一个 QApplication 是因为 Qt 不允许一个进程里建
        两个；两次 run_gui 各自新建自己的 ScopeWindow。
        """

        scenario = "main"
        scenario_error = None

        def exec_(self):
            self.scenario_error = None
            try:
                if self.scenario == "mailbox":
                    run_mailbox_scenario(self, ctx)
                else:
                    run_scenario(self, ctx)
            except Exception:
                self.scenario_error = traceback.format_exc()
                check("断言脚本本身没有抛异常", False, "见下面的 traceback")
            return 0

        exec = exec_

    app = SmokeApp(sys.argv[:1])
    rc = ss.run_gui(run_args)
    if app.scenario_error:
        print("\n---- traceback (main) ----\n%s" % app.scenario_error)
    else:
        app.scenario = "mailbox"
        rc2 = ss.run_gui(mailbox_args)
        if app.scenario_error:
            print("\n---- traceback (mailbox) ----\n%s" % app.scenario_error)
        if rc2 != 0:
            print("== gui_smoke: FAIL (mailbox run_gui 返回 %d) ==" % rc2)
            rc = rc2

    # ---- 汇总 --------------------------------------------------------------
    final = ctx.get("final") or {}
    failed = [name for name, ok in _CHECKS if not ok]
    print("")
    if _CHECKS:
        print("[stats] 帧=%s bad_crc=%s bad_frames=%s ns=%s fs=%s 检查=%d 项"
              % (final.get("frames_ok", "-"), final.get("bad_crc", "-"),
                 final.get("bad_frames", "-"), final.get("ns", "-"),
                 final.get("fs", "-"), len(_CHECKS)))
    if final.get("png"):
        print("[stats] PNG=%s  %d B  %dx%d px"
              % (final["png"], final["png_bytes"], final["png_wh"][0], final["png_wh"][1]))
        print("[stats] grab() sha256 变化: %s -> %s -> %s"
              % (final["hash0"][:12], final["hash1"][:12], final["hash2"][:12]))
    fixed = ctx.get("fixed") or {}
    if fixed.get("path"):
        print("[stats] 修复证据图=%s  %d B  %dx%d px"
              % (fixed["path"], fixed["bytes"], fixed["wh"][0], fixed["wh"][1]))
    print("[stats] 导出/中间产物目录: %s" % tmpdir)
    if rc != 0:
        print("== gui_smoke: FAIL (run_gui 返回 %d) ==" % rc)
        return 1
    if not _CHECKS:
        print("== gui_smoke: FAIL (0 checks ran -- 界面根本没走到断言) ==")
        return 1
    if failed:
        print("== gui_smoke: FAIL (%d/%d 项失败: %s) =="
              % (len(failed), len(_CHECKS), ", ".join(failed)))
        return 1
    print("== gui_smoke: PASS (%d checks) ==" % len(_CHECKS))
    return 0


if __name__ == "__main__":
    sys.exit(main())
