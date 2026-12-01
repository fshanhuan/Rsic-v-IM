#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# SPDX-License-Identifier: MIT
"""protocol.py -- 串口协议 v1 的编解码（文本 / CSV / 二进制四档），纯标准库。

对应 SPEC.md §4 与 docs/协议_v1.md §3：

  1. 文本档  `<CMD> [args]\\n`（<=64 B, ASCII），回复以 `# ` 开头，出错 `# ERR <code> <msg>`
  2. CSV 档  `CAP <seq> <n> v0,v1,...,v{n-1}\\n`，值域 0..4095 十进制
  3. 二进制档（FMT 1）
        A5 5A | ver(1)=1 | seq(4,LE) | ns(2,LE) | ch(1) | flags(1)
              | payload(ns*2,LE) | crc16(2,LE)
     flags: bit0 包络(MIN-MAX 交错) / bit1 触发帧 / bit2 溢出
     crc16: CCITT-FALSE, init=0xFFFF, poly=0x1021, 覆盖 ver..payload 末尾
  4. 二进制档新两档（v3.3 / W1 链路，docs/协议_v1.md §3.5/§3.6）：
        FMT 2  flags.bit3=1  payload = ceil(12*ns/8) 字节，12 bit **LSB-first** 打包
        FMT 3  flags.bit4=1  payload = RVZ-v1 压缩流（4*len 字节，长度自带）
        两档的 ns 字段都仍是**样本数**（1024），CRC16 的位置随 payload 长度移动。

本模块不 import Qt、不打开串口、不碰文件系统；被 scope_serial.py / board_flash.py 共用。
自测：`python tools/protocol.py`（返回码 0/1）。
"""

from __future__ import print_function

import hashlib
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
FLAG_PACK12 = 0x08    # bit3 FMT 2：payload 是 12 bit LSB-first 打包
FLAG_RVZ = 0x10       # bit4 FMT 3：payload 是 RVZ-v1 压缩流

# RVZ-v1（规格 §4，三边逐位一致）
RVZ_MAGIC = b"RZ"     # 0x52 0x5A
RVZ_VERSION = 0x01
RVZ_BLOCKS = 32
RVZ_BLOCK_LEN = 32
RVZ_W_MAX = 14
RVZ_NS = 1024
RVZ_HDR_LEN = 8       # "RZ" ver blocks N(2) reserved(2)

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


class RvzError(FrameError):
    """RVZ-v1 流不成立。`code` = 规格 §4 的五个负码（与固件 rvz_decode 逐条对应）：
      -1 魔数（不是 'R''Z'）   -2 版本（!= 1）   -3 块数（!= 32）
      -4 长度（头太短 / N != 1024 / 某块负载越界）
      -5 块位宽（w > 14）
    与固件不同的是：**Python 侧也会在"帧边界"用这些码**（FMT 3 的 payload 长度
    是自描述的，解析它的时候就要先验魔数/版本/块数/位宽，见 rvz_payload_size()）。
    """

    NAMES = {-1: "magic", -2: "version", -3: "blocks", -4: "length", -5: "width"}

    def __init__(self, code, detail=""):
        self.code = int(code)
        msg = "rvz err %d (%s)" % (self.code, self.NAMES.get(self.code, "?"))
        if detail:
            msg += ": " + detail
        FrameError.__init__(self, msg)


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


def crc32_ieee(data):
    """CRC-32/ISO-HDLC（反射，poly=0xEDB88320，init/xorout 全 F，即 zlib.crc32）。"""
    crc = 0xFFFFFFFF
    for byte in bytearray(data):
        crc ^= byte
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ 0xEDB88320
            else:
                crc >>= 1
    return (~crc) & 0xFFFFFFFF


# ---- FMT 2：12 bit LSB-first 打包（docs/协议_v1.md §3.5）---------------------
# 位流 = v0 | v1<<12 | v2<<24 | ...；1024 点 ⇒ 1536 B。没有差分、没有 RLE：
# 这一档的全部价值是"1.5 B/样本 + 解码是纯移位 + 不依赖 W7 位流"。

def pack12(values):
    """把 12 位样本序列按 LSB-first 紧打包成字节串（固件 frame_bin_pack12 的镜像）。"""
    acc = 0
    nbits = 0
    out = bytearray()
    for value in values:
        acc |= (int(value) & 0xFFF) << nbits
        nbits += 12
        while nbits >= 8:
            out.append(acc & 0xFF)
            acc >>= 8
            nbits -= 8
    if nbits:
        out.append(acc & 0xFF)
    return bytes(out)


