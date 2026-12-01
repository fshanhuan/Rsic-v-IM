#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# SPDX-License-Identifier: MIT
r"""live_capture.py -- 用 JTAG 邮箱驱动一轮命令，产出 accept.py --transport raw 能吃的抓包。

为什么需要这个工具（2026-11-30 之后的实测结论）：
  * PS UART1 的**收**方向在这块板上没有信号（`STAT` 的 urx/urxe/urxr 全是 0），
    命令打不进 COM13；固件里留的 JTAG 邮箱（g_jtag_req / g_jtag_len / g_jtag_line）
    是唯一的命令入口，`tools/jtag_shell.py` 已经在实板上把这条路跑通了
    （A9 不停核、不重烧）。本工具就是它的"带录像"版本。
  * 另一条能拿到抓包的路是 `tools/capture.py`：它 rst -system + dow + 把命令预置进
    OCM 引导脚本，等于整块板子重烧一遍、再复位一次。只想再看一眼 STAT、或者抓几帧
    看波形的时候这个代价太大，而且**会打断正在跑的那次会话**。
  所以这里在邮箱通道上做一次轻量抓包：一个常驻 xsdb，发完命令把回复字节收齐，
  写成与 `tools/capture.py` 同构的 .bin/.txt，交给 `diag/accept.py --transport raw`
  离线重判（判据、报告、诚实性声明全都复用现成那一套，不另造一份）。

输出格式（accept.py RawCaptureTransport 的输入契约，必须逐字节遵守）：
    live_<stamp>.bin  串口原始字节：小节标记 + 文本回包 + FMT 1 二进制帧混排
    live_<stamp>.txt  首行 `# SCAP bytes=.. secs=.. tbin=.. com=.. cmds=..`，
                      其后是同一串字节按 utf-8/replace 解码（与 capture.py 一致）
  `cmds=` 必须是首行**最后一个**字段：命令名里有空格（"FMT 1"），accept.py 是从
  "cmds=" 一直接到行尾的。`bytes=` 必须等于 .bin 的字节数（accept.py #7 用它）。

★ 小节标记是**本工具在主机侧合成**的，不是固件打的 —— 这一点必须写明：
  boot-script 那条路上标记由**固件**自己打：sw/ps/scope_v1.c 的 boot_script_run()
  在调 scope_exec_line() 之前 `uart_puts("[CMD]")`，所以 capture.py 什么都不用管。
  邮箱这条路相反：scope_poll_cmd() 直接调 scope_exec_line()，**不打任何标记**。
  而 accept.py 的 RawCaptureTransport 靠 `[NAME]\n` 切小节、按名字把 send() 的回包
  捞出来。于是只有"知道命令是什么时候发出去的"这一方能把标记补上 —— 也就是本工具。
  这是合法的：标记只是个分节符，两个标记之间的字节是固件原样吐出来的。但它是
  **主机合成的、不是固件证据**：审阅抓包的人不该把 `[STAT]` 那行当成固件打印过的东西。
  另外：邮箱路径不进 boot_script_run()，少了它补的那拍 tick_poll()，所以长命令
  （CAP/PRE/PROD）期间 g_ms 不前进；把 `PLCLK TICK <ms>` 之类计时判据的结论套到
  这份抓包上之前，先想想是不是同一个时基。

诚实性：这份抓包只证明"**这次会话**的字节通过了判据"，不是"板子此刻通过"；
accept.py 的 print_header 会自己写明。链路时序（secs/tbin）是每条命令的主机墙钟，
不是逐字节时间戳，所以只能给 #7 一个保守下限（见 run_session() 里的注释）。

用法：
    # 最常用：地址从最近一次抓包里拿（板子不用复位），跑两条命令
    python tools/live_capture.py --from-capture artifacts/logs/cap_<stamp>.txt --cmds "VER,STAT"

    # 板子刚复位、banner 还在：直接从 COM13 的 banner 里取地址
    python tools/live_capture.py --from-banner COM13 --cmds STAT

    # 手给地址 + 只看要发什么 Tcl、要写什么首行（不碰硬件、不 import pyserial）
    python tools/live_capture.py --mb-line 0x6820 --mb-len 0x681c --mb-req 0x6818 --cmds "VER,STAT" --dry-run

    # 写完再离线重判
    python diag/accept.py --transport raw --replay-file artifacts/logs/live_<stamp>.txt

注意：流式命令（`PROD 1`）不会自己停，JtagLink.send() 会收到它的 20 s 上限才返回；
真要在 --cmds 里放 PROD，就把它放最后再跟一条 `STOP`，否则白等 20 s。

退出码：0 成功；1 有命令零字节或链路失败；2 参数/地址问题。
"""
from __future__ import annotations

