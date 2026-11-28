#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# diag/chk_timing.py -- 时序余量闸门（读 Vivado report_timing_summary 文本报表）
"""时序闸门：解析 `reports/timing_*.rpt`，抓 WNS / WHS / 失败端点数 / 最差 hold 路径。

红线（`02_构建台账_重建.md` §红线）：
  * WHS < 0.015 ns 必须处理 —— hold 是这块板唯一的真余量（setup 的读数里有 ≈7.7 ns
    是"约束写 50 MHz、实跑 36.111 MHz"造成的虚假宽松）
  * `[Synth 8-7186]`（表没推断成 RAM）计数必须为 0
  * 未约束内部端点 / 无时钟必须为 0
本脚本管前两条：WHS 由 `--hold-floor` 闸，8-7186 由 `--synth-log` 闸
（check_timing 的"未约束端点"不在文本 timing report 里，须另跑 `check_timing` 命令）。

默认阈值：`--hold-floor 0.010`（台账原文：默认 0.010，跑门禁时用 0.015）。
因此门禁命令是：`python diag\\chk_timing.py --hold-floor 0.015`。

用法：
  <python> diag\\chk_timing.py --selftest
  <python> diag\\chk_timing.py --dir reports --hold-floor 0.015
  <python> diag\\chk_timing.py reports\\timing_m3.rpt
  <python> diag\\chk_timing.py --dir reports --synth-log reports\\synth.log
退出码：0 = 全部达标；1 = 有指标越线；2 = 找不到报表/IO 错误。
"""

from __future__ import annotations

import argparse
import glob
import os
import re
import sys
import tempfile
import shutil
from dataclasses import dataclass, field

DEFAULT_HOLD_FLOOR = 0.010     # 台账：默认 0.010，门禁用 0.015
DEFAULT_WNS_FLOOR = 0.0        # setup 负余量 = 直接不收敛
SYNTH_7186_MARK = "[Synth 8-7186]"

_NUM_RE = re.compile(r"^[-+]?(?:\d+\.?\d*|\.\d+|inf)$", re.IGNORECASE)


def _utf8_stdio():
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass


@dataclass
class TimingReport:
    path: str
    wns: float = None
    tns: float = None
    tns_fail: int = None
    tns_total: int = None
    whs: float = None
    ths: float = None
    ths_fail: int = None
    ths_total: int = None
    wpws: float = None
    tpws: float = None
    tpws_fail: int = None
    worst_hold: dict = None
    hold_path_count: int = 0
    notes: list = field(default_factory=list)

    @property
    def name(self):
        return os.path.basename(self.path)

    def fmt_hold_path(self):
        if not self.worst_hold:
            return "报表里没有 hold 路径详情（report_timing_summary 未导出路径段）"
        hp = self.worst_hold
        return "slack=%+.3f ns  %s -> %s" % (hp["slack"], hp["source"], hp["dest"])


def _to_float(token):
    try:
        return float(token)
    except ValueError:
        if token.lower().lstrip("+-") == "inf":
            return float("inf") if not token.startswith("-") else float("-inf")
        return None


def _numeric_row(line):
    tokens = line.split()
    if len(tokens) < 8:
        return None
    values = []
    for token in tokens:
        if not _NUM_RE.match(token):
            return None
        values.append(token)
    return values


