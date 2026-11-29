#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# diag/test_raw_replay.py -- 自检：raw 原始抓包传输 + 依赖它的上板判据（合成抓包，端到端）
"""`accept.py --transport raw` 的离线自检：造一份**合成**抓包，把传输和判据真跑一遍。

为什么需要这个文件：`RawCaptureTransport`（accept.py 里的第五种传输）吃的是
`tools/capture.py` 抓下来的真实串口字节流——文本行与 FMT-1 二进制帧混在一起：

    cap_<stamp>.bin  = 串口上收到的原始字节
    cap_<stamp>.txt  = 首行 `# SCAP bytes= secs= tbin= cmds= com=`，后面是同一串字节按
                       UTF-8 / errors="replace" 解出来的文本（fail 字节变成 U+FFFD）

这里没有板子、不碰串口：脚本在临时目录里合成一对 .bin/.txt，帧的 CRC 直接调用
`accept.crc16_ccitt()` 现算，所以帧是**真的**合法帧；然后依次断言：

  * 传输层：`send()` 的段匹配 / 大小写与空白归一化 / 没有的段抛 `SkipCheck`；
  * 帧读取：`read_frames(16)` 与后续 `read_frames(4)` 的帧数、CRC、ns、seq 互异；
  * 吞吐：`link_stats()` = 首 SOF→最后一帧结束 字节数 / 1024 / (secs - tbin)，误差 ≤ 1e-6；
  * 判据：#0 `c00_plchk`、#3 `c03_stat_fshw`、#7 `c07_throughput`、#8 `c08_prod1_crc`、
    #10 `c10_pre4` 在 raw 传输上全部 PASS；
  * 反例（证明自检不空洞）：STAT 的 fshw 偏 9.6% ⇒ #3 FAIL；故意改坏一帧的 CRC ⇒ #8 FAIL。

时序约定（很重要，因为 read_frames 是**整份抓包**上的一个全局游标）：
  * 抓包里先 `[PRE 4]` 出 4 帧，再 `[PROD 1]` 出 40 帧（seq 连续）；
  * #8 先发 `FMT 1 / ENV 0 / NS 1024 / PROD 1` 再读 16 帧，于是它前 4 帧拿到的是 PRE 的帧
    ——任务说明允许；只要 16 帧都 CRC ok 且 ns=1024 即可 PASS；
  * 每个判据都用**新建**的 transport 跑，保证"先消费 0 帧"，#8/#10 不会互相抢游标。

退出码：0 = 全部检查通过；1 = 有检查失败（或脚本自身异常）。
只依赖标准库；只读导入 accept.py，不写仓库里的任何其它文件（连 .pyc 都不掉）。

用法（Windows，没有 `python` 在 PATH 上，用绝对路径的解释器）：
  C:\\Users\\14000\\.dsh\\dsh-runtimes\\dsh-primary-runtime\\dependencies\\python\\python.exe \\
      -B diag\\test_raw_replay.py
"""

from __future__ import annotations

import io
import os
import shutil
import struct
import sys
import tempfile
import traceback

# 只读导入 accept：本任务只允许新增 diag/test_raw_replay.py 这一个文件，
# 所以先把字节码缓存关掉，避免 import 时往 diag/__pycache__ 里掉 accept 的 .pyc。
sys.dont_write_bytecode = True

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import accept  # noqa: E402  （同目录；只借用帧编解码/判据，本身无硬件副作用）

# ---------------------------------------------------------------------------
# 0. 合成抓包的参数（数值来自任务给定；NS 等取自 accept.py 的常量，不另造）
# ---------------------------------------------------------------------------

