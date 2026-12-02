`timescale 1ns / 1ps

/* =============================================================================
 * tb_awg.sv — v2 RTL-A/B 自检台（AWG/DDS + DAC 复用 + 块门控）
 * -----------------------------------------------------------------------------
 * 被测的是**板级真实切片**，不是单个模块：
 *
 *     rec_mmio ──idx22/51──┬─> awg_dds ──code/valid──┐
 *             ──idx34──────┼─────────────────────────┤ mux（H4 优先级）
 *             ──idx38.bit3┘                         ▼
 *                                                dac0832 ──> dac_d（13 脚见 dac_pins.xdc）
 *
 *     rec_mmio ──idx47..50 + blk──> xadc_sampler（ACQ_EN=1 / TRIG_GATE=1 / BLK_EN=1）
 *                                    └─> FIFO / level / ovf / frame_stb
 *     awg 的 sample_tick 直接接采样器的 `sample_stb`（= 板级接法），
 *     所以"一个样本 = 312 拍、一个相位步 = 一个样本"在仿真里与上板一致。
 *
 * 用例（每个打印一行 [PASS]/[FAIL]）：
 *   T1a..T1d 四种形状：div=1、tuning=2^32/8（**正好 8 个样本/周期**）
 *            —— 查"周期 = 8"且码值序列与期望表**逐值一致**（相位起点未知，
 *            所以允许循环移位；16 个码覆盖两个周期，能同时抓周期与序列）
 *   T2        amp=255/offset=128：一个完整相位周期（tuning=2^32/256）必须同时
 *            摸到 ~0 和 ~255（正弦/三角/锯齿/方波的满量程可达性）
 *   T3        amp=0：输出恒 = offset（平直线）
 *   T4        方波 duty=64 / 192：8 码/周期 ⇒ 高电平 2/8 与 6/8 = 25% / 75%
 *   T5        mux 优先级（H4）：en=0 且 tuning=0 ⇒ idx34 直通；
 *            en=1 ⇒ idx34 写无效、DAC 跟 DDS；en=0 但 tuning!=0 ⇒ DDS 仍接管
 *   T6        块门控 blk=1：**正好 frame_ns 个样本进 FIFO**、ovf=0、
 *            收满后转换照跑（ADC_CNT 仍涨）但不再写；GCTL.RESET 重新武装一块
 *   T7        blk=0：老行为（连续写，不按块停）
 *   T8        H3 地雷：写 0x2 仍然真的把 adc_en 关掉（v1 规则原样保留，
 *            固件必须写 0x3）；块门控的正确写法 0xB 必须保持 en=1
 *
 * 跑法（仓库根目录）：
 *   iverilog -g2012 -o sim/build/tb_awg.vvp sim/tb_awg.sv \
 *       board/rec_mmio.sv board/xadc_sampler.sv board/awg_dds.sv board/dac0832.sv
 *   vvp sim/build/tb_awg.vvp
 *
 * ★★ R5-lite（2026-12-02）：`awg_dds` 的输出改成**三级流水**（WNS 门禁逼的，
 *    见 board/awg_dds.sv 文件头）⇒ `code`/`valid` 相对 `sample_tick` 从 1 拍
 *    变成 3 拍。**本台子一个判据都没改**，原因写清楚（免得后人以为漏了）：
 *      · 所有抓码都走 `cap_codes()`：它等 `awg_valid` 才记一个码，**与延迟无关**
 *        （每个 tick 恰好一个 valid，序列逐值不变）；
 *      · `chk_shape8()` 本来就允许循环移位（相位起点未知），晚 2 拍只改起点；
 *      · T5 的 `dac_d === awg_code` 比的是**稳态**：dac0832 在 `awg_valid` 那一拍
 *        锁存 `code`，两者仍然同拍产生 ⇒ 锁存关系不变（只多等了两拍才落定）。
 *    改流水段数时**不需要**动本文件；只有"tick 之后第 N 拍读"的台子
 *    （`sim/tb_ets_phase.sv` 的 PIPE_LAT）才需要跟着改。
 * ============================================================================= */
module tb_awg;

    localparam int CLK_HZ  = 36_111_000;   // PS FCLK_CLK0 实测值
    localparam int POLL_HZ = 115_740;      // CLK_HZ/312
    localparam int NCLK    = 312;          // 每 312 拍一次转换（SPEC H1）

    /* 2^32/8 = 每个样本走 45° ⇒ 8 个样本/周期 */
    localparam logic [31:0] TUN_8PER   = 32'h2000_0000;
    /* 2^32/256 = 每个样本走 1 个相位格 ⇒ 256 个样本/周期（扫完 raw 全表） */
    localparam logic [31:0] TUN_256PER = 32'h0100_0000;

    logic clk = 1'b0;
    logic rst = 1'b1;
    always #10 clk = ~clk;                 // 20 ns 周期；只关心"每 312 拍一个样本"

    /* ------------------------------ MMIO 写口 ------------------------------ */
    logic        we    = 1'b0;
    logic [6:0]  idx_i = 7'd0;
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
    logic        adc_run, adc_acq_reset, adc_blk;
    logic [8:0]  adc_rate_div;
    logic [10:0] adc_frame_ns;
    logic        adc_frame_stb;
    logic [15:0] adc_frame_cnt;
    logic [10:0] adc_frame_pos;
    logic        trig_en, trig_clear, trig_fired, trig_above;
    logic [ 1:0] trig_mode_dummy;
    logic [15:0] trig_th;
    logic [31:0] trig_cnt;

    /* ----------------------- rec_mmio ↔ awg_dds ↔ dac ----------------------- */
    logic [ 1:0] awg_shape;
    logic        awg_en;
    logic [ 3:0] awg_div;
    logic [ 7:0] awg_amp, awg_offset, awg_duty;
    logic [31:0] dds_tuning;
    logic [ 7:0] awg_code;
    logic        awg_valid;
    logic        dac_sw_wr;
    logic [ 7:0] dac_sw_data;
    logic        dac_src_awg;
    logic [ 7:0] dac_mux_data;
    logic        dac_mux_wr;
    logic [ 7:0] dac_d;
    logic        dac_cs_n, dac_wr1_n, dac_wr2_n, dac_xfer_n, dac_ile;

    /* ------------------------------ XADC DRP ------------------------------- */
    logic [6:0]  drp_daddr;
    logic        drp_den, drp_dwe;
    logic [15:0] drp_di, drp_do;
    logic        drp_drdy;
    logic        adc_sample_stb;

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
        .dac_wr (dac_sw_wr), .dac_data (dac_sw_data),

        /* v2 新寄存器面 */
        .awg_shape (awg_shape), .awg_en (awg_en), .awg_div (awg_div),
        .awg_amp (awg_amp), .awg_offset (awg_offset), .awg_duty (awg_duty),
        .dds_tuning (dds_tuning),
        .adc_blk (adc_blk),

        .adc_en (adc_en), .adc_clr_ovf (adc_clr_ovf), .adc_rd_en (adc_rd_en),
        .adc_ch0 (adc_ch0), .adc_ch1 (adc_ch1), .adc_ch1_en (adc_ch1_en),
        .adc_rd_data (adc_rd_data), .adc_last (adc_last),
        .adc_level (adc_level), .adc_full (adc_full), .adc_ovf (adc_ovf),
        .adc_cnt (adc_cnt),

        .adc_run (adc_run), .adc_rate_div (adc_rate_div),
        .adc_frame_ns (adc_frame_ns), .adc_acq_reset (adc_acq_reset),
        .adc_frame_stb (adc_frame_stb),
        .adc_frame_cnt (adc_frame_cnt), .adc_frame_pos (adc_frame_pos),

        .trig_th (trig_th), .trig_mode (trig_mode_dummy), .trig_en (trig_en),
        .trig_clear (trig_clear),
        .trig_fired (trig_fired), .trig_above (trig_above), .trig_cnt (trig_cnt),
        .meas_min (16'd0), .meas_max (16'd0), .meas_mean (16'd0), .meas_cnt (32'd0),

        .sweep_start (), .sweep_abort (), .sweep_play (),
        .sweep_ptr (), .sweep_settle (), .sweep_avg (),
        .sweep_busy (1'b0), .sweep_done (1'b0), .sweep_ndone (9'd0),
        .sweep_cur_code (8'd0), .sweep_rd_avg (16'd0), .sweep_rd_ok (1'b0),
        .dac_byte_eff (dac_d),
        .rv_rdata (32'h0)               // ★ 与板级一致：**引脚上锁存的字节**回 idx58（core_e1 改）
    );

    /* ---------------------- 被测：awg_dds + mux + dac0832 ---------------------- */
    awg_dds u_awg (
        .clk (clk), .rst (rst),
        .en (awg_en), .shape (awg_shape), .div (awg_div),
        .amp (awg_amp), .offset (awg_offset), .duty (awg_duty),
        .tuning (dds_tuning),
        .phase_off (32'd0),   // W5A: ETS phase offset, 0 = baseline
        .sample_tick (adc_sample_stb),      // ★ 板级接法：DDS 踩在采样节拍上
        .code (awg_code), .valid (awg_valid)
    );

    assign dac_src_awg  = awg_en | (dds_tuning != 32'd0);
    assign dac_mux_data = dac_src_awg ? awg_code  : dac_sw_data;
    assign dac_mux_wr   = dac_src_awg ? awg_valid : dac_sw_wr;

    dac0832 u_dac (
        .clk (clk), .rst (rst),
        .data (dac_mux_data), .wr (dac_mux_wr),
        .dac_d (dac_d),
        .dac_cs_n (dac_cs_n), .dac_wr1_n (dac_wr1_n),
        .dac_wr2_n (dac_wr2_n), .dac_xfer_n (dac_xfer_n), .dac_ile (dac_ile)
    );

    /* ---------------------- 被测：xadc_sampler（块门控） ---------------------- */
    xadc_sampler #(
        .CLK_HZ    (CLK_HZ),
        .POLL_HZ   (POLL_HZ),
        .FIFO_AW   (10),
        .ACQ_EN    (1'b1),
        .TRIG_GATE (1'b1),
        .BLK_EN    (1'b1)          // ★ 板级也是这么传的
    ) dut (
        .clk (clk), .rst (rst),
        .en  (adc_en), .ch0 (adc_ch0), .ch1 (adc_ch1), .ch1_en (adc_ch1_en),
        .daddr (drp_daddr), .den (drp_den), .dwe (drp_dwe), .di (drp_di),
        .do_ (drp_do), .drdy (drp_drdy),
        .rd_en (adc_rd_en), .clr_ovf (adc_clr_ovf),
        .rd_data (adc_rd_data), .level (adc_level),
        .full (adc_full), .overflow (adc_ovf), .sample_cnt (adc_cnt),
        .last_data (adc_last), .sample_stb (adc_sample_stb),

        .run       (adc_run),
        .rate_div  (adc_rate_div),
        .frame_ns  (adc_frame_ns),
        .acq_reset (adc_acq_reset),
        .trig_en   (trig_en),          // 复位后 = 0 ⇒ 写闸门等效于只有 RUN
        .trig_fired(1'b0),
        .blk       (adc_blk),
        .frame_stb (adc_frame_stb),
        .frame_cnt (adc_frame_cnt),
        .frame_pos (adc_frame_pos)
    );

    /* -------------------------------------------------------------------------
     * 行为级 DRP 从机：den 后 3 拍拉 drdy，do 给一个递增码（与 tb_acq_engine 同款）。
     * 本台子只关心"有没有转换"，样本内容与 AWG 无关。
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
            if (drp_den)    conv_n <= conv_n + 16'd1;
            if (drp_dly[1]) drp_do <= conv_n;
        end
    end

    /* ------------------------------ 计分 ------------------------------ */
    int pass_cnt = 0;
    int fail_cnt = 0;
    int case_err = 0;

    task automatic chk(input string nm, input int got, input int exp);
        if (got == exp) $display("  ok   %-52s = %0d", nm, got);
        else begin
            $display("  FAIL %-52s = %0d（期望 %0d）", nm, got, exp);
            case_err++;
        end
    endtask

    task automatic chk_in(input string nm, input int got, input int lo, input int hi);
        if ((got >= lo) && (got <= hi))
            $display("  ok   %-52s = %0d  [%0d..%0d]", nm, got, lo, hi);
        else begin
            $display("  FAIL %-52s = %0d  （期望 %0d..%0d）", nm, got, lo, hi);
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
        case_err = 0;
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

    /* AWG_CFG 写字：位域照表 B（shape[1:0] en[2] div[7:4] amp[15:8]
     * offset[23:16] duty[31:24]），一位都不搬 */
    task automatic awg_cfg(input int sh, input int en, input int dv,
                           input int am, input int of, input int dt);
        mmio_wr(6'd22, (dt[7:0] << 24) | (of[7:0] << 16) | (am[7:0] << 8) |
                        (dv[3:0] << 4) | (en << 2) | sh[1:0]);
    endtask

    /* ------------------- 捕获 DDS 码值（在 negedge 采样，避免与 NBA 抢跑） ------------------- */
    int cap [0:255];

    task automatic cap_codes(input int n);
        int i;
        i = 0;
        while (i < n) begin
            @(negedge clk);
            if (awg_valid) begin
                cap[i] = awg_code;
                i = i + 1;
            end
        end
    endtask

    /* 期望的 8 码/周期序列（amp=128 ⇒ 单位增益，code == raw） */
    int exp_sine [0:7];
    int exp_tri  [0:7];
    int exp_sqr  [0:7];
    int exp_saw  [0:7];

    /* ---------------- T9 用：DADDR 监视（每次 drp_den 记一次通道地址） ---------------- */
    logic [6:0] dq [0:7];

    task automatic cap_daddr(input int n);
        int i2;
        i2 = 0;
        while (i2 < n) begin
            @(negedge clk);
            if (drp_den) begin
                dq[i2] = drp_daddr;
                i2 = i2 + 1;
            end
        end
    endtask

    /* 抓 16 个码（= 2 个周期），允许循环移位（相位起点未知），
     * 逐值比对 16 个码 + 顺带确认"周期确实是 8"。 */
    task automatic chk_shape8(input string nm, input int which);
        int i, r, ok, found, e0;
        found = 0;
        for (r = 0; r < 8; r = r + 1) begin
            ok = 1;
            for (i = 0; i < 16; i = i + 1) begin
                case (which)
                    0:       e0 = exp_sine[(r + i) % 8];
                    1:       e0 = exp_tri [(r + i) % 8];
                    2:       e0 = exp_sqr [(r + i) % 8];
                    default: e0 = exp_saw [(r + i) % 8];
                endcase
                if (cap[i] != e0) ok = 0;
            end
            if (ok) found = 1;
        end
        $write("      cap[0..15] =");
        for (i = 0; i < 16; i = i + 1) $write(" %0d", cap[i]);
        $write("\n");
        if (found) begin
            $display("  ok   %-52s (16 码 = 2×8 个码，与期望序列循环同构)", nm);
        end else begin
            $display("  FAIL %-52s（序列与期望不符，见上面的 cap[]）", nm);
            case_err++;
        end
        /* 周期检查单独报：cap[i] 必须 == cap[i+8] */
        ok = 1;
        for (i = 0; i < 8; i = i + 1) if (cap[i] != cap[i + 8]) ok = 0;
        if (ok) $display("  ok   %-52s = 8 个样本/周期", nm);
        else begin
            $display("  FAIL %-52s 周期不是 8 个样本", nm);
            case_err++;
        end
    endtask

    /* 等一次块完成（frame_stb 是单拍） */
    task automatic wait_frame();
        @(posedge adc_frame_stb);
    endtask

    /* =========================================================================
     * 主流程
     * ====================================================================== */
    int         i, k, lo, hi, n255, n0, dv, want;
    logic [31:0] rv;

    initial begin
        /* 期望序列：p = 0,32,64,96,128,160,192,224（tuning = 2^32/8） */
        exp_sine[0] = 128; exp_sine[1] = 218; exp_sine[2] = 255; exp_sine[3] = 216;
        exp_sine[4] = 128; exp_sine[5] =  38; exp_sine[6] =   1; exp_sine[7] =  40;
        exp_tri[0]  =   0; exp_tri[1]  =  64; exp_tri[2]  = 128; exp_tri[3]  = 192;
        /* ★ core_e1：三角波改成 510-2p（对称、p=0 与 p=255 都是 0），峰 = 254 */
        exp_tri[4]  = 254; exp_tri[5]  = 190; exp_tri[6]  = 126; exp_tri[7]  =  62;
        exp_sqr[0]  = 255; exp_sqr[1]  = 255; exp_sqr[2]  = 255; exp_sqr[3]  = 255;
        exp_sqr[4]  =   0; exp_sqr[5]  =   0; exp_sqr[6]  =   0; exp_sqr[7]  =   0;
        exp_saw[0]  =   0; exp_saw[1]  =  32; exp_saw[2]  =  64; exp_saw[3]  =  96;
        exp_saw[4]  = 128; exp_saw[5]  = 160; exp_saw[6]  = 192; exp_saw[7]  = 224;

        if ((CLK_HZ / POLL_HZ) != NCLK) begin
            $display("[FAIL] 参数错误：CLK_HZ/POLL_HZ = %0d，应为 312", CLK_HZ / POLL_HZ);
            $fatal(1, "bad PERIOD");
        end
        $display("== tb_awg: fclk=%0d Hz, PERIOD=%0d clk, fs=%0d Hz ==",
                 CLK_HZ, CLK_HZ / POLL_HZ, CLK_HZ / NCLK);

        rst = 1'b1;
        repeat (8) @(posedge clk);
        @(negedge clk);
        rst = 1'b0;
        repeat (8) @(posedge clk);

        /* -------------------- 公共前置：先停写 FIFO（避免测试期间堆满），
         * 但**不停转换**（adc_en 保持 1，DDS 的 sample_tick 照常来） ---------- */
        mmio_wr(6'd50, 32'h2);          // GCTL.STOP（run=0，转换不停）
        mmio_wr(6'd51, 32'd0);          // REC_DDS=0：先交还软件 DAC
        mmio_wr(6'd48, 32'd1);          // RATE_DIV=1
        mmio_wr(6'd49, 32'd64);         // FRAME_NS=64（块门控用例要用）

        /* =====================================================================
         * T1：四种形状 @ div=1、tuning=2^32/8（8 样本/周期）
         *     amp=128（单位增益）、offset=128（居中）⇒ code == raw，最便于比对
         * ================================================================== */
        $display("---- T1: 4 shapes, 8 samples/period (div=1, tuning=2^32/8) ----");
        for (i = 0; i < 4; i = i + 1) begin
            case_err = 0;
            mmio_wr(6'd51, 32'd0);              // 先交还软件 DAC（H4 的规矩）
            awg_cfg(i, 1, 1, 128, 128, 128);    // shape=i, en=1, div=1, amp=128, off=128, duty=128
            mmio_wr(6'd51, TUN_8PER);           // ★ 细调：2^32/8 ⇒ 正好 8 个样本/周期
            cap_codes(16);
            case (i)
                0: chk_shape8("T1a sine 8 samples/period", 0);
                1: chk_shape8("T1b triangle 8 samples/period", 1);
                2: chk_shape8("T1c square 8 samples/period", 2);
                default: chk_shape8("T1d saw 8 samples/period", 3);
            endcase
            case (i)
                0: case_done("T1a sine");
                1: case_done("T1b triangle");
                2: case_done("T1c square");
                default: case_done("T1d saw");
            endcase
        end

        /* =====================================================================
         * T2：amp=255 / offset=128，一个完整相位周期（tuning=2^32/256）
         *     四种形状都要能摸到 0 与 255（满量程可达，不要求线性）
         * ================================================================== */
        case_err = 0;
        $display("---- T2: amp=255 / offset=128 reaches ~0 and ~255 ----");
        for (i = 0; i < 4; i = i + 1) begin
            awg_cfg(i, 1, 1, 255, 128, 128);
            mmio_wr(6'd51, TUN_256PER);
            cap_codes(256);
            lo = 255; hi = 0; n0 = 0; n255 = 0;
            for (k = 0; k < 256; k = k + 1) begin
                if (cap[k] < lo) lo = cap[k];
                if (cap[k] > hi) hi = cap[k];
                if (cap[k] == 0)   n0   = n0 + 1;
                if (cap[k] == 255) n255 = n255 + 1;
            end
            $display("      shape=%0d : min=%0d max=%0d  count(0)=%0d count(255)=%0d",
                     i, lo, hi, n0, n255);
            if (lo > 2)    begin $display("  FAIL 形状 %0d 的 min=%0d，没摸到 0", i, lo); case_err++; end
            if (hi < 253)  begin $display("  FAIL 形状 %0d 的 max=%0d，没摸到 255", i, hi); case_err++; end
            if (n0 < 1)    begin $display("  FAIL 形状 %0d 没有出现过 0", i); case_err++; end
            if (n255 < 1)  begin $display("  FAIL 形状 %0d 没有出现过 255", i); case_err++; end
        end
        case_done("T2 full-scale reach (amp=255, offset=128)");

        /* =====================================================================
         * T3：amp=0 ⇒ 输出恒 = offset（平直线）
         * ================================================================== */
        case_err = 0;
        $display("---- T3: amp=0 gives a flat line at offset ----");
        for (i = 0; i < 2; i = i + 1) begin
            awg_cfg(i * 3, 1, 1, 0, 77, 128);   // shape=0 和 3，amp=0，offset=77
            mmio_wr(6'd51, TUN_8PER);
            cap_codes(32);
            for (k = 0; k < 32; k = k + 1) begin
                if (cap[k] != 77) begin
                    $display("  FAIL amp=0 shape=%0d cap[%0d]=%0d（期望 77）", i * 3, k, cap[k]);
                    case_err++;
                    k = 32;      // iverilog 不支持 break，这样跳出
                end
            end
        end
        if (case_err == 0) $display("  ok   32 个码全 = offset(77)，两种形状");
        case_done("T3 amp=0 flat line");

        /* =====================================================================
         * T4：方波占空比 25% / 75%
         *     8 码/周期 ⇒ duty=64 时高电平 2/8，duty=192 时 6/8
         * ================================================================== */
        case_err = 0;
        $display("---- T4: square duty 25%% vs 75%% ----");
        for (i = 0; i < 2; i = i + 1) begin
            dv   = (i == 0) ? 64 : 192;
            want = (i == 0) ? 2  : 6;
            awg_cfg(2, 1, 1, 128, 128, dv);
            mmio_wr(6'd51, TUN_8PER);
            cap_codes(16);                       // 2 个周期
            n255 = 0;
            for (k = 0; k < 16; k = k + 1) if (cap[k] == 255) n255 = n255 + 1;
            $display("      duty=%0d/256 : high codes = %0d / 16  ⇒ %0d%%",
                     dv, n255, (n255 * 100) / 16);
            chk("T4 square high codes per 2 periods", n255, want * 2);
            /* 顺带确认"一个周期正好 8 码"：前 8 与后 8 的高电平数必须一样 */
            n0 = 0;
            for (k = 0; k < 8; k = k + 1) if (cap[k] == 255) n0 = n0 + 1;
            chk("T4 square high codes per 1 period", n0, want);
        end
        case_done("T4 square duty 25%/75%");

        /* =====================================================================
         * T5：mux 优先级（H4）
         *   (a) en=0 且 tuning=0 ⇒ idx34 直通（v1 的 `DAC n` 行为）
         *   (b) en=1 ⇒ idx34 写无效，DAC 跟 DDS
         *   (c) en=0 但 tuning!=0 ⇒ DDS 仍接管（H4 原文）
         * ================================================================== */
        case_err = 0;
        $display("---- T5: DAC source mux (H4 precedence) ----");
        mmio_wr(6'd51, 32'd0);
        awg_cfg(3, 0, 1, 128, 128, 128);        // en=0 ⇒ 软件 DAC 拥有
        repeat (4) @(posedge clk);
        chk("T5 src=sw when en=0 & tuning=0", dac_src_awg, 0);

        mmio_wr(6'd34, 32'h5A);
        repeat (5) @(posedge clk);
        @(negedge clk);
        chk("T5 idx34=0x5A reaches dac_d", dac_d, 8'h5A);
        /* 保持一段时间（跨多个采样节拍）不许被 DDS 抢走 */
        repeat (4 * NCLK) @(posedge clk);
        @(negedge clk);
        chk("T5 dac_d holds 0x5A across sample ticks", dac_d, 8'h5A);
        mmio_rd(6'd58, rv);
        chk("T5 idx58 pair= high byte = real DAC byte", rv[15:8], 8'h5A);

        mmio_wr(6'd34, 32'hA5);
        repeat (5) @(posedge clk);
        @(negedge clk);
        chk("T5 idx34=0xA5 updates dac_d", dac_d, 8'hA5);

        /* (b) en=1 ⇒ 硬件 DDS 拥有 */
        awg_cfg(3, 1, 1, 128, 128, 128);        // saw, en=1
        mmio_wr(6'd51, TUN_8PER);
        cap_codes(4);                           // 让 DDS 跑起来
        chk("T5 src=awg when en=1", dac_src_awg, 1);
        mmio_wr(6'd34, 32'h11);                 // H4：这一笔必须无效
        cap_codes(4);
        repeat (2) @(posedge clk);              // ★ dac0832 比 awg_valid 晚一拍锁存，等它落定
        @(negedge clk);
        chk("T5 idx34 ignored while DDS owns", (dac_d == 8'h11) ? 1 : 0, 0);
        chk("T5 dac_d follows awg_code", (dac_d === awg_code) ? 1 : 0, 1);

        /* (c) en=0 但 tuning!=0 ⇒ DDS 仍接管（H4） */
        awg_cfg(3, 0, 1, 128, 128, 128);
        mmio_wr(6'd51, TUN_8PER);
        repeat (4) @(posedge clk);
        @(negedge clk);
        chk("T5 src=awg when tuning!=0 (H4)", dac_src_awg, 1);
        cap_codes(4);
        repeat (2) @(posedge clk);              // 同上：等 dac0832 锁存
        @(negedge clk);
        chk("T5 dac_d follows awg_code (H4)", (dac_d === awg_code) ? 1 : 0, 1);

        /* 收尾：交还软件 DAC，后面的块门控用例不看 DAC */
        mmio_wr(6'd51, 32'd0);
        awg_cfg(3, 0, 1, 128, 128, 128);
        case_done("T5 DAC source mux / H4");

        /* =====================================================================
         * T9：CH 路由（core_e1 的"方案 A 回退"守门）
         *   真板 core_d1 的病根是顶层把 .ch0/.ch1 硬钉 0x00 ⇒ 只读片内温度、
         *   idx39 形同虚设。这条断言让"又硬接 0x00"这种回退当场变红：
         *     · 写 idx39 = 0x0000_161B（ch1_en=0, ch1=0x16, ch0=0x1B）⇒ DADDR 恒 0x1B
         *     · 写 idx39 = 0x0000_961B（ch1_en=1）              ⇒ DADDR 在 0x1B/0x16 轮转
         *   顺带再确认 idx39 仍然没有读回（H5）。
         * ================================================================== */
        case_err = 0;
        $display("---- T9: CH routing (idx39 -> DADDR) ----");
        mmio_wr(6'd39, 32'h0000_161B);      // ch1_en=0, ch1=0x16, ch0=0x1B
        cap_daddr(6);                       // 前两拍可能在飞旧通道，检查后 4 拍
        k = 0;
        for (i = 2; i < 6; i = i + 1) if (dq[i] != 7'h1B) k = 1;
        $display("      DADDR(ch1_en=0) = %02h %02h %02h %02h %02h %02h",
                 dq[0], dq[1], dq[2], dq[3], dq[4], dq[5]);
        chk("T9 ch0=0x1B -> all conversions on AD11", (k == 0) ? 1 : 0, 1);

        mmio_wr(6'd39, 32'h0000_961B);      // ch1_en=1 ⇒ AD11/AD6 轮转
        cap_daddr(6);
        k = 0;
        for (i = 2; i < 6; i = i + 1)
            if (dq[i] != (((i % 2) == 0) ? 7'h1B : 7'h16)) k = k + 1;
        if (k != 0) begin                   // 另一种相位（0x16 打头）也合法
            k = 0;
            for (i = 2; i < 6; i = i + 1)
                if (dq[i] != (((i % 2) == 0) ? 7'h16 : 7'h1B)) k = k + 1;
        end
        $display("      DADDR(ch1_en=1) = %02h %02h %02h %02h %02h %02h",
                 dq[0], dq[1], dq[2], dq[3], dq[4], dq[5]);
        chk("T9 ch1_en=1 -> AD11/AD6 alternate", (k == 0) ? 1 : 0, 1);

        mmio_wr(6'd39, 32'h0000_161B);      // 还原成 AD11 only
        mmio_rd(6'd39, rv);
        chk("T9 idx39 still no readback (H5)", rv, 0);
        case_done("T9 CH routing (AD11 wired, idx39 honoured)");

        /* =====================================================================
         * T6：块门控 blk=1 —— 正好 frame_ns 个样本，ovf 保持 0
         * ================================================================== */
        case_err = 0;
        $display("---- T6: block gate blk=1, FRAME_NS=64 ----");
        mmio_wr(6'd48, 32'd1);          // RATE_DIV=1
        mmio_wr(6'd49, 32'd64);         // FRAME_NS=64
        mmio_wr(6'd50, 32'h4);          // GCTL.RESET：清 FIFO/计数
        mmio_wr(6'd38, 32'h1);          // ADC en=1（bit2=0 ⇒ en=1；★绝不写 0x2）
        mmio_wr(6'd50, 32'h1);          // GCTL.RUN
        mmio_wr(6'd38, 32'hB);          // en|clr_ovf|blk —— 固件的正确写法
        repeat (4) @(posedge clk);
        @(negedge clk);
        chk("T6 blk latched", adc_blk, 1);
        chk("T6 adc_en still 1 after 0xB", adc_en, 1);
        mmio_rd(6'd38, rv);
        chk("T6 idx38 read bit3 = blk", rv[3], 1);

        wait_frame();
        @(negedge clk);
        chk("T6 FIFO level == frame_ns", adc_level, 64);
        chk("T6 ovf == 0", adc_ovf, 1'b0);
        chk("T6 frame_cnt == 1", adc_frame_cnt, 1);
        chk("T6 frame_pos == 0", adc_frame_pos, 0);

        /* 收满之后：转换照跑（ADC_CNT 还在涨），但**一个都不再写** */
        lo = adc_cnt;
        repeat (8 * NCLK) @(posedge clk);
        @(negedge clk);
        chk_in("T6 ADC_CNT keeps counting after block done", adc_cnt - lo, 7, 9);
        chk("T6 FIFO level stays frame_ns", adc_level, 64);
        chk("T6 ovf still 0", adc_ovf, 1'b0);
        chk("T6 frame_cnt still 1", adc_frame_cnt, 1);

        /* GCTL.RESET 重新武装：又只填一块 */
        mmio_wr(6'd50, 32'h4);          // GCTL.RESET（blk 仍为 1）
        @(negedge clk);
        chk("T6 RESET empties FIFO", adc_level, 0);
        chk("T6 blk survives GCTL.RESET", adc_blk, 1);
        wait_frame();
        @(negedge clk);
        chk("T6 2nd block == frame_ns", adc_level, 64);
        chk("T6 ovf == 0 after 2nd block", adc_ovf, 1'b0);
        case_done("T6 block gate (blk=1)");

        /* =====================================================================
         * T7：blk=0 ⇒ 老行为（连续写，不按块停）
         * ================================================================== */
        case_err = 0;
        $display("---- T7: blk=0 keeps v1 behaviour (continuous writes) ----");
        mmio_wr(6'd38, 32'h1);          // en=1, blk=0
        mmio_wr(6'd50, 32'h4);          // GCTL.RESET
        mmio_wr(6'd50, 32'h1);          // RUN
        repeat (4) @(posedge clk);
        @(negedge clk);
        chk("T7 blk cleared", adc_blk, 0);
        /* 等到 level 明显超过一个 frame_ns（64）—— 块门控若还生效就停住不动 */
        wait (adc_level >= 11'd130);
        @(negedge clk);
        chk("T7 level grows past frame_ns", (adc_level >= 11'd130) ? 1 : 0, 1);
        chk("T7 frame_cnt > 1", (adc_frame_cnt >= 16'd2) ? 1 : 0, 1);
        chk("T7 ovf == 0 while draining-free", adc_ovf, 1'b0);
        mmio_wr(6'd50, 32'h2);          // STOP
        case_done("T7 blk=0 old behaviour");

        /* =====================================================================
         * T10：块门控的 **off-by-one / 死锁** 回归（core_e1 修的那条）
         *   场景（固件的真实写法）：先 RUN，FIFO 已经进了 100 个样本，**之后**才置 blk。
         *   老实现：块只能再写 1024-100 个就 full ⇒ frame_pos 到不了头 ⇒
         *           frame_stb/blk_stop 永不置位、ovf 置 1、块永不结束（frame_ns=1024 必现）。
         *   新实现：blk 上升沿把 FIFO 清空、frame_pos 归零 ⇒ 正好 1024 个样本、ovf=0。
         * ================================================================== */
        case_err = 0;
        $display("---- T10: blk armed AFTER data is already in the FIFO ----");
        mmio_wr(6'd38, 32'h1);          // en=1, blk=0 ⇒ 连续写
        mmio_wr(6'd48, 32'd1);          // RATE_DIV=1
        mmio_wr(6'd49, 32'd1024);       // FRAME_NS = FIFO 深度（死锁场景）
        mmio_wr(6'd50, 32'h4);          // RESET
        mmio_wr(6'd50, 32'h1);          // RUN
        wait (adc_level >= 11'd100);    // 先灌 100 个，制造"FIFO 非空"
        @(negedge clk);
        chk("T10 FIFO non-empty before blocking", (adc_level >= 11'd100) ? 1 : 0, 1);

        mmio_wr(6'd38, 32'hB);          // 现在才置 blk（= "先 RUN 后 0xB" 的顺序）
        repeat (4) @(posedge clk);
        @(negedge clk);
        chk("T10 blk rising edge clears FIFO", adc_level, 0);
        chk("T10 frame_pos restarts at 0", adc_frame_pos, 0);

        wait_frame();                   // 收满一块 = frame_ns = 1024
        @(negedge clk);
        chk("T10 block == frame_ns (1024)", adc_level, 1024);
        chk("T10 ovf == 0 (no deadlock, no overflow)", adc_ovf, 1'b0);
        chk("T10 frame_cnt == 1", adc_frame_cnt, 1);
        chk("T10 frame_pos == 0 at block end", adc_frame_pos, 0);
        mmio_wr(6'd50, 32'h2);          // STOP
        case_done("T10 blk-after-RUN deadlock regression");

        /* =====================================================================
         * T8：H3 地雷（v1 规则原样保留）+ 块门控的正确写法
         * ================================================================== */
        case_err = 0;
        $display("---- T8: H3 (0x2 kills adc_en) + block-gate write 0xB ----");
        mmio_wr(6'd38, 32'h3);          // en|clr_ovf
        repeat (2) @(posedge clk);
        chk("T8 0x3 keeps adc_en=1", adc_en, 1);
        mmio_wr(6'd38, 32'h2);          // ★ H3：bit2=0 且 bit0=0 ⇒ en 被写成 0
        repeat (2) @(posedge clk);
        chk("T8 0x2 kills adc_en (H3, unchanged from v1)", adc_en, 0);
        mmio_wr(6'd38, 32'h3);
        repeat (2) @(posedge clk);
        chk("T8 0x3 restores adc_en", adc_en, 1);
        mmio_wr(6'd38, 32'hA);          // clr_ovf|blk（不带 en）⇒ H3 连带效应
        repeat (2) @(posedge clk);
        chk("T8 0xA also kills adc_en (H3 side effect)", adc_en, 0);
        chk("T8 0xA still sets blk", adc_blk, 1);
        mmio_wr(6'd38, 32'hB);          // en|clr_ovf|blk —— 正确写法
        repeat (2) @(posedge clk);
        chk("T8 0xB keeps adc_en=1 and blk=1", {adc_en, adc_blk}, 2'b11);
        mmio_wr(6'd50, 32'h2);          // STOP
        case_done("T8 H3 + block-gate write");

        /* ------------------------------ 汇总 ------------------------------ */
        $display("----------------------------------------------------------------");
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) $fatal(1, "tb_awg FAILED");
        $finish;
    end

    /* 总超时保护：正常 ~200 万拍（40 ms 仿真时间），这里给到 200 ms */
    initial begin
        #200_000_000;
        $display("[FAIL] 仿真总超时 at %0t", $time);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $fatal(1, "timeout");
    end

endmodule