def parse_report(text, path="<memory>"):
    """解析 Vivado `report_timing_summary` 文本报表。

    关键结构（Vivado 2020.x~2025.x 一致）：
        WNS(ns)  TNS(ns)  TNS Failing Endpoints  TNS Total Endpoints  WHS(ns)  THS(ns) ...
        -------  -------  ---------------------  -------------------  -------  -------
         -0.250   -1.234                     12                31312    0.008   -0.002 ...
    路径段以 `Slack (VIOLATED|MET) :  -0.008ns` 开头，下面跟 `Path Type: Hold (Min at ...)`。
    """
    report = TimingReport(path=path)
    lines = text.splitlines()

    header_idx = None
    for idx, line in enumerate(lines):
        if "WNS(ns)" in line and "WHS(ns)" in line:
            header_idx = idx
            break
    if header_idx is None:
        report.notes.append("找不到 Design Timing Summary 表头（WNS(ns)/WHS(ns)）")
        return report

    for line in lines[header_idx + 1: header_idx + 12]:
        values = _numeric_row(line)
        if not values:
            continue
        nums = [_to_float(v) for v in values]
        report.wns, report.tns = nums[0], nums[1]
        report.tns_fail, report.tns_total = int(nums[2]), int(nums[3])
        report.whs, report.ths = nums[4], nums[5]
        report.ths_fail, report.ths_total = int(nums[6]), int(nums[7])
        if len(nums) >= 12:
            report.wpws, report.tpws = nums[8], nums[9]
            report.tpws_fail = int(nums[10])
        break
    if report.wns is None:
        report.notes.append("表头找到了，但后面没有数值行（报表被截断？）")

    # ---- 路径段：最差 hold ----
    hold_paths = []
    for chunk in re.split(r"(?m)^(?=\s*Slack\s*\()", text):
        head = chunk[:1500]
        match = re.match(r"\s*Slack\s*\((VIOLATED|MET)\)\s*:\s*(-?\d+(?:\.\d+)?)\s*ns", head, re.IGNORECASE)
        if not match:
            continue
        ptype_match = re.search(r"Path Type:\s*([^\r\n]+)", head)
        ptype = ptype_match.group(1).strip() if ptype_match else ""
        is_hold = bool(re.search(r"hold|min delay", ptype, re.IGNORECASE))
        if not is_hold:
            continue
        src = re.search(r"Source:\s*(\S+)", head)
        dst = re.search(r"Destination:\s*(\S+)", head)
        hold_paths.append({
            "slack": float(match.group(2)),
            "status": match.group(1).upper(),
            "ptype": ptype,
            "source": src.group(1) if src else "?",
            "dest": dst.group(1) if dst else "?",
        })
    report.hold_path_count = len(hold_paths)
    if hold_paths:
        report.worst_hold = min(hold_paths, key=lambda p: p["slack"])
    return report


def evaluate(report, hold_floor=DEFAULT_HOLD_FLOOR, wns_floor=DEFAULT_WNS_FLOOR):
    """返回违反项列表（空 = 达标）。"""
    bad = []
    if report.wns is None or report.whs is None:
        bad.append("解析失败：%s" % "；".join(report.notes or ["没有 WNS/WHS"]))
        return bad
    if report.whs < hold_floor:
        bad.append("WHS %+.3f ns < hold-floor %.3f ns" % (report.whs, hold_floor))
    if report.ths_fail:
        bad.append("THS 失败端点 %d 个" % report.ths_fail)
    if report.wns < wns_floor:
        bad.append("WNS %+.3f ns < %.3f ns（setup 不收敛）" % (report.wns, wns_floor))
    if report.tns_fail:
        bad.append("TNS 失败端点 %d 个" % report.tns_fail)
    return bad


def print_report(report, hold_floor, wns_floor):
    bad = evaluate(report, hold_floor, wns_floor)
    status = "PASS" if not bad else "FAIL"
    print("%-34s WNS %+.3f  WHS %+.3f  setup_fail=%-5s hold_fail=%-5s  %s"
          % (report.name, report.wns if report.wns is not None else float("nan"),
             report.whs if report.whs is not None else float("nan"),
             report.tns_fail if report.tns_fail is not None else "?",
             report.ths_fail if report.ths_fail is not None else "?",
             status))
    print("    最差 hold 路径: %s" % report.fmt_hold_path())
    for note in report.notes:
        print("    注: %s" % note)
    for item in bad:
        print("    违反: %s" % item)
    return bad


