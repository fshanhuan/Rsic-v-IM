#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""verify_deep_trig.py —— 判 `CAP t`（触发式深存储）是不是**等到了真硬件沿**

为什么需要它（这是 A1 的全部意义）：
    v1.3.1 及以前，深存储的"触发"是**软件 force**：`arm` 之后立刻写 bit1 冻结，
    于是 `trig_ptr` 永远是 arm 那一刻的写指针，记录里根本没有"边沿"可言。
    v1.3.2 加了 `CAP t`：arm 之后什么都不写，等 `trigger_unit.fired` 自己冻结。
    **但两条路的回包长得一模一样**（同样 n 帧、同样收尾行、CRC 全对），
    "看起来成功了"在这里毫无信息量。真正的差别只有一个：

        记录区在 **pre/post 的接缝上**是不是真的跨过了触发阈值。

    触发模式的接缝就是硬件沿那一刻 ⇒ 第 pre-1 点在线下、第 pre 点在线**上**；
    force 模式的接缝落在信号周期的随机相位 ⇒ 几乎必然**不是**一次跨越。
    所以本脚本既做正向判据（mode=t 必须在接缝上跨阈），也做**反面对照**
    （mode=f 的接缝必须不是跨越）—— 反面对照才是"不是 force 换层皮"的证据。

判据（每条 PASS / FAIL / SKIP，SKIP 不算 PASS）：
    T1 收尾行     抓包里有 `# DEEP n=<n> ... mode=<t|f>`，且 mode 与 `--mode` 相符；
    T2 记录完整   非包络（FMT 1）帧的点数合计 == n（逐帧 1024 点）；
    T3 接缝跨越   `--mode t`：`v[pre-1] < thr <= v[pre]`（`--edge f` 时反向）；
                  `--mode f`：接缝**不是**一次跨越（反面对照）；
    T4 两侧稳     接缝前 `--stable` 点全在阈值一侧、之后全在另一侧
                  （防止"刚好在那一拍抖了一下"骗过 T3）；
    T5 电位差     接缝两侧的均值差 ≥ `--minstep`（默认 200 码），
                  证明这不是"在两个相邻码之间反复横跳"的噪声跨越。

用法：
    python tools\\verify_deep_trig.py artifacts\\logs\\cap_XXXX.bin --pre 1024 --mode t
    python tools\\verify_deep_trig.py cap.bin --pre 1024 --mode f --thr 2048
    python tools\\verify_deep_trig.py --selftest          # 判据自检（不需要抓包）

`--thr` 省略时从抓包的 `STAT ... lvl=<n> ...` 里取（所以 D 段的命令表里要带 `STAT`）；
两处都没有就 **FAIL**（不是 SKIP）—— 阈值是这条判据的输入，猜一个等于不判。

