#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# SPDX-License-Identifier: MIT
"""protocol.py -- 串口协议 v1 的编解码（文本 / CSV / 二进制三档），纯标准库。

对应 SPEC.md §4：

  1. 文本档  `<CMD> [args]\\n`（<=64 B, ASCII），回复以 `# ` 开头，出错 `# ERR <code> <msg>`
  2. CSV 档  `CAP <seq> <n> v0,v1,...,v{n-1}\\n`，值域 0..4095 十进制
  3. 二进制档
        A5 5A | ver(1)=1 | seq(4,LE) | ns(2,LE) | ch(1) | flags(1)
              | payload(ns*2,LE) | crc16(2,LE)
     flags: bit0 包络(MIN-MAX 交错) / bit1 触发帧 / bit2 溢出
     crc16: CCITT-FALSE, init=0xFFFF, poly=0x1021, 覆盖 ver..payload 末尾

本模块不 import Qt、不打开串口、不碰文件系统；被 scope_serial.py / board_flash.py 共用。
自测：`python tools/protocol.py`（返回码 0/1）。
"""

from __future__ import print_function

import struct
import sys

# ---- 常量（与 SPEC §4 一一对应） -------------------------------------------

SOF0 = 0xA5
SOF1 = 0x5A
SOF = b"\xA5\x5A"
FRAME_VER = 0x01

HDR_LEN = 11          # A5 5A ver seq4 ns2 ch1 flags1
CRC_LEN = 2
OVERHEAD = HDR_LEN + CRC_LEN

MAX_NS = 1024         # SPEC：一帧 <=1024 点
MAX_NS_HARD = 4096    # 解析器防御上限（坏长度直接判坏帧，不预分配大内存）

FLAG_ENV = 0x01       # bit0 包络（MIN/MAX 交错）
FLAG_TRIG = 0x02      # bit1 触发帧
FLAG_OVF = 0x04       # bit2 溢出

FS_HW = 115740        # H1: fclk/312 = 36111110/312，写死必须带注释
FCLK = 36111110

MAX_CMD_BYTES = 64    # SPEC §3：命令 <=64 字节
MAX_LINE = 8192       # 文本行防御上限

# ---- 协议细节里两处数字互相矛盾，这里只做"不猜"的处理 ----------------------
# SPEC §4 写 "ENV 1 后每帧 256 对 MIN/MAX（512 字节）"，但 12 bit 采样下
# 256 对 = 512 个 uint16 = 1024 字节，两者不能同时成立。
# 本模块按帧头 ns 字段驱动解析：payload 恒为 ns 个 LE16。
#   - flags.bit0=1 时把 payload 当作交错 (min,max) 对，bin 数 = ns//2；
#   - 所以 ns=256 -> 128 对 / 512 B（对齐 SPEC 的"512 字节"），
#     ns=512 -> 256 对 / 1024 B（对齐 SPEC 的"256 对"）。
# 固件发哪种都能解析，README 里有说明。


class FrameError(Exception):
    """帧解析失败基类。"""


class NeedMoreData(FrameError):
    """缓冲区不足，等更多字节（不是坏帧）。"""


class BadSOF(FrameError):
    """前导不是 A5 5A。"""


class BadLength(FrameError):
    """ns 字段越界或不自洽。"""


class BadCRC(FrameError):
    """CRC 校验失败。"""


# ---- CRC -------------------------------------------------------------------

def crc16_ccitt(data, init=0xFFFF, poly=0x1021):
    """CRC16-CCITT-FALSE（MSB first，无反转，xorout=0）。"""
    crc = init & 0xFFFF
    for byte in bytearray(data):
        crc ^= (byte << 8) & 0xFFFF
        for _ in range(8):
            if crc & 0x8000:
                crc = ((crc << 1) ^ poly) & 0xFFFF
            else:
                crc = (crc << 1) & 0xFFFF
    return crc & 0xFFFF


def bit_reverse16(value):
    """辅助：验证"反射"变体不会被误用（自测用）。"""
    out = 0
    for i in range(16):
        if value & (1 << i):
            out |= 1 << (15 - i)
    return out


# ---- 二进制档 --------------------------------------------------------------

