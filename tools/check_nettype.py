#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""tools/check_nettype.py -- catch the RTL mistakes only Vivado reports.

Why this exists
===============
Rule 1 (2026-12-01).  `board/rv_zip.sv`, `board/rv_bridge.sv`,
`board/rec_mmio.sv` and `board/deep_mem.sv` start with `` `default_nettype none ``.
Under that directive Vivado refuses an ANSI port declared `input logic`:

    [Synth 8-6735] net type must be explicitly specified for 'clk'
                   when default_nettype is none

iverilog accepts it silently, so the offline gate stays green while synthesis
dies 8 minutes into a 35-minute bitstream build.  It has now cost two builds
(rv_zip on 2026-12-01, deep_mem on the same day).

    In any *.sv file that contains `` `default_nettype none ``, every `input`
    *port* must name a net type (`wire`) or be left untyped -- `logic`/`reg`/
    `bit` as an input type is an error.  Outputs may keep `logic` (that is what
    rv_bridge.sv does and it synthesises fine).

    Function/task arguments are NOT affected: `function ... (input logic [5:0] i)`
    declares a *variable* formal, not a net, and `default_nettype` does not apply
    to it.  Rule 1 therefore skips `function`/`task` bodies (awg_dds.sv has
    multi-line formal lists that would otherwise look like ports).

