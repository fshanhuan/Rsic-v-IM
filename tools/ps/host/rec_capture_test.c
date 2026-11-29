/* =============================================================================
 * tools/ps/host/rec_capture_test.c -- 在 PC 上验 sw/ps/rec_capture.h 的取样本逻辑
 * -----------------------------------------------------------------------------
 * 为什么要有这个测试：
 *   2026-11-20 00:30 在板上查出两个真 bug，都在"取样本"那几行里：
 *     1) 读 0x8C **只是窥视队头**，弹出要写 0x98 的 bit2 —— 原来只读不弹，
 *        于是 1024 个样本全是同一个值（实测全 3706）；
 *     2) XADC 结果左对齐，12 位码要 `>>4`，原来 `& 0x0FFF` 取的是低 12 位。
 *   这两个 bug 活了几个月，因为这段代码**只有插了卡才会在板上跑到**，
 *   而主机测试原来只测 fat32/sd_wr，从不碰 MMIO。
 *
 * 这个测试用一个**假的 rec_mmio**（和 board/rec_mmio.sv 同语义：peek 不弹、
 * 写 bit2 才弹）去调**同一份 rec_capture()**，于是协议写错了这里立刻红。
 *
 * ★ 2026-11-29 修第 3 个真 bug（满 FIFO 被当成空），本文件的"参考模型"也一起改：
 *   原来 fake_rd() 对 **0x94** 也返回状态字 —— 等于把 rec_capture.h 里写错的偏移
 *   照抄进了参考模型，于是两边一起错、测试照样绿。现在假模型严格按 idx 分口：
 *     0x90 ADC_ST  = 状态字（bit0 full / bit1 ovf / bit2 有数据）
 *     0x94 ADC_LVL = [10:0] 深度**数值**（level=1024 时 1024&4==0，正是那个坑）
 *   另外 idx40(ADC_CNT) 改成**每次转换 +1**（与 FIFO 满/弹出无关）——新的 RTL 语义
 *   （board/xadc_sampler.sv:286）；旧模型把 +1 放在 POP 上，等于把"必须抽干 FIFO
 *   才能测速率"这条错结论固化进了模型。
 *
 * 编译（Windows + mingw gcc / WSL gcc 都可以）：
 *   gcc -O2 -Wall -Wextra -Isw/ps -o rec_capture_test tools/ps/host/rec_capture_test.c
 * 运行：
 *   ./rec_capture_test
 * ============================================================================= */
#include <stdio.h>
#include "rec_capture.h"

#define FIFO_DEPTH 1024U
#define BASE       0x40010000U

/* 0x90 ADC_ST 的位（本文件只关心 bit2，其余为"模型要像 RTL"而定义） */
#define ST_FULL 0x1U
#define ST_OVF  0x2U

static unsigned short fifo[FIFO_DEPTH];
static unsigned int    wp, rp;          /* 累计写入 / 累计弹出；level = wp - rp */
static unsigned int    conv_total;      /* idx40：转换次数，与 FIFO 满无关 */
static unsigned int    en, ovf;
static int             peeks;           /* 累计窥视次数，用来验"窥视不弹" */

static unsigned int level(void) { return wp - rp; }

/* 一次 XADC 转换：idx40 **无条件** +1；只有 FIFO 不满（do_wr 的 !full 闸门）
 * 才写进去。对应 board/xadc_sampler.sv:286（计数）/ :175（do_wr）。 */
static void convert(unsigned short raw)
{
    conv_total++;
    if (level() < FIFO_DEPTH) {
        fifo[wp % FIFO_DEPTH] = raw;
        wp++;
    } else {
        ovf = ST_OVF;                    /* wr_ovf：想写但满了 —— 溢出就是这么丢的 */
    }
}

/* 被测代码要用到的寄存器 */
static unsigned int fake_rd(unsigned int addr)
{
    unsigned int off = addr - BASE;
    if (off == REC_OFF_DATA) { peeks++; return fifo[rp % FIFO_DEPTH]; }
    if (off == REC_OFF_ST) {             /* 0x90 ADC_ST：状态字 */
        return ((level() != 0U) ? REC_ST_DATA_MASK : 0U)
             | ((level() >= FIFO_DEPTH) ? ST_FULL : 0U)
             | ovf;
    }
    if (off == REC_OFF_LVL) { return level(); }   /* 0x94 ADC_LVL：数值，不是状态字 */
    if (off == REC_OFF_CTL)  { return en; }
    if (off == REC_OFF_CNT)  { return conv_total; }
    return 0U;
}

static void fake_wr(unsigned int addr, unsigned int val)
{
    unsigned int off = addr - BASE;
    if (off == REC_OFF_CTL) {
        if ((val & REC_CTL_POP) != 0U) {
            if (level() != 0U) { rp++; } /* 弹出：只动读指针 */
        } else {
            en = val & 1U;               /* bit2=1 时 bit0 被忽略（与 RTL 一致） */
        }
    }
}

static const rec_io_ops fake_ops = { fake_rd, fake_wr, (void (*)(void))0 };