def encode_frame(values, seq=0, ch=0, flags=0, ver=FRAME_VER, env=None, crc=None):
    """把采样值编成二进制帧。

    values : 可迭代 int（0..65535）。ENV 帧时是交错的 min,max,min,max,...
    env    : True/False 强制置/清 FLAG_ENV；None 表示由调用方自己给 flags。
    crc    : 给一个错误 CRC 用于造坏帧（自测/故障注入用）；None 表示正确计算。
    """
    vals = [int(v) & 0xFFFF for v in values]
    ns = len(vals)
    if ns > MAX_NS_HARD:
        raise BadLength("ns=%d 超过上限 %d" % (ns, MAX_NS_HARD))
    if env is True:
        flags |= FLAG_ENV
    elif env is False:
        flags &= ~FLAG_ENV
    payload = struct.pack("<%dH" % ns, *vals) if ns else b""
    body = struct.pack("<B I H B B", ver & 0xFF, seq & 0xFFFFFFFF,
                       ns, ch & 0xFF, flags & 0xFF) + payload
    crc_val = crc16_ccitt(body) if crc is None else (crc & 0xFFFF)
    return SOF + body + struct.pack("<H", crc_val)


def decode_frame(buf, offset=0, max_ns=MAX_NS_HARD, check_crc=True):
    """从 buf[offset:] 解出一帧。

    返回 (frame_dict, consumed_bytes)。数据不足抛 NeedMoreData（调用方保留缓冲区），
    坏帧抛 BadSOF / BadLength / BadCRC（调用方计数并重同步）。
    """
    view = memoryview(buf)
    avail = len(view) - offset
    if avail < 2:
        raise NeedMoreData("need 2 bytes for SOF")
    if view[offset] != SOF0 or view[offset + 1] != SOF1:
        raise BadSOF("expected A5 5A, got %02X %02X" % (view[offset], view[offset + 1]))
    if avail < HDR_LEN:
        raise NeedMoreData("need %d bytes for header" % HDR_LEN)

    ver = view[offset + 2]
    seq = struct.unpack_from("<I", view, offset + 3)[0]
    ns = struct.unpack_from("<H", view, offset + 7)[0]
    ch = view[offset + 9]
    flags = view[offset + 10]
    if ns > max_ns:
        raise BadLength("ns=%d > max %d" % (ns, max_ns))

    total = HDR_LEN + ns * 2 + CRC_LEN
    if avail < total:
        raise NeedMoreData("need %d bytes, have %d" % (total, avail))

    payload = bytes(view[offset + HDR_LEN:offset + HDR_LEN + ns * 2])
    got_crc = struct.unpack_from("<H", view, offset + HDR_LEN + ns * 2)[0]
    want_crc = crc16_ccitt(view[offset + 2:offset + HDR_LEN + ns * 2])
    if check_crc and got_crc != want_crc:
        raise BadCRC("crc got %04X want %04X" % (got_crc, want_crc))

    vals = struct.unpack("<%dH" % ns, payload) if ns else ()
    return {
        "ver": ver,
        "seq": seq,
        "ns": ns,
        "ch": ch,
        "flags": flags,
        "payload": payload,
        "values": list(vals),
        "crc": got_crc,
        "crc_ok": got_crc == want_crc,
        "is_env": bool(flags & FLAG_ENV),
        "is_trigger": bool(flags & FLAG_TRIG),
        "is_overflow": bool(flags & FLAG_OVF),
    }, total


def split_envelope(values):
    """把交错 min,max 序列拆成 (mins, maxs)。奇数长度抛 ValueError。"""
    vals = list(values)
    if len(vals) % 2:
        raise ValueError("包络 payload 长度必须为偶数，实际 %d" % len(vals))
    return vals[0::2], vals[1::2]


# ---- CSV 档 ----------------------------------------------------------------

def csv_frame(seq, values, newline="\n"):
    """`CAP <seq> <n> v0,v1,...` 文本帧。"""
    vals = [int(v) for v in values]
    body = "CAP %d %d %s" % (int(seq), len(vals), ",".join(str(v) for v in vals))
    return body + newline


def parse_csv_frame(line):
    """解析 `CAP <seq> <n> v0,...`；不匹配返回 None。"""
    text = line.strip()
    if not text.upper().startswith("CAP "):
        return None
    parts = text.split(" ", 3)
    if len(parts) < 4:
        return None
    try:
        seq = int(parts[1])
        n = int(parts[2])
        vals = [int(tok) for tok in parts[3].split(",")] if parts[3].strip() else []
    except ValueError:
        return None
    if n != len(vals):
        return {"type": "csv", "ok": False, "seq": seq, "n": n,
                "values": vals, "raw": text,
                "reason": "声明 %d 点，实际 %d 点" % (n, len(vals))}
    return {"type": "csv", "ok": True, "seq": seq, "n": n, "values": vals, "raw": text}


# ---- 文本档 ----------------------------------------------------------------