SECS = 12.000                 # # SCAP secs=：主机墙钟总时长
TBIN = 0.500                  # # SCAP tbin=：第一帧二进制出现时刻
COM = "COM13"
NS = accept.FULL_NS           # 1024（SPEC §3）
FCLK = 36_363_636             # STAT 里的 fclk（任务给定）
FSHW = 116_550                # fclk/312 ≈ 116550.12，偏差 0.0001% ⇒ #3 PASS
FS = 116_550                  # STAT 里的理论 fs= fclk/(312×rate)，rate=1
FSHW_BAD = 105_350            # 反例：比 fclk/312 低 9.61% ⇒ #3 必须 FAIL

PRE_SEQ0 = 100                # [PRE 4] 的 4 帧：seq 100..103（互异）
PRE_COUNT = 4
PROD_SEQ0 = 200               # [PROD 1] 的帧：seq 200..239（连续）
PROD_COUNT = 40               # 任务要求 ≥16；多给一些，让 #7 的 KB/s 超过 6.5 下限

CMDS = "VER|PLCHK|STAT|CAP|FMT 1|ENV 0|NS 1024|PRE 4|STOP|PROD 1"

PLCHK_LINE = ("# PLCHK id=0x53434f50 ver=0x00010001 ok=1 "
              "cnt=21497 st=0x00000007 lvl=1024")

# 段名集合（含 __banner__）：顺带证明二进制段里没有意外拼出段标记
EXPECTED_SECTIONS = {
    "__banner__", "VER", "PLCHK", "PLCLK", "STAT", "CAP",
    "FMT 1", "ENV 0", "NS 1024", "PRE 4", "STOP", "PROD 1",
}


def stat_line(fshw):
    """STAT 回复行；按任务要求**不带** fsbad 字段。"""
    return ("# STAT fclk=%d fshw=%d fs=%d rate=1 ns=1024 ch=0 trg=0 lvl=2048 "
            "cnt=0 ovf=0 run=1 env=0 fmt=1 dbg=0x00000004/256" % (FCLK, fshw, FS))


# ---------------------------------------------------------------------------
# 1. 合成抓包：帧编码严格照 accept.parse_frame 的布局
#    SOF(2) | ver(1)=0x01 | seq(4,LE) | ns(2,LE) | ch(1) | flags(1) | payload(ns*2,LE)
#    | crc16(2,LE)，CRC 覆盖 ver..payload 末尾（和 accept.crc16_ccitt 同一实现）
# ---------------------------------------------------------------------------

def _values(ns):
    """锯齿采样值：低字节总是 4 的倍数（不会出现 0x5B '['），高字节 ≤0x0F。

    这样二进制段既不会拼出 `[名字]\\r\\n` 段标记，也不会在行首出现 '#'（0x23 不是 4 的倍数），
    保证 `_text()`/`send()` 不会被帧内容误触发。
    """
    return [(i * 4) & 0x0FFF for i in range(ns)]


def make_frame(seq, ns=NS, ch=0, flags=0):
    values = _values(ns)
    payload = b"".join(struct.pack("<H", v) for v in values)
    body = (bytes([accept.FRAME_VER])
            + struct.pack("<IHB", seq, ns, ch)
            + bytes([flags])
            + payload)
    return accept.SOF + body + struct.pack("<H", accept.crc16_ccitt(body))


def _sec(name, body=b""):
    """固件回显：`[命令]` + CRLF，然后才是该命令的输出（这里就是 RawCaptureTransport 的段界）。"""
    return ("[%s]\r\n" % name).encode("ascii") + body


def write_capture(root, stem, raw, secs=SECS, tbin=TBIN, bytes_field=None):
    """写一对 tools/capture.py 形状的抓包文件（.bin 原始字节 + .txt 首行元数据/解码文本）。"""
    bin_path = os.path.join(root, stem + ".bin")
    txt_path = os.path.join(root, stem + ".txt")
    with open(bin_path, "wb") as f:
        f.write(raw)
    header = "# SCAP bytes=%d secs=%.3f tbin=%.3f cmds=%s com=%s" % (
        len(raw) if bytes_field is None else bytes_field, secs, tbin, CMDS, COM)
    with open(txt_path, "w", encoding="utf-8", errors="replace", newline="\n") as f:
        f.write(header + "\n")
        f.write(raw.decode("utf-8", errors="replace"))
    return bin_path, txt_path


