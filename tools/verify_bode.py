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
    * 16 点与 256 点两档互相对不上（一档走档案表、一档走 Q16 递推）：没人发现；
    * 同一次抓包里 `BODE <n>`（ARM 测）与 `BODE <n> auto`（PL 测）在同一批频点上
      对不上：这是两条**完全不同的实现**量同一个物理信号（ARM 逐点 settle + 时域
      max−min；PL 的 `bode_eng` 硬件扫频），谁错了今天没有任何判据看得见。
  本脚本吃一次抓包（`cap_*.txt`，或 `cap_*.bin` 原始字节流），把这些"算错了"的情形
  判成 FAIL，把"数据不足以判"的判据明确标成 SKIP —— **SKIP 不是 PASS**。

判据（每条都输出 PASS / FAIL / SKIP 与一句可读理由）：
  C1 点数        `n=` / `f=` / `a=`（或 `re=` / `im=`）的数字个数都等于 n；
  C2 频率序列    f 严格递增；相邻比 f[i+1]/f[i] 落在 [0.9r, 1.1r]，r = 10^(2.3/(n-1))；
                 n=12 是档案档位（100..19953 的 12 点表），不套这条比例判据；
  C3 幅值域      a 全部 > 0 且 <= 4095（12 位码值域）；中位数、偏离中位数 >30% 的
                 点数**只报告不判死**（真实频响可以有大起伏）；
  C4 重复性      同一文件里两次**同模式同 n** 的运行：逐点 |Δa|/a <= 2%；
  C5 跨点数      **同一模式内**同时有 n1 < n2：把 n1 的每个频点按对数频率插到 n2 的表上，
                 >=1 kHz 的点 |ΔdB| = |20*log10(a1/a2)| <= 1 dB；<1 kHz 只报告
                 （低频泄漏大，帧长压不住一个周期时峰峰值本来就偏低）；
  C6 跨模式      同一文件里 `BODE <n>`（ARM 测）与 `BODE <n> auto`（PL 测）在**同一批
                 频点**上比 `a=`：按频率配对（对数最近；且线性相对偏差
                 |Δf|/f_arm <= 2%，--pair-tol），>=1 kHz 逐点
                 |Δa|/max(a_arm,a_auto) <= 2%（--tol）；<1 kHz 只比比值 0.9..1.1、
                 越界只 WARN，不判 FAIL（低频泄漏，同 C5 的既有做法，交接 §5 坑 7）。
                 两边 `a=0` 的点跳过（平线/没波形，比值无意义）。
                 没有同 n 的两种模式 / 一个点都配不上 ⇒ SKIP（不是 PASS）。
                 模式按**回包形状**识别：有 `re=`/`im=` ⇒ arm；只有 `a=` ⇒ auto
                 （PL 只算 vpp，没有相位，见 scope_v1.c 的 `BODE auto` 取表段）。
                 两条路径的 `f=` 递推口径不同（ARM 把末点钉死 19953，PL 是纯 Q16 递推，
                 n=256 时末点 19541），所以**按频率配对、不按索引对齐**（交接 §2 A2）。
                 `a=` 两边都是 12 位 ADC 码值的时域峰峰值，同量纲、可比（§5 坑 7）。

用法：
  python tools\\verify_bode.py artifacts\\logs\\cap_20261202_031203.txt
  python tools\\verify_bode.py artifacts\\logs\\cap_20261202_025009.txt --verbose
  python tools\\verify_bode.py cap_cross.txt --tol 0.03 --pair-tol 0.03
  python tools\\verify_bode.py --selftest        # 不读抓包：用内联文本自检 C6 本身

退出码：
  0 = 没有 FAIL（SKIP 单独计数，不算 FAIL 也不算 PASS；**C6 的 SKIP 不改变退出码**，
      所以老的 `verify_bode.py <cap>` 仍然只看 C1..C5 有没有 FAIL）
  1 = 至少一条 FAIL
  2 = 输入不够：文件里没有可解析的 `# BODE n=...` 回包，或命令行参数非法
  --selftest 单独走一套：0 = 每个 case 都与预期一致，1 = 有 case 不符