def build_command(name, *args):
    """拼一条命令（不含换行），并做 SPEC §3 的长度/字符检查。返回 str。"""
    parts = [str(name).strip().upper()] + [str(a) for a in args]
    if not parts[0]:
        raise ValueError("空命令名")
    body = " ".join(parts)
    if len(body) > MAX_CMD_BYTES:
        raise ValueError("命令 %d 字节 > %d 上限: %r" % (len(body), MAX_CMD_BYTES, body))
    try:
        body.encode("ascii")
    except UnicodeEncodeError:
        raise ValueError("命令必须是 ASCII: %r" % body)
    return body


def _smart(text):
    """把 '1024' / '115740' / '0.1.0' 分别转 int / int / str。"""
    t = text.strip()
    if not t:
        return ""
    body = t[1:] if t[0] in "+-" else t
    if body.isdigit():
        try:
            return int(t)
        except ValueError:
            return t
    try:
        return float(t)
    except ValueError:
        return t


def parse_reply(line):
    """解析一行回复（`# ...`）。兼容 `# OK/RATE`、`# ERR`、`# VER`、`# STAT`、`# HELP`。

    返回 dict：{'type':'reply','kind':...,'kv':{...},'args':[...],'raw':...}
    """
    text = line.strip()
    if text.startswith("#"):
        text = text[1:].strip()
    toks = text.split()
    if not toks:
        return {"type": "reply", "kind": "empty", "kv": {}, "args": [], "raw": line.rstrip("\r\n")}
    kind = toks[0].lower()
    kv = {}
    args = []
    for tok in toks[1:]:
        if "=" in tok:
            key, _, val = tok.partition("=")
            if key and val:
                kv[key] = _smart(val)
            else:
                args.append(tok)
        else:
            args.append(tok)
    out = {"type": "reply", "kind": kind, "kv": kv, "args": args,
           "raw": line.rstrip("\r\n")}
    if kind == "ok" and args:
        out["cmd"] = args[0].upper()
        out["values"] = args[1:]
    elif kind == "err":
        code = None
        msg = ""
        if args:
            try:
                code = int(args[0])
                msg = " ".join(args[1:])
            except ValueError:
                msg = " ".join(args)
        out["code"] = code
        out["msg"] = msg
    elif kind == "help":
        out["text"] = text[len(toks[0]):].strip()
    return out


# ---- 流式解析器（三档混流） -------------------------------------------------