Rule 2 (v1.0.0, R7).  The other half of the same trap: a file *without*
`` `default_nettype none `` cannot hit Synth 8-6735, but it also lets an
implicit 1-bit wire be created by a typo in a port connection -- a class of bug
that is silent in simulation and in synthesis.  So every *.sv under board/ and
rtl/ must declare `` `default_nettype none `` near the top (and should restore
`` `default_nettype wire `` at the end, because the directive is not
file-scoped in a compilation unit).

    A file that is NOT in LEGACY_MISSING and does not declare the directive is
    an ERROR (that is the rule that bites for all new code).
    LEGACY_MISSING is a FROZEN baseline of the files that predate the rule: the
    v1.0.0 minimum-risk set only allowed touching
    board/{xadc_sampler,awg_dds,board_top_ps_rec}.sv (+ deep_mem.sv), so the
    other 55 files cannot be changed in the same commit.  They are reported as
    TODO (count only; names with --list) and do not fail the gate.
    `--strict` promotes those baseline leftovers to errors, i.e. it is the
    "migration finished" switch; `--warn-only` downgrades rule 2 to warnings so
    a staged adoption can keep CI green.

Usage
=====
    python tools/check_nettype.py            # repo-relative, from anywhere
    python tools/check_nettype.py --list     # also print the files scanned / baseline TODOs
    python tools/check_nettype.py --warn-only  # rule 2 only warns (exit 0 if rule 1 is clean)
    python tools/check_nettype.py --strict     # baseline leftovers are errors too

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
NETTYPE_WIRE = re.compile(r"`default_nettype\s+wire")
# `input logic clk`, `input reg [3:0] x`, `input bit y` -- but not `input wire`
INPUT_BAD = re.compile(r"(?m)^\s*input\s+(?:var\s+)?(logic|reg|bit)\b")
# `function ... endfunction` / `task ... endtask` spans: `input logic` in there is a
# variable formal, not a port (see "Why this exists", rule 1).
SUBROUTINE = re.compile(r"(?ms)^[ \t]*(?:function|task)\b.*?^[ \t]*end(?:function|task)\b")

# Frozen baseline of *.sv files that predate rule 2 (v1.0.0, 2026-12-01).
# Do not add to this list: a NEW file must carry the directive.  Shrinking it is
# good (see --strict).  Keys are "<dir>/<name>" exactly as scan() spells them.
LEGACY_MISSING = frozenset({
    # ---- board/ (31) ----
    "board/adc_sweep.sv", "board/adv7511_init.sv", "board/adv7511_rdregs.sv",
    "board/async_fifo.sv", "board/axil_slave.sv", "board/board_top.sv",
    "board/board_top_ila.sv", "board/board_top_ps.sv", "board/board_top_vivado.sv",
    "board/boot_loader.sv", "board/dac0832.sv", "board/dram_shared.sv",
    "board/font5x7.sv", "board/hdmi_meas.sv", "board/hdmi_timing.sv",
    "board/i2c_master.sv", "board/i2c_mmio.sv", "board/i2c_probe.sv",
    "board/meas_unit.sv", "board/ps_ctrl.sv", "board/rec_mmio_11-22.sv",
    "board/reset_sync.sv", "board/scope_display.sv", "board/soc_bus.sv",
    "board/sync_mem.sv", "board/sync_mem_dp.sv", "board/tb_board_top.sv",
    "board/trigger_unit.sv", "board/uart_report.sv", "board/uart_rx.sv",
    "board/uart_tx.sv",
    # ---- rtl/ (24) ----
    "rtl/add.sv", "rtl/ALU.sv", "rtl/Branch_Predictor.sv", "rtl/clint.sv",
    "rtl/Control.sv", "rtl/CSR.sv", "rtl/Data_hazard.sv", "rtl/DCache.sv",
    "rtl/EXU.sv", "rtl/ICache.sv", "rtl/IDU.sv", "rtl/IFU.sv", "rtl/LSU.sv",
    "rtl/MDU.sv", "rtl/MDU_pipelined.sv", "rtl/myCPU.sv", "rtl/para.sv",
    "rtl/plic_lite.sv", "rtl/Reg.sv", "rtl/RegisterFile.sv", "rtl/Reg_Stack.sv",
    "rtl/sext.sv", "rtl/soc_map.sv", "rtl/WBU.sv",
})


def subroutine_spans(text: str) -> list[tuple[int, int]]:
    """Character spans of function/task bodies (rule 1 skips them)."""
    return [(m.start(), m.end()) for m in SUBROUTINE.finditer(text)]


def scan(verbose: bool = False) -> dict:
    """Walk board/ and rtl/ and return every finding.

    keys: input_bad  -- rule 1 offenders  [(path, line, snippet)]
          missing    -- rule 2: (path) -> True if new, False if baseline
          no_restore -- `default_nettype none` without a `default_nettype wire`
          scanned / with_directive / declared / todo_baseline
    """
    input_bad: list[tuple[str, int, str]] = []
    missing_new: list[str] = []
    missing_legacy: list[str] = []
    no_restore: list[str] = []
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
            rel = "%s/%s" % (d, name)
            try:
                with open(path, "r", encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
            except OSError:
                continue
            scanned += 1
            if not NETTYPE_NONE.search(text):
                if rel in LEGACY_MISSING:
                    missing_legacy.append(rel)
                else:
                    missing_new.append(rel)
                continue
            with_directive += 1
            if not NETTYPE_WIRE.search(text):
                no_restore.append(rel)
            if verbose:
                print("scan %s (has default_nettype none)" % rel)
            spans = subroutine_spans(text)
            for m in INPUT_BAD.finditer(text):
                if any(a <= m.start() < b for a, b in spans):
                    continue                      # function/task formal, not a port
                line = text.count("\n", 0, m.start()) + 1
                snippet = text[m.start():text.find("\n", m.start())].strip()
                input_bad.append((rel, line, snippet))
    if verbose:
        print("scanned %d .sv files under %s" % (scanned, ", ".join(SCAN_DIRS)))
    return {
        "input_bad": input_bad,
        "missing_new": missing_new,
        "missing_legacy": missing_legacy,
        "no_restore": no_restore,
        "scanned": scanned,
        "with_directive": with_directive,
    }


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(
        description="`input logic` under default_nettype none + every .sv declares it")
    ap.add_argument("--list", action="store_true", help="print what was scanned")
    ap.add_argument("--warn-only", action="store_true",
                    help="rule 2 (missing `default_nettype none`) only warns")
    ap.add_argument("--strict", action="store_true",
                    help="rule 2: the LEGACY_MISSING baseline is an error too")
    args = ap.parse_args(argv)

    res = scan(verbose=args.list)
    bad = res["input_bad"]

    print("== check_nettype: %d/%d scanned file(s) declare default_nettype none, "
          "%d offender(s)" % (res["with_directive"], res["scanned"], len(bad)))
    for path, line, snippet in bad:
        print("%s:%d: ERROR: %s   (use `input wire ...`)" % (path, line, snippet))

    # ---- rule 2 ---------------------------------------------------------------
    rule2_fail = 0
    for rel in res["missing_new"]:
        print("%s: ERROR: missing `default_nettype none` "
              "(new file -- add it, and `default_nettype wire` at the end)" % rel)
        rule2_fail += 1
    for rel in res["missing_legacy"]:
        if args.strict and not args.warn_only:
            print("%s: ERROR: missing `default_nettype none` "
                  "(--strict: legacy baseline is an error)" % rel)
            rule2_fail += 1
        elif args.list:
            print("%s: TODO: missing `default_nettype none` "
                  "(legacy baseline, see LEGACY_MISSING)" % rel)
    for rel in res["no_restore"]:
        print("%s: WARN: `default_nettype none` without `default_nettype wire` "
              "(the directive leaks into the next file of the compilation unit)" % rel)
    print("== check_nettype: rule2 -- %d declarer(s), %d un-baselined missing, "
          "%d legacy baseline missing (--strict to enforce)"
          % (res["with_directive"], len(res["missing_new"]), len(res["missing_legacy"])))

    if args.warn_only and not bad:
        print("== check_nettype: PASS (--warn-only: rule 2 findings do not fail) ==")
        return 0
    if bad or rule2_fail:
        print("== check_nettype: FAIL ==")
        return 1
    print("== check_nettype: PASS (no `input logic` under default_nettype none; "
          "every non-legacy .sv declares it) ==")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
