#!/usr/bin/env python3
"""Scan every committed RISC-V image for CPU-side MMIO accesses whose index
changes meaning under the 6-bit -> 7-bit decode change (idx >= 64).

Linear sweep with a tiny register-value tracker (lui / addi / add).  For each
load/store whose base register is known to be the MMIO base 0x1000_0000, report
the full 7-bit index (addr[8:2], the new decode) and the old 6-bit index
(addr[7:2], what the v1.3.2 bitstream produced).  Anything where they differ is
a place that changes behaviour.

Usage:  python sim/scan_mmio_alias.py [repo-root]
"""
import glob
import os
import sys

M32 = 0xFFFFFFFF
MMIO = 0x1000_0000


def sext12(x):
    x &= 0xFFF
    return x - 0x1000 if x & 0x800 else x


def sweep(words, path):
    regs = {}
    hits = []
    for pc, ins in enumerate(words):
        op = ins & 0x7F
        rd = (ins >> 7) & 0x1F
        f3 = (ins >> 12) & 0x7
        rs1 = (ins >> 15) & 0x1F
        if op == 0x37:                                    # lui
            regs[rd] = ins & 0xFFFFF000
        elif op == 0x13 and f3 == 0:                      # addi
            if rs1 in regs:
                regs[rd] = (regs[rs1] + sext12(ins >> 20)) & M32
            else:
                regs.pop(rd, None)
        elif op == 0x33 and f3 == 0 and (ins >> 25) == 0:  # add
            rs2 = (ins >> 20) & 0x1F
            if rs1 in regs and rs2 in regs:
                regs[rd] = (regs[rs1] + regs[rs2]) & M32
            else:
                regs.pop(rd, None)
        elif op in (0x03, 0x23):                          # lw / sw
            base = regs.get(rs1)
            if op == 0x03:
                imm = sext12(ins >> 20)                   # I-type
            else:
                imm = (((ins >> 25) & 0x7F) << 5) | ((ins >> 7) & 0x1F)  # S-type
                imm = sext12(imm)
            if base is not None:
                addr = (base + imm) & M32
                if MMIO <= addr < MMIO + 0x8000:
                    idx7 = (addr >> 2) & 0x7F
                    idx6 = (addr >> 2) & 0x3F
                    hits.append((pc, op, addr, idx7, idx6))
        elif op != 0x00:
            # any other instruction that writes rd: forget its value
            if op not in (0x63, 0x6F, 0x23):              # branches/jal/stores don't write rd
                regs.pop(rd, None)
    return hits


def main(argv):
    root = argv[0] if argv else os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    files = sorted(glob.glob(os.path.join(root, "sim", "*.hex")) +
                   glob.glob(os.path.join(root, "*.hex")))
    total = 0
    affected = 0
    print("%-26s %-6s %s" % ("file", "hits", "idx >= 64 (behaviour changes)"))
    print("-" * 78)
    for path in files:
        words = []
        ok = True
        try:
            with open(path, "r", encoding="ascii", errors="replace") as f:
                for line in f:
                    line = line.strip()
                    if not line or line.startswith("//") or line.startswith("#"):
                        continue
                    try:
                        words.append(int(line, 16) & M32)
                    except ValueError:
                        ok = False
                        break
        except OSError:
            ok = False
        if not ok or not words:
            continue
        hits = sweep(words, path)
        if not hits:
            continue
        total += len(hits)
        big = [h for h in hits if h[3] != h[4]]
        affected += len(big)
        name = os.path.relpath(path, root)
        detail = ""
        if big:
            detail = " ".join("pc%d:0x%08X(idx %d vs old %d)" % (h[0], h[2], h[3], h[4])
                              for h in big[:6])
        print("%-26s %-6d %s" % (name, len(hits), detail if detail else "-"))
    print("-" * 78)
    print("MMIO accesses decoded: %d ; with idx >= 64 (changed): %d" % (total, affected))
    return 0 if affected == 0 else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