static int fails;
static void chk(const char *what, int got, int exp)
{
    if (got != exp) { printf("FAIL: %s (got %d, exp %d)\n", what, got, exp); fails++; }
    else            { printf("ok  : %s (%d)\n", what, got); }
}

int main(void)
{
    unsigned short buf[FIFO_DEPTH];
    unsigned int n, c0, c1, cexp, i, distinct, same_as_expected, st, lvl;

    /* ---- 1. 1024 次转换 = 把 FIFO 塞满（每次转换 idx40 都 +1）---- */
    for (i = 0U; i < FIFO_DEPTH; i++) {
        unsigned int code12 = 2529U + (i % 15U);        /* 2529..2543，像真温度 */
        convert((unsigned short)((code12 << 4) | 0x0U));
    }
    chk("conversions == 1024", (int)conv_total, (int)FIFO_DEPTH);
    chk("level == 1024", (int)level(), (int)FIFO_DEPTH);

    /* ---- 2. 状态口必须是 0x90；0x94 的回读只是深度数值 ---- */
    chk("REC_OFF_ST is ADC_ST (0x90)", (int)REC_OFF_ST, 0x90);
    st  = fake_rd(BASE + REC_OFF_ST);
    lvl = fake_rd(BASE + REC_OFF_LVL);
    chk("0x90 bit2 = data available at level 1024",
        ((st & REC_ST_DATA_MASK) != 0U) ? 1 : 0, 1);
    chk("0x90 bit0 = full at level 1024", ((st & ST_FULL) != 0U) ? 1 : 0, 1);
    chk("0x94 is ADC_LVL, a depth number", (int)lvl, (int)FIFO_DEPTH);
    /* ★ 旧 bug 的判据：读 0x94 再 & 0x4，level=1024 时得 0 ⇒ 满 FIFO 被判成空 */
    chk("old 0x94&bit2 test would call full FIFO 'empty'",
        ((lvl & REC_ST_DATA_MASK) == 0U) ? 1 : 0, 1);

    /* ---- 3. 满 FIFO 上的转换：idx40 照涨、level 不动（11-29 新语义）---- */
    for (i = 0U; i < 3U; i++) { convert(0x0FF0U); }
    chk("adc cnt keeps counting while FIFO full",
        (int)conv_total, (int)(FIFO_DEPTH + 3U));
    chk("level stays 1024 while FIFO full", (int)level(), (int)FIFO_DEPTH);
    chk("0x90 bit1 = overflow after the 3 lost conversions",
        ((fake_rd(BASE + REC_OFF_ST) & ST_OVF) != 0U) ? 1 : 0, 1);
    chk("still 'data available' while FIFO full",
        ((fake_rd(BASE + REC_OFF_ST) & REC_ST_DATA_MASK) != 0U) ? 1 : 0, 1);

    /* ---- 4. 窥视两次，读指针不能动（这就是原来的 bug 1）---- */
    {
        unsigned int a = fake_rd(BASE + REC_OFF_DATA);
        unsigned int b = fake_rd(BASE + REC_OFF_DATA);
        chk("two peeks return the same head", (int)(a == b), 1);
        chk("peek did not advance rp", (int)rp, 0);
    }

    /* ---- 5. 取全部 1024 个：满 FIFO **必须**取满（11-29 那个 bug 的回归）---- */
    cexp = conv_total;                   /* 期间没有新转换，c0/c1 都应等于它 */
    n = rec_capture(&fake_ops, BASE, buf, FIFO_DEPTH, &c0, &c1);
    chk("captured count (full FIFO != empty)", (int)n, (int)FIFO_DEPTH);
    chk("consume advanced rp", (int)rp, (int)wp);
    chk("adc_cnt before", (int)c0, (int)cexp);
    chk("adc_cnt after",  (int)c1, (int)cexp);

    /* ---- 6. 关键：不能是"同一个值重复 1024 次"（bug 1 的症状）---- */
    distinct = 0U;
    for (i = 0U; i < n; i++) {
        unsigned int j, seen = 0U;
        for (j = 0U; j < i; j++) { if (buf[j] == buf[i]) { seen = 1U; break; } }
        if (!seen) { distinct++; }
    }
    chk("distinct values (must be >1)", (int)(distinct > 1U), 1);
    chk("distinct values == 15", (int)distinct, 15);

    /* ---- 7. 每个值都必须等于对应元素的 raw>>4（bug 2 的症状：取了低 12 位）---- */
    same_as_expected = 0U;
    for (i = 0U; i < n; i++) {
        unsigned int exp = (fifo[i] >> 4) & 0x0FFFU;
        if (buf[i] == (unsigned short)exp) { same_as_expected++; }
    }
    chk("values == raw>>4", (int)same_as_expected, (int)n);
    chk("first value is a temperature code > 2500", (int)(buf[0] > 2500U), 1);

    /* ---- 8. FIFO 空了以后应立刻返回 0，不能死等 ---- */
    n = rec_capture(&fake_ops, BASE, buf, FIFO_DEPTH, &c0, &c1);
    chk("second capture on empty FIFO", (int)n, 0);

    printf("RESULT %s (%d failures)\n", (fails == 0) ? "PASS" : "FAIL", fails);
    return (fails == 0) ? 0 : 1;
}
