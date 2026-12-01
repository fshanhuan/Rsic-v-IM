#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""tools/check_nettype.py -- catch the one RTL mistake only Vivado reports.

Why this exists
---------------
`board/rv_zip.sv`, `board/rv_bridge.sv`, `board/rec_mmio.sv` and
`board/deep_mem.sv` start with `` `default_nettype none ``.  Under that
directive Vivado refuses an ANSI port declared `input logic`:

    [Synth 8-6735] net type must be explicitly specified for 'clk'
                   when default_nettype is none

iverilog accepts it silently, so the 30-check offline gate stays green while
synthesis dies 8 minutes into a 35-minute bitstream build.  It has now cost
two builds (rv_zip on 2026-12-01, deep_mem on the same day), which is exactly
the kind of thing a grep can prevent.

Rule
----
In any *.sv file that contains `` `default_nettype none ``, every `input`
port must name a net type (`wire`) or be left untyped -- `logic`/`reg`/`bit`
as an input type is an error.  Outputs may keep `logic` (that is what
rv_bridge.sv does and it synthesises fine).

Usage
-----
    python tools/check_nettype.py            # repo-relative, from anywhere
    python tools/check_nettype.py --list     # also print the files scanned

Exit code 0 = clean, 1 = at least one offender.
"""

from __future__ import annotations

import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SCAN_DIRS = ("board", "rtl")

NETTYPE_NONE = re.compile(r"`default_nettype\s+none")
# `input logic clk`, `input reg [3:0] x`, `input bit y` -- but not `input wire`
INPUT_BAD = re.compile(r"(?m)^\s*input\s+(?:var\s+)?(logic|reg|bit)\b")


def scan(verbose: bool = False) -> tuple[list[tuple[str, int, str]], int, int]:
    bad: list[tuple[str, int, str]] = []
    scanned = 0
    with_directive = 0
    for d in SCAN_DIRS:
        full = os.path.join(ROOT, d)
        if not os.path.isdir(full):
            continue
        for name in sorted(os.listdir(full)):
            if not name.endswith(".sv"):
                continue
            path = os.path.join(full, name)
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
            except OSError:
                continue
            scanned += 1
            if not NETTYPE_NONE.search(text):
                continue
            with_directive += 1
            if verbose:
                print("scan %s/%s (has default_nettype none)" % (d, name))
            for m in INPUT_BAD.finditer(text):
                line = text.count("\n", 0, m.start()) + 1
                snippet = text[m.start():text.find("\n", m.start())].strip()
                bad.append((os.path.join(d, name), line, snippet))
    if verbose:
        print("scanned %d .sv files under %s" % (scanned, ", ".join(SCAN_DIRS)))
    return bad, scanned, with_directive


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="input logic under default_nettype none")
    ap.add_argument("--list", action="store_true", help="print what was scanned")
    args = ap.parse_args(argv)

    bad, scanned, with_directive = scan(verbose=args.list)
    print("== check_nettype: %d/%d scanned file(s) declare default_nettype none, "
          "%d offender(s)" % (with_directive, scanned, len(bad)))
    for path, line, snippet in bad:
        print("%s:%d: ERROR: %s   (use `input wire ...`)" % (path, line, snippet))
    if bad:
        print("== check_nettype: FAIL ==")
        return 1
    print("== check_nettype: PASS (no `input logic` under default_nettype none) ==")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
