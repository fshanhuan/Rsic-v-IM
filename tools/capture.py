#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# SPDX-License-Identifier: MIT
"""capture.py -- flash bit + firmware through xsdb, stage the boot script, capture UART.

Why this tool exists (two hard-won constraints, see SPEC H2 and
docs/上板记录_v1.md 7.2):

  * The PS UART1 RX on this board is dead, so commands cannot be typed over the
    serial line.  Between `dow` and `con` the xsdb script writes a small command
    block into OCM at 0x1F000; the firmware reads it after boot and executes the
    commands one by one.
  * The serial reader thread starts BEFORE xsdb is launched.  Otherwise every
    byte printed right after `con` (the banner and the first command replies) is
    lost, because the capture would only begin after xsdb exits.

Fixed xsdb sequence:
    connect -> targets APU -> rst -system -> fpga -file <bit>
    -> source ps7_init_axil.tcl + ps7_init
    -> SLCR unlock, FCLK0 = 0x01000121, ps7_post_config
    -> release PL resets (0xF8000240 = 0, 0xF8000900 = 0xF)
    -> targets ARM#0 -> dow <elf>
    -> stage boot script in OCM 0x1F000 -> con

Boot-script layout in OCM (all words little-endian):
    +0  magic  0x50524353
    +4  byte length of the command block
    +8  NUL-separated ASCII command bytes

Outputs (artifacts/ is gitignored), stamp = local YYYYmmdd_HHMMSS:
    artifacts/logs/cap_<stamp>.bin  raw bytes from the port
    artifacts/logs/cap_<stamp>.txt  first line `# SCAP bytes=.. secs=.. tbin=..
                                    com=.. cmds=..`, then the bytes decoded
                                    utf-8/replace; read by accept.py --transport raw
    artifacts/logs/ts_<stamp>.txt   one `%.6f\\t<line>` per text line (host wall clock)

`cmds=` is deliberately the LAST field on the SCAP line: command names contain
spaces ("FMT 1"), so accept.py splits on "cmds=" and takes the rest of the line.

usage:
    python tools/capture.py --bit artifacts/core_w5ai/.../soc_min_wrapper.bit \
                            --cap 8 --cmds "VER,PLCHK,STAT"
    python tools/capture.py --bit ... --fast --cap 8 --cmds "VER,PLCHK,STAT"
        # --fast = --baud 1843200, for a board running an ELF built with
        # `scripts/build_fw.ps1 -FastBaud` (SCOPE_UART_FAST_BAUD=2).  A firmware
        # built without -FastBaud talks 115200, so do NOT pass --fast there.
        # An explicit --baud wins over --fast.
    python tools/capture.py --dry-run     # print the generated Tcl, no hardware

--bit is REQUIRED (2026-12-01).  The old implicit default
artifacts/core_c4/.../soc_min_wrapper.bit was removed: flashing a stale
bitstream silently invalidated a whole capture session, and the wrong bit is
indistinguishable from a firmware bug.  Without --bit the tool prints the
artifacts/core_*/**/*.bit files that already exist and exits 2.

All default paths are resolved from this repository root (the parent directory
of tools/), so a fresh clone reproduces the same command lines.  --xsdb can also
be supplied through the XSDB environment variable, --port through SERIAL_PORT
(the fallback COM13 is this bench's wiring, not a fact about the board).

--dry-run needs no board and no pyserial.
"""
from __future__ import annotations

import argparse
import glob
import locale
import os
import subprocess
import sys
import tempfile
import threading
import time

TOOL = "capture.py"
TOOL_VER = "0.1.0"

# tools/capture.py -> repo root (one level above tools/)
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Environment first, machine path as the LAST fallback (P3): another bench has
# xsdb somewhere else, and this checkout must not decide that for them.
DEFAULT_XSDB = os.environ.get("XSDB") or r"D:\vivado\2025.2\Vivado\bin\xsdb.bat"
DEFAULT_PORT = os.environ.get("SERIAL_PORT") or "COM13"
DEFAULT_BAUD = 115200          # 与固件缺省一致（SCOPE_UART_FAST_BAUD=0）
FAST_BAUD = 1843200            # SCOPE_UART_FAST_BAUD=2: the only fast rate measured
                               # on the board (CD=6/BAUDGEN=8); --fast selects it
DEFAULT_ELF = os.path.join("sw", "build", "v1", "scope_v1.elf")
DEFAULT_PS7 = os.path.join("artifacts", "ps7", "ps7_init_axil.tcl")
DEFAULT_CAP = 6.0
DEFAULT_CMDS = "VER,PLCHK,PLCLK,STAT,CAP,FMT 1,ENV 0,NS 1024,PRE 4,STOP,PROD 1"
LOG_DIR = os.path.join("artifacts", "logs")

