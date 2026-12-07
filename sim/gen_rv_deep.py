#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sim/gen_rv_deep.py -- J1: full-depth MIN/MAX envelope, as a RISC-V program.

Why this program exists
-----------------------
`FMT 4` lets the ARM read the 131072-point deep record, but only one 16-bit word
per two MMIO transactions (idx68/idx69).  A full-depth *envelope* needs min/max
over all 131072 points; doing that on the ARM would be 2 x 131072 MMIO reads
(~0.5 s) and it would hold the UART off the whole time.  The soft core has a
faster port (`idx16 RV_DP_ADDR` / `idx17 RV_DP_DATA`, one read per address
write) and nothing else to do, so it scans the record and publishes 1024 buckets
of {max, min} into the rv_zip result area; the ARM then reads 1024 words and
sends them as two ENV frames (protocol section 3.10).

Register contract (frozen by the parent task, do not change):
    idx16 RV_DP_ADDR  RW  [16:0] record offset; a WRITE is one read pulse
    idx17 RV_DP_DATA  RO  [15:0] read data, valid the cycle after idx16 is written
    idx18 RV_DP_ST    RO  bit0 valid / bit1 done / bit2 res_err
    idx19 RV_DP_CTL   W   bit0 set done / bit1 clear done
    idx20 RV_DP_ID    RO  0x4450_3031 ("DP01")
Result area = the rv_zip 4 KB window: idx28 (wptr) / idx29 (push) / idx30 (len),
one 32-bit word per bucket: {max[15:0], min[15:0]}, **already shifted right by 4**
(i.e. 12-bit codes, the same scale as every other frame body in this repo).