import argparse
import os
import sys
import time

TOOL = "live_capture.py"
TOOL_VER = "0.1.0"

TOOLS_DIR = os.path.dirname(os.path.abspath(__file__))
# tools/ 不是包（没有 __init__.py）。`python tools/live_capture.py` 时 sys.path[0]
# 恰好是 tools/，但从别的 cwd、或者 `python -m tools.live_capture` 调用就不是了。
# 显式插到最前面，import 才不依赖调用者的工作目录。
if TOOLS_DIR not in sys.path:
    sys.path.insert(0, TOOLS_DIR)

from jtag_shell import (  # noqa: E402  - 必须在 sys.path 调整之后
    DEFAULT_BAUD,
    JtagLink,
    build_tcl,
    mb_from_banner,
    mb_from_capture,
    resolve_baud,
)

REPO_ROOT = os.path.dirname(TOOLS_DIR)

DEFAULT_PORT = "COM13"
DEFAULT_XSDB = r"D:\vivado\2025.2\Vivado\bin\xsdb.bat"
DEFAULT_OUT_DIR = os.path.join("artifacts", "logs")

# 帧同步头（与 diag/accept.py 的 SOF 一致）：只为把 tbin 定位到"开始出帧"那一刻
SOF = b"\xa5\x5a"
ERR_TAG = b"# ERR"
# accept.py 的 HDR 是 \[([A-Za-z0-9][^\]\r\n]{0,30})\][ \t]*\r?\n：
# 首字符字母数字 + 最多 30 个非 ']' 非 CR/LF 的字符，所以最长 31。
MAX_SECTION_NAME = 31


class ArgError(Exception):
    """参数/地址来源的问题：main() 统一转成退出码 2。"""


# ---- 输出小工具 -----------------------------------------------------------
def _console_guard():
    """控制台是 cp936 时，宁可变转义也不要抛 UnicodeEncodeError。

    本文件的输出按仓库约定只用 GBK 里有的字符（箭头写 "->"，不写 U+21D2），
    这里再加一道保险：回包里的二进制帧/怪字节直接打出去时不能把工具炸掉。
    """
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(errors="backslashreplace")
        except (AttributeError, ValueError, OSError):
            pass


def say(line=""):
    print(str(line))
    sys.stdout.flush()


def _safe(text):
    """把要打印的任意文本压成纯 ASCII（和 capture.py 打印抓包时同一套办法）。"""
    return text.encode("ascii", "backslashreplace").decode("ascii")


def repo_path(path):
    """按仓库根解析用户路径（同 capture.py：相对路径都相对仓库根，不是 cwd）。"""
    path = os.path.expanduser(str(path))
    if os.path.isabs(path):
        return os.path.normpath(path)
    return os.path.normpath(os.path.join(REPO_ROOT, path))


# ---- 参数 ----------------------------------------------------------------
def parse_cmds(text):
    """逗号分隔 -> 命令列表，顺序原样保留（重复命令也保留：判据要前后对比）。"""
    return [c.strip() for c in (text or "").split(",") if c.strip()]