SCRIPT_ADDR = 0x1F000
MAGIC = 0x50524353
BANNER = b"# BOOT scope_v1"   # start of a fresh firmware session


def find_bitstreams():
    """Every bitstream under artifacts/core_*/, newest first (repo-relative)."""
    pattern = os.path.join(REPO_ROOT, "artifacts", "core_*", "**", "*.bit")
    found = []
    for path in glob.glob(pattern, recursive=True):
        try:
            stat = os.stat(path)
        except OSError:
            continue
        found.append((stat.st_mtime, os.path.relpath(path, REPO_ROOT), stat.st_size))
    found.sort(key=lambda item: (-item[0], item[1]))
    return [(rel, size) for _mtime, rel, size in found]


def warn_bit_required():
    """--bit is mandatory; list what is on disk and exit 2 (P3/C5)."""
    say("[capture] error: --bit is required (no implicit default bitstream).")
    say("[capture] The old default artifacts/core_c4/.../soc_min_wrapper.bit was "
        "removed on 2026-12-01:")
    say("[capture] flashing a stale bit silently invalidates a capture, and looks "
        "exactly like a firmware bug.")
    candidates = find_bitstreams()
    if candidates:
        say("[capture] bitstreams already under artifacts/core_*/ (newest first):")
        for rel, size in candidates:
            say("    %-78s %8d B" % (rel, size))
    else:
        say("[capture] no artifacts/core_*/**/*.bit found in this checkout.")
    say("[capture] pass one explicitly, e.g.:")
    say('    python tools/capture.py --bit artifacts/core_w5ai/<proj>/<proj>.runs/'
        'impl_1/<top>.bit --cmds "VER"')
    return 2


def repo_path(path):
    """Resolve a user path against the repository root (absolute stays as is)."""
    path = os.path.expanduser(str(path))
    if os.path.isabs(path):
        return os.path.normpath(path)
    return os.path.normpath(os.path.join(REPO_ROOT, path))


def say(line=""):
    """Print one line without ever raising on binary/Chinese console text."""
    sys.stdout.write(str(line).encode("ascii", "backslashreplace").decode("ascii") + "\n")
    sys.stdout.flush()


def tcl_quote(path):
    """Windows path -> Tcl double-quoted literal.

    Backslashes are turned into forward slashes first: inside a Tcl double-quoted
    string a backslash is an escape character, so C:\\work\\... would lose its
    separators (this cost an hour once).  Then the remaining Tcl substitution
    characters are escaped.
    """
    text = str(path).strip().replace("\\", "/")
    text = text.replace("\r", "").replace("\n", "")
    text = (text.replace('"', '\\"')
                .replace("[", "\\[")
                .replace("]", "\\]")
                .replace("$", "\\$"))
    return '"%s"' % text


def tcl_encoding():
    """Encoding xsdb uses when it sources the generated file.

    xsdb/Tcl on Windows reads a script with the system ANSI code page, so write
    the file in that code page instead of UTF-8 (board_flash.py does the same).
    """
    if os.name == "nt":
        return locale.getpreferredencoding(False) or "ascii"
    return "utf-8"


def script_words(cmds):
    """Pack the command bytes into little-endian 32-bit words."""
    body = b"".join(c.encode("ascii") + b"\x00" for c in cmds)
    words = []
    for i in range(0, len(body), 4):
        word = 0
        for j, byte in enumerate(body[i:i + 4]):
            word |= byte << (8 * j)
        words.append(word)
    return words, len(body)