实现：纯标准库（argparse / math / re / os / sys），不 import 任何本地模块。
BODE 回包是纯文本，不需要 tools/protocol.py 的帧解析。本脚本**故意不并进
scripts/offline_gate.ps1**：门禁是"每次改动都要跑"的固定 43 项，本脚本要喂一份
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
VDETAIL_MAX = 30           # --verbose 下最多列几条 C6 的"未配对/跳过"明细
F_LO, F_HI = 100.0, 19953.0  # 频点表两端（只用于 --verbose 的提示）

# --- C6（跨模式：`BODE <n>` ARM  vs  `BODE <n> auto` PL）------------------------
C6_KNEE_HZ = 1000.0        # 低于它只比比值、且只 WARN（低频泄漏，与 C5 同一条口径）
C6_TOL = 0.02              # >=1 kHz 逐点 |Δa|/max(a_arm, a_auto) 的默认容差（--tol）
C6_PAIR_TOL = 0.02         # 配对门槛 |f_arm - f_auto| / f_arm（--pair-tol）
C6_LOW_LO, C6_LOW_HI = 0.9, 1.1   # <1 kHz 只比 a_arm/a_auto 是否落在 [0.9, 1.1]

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
    """C4：同一文件里两次**同模式同 n** 的运行，逐点 |Δa|/a <= 2%。

    ★ 按 (mode, n) 分组：一份抓包里同时有 `BODE <n>`（ARM）与 `BODE <n> auto`（PL）时，
    两者 n 相同却**不是同一次运行的重复** —— 连频点表口径都不同（ARM 钉末点、PL 纯递推）。
    把它们当"重复性"逐索引比会误报 FAIL；跨模式是 C6 的活（按频率配对）。
    只含一种模式的抓包，分组与原来完全一样 ⇒ 老的用法输出不变。
    """
    groups = {}
    for idx, run in enumerate(runs):
        groups.setdefault((bode_mode(run), run["n"]), []).append((idx, run))
    n_modes = {}
    for mode, n in groups:
        n_modes.setdefault(n, set()).add(mode)

    def _sorted(items):
        return sorted(items, key=lambda kv: (kv[0][1], str(kv[0][0])))

    def label(n, mode):
        """同 n 只有一种模式时只写 n=..（与旧输出逐字一致）；两种都在时才带模式。"""
        return "n=%d" % n if len(n_modes.get(n, ())) < 2 else "n=%d(%s)" % (n, mode or "?")

    dup = {key: g for key, g in groups.items() if len(g) >= 2}
    if not dup:
        have = "、".join("%s×%d" % (label(n, m), len(g))
                         for (m, n), g in _sorted(groups.items()))
        return "SKIP", "文件里没有两次同 n 的运行（找到 %s），重复性无从判" % have, []
    lines, offs, skipped = [], [], []
    for (mode, n), group in _sorted(dup.items()):
        lbl = label(n, mode)
        ref = group[0][1].get("a")
        if not ref or len(ref) != n:
            skipped.append("%s 第一次运行没有完整的 a=" % lbl)
            continue
        for idx, other in group[1:]:
            cur = other.get("a")
            if not cur or len(cur) != n:
                skipped.append("%s 第 %d 次运行没有完整的 a=" % (lbl, idx + 1))
                continue
            worst, worst_i = -1.0, -1
            for i in range(n):
                if ref[i] <= 0:
                    continue
                d = abs(cur[i] - ref[i]) / float(ref[i])
                if d > worst:
                    worst, worst_i = d, i
                if d > REPEAT_TOL:
                    offs.append((lbl, i, ref[i], cur[i], d))
            if worst_i < 0:
                worst_i, worst = 0, 0.0
            lines.append("%s：两次运行逐点最大 |Δa|/a = %.2f%%（#%d）"
                         % (lbl, 100.0 * worst, worst_i))
    if not lines and skipped:
        return "SKIP", "；".join(skipped), []
    if offs:
        detail = ["%s #%d a %d -> %d，差 %.2f%%" % (lbl, i, a0, a1, 100.0 * d)
                  for lbl, i, a0, a1, d in offs]
        return ("FAIL", "%d 个点超过 2%%（%s）" % (len(offs), "；".join(lines)), detail)
    return "PASS", "；".join(lines), []


