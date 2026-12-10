#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sim/gen_rv_prog.py -- assemble the RISC-V program that lives in the IROM.

Why a generator instead of a hand-written prog.hex
--------------------------------------------------
The Tier-2 soft-core bridge needs a program that
  1. publishes the soft-core identity over MMIO (idx57 magic, idx55 featver,
     idx59 "how many IROM words did I actually receive");
  2. keeps a live "published frame" sequence (idx56 PLSEQ) that grows while the
     ADC is converting, so archive criterion #20 has something to watch;
  3. on request, computes ten integer features over a frame that the ARM wrote
     into the IROM data window, compares them against the ARM's own ten
     features, and publishes mismatch/items in idx21 (archive criterion #1).

Keeping that as 120+ hand-encoded words is unmaintainable, and the repo already
has a `gen_*.py -> *.hex` convention. So this file is a tiny RV32I assembler
plus the program text; it emits:

    prog.hex          (repo root)   -- the image synthesised into the boot IROM
    sw/ps/rv_prog.h                 -- the image the firmware loads with RVLOAD

The two images differ in ONE instruction: the FEATVER constant they publish.
  boot image   : featver = 0x46540000
  loaded image : featver = 0x46540001
That is deliberate: criterion #22 is "after RVLOAD the NEW program is running",
and only the loaded image can put 0x46540001 in idx55. The rest of the program
is identical, so FEATX works both before and after RVLOAD.

Memory map (word addresses inside the 16384-word / 64 KiB IROM; see
docs/寄存器表_v1.md and board/rv_bridge.sv):

    0..4095          program code (RVLOAD's documented 4096-word limit)
    8192..9215       frame buffer, 1024 x 32 b (low 12 bits = sample)
    9232..9241       ARM feature block, 10 words (ARM -> soft core)
    9248..9257       soft-core feature block, 10 words (soft core -> ARM, audit)
    16240..16367     128-point Q15 Hann table (RVLOAD loads it, hann=1)
    16368            header  {16'hA55A, words[15:0]}   (written by RVLOAD last)
    16369            cfg     {ns[10:0]}
    16370            req     {16'hF00D, seq[15:0]}      (ARM -> soft core)
    16371            ack     {16'hA55A, seq[15:0]}      (soft core -> ARM, audit)
    16372            mismatch (audit copy of idx21[23:16])
    16373            items    (audit copy, always 10)

CPU-visible MMIO (0x1000_0000 + idx*4) used by the program:
    idx40 ADC_CNT  read  : free-running conversion counter (never stops while
                           the sampler is enabled, FIFO full or not)
    idx54 FRAME_ST read  : {frame_cnt[15:0], lat, 4'b0, pos[10:0]}  (diagnostic)
    idx55 FEATVER  write : 0x46540000 boot / 0x46540001 loaded
    idx56 PLSEQ    write : rv_bridge increments a 32-bit counter per write
    idx57 RV_MAGIC write : 0x53434f50
    idx59 RV_WORDS write : header word count (soft core self-report)
    idx21 RV_RESULT write: {items[7:0], mismatch[7:0], seq[15:0]}

PLSEQ semantic (criterion #20): the program writes idx56 once per 1024 new ADC
conversions (one "published frame" of the soft core) and once per FEATX reply.
It therefore grows at fs/1024 ~= 113 Hz whenever the sampler is running, no
matter whether the PS is draining the FIFO -- that is the whole point: #20 must
be observable from a plain `STAT` pair, not only from a FEATX that happens to
work.

Usage:
    python sim/gen_rv_prog.py            # writes prog.hex + sw/ps/rv_prog.h
    python sim/gen_rv_prog.py --selftest # check the encoder against known words
"""

import os
import sys

# ---------------------------------------------------------------------------
# 1. Tiny RV32I assembler
# ---------------------------------------------------------------------------

REGS = {
    "x0": 0, "zero": 0, "ra": 1, "sp": 2, "gp": 3, "tp": 4,
    "t0": 5, "t1": 6, "t2": 7, "s0": 8, "fp": 8, "s1": 9,
    "a0": 10, "a1": 11, "a2": 12, "a3": 13, "a4": 14, "a5": 15,
    "a6": 16, "a7": 17, "s2": 18, "s3": 19, "s4": 20, "s5": 21,
    "s6": 22, "s7": 23, "s8": 24, "s9": 25, "s10": 26, "s11": 27,
    "t3": 28, "t4": 29, "t5": 30, "t6": 31,
}
REGS.update({"x%d" % i: i for i in range(1, 32)})

R_OPS = {  # name: (funct7, funct3)
    "add": (0x00, 0), "sub": (0x20, 0), "sll": (0x00, 1), "slt": (0x00, 2),
    "sltu": (0x00, 3), "xor": (0x00, 4), "srl": (0x00, 5), "sra": (0x20, 5),
    "or": (0x00, 6), "and": (0x00, 7),
}
I_OPS = {"addi": 0, "slti": 2, "sltiu": 3, "xori": 4, "ori": 6, "andi": 7}
SHIFT_OPS = {"slli": (0x00, 1), "srli": (0x00, 5), "srai": (0x20, 5)}
LOAD_OPS = {"lb": 0, "lh": 1, "lw": 2, "lbu": 4, "lhu": 5}
STORE_OPS = {"sb": 0, "sh": 1, "sw": 2}
BR_OPS = {"beq": 0, "bne": 1, "blt": 4, "bge": 5, "bltu": 6, "bgeu": 7}


def _r(f7, rs2, rs1, f3, rd):
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | 0x33


def _i(imm, rs1, f3, rd, opcode=0x13):
    return ((imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | opcode


def _s(imm, rs2, rs1, f3):
    imm &= 0xFFF
    return (((imm >> 5) & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | \
           (f3 << 12) | ((imm & 0x1F) << 7) | 0x23


def _b(imm, rs2, rs1, f3):
    imm &= 0x1FFF
    return (((imm >> 12) & 1) << 31) | (((imm >> 5) & 0x3F) << 25) | \
           (rs2 << 20) | (rs1 << 15) | (f3 << 12) | \
           (((imm >> 1) & 0xF) << 8) | (((imm >> 11) & 1) << 7) | 0x63


def _u(imm, rd):
    return ((imm & 0xFFFFF) << 12) | (rd << 7) | 0x37


def _j(imm, rd):
    imm &= 0x1FFFFF
    return (((imm >> 20) & 1) << 31) | (((imm >> 1) & 0x3FF) << 21) | \
           (((imm >> 11) & 1) << 20) | (((imm >> 12) & 0xFF) << 12) | \
           (rd << 7) | 0x6F


def parse_mem(op):
    """'0x40(a6)' -> (0x40, 16)."""
    off, _, rest = op.partition("(")
    if not rest.endswith(")"):
        raise ValueError("bad memory operand: %r" % op)
    base = rest[:-1].strip()
    return int(off or "0", 0), REGS[base]


class Asm:
    def __init__(self):
        self.items = []          # ("label", name) | ("ins", text)

    def label(self, name):
        self.items.append(("label", name))

    def __call__(self, text):
        text = text.strip()
        toks = text.replace(",", " ").split()
        # `li` can need two instructions, so expand it here (pass 1 must see the
        # real instruction count).
        if len(toks) == 3 and toks[0] == "li":
            rd, imm = toks[1], int(toks[2], 0) & 0xFFFFFFFF
            if imm < 0x800:
                self.items.append(("ins", "addi %s, x0, %d" % (rd, imm)))
            elif imm >= 0xFFFFF800:
                self.items.append(("ins", "addi %s, x0, %d" % (rd, imm - 0x100000000)))
            else:
                hi = (imm + 0x800) >> 12
                lo = imm - (hi << 12)
                self.items.append(("ins", "lui %s, 0x%X" % (rd, hi)))
                if lo != 0:
                    self.items.append(("ins", "addi %s, %s, %d" % (rd, rd, lo)))
            return
        self.items.append(("ins", text))

    # -- pass 1: byte offset of every instruction --------------------------
    def _layout(self):
        labels, pc = {}, 0
        for kind, val in self.items:
            if kind == "label":
                labels[val] = pc
            else:
                pc += 4
        return labels, pc

    def assemble(self):
        labels, total = self._layout()
        out, pc = [], 0
        for kind, val in self.items:
            if kind == "label":
                continue
            text = val.replace(",", " ").split()
            if not text:
                continue
            mn, ops = text[0], text[1:]
            word = self._encode(mn, ops, pc, labels)
            out.append(word & 0xFFFFFFFF)
            pc += 4
        assert pc == total
        return out

    def _encode(self, mn, ops, pc, labels):
        def reg(s):
            return REGS[s]

        def target(s):
            return labels[s] - pc

        if mn in R_OPS:
            f7, f3 = R_OPS[mn]
            return _r(f7, reg(ops[2]), reg(ops[1]), f3, reg(ops[0]))
        if mn in I_OPS:
            return _i(int(ops[2], 0), reg(ops[1]), I_OPS[mn], reg(ops[0]))
        if mn in SHIFT_OPS:
            f7, f3 = SHIFT_OPS[mn]
            return _i((f7 << 5) | (int(ops[2], 0) & 0x1F), reg(ops[1]), f3,
                      reg(ops[0]))
        if mn in LOAD_OPS:
            off, base = parse_mem(ops[1])
            return _i(off, base, LOAD_OPS[mn], reg(ops[0]), 0x03)
        if mn in STORE_OPS:
            off, base = parse_mem(ops[1])
            return _s(off, reg(ops[0]), base, STORE_OPS[mn])
        if mn in BR_OPS:
            return _b(target(ops[2]), reg(ops[1]), reg(ops[0]), BR_OPS[mn])
        if mn == "lui":
            return _u(int(ops[1], 0), reg(ops[0]))
        if mn == "auipc":
            return ((int(ops[1], 0) & 0xFFFFF) << 12) | (reg(ops[0]) << 7) | 0x17
        if mn == "jal":
            if len(ops) == 1:
                return _j(target(ops[0]), 0)
            return _j(target(ops[1]), reg(ops[0]))
        if mn == "jalr":
            if len(ops) == 1:
                return _i(0, reg(ops[0]), 0, 1, 0x67)
            return _i(int(ops[2], 0), reg(ops[1]), 0, reg(ops[0]), 0x67)
        if mn == "ecall":
            return 0x00000073
        if mn == "mret":
            return 0x30200073
        if mn == "nop":
            return _i(0, 0, 0, 0)
        if mn == "mv":
            return _i(0, reg(ops[1]), 0, reg(ops[0]))
        if mn == "not":
            return _i(-1, reg(ops[1]), 4, reg(ops[0]))
        if mn == "neg":
            return _r(0x20, reg(ops[1]), 0, 0, reg(ops[0]))
        if mn == "j":
            return _j(target(ops[0]), 0)
        if mn == "ret":
            return _i(0, 1, 0, 0, 0x67)
        if mn == "li":
            return self._li(reg(ops[0]), int(ops[1], 0))
        if mn == "seqz":
            return _i(1, reg(ops[1]), 3, reg(ops[0]))      # sltiu rd,rs,1
        if mn == "snez":
            return _r(0x00, reg(ops[1]), 0, 3, reg(ops[0]))  # sltu rd,x0,rs
        raise ValueError("unknown mnemonic: %r" % mn)

    @staticmethod
    def _li(rd, imm):
        """li rd, imm -- addi when it fits, else lui(+addi). One word when it can."""
        imm &= 0xFFFFFFFF
        if imm < 0x800:
            return _i(imm, 0, 0, rd)
        if imm >= 0xFFFFF800:
            return _i(imm - 0x100000000, 0, 0, rd)
        hi = (imm + 0x800) >> 12
        lo = imm - (hi << 12)
        if lo == 0:
            return _u(hi, rd)
        # the caller only sees one word from _encode(), so two-instruction li is
        # expanded by the program text using explicit lui+addi instead.
        raise ValueError("li(0x%08x) needs two instructions; write lui+addi" % imm)


# ---------------------------------------------------------------------------
# 2. The program
# ---------------------------------------------------------------------------

IROM_BASE   = 0x00020000      # CPU data window onto the IROM
MMIO_BASE   = 0x10000000

FEATVER_BOOT   = 0x46540000
FEATVER_LOADED = 0x46540001
RV_MAGIC       = 0x53434F50

IDX_ADC_CNT   = 40
IDX_FRAME_ST  = 54
IDX_RV_RESULT = 21
IDX_FEATVER   = 55
IDX_PLSEQ     = 56
IDX_RV_MAGIC  = 57
IDX_RV_WORDS  = 59

# byte offsets from MMIO_BASE: idx * 4
MM_CNT    = IDX_ADC_CNT * 4        # 0x0A0
MM_FRAME  = IDX_FRAME_ST * 4       # 0x0D8
MM_RESULT = IDX_RV_RESULT * 4      # 0x054
MM_FEAT   = IDX_FEATVER * 4        # 0x0DC
MM_PLSEQ  = IDX_PLSEQ * 4          # 0x0E0
MM_MAGIC  = IDX_RV_MAGIC * 4       # 0x0E4
MM_WORDS  = IDX_RV_WORDS * 4       # 0x0EC

# IROM byte addresses (from IROM_BASE)
FRAME_BYTE = 8192 * 4              # 0x8000
FEAT_ARM   = 9232 * 4              # 0x9040
FEAT_RV    = 9248 * 4              # 0x9080
HANN_WORD  = 16240
HDR_WORD   = 16368


def build_program(featver):
    a = Asm()
    a("lui s0, 0x20")                  # s0 = IROM data window 0x0002_0000
    a("lui s1, 0x10000")               # s1 = MMIO 0x1000_0000

    # ---- publish identity ------------------------------------------------
    # RV_MAGIC (0x53434F50) -> idx57
    a("lui t0, 0x53435")
    a("addi t0, t0, -176")             # 0x53435000 - 0x00B0 = 0x53434F50
    a("sw t0, 0xE4(s1)")               # MM_MAGIC
    # FEATVER -> idx55
    a("lui t0, 0x%05X" % (featver >> 12))
    a("addi t0, t0, %d" % (featver & 0xFFF))
    a("sw t0, 0xDC(s1)")               # MM_FEAT

    # ---- mail pointer a7 = 0x0002_FF00 (header at +0xC0) ------------------
    a("lui t0, 0x10")                  # 0x10000
    a("add a7, s0, t0")                # 0x30000
    a("addi a7, a7, -256")             # 0x2FF00
    # ---- feature-block pointer a6 = 0x0002_9040 --------------------------
    a("lui t0, 0x9")
    a("add a6, s0, t0")                # 0x29000
    a("addi a6, a6, 0x40")             # 0x29040
    # ---- frame pointer s5 = 0x0002_8000 -----------------------------------
    a("lui t0, 0x8")
    a("add s5, s0, t0")                # 0x28000

    # ---- soft-core self-reported word count -> idx59 ---------------------
    a("lw t2, 0xC0(a7)")               # header
    a("slli t3, t2, 16")
    a("srli t3, t3, 16")               # words
    a("sw t3, 0xEC(s1)")               # MM_WORDS

    # ---- n = cfg & 0x7FF, 0 -> 1024 -------------------------------------
    a("lw s4, 0xC4(a7)")
    a("andi s4, s4, 0x7FF")
    a("bne s4, x0, n_ok")
    a("addi s4, x0, 1024")
    a.label("n_ok")

    # ---- main loop -------------------------------------------------------
    a.label("loop")
    # PLSEQ heartbeat: one publish per 1024 new ADC conversions.  idx40 counts
    # every conversion and never stops for a full FIFO, so #20 is observable
    # from two plain STAT reads even when nobody drains the FIFO.
    a("lw t0, 0xA0(s1)")               # MM_CNT
    a("srli t0, t0, 10")
    a("beq t0, s2, no_hb")
    a("mv s2, t0")
    a("sw x0, 0xE0(s1)")               # bump PLSEQ
    a.label("no_hb")

    # request: {0xF00D, seq}
    a("lw t1, 0xC8(a7)")
    a("srli t2, t1, 16")
    a("li t3, 0xF00D")
    a("bne t2, t3, loop")              # note: li expands below only if it fits
    a("slli t1, t1, 16")
    a("srli t1, t1, 16")               # seq
    a("beq t1, s3, loop")              # already answered
    a("mv s3, t1")

    # ---- features over the frame ----------------------------------------
    a("lw a3, 0(s5)")
    a("slli a3, a3, 20")
    a("srli a3, a3, 20")
    a("mv s7, a3")                     # min
    a("mv s8, a3")                     # max
    a("mv a2, a3")                     # prev
    a("mv s9, x0")                     # sum
    a("mv s10, x0")                    # zcf
    a("mv s11, x0")                    # zcl
    a("mv a0, x0")                     # above
    a("mv a1, x0")                     # almn
    a("mv s6, x0")                     # i
    a.label("feat_loop")
    a("slli t0, s6, 2")
    a("add t0, s5, t0")
    a("lw a3, 0(t0)")
    a("slli a3, a3, 20")
    a("srli a3, a3, 20")
    # min / max (unsigned: samples are 0..4095)
    # min: if min < v the current value is not smaller -> skip the update.
    a("bltu s7, a3, min_ok")
    a("mv s7, a3")
    a.label("min_ok")
    a("bltu s8, a3, max_take")
    a("j max_ok")
    a.label("max_take")
    a("mv s8, a3")
    a.label("max_ok")
    a("add s9, s9, a3")                # sum (mod 2^32)
    # above: v > 2048
    a("li t1, 2048")
    a("bgeu t1, a3, above_ok")
    a("addi a0, a0, 1")
    a.label("above_ok")
    # alm window: v < 1536 or v > 2560
    a("li t1, 1536")
    a("bltu a3, t1, alm_hit")
    a("li t1, 2560")
    a("bgeu t1, a3, alm_ok")
    a.label("alm_hit")
    a("addi a1, a1, 1")
    a.label("alm_ok")
    # zero crossings around 2048 (skip i == 0)
    a("beq s6, x0, zc_done")
    a("li t1, 2048")
    a("bltu a2, t1, prev_low")
    a("bgeu a3, t1, zc_done")          # prev high, v high: no crossing
    a("addi s11, s11, 1")              # falling
    a("j zc_done")
    a.label("prev_low")
    a("bltu a3, t1, zc_done")          # prev low, v low: no crossing
    a("addi s10, s10, 1")              # rising
    a.label("zc_done")
    a("mv a2, a3")
    a("addi s6, s6, 1")
    a("bltu s6, s4, feat_loop")

    # zc = zcf + zcl / alm = (almn != 0) / trig = (zcf != 0)
    a("add t0, s10, s11")
    a("mv t1, x0")
    a("beq a1, x0, alm_flag_done")
    a("addi t1, x0, 1")
    a.label("alm_flag_done")
    a("mv t2, x0")
    a("beq s10, x0, trig_flag_done")
    a("addi t2, x0, 1")
    a.label("trig_flag_done")

    # ---- publish RV_FEAT, compare against ARM_FEAT, count mismatches -----
    a("mv a5, x0")
    feats = [("s7", 0), ("s8", 1), ("s9", 2), ("t0", 3), ("s10", 4),
             ("s11", 5), ("a0", 6), ("t1", 7), ("a1", 8), ("t2", 9)]
    for idx, (reg, off) in enumerate(feats):
        a("sw %s, 0x%X(a6)" % (reg, 0x40 + off * 4))
        a("lw t3, 0x%X(a6)" % (off * 4))
        a("beq t3, %s, feat_ok_%d" % (reg, idx))
        a("addi a5, a5, 1")
        a.label("feat_ok_%d" % idx)

    # audit copies in the IROM mailbox
    a("sw a5, 0xD0(a7)")               # mismatch
    a("li t3, 10")
    a("sw t3, 0xD4(a7)")               # items
    a("lui t3, 0xA55A")
    a("or t3, t3, s3")
    a("sw t3, 0xCC(a7)")               # ack {0xA55A, seq}

    # idx21 = {items[7:0], mismatch[7:0], seq[15:0]}
    a("li t3, 10")
    a("slli t3, t3, 24")
    a("slli t4, a5, 16")
    a("or t3, t3, t4")
    a("or t3, t3, s3")
    a("sw t3, 0x54(s1)")               # MM_RESULT
    a("sw x0, 0xE0(s1)")               # bump PLSEQ (a feature frame published)
    a("j loop")
    return a.assemble()


# ---------------------------------------------------------------------------
# 2b. FEATX **body** for the resident dispatcher (v1.13.0 / M.3)
# ---------------------------------------------------------------------------
"""
Why a *body* and not the 145-word program above
-----------------------------------------------
`build_program()` is the standalone FEATX image: it publishes identity, watches
the IROM request word {0xF00D, seq} and then compares ten features of the frame
the ARM wrote into IROM word 8192 against the ARM's own ten words at 9232.
That IROM data window does not exist any more: v1.12.0 cut the IROM to 2048
words (`board/board_top_ps_rec.sv`), so word 8192 wraps onto word 0 and would
overwrite the resident dispatcher -- exactly the v1.4.1 "FEATX clobbers the
dispatcher" failure, just with a different mechanism.

`build_featx_body()` is the same ten-feature arithmetic, wired to the **task
word** (M.3): the ARM already arms the frozen frame in the rv_zip tap buffer
(`idx32`) for every capture, so the body reads the *same* 1024 samples through
the CPU view of the tap window (idx26 = address, idx27 = data), computes the ten
features and pushes them into the rv_zip result area (idx28 = wptr, idx29 =
push, idx30 = publish length 10).  The PS then compares them with its own.

    idx26 tap address  -> idx27 {16'h0, tap[addr]}   (v << 4, 12-bit code >> 4)
    idx28 = 0          -> wptr = 0 and "I took the frame" (tap_ready -> busy)
    idx29 = feature    -> push, wptr++               (10 words, fixed order)
    idx30 = 10         -> publish: res_len = 10, res_done = 1, tap_busy = 0

Feature order (== the PS `feat10()` order, frozen):
    min, max, sum, zc(zcf+zcl), zcf, zcl, above, alm, almn, trig

Same contract as `gen_rv_zip.build_body()` / `gen_rv_deep.build_body()`:
the body is position independent, carries **no** identity publication (the
dispatcher owns idx55/57/59) and ends with a `dispatch_park: j dispatch_park`
sentinel that `sim/gen_rv_dispatch.py` patches into `j <its done label>`.
"""

FEATX_NS = 1024                      # tap frame length (board/rv_zip.sv FRAME_N)


def feat10_ref(samples):
    """Reference for the ten features, in the frozen order.

    Written from the spec independently of the RV32I text in
    `build_featx_body()` (the TB has a third, SV implementation).  Same integer
    semantics as the hard-coded FEATX image:
      min/max  12-bit code
      sum      mod 2^32 (n <= 1024 x 4095 -> never wraps in practice)
      above    v > 2048
      almn     v < 1536 or v > 2560        (alm = almn != 0)
      zcf/zcl  prev < 2048 && v >= 2048 / prev >= 2048 && v < 2048
      zc       zcf + zcl;  trig = zcf != 0
    """
    n = len(samples)
    mn = samples[0]
    mx = samples[0]
    s = 0
    above = 0
    almn = 0
    zcf = 0
    zcl = 0
    prev = samples[0]
    for i, v in enumerate(samples):
        if v < mn:
            mn = v
        if v > mx:
            mx = v
        s = (s + v) & 0xFFFFFFFF
        if v > 2048:
            above += 1
        if (v < 1536) or (v > 2560):
            almn += 1
        if i != 0:
            if prev >= 2048:
                if v < 2048:
                    zcl += 1
            else:
                if v >= 2048:
                    zcf += 1
        prev = v
    return [mn, mx, s, (zcf + zcl) & 0xFFFFFFFF, zcf, zcl, above,
            1 if almn else 0, almn, 1 if zcf else 0]


_LAST_FEATX_ASM = None


def build_featx_body():
    """One-shot FEATX body for the resident dispatcher (sim/gen_rv_dispatch.py).

    Returns (words, park_index).  `park_index` is the word index of the
    `dispatch_park: j dispatch_park` sentinel; the dispatcher generator patches
    it into `j <its done label>` when it places the body at its final address.
    """
    global _LAST_FEATX_ASM
    a = Asm()

    # ---- prologue: MMIO base + take the frozen frame ---------------------
    a("lui s1, 0x10000")               # s1 = MMIO 0x1000_0000
    # idx28 = 0: wptr = 0 and "I took the frame" (only accepted if tap_ready,
    # which the PS armed before posting task 3); it also sets tap_busy, which
    # is what makes the later idx30 publish go through (board/rv_zip.sv:292).
    a("sw x0, 0x70(s1)")               # MM_RES_ADDR  = 28*4
    a("mv s6, x0")                     # i = 0
    a("mv s9, x0")                     # sum
    a("mv s10, x0")                    # zcf (low -> high crossings)
    a("mv s11, x0")                    # zcl (high -> low crossings)
    a("mv a0, x0")                     # above (> 2048)
    a("mv a1, x0")                     # almn  (< 1536 or > 2560)
    a("li s2, %d" % FEATX_NS)          # loop bound (body-local, not dispatcher)
    # ---- sample 0 --------------------------------------------------------
    a("sw x0, 0x68(s1)")               # MM_TAP_ADDR = 26*4: addr = 0
    a("lw a3, 0x6C(s1)")               # MM_TAP_DATA = 27*4: {16'h0, v<<4}
    a("srli a3, a3, 4")                # 12-bit code
    a("mv s7, a3")                     # min
    a("mv s8, a3")                     # max
    a("mv a2, a3")                     # prev
    a("add s9, s9, a3")                # sum
    # sample 0 is not special for above/alm (only for the zero-crossing test,
    # which needs a previous sample) -- the standalone FEATX image counts it too
    a("li t1, 2048")
    a("bgeu t1, a3, featx_above0_ok")
    a("addi a0, a0, 1")
    a.label("featx_above0_ok")
    a("li t1, 1536")
    a("bltu a3, t1, featx_alm0_hit")
    a("li t1, 2560")
    a("bgeu t1, a3, featx_alm0_ok")
    a.label("featx_alm0_hit")
    a("addi a1, a1, 1")
    a.label("featx_alm0_ok")
    a("addi s6, s6, 1")
    # ---- samples 1..1023 -------------------------------------------------
    a.label("featx_loop")
    a("beq s6, s2, featx_done")
    a("sw s6, 0x68(s1)")               # idx26 = i
    a("lw a3, 0x6C(s1)")               # idx27 = tap[i]
    a("srli a3, a3, 4")                # 12-bit code
    # min / max (unsigned: samples are 0..4095)
    a("bltu s7, a3, featx_min_ok")     # min < v: not smaller -> skip
    a("mv s7, a3")
    a.label("featx_min_ok")
    a("bltu s8, a3, featx_max_take")
    a("j featx_max_ok")
    a.label("featx_max_take")
    a("mv s8, a3")
    a.label("featx_max_ok")
    a("add s9, s9, a3")                # sum (mod 2^32)
    # above: v > 2048
    a("li t1, 2048")
    a("bgeu t1, a3, featx_above_ok")
    a("addi a0, a0, 1")
    a.label("featx_above_ok")
    # alm window: v < 1536 or v > 2560
    a("li t1, 1536")
    a("bltu a3, t1, featx_alm_hit")
    a("li t1, 2560")
    a("bgeu t1, a3, featx_alm_ok")
    a.label("featx_alm_hit")
    a("addi a1, a1, 1")
    a.label("featx_alm_ok")
    # zero crossings around 2048 (i >= 1, so prev is always valid)
    a("li t1, 2048")
    a("bltu a2, t1, featx_prev_low")
    a("bgeu a3, t1, featx_zc_done")    # prev high, v high: no crossing
    a("addi s11, s11, 1")              # falling
    a("j featx_zc_done")
    a.label("featx_prev_low")
    a("bltu a3, t1, featx_zc_done")    # prev low, v low: no crossing
    a("addi s10, s10, 1")              # rising
    a.label("featx_zc_done")
    a("mv a2, a3")
    a("addi s6, s6, 1")
    a("j featx_loop")
    # ---- derived flags + publish the ten words ---------------------------
    a.label("featx_done")
    a("add t2, s10, s11")              # zc = zcf + zcl
    a("mv t1, x0")                     # alm = (almn != 0)
    a("beq a1, x0, featx_alm_flag_done")
    a("addi t1, x0, 1")
    a.label("featx_alm_flag_done")
    a("mv t3, x0")                     # trig = (zcf != 0)
    a("beq s10, x0, featx_trig_flag_done")
    a("addi t3, x0, 1")
    a.label("featx_trig_flag_done")
    # push order == feat10() order (frozen): min,max,sum,zc,zcf,zcl,above,alm,almn,trig
    for reg in ("s7", "s8", "s9", "t2", "s10", "s11", "a0", "t1", "a1", "t3"):
        a("sw %s, 0x74(s1)" % reg)     # MM_RES_DATA = 29*4
    a("li t4, 10")
    a("sw t4, 0x78(s1)")               # MM_RES_LEN = 30*4: publish len = 10
    # ---- park: the dispatcher patches this into `j <done>` ---------------
    a.label("dispatch_park")
    a("j dispatch_park")
    _LAST_FEATX_ASM = a
    labels, _total = a._layout()
    return a.assemble(), labels["dispatch_park"] // 4


# ---------------------------------------------------------------------------
# 3. Emit
# ---------------------------------------------------------------------------

def write_hex(path, words):
    with open(path, "w", encoding="ascii", newline="\n") as f:
        for w in words:
            f.write("%08x\n" % w)


def write_header(path, words, name):
    lines = []
    lines.append("/* SPDX-License-Identifier: Apache-2.0")
    lines.append(" * GENERATED by sim/gen_rv_prog.py -- do not edit by hand.")
    lines.append(" *")
    lines.append(" * %s" % name)
    lines.append(" * %d words: the RVLOAD image (FEATVER=0x%08x)." % (
        len(words), FEATVER_LOADED))
    lines.append(" * The boot IROM image (prog.hex) is the same program with")
    lines.append(" * FEATVER=0x%08x, so criterion #22 can tell which one is running." %
                 FEATVER_BOOT)
    lines.append(" */")
    lines.append("#ifndef RV_PROG_H")
    lines.append("#define RV_PROG_H")
    lines.append("")
    lines.append("#define RV_PROG_WORDS %dU" % len(words))
    lines.append("#define RV_PROG_FEATVER 0x%08XUL" % FEATVER_LOADED)
    lines.append("")
    lines.append("static const unsigned int rv_prog_words[RV_PROG_WORDS] = {")
    for i in range(0, len(words), 6):
        chunk = words[i:i + 6]
        lines.append("    " + " ".join("0x%08XU," % w for w in chunk))
    lines.append("};")
    lines.append("")
    lines.append("#endif /* RV_PROG_H */")
    lines.append("")
    with open(path, "w", encoding="ascii", newline="\n") as f:
        f.write("\n".join(lines))


def selftest():
    """Encode the instructions we have golden words for (from sim/prog.hex)."""
    a = Asm()
    a("lui x1, 0x1")
    a("addi x2, x0, 5")
    a("addi x3, x0, 7")
    a("add x4, x2, x3")
    a("sw x4, 0(x1)")
    a("lw x6, 0(x1)")
    a("add x7, x6, x2")
    a("beq x2, x3, tgt")
    a("add x8, x2, x3")
    a.label("tgt")
    a("jal x0, end")
    a("addi x9, x0, 0x7FF")
    a.label("end")
    a("ori x10, x0, 0x03F")
    a("ecall")
    a("nop")
    got = a.assemble()
    want = [0x000010b7, 0x00500113, 0x00700193, 0x00310233, 0x0040a023,
            0x0000a303, 0x002303b3, 0x00310463, 0x00310433, 0x0080006f,
            0x7ff00493, 0x03f06513, 0x00000073, 0x00000013]
    ok = True
    for i, (g, w) in enumerate(zip(got, want)):
        if g != w:
            ok = False
            print("  FAIL word %d: got 0x%08x want 0x%08x" % (i, g, w))
    if len(got) != len(want):
        ok = False
        print("  FAIL length %d != %d" % (len(got), len(want)))
    # the real programs must assemble and only differ by the FEATVER constant
    boot = build_program(FEATVER_BOOT)
    load = build_program(FEATVER_LOADED)
    diff = [i for i, (x, y) in enumerate(zip(boot, load)) if x != y]
    if len(boot) != len(load) or len(diff) != 1:
        ok = False
        print("  FAIL boot/loaded differ in %d words (want exactly 1: the addi)"
              % len(diff))
    if not (0 < len(boot) <= 4096):
        ok = False
        print("  FAIL program size %d not in 1..4096" % len(boot))
    print("== gen_rv_prog selftest: %s (%d words, boot/loaded differ in %s) =="
          % ("PASS" if ok else "FAIL", len(boot), diff))
    return 0 if ok else 1


def main(argv):
    if "--selftest" in argv:
        return selftest()
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    boot = build_program(FEATVER_BOOT)
    loaded = build_program(FEATVER_LOADED)
    hex_path = os.path.join(root, "prog.hex")
    hdr_path = os.path.join(root, "sw", "ps", "rv_prog.h")
    write_hex(hex_path, boot)
    write_header(hdr_path, loaded, "RVLOAD built-in image")
    print("prog.hex      : %d words -> %s" % (len(boot), hex_path))
    print("sw/ps/rv_prog.h: %d words -> %s" % (len(loaded), hdr_path))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
