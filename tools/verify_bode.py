#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""
verify_bode.py — 校验一次抓包里 `BODE` 回包的**数值自洽**（不只是"回得齐"）

为什么需要它：
  v1.2.0 的门禁只验了两件事 —— 回包长度对得上（n=256 的三行 2497 / 2971 / 13 B）
  和扫频期间不踩 2 s 私有看门狗。**没有一条判据看 `f=` / `a=` 里的数字对不对**。
  于是下面这些"算错了但看起来正常"的情形全都能过门禁：
    * 频点表等比错档（比如递推用 10^(2.3/n) 而不是 10^(2.3/(n-1))）：表仍然 256 个
      点、仍然递增，只是末点不是 19953 Hz；
    * 幅值整列 0 或 > 4095（12 位码溢出）：回包长度一点没变；
    * 同参数跑两次差 3 倍（扫频中途被别的命令打断、AWG 没 settle）：没人发现；
    * 16 点与 256 点两档互相对不上（一档走档案表、一档走 Q16 递推）：没人发现。
  本脚本吃一次抓包（`cap_*.txt`，或 `cap_*.bin` 原始字节流），把这些"算错了"的情形
  判成 FAIL，把"数据不足以判"的判据明确标成 SKIP —— **SKIP 不是 PASS**。

判据（每条都输出 PASS / FAIL / SKIP 与一句可读理由）：
  C1 点数        `n=` / `f=` / `a=`（或 `re=` / `im=`）的数字个数都等于 n；
  C2 频率序列    f 严格递增；相邻比 f[i+1]/f[i] 落在 [0.9r, 1.1r]，r = 10^(2.3/(n-1))；
                 n=12 是档案档位（100..19953 的 12 点表），不套这条比例判据；
  C3 幅值域      a 全部 > 0 且 <= 4095（12 位码值域）；中位数、偏离中位数 >30% 的
                 点数**只报告不判死**（真实频响可以有大起伏）；
  C4 重复性      同一文件里两次同 n 的运行：逐点 |Δa|/a <= 2%；
  C5 跨点数      同一文件里同时有 n1 < n2：把 n1 的每个频点按对数频率插到 n2 的表上，
                 >=1 kHz 的点 |ΔdB| = |20*log10(a1/a2)| <= 1 dB；<1 kHz 只报告
                 （低频泄漏大，帧长压不住一个周期时峰峰值本来就偏低）。

用法：
  python tools\\verify_bode.py artifacts\\logs\\cap_20261202_031203.txt
  python tools\\verify_bode.py artifacts\\logs\\cap_20261202_025009.txt --verbose

退出码：
  0 = 没有 FAIL（SKIP 单独计数，不算 FAIL 也不算 PASS）
  1 = 至少一条 FAIL
  2 = 输入不够：文件里没有可解析的 `# BODE n=...` 回包