def section_name_ok(cmd):
    r"""这条命令能不能原样当 accept.py 的小节名？

    accept.py 的 HDR 是 `\[([A-Za-z0-9][^\]\r\n]{0,30})\][ \t]*\r?\n`。不合格的
    命令写进抓包后会**静默**变成前一个小节的一部分（或者永远匹配不上 send()），
    那种故障比直接报错难查得多，所以在发命令之前就拦掉。
    """
    if not (1 <= len(cmd) <= MAX_SECTION_NAME):
        return False
    if not cmd[0].isascii() or not cmd[0].isalnum():
        return False
    if any(ch in cmd for ch in "]\r\n"):           # 名字里不许有 ']'、CR、LF
        return False
    try:
        cmd.encode("ascii")
    except UnicodeEncodeError:
        return False                                           # 邮箱只吃 ASCII
    return True


def stamp_ok(stamp):
    """--stamp 直接进文件名：不许带路径分隔符/盘符，免得写到 --out-dir 外面去。"""
    return bool(stamp) and not any(ch in stamp for ch in '\\/:*?"<>|') and stamp not in (".", "..")


# ---- 地址来源 -------------------------------------------------------------
def resolve_mb(args):
    """按 --mb-* > --from-capture > --from-banner 的顺序取邮箱地址。

    优先级与 tools/jtag_shell.py 不同（那边 --from-capture 会**覆盖**显式 --mb-*）。
    这里显式给的值最优先：明确说了用哪个地址，就不该被顺带提的一个抓包文件改掉。
    复用 jtag_shell 的两个 helper，绝不在这里重写一遍 banner 正则（两处正则分叉
    过一次，结果是一边能解析、另一边说"没有 MB 行"）。
    """
    given = [name for name, value in (("--mb-line", args.mb_line),
                                      ("--mb-len", args.mb_len),
                                      ("--mb-req", args.mb_req)) if value is not None]
    if given and len(given) != 3:
        # 半个地址不是"回退到别的来源"，而是打错：混两次编译的三个值会把命令写进
        # 别的变量里，板子只会安静地什么也不做 —— 所以宁可这里失败。
        raise ArgError("--mb-line/--mb-len/--mb-req 必须三个一起给（现在只给了 %s）"
                       % ", ".join(given))

    if len(given) == 3:
        mb = {"line": args.mb_line, "len": args.mb_len, "req": args.mb_req}
        if args.from_capture:
            other = mb_from_capture(repo_path(args.from_capture))
            if other != mb:
                say("[live] 注意：显式 --mb-* 与 %s 里的地址不一致，按显式的来"
                    % args.from_capture)
        return mb

    if args.from_capture:
        return mb_from_capture(repo_path(args.from_capture))

    if args.from_banner:
        if args.dry_run:
            # --dry-run 的硬约束是不开串口、不 import pyserial，所以这条来源只能拒。
            raise ArgError("--dry-run 不读串口，--from-banner 要真板子；这次请改用 "
                           "--mb-line/--mb-len/--mb-req 或 --from-capture <cap_*.txt>")
        return mb_from_banner(args.from_banner, args.banner_timeout,
                              getattr(args, "baud", DEFAULT_BAUD))

    raise ArgError("没有邮箱地址。三种给法任选其一：\n"
                   "  1) --mb-line 0x6820 --mb-len 0x681c --mb-req 0x6818（三个一起给）\n"
                   "  2) --from-capture artifacts/logs/cap_XXXXXX.txt（banner 那行里就有，板子不用动）\n"
                   "  3) --from-banner COM13（板子刚复位、banner 还在的时候）")


# ---- SCAP 首行 / 小节标记 --------------------------------------------------
def scap_line(nbytes, secs, tbin, port, cmds):
    """capture.py 的同一行格式；cmds 留在最后，值里允许空格。

    `src=mailbox` 是给 accept.py 的**口径标记**，不是装饰：邮箱通道下主机每
    300 ms 静默判定才发下一条命令，墙钟里大部分是主机间隔而不是 UART 带宽，
    所以判据 #7（控制台吞吐）在这份抓包上**没有意义**，必须 SKIP 而不是算一个
    虚低的数再判 FAIL；同理 #9 的 `duty=` 是固件内部 1 s 窗口的统计，承载饱和
    窗口的 STAT 回到主机时窗口已经滚过去了，也要 SKIP。boot-script 连续出帧的
    抓包（`src` 缺省）才量吞吐和占空比。
    """
    return "# SCAP bytes=%d secs=%.3f tbin=%.3f com=%s src=mailbox cmds=%s\n" % (
        nbytes, secs, tbin, port, "|".join(cmds))