def build_tcl(bit, elf, ps7, cmds, port=None, baud=None):
    """Return the full xsdb Tcl script as a string."""
    header = [
        "# Generated by %s v%s -- flash + boot-script window." % (TOOL, TOOL_VER),
        "# ASCII on purpose: xsdb sources this file with the system ANSI encoding.",
    ]
    if port is not None and baud is not None:
        # Keep the baud visible in --dry-run output: a mismatched host baud makes
        # every captured byte garbage and looks exactly like "the board is dead".
        header.append("# uart: %s @ %d 8N1" % (port, baud))
    lines = header + [
        'proc P {s} { puts "FL: $s"; flush stdout }',
        "connect",
        "after 200",
        'targets -set -filter {name =~ "APU*"}',
        "rst -system",
        "after 600",
        'targets -set -filter {name =~ "APU*"}',
        "fpga -file %s" % tcl_quote(bit),
        "after 300",
        "source %s" % tcl_quote(ps7),
        "catch {ps7_init}",
        # SLCR unlock -> FCLK0 = 0x01000121 (div0=33, div1=1) -> lock.
        "catch {mwr -force 0xF8000008 0x0000DF0D}",
        "catch {mwr -force 0xF8000140 0x01000121}",
        "catch {mwr -force 0xF8000004 0x0000767B}",
        # PL reconfiguration needs the level shifters re-enabled.
        "catch {ps7_post_config}",
        "catch {mwr -force 0xF8000008 0x0000DF0D}",
        # Release the PL resets: FPGA_RST_CTRL = 0, AXI reset = 0xF.
        "catch {mwr -force 0xF8000240 0x00000000}",
        "catch {mwr -force 0xF8000900 0x0000000F}",
        "catch {mwr -force 0xF8000004 0x0000767B}",
        'P "clk=[mrd -force 0xF8000140]"',
        'targets -set -filter {name =~ "ARM*#0"}',
        'if {[catch {dow %s} e]} { P "dow ERR: $e" } else { P {dow ok} }'
        % tcl_quote(elf),
    ]
    if cmds:
        words, blen = script_words(cmds)
        base = SCRIPT_ADDR + 8
        for i, word in enumerate(words):
            lines.append("mwr -force 0x%08X 0x%08X" % (base + 4 * i, word))
        lines.append("mwr -force 0x%08X 0x%08X" % (SCRIPT_ADDR + 4, blen))
        lines.append("mwr -force 0x%08X 0x%08X" % (SCRIPT_ADDR, MAGIC))
        lines.append('P "script staged %d bytes / %d cmds"' % (blen, len(cmds)))
    else:
        lines.append('P "no script"')
    lines.append("catch { con }")
    lines.append("after 100")
    lines.append('P "state=[catch {state} st]/$st"')
    lines.append("exit 0")
    return "\n".join(lines) + "\n"


def parse_cmds(text):
    return [c.strip() for c in text.split(",") if c.strip()]