class StreamDecoder(object):
    """把串口字节流切成事件：二进制帧 / CSV 帧 / 回复 / 其它文本。

    用法：
        dec = StreamDecoder()
        for ev in dec.feed(chunk):
            ev["type"] in ("frame", "csv", "reply", "text")
    统计：bad_crc（CRC 错）、bad_frames（任何坏帧，含坏长度/坏 CRC）、
          stray_bytes（非帧前导的丢弃字节）、frames、csv_frames、replies。
    """

    def __init__(self, max_line=MAX_LINE, max_ns=MAX_NS_HARD, keep_bad=True):
        self.buf = bytearray()
        self.max_line = int(max_line)
        self.max_ns = int(max_ns)
        self.keep_bad = bool(keep_bad)
        self.frames = 0
        self.csv_frames = 0
        self.replies = 0
        self.bad_crc = 0
        self.bad_frames = 0
        self.stray_bytes = 0
        self.resync_dropped = 0    # 坏帧后到下一个换行/SOF 之间丢掉的字节
        self.bad_samples = []      # 最近若干坏帧描述，便于界面显示
        self.last_error = None
        self._resync = False       # 坏帧后半截垃圾不再当文本上报

    # -- 内部 --
    def _note_bad(self, why):
        self.bad_frames += 1
        self.last_error = why
        if self.keep_bad:
            self.bad_samples.append(why)
            if len(self.bad_samples) > 16:
                del self.bad_samples[0]

    def _flush_text(self, raw):
        line = raw.decode("latin-1")
        line = line.rstrip("\r\n")
        if not line.strip():
            return None
        parsed = parse_csv_frame(line)
        if parsed is not None:
            if parsed.get("ok"):
                self.csv_frames += 1
                return parsed
            self._note_bad("CSV: " + parsed.get("reason", "bad"))
            return {"type": "csv", "ok": False, "seq": parsed.get("seq"),
                    "n": parsed.get("n", 0), "values": parsed.get("values", []),
                    "raw": line, "reason": parsed.get("reason", "")}
        if line.startswith("#"):
            self.replies += 1
            return parse_reply(line)
        return {"type": "text", "text": line}

    def feed(self, data):
        """喂字节，返回本次产生的事件列表。不完整帧留在缓冲区。"""
        events = []
        if data:
            self.buf.extend(bytearray(data))
        pos = 0
        while True:
            n = len(self.buf)
            if pos >= n:
                break

            if self.buf[pos] == SOF0:
                if pos + 1 >= n:
                    break                       # 等第二个 SOF 字节
                if self.buf[pos + 1] != SOF1:
                    self.stray_bytes += 1        # 孤立的 0xA5，跳过
                    pos += 1
                    continue
                try:
                    frame, consumed = decode_frame(self.buf, pos, max_ns=self.max_ns)
                except NeedMoreData:
                    break
                except BadCRC as exc:
                    self.bad_crc += 1
                    self._note_bad("CRC: %s" % exc)
                    pos += 2                    # 跳过两个 SOF 字节再找下一帧
                    self._resync = True         # 半截垃圾不当文本上报
                    continue
                except FrameError as exc:
                    self._note_bad("%s: %s" % (type(exc).__name__, exc))
                    pos += 1
                    continue
                self.frames += 1
                self._resync = False
                events.append({"type": "frame", "frame": frame})
                pos += consumed
                continue

            # 文本：到下一个 '\n' 为止；但若先遇到二进制 SOF，就在 SOF 处截断
            nl = self.buf.find(b"\n", pos)
            sof = self.buf.find(SOF, pos)
            if sof != -1 and (nl < 0 or sof < nl):
                stop = sof
            else:
                stop = nl
            if stop < 0:
                if n - pos > self.max_line:
                    self._note_bad("文本行超过 %d 字节，丢弃" % self.max_line)
                    pos = n
                break
            raw = bytes(self.buf[pos:stop])
            pos = stop + 1 if stop == nl else stop
            if self._resync:
                self.resync_dropped += len(raw)
                if stop == nl:
                    self._resync = False
                continue
            ev = self._flush_text(raw) if raw else None
            if ev is not None:
                events.append(ev)

        if pos:
            del self.buf[:pos]
        if len(self.buf) > 4 * (self.max_line + MAX_NS_HARD * 2):
            # 极端情况：只有半截噪声。保留尾部，防止无界增长。
            self.stray_bytes += len(self.buf) - 4096
            del self.buf[:-4096]
        return events

    def reset(self):
        self.buf = bytearray()


# ---- 自测 ------------------------------------------------------------------

