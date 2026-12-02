#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
sim/gen_rv_deep_ref.py -- reference buckets for sim/tb_rv_deep_prog.sv (J1).

This is the *reference* half of the new end-to-end bench: the RTL half executes
sim/prog_deep.hex on the real CPU, this half computes what the 1024 result words
must be for each vector.  It does NOT touch gen_rv_deep.py (the generator and its
answer stay the single source of truth for the ramp vector): the ramp rows are
cross-checked against gen_rv_deep.ref_buckets(), so "same program, same formula"
is an assertion here, not a comment.

Vectors (the table is repeated verbatim in sim/tb_rv_deep_prog.sv -- if you edit
one side, edit the other; a mismatch shows up as a per-word compare failure, not
as a silent pass):

  #  name          pattern    n       G     seq
  0  ramp G=3      ramp        3072    3    0x0011
  1  tri  G=8      tri         8192    8    0x0022
  2  noise G=32    noise      32768   32    0x0033
  3  bnd  G=1      boundary    1024    1    0x0044
  4  full G=128    ramp      131072  128    0x0055

Record content (the 131072x16 deep memory the soft core scans):
  ramp     ((a * 7) & 0xFFF) << 4            -- exactly gen_rv_deep.dp_word(a)
  tri      triangle, period 128, 12-bit
  noise    splitmix32-style integer hash of a, low 12 bits
  boundary alternating 0x0000 / 0xFFF0       -- min=max, exercises the 0xFFF
                                              min seed and the 0 max seed
All words are left aligned by 4 (code = word >> 4), the same scale as every
other frame body in this repo.

Output: sim/deep_env_ref.hex, 5 x 1024 lines of %08x, vector-major:
  ref_words[v * 1024 + b] = {max[15:0], min[15:0]} for bucket b of vector v.

Usage:
    python sim/gen_rv_deep_ref.py
    python sim/gen_rv_deep_ref.py --stdout     # no file written
"""

import os
import sys
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import gen_rv_deep as g            # noqa: E402  (the ramp formula + its reference)

MASK32 = 0xFFFFFFFF
BUCKETS = 1024
SHIFT = 4


# ---------------------------------------------------------------------------
# 1. The record content patterns (16-bit, left aligned by 4)
# ---------------------------------------------------------------------------

def pat_ramp(a):
    """gen_rv_deep.dp_word(), called rather than copied."""
    return g.dp_word(a)


def pat_tri(a):
    t = a & 0x7F
    code = (t * 64) if (t < 64) else ((127 - t) * 64)
    return (code & 0xFFF) << SHIFT


def pat_noise(a):
    x = (a + 0x9E3779B9) & MASK32
    x ^= x >> 16
    x = (x * 0x7FEB352D) & MASK32
    x ^= x >> 15
    x = (x * 0x846CA68B) & MASK32
    x ^= x >> 16
    return (x & 0xFFF) << SHIFT


def pat_boundary(a):
    return 0xFFF0 if (a & 1) else 0x0000


PATTERNS = {
    "ramp": pat_ramp,
    "tri": pat_tri,
    "noise": pat_noise,
    "boundary": pat_boundary,
}

# name, pattern, n, G, seq   (G is implied but printed/asserted for readability)
VECTORS = [
    ("ramp G=3",   "ramp",     3072,   3, 0x11),
    ("tri G=8",    "tri",      8192,   8, 0x22),
    ("noise G=32", "noise",    32768, 32, 0x33),
    ("bnd G=1",    "boundary", 1024,   1, 0x44),
    ("full G=128", "ramp",    131072, 128, 0x55),
]


# ---------------------------------------------------------------------------
# 2. Reference: per bucket, {max << 16 | min} of the 12-bit codes
# ---------------------------------------------------------------------------

def ref_buckets(n, pattern):
    assert n >= BUCKETS and (n % BUCKETS) == 0, n
    gsize = n // BUCKETS
    fn = PATTERNS[pattern]
    out = []
    for b in range(BUCKETS):
        base = b * gsize
        vals = [fn(base + i) >> SHIFT for i in range(gsize)]
        out.append((max(vals) << 16) | min(vals))
    return out


def main(argv):
    words = []
    ok = True
    print("== gen_rv_deep_ref: %d vectors x %d buckets ==" % (len(VECTORS), BUCKETS))
    for v, (name, pattern, n, gwant, seq) in enumerate(VECTORS):
        assert n // BUCKETS == gwant, (name, n, gwant)
        ref = ref_buckets(n, pattern)
        # The ramp rows must equal gen_rv_deep's own reference function.  This
        # is the "same program, same formula" check -- not a copy/paste.
        if pattern == "ramp":
            want = g.ref_buckets(n)
            if ref != want:
                ok = False
                bad = [i for i in range(BUCKETS) if ref[i] != want[i]][:4]
                print("  FAIL %-12s != gen_rv_deep.ref_buckets(%d), first %s"
                      % (name, n, bad))
        print("  v%d %-12s n=%-6d G=%-3d seq=0x%04x  b0=0x%08x b1=0x%08x"
              % (v, name, n, gwant, seq, ref[0], ref[1]))
        words.extend(ref)

    assert len(words) == len(VECTORS) * BUCKETS
    crc = zlib.crc32(b"".join(w.to_bytes(4, "little") for w in words)) & MASK32
    print("  words=%d  crc32(le)=0x%08x" % (len(words), crc))

    if "--stdout" in argv:
        for w in words:
            print("%08x" % w)
        return 0 if ok else 1

    path = os.path.join(HERE, "deep_env_ref.hex")
    with open(path, "w", encoding="ascii", newline="\n") as f:
        for w in words:
            f.write("%08x\n" % w)
    print("  -> %s (%d lines)" % (path, len(words)))
    print("== gen_rv_deep_ref: %s ==" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