def check_synth_log(path):
    """数 `[Synth 8-7186]`（"not inferred as ram"）。红线是 0。"""
    if not path:
        return None, []
    if not os.path.isfile(path):
        return None, ["找不到 synth 日志 %s" % path]
    hits = []
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        for lineno, line in enumerate(fh, 1):
            if SYNTH_7186_MARK in line:
                hits.append((lineno, line.strip()[:160]))
    return len(hits), hits


def collect_reports(paths, directory, pattern):
    files = []
    for path in paths:
        if os.path.isdir(path):
            files.extend(sorted(glob.glob(os.path.join(path, pattern))))
        elif os.path.isfile(path):
            files.append(path)
    if directory:
        files.extend(sorted(glob.glob(os.path.join(directory, pattern))))
    seen, out = set(), []
    for path in files:
        key = os.path.abspath(path).lower()
        if key in seen:
            continue
        seen.add(key)
        out.append(path)
    return out


def run(paths, directory, pattern, hold_floor, wns_floor, synth_log=None, quiet=False):
    files = collect_reports(paths, directory, pattern)
    if not files:
        where = directory or (paths[0] if paths else ".")
        print("错误：在 %s 下没找到 %s（先跑综合，或 --dir 指到 reports 目录）"
              % (where, pattern), file=sys.stderr)
        return 2
    print("== timing gate: %d 份报表  hold-floor=%.3f ns  wns-floor=%.3f ns =="
          % (len(files), hold_floor, wns_floor))
    violations = 0
    for path in files:
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as fh:
                text = fh.read()
        except OSError as exc:
            print("错误：读不了 %s：%s" % (path, exc), file=sys.stderr)
            return 2
        report = parse_report(text, path)
        violations += len(print_report(report, hold_floor, wns_floor))

    synth_count, synth_hits = check_synth_log(synth_log)
    if synth_count is not None:
        if synth_count:
            violations += 1
            print("synth 日志: %s 命中 %d 次（红线必须为 0）" % (SYNTH_7186_MARK, synth_count))
            for lineno, line in synth_hits[:5]:
                print("    line %d: %s" % (lineno, line))
        else:
            print("synth 日志: %s 命中 0 次（红线达标）" % SYNTH_7186_MARK)
    if synth_hits and synth_count is None:
        for item in synth_hits:
            print("错误：%s" % item, file=sys.stderr)
        return 2

    print("-" * 78)
    if violations:
        print("结论：%d 处越线 —— 退出码 1（WHS < %.3f 必须处理）" % (violations, hold_floor))
        return 1
    print("结论：全部达标 —— 退出码 0")
    return 0


# ---------------------------------------------------------------------------
# --selftest：两份内置假报表，一份必然失败、一份必然通过
# ---------------------------------------------------------------------------

_BAD_REPORT = """\
--------------------------------------------------------------------------------------
| Tool Version : Vivado v2025.2 (win64)
| Date         : Thu Nov 26 21:14:32 2026
| Design       : board_top_ps_rec_m3 (selftest fake: WHS=0.008)
| Device       : 7z020
--------------------------------------------------------------------------------------

Timing Summary Report

------------------------------------------------------------------------------------------------
| Design Timing Summary
| ---------------------
------------------------------------------------------------------------------------------------

    WNS(ns)      TNS(ns)  TNS Failing Endpoints  TNS Total Endpoints      WHS(ns)      THS(ns)  THS Failing Endpoints  THS Total Endpoints     WPWS(ns)     TPWS(ns)  TPWS Failing Endpoints  TPWS Total Endpoints
    -------      -------  ---------------------  -------------------      -------      -------  ---------------------  -------------------     --------     --------  ----------------------  --------------------
     -0.250       -1.234                     12                31312        0.008        0.000                      0                31312        1.234        0.000                       0                  12345  


Clock Summary
-------------
Clock      Waveform(ns)        Period(ns)      Frequency(MHz)
-----      ------------        ----------      --------------
clk_fpga_0 {0.000 13.750}      27.500          36.364


Timing Details
--------------
All values are worst case.

Slack (VIOLATED) :        -0.250ns  (required time - arrival time)
  Source:                 u_cpu/reg_a_reg/C
  Destination:            u_ram/addr_reg/D
  Path Group:             clk_fpga_0
  Path Type:              Setup (Max at Slow Process Corner)
  Requirement:            27.500ns
  Data Path Delay:        27.750ns

Slack (MET) :             0.012ns  (required time - arrival time)
  Source:                 u_dac/sine_lut_reg[2]/C
  Destination:            u_rec/dac_data_reg[5]/D
  Path Group:             clk_fpga_0
  Path Type:              Hold (Min at Slow Process Corner)
  Requirement:            0.000ns
  Data Path Delay:        0.211ns

Slack (MET) :             0.008ns  (required time - arrival time)
  Source:                 u_dac/sine_lut_reg[7]/C
  Destination:            u_rec/dac_data_reg[3]/D
  Path Group:             clk_fpga_0
  Path Type:              Hold (Min at Slow Process Corner)
  Requirement:            0.000ns
  Data Path Delay:        0.312ns
"""

