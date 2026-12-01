#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# SPDX-License-Identifier: MIT
"""jtag_shell.py -- 把 JTAG 邮箱当成交互式命令口用（板子不用停、不用重烧）。

背景（2026-11-30 实测，交接 §2.8 已按实测改写）：
  PS UART1 的 **收**方向在这块板上没有信号（`STAT` 的 `urx=0 urxe=0 urxr=0`，
  发 474 B 也没有一个字节进 FIFO），所以命令不能从 COM13 打进去。固件里一直
  留着一个邮箱：主循环每圈调 `scope_poll_cmd()` 读
      g_jtag_req / g_jtag_len / g_jtag_line[64]
  只要有谁把 `req` 写成非 0，它就取走那一行、清 req、交给 `scope_exec_line()`。
  `xsdb` 的 `mwr -force` 在 A9 **运行中**就能写这块内存（APU 层写通路可用），
  于是"串口只能出、JTAG 补上进"——命令通道就通了。

实测结论（别再走回头路）：
  * **不需要停核**，也不需要改固件。本工具在 HEAD 的 stock 固件上直接可用。
  * 曾经把失败归因于 D-cache 一致性，是**错的**：banner 里打的
    `SCTLR before=0x08c50078` 说明 C 位（D-cache）本来就是 0。
  * 地址每次编译都会变（.data 里，链接器排），从 banner 的
    `# MB line=0x.. len=0x.. req=0x..` 取，或者用 `--from-capture` 从抓包文件取。

为什么不是"每条命令起一次 xsdb"：
  xsdb 本身是个 Tcl shell，能持续从 stdin 收命令（`echo 'puts hi' | xsdb` 可行）。
  所以这里**只起一个** xsdb 进程，每条命令写几行 Tcl 再等一个 sentinel；
  否则每条命令都要重连 5 s，一条 20 条命令的脚本就白等两分钟。

用法：
    # 一次性：跑几条命令，打印回复（脚本/CI 用这个）
    python tools/jtag_shell.py --from-capture artifacts/logs/cap_XXXXXX.txt --cmd "STAT,MEAS"

    # 从串口抓地址（板子刚复位过、banner 还在）
    python tools/jtag_shell.py --from-banner COM13 --cmd STAT

    # 人工交互（逐条打，边看边决定下一条）
    python tools/jtag_shell.py --from-banner COM13 --stdin

    # 只看要写什么 Tcl，不碰硬件
    python tools/jtag_shell.py --mb-line 0x6820 --mb-len 0x681c --mb-req 0x6818 --cmd STAT --dry-run

退出码：0 每条命令都收到了回复；1 有命令没回复；2 参数/连接问题。
"""
from __future__ import annotations

import argparse
import os
import queue
import re
import subprocess
import sys
import threading
import time

DEFAULT_XSDB = r"D:\vivado\2025.2\Vivado\bin\xsdb.bat"
DEFAULT_PORT = "COM13"
DEFAULT_BAUD = 115200
# 快档：**唯一实测可达**的速率（SCOPE_UART_FAST_BAUD=2 的 CD=6/BAUDGEN=8）。
# 档 1（原计划的 3.456 Mbaud）要 CD=5，而本板 CD 不能小于 6 ⇒ 算术不可达，
# 固件现在把档 1 当档 2 的**废弃别名**：两档都是 1,843,200。
FAST_BAUD = 1843200


def resolve_baud(args):
    """`--fast` / `--baud` 归一：显式 `--baud` 优先，其次 `--fast`，否则缺省 115200。"""
    explicit = getattr(args, "baud", None)
    if explicit is not None:
        return int(explicit)
    return FAST_BAUD if getattr(args, "fast", False) else DEFAULT_BAUD


# 回复判定的"静默阈值"：串口上连续这么久没有新字节，就认为这条命令的输出完了。
# 300 ms 而不是 150：PLCLK/STAT 要连读一串寄存器，首字节可能 200 ms 后才出来，
# 太短会把一条命令的回包切成两半、并让后一条命令的窗口里混进前一条的内容。
QUIESCE_MS = 300
# 单条命令的最长等待（fs_meas 那种窗口是 500 ms，BODE 12 点要几秒，留足）
MAX_WAIT_MS = 20000


def pack_line(cmd: str) -> list[int]:
    """把命令按 32 位小端打包（固件按字节读回字符串，最多 63 B）。"""
    data = cmd.encode("ascii", errors="replace")[:63]
    words: list[int] = []
    for i in range(0, len(data), 4):
        w = 0
        for j, b in enumerate(data[i:i + 4]):
            w |= b << (8 * j)
        words.append(w)
    return words