def marker_bytes(cmd):
    """主机合成的小节标记（accept.py 靠它在字节流里分段）。

    尾随换行是必须的：HDR 要求 `]` 后面是 `[ \\t]*\\r?\\n`，否则标记不会终结、
    整段都被算进上一个小节。
    """
    return ("[%s]\n" % cmd).encode("ascii")


# ---- dry-run -------------------------------------------------------------
def print_dry_run(mb, port, cmds):
    """只印要写进 xsdb 的 Tcl 和 .txt 的首行；不开串口、不起 xsdb。

    这里故意 import jtag_shell.build_tcl：印出来的必须**就是** JtagLink.send()
    会写进 xsdb 的那几行，而不是一份手抄的近似文本。唯一不逐字节相同的是
    sentinel 的编号（JtagLink 的 _tag_n 在 start() 里已经被 _exec 用掉两个），
    它只是给 xsdb 回显用的，跟写进邮箱的内容无关。
    """
    say("# %s v%s -- dry run: no xsdb, no serial port, no pyserial" % (TOOL, TOOL_VER))
    say("# mailbox line=0x%08X len=0x%08X req=0x%08X  port=%s"
        % (mb["line"], mb["len"], mb["req"], port))
    for index, cmd in enumerate(cmds, 1):
        say("")
        say("# ---- %s" % cmd)
        say(build_tcl(cmd, mb["line"], mb["len"], mb["req"], "JCMD%d" % index))
        say("# 抓包里这条命令的回复字节前面会补一个主机合成的标记：[%s]" % cmd)
    say("")
    say("# ---- .txt 首行（bytes/secs/tbin 只有真跑完才有真值，这里占 0）")
    say(scap_line(0, 0.0, 0.0, port, cmds).rstrip("\n"))


# ---- 真跑 -----------------------------------------------------------------
def run_session(link, cmds):
    """逐条下发并把回复字节拼成一条流；返回 (stream, secs, tbin, rows, failures)。

    secs/tbin 的口径（accept.py #7 用它算链路吞吐）：
      * 原点 = 第一条命令发出前的那一瞬，**不含** xsdb connect 的几秒（那是主机开销，
        算进链路速率里只会把板子冤枉成慢）；
      * secs = 最后一个收到字节的时刻 - 原点；
      * tbin = 第一条"回复里出现 SOF"的命令**发出**的时刻 - 原点。真实到达时刻落在
        [发出, 收齐] 之间，取发出 = 把时长算大 = 吞吐算小，**只会低估不会虚高**。
        JtagLink.send() 是"静默 150 ms 才返回"的粗粒度，本来也给不出更细的时间。
    """
    stream = bytearray()
    rows = []
    failures = 0
    t0 = None
    t_last = None
    tbin = None

    for cmd in cmds:
        t_send = time.time()
        if t0 is None:
            t0 = t_send
        try:
            data = link.send(cmd)
        except Exception as exc:                    # noqa: BLE001 - 报错比分类重要
            # 一条命令没被 xsdb 确认，就别再往下发了：后面每条都要白等一个超时，
            # 而且半截的字节流写进抓包只会让判据误判。
            rows.append({"cmd": cmd, "nbytes": 0, "err": False, "first": "",
                         "note": "链路失败：%s" % exc})
            failures += 1
            break
        t_done = time.time()

        if data:
            t_last = t_done
            if tbin is None and SOF in data:
                tbin = t_send
        else:
            failures += 1

        # 标记前补一个换行：上一条回复可能不以 '\n' 结尾（二进制帧尤其），
        # 直接贴上去会让 `[STAT]` 粘在上一段的最后一字节后面。
        if stream and not stream.endswith(b"\n"):
            stream.extend(b"\n")
        stream.extend(marker_bytes(cmd))
        stream.extend(data)

        rows.append({"cmd": cmd, "nbytes": len(data), "err": ERR_TAG in data,
                     "first": _first_text_line(data), "note": "" if data else "没有回复"})

    if t0 is None:                                  # 一条命令都没发出去（不该发生）
        return bytes(stream), 0.0, 0.0, rows, failures
    secs = (t_last - t0) if t_last is not None else 0.0
    tbin_rel = (tbin - t0) if tbin is not None else 0.0
    # accept.py 自己也会把"tbin 与 secs 矛盾"的元数据当成没有时间信息；
    # 这里先夹好，免得 .txt 首行自相矛盾。
    if not (0.0 <= tbin_rel < secs):
        tbin_rel = 0.0
    return bytes(stream), secs, tbin_rel, rows, failures