_HOLD_VIOLATED_REPORT = """\
Timing Summary Report

------------------------------------------------------------------------------------------------
| Design Timing Summary
| ---------------------
------------------------------------------------------------------------------------------------

    WNS(ns)      TNS(ns)  TNS Failing Endpoints  TNS Total Endpoints      WHS(ns)      THS(ns)  THS Failing Endpoints  THS Total Endpoints
    -------      -------  ---------------------  -------------------      -------      -------  ---------------------  -------------------
      1.180        0.000                      0                31295       -0.011       -0.022                      2                31295  


Timing Details
--------------
Slack (VIOLATED) :        -0.011ns  (required time - arrival time)
  Source:                 u_dac/sine_lut_reg[9]/C
  Destination:            u_rec/dac_data_reg[1]/D
  Path Group:             clk_fpga_0
  Path Type:              Hold (Min at Slow Process Corner)
  Requirement:            0.000ns
"""

_GOOD_REPORT = """\
--------------------------------------------------------------------------------------
| Tool Version : Vivado v2025.2 (win64)
| Design       : board_top_ps_rec_qspi36 (selftest fake)
--------------------------------------------------------------------------------------

Timing Summary Report

------------------------------------------------------------------------------------------------
| Design Timing Summary
| ---------------------
------------------------------------------------------------------------------------------------

    WNS(ns)      TNS(ns)  TNS Failing Endpoints  TNS Total Endpoints      WHS(ns)      THS(ns)  THS Failing Endpoints  THS Total Endpoints     WPWS(ns)     TPWS(ns)  TPWS Failing Endpoints  TPWS Total Endpoints
    -------      -------  ---------------------  -------------------      -------      -------  ---------------------  -------------------     --------     --------  ----------------------  --------------------
      3.111        0.000                      0                31295        0.046        0.000                      0                31295        4.101        0.000                       0                  12001  


Timing Details
--------------
Slack (MET) :             3.111ns  (required time - arrival time)
  Source:                 u_cpu/pc_reg/C
  Destination:            u_irom/addr_reg/D
  Path Group:             clk_fpga_0
  Path Type:              Setup (Max at Slow Process Corner)

Slack (MET) :             0.046ns  (required time - arrival time)
  Source:                 u_dac/sine_lut_reg[0]/C
  Destination:            u_rec/dac_data_reg[0]/D
  Path Group:             clk_fpga_0
  Path Type:              Hold (Min at Slow Process Corner)
  Requirement:            0.000ns
"""