实现：纯标准库（argparse / math / re / os / sys），不 import 任何本地模块。
BODE 回包是纯文本，不需要 tools/protocol.py 的帧解析。本脚本**故意不并进
scripts/offline_gate.ps1**：门禁是"每次改动都要跑"的固定 35 项，本脚本要喂一份
真抓包，属于按需诊断。
"""

import argparse
import math
import os
import re
import sys

# --- 常量 --------------------------------------------------------------------
MAX_CODE = 4095            # 12 位码值域，`a=` 是时域峰峰值（码值）
ARCH_PTS = 12              # 档案档位：100..19953 的 12 点表，不套等比判据
REPEAT_TOL = 0.02          # C4：逐点 |Δa|/a 的容差
CROSS_DB = 1.0             # C5：>=1 kHz 允许的 |ΔdB|
CROSS_KNEE_HZ = 1000.0     # C5：低于它只报告不判死（低频泄漏）
SHOW_MAX = 5               # 失败时最多列几个不和格的点
F_LO, F_HI = 100.0, 19953.0  # 频点表两端（只用于 --verbose 的提示）

BODE_MARK = re.compile(r"#\s*BODE\b")
KEYVAL = re.compile(r"\b(n|f|a|re|im|done)=([-\d,]*)")


# --- 解析 --------------------------------------------------------------------
def read_text(path):
    """抓包可能是 .txt，也可能是 .bin 原始字节流：两种都按"能找到文本就解析"处理。"""
    with open(path, "rb") as f:
        raw = f.read()
    try:
        return raw.decode("utf-8")
    except UnicodeDecodeError:
        # .bin 里有帧头/二进制脏字节，latin-1 保证 1 字节 = 1 字符、不会抛异常
        return raw.decode("latin-1")


def split_segments(text):
    """按 `# BODE` 切段：每段 = 一条 BODE 回包行（到下一个 `# BODE` 之前）。"""
    return [s for s in re.split(r"(?=#\s*BODE\b)", text) if BODE_MARK.match(s)]


def parse_segment(seg):
    """把一段里所有 `key=值列表` 抽成 dict；n / done 是标量，其余是 int 列表。"""
    out = {}
    for m in KEYVAL.finditer(seg):
        key, raw = m.group(1), m.group(2).strip(",")
        if key in ("n", "done"):
            out[key] = int(raw) if raw else None
        else:
            out[key] = [int(x) for x in raw.split(",") if x.strip()]
    return out


def collect_runs(text):
    """把段拼成一次完整的 BODE 运行：n/f/a 一段、re/im 一段、done 一段算一次。"""
    runs, cur = [], {}
    for seg in split_segments(text):
        d = parse_segment(seg)
        if not d:
            continue
        if any(k in cur for k in d):      # 同一个 key 又出现 = 上一条回包已经结束
            if cur:
                runs.append(cur)
            cur = {}
        cur.update(d)
        if "done" in d:
            runs.append(cur)
            cur = {}
    if cur:
        runs.append(cur)
    return runs


def is_complete(run):
    """一次能判的运行至少要 n 与 f；a 或 re/im 二者之一。"""
    if "n" not in run or "f" not in run or run["n"] is None:
        return False
    return ("a" in run) or ("re" in run and "im" in run)


def median(values):
    s = sorted(values)
    n = len(s)
    if n == 0:
        return 0.0
    return float(s[n // 2]) if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2.0


def interp_at(xs, ys, x):
    """在严格递增的 xs 上线性插值；x 落在表外返回 None。"""
    if not xs or x < xs[0] or x > xs[-1]:
        return None
    lo, hi = 0, len(xs) - 1
    while hi - lo > 1:
        mid = (lo + hi) // 2
        if xs[mid] <= x:
            lo = mid
        else:
            hi = mid
    if xs[hi] == xs[lo]:
        return float(ys[lo])
    t = (x - xs[lo]) / float(xs[hi] - xs[lo])
    return ys[lo] + t * (ys[hi] - ys[lo])


# --- 单次运行的判据 ----------------------------------------------------------
def check_counts(run):
    """C1：n / f / a（或 re、im）的数字个数都要等于 n。"""
    n = run["n"]
    parts, bad = [], []
    for key, label in (("f", "f"), ("a", "a"), ("re", "re"), ("im", "im")):
        if key in run:
            parts.append("%s=%d" % (label, len(run[key])))
            if len(run[key]) != n:
                bad.append("%s= 有 %d 个（应为 %d）" % (label, len(run[key]), n))
    if not parts:
        return "FAIL", "回包里既没有 f= 也没有 a= / re= / im=，无法判点数", []
    if bad:
        return "FAIL", "n=%d，%s" % (n, "；".join(bad)), []
    return "PASS", "n=%d，%s 个数字，全部等于 n" % (n, "、".join(parts)), []


def check_freq(run):
    """C2：严格递增；相邻比落在 [0.9r, 1.1r]（n=12 档案档位跳过比例判据）。"""
    f = run["f"]
    n = run["n"]
    if len(f) != n:
        return "SKIP", "f= 的点数（%d）与 n=%d 不符，C1 已 FAIL，这里不再重复判" % (len(f), n), []
    if n < 2:
        return "FAIL", "n=%d < 2，构不成扫频表" % n, []
    non_inc = [i for i in range(n - 1) if f[i + 1] <= f[i]]
    if non_inc:
        offs = [("#%d %d -> %d" % (i, f[i], f[i + 1])) for i in non_inc]
        return "FAIL", "不是严格递增：%d 处（%s）" % (len(non_inc), "，".join(offs[:SHOW_MAX])), offs
    if n == ARCH_PTS:
        return ("PASS",
                "12 点严格递增；相邻比判据**跳过** —— n=12 是档案档位"
                "（100..19953 的 12 点表），不套 r=10^(2.3/(n-1))",
                [])
    r = 10.0 ** (2.3 / (n - 1))
    lo, hi = 0.9 * r, 1.1 * r
    ratios = [f[i + 1] / float(f[i]) for i in range(n - 1)]
    offs = [(i, ratios[i]) for i in range(len(ratios)) if not (lo <= ratios[i] <= hi)]
    span = "相邻比 %.4f..%.4f" % (min(ratios), max(ratios))
    if offs:
        detail = ["#%d %d->%d 比 %.4f" % (i, f[i], f[i + 1], v) for i, v in offs]
        return ("FAIL",
                "%d 点严格递增，但 %d 处相邻比越界（允许 [%.4f, %.4f]，r=%.6f）"
                % (n, len(offs), lo, hi, r), detail)
    return ("PASS", "%d 点严格递增；%s 全部落在 [%.4f, %.4f]（r=%.6f）"
            % (n, span, lo, hi, r), [])


def check_amp(run):
    """C3：a 全部 > 0 且 <= 4095；中位数与 >30% 偏离点只报告。"""
    a = run.get("a")
    if not a:
        return "SKIP", "回包里没有 a=（只有 re/im），本判据无从判", []
    bad = [i for i, v in enumerate(a) if not (0 < v <= MAX_CODE)]
    if bad:
        detail = ["#%d a=%d" % (i, a[i]) for i in bad]
        hint = ""
        if max(a) > MAX_CODE:
            hint = "（提示：2026-11-29 之前的旧固件把 a= 当 FFT 幅度、不是 vpp，那种抓包会在这里 FAIL）"
        return ("FAIL", "a= 有 %d 个点不在 1..%d 内（最小 %d / 最大 %d）%s"
                % (len(bad), MAX_CODE, min(a), max(a), hint), detail)
    med = median(a)
    dev = [(i, abs(v - med)) for i, v in enumerate(a)]
    far = [i for i, dv in dev if med > 0 and dv > 0.3 * med]
    wide = ""
    if far:
        worst = max(far, key=lambda i: abs(a[i] - med))
        wide = "；最远一点 #%d a=%d（%.1f%%）" % (worst, a[worst], 100.0 * abs(a[worst] - med) / med)
    return ("PASS",
            "a 全部在 1..%d 内（最小 %d / 最大 %d）；中位数 %.0f，偏离中位数 >30%% 的点 %d 个"
            "（只报告，不判死）%s" % (MAX_CODE, min(a), max(a), med, len(far), wide), [])


# --- 跨运行判据 --------------------------------------------------------------
def check_repeat(runs):
    """C4：同一文件里两次同 n 的运行，逐点 |Δa|/a <= 2%。"""
    groups = {}
    for idx, run in enumerate(runs):
        groups.setdefault(run["n"], []).append((idx, run))
    dup = {n: g for n, g in groups.items() if len(g) >= 2}
    if not dup:
        have = "、".join("n=%d×%d" % (n, len(g)) for n, g in sorted(groups.items()))
        return "SKIP", "文件里没有两次同 n 的运行（找到 %s），重复性无从判" % have, []
    lines, offs, skipped = [], [], []
    for n, group in sorted(dup.items()):
        ref = group[0][1].get("a")
        if not ref or len(ref) != n:
            skipped.append("n=%d 第一次运行没有完整的 a=" % n)
            continue
        for idx, other in group[1:]:
            cur = other.get("a")
            if not cur or len(cur) != n:
                skipped.append("n=%d 第 %d 次运行没有完整的 a=" % (n, idx + 1))
                continue
            worst, worst_i = -1.0, -1
            for i in range(n):
                if ref[i] <= 0:
                    continue
                d = abs(cur[i] - ref[i]) / float(ref[i])
                if d > worst:
                    worst, worst_i = d, i
                if d > REPEAT_TOL:
                    offs.append((n, i, ref[i], cur[i], d))
            if worst_i < 0:
                worst_i, worst = 0, 0.0
            lines.append("n=%d：两次运行逐点最大 |Δa|/a = %.2f%%（#%d）"
                         % (n, 100.0 * worst, worst_i))
    if not lines and skipped:
        return "SKIP", "；".join(skipped), []
    if offs:
        detail = ["n=%d #%d a %d -> %d，差 %.2f%%" % (n, i, a0, a1, 100.0 * d)
                  for n, i, a0, a1, d in offs]
        return ("FAIL", "%d 个点超过 2%%（%s）" % (len(offs), "；".join(lines)), detail)
    return "PASS", "；".join(lines), []


def check_cross(runs):
    """C5：n1<n2 时，把 n1 的频点按对数频率插到 n2 的表上比 |ΔdB|。"""
    tables = {}
    for idx, run in enumerate(runs):
        n = run["n"]
        if n not in tables and run.get("a") and len(run["a"]) == n and len(run["f"]) == n:
            tables[n] = (run["f"], run["a"])
    if len(tables) < 2:
        have = "、".join("n=%d" % n for n in sorted(tables))
        if not have:
            have = "没有点数与 n 相符的 a= 表"
        return ("SKIP",
                "可用点数不足（%s），跨点数一致性需要 n1<n2 两档同时在场" % have, [])
    notes, offs, judged, low_max = [], [], 0, 0.0
    for n1 in sorted(tables):
        for n2 in sorted(tables):
            if n1 >= n2:
                continue
            f1, a1 = tables[n1]
            f2, a2 = tables[n2]
            xs2 = [math.log10(x) for x in f2]
            comparable = 0
            pair_judged = 0
            pair_low = 0.0
            for i in range(n1):
                if a1[i] <= 0:
                    continue
                x = math.log10(f1[i])
                a2i = interp_at(xs2, a2, x)
                if a2i is None or a2i <= 0:
                    continue
                comparable += 1
                db = abs(20.0 * math.log10(a1[i] / a2i))
                if f1[i] >= CROSS_KNEE_HZ:
                    pair_judged += 1
                    judged += 1
                    if db > CROSS_DB:
                        offs.append((n1, n2, i, f1[i], a1[i], a2i, db))
                else:
                    pair_low = max(pair_low, db)
            low_max = max(low_max, pair_low)
            notes.append("n=%d->%d：可比 %d 点，其中 >=1 kHz 判死 %d 点"
                         % (n1, n2, comparable, pair_judged))
    if judged == 0:
        return ("SKIP",
                "没有 >=1 kHz 的可比点（%s）；低于 1 kHz 只报告不判死，最大 |ΔdB| = %.2f"
                % ("；".join(notes), low_max), [])
    detail = ["n=%d vs %d  #%d f=%d Hz：a %d vs 插值 %.0f，|ΔdB|=%.2f"
              % (n1, n2, i, fh, a1, a2i, db) for n1, n2, i, fh, a1, a2i, db in offs]
    tail = "；<1 kHz 最大 |ΔdB| = %.2f（只报告）" % low_max if low_max else ""
    if offs:
        return ("FAIL", "%d 个 >=1 kHz 的点 |ΔdB| > %.1f dB（%s）%s"
                % (len(offs), CROSS_DB, "；".join(notes), tail), detail)
    return "PASS", "；".join(notes) + tail, []


# --- 输出 --------------------------------------------------------------------
def emit(status, name, msg, detail=None, verbose=False):
    mark = {"PASS": "[PASS]", "FAIL": "[FAIL]", "SKIP": "[SKIP]"}[status]
    print("  %s %-4s %s" % (mark, name, msg))
    if detail and (status == "FAIL" or verbose):
        for line in detail[:SHOW_MAX]:
            print("           - %s" % line)
        if len(detail) > SHOW_MAX:
            print("           - ...（共 %d 个，只列前 %d）" % (len(detail), SHOW_MAX))
    return status


def run_checks(path, runs, verbose):
    counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}
    print("== verify_bode: %s ==" % path)
    print("   找到 %d 次完整的 BODE 回包：%s"
          % (len(runs), "、".join("n=%d" % r["n"] for r in runs)))
    for idx, run in enumerate(runs):
        n = run["n"]
        if verbose:
            a = run.get("a") or []
            print("   run#%d n=%d  f=%d 点 %s..%s Hz  a=%d 点  re/im=%d/%d  done=%s"
                  % (idx + 1, n, len(run["f"]), run["f"][0], run["f"][-1],
                     len(a), len(run.get("re", [])), len(run.get("im", [])),
                     run.get("done")))
        for name, status, msg, detail in (
            ("C1",) + check_counts(run),
            ("C2",) + check_freq(run),
            ("C3",) + check_amp(run),
        ):
            counts[emit(status, name, msg, detail, verbose)] += 1
    for name, fn in (("C4", check_repeat), ("C5", check_cross)):
        status, msg, detail = fn(runs)
        counts[emit(status, name, msg, detail, verbose)] += 1
    total = sum(counts.values())
    verdict = "FAIL" if counts["FAIL"] else "PASS"
    print("== 结果：%s（%d PASS / %d FAIL / %d SKIP，共 %d 条）=="
          % (verdict, counts["PASS"], counts["FAIL"], counts["SKIP"], total))
    return 1 if counts["FAIL"] else 0


def main(argv=None):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    ap = argparse.ArgumentParser(
        description="校验一次抓包里 BODE 回包的数值自洽（点数/频点表/幅值/重复性/跨点数）")
    ap.add_argument("capture", help="cap_*.txt 或 cap_*.bin（原始字节流）")
    ap.add_argument("-v", "--verbose", action="store_true", help="打印解析细节与全部不和格的点")
    args = ap.parse_args(argv)

    if not os.path.isfile(args.capture):
        print("== verify_bode: %s ==" % args.capture)
        print("  打不开这个文件")
        print("== 结果：SKIP（输入不够）==")
        return 2

    text = read_text(args.capture)
    runs = [r for r in collect_runs(text) if is_complete(r)]
    if not runs:
        print("== verify_bode: %s ==" % args.capture)
        print("   没有找到可解析的 `# BODE n=...` 回包（要么抓包里没跑 BODE，要么回包被截断）")
        print("== 结果：SKIP（输入不够；退出码 2）==")
        return 2
    return run_checks(args.capture, runs, args.verbose)


if __name__ == "__main__":
    sys.exit(main())