def build_capture(root, stem="cap_synthetic", stat_fshw=FSHW, corrupt=None):
    """造一份完整抓包，返回 (.bin 路径, .txt 路径)。

    corrupt=(帧下标, "crc"|"ver") 用来注入反例：
      * "crc"：只翻 CRC 低字节 —— 帧结构仍合法，parse_frame 能解析，但 crc_ok=False；
      * "ver"：翻 ver 字节 —— parse_frame 直接 FrameError，scan_frames 会跳过整帧。
    """
    frames = [make_frame(PRE_SEQ0 + i) for i in range(PRE_COUNT)]
    frames += [make_frame(PROD_SEQ0 + i) for i in range(PROD_COUNT)]
    if corrupt is not None:
        idx, kind = corrupt
        bad = bytearray(frames[idx])
        if kind == "crc":
            bad[-2] ^= 0xFF
        elif kind == "ver":
            bad[2] ^= 0x01
        else:
            raise ValueError("未知的 corruption 类型：%r" % (kind,))
        frames[idx] = bytes(bad)

    cap_csv = ",".join(str(v) for v in _values(NS))
    raw = bytearray()
    raw += b"# BOOT scope_v1 (synthetic capture built by diag/test_raw_replay.py)\r\n"
    raw += b"# NOTE synthetic bytes, not board evidence\r\n"
    raw += _sec("VER", b"# VER fw=v1.0 bit=synthetic xdc=synthetic\r\n")
    raw += _sec("PLCHK", PLCHK_LINE.encode("ascii") + b"\r\n")
    raw += _sec("PLCLK", b"# PLCLK clk=1 act=1 div0=1 div1=3 sel=0 lvl=1024 rst=0\r\n")
    raw += _sec("STAT", stat_line(stat_fshw).encode("ascii") + b"\r\n")
    raw += _sec("CAP", ("CAP 0 %d %s\r\n" % (NS, cap_csv)).encode("ascii"))
    raw += _sec("FMT 1", b"# OK fmt=1\r\n")
    raw += _sec("ENV 0", b"# OK env=0\r\n")
    raw += _sec("NS 1024", b"# OK ns=1024\r\n")
    raw += _sec("PRE 4", b"".join(frames[:PRE_COUNT]))
    raw += _sec("STOP", b"# OK stop\r\n")
    raw += _sec("PROD 1", b"".join(frames[PRE_COUNT:]))
    return write_capture(root, stem, bytes(raw))


def expected_link(bin_path):
    """#7 的期望值：首 SOF 到最后一帧结束 的字节数 ÷ 1024 ÷ (secs - tbin)；从**落盘文件**量，不抄内存值。"""
    with open(bin_path, "rb") as f:
        raw = f.read()
    first = raw.find(accept.SOF)
    if first < 0:
        raise AssertionError(".bin 里找不到 SOF")
    nbytes = len(raw) - first
    return nbytes, nbytes / 1024.0 / (SECS - TBIN)


# ---------------------------------------------------------------------------
# 2. 检查器：逐条打印，最后一行汇总；任一条失败 ⇒ 退出码 1
# ---------------------------------------------------------------------------

class Checker:
    def __init__(self):
        self.names = []
        self.failed = []

    def check(self, name, condition, detail=""):
        self.names.append(name)
        if condition:
            print("  [ok]   %-32s %s" % (name, detail))
        else:
            self.failed.append(name)
            print("  [FAIL] %-32s %s" % (name, detail))
        return bool(condition)

    def finish(self):
        total = len(self.names)
        print("")
        if self.failed:
            print("== test_raw_replay: FAIL (%d/%d checks, failed: %s) =="
                  % (len(self.failed), total, ", ".join(self.failed)))
            return 1
        print("== test_raw_replay: PASS (%d checks) ==" % total)
        return 0