def unpack12(payload, ns):
    """pack12 的逆变换；返回 ns 个 0..4095 的样本。长度不对抛 BadLength。"""
    ns = int(ns)
    if ns < 0:
        raise BadLength("ns=%d < 0" % ns)
    need = (ns * 12 + 7) // 8
    if len(payload) < need:
        raise BadLength("FMT2 payload %d B < need %d B for ns=%d"
                        % (len(payload), need, ns))
    if ns == 0:
        return []
    chunk = int.from_bytes(bytes(payload[:need]), "little")
    return [(chunk >> (i * 12)) & 0xFFF for i in range(ns)]


# ---- FMT 3：RVZ-v1（docs/规格_W7软核压缩.md §4，位精确）---------------------
# 字节流：
#   b0..b1  "RZ"      b2 ver=1      b3 blocks=0x20
#   b4..b5  N=1024 小端              b6..b7 reserved=0
#   32 个块：1 字节 w（0..14）+ 4*w 字节（32 个残差，各 w 位，LSB-first）
# 残差：i==0  r=v[0]；i==1  r=zz(v1-v0)；i>=2  p=2*v[i-1]-v[i-2]; r=zz(v[i]-p)
# 注意 8+32+4*sum(w) 天然是 4 的倍数，所以"末尾补零到 4 字节对齐"实际上从不补。

def rvz_zz(d):
    """zig-zag 正变换：d>=0 → 2d，d<0 → -2d-1。"""
    d = int(d)
    return 2 * d if d >= 0 else (-2 * d - 1)


def rvz_unzz(r):
    """zig-zag 逆变换（与固件 rvz_unzz 逐位一致）。"""
    r = int(r)
    return -(r + 1) // 2 if (r & 1) else (r >> 1)


def rvz_residual(values, i):
    """第 i 个样本（**全局**样本号）的残差 r。"""
    if i == 0:
        return int(values[0]) & 0xFFF
    if i == 1:
        return rvz_zz((int(values[1]) & 0xFFF) - (int(values[0]) & 0xFFF))
    p = 2 * int(values[i - 1]) - int(values[i - 2])
    return rvz_zz((int(values[i]) & 0xFFF) - p)


def rvz_encode(values):
    """RVZ-v1 参考编码器（与固件 SCOPE_HOST_TEST 的 rvz_encode 逐字节一致）。

    只在主机自测/假软核里用；板子上编码是 W7 软核的活。
    """
    vals = [int(v) & 0xFFF for v in values]
    if len(vals) != RVZ_NS:
        raise BadLength("RVZ 要求 %d 点，实际 %d" % (RVZ_NS, len(vals)))
    out = bytearray(RVZ_MAGIC)
    out.append(RVZ_VERSION)
    out.append(RVZ_BLOCKS)
    out += struct.pack("<H", RVZ_NS)
    out += b"\x00\x00"
    for b in range(RVZ_BLOCKS):
        rs = []
        maxr = 0
        for j in range(RVZ_BLOCK_LEN):
            r = rvz_residual(vals, b * RVZ_BLOCK_LEN + j)
            rs.append(r)
            if r > maxr:
                maxr = r
        w = maxr.bit_length()          # 0 位当且仅当整块残差全 0
        if w > RVZ_W_MAX:
            raise RvzError(-5, "w=%d" % w)
        out.append(w)
        chunk = 0
        for j, r in enumerate(rs):
            chunk |= r << (j * w)
        out += chunk.to_bytes(4 * w, "little")
    return bytes(out)