def selftest():
    _utf8_stdio()
    print("== chk_timing.py selftest：WHS=0.008 必须失败 / WHS=0.046 必须通过 ==")
    ok = True

    def check(name, condition, detail=""):
        nonlocal ok
        if condition:
            print("  [ok]   %s" % name)
        else:
            ok = False
            print("  [FAIL] %s%s" % (name, ("  <- " + detail) if detail else ""))

    tmp = tempfile.mkdtemp(prefix="chk_timing_selftest_")
    try:
        bad_path = os.path.join(tmp, "timing_fake_bad.rpt")
        good_path = os.path.join(tmp, "timing_fake_good.rpt")
        hold_path = os.path.join(tmp, "timing_fake_holdviol.rpt")
        with open(bad_path, "w", encoding="utf-8") as fh:
            fh.write(_BAD_REPORT)
        with open(good_path, "w", encoding="utf-8") as fh:
            fh.write(_GOOD_REPORT)
        with open(hold_path, "w", encoding="utf-8") as fh:
            fh.write(_HOLD_VIOLATED_REPORT)

        bad = parse_report(_BAD_REPORT, bad_path)
        good = parse_report(_GOOD_REPORT, good_path)
        holdviol = parse_report(_HOLD_VIOLATED_REPORT, hold_path)

        check("坏报表 WNS=-0.250 解析正确", abs(bad.wns + 0.250) < 1e-9, str(bad.wns))
        check("坏报表 WHS=0.008 解析正确", abs(bad.whs - 0.008) < 1e-9, str(bad.whs))
        check("坏报表 setup 失败端点数=12", bad.tns_fail == 12, str(bad.tns_fail))
        check("坏报表 hold 失败端点数=0", bad.ths_fail == 0, str(bad.ths_fail))
        check("坏报表抓到 2 条 hold 路径", bad.hold_path_count == 2, str(bad.hold_path_count))
        check("两条 hold 路径取最差的 0.008（不是 0.012）",
              bad.worst_hold and abs(bad.worst_hold["slack"] - 0.008) < 1e-9,
              str(bad.worst_hold and bad.worst_hold["slack"]))
        check("坏报表 hold 路径带 Source/Destination",
              bad.worst_hold and bad.worst_hold["source"] != "?" and bad.worst_hold["dest"] != "?",
              str(bad.worst_hold))
        check("hold 违例报表 WHS=-0.011 解析正确", abs(holdviol.whs + 0.011) < 1e-9, str(holdviol.whs))
        check("hold 违例报表 THS 失败端点=2", holdviol.ths_fail == 2, str(holdviol.ths_fail))
        check("hold 违例报表最差 hold 路径=-0.011",
              holdviol.worst_hold and abs(holdviol.worst_hold["slack"] + 0.011) < 1e-9,
              str(holdviol.worst_hold))
        check("好报表 WHS=0.046 解析正确", abs(good.whs - 0.046) < 1e-9, str(good.whs))
        check("好报表 WNS=+3.111 解析正确", abs(good.wns - 3.111) < 1e-9, str(good.wns))

        rc_bad = run([bad_path], None, "timing_*.rpt", 0.015, 0.0)
        check("坏报表在 hold-floor=0.015 下退出码 1（必须失败）", rc_bad == 1, "rc=%d" % rc_bad)
        check("hold 违例报表退出码 1", run([hold_path], None, "timing_*.rpt", 0.015, 0.0) == 1)
        check("好报表在 hold-floor=0.015 下退出码 0（必须通过）",
              run([good_path], None, "timing_*.rpt", 0.015, 0.0) == 0)
        check("好报表在 hold-floor=0.046 下仍通过（边界包含）",
              run([good_path], None, "timing_*.rpt", 0.046, 0.0) == 0)
        check("好报表在 hold-floor=0.0461 下失败（边界另一侧）",
              run([good_path], None, "timing_*.rpt", 0.0461, 0.0) == 1)

        # 只 WHS 掉线、setup 全好，也必须失败（这是档案唯一的真红线）
        whs_only = evaluate(bad, 0.015, 0.0)
        check("WHS=0.008 + setup 失败端点 12 时至少两处违反", len(whs_only) >= 2, str(whs_only))
        check("违反清单里点名 WHS 与 hold-floor",
              any("WHS" in item and "hold-floor" in item for item in whs_only), str(whs_only))

        # 只有 setup 坏了、hold 还行，也必须失败
        setup_only = _GOOD_REPORT.replace("      3.111", "     -0.111")
        setup_report = parse_report(setup_only, "setup_only")
        check("setup 负余量（WNS<0）单独也会判失败",
              bool(evaluate(setup_report, 0.015, 0.0)), str(evaluate(setup_report, 0.015, 0.0)))

        # 解析不出来的报表不能静默通过
        broken = parse_report("nothing useful here", "broken")
        check("解析失败 ⇒ 判失败（不会静默通过）", bool(evaluate(broken, 0.015, 0.0)))

        # 8-7186 红线
        synth_bad = os.path.join(tmp, "synth_bad.log")
        with open(synth_bad, "w", encoding="utf-8") as fh:
            fh.write("INFO: [Synth 8-7186] not inferred as ram: u_x/tbl_2\n"
                     "INFO: [Synth 8-7186] not inferred as ram: u_x/tbl_3\n")
        synth_good = os.path.join(tmp, "synth_good.log")
        with open(synth_good, "w", encoding="utf-8") as fh:
            fh.write("INFO: [Synth 8-6883] No latch inferred\n")
        count_bad, _ = check_synth_log(synth_bad)
        count_good, _ = check_synth_log(synth_good)
        check("synth 日志里 2 次 [Synth 8-7186] 数得出来", count_bad == 2, str(count_bad))
        check("干净 synth 日志命中 0 次", count_good == 0, str(count_good))
        check("带 8-7186 的门禁退出码 1",
              run([good_path], None, "timing_*.rpt", 0.015, 0.0, synth_log=synth_bad) == 1)
        check("无 8-7186 的门禁退出码 0",
              run([good_path], None, "timing_*.rpt", 0.015, 0.0, synth_log=synth_good) == 0)

        # 空目录：不能报成 PASS
        empty = os.path.join(tmp, "empty")
        os.makedirs(empty, exist_ok=True)
        check("空目录返回 2（不是 0）",
              run([], empty, "timing_*.rpt", 0.015, 0.0) == 2)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    print("")
    print("== chk_timing selftest: %s ==" % ("PASS（两侧都验过）" if ok else "FAIL —— 闸门逻辑有 bug"))
    return 0 if ok else 1


# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

def main(argv=None):
    _utf8_stdio()
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    parser = argparse.ArgumentParser(
        prog="chk_timing.py",
        description="时序闸门：解析 reports/timing_*.rpt 的 WNS/WHS/失败端点/最差 hold 路径")
    parser.add_argument("paths", nargs="*", help="报表文件或目录（也可用 --dir）")
    parser.add_argument("--dir", default=os.path.join(root, "reports"),
                        help="报表目录（默认 <repo>/reports）")
    parser.add_argument("--glob", default="timing_*.rpt", help="文件名通配（默认 timing_*.rpt）")
    parser.add_argument("--hold-floor", type=float, default=DEFAULT_HOLD_FLOOR,
                        help="WHS 下限 ns（默认 %.3f；门禁用 0.015）" % DEFAULT_HOLD_FLOOR)
    parser.add_argument("--wns-floor", type=float, default=DEFAULT_WNS_FLOOR,
                        help="WNS 下限 ns（默认 0.0）")
    parser.add_argument("--synth-log", default=None, help="综合日志路径（数 [Synth 8-7186]）")
    parser.add_argument("--all", action="store_true", help="兼容旧用法（= 扫 --dir 下全部）")
    parser.add_argument("--selftest", action="store_true", help="用内置假报表验证两侧判定")
    args = parser.parse_args(argv)

    if args.selftest:
        return selftest()
    if args.paths:
        return run(args.paths, None, args.glob, args.hold_floor, args.wns_floor, args.synth_log)
    return run([], args.dir, args.glob, args.hold_floor, args.wns_floor, args.synth_log)


if __name__ == "__main__":
    sys.exit(main())
