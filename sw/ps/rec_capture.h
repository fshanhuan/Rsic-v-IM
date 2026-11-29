/* =============================================================================
 * sw/ps/rec_capture.h -- 记录仪 FIFO 的"取样本"逻辑（**板子和 PC 共用同一份**）
 * -----------------------------------------------------------------------------
 * 为什么把这段抽出来：
 *   2026-11-20 00:30 在这段里查出两个真 bug（而且只有在"有卡"时才会跑到）：
 *     1) idx35(0x8C) 读**只是窥视队头**，弹出必须写 idx38(0x98) 的 bit2；
 *        原来的代码只读不弹 → 1024 个样本全是同一个队头值。
 *     2) XADC 结果是**左对齐 16 位**，12 位码在 [15:4]；原来的 `& 0x0FFF`
 *        取成了低 12 位。
 *   这两个 bug 能活几个月，是因为这段代码在 PC 上从来跑不到（主机测试只测
 *   fat32/sd_wr，不测 MMIO 取样本）。抽到 header 里以后：
 *     · 板上：sd_fat_sd.c 用真实的 Xil_In32/Xil_Out32 调它
 *     · PC 上：tools/ps/host/rec_capture_test.c 用假的 rec_mmio 模型调它
 *   —— 同一份代码，两边都跑，协议错了 PC 上立刻红。
 *
 * ★ 2026-11-29 修掉第 3 个真 bug（**满 FIFO 被当成空**）：
 *   这里原来写的是 `REC_OFF_ST = 0x94`，而 0x94 是 **ADC_LVL（[10:0] 深度数值）**，
 *   不是状态字；状态字在 **0x90 ADC_ST**（bit0 full / bit1 ovf / bit2 有数据）。
 *   拿 `0x94 & 0x4`（bit2）去判"有数据"，等价于判"深度 == 4 的倍数且 bit2 置位"：
 *     · level=1024（满）时 `1024 & 4 == 0` ⇒ 判成**空**
 *     · level=4/5/6/7 时又恰好为 1 ⇒ 判成"有数据"（偶然正确）
 *   结果 rec_capture() 在 FIFO 满的时候空转到 REC_GUARD 圈再返回 0 ——
 *   板上症状是插卡记录报 FAIL_no_samples，而 STAT 里 lvl=1024 明明有 1024 个点。
 *   偏移改回 0x90 之后，判据就是 RTL 的 bit2 本身，与 level 数值彻底解耦。
 *
 * 寄存器（PS 侧 0x4001_0000 + 偏移，见 board/rec_mmio.sv）：
 *   0x8C  idx35 ADC_DATA  读 = FIFO 队头（**只窥视**，不弹）
 *   0x90  idx36 ADC_ST    bit0 full / bit1 ovf / **bit2 有数据**（level != 0）
 *   0x94  idx37 ADC_LVL   [10:0] FIFO 现有样本数（0..1024）——**数值，不是状态位**
 *   0x98  idx38 ADC_CTL   写 bit2 = 弹出一个；bit0 = en（bit2=1 时 bit0 被忽略）
 *   0xA0  idx40 ADC_CNT   累计**转换次数**（每次转换 +1，与 FIFO 满/抽点/RUN 无关；
 *                         2026-11-29 的 RTL 语义，用来证明"取的时候数据在动"）
 *
 * 用法见 sd_fat_sd.c 与 host/rec_capture_test.c。
 * ============================================================================= */
#ifndef REC_CAPTURE_H
#define REC_CAPTURE_H

#define REC_OFF_DATA  0x8CU
#define REC_OFF_ST    0x90U       /* ADC_ST（★ 不是 0x94：那是 ADC_LVL 深度值） */
#define REC_OFF_LVL   0x94U       /* ADC_LVL：[10:0] 深度（本文件只读 ST，不用它） */
#define REC_OFF_CTL   0x98U
#define REC_OFF_CNT   0xA0U

/* bit2: FIFO 里有数据。名字里不要出现 "LEVEL" —— 它跟 level 的**数值**无关，
 * 只跟"level != 0"这个状态有关（这正是 0x94 那个 bug 的认知根源）。 */
#define REC_ST_DATA_MASK  0x4U
/* 旧名保留：只为不打断既有调用方；语义已经是 ADC_ST 的 bit2。 */
#define REC_ST_LEVEL_MASK REC_ST_DATA_MASK
#define REC_CTL_EN        0x1U    /* bit0: 启动轮询 */
#define REC_CTL_POP       0x4U    /* bit2: 弹出一个（与 en 同拍写时 en 被忽略） */

#define REC_GUARD         200000U /* 等"有数据"的上限，超时即认为取完了 */

typedef struct {
    unsigned int (*rd)(unsigned int addr);
    void         (*wr)(unsigned int addr, unsigned int val);
    /* 写是 posted 的：不等它落地就再窥视会又读到同一个队头。
     * 板上给 dsb；PC 上给 NULL（顺序执行，不需要）。 */
    void         (*barrier)(void);
} rec_io_ops;

/* 取最多 max 个样本；返回实际拿到的个数，c0/c1 是前后两次 adc_cnt。 */
static inline unsigned int rec_capture(const rec_io_ops *io, unsigned int base,
                                       unsigned short *out, unsigned int max,
                                       unsigned int *c0, unsigned int *c1)
{
    unsigned int n = 0U;
    unsigned int guard;

    *c0 = io->rd(base + REC_OFF_CNT);
    io->wr(base + REC_OFF_CTL, REC_CTL_EN);

    while (n < max) {
        guard = 0U;
        /* 只读 ADC_ST(0x90) 的 bit2：level=1024 也照样是"有数据"。 */
        while (((io->rd(base + REC_OFF_ST) & REC_ST_DATA_MASK) == 0U) && (guard < REC_GUARD)) {
            guard++;
        }
        if (guard >= REC_GUARD) {
            break;                          /* FIFO 空了：正常结束 */
        }
        /* 左对齐 16 位 -> 12 位码 */
        out[n] = (unsigned short)((io->rd(base + REC_OFF_DATA) >> 4) & 0x0FFFU);
        io->wr(base + REC_OFF_CTL, REC_CTL_POP);
        if (io->barrier) { io->barrier(); }
        n++;
    }

    *c1 = io->rd(base + REC_OFF_CNT);
    return n;
}

#endif /* REC_CAPTURE_H */