def check_cross(runs):
    """C5：**同一模式内** n1<n2 时，把 n1 的频点按对数频率插到 n2 的表上比 |ΔdB|。

    ★ 按 (mode, n) 分表：ARM 与 auto 是两条实现（f 递推口径都不同），跨模式该由 C6
    按频率配对来判，不是在这里插值。只含一种模式的抓包与旧行为逐字一致。
    """
    tables = {}
    for run in runs:
        n = run["n"]
        key = (bode_mode(run), n)
        if key not in tables and run.get("a") and len(run["a"]) == n and len(run["f"]) == n:
            tables[key] = (run["f"], run["a"])
    by_mode = {}
    for m, n in tables:
        by_mode.setdefault(m, []).append(n)
    multi = len(by_mode) > 1

    def tag(m, n):
        return ("%s n=%d" % (m, n)) if multi else ("n=%d" % n)

    if len(tables) < 2 or not any(len(ns) >= 2 for ns in by_mode.values()):
        have = "、".join(tag(m, n) for m, n in
                        sorted(tables, key=lambda k: (str(k[0]), k[1])))
        if not have:
            have = "没有点数与 n 相符的 a= 表"
        want = ("跨点数一致性需要同一模式内 n1<n2 两档同时在场" if multi
                else "跨点数一致性需要 n1<n2 两档同时在场")
        return ("SKIP", "可用点数不足（%s），%s" % (have, want), [])

    def pair_label(ma, n1, mb, n2):
        """单模式抓包与旧输出逐字一致（`n=4->12`）；两种模式都在时才带模式名。"""
        if multi:
            return "%s n=%d->%s n=%d" % (ma, n1, mb, n2)
        return "n=%d->%d" % (n1, n2)

    def vs_label(ma, n1, mb, n2):
        if multi:
            return "%s n=%d vs %s n=%d" % (ma, n1, mb, n2)
        return "n=%d vs %d" % (n1, n2)

    notes, offs, judged, low_max = [], [], 0, 0.0
    keys = sorted(tables, key=lambda k: (str(k[0]), k[1]))
    for ka in keys:
        for kb in keys:
            if ka[0] != kb[0] or ka[1] >= kb[1]:
                continue
            n1, n2 = ka[1], kb[1]
            la = pair_label(ka[0], n1, kb[0], n2)
            f1, a1 = tables[ka]
            f2, a2 = tables[kb]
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
                        offs.append((vs_label(ka[0], n1, kb[0], n2), i, f1[i], a1[i], a2i, db))
                else:
                    pair_low = max(pair_low, db)
            low_max = max(low_max, pair_low)
            notes.append("%s：可比 %d 点，其中 >=1 kHz 判死 %d 点"
                         % (la, comparable, pair_judged))
    if judged == 0:
        return ("SKIP",
                "没有 >=1 kHz 的可比点（%s）；低于 1 kHz 只报告不判死，最大 |ΔdB| = %.2f"
                % ("；".join(notes), low_max), [])
    detail = ["%s  #%d f=%d Hz：a %d vs 插值 %.0f，|ΔdB|=%.2f"
              % (lbl, i, fh, a1, a2i, db) for lbl, i, fh, a1, a2i, db in offs]
    tail = "；<1 kHz 最大 |ΔdB| = %.2f（只报告）" % low_max if low_max else ""
    if offs:
        return ("FAIL", "%d 个 >=1 kHz 的点 |ΔdB| > %.1f dB（%s）%s"
                % (len(offs), CROSS_DB, "；".join(notes), tail), detail)
    return "PASS", "；".join(notes) + tail, []