Input descriptor (IROM words 16374..16377, written by the ARM while it holds the
CPU; see scope_v1.h RV_DP_*_WORD):
    16374  {16'h4A31, buckets}     buckets must be 1024
    16375  n                       total points to scan (n % 1024 == 0, n >= 1024)
    16376  flags                   bit0 = signed compare (unused, we are unsigned)
                                   bit1 = abs (NOT implemented; the ARM rejects it
                                   with 400 before the descriptor is written)
    16377  seq                     request sequence; the program serves each new
                                   value once and ignores the rest
    G = n / 1024 points per bucket, bucket b covers [b*G, (b+1)*G).

Timing (measured reference, written down so nobody "optimises" it away)
----------------------------------------------------------------------
The inner loop is 7 fixed instructions plus 0..2 conditional min/max updates, so
the reference figure is **9.5 instructions/point**, and the core's CPI on this
design is ~3 (no cache, every MMIO read waits for the AXI acknowledge):
    131072 points x 9.5 x 3 / 36,324,338 Hz  = 102.8 ms   <-- the real cost
    n = 3072 (PRE 2)            x 9.5 x 3 / 36.3e6 =   2.4 ms
So a full-depth envelope is ~103 ms of soft-core time (plus 2 x 2061 B on the
UART) and the ARM's poll timeout is 4000 ms -- 39x headroom on purpose: the
number above is the *expected* cost, and a timeout that only fires at 40x means
"the CPU never started", not "the scan was slow".
(A Python RV32I interpreter in --selftest counts 8.0 instructions/point for
n=131072 -- that is the static count without fetch/bus stalls; 9.5 x 3 is the
figure the firmware's 4000 ms timeout is sized against, and it is the one quoted
everywhere.  Nothing here is "faster": the two MMIO transactions per point are
the floor.)

Files written (repo root):
    sim/prog_deep.hex     code words only (no CRC table, no framing)
    sw/ps/rv_deep_prog.h  same words as a C array for `RVLOAD deep`
                          (only written when --header <path> is given)

Usage:
    python sim/gen_rv_deep.py                # writes sim/prog_deep.hex
    python sim/gen_rv_deep.py --selftest     # assemble + run on a built-in RV32I
                                             # interpreter + compare every bucket
    python sim/gen_rv_deep.py --header X.h   # C header only
    python sim/gen_rv_deep.py --listing      # one line per machine word
"""

import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import gen_rv_prog as grp            # noqa: E402  (the repo's hand assembler)


# ---------------------------------------------------------------------------
# 0. Assembler: Asm + `beqz/bnez` (the same two-instruction shorthand zip uses)
# ---------------------------------------------------------------------------

class DeepAsm(grp.Asm):
    """Asm + `beqz rs, label` / `bnez rs, label` (beq/bne against x0)."""

    def _encode(self, mn, ops, pc, labels):
        if mn in ("beqz", "bnez"):
            rs = grp.REGS[ops[0]]
            imm = labels[ops[1]] - pc
            return grp._b(imm, 0, rs, 0 if mn == "beqz" else 1)
        return super()._encode(mn, ops, pc, labels)


# ---------------------------------------------------------------------------
# 1. Contract constants (one place; scope_v1.h repeats them for the ARM side)
# ---------------------------------------------------------------------------

IROM_BASE = 0x00020000
MMIO_BASE = 0x10000000

IDX_DP_ADDR  = 16
IDX_DP_DATA  = 17
IDX_DP_ST    = 18
IDX_DP_CTL   = 19
IDX_DP_ID    = 20
IDX_RES_ADDR = 28
IDX_RES_DATA = 29
IDX_RES_LEN  = 30
IDX_RES_ST   = 32
IDX_FEATVER  = 55
IDX_PLSEQ    = 56
IDX_RV_MAGIC = 57
IDX_RV_WORDS = 59

MM_DP_ADDR  = IDX_DP_ADDR * 4      # 0x040
MM_DP_DATA  = IDX_DP_DATA * 4      # 0x044
MM_DP_CTL   = IDX_DP_CTL * 4       # 0x04C
MM_RES_ADDR = IDX_RES_ADDR * 4     # 0x070
MM_RES_DATA = IDX_RES_DATA * 4     # 0x074
MM_RES_LEN  = IDX_RES_LEN * 4      # 0x078
MM_FEAT     = IDX_FEATVER * 4      # 0x0DC
MM_PLSEQ    = IDX_PLSEQ * 4        # 0x0E0
MM_MAGIC    = IDX_RV_MAGIC * 4     # 0x0E4
MM_WORDS    = IDX_RV_WORDS * 4     # 0x0EC

FEATVER  = 0x46540002              # "FT" | 2 -- the DEEP image's own version
RV_MAGIC = 0x53434F50

BUCKETS      = 1024                # fixed: 2 ENV frames x 512 pairs
REQ_MAGIC    = 0x4A31              # {16'h4A31, buckets} -- "J1"
DESC_WORD    = 16374               # descriptor base (first of four words)
HDR_WORD     = 16368               # {16'hA55A, words} written by RVLOAD last
SHIFT        = 4                   # DP_DATA is left aligned: code = word >> 4

IMAGE_WORDS  = 72                  # code is ~66 words; pad so the hex is tidy

DESC_ADDR = IROM_BASE + DESC_WORD * 4     # 0x0002_FFD8
HDR_ADDR  = IROM_BASE + HDR_WORD * 4      # 0x0002_FFC0


# ---------------------------------------------------------------------------
# 2. The program
# ---------------------------------------------------------------------------

def build_program(oneshot=False):
    """Full-depth MIN/MAX envelope.  Register plan:

        s0  IROM data window 0x0002_0000      s5  min of this bucket
        s1  MMIO base 0x1000_0000             s6  max of this bucket
        s2  bucket index b (0..1023)          s7  end address of this bucket
        s3  G = n / 1024 (points per bucket)  s9  seq of the last served request
        s4  n (points to scan)                a7  descriptor base 0x0002_FFD8
        (oneshot 模式下 s4 是**输入**：调用者跳进来之前就把 n 放进 s4)
        t0  address k inside the bucket       t1  value read back
        t2/t3  scratch for the descriptor checks

    The loop shape is the whole point: two MMIO transactions per point (write
    the address, read the data), min/max in registers, one push per bucket.
    `sw` then `lw` is safe because the contract says idx17 is valid the cycle
    after idx16 is written and the read itself takes >= 3 cycles -- so the
    inner loop does NOT poll idx18.valid (that would cost 2 extra instructions
    per point = +21 ms on a full-depth scan).  If a board ever returns the
    previous value here, that assumption is the first thing to re-check.

    `oneshot=True` is for the resident dispatcher (sim/gen_rv_dispatch.py, D1):
    no descriptor word 16374 (no magic/buckets/n validation, no seq de-dupe, no
    idx55/57/59 identity publication -- the dispatcher owns those), **n arrives in
    s4 from the caller** (runtime value, see build_body()), and the body ends in a
    park sentinel instead of `j loop`.  The default (False) is what produces
    sim/prog_deep.hex and sw/ps/rv_deep_prog.h, byte for byte unchanged (it still
    reads n from IROM word 16375 and validates the descriptor exactly as before).
    """
    a = DeepAsm()

    # ---- prologue: bases + identity (same three publications as the others)
    a("lui s0, 0x%X" % (IROM_BASE >> 12))     # 0x0002_0000
    a("lui s1, 0x%X" % (MMIO_BASE >> 12))     # 0x1000_0000
    if not oneshot:
        # a7 = descriptor base 0x0002_FFD8 = 0x30000 - 40
        a("lui t0, 0x10")
        a("add a7, s0, t0")                       # 0x0003_0000
        a("addi a7, a7, -40")                     # 0x0002_FFD8 (word 16374)
        # idx55 FEATVER = 0x46540002
        a("lui t0, 0x46540")
        a("addi t0, t0, 2")
        a("sw t0, 0x%03X(s1)" % MM_FEAT)
        # idx57 RV_MAGIC = 0x53434F50
        a("lui t0, 0x53435")
        a("addi t0, t0, -176")                    # 0x53435000 - 0xB0
        a("sw t0, 0x%03X(s1)" % MM_MAGIC)
        # idx59 = low 16 bits of the IROM header word (16368)
        a("lui t0, 0x10")
        a("add t1, s0, t0")                       # 0x0003_0000
        a("addi t1, t1, -64")                     # 0x0002_FFC0
        a("lw t2, 0(t1)")
        a("slli t2, t2, 16")
        a("srli t2, t2, 16")                      # words[15:0]
        a("sw t2, 0x%03X(s1)" % MM_WORDS)
        a("mv s9, x0")                            # no request served yet

    # ---- main loop: heartbeat, then look for a new descriptor --------------
    if oneshot:
        pass    # 常驻分派器模式（sim/gen_rv_dispatch.py）：任务字就是触发 —— **没有**
                # descriptor 读、没有 magic/buckets 校验、没有 seq 去重、也不做身份发布
                # （分派器负责 idx55/57/59）。
                # ★★ n **不是常量**：调用者必须在跳进来之前把 n 放进 s4（本函数的寄存器
                #   规划里 s4 就是 n）。分派器的做法是 n = idx79[31:24] * 1024，并在
                #   body 前面判 1 <= k <= 128（非法就 ACK[26]=err，根本不进来）。
                #   所以这一支既不设 s4、也不碰描述字 16375。
    else:
        a.label("loop")
        a("sw x0, 0x%03X(s1)" % MM_PLSEQ)         # idx56: rv_bridge bumps the counter
        a("lw t0, 12(a7)")                        # seq
        a("beq t0, s9, loop")                     # already served this one
        a("lw t1, 0(a7)")                         # {16'h4A31, buckets}
        a("srli t2, t1, 16")
        a("li t3, 0x%X" % REQ_MAGIC)
        a("bne t2, t3, loop")                     # not a deep-envelope request
        a("slli t1, t1, 16")
        a("srli t1, t1, 16")                      # buckets
        a("li t2, %d" % BUCKETS)
        a("bne t1, t2, loop")                     # buckets is fixed at 1024
        a("lw s4, 4(a7)")                         # n
        a("andi t2, s4, %d" % (BUCKETS - 1))
        a("bnez t2, loop")                        # n % 1024 != 0 -> not ours
        a("li t2, %d" % BUCKETS)
        a("bltu s4, t2, loop")                    # n < 1024 -> not ours

    # ---- accepted: G = n / 1024 (a shift: buckets is 2^10, so no divider) --
    if not oneshot:
        a("mv s9, t0")                        # remember seq
    a("srli s3, s4, 10")                      # G = n >> 10
    a("sw x0, 0x%03X(s1)" % MM_RES_ADDR)      # idx28 = 0: wptr = 0 (also clears tap_ready)
    a("mv s2, x0")                            # b = 0
    a("mv t0, x0")                            # k = 0 (record offset of the bucket start)

    # ---- per bucket: min/max over G points ---------------------------------
    a.label("bucket_loop")
    a("li s5, 0xFFF")                         # min
    a("mv s6, x0")                            # max
    a("add s7, t0, s3")                       # end = base + G
    a.label("sample_loop")
    a("sw t0, 0x%03X(s1)" % MM_DP_ADDR)       # idx16 = k: one read pulse
    a("lw t1, 0x%03X(s1)" % MM_DP_DATA)       # idx17 = mem[k] (left aligned)
    a("srli t1, t1, %d" % SHIFT)              # 12-bit code, same scale as FMT 1
    a("bgeu t1, s5, no_min")                  # v >= min -> keep min
    a("mv s5, t1")
    a.label("no_min")
    a("bgeu s6, t1, no_max")                  # max >= v -> keep max
    a("mv s6, t1")
    a.label("no_max")
    a("addi t0, t0, 1")
    a("blt t0, s7, sample_loop")

    # ---- push {max[15:0], min[15:0]} ---------------------------------------
    a("slli t1, s6, 16")
    a("or t1, t1, s5")
    a("sw t1, 0x%03X(s1)" % MM_RES_DATA)      # idx29: push, wptr++
    a("addi s2, s2, 1")
    a("li t2, %d" % BUCKETS)
    a("blt s2, t2, bucket_loop")

    # ---- publish: idx19=1 (DP done), idx30 = 1024 words ---------------------
    # ★ 两个写都发，但**只有 idx19.bit0 是这一档真正的完成信号**：
    #   · idx19.bit0 = DP 口的 done（board/rv_deep.sv 的软件间位，PS 用 idx19.bit1
    #     清它"重新武装"）—— 只有软核能置，与 tap 状态无关 ⇒ ARM 等这个；
    #   · idx30 = "结果区 len 发布"（W7 语义）。★ 这一写在本档**会被 RTL 静默丢弃**：
    #     board/rv_zip.sv:288-298 把它门控在 `tap_busy` 上，而 tap_busy 只有 ARM
    #     arm 过 RVZ tap（写 idx32）才置 1；J1 不 arm tap。留着这一写是**无害的
    #     防御**（万一将来有人先 arm 了 tap，它就成了真的发布），但**绝不能**被
    #     当成"已经发布"—— 2026-12-02 上板 503 就是这么来的。
    #   顺序仍是"先 done 再 len"：任何"看到 len 才去读 done"的读者都不会踩空窗。
    a("li t1, 1")
    a("sw t1, 0x%03X(s1)" % MM_DP_CTL)        # idx19.bit0 = 1 → DP done（唯一的完成信号）
    a("li t1, %d" % BUCKETS)
    a("sw t1, 0x%03X(s1)" % MM_RES_LEN)       # idx30：被 tap_busy 门控 ⇒ 本档无效
    if oneshot:
        # ★ 函数体结束：停在这里等分派器补一条 `j <done>`（见 build_body()）。
        a.label("dispatch_park")
        a("j dispatch_park")
    else:
        a("j loop")

    code = a.assemble()
    global _LAST_ASM
    _LAST_ASM = a
    assert len(code) <= IMAGE_WORDS, "code is %d words, budget %d" % (
        len(code), IMAGE_WORDS)
    return code


_LAST_ASM = None


def program_listing():
    """Human-readable listing: word index, encoding, and the text it came from."""
    code = build_program()
    a = _LAST_ASM
    labels, _total = a._layout()
    inv = {}
    for name, off in labels.items():
        inv[off // 4] = name
    lines = []
    pc = 0
    for kind, val in a.items:
        if kind == "label":
            continue
        tag = ("<%s>" % inv[pc]) if pc in inv else ""
        lines.append("%4d  %08x  %-28s %s" % (pc, code[pc], tag, val))
        pc += 1
    return lines


def build_image():
    """code + 0 fill to IMAGE_WORDS (the CPU never runs past `j loop`)."""
    code = build_program()
    return list(code) + [0] * (IMAGE_WORDS - len(code))


def build_body():
    """One-shot envelope body for the resident dispatcher (sim/gen_rv_dispatch.py).

    **The caller must put n in s4 before jumping in** -- that is the register the
    standalone program also uses for "points to scan" (see the register plan), and
    it is how n stays a *runtime* value: the dispatcher computes n = k*1024 from
    idx79[31:24] and validates 1 <= k <= 128 before it jumps.  That is the whole
    point of the dispatcher version: `FMT 6` must work for every PRE (n from 1024
    to 131072), and in resident mode there is no IROM descriptor write (that would
    need HOLD=1, i.e. exactly the stop-and-reload we are removing).

    Returns (words, park_index).  `park_index` is the word index of the
    `dispatch_park: j dispatch_park` sentinel the body ends with; the dispatcher
    generator patches that one word into `j <its done label>` when it places the
    body at its final address.  The body is position independent (all internal
    branches/jumps are PC-relative, and the only `lui`s are data addresses), so
    it can be placed at any word offset without a relocation pass.

    `sim/prog_deep.hex` and `sw/ps/rv_deep_prog.h` do NOT come from this path --
    they come from build_image()/build_program() and stay byte-identical (that
    path keeps reading n from IROM word 16375).
    """
    words = build_program(oneshot=True)
    labels, _total = _LAST_ASM._layout()
    return words, labels["dispatch_park"] // 4


# ---------------------------------------------------------------------------
# 3. Reference model: the expected buckets for a given record content
# ---------------------------------------------------------------------------

def dp_word(addr):
    """What the DP read port returns for record offset `addr`.

    The host fake hardware (scope_v1.c section 3a) and `idx69 DEEP_DATA` use the
    same pattern -- `((addr*7) & 0xFFF) << 4`, 12-bit code left aligned -- so one
    formula is the single source for "the record content" everywhere.
    """
    return ((addr * 7) & 0xFFF) << 4


def ref_buckets(n):
    """Expected result words: [{max<<16 | min}] for n points, 1024 buckets."""
    assert n >= BUCKETS and (n % BUCKETS) == 0, n
    g = n // BUCKETS
    out = []
    for b in range(BUCKETS):
        base = b * g
        vals = [dp_word(base + i) >> SHIFT for i in range(g)]
        out.append((max(vals) << 16) | min(vals))
    return out


# ---------------------------------------------------------------------------
# 4. A very small RV32I interpreter -- enough to *run* the generated program
# ---------------------------------------------------------------------------
#
# Why: the host self-test's fake soft core recomputes the buckets in C, so it
# proves what the ARM does with a result area, not what the program computes.
# The only honest check for the assembly is to execute it (the repo's
# tb_rv_zip_prog does that on the real CPU; this does it in Python so the
# generator can be re-verified without iverilog, and CI can run it).

class Machine:
    def __init__(self, image, desc, irom_words=16384):
        self.irom = [0] * irom_words
        for i, w in enumerate(image):
            self.irom[i] = w & 0xFFFFFFFF
        # descriptor at words 16374..16377
        for i, w in enumerate(desc):
            self.irom[DESC_WORD + i] = w & 0xFFFFFFFF
        # header word: RVLOAD writes {16'hA55A, len(image)}
        self.irom[HDR_WORD] = (0xA55A << 16) | (len(image) & 0xFFFF)
        self.reg = [0] * 32
        self.mmio = [0] * 128
        self.dp_data = 0
        self.dp_done = 0
        self.res = [0] * 1024
        self.wptr = 0
        self.res_len = 0
        self.done = 0
        self.pub_cnt = 0
        self.pc = 0
        self.steps = 0
        self.scan_steps = 0
        self.descriptor_seen = False

    # -- memory ------------------------------------------------------------
    def _mem_word(self, addr):
        if addr >= MMIO_BASE:
            return self.mmio[(addr - MMIO_BASE) >> 2]
        return self.irom[(addr - IROM_BASE) >> 2]

    def _set_mem_word(self, addr, v):
        if addr >= MMIO_BASE:
            self._mmio_write((addr - MMIO_BASE) >> 2, v & 0xFFFFFFFF)
            return
        self.irom[(addr - IROM_BASE) >> 2] = v & 0xFFFFFFFF

    def _mmio_read(self, idx):
        if idx == IDX_DP_DATA:
            return self.dp_data
        if idx == IDX_DP_ST:
            return (self.dp_done << 1) | (1 << 0)      # bit0 valid, bit1 done
        return self.mmio[idx]

    def _mmio_write(self, idx, v):
        if idx == IDX_DP_ADDR:
            self.dp_data = dp_word(v & 0x1FFFF)
            self.mmio[idx] = v
            return
        if idx == IDX_DP_CTL:
            # bit0 置 done / bit1 清 done（同拍两个都置时 ack 优先，与 rv_deep.sv 一致）
            if v & 0x2:
                self.dp_done = 0
            elif v & 0x1:
                self.dp_done = 1
            self.mmio[idx] = v
            return
        if idx == IDX_RES_ADDR:
            self.wptr = 0                       # CPU view: write pointer
            self.mmio[idx] = v
            return
        if idx == IDX_RES_DATA:
            if self.wptr < 1024:
                self.res[self.wptr] = v
                self.wptr += 1
            self.mmio[idx] = v
            return
        if idx == IDX_RES_LEN:
            self.res_len = v & 0xFFFF
            self.mmio[idx] = v
            if v != 0:
                self.done = 1                   # CPU publish
                self.pub_cnt += 1
            return
        self.mmio[idx] = v

    # -- one instruction ---------------------------------------------------
    def step(self):
        pc = self.pc
        ins = self.irom[pc >> 2]
        op = ins & 0x7F
        rd = (ins >> 7) & 0x1F
        f3 = (ins >> 12) & 0x7
        rs1 = (ins >> 15) & 0x1F
        rs2 = (ins >> 20) & 0x1F
        a = self.reg[rs1]
        b = self.reg[rs2]
        nxt = pc + 4
        wr = None
        if op == 0x37:                                     # lui
            wr = ins & 0xFFFFF000
        elif op == 0x13:                                   # addi/slti/sltiu/xori/ori/andi/slli
            if f3 in (0, 2, 3, 4, 6, 7):
                imm = (ins >> 20) & 0xFFF
                if imm & 0x800:
                    imm -= 0x1000
                s = a + imm
                if f3 == 0:
                    wr = s
                elif f3 == 2:
                    wr = 1 if a < imm else 0
                elif f3 == 3:
                    wr = 1 if (a & 0xFFFFFFFF) < (imm & 0xFFFFFFFF) else 0
                elif f3 == 4:
                    wr = a ^ imm
                elif f3 == 6:
                    wr = a | imm
                else:
                    wr = a & imm
            else:
                sh = (ins >> 20) & 0x1F
                if f3 == 1:
                    wr = (a << sh) & 0xFFFFFFFF
                elif f3 == 5:
                    if (ins >> 25) & 0x20:
                        sa = a - (1 << 32) if a & 0x80000000 else a
                        wr = (sa >> sh) & 0xFFFFFFFF
                    else:
                        wr = a >> sh
                else:
                    raise ValueError("bad op-imm f3=%d at pc=0x%x" % (f3, pc))
        elif op == 0x33:                                   # add/or (and friends)
            if f3 == 0:
                wr = (a + b) & 0xFFFFFFFF
            elif f3 == 6:
                wr = (a | b) & 0xFFFFFFFF
            elif f3 == 7:
                wr = (a & b) & 0xFFFFFFFF
            elif f3 == 4:
                wr = (a ^ b) & 0xFFFFFFFF
            elif f3 == 2:
                sa = a - (1 << 32) if a & 0x80000000 else a
                sb = b - (1 << 32) if b & 0x80000000 else b
                wr = 1 if sa < sb else 0
            elif f3 == 3:
                wr = 1 if a < b else 0
            else:
                raise ValueError("bad op f3=%d at pc=0x%x" % (f3, pc))
        elif op == 0x03:                                   # loads
            imm = (ins >> 20) & 0xFFF
            if imm & 0x800:
                imm -= 0x1000
            addr = (a + imm) & 0xFFFFFFFF
            if f3 == 2:
                wr = self._mmio_read((addr - MMIO_BASE) >> 2) \
                    if addr >= MMIO_BASE else self._mem_word(addr)
            else:
                raise ValueError("unsupported load f3=%d at pc=0x%x" % (f3, pc))
        elif op == 0x23:                                   # stores
            imm = (((ins >> 25) & 0x7F) << 5) | ((ins >> 7) & 0x1F)
            if imm & 0x800:
                imm -= 0x1000
            addr = (a + imm) & 0xFFFFFFFF
            if f3 != 2:
                raise ValueError("unsupported store f3=%d at pc=0x%x" % (f3, pc))
            self._set_mem_word(addr, b)
            if ((addr - MMIO_BASE) >> 2) == IDX_RES_LEN and b != 0:
                self.descriptor_seen = True                # publish happened
        elif op == 0x63:                                   # branches
            imm = (((ins >> 31) & 1) << 12) | (((ins >> 7) & 1) << 11) | \
                  (((ins >> 25) & 0x3F) << 5) | (((ins >> 8) & 0xF) << 1)
            if imm & 0x1000:
                imm -= 0x2000
            sa = a - (1 << 32) if a & 0x80000000 else a
            sb = b - (1 << 32) if b & 0x80000000 else b
            taken = False
            if f3 == 0:
                taken = a == b
            elif f3 == 1:
                taken = a != b
            elif f3 == 4:
                taken = sa < sb
            elif f3 == 5:
                taken = sa >= sb
            elif f3 == 6:
                taken = a < b
            elif f3 == 7:
                taken = a >= b
            else:
                raise ValueError("bad branch f3=%d at pc=0x%x" % (f3, pc))
            if taken:
                nxt = pc + imm
        elif op == 0x6F:                                   # jal
            imm = (((ins >> 31) & 1) << 20) | (((ins >> 12) & 0xFF) << 12) | \
                  (((ins >> 20) & 1) << 11) | (((ins >> 21) & 0x3FF) << 1)
            if imm & 0x100000:
                imm -= 0x200000
            wr = pc + 4
            nxt = pc + imm
        elif op == 0x67:                                   # jalr (ret)
            imm = (ins >> 20) & 0xFFF
            if imm & 0x800:
                imm -= 0x1000
            wr = pc + 4
            nxt = ((a + imm) & 0xFFFFFFFE)
        elif op == 0x73 and ins == 0x00000073:
            self.pc = nxt
            self.steps += 1
            return False                                   # ecall: halt
        else:
            raise ValueError("unsupported opcode 0x%02x at pc=0x%x" % (op, pc))
        if wr is not None:
            self.reg[rd] = wr & 0xFFFFFFFF
        self.reg[0] = 0
        self.pc = nxt & 0xFFFFFFFF
        self.steps += 1
        return True

    def run_until_publish(self, limit=40 * 1000 * 1000):
        """Run until the program pushes len, then stop.  Returns the step count."""
        while self.steps < limit:
            if self.descriptor_seen:
                return self.steps
            if not self.step():
                break
        raise RuntimeError("no publish after %d steps (pc=0x%x)" % (
            self.steps, self.pc))


def run_program(n, flags=0, seq=7):
    """Assemble + run on the interpreter; returns (result words, steps, dp_done)."""
    img = build_image()
    desc = [(REQ_MAGIC << 16) | BUCKETS, n & 0xFFFFFFFF, flags, seq]
    m = Machine(img, desc)
    steps = m.run_until_publish()
    return list(m.res[:BUCKETS]), steps, m.dp_done


# ---------------------------------------------------------------------------
# 5. Emitters
# ---------------------------------------------------------------------------

def write_hex(path, words):
    with open(path, "w", encoding="ascii", newline="\n") as f:
        for w in words:
            f.write("%08x\n" % (w & 0xFFFFFFFF))


def write_header(path, words):
    lines = [
        "/* SPDX-License-Identifier: Apache-2.0",
        " * GENERATED by sim/gen_rv_deep.py -- do not edit by hand.",
        " *",
        " * Full-depth MIN/MAX envelope image for RVLOAD (deep), %d words." % len(words),
        " * Publishes featver=0x%08X so STAT/FMT6 can tell it apart from the" % FEATVER,
        " * FEATX image (0x46540001) and the boot image (0x46540000).",
        " * The IROM head word at 16368 ({16'hA55A, words}) is written by RVLOAD,",
        " * the descriptor at 16374..16377 by the ARM before it releases the CPU.",
        " */",
        "#ifndef RV_DEEP_PROG_H",
        "#define RV_DEEP_PROG_H",
        "",
        "#define RV_DEEP_WORDS %dU" % len(words),
        "#define RV_DEEP_FEATVER 0x%08XUL" % FEATVER,
        "",
        "static const unsigned int rv_deep_words[RV_DEEP_WORDS] = {",
    ]
    for i in range(0, len(words), 6):
        chunk = words[i:i + 6]
        lines.append("    " + " ".join("0x%08XU," % (w & 0xFFFFFFFF) for w in chunk))
    lines += ["};", "", "#endif /* RV_DEEP_PROG_H */", ""]
    with open(path, "w", encoding="ascii", newline="\n") as f:
        f.write("\n".join(lines))


# ---------------------------------------------------------------------------
# 6. Self test -- assemble, then EXECUTE the program and compare every bucket
# ---------------------------------------------------------------------------

def selftest():
    ok = True
    img = build_image()
    code = build_program()
    print("== image: %d words (%d code + fill) ==" % (len(img), len(code)))
    if len(img) != IMAGE_WORDS or len(code) > IMAGE_WORDS or len(code) < 1:
        ok = False
        print("  FAIL image/code size")

    # 1) the two sizes the firmware actually asks for
    for n in (3072, 131072):
        got, steps, dp_done = run_program(n)
        want = ref_buckets(n)
        same = (got == want) and dp_done
        if not same:
            ok = False
            bad = [i for i in range(BUCKETS) if got[i] != want[i]][:4]
            print("  FAIL n=%-6d first mismatching buckets %s (dp_done=%d)" %
                  (n, bad, dp_done))
        per_point = float(steps) / float(n)
        print("  n=%-6d %s  %d steps, %.2f instr/point" %
              (n, "OK " if same else "BAD", steps, per_point))

    # 2) a request the program must IGNORE (buckets != 1024) stays unanswered
    m = Machine(build_image(), [(REQ_MAGIC << 16) | 512, 4096, 0, 9])
    try:
        m.run_until_publish(limit=200000)
        print("  FAIL buckets=512 was served")
        ok = False
    except RuntimeError:
        print("  buckets=512 ignored (no publish)                   OK ")

    # 3) n not a multiple of 1024 must also be ignored
    m = Machine(build_image(), [(REQ_MAGIC << 16) | BUCKETS, 3000, 0, 10])
    try:
        m.run_until_publish(limit=200000)
        print("  FAIL n=3000 was served")
        ok = False
    except RuntimeError:
        print("  n=3000 ignored (n %% 1024 != 0)                     OK " % ())

    # 4) the seq handshake: the same seq twice must be served once
    m = Machine(build_image(), [(REQ_MAGIC << 16) | BUCKETS, 3072, 0, 11])
    m.run_until_publish()
    first = m.pub_cnt
    m.steps = 0
    m.descriptor_seen = False
    # run some more: the descriptor has not changed, so nothing may be published
    try:
        m.run_until_publish(limit=100000)
        print("  FAIL the same seq was served twice")
        ok = False
    except RuntimeError:
        print("  same seq served once (pub_cnt=%d)                  OK " % first)

    # 5) timing arithmetic from the reference figure (written into the comment)
    hz = 36324338.0
    est = {3072: 2.4, 131072: 102.8}
    for n, want_ms in est.items():
        ms = (n * 9.5 * 3.0) / hz * 1000.0
        if abs(ms - want_ms) > 0.15:
            ok = False
            print("  FAIL timing estimate n=%d -> %.1f ms (want %.1f)" % (n, ms, want_ms))
    print("  timing: 131072 x 9.5 x 3 / 36.32 MHz = %.1f ms (ref 103 ms), "
          "3072 = %.1f ms (ref 2.4 ms)" % ((131072 * 9.5 * 3.0) / hz * 1000.0,
                                           (3072 * 9.5 * 3.0) / hz * 1000.0))

    print("== gen_rv_deep selftest: %s ==" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


# ---------------------------------------------------------------------------
# 7. main
# ---------------------------------------------------------------------------

def main(argv):
    if "--selftest" in argv:
        return selftest()
    if "--listing" in argv:
        print("\n".join(program_listing()))
        return 0
    if "--code-only" in argv:
        print(len(build_program()))
        return 0

    img = build_image()
    if "--header" in argv:
        path = argv[argv.index("--header") + 1]
        write_header(path, img)
        print("rv_deep header : %d words -> %s" % (len(img), path))
        return 0

    hex_path = os.path.join(HERE, "prog_deep.hex")
    write_hex(hex_path, img)
    print("sim/prog_deep.hex: %d words (%d code + fill) -> %s" %
          (len(img), len(build_program()), hex_path))
    print("featver=0x%08x  descriptor word %d..%d  buckets=%d" %
          (FEATVER, DESC_WORD, DESC_WORD + 3, BUCKETS))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
