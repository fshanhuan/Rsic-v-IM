# -*- coding: utf-8 -*-
"""analyze_ets_period.py —— 把 `# ETS ... period_bins=/rms=/zero=` 离线复算一遍。

用途（任务 K.1）：判断同会话两条 `FMT 5 CAP` 的 period_bins 不同（512 vs 341）到底
是 **输入不同**（采集/AWG 相位）还是 **算法双稳**（估算器对初值敏感）。

做法：把固件 `ets_capture()` 的第 3 段（重建质量判据）**逐行照抄**成 python，
对抓包里每一帧 `FMT 5` 的 1024 个 12 bit bin 重算一次，再和同一抓包文本里
`# ETS` 收尾行报出来的三个值配对比较。

固件来源（sw/ps/scope_v1.c，v1.3.3 行号）：
  · 6930            `ets_capture()` 的局部量声明（rms/zc/period_bins/mn/mx/mid/sum2）
  · 7005–7007       bin 落位：g_ets_bin[(i*phases)+k] = g_samp[i] & 0x0FFF
                    ⇒ payload 的 1024 个 bin 就是按 t = i + k/256 单调递增排的
                      （phases=256、span=4，见 scope_v1.h:1012–1014）
  · 7031–7039       mn/mx 取 1024 个 bin 的极值，mid = (mn + mx) / 2   ← 中点，不是 2048
  · 7040–7066       sum2 += (u64)(d*d)，d = v - a = bin[i] - bin[i-1]（mid 相消）；
                    过零用**带符号记忆**：bin == mid 时沿用前一个符号
  · 7067            rms = isqrt_u64(sum2 / (BINS - 1))     ← 先整数除，再整数开方
  · 7068            period_bins = (zc >= 2) ? (2*BINS + zc/2) / zc : 0
                    （zc/2 是整数除 ⇒ 等价于 round-half-down 的四舍五入）
  · 7970–7986       isqrt_u64()：逐位法整数开方（floor），无浮点
  · SCOPE_ETS_BINS  = 256 * 4 = 1024（scope_v1.h:1014）

整条链路没有一个浮点、没有随机数、没有初值依赖：同一个 1024 点向量必然得到
同一个 (period_bins, rms, zero)。本工具就是拿这一点去证伪"算法双稳"。

只依赖标准库 + 同目录的 protocol.py（解码一律走 `protocol.decode_frame`，
不重写 12 bit 解包）。

用法：
  python tools/analyze_ets_period.py artifacts/logs/cap_20261207_190528.bin
  python tools/analyze_ets_period.py cap.bin --txt cap.txt
  python tools/analyze_ets_period.py --selftest          # 自测（全绿才 exit 0）
"""

import argparse
import io
import math
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import protocol  # noqa: E402  （同目录；解码只走它）

BINS = 1024          # SCOPE_ETS_BINS = SCOPE_ETS_PHASES(256) * SCOPE_ETS_SPAN(4)
ADC_MASK = 0x0FFF    # SCOPE_ADC_MASK
PHASES = 256
SPAN = 4


# ---------------------------------------------------------------------------
# 1. 固件算法（逐行照抄，禁止"改进"）
# ---------------------------------------------------------------------------

def isqrt_u64(v):
    """sw/ps/scope_v1.c:7970–7986 的逐位整数开方（floor），逐行照抄。"""
    r = 0
    bit = 1 << 62
    while bit > v:
        bit >>= 2
    while bit != 0:
        if v >= (r + bit):
            v -= (r + bit)
            r = (r >> 1) + bit
        else:
            r >>= 1
        bit >>= 2
    return r