def _utf8_stdio():
    """Windows 控制台默认不是 UTF-8：先 reconfigure；不行再用 TextIOWrapper 包一层。"""
    global _ORIG_STDOUT
    _ORIG_STDOUT = sys.stdout
    try:
        _ORIG_STDOUT.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        try:
            sys.stdout = io.TextIOWrapper(_ORIG_STDOUT.buffer, encoding="utf-8",
                                          errors="replace")
        except Exception:
            sys.stdout = _ORIG_STDOUT
    try:
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass


_ORIG_STDOUT = None


# ---------------------------------------------------------------------------
# 3. 正检：传输层 + 判据（每项判据都用全新 transport，先消费 0 帧）
# ---------------------------------------------------------------------------

def run_criterion(ck, name, fn, txt_path):
    t = accept.RawCaptureTransport(txt_path)
    try:
        ok, detail = fn(t, {})
    except Exception as exc:
        ok, detail = False, "判据抛异常：%r" % (exc,)
    # 注意：判据函数返回的是 (ok, detail) 二元组；accept.Result 数据类的字段是 .status
    ck.check(name, ok is True, detail)


def run_checks(ck, tmp):
    bin_path, txt_path = build_capture(tmp)

    # ---- 3.1 抓包文件形状 / 首行元数据 / 段解析 ---------------------------
    size = os.path.getsize(bin_path)
    with open(txt_path, "r", encoding="utf-8", errors="replace") as f:
        first = f.readline().rstrip("\r\n")
    ck.check("capture_header_bytes",
             first.startswith("# SCAP bytes=%d secs=12.000 tbin=0.500 " % size),
             first[:100])
    ck.check("capture_two_files",
             os.path.exists(bin_path) and os.path.exists(txt_path),
             "bin=%d B, txt=%d B" % (size, os.path.getsize(txt_path)))

    t = accept.RawCaptureTransport(txt_path)   # 注意：按任务要求传 .txt 路径
    ck.check("meta_secs_tbin",
             t.meta.get("secs") == "12.000" and t.meta.get("tbin") == "0.500"
             and t.meta.get("bytes") == str(size),
             "meta bytes=%s secs=%s tbin=%s"
             % (t.meta.get("bytes"), t.meta.get("secs"), t.meta.get("tbin")))
    ck.check("sections_complete",
             set(t.sections) == EXPECTED_SECTIONS,
             "差异：%s" % sorted(set(t.sections) ^ EXPECTED_SECTIONS))

    # ---- 3.2 send()：正常回包、缺失段抛 SkipCheck、大小写/空白归一化 ------
    pl = t.send("PLCHK")
    ck.check("send_plchk", pl == PLCHK_LINE, pl)
    st = t.send("STAT")
    ck.check("send_stat", st == stat_line(FSHW), st)
    try:
        t.send("NOSUCHCMD")
        skipped, why = False, "没有抛异常"
    except accept.SkipCheck as exc:
        skipped, why = True, str(exc)
    except Exception as exc:
        skipped, why = False, "抛了别的异常：%r" % (exc,)
    ck.check("send_nosuchcmd_skipcheck", skipped, why)

    tn = accept.RawCaptureTransport(txt_path)   # 归一化检查要重新开一份（游标是状态的）
    try:
        a = tn.send("  plchk  ")
        b = tn.send("fmt   1")
        norm_ok = (a == PLCHK_LINE and b == "# OK fmt=1")
        norm_detail = "send('  plchk  ')=%r；send('fmt   1')=%r" % (a[:30], b)
    except Exception as exc:
        norm_ok, norm_detail = False, "抛异常：%r" % (exc,)
    ck.check("send_case_space_normalised", norm_ok, norm_detail)

    # ---- 3.3 read_frames()：全局游标、帧数/CRC/ns/seq -------------------
    frames16 = t.read_frames(16)
    seqs16 = [f.seq for f in frames16]
    ck.check("read16_count", len(frames16) == 16, "len=%d seq=%s..%s"
             % (len(frames16), seqs16[0] if seqs16 else "?", seqs16[-1] if seqs16 else "?"))
    ck.check("read16_crc_ok",
             len(frames16) == 16 and all(f.crc_ok for f in frames16),
             "bad=%d" % sum(1 for f in frames16 if not f.crc_ok))
    ck.check("read16_ns_full",
             len(frames16) == 16
             and all(f.ns == NS and len(f.payload) == 2 * NS for f in frames16),
             "ns=%s" % sorted({f.ns for f in frames16}))

    frames4 = t.read_frames(4)
    seqs4 = [f.seq for f in frames4]
    ck.check("read4_count", len(frames4) == 4, "len=%d" % len(frames4))
    ck.check("read4_distinct_seq",
             len(seqs4) == 4 and len(set(seqs4)) == 4, "seq=%s" % seqs4)
    ck.check("read4_crc_ok",
             len(frames4) == 4 and all(f.crc_ok for f in frames4), "seq=%s" % seqs4)

    # ---- 3.4 link_stats()：#7 的输入，必须等于 字节/1024/(secs-tbin) ------
    kbps = t.link_stats()
    nbytes, exp = expected_link(bin_path)
    ck.check("link_stats_float", isinstance(kbps, float), "%r" % (kbps,))
    ck.check("link_stats_value",
             isinstance(kbps, float) and abs(kbps - exp) <= 1e-6,
             "link_stats=%.6f KB/s，期望 %.6f KB/s（%d B / 1024 / %.3f s）"
             % (kbps if isinstance(kbps, float) else float("nan"),
                exp, nbytes, SECS - TBIN))

    # ---- 3.5 判据本体：全部走 raw 传输，全部要 PASS ----------------------
    run_criterion(ck, "c00_plchk_pass", accept.c00_plchk, txt_path)
    run_criterion(ck, "c03_stat_fshw_pass", accept.c03_stat_fshw, txt_path)
    run_criterion(ck, "c10_pre4_pass", accept.c10_pre4, txt_path)
    run_criterion(ck, "c07_throughput_pass", accept.c07_throughput, txt_path)
    # #8 自己会发 FMT 1 / ENV 0 / NS 1024 / PROD 1 再读 16 帧；这里新建 transport、先消费 0 帧，
    # 所以它前 4 帧拿到的是抓包里 PRE 的帧（允许），后 12 帧是 PROD 的帧。
    run_criterion(ck, "c08_prod1_crc_pass", accept.c08_prod1_crc, txt_path)

    # Result 数据类字段名是 .status（不是 .ok）；用 run_one 走一次真实分派确认接线没被 SKIP。
    tr = accept.RawCaptureTransport(txt_path)
    res = accept.run_one(accept.INLINE_BY_ID[8], tr, {"pl_ready": True})
    ck.check("run_one_result_status", res.status == accept.PASS,
             "Result.status=%s（Result 字段是 status；criterion 函数本身返回 (ok, detail)）"
             % res.status)

    # ---- 3.6 反例：fshw 偏 9.6% ⇒ #3 FAIL -------------------------------
    _b1, txt_bad_fshw = build_capture(tmp, "cap_bad_fshw", stat_fshw=FSHW_BAD)
    tb1 = accept.RawCaptureTransport(txt_bad_fshw)
    try:
        ok_b1, det_b1 = accept.c03_stat_fshw(tb1, {})
    except Exception as exc:
        ok_b1, det_b1 = None, "c03 抛异常：%r" % (exc,)
    ck.check("neg_c03_bad_fshw_fails", ok_b1 is False, det_b1)

    # ---- 3.7 反例：故意改坏一帧的 CRC ⇒ #8 FAIL 且不崩 -------------------
    _b2, txt_bad_crc = build_capture(tmp, "cap_bad_crc", corrupt=(0, "crc"))
    tb2 = accept.RawCaptureTransport(txt_bad_crc)
    one = tb2.read_frames(1)
    ck.check("neg_corrupt_frame_parseable",
             len(one) == 1 and one[0].crc_ok is False,
             "首帧 seq=%s crc_ok=%s（结构仍可解析，只是 CRC 坏）"
             % (one[0].seq if one else "?", one[0].crc_ok if one else "?"))

    tb3 = accept.RawCaptureTransport(txt_bad_crc)
    try:
        ok_b2, det_b2 = accept.c08_prod1_crc(tb3, {})
        crashed = False
    except Exception as exc:
        ok_b2, det_b2, crashed = None, "c08 抛异常：%r" % (exc,), True
    ck.check("neg_c08_bad_crc_fails", (not crashed) and ok_b2 is False, det_b2)

    # ---- 3.8 行为观察（只报告，不参与 PASS/FAIL）------------------------
    behaviour_guards(ck, tmp, bin_path, txt_path, kbps)