def _selftest():
    """纯逻辑自测：CRC 已知向量、编解码往返、三档解析、坏帧计数。返回 0/1。"""
    fails = []

    def check(name, cond, detail=""):
        if cond:
            print("[PASS] %-40s %s" % (name, detail))
        else:
            print("[FAIL] %-40s %s" % (name, detail))
            fails.append(name)

    # 1. CRC 已知向量：CCITT-FALSE("123456789") == 0x29B1
    crc = crc16_ccitt(b"123456789")
    check("crc16_ccitt 已知向量 0x29B1", crc == 0x29B1, "got 0x%04X" % crc)
    check("crc16_ccitt 空串 0xFFFF", crc16_ccitt(b"") == 0xFFFF)

    # 2. 编解码往返（含边界值 0 / 4095 / 65535）
    vals = [0, 1, 2048, 4095, 65535] + list(range(0, 200))
    raw = encode_frame(vals, seq=0x12345678, ch=2, flags=FLAG_TRIG)
    frame, consumed = decode_frame(raw)
    check("二进制帧往返 seq/ns/ch/flags",
          consumed == len(raw) and frame["seq"] == 0x12345678 and frame["ns"] == len(vals)
          and frame["ch"] == 2 and frame["is_trigger"],
          "consumed=%d/%d seq=0x%08X ns=%d" % (consumed, len(raw), frame["seq"], frame["ns"]))
    check("二进制帧往返 payload", frame["values"] == vals and frame["crc_ok"])

    # 3. 分片喂入：一次一字节也必须解出同一帧
    dec = StreamDecoder()
    got = []
    for i in range(len(raw)):
        got.extend(dec.feed(raw[i:i + 1]))
    check("逐字节分片解析", len(got) == 1 and got[0]["frame"]["values"] == vals,
          "events=%d bad=%d" % (len(got), dec.bad_frames))

    # 4. 截断 -> NeedMoreData，不当作坏帧
    truncated = raw[:-1]
    dec = StreamDecoder()
    ev = dec.feed(truncated)
    check("截断帧判定 NeedMoreData", ev == [] and dec.bad_frames == 0, "events=%d" % len(ev))

    # 5. 坏 CRC 被计数、且能重同步到下一帧（半截垃圾不上报为文本）
    bad = bytearray(encode_frame([7] * 8, seq=1))
    bad[-1] ^= 0xFF
    dec = StreamDecoder()
    ev = dec.feed(bytes(bad) + encode_frame([9] * 8, seq=2))
    check("坏 CRC 计数 + 重同步", dec.bad_crc == 1 and len(ev) == 1
          and ev[0]["type"] == "frame" and ev[0]["frame"]["seq"] == 2,
          "bad_crc=%d events=%d resync_dropped=%d"
          % (dec.bad_crc, len(ev), dec.resync_dropped))

    # 6. 坏长度 ns=9999 -> BadLength，计数
    junk = bytearray(encode_frame([1] * 4, seq=3))
    junk[7:9] = struct.pack("<H", 9999)
    dec = StreamDecoder()
    dec.feed(bytes(junk))
    check("ns 越界判坏帧", dec.bad_frames >= 1, "bad_frames=%d" % dec.bad_frames)

    # 7. 包络拆分
    env_vals = []
    for i in range(64):
        env_vals += [i, 100 + i]
    env_raw = encode_frame(env_vals, seq=7, env=True)
    env_frame, _ = decode_frame(env_raw)
    mins, maxs = split_envelope(env_frame["values"])
    check("包络帧 flag/拆分", env_frame["is_env"] and len(mins) == 64
          and mins[0] == 0 and maxs[-1] == 163 and env_frame["ns"] == 128,
          "pairs=%d ns=%d" % (len(mins), env_frame["ns"]))
    try:
        split_envelope([1, 2, 3])
        odd_ok = False
    except ValueError:
        odd_ok = True
    check("包络奇数长度报错", odd_ok)

    # 8. CSV 档
    line = csv_frame(42, [0, 1, 4095])
    check("csv_frame 格式", line == "CAP 42 3 0,1,4095\n", repr(line))
    parsed = parse_csv_frame(line)
    check("parse_csv_frame 往返", parsed and parsed["seq"] == 42 and parsed["values"] == [0, 1, 4095])
    dec = StreamDecoder()
    ev = dec.feed(line.encode("ascii"))
    check("流解析 CSV", len(ev) == 1 and ev[0]["type"] == "csv" and dec.csv_frames == 1)

    # 9. 文本档回复
    r = parse_reply("# OK RATE 2 fs=57870")
    check("parse_reply OK", r["kind"] == "ok" and r["cmd"] == "RATE"
          and r["kv"].get("fs") == 57870, str(r["kv"]))
    r = parse_reply("# ERR 3 bad arg")
    check("parse_reply ERR", r["kind"] == "err" and r["code"] == 3 and r["msg"] == "bad arg")
    r = parse_reply("# VER fw=0.1.0 bit=b0 xdc=v1")
    check("parse_reply VER（0.1.0 保持字符串）",
          r["kind"] == "ver" and r["kv"].get("fw") == "0.1.0" and r["kv"].get("bit") == "b0",
          str(r["kv"]))
    r = parse_reply("# STAT fclk=36111110 fs=115740 rate=1 ns=1024 run=1")
    check("parse_reply STAT", r["kv"].get("fclk") == 36111110 and r["kv"].get("ns") == 1024)

    # 10. 命令构造与长度保护
    check("build_command", build_command("rate", 2) == "RATE 2")
    try:
        build_command("NS " + "1" * 80)
        too_long_ok = False
    except ValueError:
        too_long_ok = True
    check("命令 >64 字节被拒", too_long_ok)

    # 11. 混流：文本 + 帧 + csv 交错
    dec = StreamDecoder()
    blob = (b"# OK TRG 1\n" + encode_frame([5, 6], seq=9)
            + csv_frame(10, [1, 2, 3]).encode("ascii")
            + encode_frame([7], seq=11))
    ev = dec.feed(blob)
    kinds = [e["type"] for e in ev]
    check("三档混流", kinds == ["reply", "frame", "csv", "frame"], str(kinds))

    print("-" * 66)
    if fails:
        print("protocol.py 自测失败 %d 项：%s" % (len(fails), ", ".join(fails)))
        return 1
    print("protocol.py 自测全部通过")
    return 0


def force_utf8_stdio():
    """Windows 控制台默认 cp936，会把中文日志打成乱码；统一改 UTF-8 输出。"""
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except (AttributeError, ValueError):
            pass


if __name__ == "__main__":
    force_utf8_stdio()
    sys.exit(_selftest())