def build_tcl(cmd: str, line: int, ln: int, req: int, tag: str) -> str:
    """一条命令的 Tcl：先写正文，再写长度，最后写 req=1（顺序有意义）。

    req 必须**最后**写：固件看到 req 非 0 就立刻取走并清 0，正文和长度必须已经
    在那儿了。反过来写就有竞态（取到半条命令）。
    """
    out: list[str] = []
    for i, w in enumerate(pack_line(cmd)):
        out.append("mwr -force 0x%08X 0x%08X" % (line + 4 * i, w))
    out.append("mwr -force 0x%08X 0x%08X" % (ln, len(cmd.encode("ascii", errors="replace"))))
    out.append("mwr -force 0x%08X 0x%08X" % (req, 1))
    out.append('puts "%s"' % tag)
    return "\n".join(out)


def _has_reply(blob: bytes) -> bool:
    """这条命令是否已经产生过"真正的回包"（而不是只有 IDLE 心跳）。

    没有这个判断，"静默 300 ms"可以被一条 IDLE heartbeat 单独满足 —— 固件在
    空闲时每秒左右会打一次 `# IDLE no cmd`，于是慢命令的真回包会被算到下一条
    命令的窗口里，抓包的小节归属整体错位一格。
    """
    if b"\xa5\x5a" in blob:                       # FMT 1 二进制帧的 SOF
        return True
    for line in blob.decode("utf-8", "replace").splitlines():
        s = line.strip()
        if s.startswith("CAP "):                  # FMT 0 文本帧
            return True
        if s.startswith("# ") and "IDLE no cmd" not in s:
            return True
    return False