# ---------------------------------------------------------------------------
# 4. 行为观察：这些地方 accept.py 的 raw 传输与它自己的 docstring 说法有出入
#    （不修 accept.py，只把实测现象打印出来，供报告引用）
# ---------------------------------------------------------------------------

def behaviour_guards(ck, tmp, bin_path, txt_path, kbps):
    """把"踩过的坑"钉成**断言**（accept.py 的 raw 传输每一处都已经修过）。

    这几条不是观察，是回归护栏：谁把修复改回去，这里立刻红。
    """
    def obs(msg):
        print("  [obs] " + msg)

    with open(bin_path, "rb") as f:
        raw_clean = f.read()

    # (1) 段标记：[名字] 后允许尾随空格/制表符；同一行回包仍不算段（固件不会那样打）
    try:
        probe = (b"# banner\r\n"
                 b"[FOO]  # FOO ok=1\r\n"
                 b"[BAR] \r\n# BAR ok=1\r\n"
                 b"[OK]\r\n# OK ok=1\r\n")
        _b, p_txt = write_capture(tmp, "guard_marker", probe)
        p = accept.RawCaptureTransport(p_txt)
        ck.check("marker_trailing_space_ok", "BAR" in p.sections,
                 "`[BAR] ` 尾随空格也算段")
        ck.check("marker_same_line_not_section", "FOO" not in p.sections,
                 "`[FOO]  # ...` 同一行回包仍不认（固件只打 `[CMD]` 独占一行）")
    except Exception as exc:
        ck.check("marker_probe", False, "%r" % (exc,))

    # (2) 段名归一化必须与 send() 一致（连续空白压成一个空格）：
    #     抓包段名写成 `[PROD  1]`（两个空格）也要能被 send("PROD 1") 命中。
    try:
        probe = b"# banner\r\n[PROD  1]\r\n# OK prod\r\n"
        _b, p_txt = write_capture(tmp, "guard_space", probe)
        p = accept.RawCaptureTransport(p_txt)
        try:
            p.send("PROD 1")
            hit = True
        except accept.SkipCheck:
            hit = False
        ck.check("section_name_space_normalised", hit,
                 "`[PROD  1]` 能被 send('PROD 1') 命中" if hit else "多空格段名匹配不上")
    except Exception as exc:
        ck.check("space_normalised_probe", False, "%r" % (exc,))

    # (3) tbin=0.000 是合法时刻（第一帧就在抓包起点）：c07 必须给出数，
    #     而不是说"没有 # SCAP 元数据"。
    try:
        _b, p_txt = write_capture(tmp, "guard_tbin0", raw_clean, tbin=0.000)
        p = accept.RawCaptureTransport(p_txt)
        ks = p.link_stats()
        try:
            ok3, det3 = accept.c07_throughput(p, {})
        except accept.SkipCheck as exc:
            ok3, det3 = None, str(exc)
        ck.check("tbin_zero_accepted", isinstance(ks, float) and ks > 0,
                 "link_stats()=%r" % (ks,))
        ck.check("c07_ok_on_tbin_zero", ok3 is True, "%s" % (det3,))
    except Exception as exc:
        ck.check("tbin_zero_probe", False, "%r" % (exc,))

    # (4) 首行 bytes= 字段**不参与计算**：吞吐从抓包现算（这样改日志骗不过它）。
    #     这条只报告，因为那是更保守的选择，不是 bug。
    try:
        _b, p_txt = write_capture(tmp, "guard_bytes", raw_clean, bytes_field=1)
        p = accept.RawCaptureTransport(p_txt)
        k = p.link_stats()
        same = isinstance(k, float) and abs(k - kbps) < 1e-6
        obs("首行 bytes= 不参与计算（header 故意写 bytes=1，实际 %d B）：link_stats=%.6f，"
            "与真实值 %.6f %s —— 用现算而不是信日志里的数"
            % (len(raw_clean), k, kbps, "一致" if same else "不一致"))
    except Exception as exc:
        obs("bytes= 探针异常：%r" % (exc,))

    # (5) 吞吐只算到**最后一帧结束**：帧之后的文本（[STOP]/[PROD 1] 回显）不算
    try:
        tail = b"\r\n[STOP]\r\n# OK stop\r\n" + b"#" * 1000 + b"\r\n"
        _b, p_txt = write_capture(tmp, "guard_tail", raw_clean + tail)
        p = accept.RawCaptureTransport(p_txt)
        k = p.link_stats()
        ck.check("link_stats_excludes_tail_text",
                 isinstance(k, float) and abs(k - kbps) < 1e-6,
                 "尾部追加 %d B 文本 ⇒ %.6f KB/s（基准 %.6f）" % (len(tail), k, kbps))
    except Exception as exc:
        ck.check("tail_text_probe", False, "%r" % (exc,))

    # (6) 结构性坏帧（ver 错，parse_frame 直接抛错）**不能**让 #8 PASS：
    #     只数"好帧够 16"会把"线上夹着坏帧"判成通过。
    try:
        p_bin, p_txt = build_capture(tmp, "guard_bad_ver", corrupt=(0, "ver"))
        p = accept.RawCaptureTransport(p_txt)
        ok6, det6 = accept.c08_prod1_crc(p, {})
        ck.check("c08_rejects_structural_bad_frame",
                 ok6 is False and ("坏帧" in (det6 or "")),
                 "%s" % (det6,))
    except Exception as exc:
        ck.check("bad_ver_probe", False, "%r" % (exc,))

# ---------------------------------------------------------------------------
# 5. main
# ---------------------------------------------------------------------------

def main():
    _utf8_stdio()
    print("== diag/test_raw_replay.py：合成 raw 抓包（文本 + FMT-1 二进制帧）端到端自检 ==")
    print("   抓包参数：secs=%.3f tbin=%.3f，PRE %d 帧 + PROD %d 帧，ns=%d；"
          "帧 CRC 由 accept.crc16_ccitt() 现算"
          % (SECS, TBIN, PRE_COUNT, PROD_COUNT, NS))
    print("   被测 accept.py：%s（%d B）" % (accept.__file__, os.path.getsize(accept.__file__)))
    print("")

    ck = Checker()
    tmp = tempfile.mkdtemp(prefix="ees331_raw_replay_")
    try:
        run_checks(ck, tmp)
    except Exception:
        traceback.print_exc()
        ck.check("no_unexpected_exception", False, "见上面的 traceback")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return ck.finish()


if __name__ == "__main__":
    sys.exit(main())
