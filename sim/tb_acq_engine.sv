`timescale 1ns / 1ps

/* =============================================================================
 * tb_acq_engine.sv — v1 采集引擎自检台（RATE_DIV / FRAME_NS / GCTL / PRE_DEPTH）
 * -----------------------------------------------------------------------------
 * 被测的是**板级真实链路**，不是单独一个抽点模块：
 *
 *     rec_mmio（idx47..50 寄存器面 + idx54 状态）
 *        │ adc_run / adc_rate_div / adc_frame_ns / adc_acq_reset
 *        ▼
 *     xadc_sampler（ACQ_EN=1：312 拍轮询 + RATE 抽取 + RUN 闸门 + 帧边界 + FIFO）
 *        │ adc_frame_stb / adc_frame_cnt / adc_frame_pos
 *        ▼
 *     rec_mmio（idx54 FRAME_ST 读回）
 *
 * 采样节拍按**板级参数** CLK_HZ=36_111_000 / POLL_HZ=115_740 ⇒ PERIOD=312 拍。
 * XADC 用行为级 DRP 从机代替（den 后 3 拍给 drdy），只验证"自己写的"逻辑 ——
 * 和 tb_xadc_sampler 的做法一致。
 *
 * 用例（每个打印一行 [PASS]/[FAIL]）：
 *   T1 RATE=1：跑 64 个 312 拍窗口，FIFO 写入 == 64（±1）= N/312；
 *              同时 ADC_CNT(40) 的增量 ≈ 64（它是"每转换一次 +1"）
 *   T2 RATE=2 写入减半；RATE=0 当 1；RATE=300 钳到 256
 *   T3 FRAME_NS=256：第 256 个样本处出帧边界，第 257 个仍入 FIFO（level=300）
 *   T4 GCTL.RUN=0 停写、RUN=1 恢复；ARM/STOP 的读回位
 *   T5 GCTL.RESET 后 FIFO 空、ADC_CNT/帧计数归零，且复位后还能继续采
 *
 * 跑法（工程根目录）：
 *   iverilog -g2012 -o sim/build/tb_acq_engine.vvp ^
 *       sim/tb_acq_engine.sv board/rec_mmio.sv board/xadc_sampler.sv
 *   vvp sim/build/tb_acq_engine.vvp
 * ============================================================================= */
module tb_acq_engine;

    localparam int CLK_HZ  = 36_111_000;   // PS FCLK_CLK0 实测值
    localparam int POLL_HZ = 115_740;      // CLK_HZ/312
    localparam int NCLK    = 312;          // 每 312 拍一次转换（SPEC H1）

    logic clk = 1'b0;
    logic rst = 1'b1;
    always #10 clk = ~clk;                 // 20 ns 周期；只关心 312 拍的比例

    /* ------------------------------ MMIO 写口 ------------------------------ */
    logic        we    = 1'b0;
    logic [5:0]  idx_i = 6'd0;
    logic [31:0] wdata = 32'd0;
    logic [31:0] rdata;

    /* --------------------- rec_mmio ↔ xadc_sampler 边带 -------------------- */
    logic        adc_en, adc_clr_ovf, adc_rd_en;
    logic [6:0]  adc_ch0, adc_ch1;
    logic        adc_ch1_en;
    logic [15:0] adc_rd_data, adc_last;
    logic [10:0] adc_level;
    logic        adc_full, adc_ovf;
    logic [31:0] adc_cnt;
    logic        adc_run, adc_acq_reset;
    logic [8:0]  adc_rate_div;
    logic [10:0] adc_frame_ns;
    logic        adc_frame_stb;
    logic [15:0] adc_frame_cnt;
    logic [10:0] adc_frame_pos;

    /* ------------------------------ XADC DRP ------------------------------- */
    logic [6:0]  drp_daddr;
    logic        drp_den, drp_dwe;
    logic [15:0] drp_di, drp_do;
    logic        drp_drdy;

    rec_mmio u_rec (
        .clk (clk), .rst (rst),
        .we (we), .idx (idx_i), .wdata (wdata), .rdata (rdata),

        .h_scl_oe (), .h_sda_oe (), .h_sda_rd (1'b1),
        .a_scl_oe (), .a_sda_oe (), .a_sda_rd (1'b1),
        .f_h (16'd0), .addr_h (7'd0),
        .id00_h (8'd0), .idf5_h (8'd0), .idf6_h (8'd0),
        .pd_h (1'b0), .h_busy (1'b0),
        .f_a (16'd0), .addr_a (7'd0),
        .id00_a (8'd0), .idf5_a (8'd0), .idf6_a (8'd0),
        .pd_a (1'b0), .a_busy (1'b0),
        .health (8'h55),

        .col_wr (), .col_col (), .col_min (), .col_max (),
        .col_wr_bank (1'b0), .disp_commit (),
        .text_we (), .text_addr (), .text_data (),

        .dac_wr (), .dac_data (),
        .adc_en (adc_en), .adc_clr_ovf (adc_clr_ovf), .adc_rd_en (adc_rd_en),
        .adc_ch0 (adc_ch0), .adc_ch1 (adc_ch1), .adc_ch1_en (adc_ch1_en),
        .adc_rd_data (adc_rd_data), .adc_last (adc_last),
        .adc_level (adc_level), .adc_full (adc_full), .adc_ovf (adc_ovf),
        .adc_cnt (adc_cnt),

        .adc_run (adc_run), .adc_rate_div (adc_rate_div),
        .adc_frame_ns (adc_frame_ns), .adc_acq_reset (adc_acq_reset),
        .adc_frame_stb (adc_frame_stb),
        .adc_frame_cnt (adc_frame_cnt), .adc_frame_pos (adc_frame_pos),

        .trig_th (), .trig_mode (), .trig_en (), .trig_clear (),
        .trig_fired (1'b0), .trig_above (1'b0), .trig_cnt (32'd0),
        .meas_min (16'd0), .meas_max (16'd0), .meas_mean (16'd0), .meas_cnt (32'd0),

        .sweep_start (), .sweep_abort (), .sweep_play (),
        .sweep_ptr (), .sweep_settle (), .sweep_avg (),
        .sweep_busy (1'b0), .sweep_done (1'b0), .sweep_ndone (9'd0),
        .sweep_cur_code (8'd0), .sweep_rd_avg (16'd0), .sweep_rd_ok (1'b0),
        .dac_byte_eff (8'hFF),
        .rv_rdata (32'h0)
    );

    xadc_sampler #(
        .CLK_HZ  (CLK_HZ),
        .POLL_HZ (POLL_HZ),
        .FIFO_AW (10),
        .ACQ_EN  (1'b1)          // ★ 打开 v1 采集引擎（板级也是这么传的）
    ) dut (
        .clk (clk), .rst (rst),
        .en  (adc_en), .ch0 (adc_ch0), .ch1 (adc_ch1), .ch1_en (adc_ch1_en),
        .daddr (drp_daddr), .den (drp_den), .dwe (drp_dwe), .di (drp_di),
        .do_ (drp_do), .drdy (drp_drdy),
        .rd_en (adc_rd_en), .clr_ovf (adc_clr_ovf),
        .rd_data (adc_rd_data), .level (adc_level),
        .full (adc_full), .overflow (adc_ovf), .sample_cnt (adc_cnt),
        .last_data (adc_last), .sample_stb (),

        .run       (adc_run),
        .rate_div  (adc_rate_div),
        .frame_ns  (adc_frame_ns),
        .acq_reset (adc_acq_reset),
        .frame_stb (adc_frame_stb),
        .frame_cnt (adc_frame_cnt),
        .frame_pos (adc_frame_pos)
    );

    /* -------------------------------------------------------------------------
     * 行为级 DRP 从机：den 后 3 拍拉 drdy，do 给一个可预测的递增码。
     * 只关心"有没有转换"，不关心码值 —— 抽点/帧边界与数据内容无关。
     * ---------------------------------------------------------------------- */
    logic [1:0]  drp_dly;
    logic [15:0] conv_n;

    always @(posedge clk) begin
        if (rst) begin
            drp_dly  <= 2'd0;
            drp_drdy <= 1'b0;
            drp_do   <= 16'h0000;
            conv_n   <= 16'd0;
        end else begin
            drp_dly  <= {drp_dly[0], drp_den};
            drp_drdy <= drp_dly[1];
            if (drp_den)           conv_n <= conv_n + 16'd1;
            if (drp_dly[1])        drp_do <= conv_n;
        end
    end

    /* -------------------------------------------------------------------------
     * 观测：FIFO 写入次数 / 帧边界脉冲数。
     * 本台子从不 pop，所以 level 每 +1 就是一次真的 FIFO 写。
     * ---------------------------------------------------------------------- */
    int          wr_total  = 0;
    int          frm_total = 0;
    logic [10:0] lvl_q     = 11'd0;

    always @(posedge clk) begin
        lvl_q <= adc_level;
        if (adc_level == lvl_q + 11'd1) wr_total <= wr_total + 1;
        if (adc_frame_stb)              frm_total <= frm_total + 1;
    end

    /* ------------------------------ 计分 ------------------------------ */
    int pass_cnt = 0;
    int fail_cnt = 0;
    int case_err = 0;

    task automatic chk(input string nm, input int got, input int exp);
        if (got == exp) $display("  ok   %-44s = %0d", nm, got);
        else begin
            $display("  FAIL %-44s = %0d（期望 %0d）", nm, got, exp);
            case_err++;
        end
    endtask

    task automatic chk_in(input string nm, input int got, input int lo, input int hi);
        if ((got >= lo) && (got <= hi))
            $display("  ok   %-44s = %0d  [%0d..%0d]", nm, got, lo, hi);
        else begin
            $display("  FAIL %-44s = %0d  （期望 %0d..%0d）", nm, got, lo, hi);
            case_err++;
        end
    endtask

    task automatic case_done(input string nm);
        if (case_err == 0) begin
            pass_cnt++;
            $display("[PASS] %s", nm);
        end else begin
            fail_cnt++;
            $display("[FAIL] %s（%0d 项检查失败）", nm, case_err);
        end
    endtask

    /* ------------------------------ MMIO 读写 ------------------------------
     * we 在 negedge 拉高一个整拍 ⇒ rec_mmio 在中间那个 posedge 恰好采到一次。
     * ---------------------------------------------------------------------- */
    task automatic mmio_wr(input [5:0] i, input [31:0] d);
        @(negedge clk);
        we    = 1'b1;
        idx_i = i;
        wdata = d;
        @(negedge clk);
        we    = 1'b0;
    endtask

    task automatic mmio_rd(input [5:0] i, output [31:0] d);
        @(negedge clk);
        idx_i = i;            // rec_mmio 的 rdata 是组合的，靠 idx 选
        @(negedge clk);
        d = rdata;
    endtask

    /* 等到第一次真的写 FIFO，返回当时的累计写次数（作为测量基准） */
    task automatic wait_wr_base(output int base);
        int b0;
        b0 = wr_total;
        wait (wr_total > b0);
        @(negedge clk);
        base = wr_total;
    endtask

    /* 从当前时刻起 measure NCLK*periods 拍内新增的 FIFO 写次数 */
    task automatic count_writes(input int periods, output int n);
        int b0;
        b0 = wr_total;
        repeat (periods * NCLK) @(posedge clk);
        @(negedge clk);
        n = wr_total - b0;
    endtask

    /* =========================================================================
     * T1：RATE=1，64 个 312 拍窗口 ⇒ 写入 64（±1）= N/312
     * ====================================================================== */
    task automatic t1_rate1;
        int         n, c0, c1, t0, t1;
        logic [31:0] rv;
        case_err = 0;
        $display("---- T1: RATE=1, expect writes == N/312 ----");

        mmio_wr(6'd50, 32'h4);        // GCTL.RESET：清干净
        mmio_wr(6'd38, 32'h1);        // ADC_CTL：en=1（绝不写 0x2，见 H3）
        mmio_wr(6'd47, 32'd100);      // PRE_DEPTH 占位记录
        mmio_wr(6'd48, 32'd1);        // RATE_DIV=1
        mmio_wr(6'd49, 32'd1024);     // FRAME_NS=1024
        mmio_wr(6'd50, 32'h1);        // GCTL.RUN

        mmio_rd(6'd47, rv);
        chk("T1 PRE_DEPTH readback", rv[9:0], 100);
        chk("T1 PRE_OK (100 <= 1024)", rv[10], 1);
        mmio_rd(6'd48, rv);
        chk("T1 RATE readback", rv[8:0], 1);
        mmio_rd(6'd49, rv);
        chk("T1 NS readback", rv[10:0], 1024);
        mmio_rd(6'd50, rv);
        chk("T1 GCTL.run readback", rv[0], 1);

        wait_wr_base(n);
        /* 直接量相邻两次 FIFO 写的间隔：RATE=1 必须正好 312 拍（= 6240 ns @20ns） */
        t0 = $time;
        wait (wr_total > n);
        @(negedge clk);
        t1 = $time;
        chk("T1 consecutive write period (clk)", (t1 - t0) / 20, NCLK);

        mmio_rd(6'd40, rv);
        c0 = rv;
        count_writes(64, n);
        mmio_rd(6'd40, rv);
        c1 = rv - c0;

        chk_in("T1 FIFO writes / 64 periods", n, 63, 65);
        chk_in("T1 ADC_CNT delta (每转换一次+1)", c1, 62, 66);

        mmio_wr(6'd50, 32'h2);        // STOP
        case_done("T1 rate=1 (fs=fclk/312)");
    endtask

    /* =========================================================================
     * T2：RATE=2 写入减半；RATE=0 当 1；RATE=300 钳到 256
     * ====================================================================== */
    task automatic t2_rate;
        int         n, c0, c1, t0, t1;
        logic [31:0] rv;
        case_err = 0;
        $display("---- T2: RATE=2 / RATE=0 / clamp ----");

        mmio_wr(6'd50, 32'h2);        // STOP
        mmio_wr(6'd50, 32'h4);        // RESET
        mmio_wr(6'd48, 32'd2);
        mmio_wr(6'd49, 32'd1024);
        mmio_wr(6'd50, 32'h1);        // RUN
        mmio_rd(6'd48, rv);
        chk("T2 RATE=2 readback", rv[8:0], 2);

        wait_wr_base(n);
        t0 = $time;
        wait (wr_total > n);
        @(negedge clk);
        t1 = $time;
        chk("T2 RATE=2 write period (clk)", (t1 - t0) / 20, NCLK * 2);

        c0 = adc_cnt;                 // 直接看采样器输出（= idx40）
        count_writes(64, n);
        c1 = adc_cnt - c0;
        chk_in("T2 RATE=2 FIFO writes (half)", n, 31, 33);
        chk_in("T2 RATE=2 ADC_CNT still ~64", c1, 62, 66);

        // 写 0 当 1
        mmio_wr(6'd50, 32'h2);
        mmio_wr(6'd50, 32'h4);
        mmio_wr(6'd48, 32'd0);
        mmio_wr(6'd50, 32'h1);
        mmio_rd(6'd48, rv);
        chk("T2 RATE=0 -> 1 readback", rv[8:0], 1);
        wait_wr_base(n);
        count_writes(32, n);
        chk_in("T2 RATE=0 writes (=1x)", n, 31, 33);

        // 写 300 钳到 256
        mmio_wr(6'd48, 32'd300);
        mmio_rd(6'd48, rv);
        chk("T2 RATE=300 clamp to 256", rv[8:0], 256);
        mmio_wr(6'd50, 32'h2);
        case_done("T2 rate divider");
    endtask

    /* =========================================================================
     * T3：FRAME_NS=256 —— 第 256 个样本置帧边界，第 257 个不丢
     * ====================================================================== */
    task automatic t3_frame;
        int          w0, total, p0;
        logic [31:0] rv;
        case_err = 0;
        $display("---- T3: FRAME_NS=256 ----");

        mmio_wr(6'd50, 32'h2);        // STOP
        mmio_wr(6'd50, 32'h4);        // RESET
        mmio_wr(6'd48, 32'd1);        // RATE=1
        mmio_wr(6'd49, 32'd256);      // NS=256
        w0 = wr_total;
        p0 = frm_total;
        mmio_wr(6'd50, 32'h1);        // RUN

        wait (adc_frame_cnt >= 16'd1);
        repeat (4) @(posedge clk);    // 等 monitor 与计数器都稳定（期间不会有新写）
        total = adc_frame_cnt * 256 + adc_frame_pos;

        chk("T3 frame_cnt at first boundary", adc_frame_cnt, 1);
        chk("T3 frame_pos at boundary", adc_frame_pos, 0);
        chk("T3 writes at boundary == 256", wr_total - w0, 256);
        chk("T3 accepted == 256", total, 256);
        chk("T3 boundary pulses", frm_total - p0, 1);

        // 再来 44 个 → 共 300，验证第 257 个没被吞
        wait (wr_total - w0 >= 300);
        @(negedge clk);
        chk("T3 level == 300 (no loss)", adc_level, 300);
        chk("T3 257th sample kept", (adc_level >= 11'd257) ? 1 : 0, 1);
        chk("T3 frame_cnt still 1", adc_frame_cnt, 1);
        chk("T3 frame_pos == 44", adc_frame_pos, 44);

        mmio_rd(6'd54, rv);
        chk("T3 FRAME_ST frame_cnt", rv[31:16], 1);
        chk("T3 FRAME_ST frame_pos", rv[10:0], 44);
        chk("T3 FRAME_ST sticky", rv[15], 1);

        mmio_wr(6'd50, 32'h2);        // STOP
        case_done("T3 frame boundary + no sample loss");
    endtask

    /* =========================================================================
     * T4：GCTL.RUN=0 真的停写；RUN=1 恢复；ARM/STOP 读回位
     * ====================================================================== */
    task automatic t4_run;
        int          wa, la, got;
        logic [31:0] rv;
        case_err = 0;
        $display("---- T4: GCTL.RUN gate + ARM status ----");

        mmio_wr(6'd50, 32'h2);        // STOP（T3 尾部已停，这里再确认一次）
        repeat (4) @(posedge clk);
        wa = wr_total;
        la = adc_level;
        mmio_rd(6'd50, rv);
        chk("T4 read run=0 after STOP", rv[0], 0);

        repeat (NCLK * 4) @(posedge clk);
        @(negedge clk);
        chk("T4 no FIFO writes while RUN=0", wr_total - wa, 0);
        chk("T4 level frozen while RUN=0", adc_level, la);

        mmio_wr(6'd50, 32'h1);        // RUN
        mmio_rd(6'd50, rv);
        chk("T4 read run=1 after RUN", rv[0], 1);

        got = 0;
        repeat (NCLK * 3) begin
            @(posedge clk);
            if (wr_total > wa) got = 1;
        end
        chk("T4 writes resume after RUN=1", got, 1);

        // ARM：run 保持 1，armed/trig_wait 置起
        mmio_wr(6'd50, 32'h8);
        mmio_rd(6'd50, rv);
        chk("T4 ARM readback run|armed|wait", rv[2:0], 3'b111);

        // STOP 同时清 run/armed/trig_wait
        mmio_wr(6'd50, 32'h2);
        mmio_rd(6'd50, rv);
        chk("T4 STOP clears run/armed/wait", rv[2:0], 3'b000);

        case_done("T4 RUN gate + ARM status");
    endtask

    /* =========================================================================
     * T5：GCTL.RESET 后 FIFO 空、计数归零；复位后还能继续采
     * ====================================================================== */
    task automatic t5_reset;
        logic [31:0] rv;
        case_err = 0;
        $display("---- T5: GCTL.RESET ----");

        mmio_wr(6'd50, 32'h2);        // STOP
        mmio_wr(6'd38, 32'h0);        // ADC en=0（写 0x0 是安全的；★绝不写 0x2）
        repeat (32) @(posedge clk);   // 等在飞的转换走完，之后不会再有 cap
        mmio_wr(6'd50, 32'h4);        // RESET
        repeat (4) @(posedge clk);

        mmio_rd(6'd37, rv);
        chk("T5 FIFO level == 0", rv[10:0], 0);
        mmio_rd(6'd40, rv);
        chk("T5 ADC_CNT == 0", rv, 0);
        mmio_rd(6'd54, rv);
        chk("T5 frame_cnt == 0", rv[31:16], 0);
        chk("T5 frame_pos == 0", rv[10:0], 0);
        chk("T5 frame sticky == 0", rv[15], 0);
        mmio_rd(6'd36, rv);
        chk("T5 ADC_ST == 0", rv[2:0], 0);

        // 复位后引擎还能工作
        mmio_wr(6'd38, 32'h1);
        mmio_wr(6'd50, 32'h1);
        repeat (NCLK * 2) @(posedge clk);
        chk("T5 writes resume after RESET", (adc_level >= 11'd1) ? 1 : 0, 1);
        mmio_wr(6'd50, 32'h2);

        case_done("T5 RESET clears FIFO + counters");
    endtask

    /* =========================================================================
     * 主流程
     * ====================================================================== */
    initial begin
        if ((CLK_HZ / POLL_HZ) != NCLK) begin
            $display("[FAIL] 参数错误：CLK_HZ/POLL_HZ = %0d，应为 312", CLK_HZ / POLL_HZ);
            $fatal(1, "bad PERIOD");
        end
        $display("== tb_acq_engine: fclk=%0d Hz, PERIOD=%0d clk, fs=%0d Hz ==",
                 CLK_HZ, CLK_HZ / POLL_HZ, CLK_HZ / NCLK);

        rst = 1'b1;
        repeat (8) @(posedge clk);
        @(negedge clk);
        rst = 1'b0;
        repeat (8) @(posedge clk);

        t1_rate1();
        t2_rate();
        t3_frame();
        t4_run();
        t5_reset();

        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) $fatal(1, "tb_acq_engine FAILED");
        $finish;
    end

    /* 总超时保护：正常 ~20 万拍（4 ms 仿真时间），这里给到 20 ms */
    initial begin
        #20_000_000;
        $display("[FAIL] 仿真总超时 at %0t", $time);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $fatal(1, "timeout");
    end

endmodule