def rvz_payload_size(buf, offset=0):
    """按 RVZ-v1 的自描述结构算出 payload 总字节数（帧边界解析用）。

    FMT 3 的帧头**没有** payload 长度字段（ns 仍是样本数），所以接收侧必须先
    解析压缩流自己的 8 字节头 + 32 个块头才知道 CRC16 落在哪。这也是本格式
    能"零额外开销"的原因：长度信息本来就在流里。
    数据不够抛 NeedMoreData；流头不成立抛 RvzError(-1..-5)。
    """
    view = memoryview(buf)
    avail = len(view) - offset
    if avail < RVZ_HDR_LEN:
        raise NeedMoreData("need %d bytes for RVZ header" % RVZ_HDR_LEN)
    if view[offset] != RVZ_MAGIC[0] or view[offset + 1] != RVZ_MAGIC[1]:
        raise RvzError(-1, "got %02X %02X" % (view[offset], view[offset + 1]))
    if view[offset + 2] != RVZ_VERSION:
        raise RvzError(-2, "ver %d" % view[offset + 2])
    if view[offset + 3] != RVZ_BLOCKS:
        raise RvzError(-3, "blocks %d" % view[offset + 3])
    n = view[offset + 4] | (view[offset + 5] << 8)
    if n != RVZ_NS:
        raise RvzError(-4, "N=%d != %d" % (n, RVZ_NS))
    pos = offset + RVZ_HDR_LEN
    for _ in range(RVZ_BLOCKS):
        if pos + 1 > len(view):
            raise NeedMoreData("need 1 byte for block width")
        w = view[pos]
        pos += 1
        if w > RVZ_W_MAX:
            raise RvzError(-5, "w=%d" % w)
        if pos + 4 * w > len(view):
            raise NeedMoreData("need %d bytes for block payload" % (4 * w))
        pos += 4 * w
    total = pos - offset
    total = (total + 3) & ~3        # 与固件编码器的"补零到 4 字节"一致（恒等）
    if offset + total > len(view):
        raise NeedMoreData("need %d bytes for RVZ padding" % (offset + total))
    return total


def rvz_decode(payload, n=RVZ_NS):
    """RVZ-v1 解码：payload 是整条压缩流（含 8 字节头），返回 n 个 12 位样本。

    严格照规格 §4：任何一条不成立都抛 RvzError，不做"尽量解码"。
    """
    buf = bytes(payload)
    if len(buf) < RVZ_HDR_LEN:
        raise RvzError(-4, "stream %d B < %d B header" % (len(buf), RVZ_HDR_LEN))
    if buf[0:2] != RVZ_MAGIC:
        raise RvzError(-1, "got %02X %02X" % (buf[0], buf[1]))
    if buf[2] != RVZ_VERSION:
        raise RvzError(-2, "ver %d" % buf[2])
    if buf[3] != RVZ_BLOCKS:
        raise RvzError(-3, "blocks %d" % buf[3])
    nstream = buf[4] | (buf[5] << 8)
    if nstream != n:
        raise RvzError(-4, "N=%d != %d" % (nstream, n))

    out = [0] * n
    pos = RVZ_HDR_LEN
    for b in range(RVZ_BLOCKS):
        if pos >= len(buf):
            raise RvzError(-4, "block %d header missing" % b)
        w = buf[pos]
        pos += 1
        if w > RVZ_W_MAX:
            raise RvzError(-5, "block %d w=%d" % (b, w))
        if pos + 4 * w > len(buf):
            raise RvzError(-4, "block %d payload %d B over stream"
                           % (b, 4 * w))
        chunk = int.from_bytes(buf[pos:pos + 4 * w], "little") if w else 0
        mask = (1 << w) - 1
        for j in range(RVZ_BLOCK_LEN):
            i = b * RVZ_BLOCK_LEN + j
            if i >= n:
                break
            r = (chunk >> (j * w)) & mask if w else 0
            if i == 0:
                out[0] = r & 0xFFF
            elif i == 1:
                out[1] = (out[0] + rvz_unzz(r)) & 0xFFF
            else:
                p = 2 * out[i - 1] - out[i - 2]
                out[i] = (p + rvz_unzz(r)) & 0xFFF
        pos += 4 * w
    return out


# ---- 二进制档 --------------------------------------------------------------

