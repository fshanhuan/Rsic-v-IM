`timescale 1ns / 1ps

/* =============================================================================
 * tb_trig_gate.sv — v1 触发闸门自检台（TRIG_CTL.en/fired → FIFO 写闸门）
 * -----------------------------------------------------------------------------
 * 被测的是**板级真实链路**（与 board_top_ps_rec.sv 的接法逐根一致）：
 *
 *     rec_mmio（idx43 TH / idx44 CTL / idx45 ST / idx46 CNT）
 *        │ trig_th / trig_mode / trig_en / trig_clear
 *        ▼
 *     trigger_unit（sample_valid = 采样器的转换节拍打一拍，sample = adc_last）
 *        │ fired / above / trig_cnt
 *        ├──> rec_mmio（idx45/46 读**真实**状态；idx50 ARM 也吃 fired）
 *        └──> xadc_sampler（TRIG_GATE=1：wr_en = run && (!trig_en || trig_fired)）
 *
 * 为什么用"脚本化 DRP 从机"而不是真 XADC：本台要的是**确定的样本序列**
 * （1000 → 1500 → 2500），好断言"跨阈之前一个样本都不进 FIFO"。真 XADC 的
 * 片内温度通道给不出这种台阶，行为级从机则完全可控，且与 tb_acq_engine 同路数。
 *
 * 采样节拍用 CLK_HZ/POLL_HZ = 16000/1000 = **16 拍**（板级是 312 拍）；
 * 只改"多久轮询一次"，DRP 四步状态机与写闸门逻辑一字不动 ⇒ 时序比例不变。
 *
 * 用例（每例一行 [PASS]/[FAIL]，末尾汇总，有 FAIL 用 $fatal 非零退出）：
 *   T1 en=0：写闸门 == RUN —— RUN=1 每转换写 1 个、RUN=0 一个不写（ADC_CNT 照涨）；
 *   T2 en=1 / mode=rise / LVL=2048：喂 1000,1500,2500… —— 跨 2048 之前 FIFO
 *      零写入（ADC_CNT 仍逐次 +1），跨过之后开始写，且首个入队样本 >= 2048；
 *   T3 TRIG_ST.fired 粘滞、above 随电平（高→1，低→0）；
 *   T4 TRIG_CTL.clear：fired=0、TRIG_CNT=0，再跨一次阈计数回到 1（不是 2）；
 *   T5 mode=fall 对称：全高电平时零写入，跌到 2048 以下开始写，首个样本 < 2048。
 *
 * 跑法（工程根目录）：
 *   iverilog -g2012 -o sim/build/tb_trig_gate.vvp ^
 *       sim/tb_trig_gate.sv board/rec_mmio.sv board/xadc_sampler.sv board/trigger_unit.sv
 *   vvp sim/build/tb_trig_gate.vvp
 *
 * ★ TRIG_CTL 的位：bit0 en / bit1 clear / bit3:2 mode。
 *   本 TB 写 0x3 = en=1 + clear=1（**不能只写 0x2**：rec_mmio 里 en 也跟着
 *   wdata[0] 走，只写 clear 会顺手把 en 清掉 —— 与 ADC_CTL 的 H3 是同一类坑）。
 * ============================================================================= */
module tb_trig_gate;

    localparam int CLK_HZ  = 16_000;
    localparam int POLL_HZ = 1_000;      // PERIOD = 16 拍
    localparam int SEQN    = 64;

    logic clk = 1'b0;
    logic rst = 1'b1;
    always #10 clk = ~clk;               // 20 ns 周期

    /* ------------------------------ MMIO 写口 ------------------------------ */
    logic        we    = 1'b0;
    logic [5:0]  idx_i = 6'd0;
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

    /* ------------------------- 触发三根线（板级同名） ------------------------ */
    logic [15:0] trig_th;
    logic [ 1:0] trig_mode;
    logic        trig_en, trig_clear;
    logic        trig_fired, trig_above;
    logic [31:0] trig_cnt;

    logic        adc_sample_stb;         // 采样器：每次转换结果一拍
    logic        adc_stb_q;
    logic        adc_run_q;

    /* ------------------------------ XADC DRP ------------------------------- */
    logic [6:0]  drp_daddr;
    logic        drp_den, drp_dwe;
    logic [15:0] drp_di, drp_do;
    logic        drp_drdy;

    /* ============================ 被测：rec_mmio ============================ */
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

        .trig_th (trig_th), .trig_mode (trig_mode),
        .trig_en (trig_en), .trig_clear (trig_clear),
        .trig_fired (trig_fired), .trig_above (trig_above), .trig_cnt (trig_cnt),

        .meas_min (16'd0), .meas_max (16'd0), .meas_mean (16'd0), .meas_cnt (32'd0),

        .sweep_start (), .sweep_abort (), .sweep_play (),
        .sweep_ptr (), .sweep_settle (), .sweep_avg (),
        .sweep_busy (1'b0), .sweep_done (1'b0), .sweep_ndone (9'd0),
        .sweep_cur_code (8'd0), .sweep_rd_avg (16'd0), .sweep_rd_ok (1'b0),
        .dac_byte_eff (8'hFF),
        .rv_rdata (32'h0)
    );

    /* ========================= 被测：xadc_sampler ========================= */
    xadc_sampler #(
        .CLK_HZ    (CLK_HZ),
        .POLL_HZ   (POLL_HZ),
        .FIFO_AW   (10),
        .ACQ_EN    (1'b1),       // 板级也是这么传的
        .TRIG_GATE (1'b1)        // ★ 触发闸门：wr_en = run && (!trig_en || fired)
    ) u_adc (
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
        .trig_en    (trig_en),
        .trig_fired (trig_fired),
        .frame_stb (adc_frame_stb),
        .frame_cnt (adc_frame_cnt),
        .frame_pos (adc_frame_pos)
    );

    /* ====================== 被测：trigger_unit（+ 板级清触发） ======================
     * ★ 下面这一小段是 board_top_ps_rec.sv「3b. v1 触发闸门」的**逐行照抄**：
     *   sample_valid 打一拍（此时 adc_last 已是本次转换结果）；
     *   enable = trig_en & RUN（STOP 期间不判触发）；
     *   clear = TRIG_CTL.clear | GCTL.RESET | RUN 下降沿。
     * 台子与板级唯一允许的差别是时钟参数与 DRP 模型，接法必须一模一样，
     * 否则"TB 过了、板级没过"就是接线问题而不是逻辑问题。
     * ========================================================================= */
    wire trig_run_fall = adc_run_q & ~adc_run;
    wire trig_clr      = trig_clear | adc_acq_reset | trig_run_fall;

    always_ff @(posedge clk) begin
        if (rst) begin
            adc_stb_q <= 1'b0;
            adc_run_q <= 1'b0;
        end else begin
            adc_stb_q <= adc_sample_stb;
            adc_run_q <= adc_run;
        end
    end

    trigger_unit #(.HOLDOFF(64)) u_trig (
        .clk          (clk),
        .rst          (rst),
        .sample       (adc_last),
        .sample_valid (adc_stb_q),
        .threshold    (trig_th),
        .mode         (trig_mode),
        .enable       (trig_en & adc_run),
        .clear        (trig_clr),
        .trig         (),
        .fired        (trig_fired),
        .trig_cnt     (trig_cnt),
        .last_sample  (),
        .above        (trig_above)
    );

    /* ============================ 脚本化 DRP 从机 ============================
     * seq_run=0 时恒给 0（低于任何测试阈值，不会误触发）；=1 时按 seq_mem 的顺序
     * 每次 den 取一个样本。drdy 比 den 晚 2 拍（采样器在 WAIT 态等它）。
     * ====================================================================== */
    logic [15:0] seq_mem [0:SEQN-1];
    logic        seq_run = 1'b0;
    int          seq_idx = 0;
    int          issued  = 0;

    logic [2:0]  drp_dly;
    logic [15:0] drp_do_r;
    logic        drp_drdy_r;

    always @(posedge clk) begin
        if (rst) begin
            drp_dly    <= 3'd0;
            drp_drdy_r <= 1'b0;
            drp_do_r   <= 16'd0;
            seq_idx    <= 0;
            issued     <= 0;
        end else begin
            drp_dly    <= {drp_dly[1:0], drp_den};
            drp_drdy_r <= drp_dly[1];
            if (drp_den) begin
                drp_do_r <= (seq_run && (seq_idx < SEQN)) ? seq_mem[seq_idx] : 16'd0;
                if (seq_run) begin
                    issued <= issued + 1;
                    if (seq_idx < (SEQN - 1)) seq_idx <= seq_idx + 1;
                end
            end
        end
    end

    assign drp_do   = drp_do_r;
    assign drp_drdy = drp_drdy_r;

    /* ------------------------- 观测：转换次数 / 写入次数 ------------------------- */
    int cap_cnt = 0;          // sample_stb 脉冲数 = 完成的转换次数
    always @(posedge clk) if (adc_sample_stb) cap_cnt <= cap_cnt + 1;

    /* ------------------------------ 计分 ------------------------------ */
    int pass_cnt = 0;
    int fail_cnt = 0;
    int case_err = 0;

    task automatic chk(input string nm, input int got, input int exp);
        if (got == exp) $display("  ok   %-52s = %0d", nm, got);
        else begin
            $display("  FAIL %-52s = %0d  (expect %0d)", nm, got, exp);
            case_err++;
        end
    endtask

    task automatic chk_ge(input string nm, input int got, input int lo);
        if (got >= lo) $display("  ok   %-52s = %0d  (>= %0d)", nm, got, lo);
        else begin
            $display("  FAIL %-52s = %0d  (expect >= %0d)", nm, got, lo);
            case_err++;
        end
    endtask

    task automatic chk_lt(input string nm, input int got, input int hi);
        if (got < hi) $display("  ok   %-52s = %0d  (< %0d)", nm, got, hi);
        else begin
            $display("  FAIL %-52s = %0d  (expect < %0d)", nm, got, hi);
            case_err++;
        end
    endtask

    task automatic case_done(input string nm);
        if (case_err == 0) begin
            pass_cnt++;
            $display("[PASS] %s", nm);
        end else begin
            fail_cnt++;
            $display("[FAIL] %s  (%0d checks failed)", nm, case_err);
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
        idx_i = i;               // rdata 是组合的，靠 idx 选
        @(negedge clk);
        d = rdata;
    endtask

    task automatic rd_trig_st(output int st);
        logic [31:0] rv;
        mmio_rd(6'd45, rv);
        st = rv;
    endtask

    task automatic rd32(input [5:0] i, output int v);
        logic [31:0] rv;
        mmio_rd(i, rv);
        v = rv;
    endtask

    /* 等 n 个转换节拍（在 negedge 采样，level / adc_cnt 已含这 n 次的结果） */
    task automatic wait_caps(input int n);
        int t;
        t = cap_cnt + n;
        while (cap_cnt < t) @(negedge clk);
    endtask

    task automatic seq_fill(input int base, input int n, input [15:0] v);
        int i;
        for (i = 0; i < n; i++) seq_mem[base + i] = v;
    endtask

    task automatic seq_start();
        seq_idx = 0;
        seq_run = 1'b1;
    endtask

    /* =========================================================================
     * T1：TRIG_CTL.en=0 ⇒ 写闸门 == RUN（回归：与改前逐拍一致）
     * ====================================================================== */
    task automatic t1_gate_equals_run;
        int l0, l1, c0, c1;
        case_err = 0;
        $display("---- T1: en=0 -> write gate == RUN ----");

        seq_run = 1'b0;                 // 样本恒 0
        mmio_wr(6'd50, 32'h2);          // STOP
        mmio_wr(6'd50, 32'h4);          // RESET：清 FIFO / ADC_CNT / 触发
        mmio_wr(6'd48, 32'd1);          // RATE_DIV=1
        mmio_wr(6'd43, 16'd2048);       // TH=2048
        mmio_wr(6'd44, 32'h0);          // en=0, mode=rise
        mmio_wr(6'd38, 32'h1);          // ADC en=1（绝不写 0x2，见 H3）
        mmio_wr(6'd50, 32'h1);          // RUN=1

        wait_caps(2);
        l0 = adc_level; c0 = adc_cnt;
        wait_caps(32);
        l1 = adc_level; c1 = adc_cnt;
        chk("T1 en=0 RUN=1: 32 conversions -> 32 writes", l1 - l0, 32);
        chk("T1 en=0 RUN=1: ADC_CNT +32",                c1 - c0, 32);

        mmio_wr(6'd50, 32'h2);          // STOP
        wait_caps(2);
        l0 = adc_level; c0 = adc_cnt;
        wait_caps(32);
        l1 = adc_level; c1 = adc_cnt;
        chk("T1 en=0 RUN=0: 32 conversions -> 0 writes", l1 - l0, 0);
        chk("T1 en=0 RUN=0: ADC_CNT still +32",          c1 - c0, 32);

        mmio_wr(6'd50, 32'h1);          // RUN=1 恢复
        wait_caps(2);
        l0 = adc_level;
        wait_caps(16);
        l1 = adc_level;
        chk("T1 en=0 RUN resumed: 16 conversions -> 16 writes", l1 - l0, 16);

        case_done("T1 en=0: write gate == RUN");
    endtask

    /* =========================================================================
     * T2：en=1 / mode=rise / LVL=2048 —— 跨阈前零写入，跨过后开始写
     * ====================================================================== */
    task automatic t2_rise_gate;
        int l0, l1, c0, c1, st, v;
        case_err = 0;
        $display("---- T2: en=1 mode=rise LVL=2048, seq 1000/1500/2500 ----");

        seq_run = 1'b0;
        mmio_wr(6'd50, 32'h2);          // STOP
        mmio_wr(6'd50, 32'h4);          // RESET（同时清触发）
        mmio_wr(6'd48, 32'd1);          // RATE=1
        mmio_wr(6'd43, 16'd2048);       // TH=2048
        mmio_wr(6'd44, 32'h1);          // en=1, mode=0(rise), clear=0

        // 0..7=1000, 8..15=1500, 16..23=2500, 24..31=3000, 32..47=1000, 48..63=2500
        seq_fill(0,  8, 16'd1000);
        seq_fill(8,  8, 16'd1500);
        seq_fill(16, 8, 16'd2500);
        seq_fill(24, 8, 16'd3000);
        seq_fill(32, 16, 16'd1000);
        seq_fill(48, 16, 16'd2500);
        seq_start();

        mmio_wr(6'd50, 32'h1);          // RUN=1

        // 前 8 个转换仍在 1500 及以下（跨阈前）
        wait_caps(1);
        l0 = adc_level; c0 = adc_cnt;
        wait_caps(8);
        l1 = adc_level; c1 = adc_cnt;
        chk("T2 before threshold: FIFO writes", l1 - l0, 0);
        chk("T2 before threshold: ADC_CNT +8",  c1 - c0, 8);
        rd_trig_st(st);
        chk("T2 before threshold: TRIG_ST.fired", st & 1, 0);

        // 再走 12 个转换 ⇒ 已越过 2048
        wait_caps(12);
        l1 = adc_level;
        chk_ge("T2 after threshold: FIFO writes > 0", l1, 1);
        rd_trig_st(st);
        chk("T2 after threshold: TRIG_ST.fired", st & 1, 1);
        chk("T2 after threshold: TRIG_ST.above", (st >> 1) & 1, 1);
        rd32(6'd46, v);
        chk("T2 after threshold: TRIG_CNT", v, 1);

        // 第一个真的进 FIFO 的样本（队头 = 首次写入值）必须 >= 2048
        rd32(6'd35, v);
        chk_ge("T2 first FIFO sample >= 2048", v & 32'hFFFF, 2048);

        case_done("T2 en=1 rise: no write before 2048, writes after");
    endtask

    /* =========================================================================
     * T3：TRIG_ST.fired 粘滞 / above 随电平（承接 T2 的状态）
     * ====================================================================== */
    task automatic t3_state_bits;
        int st;
        case_err = 0;
        $display("---- T3: TRIG_ST.fired sticky, above follows level ----");

        rd_trig_st(st);
        chk("T3 high level: fired", st & 1, 1);
        chk("T3 high level: above", (st >> 1) & 1, 1);

        // 走到 seq 32..47 = 1000 段（低电平）
        wait_caps(16);
        rd_trig_st(st);
        chk("T3 low level: fired still sticky", st & 1, 1);
        chk("T3 low level: above=0", (st >> 1) & 1, 0);

        // 低段里 above 必须真的跟着样本走：再等几个样本仍是 0
        wait_caps(4);
        rd_trig_st(st);
        chk("T3 low level (later): above=0", (st >> 1) & 1, 0);

        case_done("T3 TRIG_ST.fired/above are real");
    endtask

    /* =========================================================================
     * T4：TRIG_CTL.clear —— fired/CNT 归零，再跨阈计数回到 1
     * ====================================================================== */
    task automatic t4_clear_retrigger;
        int st, v, guard;
        case_err = 0;
        $display("---- T4: TRIG_CTL.clear -> fired=0, CNT=0, retrigger CNT=1 ----");

        seq_run = 1'b0;
        mmio_wr(6'd50, 32'h2);          // STOP
        mmio_wr(6'd50, 32'h4);          // RESET
        mmio_wr(6'd48, 32'd1);
        mmio_wr(6'd43, 16'd2048);
        mmio_wr(6'd44, 32'h1);          // en=1 rise

        // 0..3=1000, 4..15=2500(第一次上升沿), 16..23=1000, 24..63=2500(第二次)
        seq_fill(0,  4, 16'd1000);
        seq_fill(4,  12, 16'd2500);
        seq_fill(16, 8, 16'd1000);
        seq_fill(24, 40, 16'd2500);
        seq_start();

        mmio_wr(6'd50, 32'h1);          // RUN=1

        guard = 0;
        while ((trig_cnt == 0) && (guard < 600)) begin
            @(negedge clk);
            guard++;
        end
        rd32(6'd46, v);
        chk("T4 after 1st crossing: TRIG_CNT", v, 1);
        rd_trig_st(st);
        chk("T4 after 1st crossing: fired", st & 1, 1);

        // clear：0x3 = en=1 + clear=1（单拍）
        mmio_wr(6'd44, 32'h3);
        mmio_wr(6'd44, 32'h1);          // clear 回落，en 保持
        rd32(6'd46, v);
        chk("T4 after clear: TRIG_CNT", v, 0);
        rd_trig_st(st);
        chk("T4 after clear: fired", st & 1, 0);

        // 第二次上升沿（seq 24 起全是 2500）
        guard = 0;
        while ((trig_cnt == 0) && (guard < 1200)) begin
            @(negedge clk);
            guard++;
        end
        rd32(6'd46, v);
        chk("T4 after 2nd crossing: TRIG_CNT (not 2)", v, 1);
        rd_trig_st(st);
        chk("T4 after 2nd crossing: fired", st & 1, 1);

        case_done("T4 clear -> fired/CNT=0, retrigger CNT=1");
    endtask

    /* =========================================================================
     * T5：mode=fall 对称（全高电平不写，跌破 2048 开始写）
     * ====================================================================== */
    task automatic t5_fall_gate;
        int l0, l1, st, v;
        case_err = 0;
        $display("---- T5: en=1 mode=fall LVL=2048, seq 2500 -> 1000 ----");

        seq_run = 1'b0;
        mmio_wr(6'd50, 32'h2);          // STOP
        mmio_wr(6'd50, 32'h4);          // RESET
        mmio_wr(6'd48, 32'd1);
        mmio_wr(6'd43, 16'd2048);
        mmio_wr(6'd44, 32'h4);          // 先只改 mode=fall（en=0，不可能触发）

        // ★ 先把 prev 压到阈值以下：trigger_unit 的 prev 是**连续**的，跨测试例不
        //   复位（只有 rst 才清）。若上一例结束时 prev=2500，一改成 fall 模式，
        //   下一个 0 样本就是一次合法下降沿 —— 那是真实边沿语义，不是漏触发。
        //   这里 en=0 喂 4 个 0 样本（prev=0、above=0），再使能。
        wait_caps(4);

        // 0..7=2500（全高）, 8..63=1000（跌破 2048）
        seq_fill(0,  8, 16'd2500);
        seq_fill(8, 56, 16'd1000);
        seq_start();

        mmio_wr(6'd44, 32'h5);          // en=1, mode=1(fall), clear=0
        mmio_wr(6'd50, 32'h1);          // RUN=1

        wait_caps(1);
        l0 = adc_level;
        wait_caps(5);                   // 仍在 2500 段
        l1 = adc_level;
        chk("T5 before falling edge: FIFO writes", l1 - l0, 0);
        rd_trig_st(st);
        chk("T5 before falling edge: fired", st & 1, 0);
        chk("T5 before falling edge: above", (st >> 1) & 1, 1);

        wait_caps(10);                  // 已跌到 1000 段
        l1 = adc_level;
        chk_ge("T5 after falling edge: FIFO writes > 0", l1, 1);
        rd_trig_st(st);
        chk("T5 after falling edge: fired", st & 1, 1);
        chk("T5 after falling edge: above", (st >> 1) & 1, 0);

        rd32(6'd35, v);
        chk_lt("T5 first FIFO sample < 2048", v & 32'hFFFF, 2048);

        case_done("T5 en=1 fall: no write above 2048, writes after");
    endtask

    /* =========================================================================
     * T6：RUN=0 期间不判触发（STOP 收回触发态）—— 停机期间的边沿不算数
     *     ADC 转换在 STOP 之后照常跑；若不闸住，停机期间的一个边沿就会把 fired
     *     置起来，下一次 RUN 一开闸门就直接写，看起来像"没触发就采了"。
     * ====================================================================== */
    task automatic t6_stop_rearms;
        int l0, l1, st, v;
        case_err = 0;
        $display("---- T6: no trigger while RUN=0 (STOP re-arms) ----");

        seq_run = 1'b0;
        mmio_wr(6'd50, 32'h2);          // STOP（RUN=0）
        mmio_wr(6'd50, 32'h4);          // RESET
        mmio_wr(6'd48, 32'd1);
        mmio_wr(6'd43, 16'd2048);
        mmio_wr(6'd44, 32'h1);          // en=1 rise（RUN 仍为 0）

        // 0..3=1000, 4..31=2500（停机期间跨阈）, 32..39=1000, 40..63=2500
        seq_fill(0,  4, 16'd1000);
        seq_fill(4, 28, 16'd2500);
        seq_fill(32, 8, 16'd1000);
        seq_fill(40, 24, 16'd2500);
        seq_start();

        // RUN=0：序列已经跨过 2048
        wait_caps(20);
        rd_trig_st(st);
        chk("T6 crossing while RUN=0: fired", st & 1, 0);
        rd32(6'd46, v);
        chk("T6 crossing while RUN=0: TRIG_CNT", v, 0);
        chk("T6 crossing while RUN=0: FIFO writes", adc_level, 0);

        // 开 RUN：不能有"停机期间那次边沿"留下的迟到触发
        mmio_wr(6'd50, 32'h1);
        wait_caps(6);
        rd_trig_st(st);
        chk("T6 no stale trigger after RUN=1: fired", st & 1, 0);
        l0 = adc_level;
        chk("T6 no stale trigger after RUN=1: FIFO writes", l0, 0);

        // 真正的新边沿（seq 40 起 2500）才触发
        wait_caps(20);
        rd_trig_st(st);
        chk("T6 new edge after RUN=1: fired", st & 1, 1);
        l1 = adc_level;
        chk_ge("T6 new edge after RUN=1: FIFO writes > 0", l1, 1);

        case_done("T6 no trigger while RUN=0 (stop re-arms)");
    endtask

    /* ================================ 主流程 ================================ */
    initial begin
        $display("================================================================");
        $display(" tb_trig_gate : TRIG_CTL.en/fired -> FIFO write gate (board wiring)");
        $display(" clk %0d ns, PERIOD = %0d cycles (CLK_HZ/POLL_HZ = %0d/%0d)",
                 20, CLK_HZ / POLL_HZ, CLK_HZ, POLL_HZ);
        $display("================================================================");

        repeat (8) @(negedge clk);
        rst = 1'b0;
        repeat (4) @(negedge clk);

        t1_gate_equals_run();
        t2_rise_gate();
        t3_state_bits();
        t4_clear_retrigger();
        t5_fall_gate();
        t6_stop_rearms();

        $display("");
        $display("==================================================================");
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $display("==================================================================");
        if (fail_cnt != 0) $fatal(1, "tb_trig_gate: %0d case(s) FAILED", fail_cnt);
        $finish;
    end

    /* 看门狗：任何一步卡死都不能让回归"挂着不返回" */
    initial begin
        #2_000_000;
        $display("== RESULT: TIMEOUT ==");
        $fatal(1, "tb_trig_gate: timeout (2 ms sim time)");
    end

endmodule