def _first_text_line(data):
    """回包里第一行能看的文本，截短并压成 ASCII（二进制帧解出来是乱码，别打）。"""
    for line in data.decode("utf-8", "replace").splitlines():
        line = line.strip()
        if line:
            return _safe(line[:96])
    return ""


def write_outputs(out_dir, stamp, data, secs, tbin, port, cmds):
    """写 .bin + .txt，返回两个绝对路径（格式与 capture.py 逐字节同构）。"""
    os.makedirs(out_dir, exist_ok=True)
    bin_path = os.path.join(out_dir, "live_%s.bin" % stamp)
    with open(bin_path, "wb") as handle:
        handle.write(data)

    text = data.decode("utf-8", "replace")
    txt_path = os.path.join(out_dir, "live_%s.txt" % stamp)
    with open(txt_path, "w", encoding="utf-8") as handle:
        # cmds 必须最后：命令名里有空格（"FMT 1"）。
        handle.write(scap_line(len(data), secs, tbin, port, cmds))
        handle.write(text)
    return bin_path, txt_path


def main(argv=None):
    _console_guard()
    parser = argparse.ArgumentParser(
        prog=TOOL,
        description="经 JTAG 邮箱跑一轮命令并录成 accept.py --transport raw 能吃的抓包"
                    "（不重烧、不停核；小节标记由本工具在主机侧合成）")
    parser.add_argument("--port", default=DEFAULT_PORT, help="串口，回复字节从这里来（默认 %(default)s）")
    parser.add_argument("--baud", type=int, default=None,
                        help="串口波特率：缺省 115200；固件 SCOPE_UART_FAST_BAUD 的档 1 与档 2 "
                             "现在都是 1843200（档 1 是档 2 的废弃别名，原 3.456 M 在 CD≥6 下不可达）。"
                             "快档用 --fast 或 --baud 1843200；显式 --baud 优先")
    parser.add_argument("--fast", action="store_true",
                        help="= --baud 1843200（缺省仍是 115200）")
    parser.add_argument("--cmds", required=True,
                        help="逗号分隔的命令，顺序原样执行，例如 \"VER,STAT\"")
    parser.add_argument("--out-dir", default=DEFAULT_OUT_DIR,
                        help="输出目录，相对仓库根（默认 %(default)s）")
    parser.add_argument("--stamp", default=None,
                        help="文件名里的时间戳（默认本机时间 YYYYmmdd_HHMMSS）")
    parser.add_argument("--mb-line", type=lambda s: int(s, 0), help="邮箱正文地址")
    parser.add_argument("--mb-len", type=lambda s: int(s, 0), help="邮箱长度变量地址")
    parser.add_argument("--mb-req", type=lambda s: int(s, 0), help="邮箱提交变量地址")
    parser.add_argument("--from-capture", metavar="TXT",
                        help="从抓包 .txt 的 `# MB line=.. len=.. req=..` 取地址")
    parser.add_argument("--from-banner", metavar="COM",
                        help="从板子正在输出的 banner 取地址（要板子、要 pyserial）")
    parser.add_argument("--banner-timeout", type=float, default=25.0,
                        help="等 banner 的秒数（默认 %(default)s）")
    parser.add_argument("--xsdb", default=os.environ.get("XSDB") or DEFAULT_XSDB,
                        help="xsdb.bat 路径，或用 XSDB 环境变量（默认 %(default)s）")
    parser.add_argument("--dry-run", action="store_true",
                        help="只印 Tcl 与 .txt 首行；不碰硬件，也不 import pyserial")
    parser.add_argument("--quiet", action="store_true",
                        help="不附回包首行/下一步提示（逐条的字节数与 # ERR 摘要照旧）")
    args = parser.parse_args(argv)
    args.baud = resolve_baud(args)

    cmds = parse_cmds(args.cmds)
    if not cmds:
        say("error: --cmds 是空的")
        return 2
    for cmd in cmds:
        if not section_name_ok(cmd):
            say("error: 命令 %r 不能当 accept.py 的小节名（首字符字母数字、"
                "长度 1..%d、不含 ']'、纯 ASCII）" % (cmd, MAX_SECTION_NAME))
            return 2

    stamp = args.stamp or time.strftime("%Y%m%d_%H%M%S")
    if not stamp_ok(stamp):
        say("error: --stamp %r 不能当文件名（不要带路径分隔符）" % stamp)
        return 2

    try:
        mb = resolve_mb(args)
    except ArgError as exc:
        say("error: %s" % exc)
        return 2
    except SystemExit as exc:
        # jtag_shell 的两个 helper 用 SystemExit 报错（它们本来是 CLI 工具）。
        say("error: %s" % (exc.code if isinstance(exc.code, str) else "地址解析失败"))
        return 2
    except ImportError:
        say("error: 读 banner 需要 pyserial（python -m pip install pyserial）")
        return 2

    if args.dry_run:
        print_dry_run(mb, args.port, cmds)
        return 0

    out_dir = repo_path(args.out_dir)
    say("[live] mb line=0x%X len=0x%X req=0x%X port=%s baud=%d cmds=%s"
        % (mb["line"], mb["len"], mb["req"], args.port, args.baud, "|".join(cmds)))

    link = JtagLink(args.port, mb["line"], mb["len"], mb["req"],
                    xsdb=repo_path(args.xsdb), baud=args.baud)
    try:
        link.start()
        stream, secs, tbin, rows, failures = run_session(link, cmds)
    except Exception as exc:                        # noqa: BLE001 - 链路起不来
        say("error: 链路失败：%r" % exc)
        return 1
    finally:
        link.close()

    for row in rows:
        line = "[%s] %d B  %s" % (row["cmd"], row["nbytes"],
                                  "含 # ERR" if row["err"] else "无 # ERR")
        if row["note"]:
            line += "  (%s)" % row["note"]
        elif row["first"] and not args.quiet:
            line += "  | " + row["first"]
        say(line)
        if row["err"]:
            say("      !! 固件对 %r 回了 # ERR（回包仍然记进抓包，判据会自己判）" % row["cmd"])

    if not any(row["nbytes"] for row in rows):
        # 所有命令都零字节：不写文件。只带标记的 .bin 会让后面每一次重判都说
        # "抓包里没有回复"，比"这次没抓到"难查得多。
        say("error: 一条命令都没有回复，不写抓包")
        return 1

    bin_path, txt_path = write_outputs(out_dir, stamp, stream, secs, tbin,
                                       args.port, cmds)
    say("[live] %d B, secs=%.3f tbin=%.3f" % (len(stream), secs, tbin))
    say("[live] raw  -> %s" % bin_path)
    say("[live] text -> %s" % txt_path)
    if not args.quiet:
        say("[live] 下一步：python diag/accept.py --transport raw --replay-file %s" % txt_path)
    # 退出码只看"有没有字节"和"链路有没有断"：# ERR 是**固件回了话**的证据，
    # 该由判据去判，不该在这里被吞成一个退出码。
    say("[live] %d/%d 条命令有回复，%d 个失败"
        % (sum(1 for r in rows if r["nbytes"]), len(cmds), failures))
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