def main(argv=None):
    parser = argparse.ArgumentParser(
        prog=TOOL,
        description="Flash bit + firmware via xsdb, stage the boot script, "
                    "capture the PS UART to artifacts/logs/.")
    parser.add_argument("--port", default=DEFAULT_PORT,
                        help="serial port (default: %(default)s; override with the "
                             "SERIAL_PORT environment variable)")
    parser.add_argument("--baud", type=int, default=None,
                        help="serial baud rate (default: 115200). A firmware built with "
                             "SCOPE_UART_FAST_BAUD=2 (scripts/build_fw.ps1 -FastBaud) runs at "
                             "1843200: use --fast, or pass --baud 1843200. An explicit --baud "
                             "always wins over --fast. A mismatched value makes every captured "
                             "byte garbage")
    parser.add_argument("--fast", action="store_true",
                        help="same as --baud 1843200 (SCOPE_UART_FAST_BAUD=2, the only fast "
                             "rate measured on the board). Port and every other option are "
                             "left alone; an explicit --baud overrides this")
    parser.add_argument("--bit", default=None,
                        help="bitstream path, relative to the repo root. REQUIRED: "
                             "without it the tool lists the artifacts/core_*/.../*.bit "
                             "files it can find and exits 2 (no implicit default)")
    parser.add_argument("--elf", default=DEFAULT_ELF,
                        help="PS ELF, relative to the repo root "
                             "(default: sw/build/v1/scope_v1.elf)")
    parser.add_argument("--cap", type=float, default=DEFAULT_CAP, metavar="SEC",
                        help="capture seconds after xsdb exits (default: %(default)s)")
    parser.add_argument("--cmds", default=DEFAULT_CMDS,
                        help="comma-separated commands staged in OCM (default: %(default)s)")
    parser.add_argument("--ps7", default=DEFAULT_PS7,
                        help="ps7_init Tcl to source (default: %(default)s). A build with a "
                             "different PS7 configuration (e.g. PS UART0 on EMIO) writes its own "
                             "ps7_init.tcl next to the XPR; pass that one instead of editing the "
                             "shared copy, so the older bitstreams keep their known-good init")
    parser.add_argument("--xsdb", default=DEFAULT_XSDB,
                        help="xsdb.bat path, or set the XSDB environment variable "
                             "(default: %(default)s)")
    parser.add_argument("--keep-script-path", action="store_true",
                        help="keep the generated .tcl file and print its path (debug)")
    parser.add_argument("--no-script", action="store_true",
                        help="do not stage any boot-script command")
    parser.add_argument("--dry-run", action="store_true",
                        help="print the generated Tcl and exit; no board, no xsdb")
    args = parser.parse_args(argv)

    # --bit is mandatory: no board action happens without an explicit bitstream.
    if not args.bit:
        return warn_bit_required()

    bit = repo_path(args.bit)
    elf = repo_path(args.elf)
    ps7 = repo_path(args.ps7)
    xsdb = repo_path(args.xsdb)

    # --fast is a shorthand for --baud 1843200.  An explicit --baud always wins
    # (and says so), so `--fast --baud 115200` still talks to a default build.
    if args.baud is not None:
        baud = args.baud
        if args.fast:
            say("[capture] note: --baud %d wins over --fast (%d); using %d"
                % (baud, FAST_BAUD, baud))
    else:
        baud = FAST_BAUD if args.fast else DEFAULT_BAUD
    if args.fast and baud == FAST_BAUD:
        say("[capture] baud: %d (--fast; the board must run an ELF built with "
            "scripts/build_fw.ps1 -FastBaud)" % baud)

    cmds = [] if args.no_script else parse_cmds(args.cmds)
    for cmd in cmds:
        try:
            cmd.encode("ascii")
        except UnicodeEncodeError:
            say("error: command %r is not ASCII; the boot-script channel is ASCII only"
                % cmd)
            return 2

    tcl = build_tcl(bit, elf, ps7, cmds, args.port, baud)

    if args.dry_run:
        say(tcl.rstrip("\n"))
        return 0

    for label, path in (("bitstream", bit), ("elf", elf), ("ps7_init", ps7),
                        ("xsdb", xsdb)):
        if not os.path.exists(path):
            say("error: missing %s: %s" % (label, path))
            if label == "xsdb":
                say("hint: set XSDB to the xsdb.bat path, e.g. "
                    "XSDB=<Vivado>/bin/xsdb.bat, or pass --xsdb")
            if label == "bitstream":
                say("hint: rerun without --bit to list the "
                    "artifacts/core_*/.../*.bit files in this checkout")
            return 2

    try:
        import serial
    except ImportError:
        say("error: pyserial is required for a real capture "
            "(python -m pip install pyserial)")
        return 2

    encoding = tcl_encoding()
    try:
        encoded = tcl.encode(encoding)
    except UnicodeEncodeError as exc:
        say("error: generated Tcl cannot be encoded as %s (%s)" % (encoding, exc))
        say("hint: keep the repository on a path the system ANSI code page can "
            "represent, or use an ASCII-only checkout path.")
        return 2

    fd, tcl_path = tempfile.mkstemp(prefix="scope_capture_", suffix=".tcl")
    os.close(fd)
    with open(tcl_path, "wb") as handle:
        handle.write(encoded)

    try:
        ser = serial.Serial(args.port, baud, timeout=0.05)
    except Exception as exc:
        say("error: cannot open %s @ %d: %r" % (args.port, baud, exc))
        if not args.keep_script_path:
            try:
                os.remove(tcl_path)
            except OSError:
                pass
        return 2

    ser.reset_input_buffer()
    buf = bytearray()
    chunks = []            # (host wall-clock time, bytes) for line timestamps
    stop = threading.Event()

    def reader():
        while not stop.is_set():
            try:
                waiting = ser.in_waiting
            except Exception:
                break
            if waiting:
                try:
                    data = ser.read(waiting)
                except Exception:
                    break
                chunks.append((time.time(), data))
                buf.extend(data)
            else:
                time.sleep(0.005)

    # The reader must be running before xsdb executes `con`.
    capture_start = time.time()
    thread = threading.Thread(target=reader, daemon=True)
    thread.start()

    cp = None
    launch_error = None
    cp_out_path = tcl_path + ".out"
    cp_out = open(cp_out_path, "w", encoding="utf-8", errors="replace")
    try:
        try:
            # ★ 2026-12-11（坑 #25）：**不要**把 xsdb 的 stdout 接成匿名管道。
            #   xsdb.bat 在 3121 没人监听时会自己拉一个 hw_server；该子进程继承
            #   stdout 管道并长期存活，subprocess.run 的超时只 kill 掉 cmd 包装，
            #   随后它内部再 communicate() 等管道 EOF 就**永久阻塞**（实测卡 20+ 分钟，
            #   板上什么都没坏，是 Python 侧等一个永远不关的管道）。
            #   改成输出写临时文件：没有管道就没有 EOF 依赖，超时 kill 完立即返回。
            cp = subprocess.Popen([xsdb, tcl_path], stdin=subprocess.DEVNULL,
                                  stdout=cp_out, stderr=subprocess.STDOUT)
            try:
                cp.wait(timeout=300)
            except subprocess.TimeoutExpired:
                launch_error = "xsdb timed out after 300 s"
                cp.kill()
                try:
                    cp.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    pass
        except OSError as exc:
            launch_error = "cannot run xsdb: %r" % exc
        cp_out.close()
        xsdb_text = ""
        try:
            with open(cp_out_path, "r", encoding="utf-8", errors="replace") as handle:
                xsdb_text = handle.read()
        except OSError:
            pass
        for line in xsdb_text.splitlines():
            if line.startswith("FL:"):
                say("   " + line)
        if cp is not None and cp.returncode not in (0, None):
            say("[capture] warning: xsdb rc=%d" % cp.returncode)
            for line in xsdb_text.splitlines()[-5:]:
                say("[xsdb] " + line)
        time.sleep(max(args.cap, 0.0))
    finally:
        stop.set()
        thread.join(timeout=2.0)
        try:
            ser.close()
        except Exception:
            pass
        if args.keep_script_path:
            say("[capture] tcl kept: %s" % tcl_path)
        else:
            for _p in (tcl_path, cp_out_path):
                try:
                    os.remove(_p)
                except OSError:
                    pass

    if launch_error:
        say("error: %s" % launch_error)
        return 2

    data = bytes(buf)

    # Drop output from a previous session: if the last run left the firmware in
    # PROD (continuous frames), those bytes keep streaming until `rst -system`
    # and pollute this capture (symptom: seq starts in the hundreds, frame
    # boundaries are cut by the reset, CRC breaks).  Keep everything after the
    # LAST `# BOOT scope_v1` banner, i.e. only the session we just started.
    cut = data.rfind(BANNER)
    if cut > 0:
        acc = 0
        kept = []
        for arrival, chunk in chunks:
            if acc + len(chunk) <= cut:
                acc += len(chunk)
                continue
            kept.append((arrival, chunk))
            acc += len(chunk)
        data = data[cut:]
        chunks = kept
        say("[capture] dropped %d B from a previous session before the new banner"
            % cut)

    log_dir = os.path.join(REPO_ROOT, LOG_DIR)
    os.makedirs(log_dir, exist_ok=True)
    stamp = time.strftime("%Y%m%d_%H%M%S")

    raw_path = os.path.join(log_dir, "cap_%s.bin" % stamp)
    with open(raw_path, "wb") as handle:
        handle.write(data)

    text = data.decode("utf-8", "replace")

    # secs and tbin share the capture-start origin, so secs - tbin is exactly the
    # time from the first binary SOF to the last received byte (accept.py #7).
    if chunks:
        secs = chunks[-1][0] - capture_start
    else:
        secs = 0.0
    tbin = 0.0
    for arrival, chunk in chunks:
        if b"\xa5\x5a" in chunk:
            tbin = arrival - capture_start
            break

    txt_path = os.path.join(log_dir, "cap_%s.txt" % stamp)
    with open(txt_path, "w", encoding="utf-8") as handle:
        # cmds must stay LAST: command names contain spaces ("FMT 1").
        handle.write("# SCAP bytes=%d secs=%.3f tbin=%.3f com=%s cmds=%s\n"
                     % (len(data), secs, tbin, args.port, "|".join(cmds)))
        handle.write(text)

    # Text lines with host arrival timestamps (calibration measures GT between
    # two lines as the difference of their arrival times).
    ts_lines = []
    current = bytearray()
    for arrival, chunk in chunks:
        for byte in chunk:
            if byte == 0x0A:
                line = bytes(current).decode("ascii", "replace").strip("\r")
                if line.strip():
                    ts_lines.append("%.6f\t%s" % (arrival, line))
                current = bytearray()
            elif 32 <= byte < 127 or byte == 0x0D:
                current.append(byte)
            else:
                current.append(0x2E)
    ts_path = os.path.join(log_dir, "ts_%s.txt" % stamp)
    with open(ts_path, "w", encoding="utf-8") as handle:
        handle.write("\n".join(ts_lines) + "\n")

    wall = time.time() - capture_start
    say("[capture] %d bytes, %.1f s wall, tbin=%.3f s" % (len(data), wall, tbin))
    say("[capture] raw  -> %s" % raw_path)
    say("[capture] text -> %s" % txt_path)
    say("[capture] ts   -> %s" % ts_path)

    # The console may be cp936 and the payload contains binary frames: never
    # let printing raise (or mangle the terminal) on non-ASCII bytes.
    safe = text.encode("ascii", "backslashreplace").decode("ascii")
    say(safe[:6000])
    return 0


if __name__ == "__main__":
    sys.exit(main())
