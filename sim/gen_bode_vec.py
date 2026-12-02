#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""sim/gen_bode_vec.py — 生成 tb_bode_eng 的定点参考向量（sim/bode_vec.hex）

为什么需要它（别把期待的数值手写进 TB）：
  BODE 的两个数值环节都是**定点**的，手算一定对不上、而且改一个参数就得重算一片：

    1) 频率序列（与固件 `bode_freq_list()` 逐位同口径）
           f(0)   = f0
           f(k+1) = (f(k) · ratio_q16 + 32768) >> 16          整数、四舍五入
           每步钳在 [1, 0x00FF_FFFF]（24 位）
       固件源码：`sw/ps/scope_v1.c` 的 `f[i] = (u16)((((u32)f[i-1] * r) + 32768) >> 16)`

    2) Hz → 相位增量（与 `board/bode_eng.sv` 的 `tun_of()` 逐位同口径）
           RQ      = floor(2^48 / CLK_HZ)                     编译期常量
           inc_q16 = period · RQ                              = 2^48·period/CLK_HZ
           tuning  = (f · inc_q16 + 32768) >> 16              四舍五入，钳到 [1, 0xFFFF_FFFF]

  本脚本用 **Python 的任意精度整数** 把这两步一模一样地算一遍 ⇒ TB 可以要求
  "**逐位相等**"（`===`），而不是"差不多"。

公差（TB 里另有一项独立检查：解回 Hz 后与 ρ^k 的理想等比序列比）：
  · 与参考向量的比对：**位精确**（上面两条递推都是整数、没有浮点）。
  · 与"理想等比 f0·ρ^k"的比对：本脚本把实测偏差打出来（`max|f̂ − f_ideal|`）。
    误差来源只有两处，都是有限字长：
      a) 递推每步 `>>16` 丢 < 1 LSB ⇒ 逐步累乘，k 步后相对误差 ≤ k/65536 量级
         （k=8、f≈2.4e4 时约 0.3 Hz）；
      b) RQ 的 +1 取整被 period 放大 ≤ 4095，摊到 `>>16` 后 ≤ f/16 LSB 的
         相位量化 ⇒ 换回 Hz 的误差 < 1e-3 Hz（可忽略）。
    TB 用的容差 = max(1.0 Hz, 0.2% × f_ideal)，上面两项都远小于它。

输出（sim/bode_vec.hex，`$readmemh` 用的裸 16 进制，一行一个字，无注释）：
    [0] magic = 0xB0DE_0002
    [1] CLK_HZ
    [2] period（idx64，Hz→相位字的分母）
    [3] CYC_PER_US（TB 的 settle 预分频；**只影响仿真时长**，不影响任何期待值）
    [4] CAP_NS（每点样本数）
    [5] 剖面数 P
    [6 .. 6+5P)  每个剖面 5 个字：n / f0 / ratio_q16 / settle_us / amp
    base = 6 + 5P；之后每个剖面固定占 PROF_PTS×4 = 48 个字：
        base + p*48 + [0  .. 12)  tuning[k]
        base + p*48 + [12 .. 24)  vpp[k]      （= 假 ADC 的 max−min，恒 ≥ 1）
        base + p*48 + [24 .. 36)  min[k]
        base + p*48 + [36 .. 48)  max[k]
      不足 PROF_PTS 的槽位填 0。

假 ADC 模型（TB 与这里必须**逐字一致**，否则 vpp 对不上）：
    h    = tuning ^ (tuning >> 13) ^ (tuning >> 23)        （32 位）
    vpp  = (h & 0x7FF) + 1                                 （1..2048，**恒不为 0**）
    mn   = (h >> 11) & 0xFF                                （0..255）
    mx   = mn + vpp                                        （≤ 2303，不会溢出 16 位）
    第 i 个样本 = mn + ((i mod 1024) · vpp) // 1023
  ⇒ 一个周期正好 1024 个样本、覆盖 [mn, mx] 全部整数端点，所以**无论捕获窗口
    从哪个相位开始**（settle/flush 会吃掉任意多个样本），1024 个样本的 min/max
    都精确等于 (mn, mx)。
  这是**测试编码器**，不是"真实的 DDS→DAC→ADC 链路模型"（那由 tb_awg /
  tb_ets_phase 覆盖）：它把"这一点当时的频率字"直接编码进 vpp，于是
  "读错点 / 用旧频率 / 表错位一格"都会让逐点比对立刻失败。

