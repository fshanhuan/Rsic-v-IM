`timescale 1ns / 1ps
// SPDX-License-Identifier: Apache-2.0

/* =============================================================================
 * sim/acq_stub.sv — 采集侧桩：只实现 xadc_sampler 的 FIFO/计数语义
 * -----------------------------------------------------------------------------
 * 为什么需要它：
 *   rec_mmio 本身**没有 FIFO**，也没有采样源。它只把采集侧的 6 个信号当输入：
 *       adc_rd_data / adc_last / adc_level / adc_full / adc_ovf / adc_cnt
 *   并把控制当输出：adc_en / adc_clr_ovf / adc_rd_en，以及 v1 采集引擎的
 *   adc_run / adc_acq_reset（RATE_DIV/FRAME_NS 只影响进 FIFO 的抽点，与
 *   CAP 取帧的寄存器语义无关，本桩不建模）。
 *   真正的 FIFO 在 board/xadc_sampler.sv 里。所以要离线验证 "CAP 取帧"依赖的
 *   寄存器语义（peek 不弹 / pop 才弹 / level / cnt / en），必须有一个东西站在
 *   xadc_sampler 的位置上。这就是本文件。
 *
 * 本桩**逐条照抄** xadc_sampler.sv 的 FIFO 块语义（行号 = 2026-11-29 09:56 版）：
 *   · level = cnt，满 = 1024，rd_data = mem[rp] 纯组合窥视          (:257-259)
 *   · 弹出只由 rd_en 触发，且 cnt != 0 才算                          (:253-254)
 *   · 写闸门 = 本拍有转换结果 && RUN && !满                          (:175)
 *   · last_data 每次转换都更新（与满/RUN 无关）                      (:279)
 *   · **ADC_CNT 按真实转换次数计**：每 cap_now 一次 +1，与
 *     RATE_DIV / RUN / FIFO 满全都无关                                (:281-286)
 *     （旧版把 +1 放在 do_wr 里，满时停住 = 板上 "adc_cnt 卡在 1024"
 *      那条老症状；11-29 版已改，本桩跟新版，不要按旧版写回去。）
 *   · GCTL.RESET 单拍清 wp/rp/cnt/overflow/sample_cnt，不清 mem       (:269-277)
 *   · 满时写入丢样本并置 overflow；clr_ovf 优先级更高清 overflow      (:301-302)
 *
 * 只有 tb_* 三个口是本桩私有的测试控制口（不属于 xadc_sampler）：
 *   tb_hold  : 冻结转换（en 保持不变）——用来把 FIFO 内容做成确定值
 *   tb_flush : 清空 FIFO（等价于 GCTL.RESET 的采集侧效果）
 *   tb_push  : 手工塞一个样本（配合 tb_flush 造确定性序列）
 * ============================================================================= */
`default_nettype none

module acq_stub #(
    parameter int FIFO_AW  = 10,   // 1024 x 16，与 board_top_ps_rec 的 .FIFO_AW(10) 一致
    parameter int TICK_DIV = 8     // en=1 时每 TICK_DIV 拍产生一次转换（近似 312 拍）
) (
    input  wire         clk,
    input  wire         rst,

    /* ---- 与 xadc_sampler 的 FIFO 读出/控制侧一一对应 ---- */
    input  wire         en,
    input  wire         run,           // GCTL.run：1 = 允许写 FIFO
    input  wire         acq_reset,     // GCTL.RESET 单拍：清 FIFO/计数
    input  wire         clr_ovf,
    input  wire         rd_en,
    output logic [15:0] rd_data,
    output logic [10:0] level,
    output logic        full,
    output logic        overflow,
    output logic [31:0] sample_cnt,
    output logic [15:0] last_data,

    /* ---- 测试专用控制（不属于 xadc_sampler）---- */
    input  wire         tb_hold,
    input  wire         tb_flush,
    input  wire         tb_push,
    input  wire [15:0]  tb_push_data
);

    localparam logic [FIFO_AW:0] DEPTH     = (1 << FIFO_AW);
    localparam logic [15:0]      TICK_LAST = TICK_DIV - 1;

    /* ---------------------------- 转换节拍 ---------------------------- */
    logic [15:0] tick_div;
    logic        tick;

    always_ff @(posedge clk) begin
        if (rst) begin
            tick_div <= 16'd0;
            tick     <= 1'b0;
        end else begin
            tick <= 1'b0;
            if (!en || tb_hold) begin
                tick_div <= 16'd0;            // 停就复位相位：和 ph 的复位一样
            end else if (tick_div == TICK_LAST) begin
                tick_div <= 16'd0;
                tick     <= 1'b1;
            end else begin
                tick_div <= tick_div + 16'd1;
            end
        end
    end

    /* ---------------------------- FIFO 本体 ---------------------------- */
    logic [15:0]         mem [0:(1 << FIFO_AW) - 1];
    logic [FIFO_AW-1:0]  wp, rp;
    logic [FIFO_AW:0]    cnt;
    logic [11:0]         nsamp;            // 已产生多少次转换（只用于造数据）
    logic [15:0]         conv_val;

    /* XADC 左对齐：12 位码在 [15:4]。递增值只为可读，不代表任何通道。 */
    assign conv_val = {nsamp, 4'b0000};

    /* wr_req：真的想写 FIFO。RUN=0 时转换照跑但一个都不进（xadc_sampler.sv:175）。 */
    wire        wr_req = (tick && run) | tb_push;
    wire        do_wr  = wr_req && !full;
    wire        wr_ovf = wr_req &&  full;
    wire        do_rd  = rd_en && (cnt != '0);
    wire [15:0] wr_val = tb_push ? tb_push_data : conv_val;

    assign full    = (cnt == DEPTH);
    assign level   = cnt[10:0];
    assign rd_data = mem[rp];

    always_ff @(posedge clk) begin
        if (rst) begin
            wp         <= '0;
            rp         <= '0;
            cnt        <= '0;
            overflow   <= 1'b0;
            sample_cnt <= 32'd0;
            last_data  <= 16'd0;
            nsamp      <= 12'd0;
        end else if (acq_reset || tb_flush) begin
            /* GCTL.RESET：清指针/level/溢出/计数，mem 不清（xadc_sampler.sv:269-277）
             * tb_flush 取同样的效果，只是由 TB 直接触发。 */
            wp         <= '0;
            rp         <= '0;
            cnt        <= '0;
            overflow   <= 1'b0;
            sample_cnt <= 32'd0;
        end else begin
            if (tick)          last_data  <= conv_val;   // :279（满/RUN 都更新）
            /* :286：每次转换 +1。tb_push 是"手工注入一个转换结果"，同样算一次。 */
            if (tick || tb_push) sample_cnt <= sample_cnt + 32'd1;
            if (tick)          nsamp      <= nsamp + 12'd1;
            if (tb_push)       last_data  <= tb_push_data;
            if (do_wr) begin
                mem[wp] <= wr_val;
                wp      <= wp + 1'b1;
            end
            if (do_rd) rp <= rp + 1'b1;

            case ({do_wr, do_rd})
                2'b10:   cnt <= cnt + 1'b1;
                2'b01:   cnt <= cnt - 1'b1;
                default: ;
            endcase

            if (wr_ovf)  overflow <= 1'b1;
            if (clr_ovf) overflow <= 1'b0;               // :302（clr 优先）
        end
    end

endmodule

`default_nettype wire
