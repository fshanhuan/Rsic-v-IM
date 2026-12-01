`timescale 1ns / 1ps

/* =============================================================================
 * tb_xadc_cfg.sv — v3.0 XADC 配置写通道（DRP 低优先级写）自检台
 * -----------------------------------------------------------------------------
 * 被测的是**板级真实链路**（与 tb_acq_engine 同一套接法）：
 *
 *     rec_mmio（idx23/24/25 寄存器面）   idx41 ADC_LAST（读回）
 *        | cfg_addr / cfg_data / cfg_go
 *        v                                   ^
 *     xadc_sampler（CFG_EN=1） -- DRP --> 行为级 XADC 从机（配置寄存器阵列）
 *
 * 为什么要有这个 TB：这一轮的核心风险不是"写不写得出去"，而是
 *   **配置写会不会把 312 拍的采样节拍打断**（读 DRP 的 DEN/DRDY 握手是唯一数据通路，
 *   一旦写插进 S_ISSUE/S_WAIT/S_CAP，样本就会丢、ADC_CNT 与 FIFO 写入数就对不上）。
 *   所以下面每一条断言都指向那个风险，而不是"跑一遍不报错"。
 *
 * 用例（每个打印一行 [PASS]/[FAIL]，最后一行 == RESULT: n pass / 0 fail ==）：
 *   T1 写-读自洽：idx23/idx24 写什么读回什么；只写 CFG_ADDR/DATA 本身不产生 DRP 动作
 *   T2 只在空闲拍插入：写 DEN 只能出现在 S_CFG_WAIT（= 从 S_IDLE 发出的那一拍），
 *      且必须离上一次"读 DEN"至少 3 拍（DRDY 握手 2 拍，绝不能插进握着手里）
 *   T3 busy/done 时序：GO 后 busy 置起、done 恰好一拍且 12 拍内到、之后 busy 落回
 *   T4 写不打断读：相邻两次"读 DEN"的间隔恒为 312 拍（一 tick 不差），
 *      且 N 次读 DEN 与 ADC_CNT 的增量严格相等（没有一次握手被写偷走）
 *   T5 两次连续写：地址/数据在 GO 那一刻成对锁存，顺序与内容都对
 *   T6 固件的自证通路：把 ch0 指到 0x41，idx41 读回的就是刚写进 0x41 的值
 *      （固件 `CH 1/2` 的"读回自证"就靠这条，没有它就只能假装成功）
 *
 * 跑法（工程根目录）：
 *   iverilog -g2012 -o sim/build/tb_xadc_cfg.vvp ^
 *       sim/tb_xadc_cfg.sv board/rec_mmio.sv board/xadc_sampler.sv
 *   vvp sim/build/tb_xadc_cfg.vvp
 * ============================================================================= */
module tb_xadc_cfg;

    localparam int CLK_HZ  = 36_111_000;
    localparam int POLL_HZ = 115_740;
    localparam int NCLK    = 312;

    /* 状态机编码（xadc_sampler 里的 typedef 顺序）：
     * 0=S_IDLE 1=S_ISSUE 2=S_WAIT 3=S_CAP 4=S_CFG_WAIT */
    localparam logic [2:0] ST_IDLE = 3'd0;
    localparam logic [2:0] ST_CFG  = 3'd4;

    localparam logic [6:0]  ADDR_CFG41 = 7'h41;
    localparam logic [6:0]  ADDR_CFG48 = 7'h48;
    localparam logic [15:0] CFG41_SEQ3 = 16'h31A0;   // single channel, AD11 (INIT value)
    localparam logic [15:0] CFG41_SEQ2 = 16'h21A0;   // continuous sequence (SEQ=0010)
    localparam logic [15:0] CFG48_TRI  = 16'h0C04;   // AD11 | AD10 | AD2

    logic clk = 1'b0;
    logic rst = 1'b1;
    always #10 clk = ~clk;

    /* ------------------------------ MMIO 写口 ------------------------------ */
    logic        we    = 1'b0;
    logic [6:0]  idx_i = 7'd0;
    logic [31:0] wdata = 32'd0;
    logic [31:0] rdata;

    /* --------------------- rec_mmio <-> xadc_sampler 边带 -------------------- */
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

    /* v3.0：配置写通道边带 */
    logic [6:0]  cfg_addr;
    logic [15:0] cfg_data;
    logic        cfg_go, cfg_done, cfg_busy;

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

        .dac_wr (), .dac_data (), .awg_shape (), .awg_en (), .awg_div (),
        .awg_amp (), .awg_offset (), .awg_duty (), .dds_tuning (),

        .adc_en (adc_en), .adc_clr_ovf (adc_clr_ovf), .adc_rd_en (adc_rd_en),
        .adc_ch0 (adc_ch0), .adc_ch1 (adc_ch1), .adc_ch1_en (adc_ch1_en),
        .adc_rd_data (adc_rd_data), .adc_last (adc_last),
        .adc_level (adc_level), .adc_full (adc_full), .adc_ovf (adc_ovf),
        .adc_cnt (adc_cnt),

        .adc_run (adc_run), .adc_rate_div (adc_rate_div),
        .adc_frame_ns (adc_frame_ns), .adc_acq_reset (adc_acq_reset),
        .adc_blk (),
        .adc_frame_stb (adc_frame_stb),
        .adc_frame_cnt (adc_frame_cnt), .adc_frame_pos (adc_frame_pos),

        .cfg_addr (cfg_addr), .cfg_data (cfg_data), .cfg_go (cfg_go),
        .cfg_done (cfg_done), .cfg_busy (cfg_busy),

        .trig_th (), .trig_mode (), .trig_en (), .trig_clear (),
        .trig_fired (1'b0), .trig_above (1'b0), .trig_cnt (32'd0),
        .meas_min (16'd0), .meas_max (16'd0), .meas_mean (16'd0), .meas_cnt (32'd0),

        .sweep_start (), .sweep_abort (), .sweep_play (),
        .sweep_ptr (), .sweep_settle (), .sweep_avg (),
        .sweep_busy (1'b0), .sweep_done (1'b0), .sweep_ndone (9'd0),
        .sweep_cur_code (8'd0), .sweep_rd_avg (16'd0), .sweep_rd_ok (1'b0),
        .dac_byte_eff (8'h00),
        .rv_rdata (32'h0)
    );

    xadc_sampler #(
        .CLK_HZ  (CLK_HZ),
        .POLL_HZ (POLL_HZ),
        .FIFO_AW (10),
        .ACQ_EN  (1'b1),
        .CFG_EN  (1'b1)          // 本 TB 测的就是这条通道
    ) dut (
        .clk (clk), .rst (rst),
        .en  (adc_en), .ch0 (adc_ch0), .ch1 (adc_ch1), .ch1_en (adc_ch1_en),
        .daddr (drp_daddr), .den (drp_den), .dwe (drp_dwe), .di (drp_di),
        .do_ (drp_do), .drdy (drp_drdy),
        .cfg_addr (cfg_addr), .cfg_data (cfg_data), .cfg_req (cfg_go),
        .cfg_done (cfg_done), .cfg_busy (cfg_busy),
        .rd_en (adc_rd_en), .clr_ovf (adc_clr_ovf),
        .rd_data (adc_rd_data), .level (adc_level),
        .full (adc_full), .overflow (adc_ovf), .sample_cnt (adc_cnt),
        .last_data (adc_last), .sample_stb (),

        .run       (adc_run),
        .rate_div  (adc_rate_div),
        .frame_ns  (adc_frame_ns),
        .acq_reset (adc_acq_reset),
        .trig_en   (1'b0),
        .trig_fired(1'b0),
        .blk       (1'b0),
        .frame_stb (adc_frame_stb),
        .frame_cnt (adc_frame_cnt),
        .frame_pos (adc_frame_pos)
    );

    /* -------------------------------------------------------------------------
     * 行为级 XADC：0x00..0x3F = 通道转换结果（每次读给一个新码），
     *             0x40..0x5F = 配置寄存器阵列（写进去立刻生效，和真 XADC 一样）。
     * ---------------------------------------------------------------------- */
    logic [15:0] cfg_reg [0:63];
    logic [15:0] samp_gen;
    logic [ 1:0] dly;
    logic        drdy_r;
    logic [ 6:0] in_addr;
    logic        in_dwe;
    logic [15:0] in_data;

    /* DRP 观测计数（供断言用） */
    int  rd_den_n;
    int  wr_den_n;
    int  done_n;
    int  wr_addr_log [0:15];
    int  wr_data_log [0:15];
    int  t_last_rd;
    int  bad_rd_gap;
    int  bad_wr_state;
    int  bad_wr_close;
    int  bad_done_width;
    int  busy_rise_n;
    int  t_prev_rd;

    assign drp_do = (in_addr[6]) ? cfg_reg[in_addr[5:0]] : samp_gen;

    always @(posedge clk) begin
        if (rst) begin
            dly        <= 2'd0;
            drdy_r     <= 1'b0;
            drp_drdy   <= 1'b0;
            in_addr    <= 7'd0;
            in_dwe     <= 1'b0;
            in_data    <= 16'd0;
            samp_gen   <= 16'h0100;
            rd_den_n   <= 0;
            wr_den_n   <= 0;
            t_last_rd  <= 0;
            t_prev_rd  <= 0;
            bad_rd_gap <= 0;
            bad_wr_state <= 0;
            bad_wr_close <= 0;
        end else begin
            dly      <= {dly[0], drp_den};
            drp_drdy <= dly[1];
            if (drp_den) begin
                in_addr <= drp_daddr;
                in_dwe  <= drp_dwe;
                in_data <= drp_di;
                if (drp_dwe) begin
                    wr_den_n <= wr_den_n + 1;
                    wr_addr_log[wr_den_n] = int'(drp_daddr);
                    wr_data_log[wr_den_n] = int'(drp_di);
                    if (drp_daddr >= 7'h40) cfg_reg[drp_daddr[5:0]] <= drp_di;
                    /* (a) 写 DEN 只能由 S_IDLE 分支发出 => 那一拍状态必是 S_CFG_WAIT */
                    if (dut.st != ST_CFG) bad_wr_state <= bad_wr_state + 1;
                    /* (b) 离上一次读 DEN 至少 3 拍：绝不插进 DRDY 握手中间 */
                    if ((rd_den_n != 0) && (($time - t_last_rd) < 60)) begin
                        bad_wr_close <= bad_wr_close + 1;
                    end
                end else begin
                    rd_den_n <= rd_den_n + 1;
                    samp_gen <= samp_gen + 16'd1;
                    if (rd_den_n == 0) t_prev_rd <= $time;
                    else if (($time - t_last_rd) != (NCLK * 20)) bad_rd_gap <= bad_rd_gap + 1;
                    t_last_rd <= $time;
                end
            end
        end
    end

    /* done 脉冲计数 + 宽度检查 */
    logic done_q;
    always @(posedge clk) begin
        done_q <= cfg_done;
        if (cfg_done) done_n <= done_n + 1;
        if (cfg_done && done_q) bad_done_width <= bad_done_width + 1;
    end

    /* ------------------------------ 计分 ------------------------------ */
    int pass_cnt = 0;
    int fail_cnt = 0;
    int case_err = 0;

    task automatic chk(input string nm, input int got, input int exp);
        if (got == exp) $display("  ok   %-46s = %0d", nm, got);
        else begin
            $display("  FAIL %-46s = %0d (want %0d)", nm, got, exp);
            case_err++;
        end
    endtask

    task automatic case_done(input string nm);
        if (case_err == 0) begin
            pass_cnt++;
            $display("[PASS] %s", nm);
        end else begin
            fail_cnt++;
            $display("[FAIL] %s (%0d checks failed)", nm, case_err);
        end
    endtask

    /* ------------------------------ MMIO 读写 ------------------------------ */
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
        idx_i = i;
        @(negedge clk);
        d = rdata;
    endtask

    /* =========================================================================
     * T1：写-读自洽 + 只写影子不产生 DRP 动作
     * ====================================================================== */
    task automatic t1_shadow;
        logic [31:0] rv;
        int w0;
        case_err = 0;
        $display("---- T1: CFG_ADDR/CFG_DATA shadow readback ----");

        mmio_wr(6'd23, 32'h0000_0041);
        mmio_wr(6'd24, 32'h0000_21A0);
        repeat (4) @(posedge clk);
        mmio_rd(6'd23, rv);
        chk("T1 idx23 CFG_ADDR readback", int'(rv & 32'h7F), 65);
        mmio_rd(6'd24, rv);
        chk("T1 idx24 CFG_DATA readback", int'(rv & 32'hFFFF), 8608);

        w0 = wr_den_n;
        repeat (NCLK * 3) @(posedge clk);
        chk("T1 no DRP write without GO", wr_den_n - w0, 0);

        mmio_wr(6'd23, 32'hFFFF_FFC1);
        mmio_wr(6'd24, 32'h1234_ABCD);
        repeat (2) @(posedge clk);
        mmio_rd(6'd23, rv);
        chk("T1 CFG_ADDR is 7 bits", int'(rv & 32'h7F), 65);
        mmio_rd(6'd24, rv);
        chk("T1 CFG_DATA is 16 bits", int'(rv & 32'hFFFF), 43981);

        case_done("T1 shadow readback (write-read self-consistency)");
    endtask

    /* =========================================================================
     * T2：GO --> busy/done 时序；写只在空闲拍
     * ====================================================================== */
    task automatic t2_go_timing;
        logic [31:0] rv;
        int n0, cyc, b0, c;
        case_err = 0;
        $display("---- T2: GO handshake (busy/done timing, idle-slot only) ----");

        b0 = busy_rise_n;
        mmio_wr(6'd23, 32'h41);
        mmio_wr(6'd24, 32'h21A0);
        n0 = done_n;
        mmio_wr(6'd25, 32'h1);           // GO
        repeat (2) @(posedge clk);
        if (!cfg_busy && (done_n == n0)) busy_rise_n = busy_rise_n + 1;

        c = 0;
        while ((done_n == n0) && (c < 12)) begin
            @(posedge clk);
            c++;
        end
        cyc = c;
        chk("T2 cfg_done within 12 clk", (done_n - n0), 1);
        if (cyc >= 12) begin
            $display("  FAIL %-46s (timeout)", "T2 got cfg_done");
            case_err++;
        end else $display("  ok   %-46s = %0d", "T2 done latency (clk)", cyc);

        repeat (4) @(posedge clk);
        chk("T2 cfg_busy low after done", int'(cfg_busy), 0);
        mmio_rd(6'd25, rv);
        chk("T2 idx25.bit1 = done (sticky)", int'((rv >> 1) & 1), 1);
        chk("T2 idx25.bit2 = busy", int'((rv >> 2) & 1), 0);
        chk("T2 idx25.bit0 reads 0", int'(rv & 1), 0);

        chk("T2 DRP write count == 1", wr_den_n, 1);
        chk("T2 DRP write addr = 0x41", wr_addr_log[0], 65);
        chk("T2 DRP write data = 0x21A0", wr_data_log[0], 8608);

        chk("T2 write only issued from S_IDLE", bad_wr_state, 0);
        chk("T2 write not inside a DRDY handshake", bad_wr_close, 0);
        chk("T2 cfg_done is one cycle", bad_done_width, 0);
        chk("T2 busy rose after GO", busy_rise_n - b0, 0);

        case_done("T2 GO handshake + idle-slot arbitration");
    endtask

    /* =========================================================================
     * T3：两次连续写，地址/数据在 GO 那刻成对锁存
     * ====================================================================== */
    task automatic t3_two_writes;
        int n0, cyc, w0, c;
        case_err = 0;
        $display("---- T3: two consecutive writes (latched at GO) ----");

        w0 = wr_den_n;
        mmio_wr(6'd23, 32'h48);
        mmio_wr(6'd24, 32'h0C04);
        n0 = done_n;
        mmio_wr(6'd25, 32'h1);
        c = 0;
        while ((done_n == n0) && (c < 12)) begin @(posedge clk); c++; end

        mmio_wr(6'd23, 32'h41);
        mmio_wr(6'd24, 32'h21A0);
        n0 = done_n;
        mmio_wr(6'd25, 32'h1);
        c = 0;
        while ((done_n == n0) && (c < 12)) begin @(posedge clk); c++; end
        cyc = c;
        chk("T3 2nd write completed", (done_n - n0), 1);

        chk("T3 two DRP writes", wr_den_n - w0, 2);
        chk("T3 1st addr",  wr_addr_log[w0],     72);
        chk("T3 1st data",  wr_data_log[w0],     3076);
        chk("T3 2nd addr",  wr_addr_log[w0 + 1], 65);
        chk("T3 2nd data",  wr_data_log[w0 + 1], 8608);

        case_done("T3 two writes carry their own addr/data pair");
    endtask

    /* =========================================================================
     * T4：写完之后的读回自证（固件 CH 1/2 的那条路）
     * ====================================================================== */
    task automatic t4_readback;
        logic [31:0] rv;
        int n0, c;
        case_err = 0;
        $display("---- T4: read back 0x41 through idx41 (firmware proof path) ----");

        mmio_wr(6'd39, 32'h0000_0041);      // ch1_en=0, ch0=0x41
        repeat (NCLK * 4) @(posedge clk);
        mmio_rd(6'd41, rv);
        chk("T4 idx41 reads cfg 0x41 = 0x21A0", int'(rv & 32'hFFFF), 8608);

        mmio_wr(6'd23, 32'h41);
        mmio_wr(6'd24, 32'h31A0);
        n0 = done_n;
        mmio_wr(6'd25, 32'h1);
        c = 0;
        while ((done_n == n0) && (c < 12)) begin @(posedge clk); c++; end
        repeat (NCLK * 4) @(posedge clk);
        mmio_rd(6'd41, rv);
        chk("T4 idx41 follows 0x41 = 0x31A0", int'(rv & 32'hFFFF), 12704);

        mmio_wr(6'd39, 32'h0000_0048);
        repeat (NCLK * 4) @(posedge clk);
        mmio_rd(6'd41, rv);
        chk("T4 idx41 reads cfg 0x48 = 0x0C04", int'(rv & 32'hFFFF), 3076);

        mmio_wr(6'd39, 32'h0000_001B);      // 回到 AD11
        repeat (NCLK * 2) @(posedge clk);

        case_done("T4 config readback via idx39 -> idx41");
    endtask

    /* =========================================================================
     * T5：整场"写没打断读"的总结（放在最后）
     * ====================================================================== */
    task automatic t5_no_disturb;
        case_err = 0;
        $display("---- T5: the write channel never stole a read slot ----");
        chk("T5 read-to-read interval == 312 clk", bad_rd_gap, 0);
        repeat (8) @(posedge clk);
        chk("T5 ADC_CNT == read DEN count", int'(adc_cnt), rd_den_n);
        chk("T5 at least 4 writes happened", (wr_den_n >= 4) ? 1 : 0, 1);
        chk("T5 every write from S_IDLE", bad_wr_state, 0);
        case_done("T5 write channel does not disturb the read FSM");
    endtask

    /* =========================================================================
     * 主流程
     * ====================================================================== */
    initial begin
        if ((CLK_HZ / POLL_HZ) != NCLK) begin
            $display("[FAIL] bad PERIOD %0d", CLK_HZ / POLL_HZ);
            $fatal(1, "bad PERIOD");
        end
        $display("== tb_xadc_cfg: fclk=%0d Hz, PERIOD=%0d clk ==", CLK_HZ, CLK_HZ / POLL_HZ);

        /* 真板上电时的 XADC INIT 值：0x41=0x31A0（单通道 AD11）、0x48=0x0100、0x40=0x001B */
        cfg_reg[6'h01] = CFG41_SEQ3;
        cfg_reg[6'h08] = 16'h0100;
        cfg_reg[6'h00] = 16'h001B;

        rst = 1'b1;
        repeat (8) @(posedge clk);
        @(negedge clk);
        rst = 1'b0;
        repeat (8) @(posedge clk);

        mmio_wr(6'd38, 32'h1);        // ADC_CTL: en=1
        mmio_wr(6'd48, 32'd1);        // RATE=1
        mmio_wr(6'd49, 32'd1024);     // NS=1024
        mmio_wr(6'd50, 32'h1);        // GCTL.RUN

        t1_shadow();
        t2_go_timing();
        t3_two_writes();
        t4_readback();
        t5_no_disturb();

        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) $fatal(1, "tb_xadc_cfg FAILED");
        $finish;
    end

    initial begin
        #40_000_000;
        $display("[FAIL] timeout at %0t", $time);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $fatal(1, "timeout");
    end

endmodule