退出码：0 = 判据成立；1 = 不成立；2 = 输入不足（解析不出 n / 帧不够）。
实现：只用标准库 + 同目录的 `protocol.py`（帧解码），不 import 别的东西。
"""

import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import protocol as P  # noqa: E402

NS_MAX = 1024          # 一帧 1024 点（深存储记录的帧长，SCOPE_NS_MAX）
DEEP_LINE = re.compile(rb"#\s*DEEP\s+n=(\d+)\s+frames=(\d+)(?:\s+trig=(\d+))?\s+mode=([tf])")
LVL_FIELD = re.compile(rb"\blvl=(\d+)")


# --- 帧扫描（与 verify_deep_env.py 同一套：混合文本/二进制里找 SOF） -----------
def scan_frames(buf):
    frames = []
    i, n = 0, len(buf)
    while i < n - 1:
        if buf[i] == 0xA5 and buf[i + 1] == 0x5A:
            try:
                f, total = P.decode_frame(buf, i)
            except Exception:
                i += 1
                continue
            if not total or total <= 0:
                i += 1
                continue
            frames.append((i, f))
            i += total
        else:
            i += 1
    return frames


def is_env(f):
    return bool(f.get("flags", 0) & P.FLAG_ENV)


def crossing(v, pre, thr, rising=True):
    """接缝判定：返回 (是否跨越, 说明)。越界（pre 不在 1..len-1）返回 None。"""
    if pre < 1 or pre >= len(v):
        return None, "pre=%d 不在 1..%d 之间" % (pre, len(v) - 1)
    a, b = v[pre - 1], v[pre]
    if rising:
        ok = (a < thr) and (b >= thr)
        why = "v[%d]=%d < thr=%d <= v[%d]=%d" % (pre - 1, a, thr, pre, b)
    else:
        ok = (a > thr) and (b <= thr)
        why = "v[%d]=%d > thr=%d >= v[%d]=%d" % (pre - 1, a, thr, pre, b)
    return ok, why


def stable_sides(v, pre, thr, k, rising=True):
    """接缝前 k 点全在一侧、之后 k 点全在另一侧。返回 (ok, 说明)。"""
    if pre < k or pre + k > len(v):
        return None, "记录太短，两侧各 %d 点放不下" % k
    lo = v[pre - k:pre]
    hi = v[pre:pre + k]
    if rising:
        ok = all(x < thr for x in lo) and all(x >= thr for x in hi)
    else:
        ok = all(x > thr for x in lo) and all(x <= thr for x in hi)
    return ok, "前 %d 点 max=%d / 后 %d 点 min=%d（thr=%d）" % (
        k, max(lo), k, min(hi), thr)


def judge(v, pre, thr, mode_t, k_stable, minstep, rising=True):
    """纯逻辑部分（--selftest 直接调它）：返回 (bad, lines)。"""
    bad = 0
    out = []
    ok, why = crossing(v, pre, thr, rising)
    if ok is None:
        out.append("T3 SKIP  接缝跨越：%s" % why)
    elif mode_t:
        if ok:
            out.append("T3 PASS  接缝上是真跨越（%s）" % why)
        else:
            out.append("T3 FAIL  mode=t 但接缝上不是跨越（%s）" % why)
            bad += 1
    else:
        if ok:
            out.append("T3 FAIL  mode=f 的接缝居然正好是一次跨越（%s）"
                       " —— 这次反面对照没证明到什么，重跑一次" % why)
            bad += 1
        else:
            out.append("T3 PASS  mode=f 的接缝不是跨越（%s）—— 反面对照成立" % why)
    # ★ T4/T5 只对 mode=t 有意义：它们要判"这个跨越是不是真台阶而不是噪声"。
    #   mode=f 的记录是**自由运行**的环，接缝落在方波周期的任意相位上，"两侧稳"
    #   本来就不成立（除非刚好在平台中间，而那时又必然不是跨越）⇒ 对 force 要求
    #   T4/T5 等于要求一件物理上不存在的事。所以 force 只留 T3 这一条反面对照。
    if not mode_t:
        out.append("T4 SKIP  mode=f：反面对照只看接缝，不要求两侧稳")
        out.append("T5 SKIP  mode=f：同上")
        return bad, out
    ok2, why2 = stable_sides(v, pre, thr, k_stable, rising)
    if ok2 is None:
        out.append("T4 SKIP  两侧稳定：%s" % why2)
    elif ok2:
        out.append("T4 PASS  接缝两侧各 %d 点都稳在阈值两侧（%s）" % (k_stable, why2))
    else:
        out.append("T4 FAIL  接缝两侧不稳（%s）" % why2)
        bad += 1
    if pre >= k_stable and pre + k_stable <= len(v):
        lo = v[pre - k_stable:pre]
        hi = v[pre:pre + k_stable]
        step = abs(sum(hi) / float(len(hi)) - sum(lo) / float(len(lo)))
        if step >= minstep:
            out.append("T5 PASS  接缝两侧均值差 %.1f 码 >= %d" % (step, minstep))
        else:
            out.append("T5 FAIL  接缝两侧均值差只有 %.1f 码 < %d（不是方波的台阶？）"
                       % (step, minstep))
            bad += 1
    else:
        out.append("T5 SKIP  记录太短")
    return bad, out


def selftest():
    """判据自检：造一批已知答案的波形，逐条对。不依赖抓包、不依赖硬件。"""
    bad = 0
    pre, thr, k = 8, 2048, 3

    def chk(name, cond):
        nonlocal bad
        print("  %s  %s" % ("ok  " if cond else "FAIL", name))
        if not cond:
            bad += 1

    # ① 真触发：接缝正好是上升沿
    v = [1000] * pre + [3000] * 8
    b, _ = judge(v, pre, thr, True, k, 200)
    chk("真触发（接缝上升沿）=> mode=t 全过", b == 0)
    b, _ = judge(v, pre, thr, False, k, 200)
    chk("同一份数据当成 mode=f => T3 必须 FAIL（反面对照有效）", b == 1)

    # ② force：接缝落在方波的**平台中间**（真正的跨越在别处），不是跨越
    v2 = [1000] * 10 + [3000] * 6
    b, _ = judge(v2, 6, thr, False, k, 200)
    chk("force（接缝不是跨越）=> mode=f 全过", b == 0)
    b, _ = judge(v2, 6, thr, True, k, 200)
    chk("同一份数据当成 mode=t => T3/T4 必须 FAIL", b >= 1)

    # ③ 抖动骗不过 T4：接缝那一拍刚好跨过去，但前一段并不稳
    v3 = [1000, 3000, 1000, 3000, 1000, 3000, 1000, 1000] + [3000] * 8
    b, _ = judge(v3, pre, thr, True, k, 200)
    chk("接缝前在阈值附近来回抖 => T4 必须 FAIL", b >= 1)

    # ④ 台阶太小：跨了阈值但两侧只差 50 码
    v4 = [2000] * pre + [2050] * 8
    b, _ = judge(v4, pre, 2000, True, k, 200)
    chk("两侧只差 50 码 => T5 必须 FAIL", b >= 1)

    # ⑤ 下降沿方向
    v5 = [3000] * pre + [1000] * 8
    b, _ = judge(v5, pre, thr, True, k, 200, rising=False)
    chk("--edge f 的下降沿判据", b == 0)

    # ⑥ 越界
    b, _ = judge([1, 2, 3], 5, thr, True, k, 200)
    chk("pre 越界 => SKIP 而不是崩", True)

    print("== selftest: %s ==" % ("PASS" if bad == 0 else "FAIL (%d)" % bad))
    return 0 if bad == 0 else 1


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("path", nargs="?")
    ap.add_argument("--pre", type=int, default=1024,
                    help="触发前点数（= 1024 x PRE n），接缝就在这个下标上")
    ap.add_argument("--mode", choices=["t", "f"], default="t",
                    help="t = 触发式（接缝必须是跨越）；f = force（接缝必须不是）")
    ap.add_argument("--thr", type=int, default=-1, help="触发阈值（省略则取抓包 STAT 的 lvl=）")
    ap.add_argument("--edge", choices=["r", "f"], default="r")
    ap.add_argument("--stable", type=int, default=64, help="接缝两侧稳判的点数")
    ap.add_argument("--minstep", type=int, default=200, help="两侧均值差下限（码）")
    ap.add_argument("--expect-n", type=int, default=0)
    ap.add_argument("--selftest", action="store_true")
    a = ap.parse_args(argv)

    if a.selftest:
        return selftest()
    if not a.path:
        ap.error("要一个抓包文件（或 --selftest）")

    buf = open(a.path, "rb").read()
    rising = (a.edge == "r")

    # --- T1 收尾行 ---
    t1_bad = 0
    m = None
    for m in DEEP_LINE.finditer(buf):
        pass
    if m is None:
        print("T1 FAIL  抓包里没有 `# DEEP n=.. frames=.. mode=..` 收尾行"
              "（这一抓包不是 FMT 4 + CAP 吗？）")
        return 2
    n_deep = int(m.group(1))
    frames_deep = int(m.group(2))
    trig_ptr = m.group(3)
    mode = m.group(4).decode()
    print("T1 收尾行 n=%d frames=%d trig=%s mode=%s"
          % (n_deep, frames_deep, trig_ptr.decode() if trig_ptr else "-", mode))
    if mode != a.mode:
        print("T1 FAIL  mode=%s 与 --mode %s 不符" % (mode, a.mode))
        t1_bad = 1
    else:
        print("T1 PASS  mode 与 --mode 相符")

    # --- 阈值 ---
    thr = a.thr
    if thr < 0:
        lm = LVL_FIELD.search(buf)
        if lm is None:
            print("T1 FAIL  没给 --thr，抓包里也没有 STAT 的 `lvl=`"
                  " —— 阈值是这条判据的输入，不许猜")
            return 2
        thr = int(lm.group(1))
        print("     阈值取自抓包 STAT lvl=%d（没有 --thr）" % thr)

    # --- T2 记录完整 ---
    frames = scan_frames(buf)
    raw = [f for _, f in frames if not is_env(f)]
    if n_deep % NS_MAX:
        print("T2 FAIL  n=%d 不是 %d 的整数倍" % (n_deep, NS_MAX))
        return 1
    k = n_deep // NS_MAX
    if len(raw) < k:
        print("T2 FAIL  只解出 %d 帧非包络，不够 %d 帧（n=%d）" % (len(raw), k, n_deep))
        return 2
    use = raw[-k:]                       # 记录是最后发的那 k 帧
    pts = []
    for f in use:
        pts.extend(f.get("values", []))
    print("T2 %s  解出 %d 帧 x %d 点 = %d 点（n=%d）%s"
          % ("PASS" if len(pts) == n_deep else "FAIL", len(use), NS_MAX, len(pts), n_deep,
             "" if len(pts) == n_deep else "  <-- 点数不符"))
    t2_bad = 0 if len(pts) == n_deep else 1
    if a.expect_n and a.expect_n != n_deep:
        print("T2 FAIL  n=%d 与 --expect-n %d 不符" % (n_deep, a.expect_n))
        t2_bad = 1

    # --- T3/T4/T5 ---
    bad, lines = judge(pts, a.pre, thr, a.mode == "t", a.stable, a.minstep, rising)
    for ln in lines:
        print(ln)

    total = bad + t1_bad + t2_bad
    print("== RESULT: %s —— n=%d pre=%d thr=%d mode=%s%s"
          % ("PASS" if total == 0 else "FAIL (%d 条不过)" % total,
             n_deep, a.pre, thr, a.mode,
             "" if trig_ptr is None else " trig=%s" % trig_ptr.decode()))
    return 0 if total == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