用法（工程根目录）：
    python sim/gen_bode_vec.py            # 写 sim/bode_vec.hex 并打印偏差
    python sim/gen_bode_vec.py --check    # 只打印，不写文件
"""

import argparse
import os

MAGIC = 0xB0DE_0002
PROF_PTS = 12          # 每个剖面在文件里固定的槽位数（= 最大点数）

CLK_HZ = 36_111_000    # 与 board_top_ps_rec 的 CLK_HZ 参数同源
PERIOD = 312           # idx64 SAMPLE_PERIOD 的复位值（三通道）
CYC_PER_US = 1         # ★ TB 把 1 µs 压成 1 拍：只改仿真时长，不改任何期待值
CAP_NS = 1024          # bode_eng 的 CAP_NS
F_MAX = 0x00FF_FFFF    # 24 位频率上限（bode_eng 的钳位）


def rq_const(clk_hz):
    """floor(2^48 / CLK_HZ)——与 bode_eng 的 localparam RQ 同值。"""
    return (1 << 48) // clk_hz


def tun_of(f_hz, period, clk_hz):
    """Hz → 32 位相位增量，逐位等于 board/bode_eng.sv 的 tun_of()。"""
    inc_q16 = period * rq_const(clk_hz)
    q = (f_hz * inc_q16 + 32768) >> 16
    if q == 0:
        return 1
    if q > 0xFFFF_FFFF:
        return 0xFFFF_FFFF
    return q


def f_next(f_hz, ratio_q16):
    """f(k+1) = (f·ratio + 32768) >> 16，钳在 [1, F_MAX]（= 固件 bode_freq_list）。"""
    q = (f_hz * ratio_q16 + 32768) >> 16
    if q == 0:
        return 1
    if q > F_MAX:
        return F_MAX
    return q


def adc_model(tuning):
    """假 ADC 的 (min, max, vpp)。TB 的 samp_of() 必须逐字相同。"""
    h = (tuning ^ (tuning >> 13) ^ (tuning >> 23)) & 0xFFFF_FFFF
    vpp = (h & 0x7FF) + 1
    mn = (h >> 11) & 0xFF
    return mn, mn + vpp, vpp


def profile(n, f0, ratio_q16, settle_us, amp):
    """一个剖面：算 f 序列、tuning 序列、以及每点的 (min,max,vpp)。"""
    fs, tunes, vpps, mns, mxs = [], [], [], [], []
    f = f0
    for k in range(n):
        fs.append(f)
        t = tun_of(f, PERIOD, CLK_HZ)
        tunes.append(t)
        mn, mx, vpp = adc_model(t)
        mns.append(mn)
        mxs.append(mx)
        vpps.append(vpp)
        f = f_next(f, ratio_q16)
    return {
        "n": n, "f0": f0, "ratio_q16": ratio_q16,
        "settle_us": settle_us, "amp": amp,
        "f": fs, "tuning": tunes, "vpp": vpps, "min": mns, "max": mxs,
    }


def report(p, name):
    """打印这个剖面的自检信息（偏差、去重、量程）。"""
    rho = p["ratio_q16"] / 65536.0
    print(f"  [{name}] n={p['n']} f0={p['f0']} Hz ratio_q16={p['ratio_q16']} "
          f"(ρ={rho:.6f}) settle={p['settle_us']}us amp={p['amp']}")
    worst = 0.0
    for k in range(p["n"]):
        f_ideal = p["f0"] * (rho ** k)
        # 反解：tuning 换回 Hz（= tuning·CLK_HZ/(period·2^32)）
        f_hat = p["tuning"][k] * CLK_HZ / (PERIOD * (1 << 32))
        d = abs(f_hat - f_ideal)
        worst = max(worst, d)
        print(f"      k={k:2d} f_fix={p['f'][k]:9d} f_ideal={f_ideal:12.3f} "
              f"f_hat={f_hat:12.3f} d={d:7.3f} Hz  tuning=0x{p['tuning'][k]:08X} "
              f"vpp={p['vpp'][k]:4d} (min={p['min'][k]}, max={p['max'][k]})")
    print(f"      max |f_hat - f_ideal| = {worst:.3f} Hz "
          f"({100.0 * worst / max(1, p['f'][-1]):.4f}% of last point)")
    # 不变量：vpp 恒 ≥ 1（TB 用 "0 = 从未写过" 判"没写到这一点"）
    bad = [k for k in range(p["n"]) if p["vpp"][k] < 1]
    assert not bad, f"vpp 必须恒 >= 1（否则 TB 的 0 判据失效）：{bad}"
    # 逐点 vpp 互不相同 ⇒ 表错位一格必被抓到
    uniq = len(set(p["vpp"]))
    print(f"      vpp distinct = {uniq}/{p['n']}"
          + ("" if uniq == p["n"] else "   ← 有重复，表错位不一定被抓到"))
    for k in range(p["n"]):
        assert p["max"][k] <= 0xFFFF, "16 位样本越界"
    return worst


def build(profiles):
    words = []
    words.append(MAGIC)
    words.append(CLK_HZ)
    words.append(PERIOD)
    words.append(CYC_PER_US)
    words.append(CAP_NS)
    words.append(len(profiles))
    for p in profiles:
        words += [p["n"], p["f0"], p["ratio_q16"], p["settle_us"], p["amp"]]
    for p in profiles:
        for key in ("tuning", "vpp", "min", "max"):
            blk = list(p[key]) + [0] * (PROF_PTS - p["n"])
            assert len(blk) == PROF_PTS
            words += blk
    return words


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="只打印，不写文件")
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                  "bode_vec.hex"))
    args = ap.parse_args()

    # 剖面 A：主扫频（8 点、120 Hz 起、每点 ×2.13，与固件的 2.3 个十倍频程同构；
    #            10^(2.3/7) 是固件 n=8 那一档的公式，但固件最小 n 是 4，这里只是
    #            取一个"每点差不多翻倍"的等比因子）
    prof_a = profile(n=8, f0=120,
                     ratio_q16=int(10.0 ** (2.3 / 7.0) * 65536 + 0.5),
                     settle_us=40, amp=200)
    # 剖面 B：互斥/中止那几条用它（点数更多、起点更低 ⇒ 频率字与 vpp 与 A 全不同，
    #            "表里第 k 项还是 0" 才有意义）
    prof_b = profile(n=12, f0=45,
                     ratio_q16=int(10.0 ** (2.3 / 11.0) * 65536 + 0.5),
                     settle_us=15, amp=90)

    print("== gen_bode_vec: BODE 定点参考向量 ==")
    print(f"  CLK_HZ={CLK_HZ} period={PERIOD} CYC_PER_US={CYC_PER_US} CAP_NS={CAP_NS}")
    print(f"  RQ = floor(2^48/CLK_HZ) = {rq_const(CLK_HZ)}")
    report(prof_a, "A")
    report(prof_b, "B")

    words = build([prof_a, prof_b])
    print(f"  共 {len(words)} 个字（{PROF_PTS}×4×2 + 头）")
    if not args.check:
        with open(args.out, "w", encoding="ascii", newline="\n") as f:
            for w in words:
                f.write("%08X\n" % (w & 0xFFFF_FFFF))
        print(f"  已写 {args.out}")
    else:
        print("  --check：未写文件")


if __name__ == "__main__":
    main()