# --- C6：跨模式（ARM `BODE <n>` vs PL `BODE <n> auto`）----------------------
def bode_mode(run):
    """这条回包属于哪条实现：有 re=/im= ⇒ "arm"，只有 a= ⇒ "auto"。

    只看**回包形状**（抓包里没有命令行）：
      ARM 路径 fn_bode()        : `# BODE n= f= a=` / `# BODE re= im=` / `# BODE done=`
      PL  路径 bode_auto_fetch(): `# BODE n= f=`    / `# BODE a=`      / `# BODE done=`
    所以"有 re=/im="就一定是 ARM —— 哪怕同一次运行里也有 a=（ARM 的 a= 与相位同一次跑）。
    """
    if "re" in run or "im" in run:
        return "arm"
    if "a" in run and "f" in run:
        return "auto"
    return None


def group_by_mode(runs):
    """按 mode 分桶：{"arm": {n: run}, "auto": {n: run}}；同 mode 同 n **只留最后一次**。"""
    groups = {"arm": {}, "auto": {}}
    for run in runs:
        mode = bode_mode(run)
        if mode is not None:
            groups[mode][run["n"]] = run      # 后跑的覆盖先跑的
    return groups


def bode_table(run, n):
    """取 (f, a)；点数与 n 不符（回包被截断）⇒ None。"""
    f, a = run.get("f"), run.get("a")
    if not f or not a or len(f) != n or len(a) != n:
        return None
    return f, a


