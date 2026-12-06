`timescale 1ns / 1ps

/* =============================================================================
 * tb_bode_eng.sv — J2 扫频器（board/bode_eng.sv）自检台
 * -----------------------------------------------------------------------------
 * 被测的是"arm 一次、后台自己跑完"这条完整链：
 *   改 AWG 频率字 → 等 settle → 排空陈旧样本 → 弹 1024 个样本 → min/max → 存表
 * 以及它的寄存器面语义（busy/done/cfg_err/ndone/cur、分页表口、abort、互斥）。
 *
 * 只例化 bode_eng + 一个**行为级假 ADC/FIFO**（结构照 `xadc_sampler` 的弹出口：
 *   `level` / `rd_data = mem[rp]`（组合窥视队头）/ `rd_en` 单拍 / 内部
 *   `do_rd = rd_en && level != 0`），不跑 CPU、不跑 XADC、不跑整条采集链 ——
 * 失败定位永远是扫频器本身，不会混进 DRIP/采样率/触发的东西。
 *
 * ★ 假 ADC 的数据模型（与 sim/gen_bode_vec.py **逐字一致**，见那边的注释）：
 *      h    = tuning ^ (tuning>>13) ^ (tuning>>23)
 *      vpp  = (h & 0x7FF) + 1                 （1..2048，**恒不为 0**）
 *      mn   = (h >> 11) & 0xFF
 *      code = mn + ((i mod 1024)·vpp) / 1023       ← 12 位码值（0..4095）
 *      第 i 个样本 = code << 4                     ← **左对齐 16 位**，与真实 XADC
 *                                                    的 `do_[15:4]` 逐位同口径
 *   ★ 那个 `<< 4` 是 2026-12-02 上板 `a=` 大 13 倍之后补上的：RTL 现在在
 *     `fifo_data[15:4]` 上取 min/max（量纲 = 12 位码值），TB 若喂"右对齐"的数，
 *     表值就会全错 —— T2 的三条量纲判据专抓这个。
 *   一个周期 1024 个样本、覆盖 [mn, mn+vpp] 的两个端点 ⇒ **无论捕获窗口从哪个
 *   相位开始**（settle/flush 吃掉任意多个样本），1024 个样本的 min/max 都精确
 *   等于 (mn, mn+vpp)。
 *   它把"这一点当时的频率字"直接编码进 vpp ⇒ 读错点 / 用旧频率 / 表错位都会
 *   让**逐点比对**立刻失败。这是测试编码器，不是"真实 DDS→DAC→ADC 链路模型"
 *   （那条链由 sim/tb_awg.sv 与 sim/tb_ets_phase.sv 负责）。
 *
 * 期望值来源：sim/bode_vec.hex（`sim/gen_bode_vec.py` 生成，Python 任意精度整数
 * 复刻 RTL 的定点递推）⇒ tuning 序列可以要求**逐位相等**，vpp 也可以逐点相等。
 *
 * 13 个用例（每条打印 [PASS]/[FAIL]，最后一行 == RESULT: n pass / m fail ==）：
 *   T0  ★ 寄存器面 idx72..78（只碰 rec_mmio）：复位值（72 = 0x0003_E800 = 1 ms、
 *       76 = 128、77 = 0）、写读自洽、**不钳位**（写 N=300 读回 300）、
 *       79 号**不在 rec_mmio 的译码里**（读 0、写丢弃、不串到 72；系统上 79 归 rv_bridge 的 RV_TASK）
 *   T1  复位：busy/done/cfg_err/ndone/cur/tuning/amp/owns 全 0；表读 0；
 *       "DDS 看到的那根线"（awg_tuning_q）也是 0
 *   T2  ★ 主扫频（剖面 A，8 点）：done=1、busy=0、ndone=8、cur=7；
 *       tuning 序列**逐位**等于参考；表每点 == 参考 vpp（且 == max−min）；
 *       CAP 里的弹出总数 == 8×1024；settle 期间**一个样本都不弹**；
 *       settle 拍数 ≈ cfg_settle_us；busy 期间 owns=1、amp=剖面值；
 *       mux+打拍的两端可见（捕获时 awg_tuning_q == 本点频率字；
 *       done 之后 awg_tuning_q 回到 idx51 的值）；
 *       ★ 量纲三连（2026-12-02 上板 `a=` 大 13 倍之后加的）：
 *         ① 喂出去的每个 16 位样本低 4 位 = 0（左对齐）；
 *         ② 表值 == (TB 自己统计的 16 位原值跨度) >> 4；
 *         ③ 表值落在 0..4095（12 位量程）。
 *         ——把 RTL 改回"直接拿 16 位字相减"，②立刻红（那正是上板的 bug）。
 *       ★ 顺带把"忙时 arm 被忽略"钉在同一个用例里（扫频中途再 arm 一次，
 *         序列长度仍是 n、没有重启 —— 它就是原编号里的 T3，没有单独一条，
 *         因为它的证据与 T2 是同一份序列）。
 *   T4  abort 中途停：busy=0、done=0、ndone=当时完成数、已完成的点仍正确、
 *       pop_err/stall_err=0
 *   T5  N=0 / N=300 / ratio=0 / f0=0 ⇒ cfg_err=1、不启动（busy=0、ndone 不动）
 *   T6  合法 arm 清掉 cfg_err 并能跑完（n=1 的单点扫）
 *   T7  ★ 与 frame_grab 的互斥（剖面 B，12 点）：捕获中途写 idx38=0x5 让固件
 *       弹一次 FIFO ⇒ 立刻收工、busy=0、done=0、pop_err=1、ndone=9、已完成点
 *       仍正确、第 9 点**没有被写进表**（表里是 0 —— 假 ADC 的 vpp 恒 ≥ 1，
 *       0 只可能是"从没写过"）
 *   T8  采样看门狗：关掉假 ADC ⇒ CAP 里等不到样本，stall_err=1、busy=0、
 *       done=0（不会无限 busy）
 *   T8b ★ 看门狗必须乘 idx48 RATE_DIV：把 idx64 调到 8、idx48 调到 8、假 ADC
 *       每 128 拍一个样本。旧写法（4×period+64 = 96）会假报警，乘了 R 之后
 *       （4×period×R+64 = 320）必须正常抓完 1024 个样本、done=1、stall_err=0
 *   T9  分页表口：写表地址 → 下一拍起读回该点；换地址 → 读到另一点
 *   T10 空闲时 abort = 清 done（与 idx65.bit2 的 abort/clear 同型），且不动错误位
 *   T11 运行中复位：所有状态/表地址回 0，`cfg_*` 影子不受影响
 *   T12 ★ n=256：① ndone **饱和到 255**（不是回绕成 0 —— 上板 `bauto=2/0/256`
 *       的那个显示 bug）；② 顺带钉住 FLUSH 的**有界**行为（假 ADC 每拍产一个样本
 *       时排空追不上写入 ⇒ 弹满 CAP_NS+64 个就报 stall_err，不把 busy 卡死）。
 *
 * 跑法（工程根目录，PowerShell；`$readmemh` 用相对路径 ⇒ 必须站在根目录）：
 *   $py='<python>'; & $py sim\gen_bode_vec.py        # 先出向量（已生成可跳过）
 *   $iv='D:\eda_tools\iverilog\bin\iverilog.exe'; $vvp='D:\eda_tools\iverilog\bin\vvp.exe'
 *   & $iv -g2012 -o "$env:TEMP\tb_bode_eng.vvp" -s tb_bode_eng sim\tb_bode_eng.sv `
 *        board\bode_eng.sv board\rec_mmio.sv
 *   & $vvp "$env:TEMP\tb_bode_eng.vvp"
 * ============================================================================= */