def encode_frame(values, seq=0, ch=0, flags=0, ver=FRAME_VER, env=None, crc=None,
                 encoding="raw"):
    """把采样值编成二进制帧（**主机侧**用；板子上的固件是另一份实现）。

    values : 可迭代 int（0..4095）。ENV 帧时是交错的 min,max,min,max,...
    env    : True/False 强制置/清 FLAG_ENV；None 表示由调用方自己给 flags。
    crc    : 给一个错误 CRC 用于造坏帧（自测/故障注入用）；None 表示正确计算。
    encoding: "raw"（FMT 1，LE16，缺省）/ "pack12"（FMT 2）/ "rvz"（FMT 3）。
              后两档会按契约置上 FLAG_PACK12/FLAG_RVZ 并清掉 FLAG_ENV。
    """
    if encoding == "rvz":
        vals = [int(v) & 0x0FFF for v in values]
        ns = len(vals)
        payload = rvz_encode(vals)
        flags |= FLAG_RVZ
        flags &= ~FLAG_ENV
    elif encoding == "pack12":
        vals = [int(v) & 0x0FFF for v in values]
        ns = len(vals)
        payload = pack12(vals)
        flags |= FLAG_PACK12
        flags &= ~FLAG_ENV
    else:
        vals = [int(v) & 0xFFFF for v in values]
        ns = len(vals)
        if env is True:
            flags |= FLAG_ENV
        elif env is False:
            flags &= ~FLAG_ENV
        payload = struct.pack("<%dH" % ns, *vals) if ns else b""
    if ns > MAX_NS_HARD:
        raise BadLength("ns=%d 超过上限 %d" % (ns, MAX_NS_HARD))
    body = struct.pack("<B I H B B", ver & 0xFF, seq & 0xFFFFFFFF,
                       ns, ch & 0xFF, flags & 0xFF) + payload
    crc_val = crc16_ccitt(body) if crc is None else (crc & 0xFFFF)
    return SOF + body + struct.pack("<H", crc_val)