def check_cross_mode(runs, tol=C6_TOL, pair_tol=C6_PAIR_TOL):
    """C6：同一抓包里 ARM 与 auto 在同一批频点上比 `a=`。

    配对规则（交接 §2 A2）：对 ARM 的**每个**频点，在 auto 的频点表里找对数频率最近
    的那个（min |log f1 - log f2| / log f1），再要求**线性**相对偏差
    |f1 - f2| / f1 <= pair_tol —— 否则这个点记为 unpaired、不参与幅值比较。
    为什么门槛不直接用题面那个对数比值：|log f1 - log f2| / log f1 在 100 Hz 处把
    4% 的错档压成 0.85%，那样"100 Hz 对不上 104 Hz"会被误判成配上（自检 case F 钉这条）。
    对数最近只用来**选点**，门槛用物理上说得通的 |Δf|/f。

    返回 (status, msg, detail, vdetail, stats)；stats 给 --selftest 断言用。
    """
    groups = group_by_mode(runs)
    arms, autos = groups["arm"], groups["auto"]
    stats = {"paired": 0, "unpaired": 0, "skipped": 0, "judged": 0,
             "fails": 0, "warns": 0, "arm_n": sorted(arms), "auto_n": sorted(autos)}

    def _names(d):
        return "、".join("n=%d" % n for n in sorted(d)) if d else "（无）"

    common = sorted(set(arms) & set(autos))
    if not common:
        return ("SKIP",
                "抓包里没有同 n 的两种模式（ARM: %s；auto: %s），跨模式一致性无从判 —— "
                "要在**同一份**抓包里既有 `BODE <n>`（ARM）又有 `BODE <n> auto`（PL）"
                % (_names(arms), _names(autos)), [], [], stats)

    paired = unpaired = skipped = judged = 0
    fails, warns, notes, unpaired_lines = [], [], [], []
    worst = None        # (dev, f, n, i, a_arm, a_auto)  —— >=1 kHz 里最差的一点
    low_worst = None    # (ratio, f, n, i, a_arm, a_auto) —— <1 kHz 里偏离 1 最远的一点

    for n in common:
        run_a, run_b = arms[n], autos[n]
        ta, tb = bode_table(run_a, n), bode_table(run_b, n)
        if ta is None or tb is None:
            which = "ARM" if ta is None else "auto"
            notes.append("n=%d 的 %s 回包缺 f=/a= 或点数与 n 不符，这一档不参与比较"
                         % (n, which))
            continue
        fa, aa = ta
        fb, ab = tb
        log_fb = [(math.log(x) if x > 0 else None) for x in fb]
        n_paired = n_unpaired = n_skip = n_judged = 0
        for i in range(n):
            f1 = fa[i]
            if f1 <= 0:                      # 频点表本身坏了（C2 在管），这里不炸
                unpaired += 1
                n_unpaired += 1
                unpaired_lines.append("n=%d ARM #%d f=%d（非正，无法配对）" % (n, i, f1))
                continue
            lf1 = math.log(f1)
            best_j, best_d = -1, None
            for j in range(n):
                if log_fb[j] is None:
                    continue
                d = abs(lf1 - log_fb[j]) / lf1
                if best_d is None or d < best_d:
                    best_d, best_j = d, j
            if best_j < 0:
                unpaired += 1
                n_unpaired += 1
                unpaired_lines.append("n=%d ARM #%d f=%d：auto 的频点表里没有正频点"
                                      % (n, i, f1))
                continue
            f2 = fb[best_j]
            rel = abs(f1 - f2) / float(f1)
            if rel > pair_tol:
                unpaired += 1
                n_unpaired += 1
                unpaired_lines.append("n=%d ARM #%d f=%d -> auto #%d f=%d，偏 %.2f%% > %.2f%%"
                                      % (n, i, f1, best_j, f2,
                                         100.0 * rel, 100.0 * pair_tol))
                continue
            paired += 1
            n_paired += 1
            a1, a2 = aa[i], ab[best_j]
            if a1 <= 0 or a2 <= 0:           # 平线/没波形：比值没意义，跳过（不是 FAIL）
                skipped += 1
                n_skip += 1
                continue
            if f1 >= C6_KNEE_HZ:
                judged += 1
                n_judged += 1
                dev = abs(a1 - a2) / float(max(a1, a2))
                if worst is None or dev > worst[0]:
                    worst = (dev, f1, n, i, a1, a2)
                if dev > tol:
                    fails.append((n, i, f1, a1, a2, dev))
            else:
                ratio = a1 / float(a2)
                if ratio < C6_LOW_LO or ratio > C6_LOW_HI:
                    warns.append((n, i, f1, a1, a2, ratio))
                if low_worst is None or abs(math.log(ratio)) > abs(math.log(low_worst[0])):
                    low_worst = (ratio, f1, n, i, a1, a2)
        notes.append("n=%d：配对 %d / 未配 %d / 跳过 %d / 判死 %d（>=1 kHz）"
                     % (n, n_paired, n_unpaired, n_skip, n_judged))

    stats.update({"paired": paired, "unpaired": unpaired, "skipped": skipped,
                  "judged": judged, "fails": len(fails), "warns": len(warns)})

    if worst is not None:
        dev, fh, n, i, a1, a2 = worst
        worst_txt = ("最差 |Δa|/a 在 f=%d Hz 处为 %.2f%%（ARM a=%d vs auto a=%d）"
                     % (fh, 100.0 * dev, a1, a2))
    else:
        worst_txt = "最差 |Δa|/a：没有 >=1 kHz 的可比点"
    summary = ("配对 %d 点 / 未配 %d 点 / 跳过 %d 点（任一侧 a=0）/ %s"
               % (paired, unpaired, skipped, worst_txt))
    if low_worst is not None:
        ratio, fh, n, i, a1, a2 = low_worst
        summary += ("；<1 kHz 只报告：a_arm/a_auto 偏离 1 最远 %.3f @ f=%d Hz"
                    % (ratio, fh))
    if warns:
        summary += "，其中越出 [%.1f, %.1f] %d 点（只 WARN，不判 FAIL）" \
                   % (C6_LOW_LO, C6_LOW_HI, len(warns))

    head = ("n=%s：" % "、".join(str(x) for x in common)) if len(common) > 1 \
        else ("n=%d：" % common[0])
    if paired == 0:
        status = "SKIP"
        if unpaired > 0:
            lead = ("一个点都没配上（未配 %d 点：频率表对不齐或超出 --pair-tol %.2f%%），"
                    "没有可比数据" % (unpaired, 100.0 * pair_tol))
        else:
            lead = "没有可比数据（%s）" % ("；".join(notes) if notes else "两侧频点表都不可用")
        msg = head + lead + " —— " + summary
    elif judged == 0:
        status = "SKIP"
        msg = (head + "配上的点没有一个能判死（要么 a=0，要么全在 1 kHz 以下，"
               "低频只报告）—— " + summary)
    elif fails:
        status = "FAIL"
        msg = (head + "%d 个 >=1 kHz 的点 |Δa|/a > %.2f%% —— "
               % (len(fails), 100.0 * tol) + summary)
    else:
        status = "PASS"
        msg = (head + "%d 个 >=1 kHz 的点 |Δa|/a 全部 <= %.2f%% —— "
               % (judged, 100.0 * tol) + summary)

    detail = ["n=%d #%d f=%d Hz：ARM a=%d vs auto a=%d，|Δa|/a=%.2f%%"
              % (n, i, fh, a1, a2, 100.0 * dev)
              for n, i, fh, a1, a2, dev in fails]
    detail += ["n=%d #%d f=%d Hz：a_arm/a_auto=%.3f（<1 kHz，只 WARN）"
               % (n, i, fh, ratio) for n, i, fh, a1, a2, ratio in warns]
    vdetail = notes + unpaired_lines
    return status, msg, detail, vdetail, stats