module tb_bode_eng;

    /* ======================= 参数（与 gen_bode_vec.py 对齐） =======================
     * PROD_PERIOD 是**这个 TB 的假 ADC 每几拍产一个样本**（真实是 312 拍）。
     * 它只决定仿真时长，不改变任何期待值；bode_eng 只看 level/pop。
     * 但要注意它同时喂给 `sample_period`（采样看门狗的分母）：这里给 4，
     * bode_eng 内部钳到 8 ⇒ 看门狗上限 = 4×8+64 = 96 拍，远大于 4 拍一个样本。 */
    localparam int PROD_PERIOD = 4;
    localparam int FIFO_DEPTH  = 1024;

    /* bode_eng 的状态编码（**必须与 board/bode_eng.sv 的 localparam 一致**） */
    localparam logic [2:0] S_IDLE = 3'd0, S_TUNE = 3'd1, S_SETTLE = 3'd2,
                           S_FLUSH = 3'd3, S_CAP = 3'd4, S_STORE = 3'd5,
                           S_DONE = 3'd6;

    /* 向量文件布局（与 gen_bode_vec.py 的 build() 逐字对应） */
    localparam int PROF_PTS = 12;
    localparam int NPROF    = 2;      // 剖面数（gen_bode_vec.py 固定出 2 个）
    localparam int V_MAGIC  = 0, V_CLK = 1, V_PERIOD = 2, V_CPU = 3,
                   V_CAP_NS = 4, V_NPROF = 5, V_PROF0 = 6;
    localparam int VEC_WORDS = V_PROF0 + NPROF * 5 + NPROF * 4 * PROF_PTS;  // = 112

    /* ------------------------------ 时钟/复位 ------------------------------ */
    logic clk = 1'b0;
    logic rst = 1'b1;
    always #10 clk = ~clk;                  // 20 ns/拍：只为好玩，settle 用拍计

    /* ------------------------------ 参考向量 ------------------------------ */
    logic [31:0] vec [0:VEC_WORDS-1];
    int          base_prof;                 // 第一个剖面在 vec 里的起始下标
    int          nprof;
    logic        vec_ok = 1'b0;

    /* 剖面字段（p = 0 / 1） */
    function automatic int pv_n(input int p);
        pv_n = vec[V_PROF0 + p * 5 + 0];
    endfunction
    function automatic int pv_f0(input int p);
        pv_f0 = vec[V_PROF0 + p * 5 + 1];
    endfunction
    function automatic int pv_ratio(input int p);
        pv_ratio = vec[V_PROF0 + p * 5 + 2];
    endfunction
    function automatic int pv_settle(input int p);
        pv_settle = vec[V_PROF0 + p * 5 + 3];
    endfunction
    function automatic int pv_amp(input int p);
        pv_amp = vec[V_PROF0 + p * 5 + 4];
    endfunction

    /* 剖面 p 的第 k 个点：tuning / vpp / min / max */
    function automatic logic [31:0] pv_tuning(input int p, input int k);
        pv_tuning = vec[base_prof + p * 4 * PROF_PTS + k];
    endfunction
    function automatic logic [31:0] pv_vpp(input int p, input int k);
        pv_vpp = vec[base_prof + p * 4 * PROF_PTS + PROF_PTS + k];
    endfunction
    function automatic logic [31:0] pv_min(input int p, input int k);
        pv_min = vec[base_prof + p * 4 * PROF_PTS + 2 * PROF_PTS + k];
    endfunction
    function automatic logic [31:0] pv_max(input int p, input int k);
        pv_max = vec[base_prof + p * 4 * PROF_PTS + 3 * PROF_PTS + k];
    endfunction

    /* ------------------------------ MMIO 从口（rec_mmio 的寄存器面） ------------------------------
     * ★ 本台子**不直接驱动 bode_eng 的 cfg_* 端口**，而是先经 `rec_mmio` 的
     *   idx72..78 译码 —— 这样"寄存器编号 / 位域 / 读回 / 单拍动作"这几件事
     *   与引擎一起被覆盖（J2 的寄存器面是交付的一半，不能只测引擎）。 */
    logic        mmio_we    = 1'b0;
    logic [ 6:0] mmio_idx   = 7'd0;
    logic [31:0] mmio_wdata = 32'd0;
    logic [31:0] mmio_rdata;

    /* rec_mmio 的 BODE 边带 */
    logic        bode_arm, bode_abort;
    logic [31:0] bode_f0, bode_ratio_q16;
    logic [ 8:0] bode_n;
    logic [ 7:0] bode_amp;
    logic [15:0] bode_settle_us;
    logic [ 7:0] bode_tbl_addr;
    logic        bode_tbl_wr;
    logic [15:0] bode_vpp;
    /* 其它用不到的 rec_mmio 输出 */
    logic [ 1:0] awg_shape_u;
    logic        awg_en_u;
    logic [ 3:0] awg_div_u;
    logic [ 7:0] awg_amp_ps, awg_off_u, awg_duty_u;
    logic [31:0] dds_tuning_ps, ets_phase_u;
    logic        adc_en_u, adc_clr_ovf_u, adc_blk_u;
    logic        ps_pop;                    // = rec_mmio 的 adc_rd_en（固件那一路弹出）
    logic [ 6:0] adc_ch0_u, adc_ch1_u;
    logic        adc_ch1_en_u;
    logic        adc_run_u, adc_acq_reset_u;
    logic [ 8:0] adc_rate_div_u;
    logic [10:0] adc_frame_ns_u;
    logic [15:0] adc_period;                // = idx64 的影子（312）→ 看门狗分母
    logic [ 6:0] cfg_addr_u;
    logic [15:0] cfg_data_u;
    logic        cfg_go_u;
    logic [15:0] trig_th_u;
    logic [ 1:0] trig_mode_u;
    logic        trig_en_u, trig_clear_u;
    logic        deep_arm_u, deep_force_u, deep_abort_u, deep_rd_en_u;
    logic [16:0] deep_pre_u, deep_post_u, deep_rd_addr_u;
    logic        sweep_start_u, sweep_abort_u, sweep_play_u;
    logic [ 7:0] sweep_ptr_u;
    logic [15:0] sweep_settle_u;
    logic [ 3:0] sweep_avg_u;
    logic        dac_wr_u;
    logic [ 7:0] dac_data_u;
    logic        h_scl_oe_u, h_sda_oe_u, a_scl_oe_u, a_sda_oe_u;
    logic        col_wr_u, disp_commit_u, text_we_u;
    logic [ 9:0] col_col_u, col_min_u, col_max_u;
    logic [ 5:0] text_addr_u;
    logic [ 4:0] text_data_u;

    /* ------------------------------ DUT 端口 ------------------------------ */
    real         period_v       = 312.0;    // 由向量装载，只给 f_hat 的换算用

    logic [10:0] fifo_level;
    logic [15:0] fifo_data;
    logic        fifo_pop;

    logic [31:0] tuning;
    logic [ 7:0] amp;
    logic        owns;

    logic [15:0] tbl_rdata;

    /* rec_mmio 的 idx78 读的是这根线（板上是 `bode_eng.tbl_rdata` 直连） */
    assign bode_vpp = tbl_rdata;

    logic        busy, done, cfg_err, pop_err, stall_err;
    logic [ 7:0] ndone, cur;

    /* -------------------- tuning/amp 的 2:1 mux + **打一拍** --------------------
     * 与 board/board_top_ps_rec.sv §3e 逐字同构（BODE 优先、mux 输出先过一级
     * 触发器再交给"DDS"）。本台子的假 ADC 用的就是 `awg_tuning_q` —— 也就是
     * 板上 awg_dds 真正看到的那根线，所以"晚一拍"这件事在这里是**真的**在跑。 */
    logic [31:0] awg_tuning_mux, awg_tuning_q;
    logic [ 7:0] awg_amp_mux,    awg_amp_q;

    assign awg_tuning_mux = owns ? tuning : dds_tuning_ps;
    assign awg_amp_mux    = owns ? amp    : awg_amp_ps;

    always_ff @(posedge clk) begin
        if (rst) begin
            awg_tuning_q <= 32'd0;
            awg_amp_q    <= 8'd0;
        end else begin
            awg_tuning_q <= awg_tuning_mux;
            awg_amp_q    <= awg_amp_mux;
        end
    end

    /* ------------------------------ 假 ADC / FIFO ------------------------------
     * 结构照 xadc_sampler：环形 mem + 显式 level + `rd_data = mem[rp]` 组合窥视 +
     * 内部 `do_rd = rd_en && level != 0`。bode_eng 的 fifo_pop 就是那个 rd_en。 */
    logic [15:0] fmem [0:FIFO_DEPTH-1];
    logic [ 9:0] wptr, rptr;   // ★ 10 位：FIFO 深 1024（11 位会越界读到 X）
    int          prod_div = 0;
    /* 假 ADC 的产出周期（拍）。默认 PROD_PERIOD；T8b 会把它乘上 RATE_DIV 来模拟
     * "抽取之后进 FIFO 的样本本来就稀疏" —— 这是看门狗必须乘 RATE_DIV 的那条。 */
    int          prod_period = PROD_PERIOD;
    /* ★ 只在 T12b（n=256 那个长用例）里打开：**排空阶段暂停假 ADC**。
     *   原因：产出 1 拍 1 个时，排空速率（1/拍）追不上写入 ⇒ FIFO 永远排不空，
     *   RTL 会按新加的"有界 FLUSH"报 stall_err（T12a 就是这么测的）。而 T12b 要的
     *   是"跑完 256 点"，所以让它在 FLUSH 期间停产、CAP 期间全速 ⇒ 每点 1024 拍，
     *   整个用例从 ≈52 万拍降到 ≈27 万拍。**这只影响仿真时长，不影响任何判据**。 */
    logic        prod_pause_in_flush = 1'b0;
    int          prod_cnt = 0;
    logic        prod_en  = 1'b1;

    wire pop_now = fifo_pop && (fifo_level != 11'd0);
    wire push_ok = prod_en && (prod_div >= prod_period - 1)
                   && !(prod_pause_in_flush && (u_dut.st == S_FLUSH))
                   && ((fifo_level < FIFO_DEPTH) || pop_now);

    /* 假 ADC 的样本值（**与 gen_bode_vec.py 的 adc_model/样本公式逐字一致**）
     * ★★ 2026-12-02（上板 `a=` 大 13 倍之后）：输出的是 **12 位码左对齐的 16 位字**
     *   （`code << 4`），与真实 XADC 的 `do_[15:4]` 完全一致。参考向量里的
     *   vpp/min/max 是**12 位码值**，所以：
     *     · 这里要 `<< 4`（否则 RTL 取 `[15:4]` 会全取到 0/像噪声）；
     *     · 表里读回来的值必须既等于参考 vpp，又等于"(16 位原值跨度)>>4"——
     *       后一条就是"量纲 = 12 位码值"的机器可判断言（T2 里）。 */
    function automatic logic [15:0] samp_of(input logic [31:0] tun, input int idx);
        logic [31:0] h, vpp, mn, code12;
        begin
            h      = tun ^ (tun >> 13) ^ (tun >> 23);
            vpp    = (h & 32'h7FF) + 32'd1;
            mn     = (h >> 11) & 32'hFF;
            code12 = mn + (((idx & 32'd1023) * vpp) / 32'd1023);
            samp_of = {code12[11:0], 4'b0000};      // ← 12 位码左对齐（低 4 位恒 0）
        end
    endfunction

    assign fifo_data = fmem[rptr];

    always_ff @(posedge clk) begin
        if (rst) begin
            wptr       <= 10'd0;
            rptr       <= 10'd0;
            fifo_level <= 11'd0;
            prod_div   <= 0;
            prod_cnt   <= 0;
        end else begin
            if (prod_en) begin
                /* ★ 用 >= 而不是 ==：prod_period 会在用例之间改（T8b 用 128），
                 * 若此刻 prod_div 已经大于新周期，== 就永远不再命中 ⇒ 假 ADC 静默
                 * 停产（本台子踩过：T10 的单点扫被饿死成 stall_err）。 */
                if (prod_div >= prod_period - 1) prod_div <= 0;
                else                             prod_div <= prod_div + 1;
            end
            if (push_ok) begin
                /* ★ 用 `awg_tuning_q`（mux + 打拍之后）—— 板上 awg_dds 看到的就是它 */
                fmem[wptr] <= samp_of(awg_tuning_q, prod_cnt);
                wptr       <= wptr + 10'd1;
                prod_cnt   <= prod_cnt + 1;
            end
            if (pop_now) rptr <= rptr + 10'd1;
            fifo_level <= fifo_level + (push_ok ? 11'd1 : 11'd0)
                                    - (pop_now ? 11'd1 : 11'd0);
        end
    end

    /* ------------------------- rec_mmio：idx72..78 的寄存器面 -------------------------
     * 端口全按名字接（与 board/board_top_ps_rec.sv §3 的 u_rec 同一套名字），
     * 用不到的外设全部钉 0 —— 本台子只关心 BODE 那一段译码。 */
    rec_mmio u_rec (
        .clk   (clk),
        .rst   (rst),
        .we    (mmio_we),
        .idx   (mmio_idx),
        .wdata (mmio_wdata),
        .rdata (mmio_rdata),

        /* 已裁剪的 I2C / 显示 / 文本层：输入钉 0、输出悬空 */
        .h_scl_oe (h_scl_oe_u), .h_sda_oe (h_sda_oe_u), .h_sda_rd (1'b0),
        .a_scl_oe (a_scl_oe_u), .a_sda_oe (a_sda_oe_u), .a_sda_rd (1'b0),
        .f_h (16'h0000), .addr_h (7'h00),
        .id00_h (8'h00), .idf5_h (8'h00), .idf6_h (8'h00),
        .pd_h (1'b0), .h_busy (1'b0),
        .f_a (16'h0000), .addr_a (7'h00),
        .id00_a (8'h00), .idf5_a (8'h00), .idf6_a (8'h00),
        .pd_a (1'b0), .a_busy (1'b0),
        .health (8'h55),
        .col_wr (col_wr_u), .col_col (col_col_u), .col_min (col_min_u),
        .col_max (col_max_u), .col_wr_bank (1'b0), .disp_commit (disp_commit_u),
        .text_we (text_we_u), .text_addr (text_addr_u), .text_data (text_data_u),
        .dac_wr (dac_wr_u), .dac_data (dac_data_u),

        /* AWG：本台子用 tunning/amp 这一对做 §3e 的 mux 验证 */
        .awg_shape (awg_shape_u), .awg_en (awg_en_u), .awg_div (awg_div_u),
        .awg_amp (awg_amp_ps), .awg_offset (awg_off_u), .awg_duty (awg_duty_u),
        .dds_tuning (dds_tuning_ps),
        .ets_phase (ets_phase_u),

        /* ADC / FIFO：只用得到 adc_rd_en（= 固件那一路弹出 → bode 的 ps_pop）
         * 与 adc_period（idx64 → 看门狗分母），其余钉 0 */
        .adc_en (adc_en_u), .adc_clr_ovf (adc_clr_ovf_u), .adc_rd_en (ps_pop),
        .adc_ch0 (adc_ch0_u), .adc_ch1 (adc_ch1_u), .adc_ch1_en (adc_ch1_en_u),
        .adc_rd_data (16'h0000), .adc_last (16'h0000), .adc_level (11'd0),
        .adc_full (1'b0), .adc_ovf (1'b0), .adc_cnt (32'd0),
        .adc_run (adc_run_u), .adc_rate_div (adc_rate_div_u),
        .adc_frame_ns (adc_frame_ns_u), .adc_acq_reset (adc_acq_reset_u),
        .adc_period (adc_period),
        .adc_blk (adc_blk_u),
        .adc_frame_stb (1'b0), .adc_frame_cnt (16'd0), .adc_frame_pos (11'd0),

        /* 深存储 */
        .deep_arm (deep_arm_u), .deep_force (deep_force_u), .deep_abort (deep_abort_u),
        .deep_pre (deep_pre_u), .deep_post (deep_post_u),
        .deep_rd_addr (deep_rd_addr_u), .deep_rd_en (deep_rd_en_u),
        .deep_rd_data (16'd0), .deep_done (1'b0), .deep_armed (1'b0),
        .deep_cfg_err (1'b0), .deep_trig_ptr (17'd0), .deep_depth (17'd0),

        /* ★ J2：BODE 的 7 个号 */
        .bode_arm       (bode_arm),
        .bode_abort     (bode_abort),
        .bode_f0        (bode_f0),
        .bode_ratio_q16 (bode_ratio_q16),
        .bode_n         (bode_n),
        .bode_amp       (bode_amp),
        .bode_settle_us (bode_settle_us),
        .bode_tbl_addr  (bode_tbl_addr),
        .bode_tbl_wr    (bode_tbl_wr),
        .bode_vpp       (bode_vpp),
        .bode_busy      (busy),
        .bode_done      (done),
        .bode_cfg_err   (cfg_err),
        .bode_pop_err   (pop_err),
        .bode_stall_err (stall_err),
        .bode_ndone     (ndone),
        .bode_cur       (cur),

        /* XADC 配置写通道 / 触发 / 测量 / 扫描器 */
        .cfg_addr (cfg_addr_u), .cfg_data (cfg_data_u), .cfg_go (cfg_go_u),
        .cfg_done (1'b0), .cfg_busy (1'b0),
        .trig_th (trig_th_u), .trig_mode (trig_mode_u), .trig_en (trig_en_u),
        .trig_clear (trig_clear_u), .trig_fired (1'b0), .trig_above (1'b0),
        .trig_cnt (32'd0),
        .meas_min (16'd0), .meas_max (16'd0), .meas_mean (16'd0), .meas_cnt (32'd0),
        .sweep_start (sweep_start_u), .sweep_abort (sweep_abort_u),
        .sweep_play (sweep_play_u), .sweep_ptr (sweep_ptr_u),
        .sweep_settle (sweep_settle_u), .sweep_avg (sweep_avg_u),
        .sweep_busy (1'b0), .sweep_done (1'b0), .sweep_ndone (9'd0),
        .sweep_cur_code (8'd0), .sweep_rd_avg (16'd0), .sweep_rd_ok (1'b0),
        .dac_byte_eff (8'hFF),
        .rv_rdata (32'h0)
    );

    /* ------------------------------ DUT ------------------------------ */
    bode_eng #(
        .CLK_HZ     (36_111_000),   // ★ 必须与 gen_bode_vec.py 的 CLK_HZ 相同
        .CYC_PER_US (1),            // 1 µs = 1 拍（只压仿真时长）
        .CAP_NS     (1024),
        .MAX_PTS    (256)
    ) u_dut (
        .clk            (clk),
        .rst            (rst),
        /* 描述字全部来自 rec_mmio 的 idx72..78 —— 本台子不直接驱动这些线 */
        .cfg_f0         (bode_f0),
        .cfg_ratio_q16  (bode_ratio_q16),
        .cfg_n          (bode_n),
        .cfg_amp        (bode_amp),
        .cfg_settle_us  (bode_settle_us),
        .cfg_arm        (bode_arm),
        .cfg_abort      (bode_abort),
        .sample_period  (adc_period),
        /* ★ 看门狗还要乘 idx48 RATE_DIV（板上就是 rec_mmio 的 adc_rate_div，
         *   复位 1）。本台子也走真寄存器面，不写它就一直是 1。 */
        .sample_rate_div (adc_rate_div_u),
        .fifo_level     (fifo_level),
        .fifo_data      (fifo_data),
        .fifo_pop       (fifo_pop),
        .ps_pop         (ps_pop),
        .tuning         (tuning),
        .amp            (amp),
        .owns           (owns),
        .tbl_addr       (bode_tbl_addr),
        .tbl_wr         (bode_tbl_wr),
        .tbl_rdata      (tbl_rdata),
        .busy           (busy),
        .done           (done),
        .cfg_err        (cfg_err),
        .pop_err        (pop_err),
        .stall_err      (stall_err),
        .ndone          (ndone),
        .cur            (cur)
    );

    /* --------------------------- 监视器（结构性旁证） ---------------------------
     * 这三件事用层次引用直接看被测模块内部，只做**旁证**：
     *   · tuning 每变一次就记一笔 ⇒ 频率序列（逐位比对参考向量）
     *   · CAP 里弹了几次 ⇒ 每点必须正好 1024
     *   · settle 期间是否弹过 ⇒ 必须一次都没有
     * 判据本身仍然是"表里的值 == 参考向量"这些**可观测**结论。 */
    logic [31:0] tseq [0:63];
    int          tcnt = 0;
    logic [31:0] tprev = 32'd0;
    int          cap_pops = 0;
    logic        settle_pop_bad = 1'b0;

    /* ★ 量纲旁证（2026-12-02）：按"TB 真正喂出去的那个 16 位字"再算一遍每点的
     *   raw min/max，写表那一拍快照到 rawspan[]，用来断言
     *       table[k] == (raw16_max - raw16_min) >> 4
     *   以及"喂出去的每个样本低 4 位都是 0"（= XADC 左对齐口径）。
     *   这两条合起来就是"表里的 vpp 是 12 位码值的 vpp"的**机器可判断言**。 */
    logic [15:0] rawmin, rawmax;
    logic [15:0] rawspan [0:255];
    int          lowbits_bad = 0;

    always_ff @(posedge clk) begin
        if (rst) begin
            tcnt    <= 0;
            tprev   <= 32'd0;
            cap_pops <= 0;
            rawmin  <= 16'hFFFF;
            rawmax  <= 16'h0000;
        end else begin
            tprev <= tuning;
            if (tuning != tprev && tcnt < 64) begin
                tseq[tcnt] <= tuning;
                tcnt       <= tcnt + 1;
            end
            if (u_dut.st == S_CAP && fifo_pop) cap_pops <= cap_pops + 1;
            if (u_dut.st == S_SETTLE && fifo_pop) settle_pop_bad <= 1'b1;

            /* 每个点开始时清 raw min/max（与 RTL 同一拍：S_TUNE） */
            if (u_dut.st == S_TUNE) begin
                rawmin <= 16'hFFFF;
                rawmax <= 16'h0000;
            end
            if (u_dut.st == S_CAP && fifo_pop) begin
                if (fifo_data < rawmin) rawmin <= fifo_data;
                if (fifo_data > rawmax) rawmax <= fifo_data;
                if (fifo_data[3:0] != 4'b0000) lowbits_bad <= lowbits_bad + 1;
            end
            /* 写表那一拍：raw min/max 已经是本点的最终值 */
            if (u_dut.st == S_STORE) rawspan[u_dut.k_r] <= rawmax - rawmin;
        end
    end

    /* ------------------------------ 计分 ------------------------------ */
    int pass_cnt = 0;
    int fail_cnt = 0;
    int case_err = 0;

    task automatic chk(input string nm, input int got, input int exp);
        if (got == exp) $display("  ok   %-64s = %0d", nm, got);
        else begin
            $display("  FAIL %-64s = %0d (want %0d)", nm, got, exp);
            case_err++;
        end
    endtask

    task automatic chk32(input string nm, input logic [31:0] got,
                         input logic [31:0] exp);
        if (got === exp) $display("  ok   %-64s = 0x%08h", nm, got);
        else begin
            $display("  FAIL %-64s = 0x%08h (want 0x%08h)", nm, got, exp);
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

    /* ------------------------------ 驱动任务（全部走 MMIO） ------------------------------
     * 一个 MMIO 写 = 恰好一拍 we 选通（negedge 起、跨一个 posedge、下一个 negedge 撤），
     * 与 rv_deep / rv_zip 两个台子的节奏一致；读是纯组合窥视（本设计没有读选通），
     * 所以"设 idx、等 #1、取 rdata"就行。 */
    logic [15:0] cur_settle = 16'd40;    // TB 当前用的 settle（µs），arm/abort 时要拼进去

    task automatic mmio_wr(input int i, input logic [31:0] d);
        @(negedge clk);
        mmio_we    = 1'b1;
        mmio_idx   = i[6:0];
        mmio_wdata = d;
        @(negedge clk);
        mmio_we    = 1'b0;
        /* 再等半个周期：让**被写模块**在自己的时钟沿上真正吃到这一拍选通，
         * 这样任务返回时"写已经生效"（否则紧接着的检查会读到写之前的值）。 */
        @(negedge clk);
    endtask

    task automatic mmio_rd(input int i, output logic [31:0] d);
        mmio_idx = i[6:0];
        #1;
        d = mmio_rdata;
    endtask

    /* idx72 的一条写：bit0=arm / bit1=abort / [23:8]=settle */
    task automatic pulse_arm();
        mmio_wr(72, {8'h00, cur_settle, 6'd0, 2'b01});   // bit0=arm
    endtask

    task automatic pulse_abort();
        mmio_wr(72, {8'h00, cur_settle, 6'd0, 2'b10});   // bit1=abort
    endtask

    /* 写描述字：73 f0 / 74 ratio / 75 n / 76 amp / 72[23:8] settle（不带动作位） */
    task automatic set_cfg(input logic [31:0] f0, input logic [31:0] ratio,
                           input logic [ 8:0] n, input logic [7:0] a,
                           input logic [15:0] st_us);
        cur_settle = st_us;
        mmio_wr(73, f0);
        mmio_wr(74, ratio);
        mmio_wr(75, {23'd0, n});
        mmio_wr(76, {24'd0, a});
        mmio_wr(72, {8'h00, st_us, 6'd0, 2'b00});
    endtask

    task automatic set_profile(input int p);
        set_cfg(pv_f0(p), pv_ratio(p), pv_n(p), pv_amp(p), pv_settle(p));
    endtask

    /* 分页表口：写 idx78 = 地址（下一拍起读回生效），再读 idx78 = 该点 vpp */
    task automatic tbl_read(input int a, output logic [15:0] v);
        logic [31:0] d;
        mmio_wr(78, {24'd0, a[7:0]});
        mmio_rd(78, d);
        v = d[15:0];
    endtask

    /* 读 idx77 = BODE_ST（寄存器面，不是内部信号） */
    task automatic st_read(output logic [31:0] d);
        mmio_rd(77, d);
    endtask

    /* 等 busy 落下来（带预算），返回用了多少拍 */
    task automatic wait_idle(input int limit, output int used);
        int n;
        n = 0;
        while (busy && (n < limit)) begin
            @(posedge clk);
            n++;
        end
        used = n;
    endtask

    /* =========================================================================
     * T0：寄存器面（idx72..78）的译码 / 复位值 / 读回 / 不钳位 / 79 号不在本模块
     * -------------------------------------------------------------------------
     * 这一条**只碰 rec_mmio**（不 arm），钉的是：
     *   · 号没接错（写入哪个号、读回哪个影子）；
     *   · 复位值（72 = 0x0003_E800 = settle 1 ms；76 = 128；77 = 0）；
     *   · "不钳位"（写 N=300 读回 300 —— 越界是 bode_eng 在 arm 时的判断，
     *     不是寄存器面偷偷改掉）；
     *   · 79 号**不在 rec_mmio 的译码里**（本模块只占到 78）。
     * ★ core_v13（2026-12-07）改口径：idx79 在**系统上**已经归 rv_bridge 的
     *   `RV_TASK`（PS 写 / 软核读），不再是一个"空号"。本台子只例化
     *   `rec_mmio + bode_eng`（没有 rv_bridge），所以这里读 0 只说明
     *   "**BODE 没有占 79**"，**不**说明"板上读 idx79 是 0"。
     *   要判后者必须把 rv_bridge 也例化进来（见 sim/tb_rv_task.sv 的 A 例）。
     * ====================================================================== */
    task automatic t0_reg_face;
        logic [31:0] d;
        logic [15:0] v;
        case_err = 0;

        /* ---- 复位值 ---- */
        mmio_rd(72, d);
        chk32("T0 idx72 reset = 0x0003E800 (settle=1000us = 1ms, arm/abort=0)", d,
              32'h0003_E800);
        mmio_rd(73, d);
        chk32("T0 idx73 reset (BODE_F0)", d, 32'd0);
        mmio_rd(74, d);
        chk32("T0 idx74 reset (BODE_RATIO_Q16)", d, 32'd0);
        mmio_rd(75, d);
        chk32("T0 idx75 reset (BODE_N)", d, 32'd0);
        mmio_rd(76, d);
        chk32("T0 idx76 reset (BODE_AMP = 128 单位增益)", d, 32'd128);
        mmio_rd(77, d);
        chk32("T0 idx77 reset (BODE_ST all 0)", d, 32'd0);
        mmio_rd(78, d);
        chk32("T0 idx78 reset (empty table point 0)", d, 32'd0);

        /* ---- 写读自洽（影子） ---- */
        mmio_wr(73, 32'h0001_2345);
        mmio_rd(73, d);
        chk32("T0 idx73 write->read", d, 32'h0001_2345);
        mmio_wr(74, 32'h0001_1111);
        mmio_rd(74, d);
        chk32("T0 idx74 write->read", d, 32'h0001_1111);
        mmio_wr(75, 32'd300);                 // > 256：寄存器面**不钳位**
        mmio_rd(75, d);
        chk32("T0 idx75 write 300 -> read 300 (no clamp in the register face)", d, 32'd300);
        mmio_wr(76, 32'h0000_00AB);
        mmio_rd(76, d);
        chk32("T0 idx76 write 0xAB -> read 0xAB", d, 32'h0000_00AB);
        /* idx72 的 settle 字段独立可写（bit0/bit1 是动作位，这两位写 0 不动作）。
         * settle = 0x0123 = 291 µs ⇒ 字 = 0x0123 << 8 = 0x0001_2300。 */
        mmio_wr(72, 32'h0001_2300);
        mmio_rd(72, d);
        chk32("T0 idx72 settle field write->read", d, 32'h0001_2300);
        /* cur_settle 必须跟上寄存器里那个值，否则后面 arm 会等 1000 µs */
        cur_settle = 16'd40;

        /* ---- 表口：地址写进去、下一拍起读到该点（此刻表全 0） ---- */
        tbl_read(200, v);
        chk("T0 table point 200 reads 0 while the sweep never ran", v, 0);

        /* ---- 79 号不在 rec_mmio 的译码里（BODE 只占到 78；系统上那号归 rv_bridge） ---- */
        mmio_wr(79, 32'hDEAD_BEEF);
        mmio_rd(79, d);
        chk32("T0 idx79 is not decoded by rec_mmio (BODE stops at 78)", d, 32'd0);
        mmio_rd(72, d);
        chk32("T0 a write to idx79 does not disturb idx72", d, 32'h0001_2300);

        /* ---- 清回 0（等于"没配置"），后续用例自己写各字段 ----
         * settle 留 64 µs（= 0x40 ⇒ 字 0x4000），后续用例都会自己再写一遍。 */
        mmio_wr(73, 32'd0);
        mmio_wr(74, 32'd0);
        mmio_wr(75, 32'd0);
        mmio_wr(76, 32'd128);
        mmio_wr(72, 32'h0000_4000);
        cur_settle = 16'd64;
        case_done("T0 register face idx72..78: decode, reset values, no clamp, 79 not ours");
    endtask

    /* =========================================================================
     * T1：复位后的静止状态
     * ====================================================================== */
    task automatic t1_reset_state;
        logic [15:0] v;
        case_err = 0;
        chk("T1 busy after reset", busy, 0);
        chk("T1 done after reset", done, 0);
        chk("T1 cfg_err after reset", cfg_err, 0);
        chk("T1 pop_err after reset", pop_err, 0);
        chk("T1 stall_err after reset", stall_err, 0);
        chk("T1 ndone after reset", ndone, 0);
        chk("T1 cur after reset", cur, 0);
        chk("T1 owns after reset (DAC stays with idx51)", owns, 0);
        chk32("T1 tuning after reset", tuning, 32'd0);
        chk32("T1 awg_tuning_q (what the DDS sees) is 0 after reset", awg_tuning_q, 32'd0);
        chk("T1 amp after reset", amp, 0);
        chk("T1 fifo_pop idle", fifo_pop, 0);
        tbl_read(0, v);
        chk("T1 tbl[0] after reset", v, 0);
        tbl_read(7, v);
        chk("T1 tbl[7] after reset", v, 0);
        case_done("T1 reset: every state bit is 0, table reads 0");
    endtask

    /* =========================================================================
     * T2：主扫频（剖面 A）—— 本台子的核心用例
     * ====================================================================== */
    task automatic t2_full_sweep;
        int k, bad, used, settle_cyc, n;
        logic [15:0] v;
        case_err = 0;
        n = pv_n(0);

        set_profile(0);
        cap_pops        = 0;
        settle_pop_bad  = 1'b0;
        tcnt            = 0;      // 频率序列从头记
        pulse_arm();
        @(posedge clk);
        chk("T2 busy right after arm", busy, 1);
        chk("T2 owns right after arm (bode drives tuning/amp)", owns, 1);
        chk("T2 amp follows cfg_amp", amp, pv_amp(0));

        /* settle 拍数：CYC_PER_US=1 ⇒ 应该正好 cfg_settle_us 拍（±1 个分频相位） */
        while (u_dut.st != S_SETTLE) @(posedge clk);
        settle_cyc = 0;
        while (u_dut.st == S_SETTLE) begin
            @(posedge clk);
            settle_cyc++;
        end
        chk("T2 settle cycles ~= cfg_settle_us (+-1)", settle_cyc, pv_settle(0));

        /* ★ mux + 打拍的可见证据：第一个点的捕获期间，"DDS 看到的那根线"
         *   （awg_tuning_q）必须已经是本点的频率字与幅度 —— 也就是说 mux 选中了
         *   bode_eng，且那一级寄存器已经把它送过去（比 owns 晚 2 拍）。 */
        while (u_dut.st != S_CAP) @(posedge clk);
        chk32("T2 awg_tuning_q (post-mux, post-register) == point 0 tuning",
              awg_tuning_q, pv_tuning(0, 0));
        chk("T2 awg_amp_q (post-mux) == profile amp", awg_amp_q, pv_amp(0));

        /* ★ 忙时再 arm 一次：必须被忽略（不重启、不报错） —— T3 的内容并进这里 */
        pulse_arm();
        wait_idle(200_000, used);
        chk("T2 done after the sweep (no timeout)", done, 1);
        chk("T2 busy cleared", busy, 0);
        chk("T2 done did not need the timeout", (used < 200_000) ? 1 : 0, 1);
        chk("T2 ndone == N", ndone, n);
        chk("T2 cur == N-1", cur, n - 1);
        chk("T2 cfg_err still 0", cfg_err, 0);
        chk("T2 pop_err still 0", pop_err, 0);
        chk("T2 stall_err still 0", stall_err, 0);
        chk("T2 owns released at done", owns, 0);
        /* mux 交还的可见证据：idx51 从没写过（= 0）⇒ owns 落下之后，DDS 看到的
         * 那根线必须在 2 拍内回到 0（"扫完把 tuning 交还 PS"）。 */
        repeat (3) @(posedge clk);
        chk32("T2 awg_tuning_q returns to idx51 (0) after done", awg_tuning_q, 32'd0);
        chk("T2 awg_amp_q returns to idx22 amp (0, never written) after done", awg_amp_q, 8'd0);
        chk("T2 no sample popped during settle", settle_pop_bad, 0);
        chk("T2 CAP pops == N*CAP_NS", cap_pops, n * 1024);
        /* 忙时 arm 被忽略的旁证：序列长度正好 n（没有第二次 arm 造成的额外频点） */
        chk("T2 tuning sequence length == N (busy arm ignored)", tcnt, n);

        /* ★ 频率序列：**逐位**等于参考向量 */
        bad = 0;
        for (k = 0; k < n; k++) begin
            if (tseq[k] !== pv_tuning(0, k)) begin
                $display("       tuning[%0d] = 0x%08h, want 0x%08h", k, tseq[k],
                         pv_tuning(0, k));
                bad++;
            end
        end
        chk("T2 tuning[k] bit-exact vs reference (all N)", bad, 0);

        /* ★ 频率递推：解回 Hz 与理想等比 f0*r^k 比（容差见文件头 6)） */
        bad = 0;
        begin
            real rho, f_ideal, f_hat, tol, worst;
            worst = 0.0;
            rho   = pv_ratio(0) / 65536.0;
            for (k = 0; k < n; k++) begin
                f_ideal = pv_f0(0) * (rho ** k);
                f_hat   = (tseq[k] * 36111000.0) / (period_v * 4294967296.0);
                tol     = 2.0 + 0.003 * f_ideal;
                if ((f_hat - f_ideal) > (f_hat - f_ideal) * 0.0) ; // no-op 防优化
                if ((f_hat > f_ideal ? (f_hat - f_ideal) : (f_ideal - f_hat)) > tol) begin
                    $display("       k=%0d f_hat=%.3f f_ideal=%.3f tol=%.3f", k,
                             f_hat, f_ideal, tol);
                    bad++;
                end
                if ((f_hat > f_ideal ? (f_hat - f_ideal) : (f_ideal - f_hat)) > worst)
                    worst = (f_hat > f_ideal ? (f_hat - f_ideal) : (f_ideal - f_hat));
            end
            $display("       max |f_hat - f0*rho^k| = %.3f Hz (tol = 2 + 0.3%%)", worst);
        end
        chk("T2 f(k) == f0*ratio^k within tol (all N)", bad, 0);

        /* ★ 表：每点必须逐点等于参考的 max-min */
        bad = 0;
        for (k = 0; k < n; k++) begin
            tbl_read(k, v);
            if ({16'b0, v} !== pv_vpp(0, k)) begin
                $display("       tbl[%0d] = %0d, want vpp = %0d (min=%0d max=%0d)", k, v,
                         pv_vpp(0, k), pv_min(0, k), pv_max(0, k));
                bad++;
            end
        end
        chk("T2 table[k] == reference vpp (all N)", bad, 0);

        bad = 0;
        for (k = 0; k < n; k++) begin
            tbl_read(k, v);
            if ({16'b0, v} !== (pv_max(0, k) - pv_min(0, k))) bad++;
        end
        chk("T2 table[k] == reference max - min (all N)", bad, 0);

        /* ★★ 量纲（2026-12-02 上板 `a=` 大 13 倍之后加的判据）：
         *   ① TB 喂出去的每个 16 位字必须低 4 位 = 0（XADC 12 位左对齐口径）；
         *   ② 表里的值必须 == (TB 自己统计的 16 位原值跨度) >> 4；
         *   ③ 并且 0 ≤ 表值 ≤ 4095（12 位量程）。
         *   ①+② 合起来就是"表里是 **12 位码值** 的 vpp"这件事的机器证明 ——
         *   任何人把 RTL 改回"直接拿 16 位字相减"，②立刻红（那正是上板的 bug）。 */
        chk("T2 every served sample is 12-bit left aligned (low nibble = 0)",
            lowbits_bad, 0);
        bad = 0;
        for (k = 0; k < n; k++) begin
            tbl_read(k, v);
            if ({16'b0, v} !== (rawspan[k] >> 4)) begin
                $display("       tbl[%0d] = %0d, want (raw span %0d)>>4 = %0d",
                         k, v, rawspan[k], rawspan[k] >> 4);
                bad++;
            end
        end
        chk("T2 table[k] == (raw 16-bit span) >> 4  [unit = 12-bit code]", bad, 0);
        bad = 0;
        for (k = 0; k < n; k++) begin
            tbl_read(k, v);
            if (v > 16'd4095) bad++;
        end
        chk("T2 table[k] stays in the 12-bit range (0..4095)", bad, 0);
        case_done("T2 full sweep: tuning bit-exact, table == reference vpp (12-bit)");
    endtask

    /* =========================================================================
     * T4：abort 中途停
     * ====================================================================== */
    task automatic t4_abort;
        int k, bad, used, n;
        logic [15:0] v;
        case_err = 0;
        n = pv_n(0);

        set_profile(0);
        tcnt = 0;
        pulse_arm();
        /* 等"完成 2 点、正在抓第 3 点"再 abort（这样 ndone 是确定的 2） */
        while (!(ndone == 8'd2 && u_dut.st == S_CAP)) @(posedge clk);
        repeat (3) @(posedge clk);
        $display("       abort at ndone=%0d cur=%0d st=%0d", ndone, cur, u_dut.st);
        pulse_abort();
        @(negedge clk);
        chk("T4 busy=0 right after abort", busy, 0);
        chk("T4 done stays 0 after abort", done, 0);
        chk("T4 ndone == points completed before abort", ndone, 2);
        chk("T4 pop_err 0 (this abort is not a FIFO collision)", pop_err, 0);
        chk("T4 stall_err 0", stall_err, 0);
        chk("T4 owns released by abort", owns, 0);
        /* 已经完成的两点仍然正确 */
        bad = 0;
        for (k = 0; k < 2; k++) begin
            tbl_read(k, v);
            if ({16'b0, v} !== pv_vpp(0, k)) begin
                $display("       tbl[%0d] = %0d, want %0d", k, v, pv_vpp(0, k));
                bad++;
            end
        end
        chk("T4 completed points still correct in the table", bad, 0);
        /* abort 之后确实不动了 */
        used = 0;
        wait_idle(200, used);
        chk("T4 stays idle after abort", busy, 0);
        chk("T4 cur frozen at the aborted point", cur, 2);
        case_done("T4 abort stops immediately: busy=0, done=0, ndone correct");
    endtask

    /* =========================================================================
     * T5：配置非法 ⇒ cfg_err，不启动
     * ====================================================================== */
    task automatic t5_cfg_err;
        int bad, nd_before;
        case_err = 0;
        /* 判据是"被拒的 arm **不碰** ndone"，不是"ndone 恒 0"：
         * ndone 是"上一轮跑到哪"的计数，只在**成功** arm 时清零（T4 的 abort 留下了 2）。 */
        nd_before = ndone;
        chk("T5 ndone carries the previous sweep count (2 from T4)", nd_before, 2);

        /* N = 0 */
        set_cfg(120, pv_ratio(0), 9'd0, 8'd200, 16'd10);
        pulse_arm();
        @(posedge clk);
        chk("T5 N=0 -> cfg_err", cfg_err, 1);
        chk("T5 N=0 -> busy stays 0", busy, 0);
        chk("T5 N=0 -> done stays 0", done, 0);
        chk("T5 N=0 -> ndone untouched", ndone, nd_before);

        /* N = 300 > 256 */
        set_cfg(120, pv_ratio(0), 9'd300, 8'd200, 16'd10);
        pulse_arm();
        @(posedge clk);
        chk("T5 N=300 -> cfg_err", cfg_err, 1);
        chk("T5 N=300 -> busy stays 0", busy, 0);

        /* ratio = 0 */
        set_cfg(120, 32'd0, 9'd8, 8'd200, 16'd10);
        pulse_arm();
        @(posedge clk);
        chk("T5 ratio=0 -> cfg_err", cfg_err, 1);
        chk("T5 ratio=0 -> busy stays 0", busy, 0);

        /* f0 = 0（★ 本模块新增的第 4 条判据：tuning=0 在 awg_dds 里是
         * "交还软件 DAC"，不是一个频点） */
        set_cfg(32'd0, pv_ratio(0), 9'd8, 8'd200, 16'd10);
        pulse_arm();
        @(posedge clk);
        chk("T5 f0=0 -> cfg_err", cfg_err, 1);
        chk("T5 f0=0 -> busy stays 0", busy, 0);
        chk("T5 no rejected arm touched ndone", ndone, nd_before);

        bad = (busy | done) ? 1 : 0;
        chk("T5 a rejected arm never sets busy or done", bad, 0);
        case_done("T5 invalid config (N=0/N>256/ratio=0/f0=0) -> cfg_err, no start");
    endtask

    /* =========================================================================
     * T6：合法 arm 清掉 cfg_err（顺带一个 n=1 的单点扫）
     * ====================================================================== */
    task automatic t6_cfg_err_clears;
        int used;
        logic [15:0] v;
        case_err = 0;
        chk("T6 cfg_err is still set from T5", cfg_err, 1);
        /* n=1：点 0 与剖面 A 的第 0 点同频 ⇒ 表值就是 refA 的第 0 点 */
        set_cfg(pv_f0(0), pv_ratio(0), 9'd1, 8'd200, 16'd12);
        tcnt = 0;
        pulse_arm();
        @(posedge clk);
        chk("T6 cfg_err cleared by a good arm", cfg_err, 0);
        chk("T6 busy set by a good arm", busy, 1);
        wait_idle(50_000, used);
        chk("T6 done=1 after the single-point sweep", done, 1);
        chk("T6 ndone == 1", ndone, 1);
        chk("T6 cur == 0", cur, 0);
        tbl_read(0, v);
        chk32("T6 tbl[0] == refA[0] vpp", {16'b0, v}, pv_vpp(0, 0));
        case_done("T6 good arm clears cfg_err and runs a single point");
    endtask

    /* =========================================================================
     * T7：与 frame_grab 的互斥（剖面 B，12 点，第 9 点中途被"抢")
     * -------------------------------------------------------------------------
     * 剖面 A 写过表 0..7，剖面 B 会写 0..8 之后被中止 ⇒ 表[9] 必须是 **0**，
     * 而假 ADC 的 vpp 恒 ≥ 1 ⇒ "0" 只可能是"这一点从没被写过"。
     * ====================================================================== */
    task automatic t7_frame_grab_exclusion;
        int k, bad, n;
        logic [15:0] v;
        case_err = 0;
        n = pv_n(1);

        set_profile(1);
        tcnt = 0;
        pulse_arm();
        @(posedge clk);
        chk("T7 busy after arm", busy, 1);
        chk("T7 amp follows profile B", amp, pv_amp(1));
        while (!(ndone == 8'd9 && u_dut.st == S_CAP)) @(posedge clk);
        $display("       foreign pop at ndone=%0d cur=%0d st=%0d", ndone, cur, u_dut.st);
        /* 固件那一侧抢弹一个样本：写 idx38 = 0x5（en=1 + bit2=.pop），
         * rec_mmio 的 adc_rd_en 就是 `CAP`/`MEAS` 的 fifo_drain 那一拍 —— 也就是
         * bode_eng 的 `ps_pop`。这里**故意不绕过寄存器面**，走的就是真板那条路。 */
        mmio_wr(38, 32'h0000_0005);
        @(posedge clk);
        chk("T7 busy=0 after the foreign pop", busy, 0);
        chk("T7 done stays 0 (no silent short table)", done, 0);
        chk("T7 pop_err=1", pop_err, 1);
        chk("T7 stall_err=0 (stopped by the collision, not a timeout)", stall_err, 0);
        chk("T7 ndone unchanged by the collision", ndone, 9);
        bad = 0;
        for (k = 0; k < 9; k++) begin
            tbl_read(k, v);
            if ({16'b0, v} !== pv_vpp(1, k)) begin
                $display("       tbl[%0d] = %0d, want %0d", k, v, pv_vpp(1, k));
                bad++;
            end
        end
        chk("T7 the 9 completed points are all correct", bad, 0);
        tbl_read(9, v);
        chk("T7 point 9 was NOT written (table reads 0)", v, 0);
        chk("T7 owns released", owns, 0);
        /* 被中止的那一点（k=9）的频率字在 TUNE 里**已经算过**了 —— 它确实进过
         * tuning 输出，只是没有捕获、也没有写表。所以序列长度是 10 而不是 9：
         * 判据要看"表里有没有第 9 点"，不是"tuning 有没有变过"。 */
        chk("T7 tuning sequence stopped after programming point 9", tcnt, 10);
        case_done("T7 frame_grab collision aborts the sweep with pop_err, no short table");
    endtask

    /* =========================================================================
     * T8：采样看门狗（关掉假 ADC）
     * ====================================================================== */
    task automatic t8_stall_watchdog;
        int used;
        case_err = 0;
        /* 先把 FIFO 里剩下的样本掏空：直接让 bode 去 flush（它会自己弹干净） */
        prod_en = 1'b0;
        set_profile(0);
        tcnt = 0;
        pulse_arm();
        @(posedge clk);
        chk("T8 busy after arm", busy, 1);
        wait_idle(10_000, used);
        chk("T8 stalled out (not stuck busy)", busy, 0);
        chk("T8 stall_err=1", stall_err, 1);
        chk("T8 done stays 0", done, 0);
        chk("T8 pop_err stays 0 (the ADC stopped, nobody stole)", pop_err, 0);
        $display("       stall detected after %0d cycles of busy", used);
        prod_en = 1'b1;
        repeat (8) @(posedge clk);
        case_done("T8 no samples -> stall_err, busy drops (no infinite busy)");
    endtask

    /* =========================================================================
     * T8b：★ 看门狗必须乘 idx48 RATE_DIV（否则 `RATE 256` 一档会假报警）
     * -------------------------------------------------------------------------
     * 抽取比 R 时"进 FIFO 的样本"间隔 = period×R 拍。本用例把假 ADC 的产出周期
     * 也乘上 R（= 模拟真的稀疏样本），再写 idx48 = R：
     *   · 若看门狗只按 period 算（旧写法 4×period+64），这里必然误报 stall_err；
     *   · 乘了 R 之后，一整个点的 1024 个样本必须**正常抓完**、done=1、stall_err=0。
     * n=1 + R=8 ⇒ 1024 个样本 × 32 拍 ≈ 33 k 拍，可以接受。
     * ====================================================================== */
    task automatic t8b_rate_div_watchdog;
        int used;
        logic [15:0] v;
        case_err = 0;
        /* 为了让这条用例**真的能区分**"乘没乘 RATE_DIV"，把采样节拍调小：
         *   idx64 = 8  ⇒ 旧写法上限 4×8+64 = **96** 拍
         *   新写法上限 4×8×8+64 = **320** 拍
         *   假 ADC 每 **128** 拍一个样本 ⇒ 96 < 128 会假报警，320 > 128 正常。
         * （若照搬 idx64=312，旧上限 1312 拍比任何 R≤256 的间隔都大，这条用例
         *   就变成"测不出区别"的摆设了 —— 这是设计这条用例时最容易犯的错。） */
        mmio_wr(64, 32'd8);                     // idx64 = 8（钳位窗口 8..4095 的下限）
        mmio_wr(48, 32'd8);                     // idx48 RATE_DIV = 8
        prod_period = 128;                      // 假 ADC：128 拍一个样本
        @(negedge clk);
        chk("T8b idx64 readback == 8", adc_period, 16'd8);
        chk("T8b idx48 RATE_DIV readback == 8", adc_rate_div_u, 9'd8);

        set_cfg(32'd1000, 32'd65536, 9'd1, 8'd200, 16'd4);   // n=1、ratio=1（这里无关）
        pulse_arm();
        @(posedge clk);
        chk("T8b busy after arm", busy, 1);
        wait_idle(400_000, used);
        chk("T8b the point completed (no false stall)", done, 1);
        chk("T8b stall_err stays 0 with RATE_DIV=8", stall_err, 0);
        chk("T8b ndone == 1", ndone, 1);
        tbl_read(0, v);
        chk("T8b a vpp was stored (any value; the frequency axis is not the point here)",
            (v != 16'd0) ? 1 : 0, 1);
        $display("       RATE_DIV=8 point took %0d cycles of busy (limit = 320)", used);

        /* 还原：idx64 / idx48 / 产出周期都回默认（后续用例按 312 / 1 / 4 拍跑） */
        mmio_wr(64, 32'd312);
        mmio_wr(48, 32'd1);
        prod_period = PROD_PERIOD;
        repeat (4) @(posedge clk);
        case_done("T8b sample watchdog is scaled by idx48 RATE_DIV");
    endtask

    /* =========================================================================
     * T9：分页表口（写地址 → 下一拍起读回）
     * ====================================================================== */
    task automatic t9_table_port;
        logic [15:0] a, b, a2;
        case_err = 0;
        tbl_read(2, a);
        tbl_read(5, b);
        tbl_read(2, a2);
        chk("T9 table address really selects the point (2 != 5)",
            (a != b) ? 1 : 0, 1);
        chk32("T9 re-reading address 2 gives the same word", {16'b0, a2}, {16'b0, a});
        /* ★ 表里现在是**剖面 B** 的值：T7 被中止前写完了 0..8（剖面 A 的旧值已被覆盖，
         *   T6 的单点又覆盖了 0）。所以这里比的是剖面 B 的参考值。 */
        chk32("T9 address 2 still holds refB vpp[2]", {16'b0, a2}, pv_vpp(1, 2));
        chk32("T9 address 5 still holds refB vpp[5]", {16'b0, b}, pv_vpp(1, 5));
        chk("T9 ndone is 1 (T8b's single-point sweep)", ndone, 1);
        case_done("T9 paginated table port: write sets address, read returns its vpp");
    endtask

    /* =========================================================================
     * T10：空闲时 abort = 清 done（与 idx65.bit2 的 abort/clear 同型）
     * -------------------------------------------------------------------------
     * 自己造一个错误位再验"abort 不清错误位"，不依赖前面用例留下的残局：
     *   ① 关掉假 ADC 跑一次 arm ⇒ stall_err=1、done=0；
     *   ② 空闲 abort ⇒ 只清 done/busy，**stall_err 仍是 1**；
     *   ③ 成功 arm 才清错误位，跑完 done=1；④ 再来一次空闲 abort 把 done 清 0。
     * ====================================================================== */
    task automatic t10_abort_idle;
        int used;
        logic [15:0] v;
        case_err = 0;
        /* ① 造一个 stall_err */
        prod_en = 1'b0;
        set_cfg(pv_f0(0), pv_ratio(0), 9'd1, 8'd200, 16'd8);
        pulse_arm();
        @(posedge clk);
        chk("T10 busy before the stalled arm", busy, 1);
        wait_idle(20_000, used);
        chk("T10 the stalled arm really set stall_err", stall_err, 1);
        chk("T10 the stalled arm left done at 0", done, 0);
        prod_en = 1'b1;
        repeat (4) @(posedge clk);

        /* ② 空闲 abort：错误位不动 */
        pulse_abort();
        @(negedge clk);
        chk("T10 idle abort keeps stall_err as-is (abort != clear-errors)", stall_err, 1);
        chk("T10 idle abort keeps busy 0", busy, 0);
        chk("T10 idle abort keeps done 0 (nothing ran)", done, 0);

        /* ③ 跑一个 n=1 的点让 done=1，再空闲 abort 清它 */
        set_cfg(pv_f0(0), pv_ratio(0), 9'd1, 8'd200, 16'd8);
        pulse_arm();
        @(posedge clk);
        chk("T10 a good arm clears the error bits", (pop_err | stall_err), 0);
        wait_idle(50_000, used);
        chk("T10 done=1 after the single point", done, 1);
        tbl_read(0, v);
        chk32("T10 tbl[0] == refA[0] vpp", {16'b0, v}, pv_vpp(0, 0));
        pulse_abort();
        @(negedge clk);
        chk("T10 idle abort clears done", done, 0);
        chk("T10 idle abort keeps busy 0", busy, 0);
        chk("T10 idle abort does not set any error bit", (pop_err | stall_err | cfg_err), 0);
        case_done("T10 idle abort clears done (same idea as idx65.bit2 abort/clear)");
    endtask

    /* =========================================================================
     * T11：运行中复位
     * ====================================================================== */
    task automatic t11_reset_again;
        case_err = 0;
        set_profile(0);
        mmio_wr(72, {8'h00, 16'd100, 6'd0, 2'b00});   // settle = 100 µs：保证复位时还在跑
        cur_settle = 16'd100;
        pulse_arm();
        @(posedge clk);
        chk("T11 busy before the reset", busy, 1);
        @(negedge clk);
        rst = 1'b1;
        repeat (4) @(posedge clk);
        #1;
        chk("T11 busy 0 after reset", busy, 0);
        chk("T11 done 0 after reset", done, 0);
        chk("T11 cfg_err 0 after reset", cfg_err, 0);
        chk("T11 pop_err 0 after reset", pop_err, 0);
        chk("T11 stall_err 0 after reset", stall_err, 0);
        chk("T11 ndone 0 after reset", ndone, 0);
        chk("T11 cur 0 after reset", cur, 0);
        chk("T11 owns 0 after reset", owns, 0);
        chk32("T11 tuning 0 after reset", tuning, 32'd0);
        @(negedge clk);
        rst = 1'b0;
        repeat (4) @(posedge clk);
        case_done("T11 reset mid-sweep clears every state bit");
    endtask

    /* =========================================================================
     * T12：n=256 时 ndone **饱和到 255**（不是回绕成 0）
     * -------------------------------------------------------------------------
     * 上板症状：`bauto=2/0/256` —— st=2(done)、ndone=0、n=256，看起来像"一个点
     * 都没跑"。BODE_ST[15:8] 只有 8 位，第 256 个点会把它加回 0。
     * 修法是**饱和**（位域不动 ⇒ 固件现有的 `(st>>8)&0xFF` 不用改）。
     *
     * ★ 顺便钉住 FLUSH 的**有界**行为（RTL 里新加的）：假 ADC 每拍产一个样本时，
     *   "排空"追不上"写入" ⇒ FIFO 永远排不空。RTL 现在弹满 CAP_NS+64 个就报
     *   stall_err 收工，而不是把 busy 卡死。板上 period≥8 所以这条路走不到，
     *   但 FSM 不能靠"不会发生"活着（这条用例就是它的证据）。
     * ★ n=256 那一半把产出周期放到 2 拍（排空 2× 于写入 ⇒ FLUSH 一定终止），
     *   256 点 × ≈2048 拍 ≈ 52 万拍（≈+10 s）。ratio=1（ρ=1）让所有点同频。
     * ====================================================================== */
    task automatic t12_ndone_saturate;
        int used, k, bad;
        logic [15:0] v;
        case_err = 0;

        /* ---- T12a：写出 ≥ 排空 ⇒ FLUSH 有界收工（stall_err），不卡死 ---- */
        prod_period = 1;
        set_cfg(32'd1000, 32'd65536, 9'd1, 8'd200, 16'd4);
        pulse_arm();
        @(posedge clk);
        chk("T12a busy after arm", busy, 1);
        wait_idle(5_000, used);
        chk("T12a flush gave up (busy dropped) instead of hanging", busy, 0);
        chk("T12a flush overflow reported as stall_err", stall_err, 1);
        chk("T12a done stays 0 (nothing was stored)", done, 0);
        chk("T12a ndone 0", ndone, 0);
        $display("       flush overflow detected after %0d cycles", used);

        /* ---- T12b：n=256 ⇒ ndone 饱和到 255 ---- */
        prod_period = 1;                       // 每拍一个样本（最快）
        prod_pause_in_flush = 1'b1;            // 但排空阶段停产（否则排不空，见上面）
        set_cfg(32'd1000, 32'd65536, 9'd256, 8'd200, 16'd4);   // n=256、ρ=1
        tcnt = 0;
        lowbits_bad = 0;
        pulse_arm();
        @(posedge clk);
        chk("T12b busy after arm (n=256)", busy, 1);
        wait_idle(600_000, used);
        chk("T12b the 256-point sweep completed", done, 1);
        chk("T12b busy cleared", busy, 0);
        chk("T12b ndone SATURATES at 255 (not 0)", ndone, 255);
        chk("T12b cur == 255 (last point index)", cur, 255);
        chk("T12b no pop_err", pop_err, 0);
        chk("T12b no stall_err", stall_err, 0);
        tbl_read(0, v);
        chk("T12b point 0 has a non-zero vpp", (v != 16'd0) ? 1 : 0, 1);
        tbl_read(255, v);
        chk("T12b point 255 has a non-zero vpp", (v != 16'd0) ? 1 : 0, 1);
        bad = 0;
        for (k = 0; k < 256; k = k + 1) begin
            tbl_read(k, v);
            if ({16'b0, v} !== (rawspan[k] >> 4)) begin   // 每点 vpp = 该点 raw 跨度 >> 4
                if (bad < 3) $display("       tbl[%0d] = %0d, want %0d", k, v, rawspan[k] >> 4);
                bad++;
            end
        end
        chk("T12b all 256 table entries == their own (raw span)>>4 (rho=1)", bad, 0);
        $display("       n=256 sweep took %0d cycles of busy, ndone=%0d cur=%0d",
                 used, ndone, cur);
        prod_period = PROD_PERIOD;
        prod_pause_in_flush = 1'b0;
        repeat (4) @(posedge clk);
        case_done("T12 ndone saturates at 255 (and the bounded FLUSH)");
    endtask

    /* =========================================================================
     * 主流程
     * ====================================================================== */
    initial begin
        $display("== tb_bode_eng: J2 PL 自主扫频器（idx72..78）==");
        /* ---- 读参考向量 ---- */
        $readmemh("sim/bode_vec.hex", vec);
        if (vec[V_MAGIC] !== 32'hB0DE_0002) begin
            $display("[FAIL] sim/bode_vec.hex magic = 0x%08h, want 0xB0DE0002",
                     vec[V_MAGIC]);
            $display("       先跑：python sim/gen_bode_vec.py");
            $fatal(1, "vector file missing or stale");
        end
        nprof     = vec[V_NPROF];
        if (nprof != NPROF) begin
            $display("[FAIL] vector has %0d profiles, this bench expects %0d",
                     nprof, NPROF);
            $fatal(1, "profile count mismatch");
        end
        base_prof = V_PROF0 + nprof * 5;
        vec_ok    = 1'b1;
        $display("   vector: nprof=%0d CLK_HZ=%0d period=%0d cyc/us=%0d cap=%0d",
                 nprof, vec[V_CLK], vec[V_PERIOD], vec[V_CPU], vec[V_CAP_NS]);
        if (vec[V_CLK] != 36_111_000) begin
            $display("[FAIL] vector CLK_HZ != 36111000 (TB 参数不一致)");
            $fatal(1, "CLK_HZ mismatch");
        end
        if (vec[V_CPU] != 1) begin
            $display("[FAIL] vector CYC_PER_US != 1 (TB 参数不一致)");
            $fatal(1, "CYC_PER_US mismatch");
        end
        /* ★ idx64 SAMPLE_PERIOD（"每个采样节拍多少拍"）经 rec_mmio 写进去 —— 它决定
         *   Hz→相位字的分母与采样看门狗，**必须**与向量一致；它**不是**假 ADC 的
         *   产出速率（那个是 PROD_PERIOD）。两者故意不同：假 ADC 每 4 拍产一个样本
         *   只为把仿真压短，而 Hz 换算是板上的真实数值（312 拍/样本 @115.7 kSa/s）。 */
        period_v = vec[V_PERIOD];

        rst = 1'b1;
        repeat (8) @(posedge clk);
        @(negedge clk);
        rst = 1'b0;
        repeat (4) @(posedge clk);
        @(negedge clk);

        /* 复位后的默认值要先在**干净的复位态**下看，然后再配 idx64 */
        t0_reg_face();

        mmio_wr(64, vec[V_PERIOD]);          // idx64 = 312
        @(negedge clk);
        chk("idx64 SAMPLE_PERIOD readback == 312", adc_period, vec[V_PERIOD]);

        t1_reset_state();
        t2_full_sweep();
        t4_abort();
        t5_cfg_err();
        t6_cfg_err_clears();
        t7_frame_grab_exclusion();
        t8_stall_watchdog();
        t8b_rate_div_watchdog();
        t9_table_port();
        t10_abort_idle();
        t11_reset_again();
        t12_ndone_saturate();

        if (fail_cnt == 0) $display("PASS %0d", pass_cnt);
        else               $display("FAIL %0d", fail_cnt);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) $fatal(1, "tb_bode_eng FAILED");
        $finish;
    end

    initial begin
        #50_000_000;                    // 50 ms 仿真时间（≈250 万拍）够跑完全部用例
        $display("[FAIL] timeout at %0t", $time);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $fatal(1, "timeout");
    end

endmodule