class JtagLink:
    """一条活的命令通道：一个常驻 xsdb + 一个常驻串口读线程。"""

    def __init__(self, port: str, line: int, ln: int, req: int,
                 xsdb: str = DEFAULT_XSDB, baud: int = DEFAULT_BAUD, verbose: bool = False):
        self.port = port
        self.line = line
        self.ln = ln
        self.req = req
        self.xsdb_path = xsdb
        self.baud = baud
        self.verbose = verbose
        self._ser = None
        self._proc = None
        self._rx = bytearray()
        self._rx_lock = threading.Lock()
        self._ser_stop = threading.Event()
        self._ser_thread = None
        self._out_q: queue.Queue[str] = queue.Queue()
        self._tag_n = 0

    # ---- 生命周期 --------------------------------------------------------
    def start(self) -> None:
        import serial  # type: ignore

        self._ser = serial.Serial(self.port, self.baud, timeout=0.05)
        self._ser_stop.clear()
        self._ser_thread = threading.Thread(target=self._serial_reader, daemon=True)
        self._ser_thread.start()

        self._proc = subprocess.Popen(  # noqa: S603 - fixed local path
            [self.xsdb_path],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, bufsize=1,
        )
        threading.Thread(target=self._xsdb_reader, daemon=True).start()
        # connect 要几百毫秒（起 hw_server 时更久）；失败时 xsdb 会打 Error，
        # 但它不会退出 —— 所以这里只等，不判死，真正判死交给第一条命令的超时。
        self._exec('connect', wait_ms=25000)
        self._exec('targets -set -filter {name =~ "APU*"}', wait_ms=15000)

    def close(self) -> None:
        self._ser_stop.set()
        if self._ser_thread is not None:
            self._ser_thread.join(timeout=1.0)
        if self._ser is not None:
            try:
                self._ser.close()
            except Exception:
                pass
        if self._proc is not None:
            try:
                self._proc.stdin.write("exit\n")
                self._proc.stdin.flush()
            except Exception:
                pass
            try:
                self._proc.wait(timeout=5)
            except Exception:
                self._proc.kill()

    # ---- 线程 ------------------------------------------------------------
    def _serial_reader(self) -> None:
        while not self._ser_stop.is_set():
            try:
                b = self._ser.read(4096)
            except Exception:
                break
            if b:
                with self._rx_lock:
                    self._rx.extend(b)

    def _xsdb_reader(self) -> None:
        assert self._proc is not None and self._proc.stdout is not None
        for line in self._proc.stdout:
            self._out_q.put(line.rstrip("\r\n"))

    # ---- 底层 ------------------------------------------------------------
    def _exec(self, tcl_line: str, wait_ms: int = 10000) -> list[str]:
        """往 xsdb 写一行，等它自己的 sentinel 回来。"""
        self._tag_n += 1
        tag = "XDBG%d" % self._tag_n
        assert self._proc is not None and self._proc.stdin is not None
        self._proc.stdin.write("%s\nputs \"%s\"\n" % (tcl_line, tag))
        self._proc.stdin.flush()
        deadline = time.time() + wait_ms / 1000.0
        seen: list[str] = []
        while time.time() < deadline:
            try:
                line = self._out_q.get(timeout=0.2)
            except queue.Empty:
                continue
            if line.strip() == tag:
                return seen
            seen.append(line)
        raise TimeoutError("xsdb 没回 %s（%.1f s）：%s" % (tag, wait_ms / 1000.0, " | ".join(seen[-4:])))

    def drain(self) -> bytes:
        with self._rx_lock:
            out = bytes(self._rx)
            self._rx.clear()
        return out

    # ---- 一条命令 --------------------------------------------------------
    def send(self, cmd: str, quiesce_ms: int = QUIESCE_MS, max_wait_ms: int = MAX_WAIT_MS) -> bytes:
        """投递一条命令，返回它引起的串口字节。"""
        self.drain()                        # 丢掉投递之前的残留（IDLE 心跳等）
        self._tag_n += 1
        tag = "JCMD%d" % self._tag_n
        tcl = "%s\nputs \"%s\"\n" % (build_tcl(cmd, self.line, self.ln, self.req, tag), tag)
        assert self._proc is not None and self._proc.stdin is not None
        self._proc.stdin.write(tcl)
        self._proc.stdin.flush()

        deadline = time.time() + max_wait_ms / 1000.0
        got_done = False
        while time.time() < deadline:
            try:
                line = self._out_q.get(timeout=0.2)
            except queue.Empty:
                if got_done:
                    break
                continue
            if line.strip() == tag:
                got_done = True
                break
            if self.verbose and ("rror" in line or "WARN" in line):
                print("[xsdb] " + line)
        if not got_done:
            raise TimeoutError("xsdb 没确认 JCMD %r" % cmd)

        # 收串口：等到"至少有一条真正的回包"并且连续 quiesce_ms 没有新字节。
        # 为什么不能只看静默：固件的 housekeeping 会周期性打 `# IDLE no cmd`，
        # 一条 IDLE 就足以让"静默 150 ms"提前成立，把随后才到的真回包（例如
        # PLCLK 要读一串 SLCR 寄存器，首字节可能 200 ms 后才出）漏到下一条命令
        # 的窗口里去 —— 那会让抓包里的小节归属整体错位一格（实测踩到过）。
        started = time.time()
        last_len = 0
        last_change = time.time()
        while time.time() < deadline:
            with self._rx_lock:
                blob = bytes(self._rx)
            n = len(blob)
            if n != last_len:
                last_len = n
                last_change = time.time()
            elif n > 0 and (time.time() - last_change) * 1000.0 >= quiesce_ms and _has_reply(blob):
                break
            elif (time.time() - started) > 30.0:
                break
            time.sleep(0.02)
        return self.drain()


# ---- 地址来源 -------------------------------------------------------------
_BANNER_RE = re.compile(r"MB\s+line=(0x[0-9a-fA-F]+)\s+len=(0x[0-9a-fA-F]+)\s+req=(0x[0-9a-fA-F]+)")


def mb_from_capture(path: str) -> dict:
    """从一份抓包 .txt 里取邮箱地址（banner 那行，utf-8/replace 解码足够）。"""
    with open(path, "rb") as f:
        raw = f.read()
    m = _BANNER_RE.search(raw.decode("utf-8", "replace"))
    if not m:
        raise SystemExit("%s 里没有 '# MB line=.. len=.. req=..'（这份抓包是 v1 之前的固件？）" % path)
    return {"line": int(m.group(1), 16), "len": int(m.group(2), 16), "req": int(m.group(3), 16)}


def mb_from_banner(port: str, timeout: float, baud: int = DEFAULT_BAUD) -> dict:
    import serial  # type: ignore

    ser = serial.Serial(port, baud, timeout=0.2)
    buf = b""
    try:
        deadline = time.time() + timeout
        while time.time() < deadline:
            buf += ser.read(4096)
            m = _BANNER_RE.search(buf)
            if m:
                return {"line": int(m.group(1), 16), "len": int(m.group(2), 16), "req": int(m.group(3), 16)}
    finally:
        ser.close()
    raise SystemExit("banner 里没找到 MB 地址：板子是刚复位的吗？或者用 --from-capture / 手给地址")