# --- 输出 --------------------------------------------------------------------
def emit(status, name, msg, detail=None, verbose=False, verbose_detail=None):
    mark = {"PASS": "[PASS]", "FAIL": "[FAIL]", "SKIP": "[SKIP]"}[status]
    print("  %s %-4s %s" % (mark, name, msg))
    if detail and (status == "FAIL" or verbose):
        for line in detail[:SHOW_MAX]:
            print("           - %s" % line)
        if len(detail) > SHOW_MAX:
            print("           - ...（共 %d 个，只列前 %d）" % (len(detail), SHOW_MAX))
    if verbose_detail and verbose:
        for line in verbose_detail[:VDETAIL_MAX]:
            print("           · %s" % line)
        if len(verbose_detail) > VDETAIL_MAX:
            print("           · ...（共 %d 条，只列前 %d）"
                  % (len(verbose_detail), VDETAIL_MAX))
    return status


def run_checks(path, runs, verbose, tol=C6_TOL, pair_tol=C6_PAIR_TOL):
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
    status, msg, detail, vdetail, _stats = check_cross_mode(runs, tol, pair_tol)
    counts[emit(status, "C6", msg, detail, verbose, vdetail)] += 1
    total = sum(counts.values())
    verdict = "FAIL" if counts["FAIL"] else "PASS"
    print("== 结果：%s（%d PASS / %d FAIL / %d SKIP，共 %d 条）=="
          % (verdict, counts["PASS"], counts["FAIL"], counts["SKIP"], total))
    return 1 if counts["FAIL"] else 0


# --- 自检（--selftest）--------------------------------------------------------
# 全部用**内联构造**的文本，不依赖仓库里有没有真抓包：这里只回答"C6 判据本身对不对"，
# "板上的两条路径数值对不对"是喂真抓包时回答的（两件事别混）。
def _q16_ratio(n):
    """BODE_RATIO_Q16[n] = round(10^(2.3/(n-1)) × 65536)（与 scope_v1.c 同一公式）。"""
    return int(math.floor(10.0 ** (2.3 / (n - 1)) * 65536.0 + 0.5))


def _pl_freq(n):
    """PL（bode_eng）的频点表：纯 Q16 递推、**不钉末点** —— n=256 时末点 19541。"""
    r = _q16_ratio(n)
    f = [100]
    for _ in range(1, n):
        f.append(max(1, min((f[-1] * r + 32768) >> 16, 0xFFFFFF)))
    return f


def _arm_freq(n):
    """ARM（bode_freq_list）的频点表：同一递推，但末点**钉死** 19953。"""
    f = _pl_freq(n)
    f[-1] = 19953
    return f


def _mk_arm_text(n, f, a):
    """造一段 ARM 路径的回包（三行：n/f/a、re/im、done）—— 与 fn_bode() 的格式一致。"""
    re_ = [(i * 37) % 211 - 105 for i in range(n)]
    im_ = [(i * 53) % 211 - 105 for i in range(n)]
    return ("# BODE n=%d f=%s a=%s\n"
            "# BODE re=%s im=%s\n"
            "# BODE done=1\n"
            % (n, ",".join(map(str, f)), ",".join(map(str, a)),
               ",".join(map(str, re_)), ",".join(map(str, im_))))