def decode_frame(buf, offset=0, max_ns=MAX_NS_HARD, check_crc=True):
    """从 buf[offset:] 解出一帧。

    返回 (frame_dict, consumed_bytes)。数据不足抛 NeedMoreData（调用方保留缓冲区），
    坏帧抛 BadSOF / BadLength / BadCRC / RvzError（调用方计数并重同步）。
    frame_dict 里 values 已经是**解码后的 12 位样本**：FMT 1/ENV 是 LE16 直接读，
    FMT 2 是 12 bit 解包，FMT 3 是 RVZ 解压（1024 点）。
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

    is_env = bool(flags & FLAG_ENV)
    is_pack12 = bool(flags & FLAG_PACK12)
    is_rvz = bool(flags & FLAG_RVZ)
    if is_env and (is_pack12 or is_rvz):
        # 包络帧永远是 LE16（协议 §3.2/§3.5）：帧型位与 bit0 同时出现就是坏帧。
        raise BadLength("ENV 与 PACK12/RVZ 互斥 (flags=0x%02X)" % flags)
    if is_rvz:
        if ns != RVZ_NS:
            raise BadLength("RVZ 帧的 ns 必须是 %d，实际 %d" % (RVZ_NS, ns))
        # 长度自描述：解析 8 字节头 + 32 个块头才知道 CRC16 在哪。
        plen = rvz_payload_size(view, offset + HDR_LEN)
    elif is_pack12:
        plen = (ns * 12 + 7) // 8
    else:
        plen = ns * 2

    total = HDR_LEN + plen + CRC_LEN
    if avail < total:
        raise NeedMoreData("need %d bytes, have %d" % (total, avail))

    payload = bytes(view[offset + HDR_LEN:offset + HDR_LEN + plen])
    got_crc = struct.unpack_from("<H", view, offset + HDR_LEN + plen)[0]
    want_crc = crc16_ccitt(view[offset + 2:offset + HDR_LEN + plen])
    if check_crc and got_crc != want_crc:
        raise BadCRC("crc got %04X want %04X" % (got_crc, want_crc))

    if is_rvz:
        values = rvz_decode(payload)          # 坏流抛 RvzError(-1..-5)
        encoding = "rvz"
    elif is_pack12:
        values = unpack12(payload, ns)
        encoding = "pack12"
    else:
        values = list(struct.unpack("<%dH" % ns, payload)) if ns else ()
        encoding = "env" if is_env else "raw"
    return {
        "ver": ver,
        "seq": seq,
        "ns": ns,
        "ch": ch,
        "flags": flags,
        "payload": payload,
        "payload_len": plen,
        "encoding": encoding,
        "values": list(values),
        "crc": got_crc,
        "crc_ok": got_crc == want_crc,
        "is_env": is_env,
        "is_trigger": bool(flags & FLAG_TRIG),
        "is_overflow": bool(flags & FLAG_OVF),
        "is_pack12": is_pack12,
        "is_rvz": is_rvz,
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

    # ------------------------------------------------------------------
    # v3.3（W1 链路）：FMT 2（12 bit 打包）+ FMT 3（RVZ-v1 压缩流）
    # 判据分三层：
    #   ① 纯编码：pack12 的位序/长度/往返（§3.5）；
    #   ② RVZ：规格 §9 的 5 组向量 —— **len + CRC32 + SHA256 三把锁**。
    #      前两把由固件的 C 参考编码器打印/核对（sim/zip_vectors.txt 与
    #      SCOPE_HOST_TEST 的 `name len crc32hex` 逐行一致），SHA256 是本轮
    #      从 **C 实现**的字节流取回后写死在这里的逐字节锚点（Python 自己改坏了
    #      一定对不上）；
    #   ③ 成帧：两条新档过 StreamDecoder 解出来必须逐点等于原样本，且 FMT 3
    #      的帧边界靠压缩流自描述（后面紧跟文本行也能正确切分）。
    # ------------------------------------------------------------------
    check("crc32_ieee 已知向量 0xCBF43926", crc32_ieee(b"123456789") == 0xCBF43926,
          "got 0x%08X" % crc32_ieee(b"123456789"))

    check("FMT2 pack12 位序（0xABC,0x123,0x456 -> bc 3a 12 56 04）",
          pack12([0xABC, 0x123, 0x456]) == b"\xbc\x3a\x12\x56\x04",
          pack12([0xABC, 0x123, 0x456]).hex())

    def _lcg_samples(seed=1664525, n=RVZ_NS):
        out = []
        s = seed
        for _ in range(n):
            s = (s * 1103515245 + 12345) & 0xFFFFFFFF
            out.append((s >> 16) & 0xFFF)
        return out

    samples = _lcg_samples()
    packed = pack12(samples)
    check("FMT2 pack12 1024 点 = 1536 B", len(packed) == 1536, "len=%d" % len(packed))
    check("FMT2 unpack12 往返 1024 点", unpack12(packed, RVZ_NS) == samples)
    try:
        unpack12(packed[:-1], RVZ_NS)
        short_ok = False
    except BadLength:
        short_ok = True
    check("FMT2 载荷短 1 字节 -> BadLength", short_ok)

    def vec_ramp():
        return [(i * 4) & 0xFFF for i in range(RVZ_NS)]

    def vec_square():
        return [200 if i < 512 else 3800 for i in range(RVZ_NS)]

    def vec_tri100():
        out = []
        for i in range(RVZ_NS):
            t = i % 100
            h = t if t < 50 else (100 - t)
            out.append(200 + (3600 * h) // 50)
        return out

    def vec_lcg():
        return _lcg_samples()

    def vec_dc():
        return [2048] * RVZ_NS

    # (名字, 生成函数, 期望字节数, 期望 CRC32, 期望 SHA256)
    #   前两列来自规格 §9 / sim/zip_vectors.txt（C 参考编码器落盘的那一份）；
    #   SHA256 是本轮把固件 SCOPE_HOST_TEST 里的 C 参考编码器**原样抽出来单独
    #   编译**、对同一批向量打出的字节流的摘要（5 组全部逐字节等于本文件的
    #   rvz_encode 输出，见交付报告）。它把"Python 实现"钉死在 C 实现的字节上：
    #   改坏一个位/一个字节序，长度和 CRC32 也许还过，SHA256 一定不过。
    vectors = [
        ("ramp", vec_ramp, 56, 0xAD98D5F5,
         "a2eccb1b778518981c2eef40774fc79c1ddd2c078074f4b56b75da438dbb28d7"),
        ("square", vec_square, 124, 0xA4A89023,
         "83200a718190d13684b069220e1dbca95098532010c2b358b7bb70b4a5ce13d2"),
        ("tri100", vec_tri100, 792, 0x102A4043,
         "16079eb81b562188087d2d2a0459f6e0c759415c19e363441ff7584b3738e62e"),
        ("lcg", vec_lcg, 1832, 0x2D4F9732,
         "d30546979e19f5ccbe2171689898e543878d556dfaa35cd64347f93d6d45c612"),
        ("dc", vec_dc, 88, 0xC1960BAC,
         "35fc77557dd2d1cb7b1dfcc86e4215f13b5586a4051ac91652fdee040c435600"),
    ]
    for name, gen, want_len, want_crc, want_sha in vectors:
        src = gen()
        stream = rvz_encode(src)
        got_crc = crc32_ieee(stream)
        detail = "len=%d crc=%08x" % (len(stream), got_crc)
        ok = ((len(stream) == want_len) and (got_crc == want_crc)
              and (hashlib.sha256(stream).hexdigest() == want_sha))
        check("RVZ 向量 %-6s（§9 len+CRC32+SHA256）" % name, ok, detail)
        check("RVZ 向量 %-6s 编码->解码往返" % name, rvz_decode(stream) == src)
        # 同一批确定性向量再走一遍 **FMT 2** 的打包/解包（往返必须逐点还原）：
        # 12 bit 打包不依赖 RVZ，错了就是位序错，这里能立刻看出来。
        check("FMT2 向量 %-6s 打包->解包往返" % name,
              unpack12(pack12(src), RVZ_NS) == src)
    rnd = _lcg_samples(seed=22695477)      # 另一条 LCG 序列：随机向量往返
    check("FMT2 随机向量打包->解包往返", unpack12(pack12(rnd), RVZ_NS) == rnd)
    check("RVZ 流头 8 字节 = 52 5A 01 20 00 04 00 00",
          rvz_encode(vec_dc())[:8] == b"\x52\x5a\x01\x20\x00\x04\x00\x00")

    # 解码器的 5 个负码（与固件 rvz_decode 的 -1..-5 逐条对应）
    good = bytearray(rvz_encode(vec_ramp()))
    codes = []
    bad_magic = bytearray(good); bad_magic[0] = 0x00
    bad_ver = bytearray(good); bad_ver[2] = 0x02
    bad_blocks = bytearray(good); bad_blocks[3] = 0x1F
    bad_n = bytearray(good); bad_n[4] = 0x00; bad_n[5] = 0x02
    bad_w = bytearray(good[:8]); bad_w.append(0x0F)   # 第一块 w=15
    for blob_, tag in ((bad_magic, "magic"), (bad_ver, "version"),
                       (bad_blocks, "blocks"), (bad_n, "len"), (bad_w, "width")):
        try:
            rvz_decode(bytes(blob_))
            codes.append(0)
        except RvzError as exc:
            codes.append(exc.code)
    check("RVZ 解码负码 -1..-5", codes == [-1, -2, -3, -4, -5], str(codes))

    # 长度自描述：正好等于编码器给出的字节数；截断 -> NeedMoreData
    stream = rvz_encode(vec_square())
    size_ok = rvz_payload_size(stream) == len(stream)
    trunc_ok = False
    try:
        rvz_payload_size(stream[:-1])
    except NeedMoreData:
        trunc_ok = True
    check("RVZ 长度自描述（size==len，截断->NeedMoreData）", size_ok and trunc_ok)

    # FMT 2 成帧 + 流解析
    f2 = encode_frame(samples, seq=21, encoding="pack12")
    frame2, used2 = decode_frame(f2)
    check("FMT2 帧解码（1536 B payload / 1024 点）",
          used2 == len(f2) and frame2["is_pack12"] and not frame2["is_rvz"]
          and frame2["ns"] == RVZ_NS and frame2["values"] == samples
          and frame2["payload_len"] == 1536,
          "len=%d used=%d" % (len(f2), used2))

    # FMT 3 成帧 + 流解析（后面紧跟一条文本行：证明帧边界靠流自描述切对）
    f3 = encode_frame(samples, seq=22, encoding="rvz")
    dec = StreamDecoder()
    ev = dec.feed(f3 + b"# OK STAT\n")
    kinds = [e["type"] for e in ev]
    check("FMT3 帧解码 + 紧跟文本仍能切分",
          kinds == ["frame", "reply"] and ev[0]["frame"]["values"] == samples
          and ev[0]["frame"]["is_rvz"] and ev[0]["frame"]["ns"] == RVZ_NS,
          "kinds=%s payload=%d" % (kinds, ev[0]["frame"]["payload_len"]
                                   if ev else -1))
    check("FMT3 帧长 = 13 + 4*len", len(f3) == OVERHEAD + len(rvz_encode(samples)))

    # ENV 与帧型位互斥：同时出现必须判坏帧（而不是猜一个宽度）
    clash = bytearray(encode_frame([1, 2, 3, 4], seq=23, env=True))
    clash[10] = clash[10] | FLAG_PACK12
    clash_body = bytearray(clash)
    # 重新算 CRC，让"坏"只来自 flag 冲突而不是 CRC
    clash_body[-2:] = struct.pack("<H", crc16_ccitt(clash_body[2:-2]))
    dec = StreamDecoder()
    dec.feed(bytes(clash_body))
    check("ENV+PACK12 同时置位 -> 坏帧", dec.bad_frames >= 1,
          "bad_frames=%d" % dec.bad_frames)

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