def fw_metrics(bins):
    """复算 ets_capture() 的 period_bins / rms / zero。

    bins 必须是 **payload 原生顺序**的 1024 个 12 bit 值（固件写 g_ets_bin 的顺序 =
    收尾行报数所用的顺序）。返回 dict：period_bins / rms / zero / mn / mx / mid / sum2。

    逐行对应（scope_v1.c）：
      7031–7038  mn=0xFFFF,mx=0；v = bin[i]&0x0FFF；取 min/max
      7039       mid = (mn + mx) / 2
      7041       zc = 0；7049 prev = 0
      7051–7065  v = bin[i]-mid；sg = sign(v)
                 i != 0: a = bin[i-1]-mid；d = v-a；sum2 += (u64)(d*d)
                 sg != 0: if prev != 0 and sg != prev: zc++；prev = sg
      7067       rms = isqrt_u64(sum2 / (BINS-1))
      7068       period_bins = (2*BINS + zc//2)//zc if zc >= 2 else 0
    """
    vals = [int(v) & ADC_MASK for v in bins]

    # ---- 7031–7039：极值与中点（中点由数据自己定，抗偏置/交流耦合）----
    mn = 0xFFFF
    mx = 0
    for v in vals:
        if v < mn:
            mn = v
        if v > mx:
            mx = v
    mid = (mn + mx) // 2

    # ---- 7040–7066：相邻差分的平方和 + 带符号记忆的过零 ----
    sum2 = 0
    zc = 0
    prev = 0
    for i, v0 in enumerate(vals):
        v = v0 - mid
        sg = 1 if v > 0 else (-1 if v < 0 else 0)
        if i != 0:
            a = (vals[i - 1] & ADC_MASK) - mid
            d = v - a
            sum2 += d * d          # C：d 是 s32，d*d 不会溢出（|d|≤4095 ⇒ 1.7e7）
        if sg != 0:
            if prev != 0 and sg != prev:
                zc += 1
            prev = sg

    # ---- 7067–7068 ----
    rms = isqrt_u64(sum2 // (BINS - 1))
    period_bins = ((2 * BINS + (zc // 2)) // zc) if zc >= 2 else 0

    return {
        "period_bins": period_bins,
        "rms": rms,
        "zero": zc,
        "mn": mn,
        "mx": mx,
        "mid": mid,
        "sum2": sum2,
    }


# ---------------------------------------------------------------------------
# 2. 抓包字节 -> FMT 5 帧（解码只走 protocol.decode_frame）
# ---------------------------------------------------------------------------

def scan_frames(data, max_ns=protocol.MAX_NS_HARD):
    """找 SOF + 坏帧重同步；帧长/CRC/解包全部交给 protocol.decode_frame。

    口径与 tools/plot_capture.py 的 scan_frames 一致：坏 CRC 跳 2 字节（SOF 长 2），
    其它坏帧跳 1 字节，NeedMoreData 不立刻判尾部半帧（payload 里可能有假 SOF）。
    """
    frames = []
    bad = 0
    truncated = 0
    incomplete_at = None
    starts = []
    pos = 0
    n = len(data)
    while pos < n:
        idx = data.find(protocol.SOF, pos)
        if idx < 0:
            break
        try:
            frame, consumed = protocol.decode_frame(data, idx, max_ns=max_ns)
        except protocol.NeedMoreData:
            if incomplete_at is None:
                incomplete_at = idx
            pos = idx + 1
            continue
        except protocol.BadCRC:
            bad += 1
            pos = idx + 2
            continue
        except protocol.FrameError:
            bad += 1
            pos = idx + 1
            continue
        frames.append(frame)
        starts.append(idx)
        pos = idx + consumed
    if incomplete_at is not None and not any(s > incomplete_at for s in starts):
        truncated = 1
    return frames, {"bad": bad, "truncated": truncated}


# ---------------------------------------------------------------------------
# 3. 文本日志里的 `# ETS ...` 收尾行
# ---------------------------------------------------------------------------

_ETS_RE = re.compile(r"#\s*ETS\b")
_KV_RE = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)=(-?\d+)")


def parse_ets_lines(text):
    """抽出所有 `# ETS` 收尾行，返回 [{key: int, ...}, ...]（按出现顺序）。

    ★ 不能用"整行匹配 `^#`"：抓包文本里 payload 的二进制字节直接贴在上一行末尾、
    中间**没有换行**（见 artifacts/logs/cap_*.txt），所以 `# ETS` 往往不在行首。
    改成在全文里找 `# ETS`，往后截到该行行尾再取 key=value；`period_bins` 是必须
    字段（用它过滤掉偶然撞上的假 `# ETS`）。
    """
    out = []
    for m in _ETS_RE.finditer(text):
        chunk = text[m.end():m.end() + 400]
        nl = chunk.find("\n")
        if nl >= 0:
            chunk = chunk[:nl]
        kv = dict((k, int(v)) for k, v in _KV_RE.findall(chunk))
        if "period_bins" in kv:
            out.append(kv)
    return out


def read_text(path):
    with io.open(path, "rb") as fh:
        raw = fh.read()
    return raw.decode("utf-8", "replace")


# ---------------------------------------------------------------------------
# 4. 输出
# ---------------------------------------------------------------------------

def _fmt(v):
    return "-" if v is None else str(v)


def crossing_margin(vals):
    """每次过零处的"离中点多远"（LSB）。返回 [(bin#, |v-mid| 的较小者), ...]。

    裕量 = 1..2 LSB 意味着"再加 1 个 LSB 噪声就会多/少一次过零" ⇒ period_bins
    会跳到 2048/(zc±2)，这就是"512 还是 341"这种跳变的放大器。
    """
    m = fw_metrics(vals)
    mid = m["mid"]
    out = []
    prev = 0
    for i, x in enumerate(vals):
        s = 1 if x > mid else (-1 if x < mid else 0)
        if s != 0:
            if prev != 0 and s != prev:
                a = abs(vals[i] - mid)
                b = abs(vals[i - 1] - mid) if vals[i - 1] != mid else 0
                out.append((i, min(a, b)))
            prev = s
    return out


def noise_robustness(vals, trials=200, seed=1234):
    """加 ±N LSB 均匀噪声后 period_bins 的分布（N 越大越"数据稍微不一样"）。"""
    import random
    rng = random.Random(seed)
    out = {}
    for n in (1, 2, 4, 8, 16, 32):
        hist = {}
        for _ in range(trials):
            w = []
            for x in vals:
                y = x + rng.randint(-n, n)
                w.append(0 if y < 0 else (4095 if y > 4095 else y))
            p = fw_metrics(w)["period_bins"]
            hist[p] = hist.get(p, 0) + 1
        out[n] = hist
    return out


def report_capture(bin_path, txt_path=None, show_pairs=True, show_margin=False):
    """分析一份抓包；返回 (rows, ok_all)。rows 每行是一帧的比对结果。"""
    data = open(bin_path, "rb").read()
    frames, st = scan_frames(data)
    ets_frames = [f for f in frames if f.get("is_ets") and f.get("is_pack12")]
    others = len(frames) - len(ets_frames)
    reports = []
    if txt_path and os.path.exists(txt_path):
        reports = parse_ets_lines(read_text(txt_path))

    print("=" * 118)
    print("抓包 %s  (%d B)" % (bin_path, len(data)))
    print("扫帧：共 %d 帧，FMT5(ETS) %d 帧，其它 %d 帧，坏帧 %d，尾部半帧 %d"
          % (len(frames), len(ets_frames), others, st["bad"], st["truncated"]))
    if txt_path:
        if os.path.exists(txt_path):
            print("文本 %s：# ETS 收尾行 %d 条" % (txt_path, len(reports)))
        else:
            print("文本 %s：**不存在**（只做离线复算，不配对）" % txt_path)
    if ets_frames and len(ets_frames) != len(reports):
        print("⚠ FMT5 帧数 %d != # ETS 行数 %d —— 抓包可能截断，按出现顺序配对"
              % (len(ets_frames), len(reports)))

    print("-" * 118)
    print("%-4s %-11s %-5s | %-6s %-5s %-4s | %-6s %-5s %-4s | %-28s | %s"
          % ("帧#", "seq", "ns", "固件P", "zero", "rms",
             "复算P", "zero", "rms", "结论", "step/delta/dN/drop/awg"))
    rows = []
    for i, fr in enumerate(ets_frames):
        vals = list(fr["values"])
        m = fw_metrics(vals)
        rep = reports[i] if i < len(reports) else None
        fw_p = rep.get("period_bins") if rep else None
        fw_z = rep.get("zero") if rep else None
        fw_r = rep.get("rms") if rep else None
        if rep is None:
            verdict = "无 # ETS 可对（只复算）"
        else:
            dp = None if fw_p is None else m["period_bins"] - fw_p
            dz = None if fw_z is None else m["zero"] - fw_z
            dr = None if fw_r is None else m["rms"] - fw_r
            if dp == 0 and dz == 0 and dr == 0:
                verdict = "一致"
            else:
                bits = []
                if dp:
                    bits.append("period 差 %+d" % dp)
                if dz:
                    bits.append("zero 差 %+d" % dz)
                if dr:
                    bits.append("rms 差 %+d" % dr)
                verdict = "不等于（" + "，".join(bits) + "）"
        ctx = ""
        if rep:
            ctx = ("step=%s delta=%s dN=%s drop=%s awg=%s nlast=%s p=%s"
                   % (_fmt(rep.get("step")), _fmt(rep.get("delta")),
                      _fmt(rep.get("dN")), _fmt(rep.get("drop")),
                      _fmt(rep.get("awg")), _fmt(rep.get("nlast")),
                      _fmt(rep.get("p"))))
        print("%-4d %-11d %-5d | %-6s %-5s %-4s | %-6d %-5d %-4d | %-28s | %s"
              % (i, fr["seq"], fr["ns"], _fmt(fw_p), _fmt(fw_z), _fmt(fw_r),
                 m["period_bins"], m["zero"], m["rms"], verdict, ctx))
        rows.append({
            "idx": i, "seq": fr["seq"], "ns": fr["ns"],
            "fw_period": fw_p, "fw_zero": fw_z, "fw_rms": fw_r,
            "cal_period": m["period_bins"], "cal_zero": m["zero"],
            "cal_rms": m["rms"], "mn": m["mn"], "mx": m["mx"], "mid": m["mid"],
            "verdict": verdict, "rep": rep, "values": vals,
            "flags": fr["flags"],
        })

    # ---- 同参数帧两两对比：这是"输入是否真的不同"的直接证据 ----
    if show_pairs and len(rows) >= 2:
        print("-" * 118)
        for a in range(len(rows)):
            for b in range(a + 1, len(rows)):
                ra, rb = rows[a], rows[b]
                va, vb = ra["values"], rb["values"]
                if len(va) != len(vb):
                    print("帧%d vs 帧%d：长度不同（%d vs %d），不比"
                          % (a, b, len(va), len(vb)))
                    continue
                diff = [x - y for x, y in zip(va, vb)]
                nd = sum(1 for d in diff if d != 0)
                mx = max(abs(d) for d in diff) if diff else 0
                same_param = (ra["rep"] and rb["rep"]
                              and ra["rep"].get("step") == rb["rep"].get("step")
                              and ra["rep"].get("delta") == rb["rep"].get("delta")
                              and ra["rep"].get("p") == rb["rep"].get("p"))
                print("帧%d vs 帧%d：bin 逐点差 max|Δ|=%d，不同 bin %d/%d，"
                      "zero %s→%s，period %s→%s  参数(step/delta/p)%s"
                      % (a, b, mx, nd, len(va),
                         _fmt(ra["fw_zero"]), _fmt(rb["fw_zero"]),
                         _fmt(ra["fw_period"]), _fmt(rb["fw_period"]),
                         "相同" if same_param else "不同/未知"))

    # ---- 过零裕量 / 噪声鲁棒性（判"估算器有多脆"，可选）----
    if show_margin and rows:
        print("-" * 118)
        print("过零裕量（每跳的 |bin-mid| 最小值；1..2 LSB = 1 个 LSB 噪声就能翻转判据）")
        for r in rows:
            marg = crossing_margin(r["values"])
            print("  帧%d：%d 次过零，裕量(LSB) = %s%s"
                  % (r["idx"], len(marg), [x for _, x in marg],
                     "   ← 最小 %d LSB，极脆" % min([x for _, x in marg])
                     if marg and min(x for _, x in marg) <= 2 else ""))
        print("噪声注入：给每帧每个 bin 加 ±N LSB 均匀噪声，period_bins 的分布（200 次）")
        for r in rows:
            hist = noise_robustness(r["values"])
            parts = []
            for n in sorted(hist):
                tot = sum(hist[n].values())
                parts.append("±%d:%s" % (n, " ".join(
                    "%d×%d" % (p, c) for p, c in sorted(hist[n].items()))))
            print("  帧%d（固件报 %s）：%s"
                  % (r["idx"], _fmt(r["fw_period"]), "  ".join(parts)))

    # ---- 结论行 ----
    paired = [r for r in rows if r["fw_period"] is not None]
    if not paired:
        print("-" * 118)
        print("# 结论：本抓包没有可配对的 # ETS 行，未判定")
        return rows, None
    ok = all(r["verdict"] == "一致" for r in paired)
    print("-" * 118)
    need = 0
    for r in paired:
        if r["fw_period"] and r["cal_period"] != r["fw_period"]:
            need = 1
    if ok:
        print("# 结论：%d/%d 帧『离线复算 == 固件上报』(period/rms/zero 三个全等)"
              % (len(paired), len(paired)))
        print("#       ⇒ 每一帧的 period_bins 由它自己的 1024 个 bin 唯一决定，"
              "估算器没有第二个解。")
        if len(set((r["fw_period"], r["fw_zero"]) for r in paired)) > 1:
            print("#       ⇒ 同一抓包里报出不同值，只能说明**两帧的 bin 本来就不同**"
                  "（输入不同，不是算法双稳）。")
        else:
            print("#       ⇒ 本抓包内各帧 period_bins 相同。")
    else:
        print("# 结论：%d/%d 帧复算结果与上报值**不等** ⇒ 上报值不可能由这 1024 点"
              "按该公式算出" % (sum(1 for r in paired if r["verdict"] != "一致"),
                                 len(paired)))
        print("#       ⇒ 差值来自固件侧看不见的东西（bin 顺序/半帧/另一份数据），"
              "不是本工具能复现的纯算术；按 (b) 方向查。")
    return rows, ok


# ---------------------------------------------------------------------------
# 5. 自测：已知输入 -> 已知 period_bins
# ---------------------------------------------------------------------------

def _synth(fn):
    """按 payload 原生顺序造 1024 个 bin：t = i + k/256 ⇒ bin[j] = fn(j/256)。"""
    out = []
    for j in range(BINS):
        v = int(round(fn(j / float(PHASES))))
        if v < 0:
            v = 0
        if v > 4095:
            v = 4095
        out.append(v)
    return out


def _lcg_noise(n, seed=12345):
    v = seed
    out = []
    for _ in range(n):
        v = (1103515245 * v + 12345) & 0x7FFFFFFF
        out.append(v & 0xFFF)
    return out


def selftest():
    fails = []
    lines = []

    def check(name, cond, detail):
        lines.append("%-4s %-46s %s" % ("PASS" if cond else "FAIL", name, detail))
        if not cond:
            fails.append(name)

    print("=" * 118)
    print("analyze_ets_period.py --selftest   (BINS=%d，公式 = sw/ps/scope_v1.c:7031–7068)"
          % BINS)

    # ---- 0. isqrt_u64 与 math.isqrt 逐值对齐（复算 rms 的地基）----
    bad = [v for v in (0, 1, 2, 3, 4, 8, 15, 16, 17, 1023, 1024, 4095,
                       1024 * 1024 - 1, 1024 * 1024, 17000000000, 1 << 40)
           if isqrt_u64(v) != math.isqrt(v)]
    check("T0 isqrt_u64 == math.isqrt", not bad, "16 个值，坏 %d" % len(bad))

    # ---- T1 理想 4 样点/周期余弦：1 个周期铺满 1024 bin -> 1024 ----
    v1 = _synth(lambda t: 2048 + 1500 * math.cos(2 * math.pi * t / 4.0))
    m1 = fw_metrics(v1)
    check("T1 1 周期 / 1024 bin 余弦 -> period_bins=1024",
          m1["period_bins"] == 1024 and m1["zero"] == 2,
          "period=%d zero=%d rms=%d mid=%d"
          % (m1["period_bins"], m1["zero"], m1["rms"], m1["mid"]))

    # ---- T2 幅度减半（周期不变）：幅度不进判据 -> 仍 1024 ----
    v2 = _synth(lambda t: 2048 + 750 * math.cos(2 * math.pi * t / 4.0))
    m2 = fw_metrics(v2)
    check("T2 幅度减半（同周期）-> 仍 1024（幅度无关）",
          m2["period_bins"] == 1024 and m2["zero"] == 2,
          "period=%d zero=%d rms=%d" % (m2["period_bins"], m2["zero"], m2["rms"]))

    # ---- T3 周期减半（2 个周期铺满）-> 512 ----
    v3 = _synth(lambda t: 2048 + 1500 * math.cos(2 * math.pi * t / 2.0))
    m3 = fw_metrics(v3)
    check("T3 2 周期 / 1024 bin -> period_bins=512",
          m3["period_bins"] == 512 and m3["zero"] == 4,
          "period=%d zero=%d rms=%d" % (m3["period_bins"], m3["zero"], m3["rms"]))

    # ---- T4 平线：数不出周期 -> 0/0 ----
    v4 = [2048] * BINS
    m4 = fw_metrics(v4)
    check("T4 平线 -> period_bins=0 zero=0 rms=0",
          m4["period_bins"] == 0 and m4["zero"] == 0 and m4["rms"] == 0,
          "period=%d zero=%d rms=%d" % (m4["period_bins"], m4["zero"], m4["rms"]))

    # ---- T5 噪声：过零一堆 -> 周期塌成个位数（"异常值"，不是 1024）----
    v5 = _lcg_noise(BINS)
    m5 = fw_metrics(v5)
    check("T5 噪声 -> period_bins 塌到 <=8（不是 1024）",
          m5["period_bins"] <= 8 and m5["zero"] >= 200 and m5["rms"] > 500,
          "period=%d zero=%d rms=%d" % (m5["period_bins"], m5["zero"], m5["rms"]))

    # ---- T6 确定性：同一份 1024 点算两次 / 换个列表对象 -> 必须逐位相同 ----
    a = fw_metrics(v1)
    b = fw_metrics(list(v1))
    check("T6 同一输入两次 -> 结果逐位相同（无初值依赖）", a == b,
          "period/rms/zero = %d/%d/%d" % (a["period_bins"], a["rms"], a["zero"]))

    # ---- T7 与 protocol.py 端到端：编码成 FMT 5 帧再解回来 -> 同值同判据 ----
    payload = protocol.encode_frame(v3, seq=99, encoding="pack12-ets")
    fr, used = protocol.decode_frame(payload)
    ok7 = (fr["encoding"] == "pack12-ets" and fr["is_ets"] and fr["is_pack12"]
           and list(fr["values"]) == v3 and fw_metrics(fr["values"]) == m3)
    check("T7 encode/decode FMT5 往返 -> 同 1024 点/同判据", ok7,
          "flags=0x%02X enc=%s ns=%d period=%d"
          % (fr["flags"], fr["encoding"], fr["ns"],
             fw_metrics(fr["values"])["period_bins"]))

    # ---- T8 中点由数据定（不是常数 2048）：整体抬 300 码值 -> 判据不变 ----
    v8 = [min(4095, x + 300) for x in v1]
    m8 = fw_metrics(v8)
    check("T8 整体偏置 +300（mid 跟着走）-> period 仍 1024",
          m8["period_bins"] == 1024 and m8["zero"] == 2 and m8["mid"] == m1["mid"] + 300,
          "period=%d zero=%d mid=%d" % (m8["period_bins"], m8["zero"], m8["mid"]))

    print("-" * 118)
    for line in lines:
        print(line)
    print("-" * 118)
    if fails:
        print("自测失败 %d 项：%s" % (len(fails), ", ".join(fails)))
        return 1
    print("自测全绿：%d/%d（period_bins / rms / zero 复算与固件公式逐位一致；"
          "同一输入必得同一输出）" % (len(lines), len(lines)))
    return 0


# ---------------------------------------------------------------------------
# 6. main
# ---------------------------------------------------------------------------

def main(argv=None):
    protocol.force_utf8_stdio()
    ap = argparse.ArgumentParser(
        description="离线复算 # ETS 的 period_bins/rms/zero（照抄 ets_capture() 第 3 段）")
    ap.add_argument("capture", nargs="?", help="抓包 .bin（也可给 .txt，自动找同名 .bin）")
    ap.add_argument("--txt", help="文本日志（缺省 = .bin 同名 .txt）")
    ap.add_argument("--no-pairs", action="store_true", help="不打印帧间两两对比")
    ap.add_argument("--margin", action="store_true",
                    help="额外打印过零裕量 + 噪声注入下 period_bins 的分布")
    ap.add_argument("--selftest", action="store_true", help="跑自测（全绿才 exit 0）")
    args = ap.parse_args(argv)

    if args.selftest:
        return selftest()
    if not args.capture:
        ap.print_help()
        return 2

    path = args.capture
    if path.lower().endswith(".txt"):
        txt = path
        path = os.path.splitext(path)[0] + ".bin"
        args.txt = args.txt or txt
    if not os.path.exists(path):
        print("找不到 %s" % path)
        return 2
    txt = args.txt if args.txt else os.path.splitext(path)[0] + ".txt"
    report_capture(path, txt, show_pairs=not args.no_pairs, show_margin=args.margin)
    return 0


if __name__ == "__main__":
    sys.exit(main())