def _mk_auto_text(n, f, a):
    """造一段 auto 路径的回包（三行：n/f、a、done）—— 与 bode_auto_fetch() 一致，没有 re/im。"""
    return ("# BODE n=%d f=%s\n# BODE a=%s\n# BODE done=1\n"
            % (n, ",".join(map(str, f)), ",".join(map(str, a))))


def _judge_text(text):
    runs = [r for r in collect_runs(text) if is_complete(r)]
    return runs, check_cross_mode(runs)


def run_selftest():
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    cases = []

    def add(title, text, want, subs=()):
        cases.append((title, text, want, subs))

    # A：必须 PASS —— a= 逐点差 <=1%，f 表只在末点差（19560 vs 19953 = 1.97% <= 2%）。
    n = 256
    fa = _arm_freq(n)
    aa = [3000 + (i % 7) * 3 for i in range(n)]
    ab = [v + (v // 200) * (1 if i % 2 else -1) for i, v in enumerate(aa)]
    fb = list(fa)
    fb[-1] = 19560
    add("A. 必须 PASS：a= 逐点差 <=1%，f 只在末点差 1.97%（19560 vs 19953）",
        _mk_arm_text(n, fa, aa) + _mk_auto_text(n, fb, ab),
        {"status": "PASS", "runs": 2, "paired": n, "unpaired": 0,
         "skipped": 0, "fails": 0})

    # B：必须 PASS，末点用题面的真实口径（19953 vs 19541 = 2.07% > 2%）⇒ 那 1 点未配。
    fb2 = list(fa)
    fb2[-1] = _pl_freq(n)[-1]                     # 19541
    add("B. 必须 PASS（真实口径）：末点 19953 vs 19541 = 2.07% > 2% ⇒ 1 点未配、仍 PASS",
        _mk_arm_text(n, fa, aa) + _mk_auto_text(n, fb2, ab),
        {"status": "PASS", "runs": 2, "paired": n - 1, "unpaired": 1,
         "skipped": 0, "fails": 0})

    # C：必须 FAIL —— 某点 a 差 30%（模拟"两条路径有一条错了"）。
    n = 32
    fa32 = _arm_freq(n)
    aa32 = [2000 + i for i in range(n)]
    ab32 = list(aa32)
    ab32[20] = int(aa32[20] * 0.7)                # |Δa|/max = 30%
    add("C. 必须 FAIL：n=32 第 20 点（f=%d Hz）a 差 30%%" % fa32[20],
        _mk_arm_text(n, fa32, aa32) + _mk_auto_text(n, fa32, ab32),
        {"status": "FAIL", "runs": 2, "fails": 1, "paired": n})

    # D：必须 SKIP —— 只有 auto、没有 arm。
    add("D. 必须 SKIP：只有 auto，没有 ARM",
        _mk_auto_text(64, _arm_freq(64), [1500] * 64),
        {"status": "SKIP", "runs": 1, "paired": 0, "unpaired": 0},
        ("没有同 n 的两种模式",))

    # E：跳过而不 FAIL —— 两边都是 0 的点跳过；<1 kHz 差 40% 只 WARN。
    fa32 = _arm_freq(n)
    aa32 = [2000 + i for i in range(n)]
    ab32 = list(aa32)
    aa32[0] = ab32[0] = 0                         # f=100 Hz，两边都 0 ⇒ 跳过，不是 FAIL
    aa32[1], ab32[1] = 1000, 714                  # f≈119 Hz，比值 1.40 ⇒ 只 WARN
    add("E. 跳过而不 FAIL：两边 a=0 的点跳过 + <1 kHz 差 40% 只 WARN",
        _mk_arm_text(n, fa32, aa32) + _mk_auto_text(n, fa32, ab32),
        {"status": "PASS", "runs": 2, "paired": n, "skipped": 1,
         "warns": 1, "fails": 0})

    # F：不配对 —— 整表错 4%（ARM 100 对 auto 104），全部超出 2% 配对门槛。
    add("F. 不配对：auto 整表错 4%（100→104）⇒ 4 点全未配、判 SKIP（不是 FAIL）",
        _mk_arm_text(4, [100, 162, 262, 424], [1000, 1100, 1200, 1300])
        + _mk_auto_text(4, [104, 168, 272, 440], [1000, 1100, 1200, 1300]),
        {"status": "SKIP", "runs": 2, "paired": 0, "unpaired": 4},
        ("一个点都没配上",))

    print("== verify_bode --selftest：C6 判据自检（纯内联文本，不读仓库抓包）==")
    print("   每个 case 都打印**判据真实输出**；期望值不符就是判据坏了，不是抓包问题")
    ok_n = 0
    for idx, (title, text, want, subs) in enumerate(cases, 1):
        runs, (status, msg, detail, _vdetail, stats) = _judge_text(text)
        bad = []
        if want.get("runs") is not None and len(runs) != want["runs"]:
            bad.append("解析出 %d 次完整运行，期望 %d 次" % (len(runs), want["runs"]))
        if want.get("status") != status:
            bad.append("status 期望 %s，实际 %s" % (want.get("status"), status))
        for key in ("paired", "unpaired", "skipped", "judged", "fails", "warns"):
            if key in want and want[key] != stats[key]:
                bad.append("%s 期望 %d，实际 %d" % (key, want[key], stats[key]))
        for sub in subs:
            if sub not in msg:
                bad.append("理由里缺「%s」" % sub)
        if bad:
            print("  [FAIL] %d/%d %s" % (idx, len(cases), title))
            for line in bad:
                print("           ! %s" % line)
        else:
            ok_n += 1
            print("  [ok]   %d/%d %s" % (idx, len(cases), title))
        print("           判据输出: [%s] %s" % (status, msg))
        for line in detail[:2]:
            print("             - %s" % line)
        if len(detail) > 2:
            print("             - ...（共 %d 条）" % len(detail))
    print("")
    if ok_n == len(cases):
        print("== selftest：%d/%d ok ==" % (ok_n, len(cases)))
        return 0
    print("== selftest：%d/%d ok（有 case 与预期不符）==" % (ok_n, len(cases)))
    return 1


def main(argv=None):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass
    ap = argparse.ArgumentParser(
        description="校验一次抓包里 BODE 回包的数值自洽"
                    "（点数/频点表/幅值/重复性/跨点数/跨模式 ARM-vs-auto）")
    ap.add_argument("capture", nargs="?", help="cap_*.txt 或 cap_*.bin（原始字节流）")
    ap.add_argument("-v", "--verbose", action="store_true", help="打印解析细节与全部不和格的点")
    ap.add_argument("--tol", type=float, default=C6_TOL,
                    help="C6：>=1 kHz 逐点 |Δa|/max(a) 的容差（默认 %.2f）" % C6_TOL)
    ap.add_argument("--pair-tol", type=float, default=C6_PAIR_TOL,
                    help="C6：频率配对门槛 |f_arm-f_auto|/f_arm（默认 %.2f）" % C6_PAIR_TOL)
    ap.add_argument("--selftest", action="store_true",
                    help="用内联文本自检 C6 判据（PASS/FAIL/SKIP/跳过/不配对五种情形，不读抓包）")
    args = ap.parse_args(argv)

    if args.selftest:
        return run_selftest()
    if not args.capture:
        ap.error("需要一个 cap 文件（或 --selftest）")
    if not (args.tol > 0.0) or not (args.pair_tol > 0.0):
        print("== verify_bode: 参数错误 ==")
        print("   --tol / --pair-tol 必须 > 0（现在是 %r / %r）" % (args.tol, args.pair_tol))
        return 2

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
    return run_checks(args.capture, runs, args.verbose, args.tol, args.pair_tol)


if __name__ == "__main__":
    sys.exit(main())