def print_reply(data: bytes) -> None:
    if not data:
        print("  <no reply>")
        return
    text = data.decode("utf-8", "replace")
    for line in text.splitlines():
        print("  " + line)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="用 JTAG 邮箱给固件下命令（板子不停、不重烧）")
    ap.add_argument("--cmd", help="一条或多条命令，逗号分隔（顺序执行）")
    ap.add_argument("--stdin", action="store_true", help="从标准输入逐行读命令（交互式）")
    ap.add_argument("--mb-line", type=lambda s: int(s, 0))
    ap.add_argument("--mb-len", type=lambda s: int(s, 0))
    ap.add_argument("--mb-req", type=lambda s: int(s, 0))
    ap.add_argument("--from-capture", metavar="TXT", help="从抓包文件里取地址")
    ap.add_argument("--from-banner", metavar="COM", help="从正在输出的 banner 里取地址")
    ap.add_argument("--banner-timeout", type=float, default=25.0)
    ap.add_argument("--port", default=DEFAULT_PORT)
    ap.add_argument("--baud", type=int, default=None,
                    help="串口波特率：缺省 115200；固件 SCOPE_UART_FAST_BAUD 的档 1 与档 2 "
                         "现在都是 1843200（档 1 是档 2 的废弃别名，原 3.456 M 在 CD≥6 下不可达）。"
                         "快档用 --fast 或 --baud 1843200；显式 --baud 优先")
    ap.add_argument("--fast", action="store_true",
                    help="= --baud 1843200（缺省仍是 115200）")
    ap.add_argument("--xsdb", default=os.environ.get("XSDB") or DEFAULT_XSDB)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args(argv)
    args.baud = resolve_baud(args)

    if args.from_capture:
        mb = mb_from_capture(args.from_capture)
        args.mb_line, args.mb_len, args.mb_req = mb["line"], mb["len"], mb["req"]
    if args.from_banner and not (args.mb_line and args.mb_len and args.mb_req):
        mb = mb_from_banner(args.port if args.from_banner == "auto" else args.from_banner,
                            args.banner_timeout, args.baud)
        args.mb_line, args.mb_len, args.mb_req = mb["line"], mb["len"], mb["req"]

    if not (args.mb_line and args.mb_len and args.mb_req):
        raise SystemExit("需要 --mb-line/--mb-len/--mb-req，或 --from-capture <txt>，或 --from-banner COMx")
    if not args.cmd and not args.stdin:
        raise SystemExit("需要 --cmd \"STAT,MEAS\" 或 --stdin")

    cmds: list[str] = []
    if args.cmd:
        cmds = [c.strip() for c in args.cmd.split(",") if c.strip()]

    if args.dry_run:
        for c in cmds:
            print("# ---- %s" % c)
            print(build_tcl(c, args.mb_line, args.mb_len, args.mb_req, "JCMD1"))
        if not cmds:
            print(build_tcl("<stdin>", args.mb_line, args.mb_len, args.mb_req, "JCMD1"))
        return 0

    print("[jtag] mb line=0x%X len=0x%X req=0x%X port=%s baud=%d" %
          (args.mb_line, args.mb_len, args.mb_req, args.port, args.baud))
    link = JtagLink(args.port, args.mb_line, args.mb_len, args.mb_req,
                    xsdb=args.xsdb, baud=args.baud, verbose=args.verbose)
    failures = 0
    try:
        link.start()
        if args.stdin:
            print("[jtag] 交互模式：一行一条命令，空行退出。")
            while True:
                try:
                    line = input("cmd> ").strip()
                except (EOFError, KeyboardInterrupt):
                    break
                if not line:
                    break
                try:
                    print_reply(link.send(line))
                except TimeoutError as exc:
                    print("[jtag] TIMEOUT %s" % exc)
                    failures += 1
        else:
            for c in cmds:
                print("[%s]" % c)
                try:
                    data = link.send(c)
                except TimeoutError as exc:
                    print("  TIMEOUT %s" % exc)
                    failures += 1
                    continue
                print_reply(data)
                if b"# ERR" in data:
                    print("  (firmware returned ERR for this command)")
    finally:
        link.close()
    print("[jtag] done, %d command(s), %d failure(s)" % (len(cmds), failures))
    return 0 if failures == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
