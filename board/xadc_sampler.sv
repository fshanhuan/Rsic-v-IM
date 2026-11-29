`timescale 1ns / 1ps

/* =============================================================================
 * xadc_sampler.sv — XADC 采样器（DRP 读 + 双通道交替 + FIFO）
 * -----------------------------------------------------------------------------
 * 板上 XADC 的两路模拟输入（EES-331 手册 §16，J5 排针）：
 *   J5-9/10  = ADC 辅助通道 11（AD11）→ FPGA 脚 A18 / A19 → DADDR = 0x1B
 *   J5-13/14 = ADC 辅助通道 6 （AD6 ）→ FPGA 脚 V13 / W13 → DADDR = 0x16
 *   量程 0–1 V，**超过 1.0 V 有损坏风险**（接信号源前必须分压并实测）。
 *
 * ★ 本模块**不写 XADC 配置寄存器**，理由很实在：
 *   XADC 的序列器配置（0x48/0x4A/0x4B 等）一旦写错，整颗 ADC 直接不转换，
 *   而上板之前无法验证 —— 那是最难查的一类错（"读回来的永远是 0"）。
 *   默认配置下 XADC 会连续扫描全部通道（片内温度/电压 + 辅助通道），
 *   读某个通道的 DRP 得到的永远是**该通道最近一次转换结果**。
 *   代价：每通道的有效新数据率 = 1 MSPS / 序列长度（约 17）≈ 59 kSPS。
 *   对数据记录仪（慢信号）完全够用；要更高再单独配置序列器。
 *
 * ★ POLL_HZ 决定的是**轮询**速率，不是转换速率：
 *   轮询快了只是重复读到同一个值，不会出错，只是浪费总线。
 *   这点必须写清楚 —— 否则软件里看到"相邻样本一模一样"会误判成 ADC 坏了。
 *
 * ★ 为什么 FIFO 放在 PL 而不是让 CPU 每次读 DRP：
 *   DRP 读有 DRDY 握手，CPU 逐次轮询会占满总线且抖动大；
 *   FIFO 让 CPU 按块取，采集节拍完全由硬件决定 —— 这正是"记录仪时基不抖"的来源。
 *
 * ★ 结构上有一条硬规矩：**一个寄存器只能在一个 always 块里被赋值**。
 *   第一版把 FIFO 写指针同时放在状态机和 FIFO 块里，两个 always 抢同一个 wp ——
 *   综合会报多驱动，仿真里表现为指针乱跳。现在状态机只产生"该写了"这个**条件**
 *   （do_wr 组合自 st），指针与计数全部交给下面的 FIFO 块。
 *
 * ★ 2026-11-29 v1 采集引擎（`ACQ_EN=1` 时启用；板级 board_top_ps_rec 传 1）
 *   ── 采样节拍：tick 仍是 `PERIOD = CLK_HZ/POLL_HZ` 拍一次。板级现在传
 *      `CLK_HZ=36_111_000`（PS FCLK_CLK0 实测值）/ `POLL_HZ=115_740`，
 *      整数除法 36_111_000/115_740 = **312** ⇒ fs = 36_111_000/312
 *      = 115,740.4 Sa/s（STAT 实测报 115740，与 SPEC I2 的 fclk/312 一致）。
 *      312 = 4（DCLK→ADCCLK）× 3（序列通道）× 26（ADCCLK/conv），见 SPEC H1。
 *      ★ 这里只改"多久轮询一次"，DRP 的 4 步状态机与 XADC 序列器配置一个字没动。
 *   ── `RATE_DIV` 抽取：抽点放在**转换结果 → FIFO 写**之间：第 1、1+R、1+2R…
 *      个转换结果进 FIFO，其余丢弃（不进 FIFO、不增 level），有效采样率 fs/R。
 *   ── `FRAME_NS` 帧边界：每收满 NS 个**真正入 FIFO 的样本**打一拍 `frame_stb`；
 *      边界样本本身照常写入，所以第 NS+1 个样本不会丢（FIFO 仍是环形）。
 *   ── `GCTL.RUN`：0 时真的不写 FIFO；转换照常跑，`sample_cnt` 照常涨。
 *   ── `GCTL.RESET`：单拍清 FIFO 指针/level/overflow/sample_cnt/帧计数。
 *   ── `sample_cnt`（idx40 ADC_CNT）从 v1 起按**真实转换次数**计（cap_now 一次 +1），
 *      与 RATE_DIV / RUN / FIFO 满无关 —— 固件读 idx40 的差分就是硬件实际采样率 fs。
 *      旧语义是"每写一次 FIFO +1"，RATE_DIV>1 时会把它报小 RATE 倍、FIFO 满时会停住。
 * ★ 2026-11-29 v1 触发闸门（`TRIG_GATE=1` 时启用；板级 board_top_ps_rec 传 1）
 *   ── 写闸门从 `run` 扩展成 `run && (!trig_en || trig_fired)`：
 *      · `trig_en=0`（默认）⇒ 与只有 RUN 的旧行为**逐拍一致**；
 *      · `trig_en=1` 且 `fired=0` ⇒ 一个样本都不进 FIFO，但 `sample_cnt`（ADC_CNT）
 *        仍按真实转换次数 +1（判据来源：固件读 idx40 的差分就知道 ADC 还在转）；
 *      · `fired` 是 trigger_unit 的粘滞位，由板级（TRIG_CTL.clear / GCTL.RESET /
 *        RUN 下降沿）送进它的 `clear`，本模块只消费它，不产生它。
 *   ── `TRIG_GATE=0`（默认）时把两个触发输入换成常数 ⇒ 不接这两根线的老 TB
 *      （tb_acq_engine / tb_xadc_sampler / tb_recorder）行为完全不变，也不会被
 *      悬空的 z 污染写闸门。
 *   ── 抽取相位 `rate_ph` 在闸门关着时**不推**：触发前的转换结果既不进 FIFO 也不
 *      吃掉抽取相位，触发后的第一个入选点仍按 R 的节拍来（与 RUN=0 的取舍一致）。
 * ★ `ACQ_EN=0`（默认）**完全保持 2026-11-28 之前的旧行为**：每个转换结果都写 FIFO。
 *   为什么留这个开关：`sim/tb_xadc_sampler.sv` / `sim/tb_recorder.sv` 不传新参数，
 *   它们验证的是"轮询/通道交替/FIFO 满与溢出"本身，不该被 v1 的抽取语义改红。
 *   板级（board_top_ps_rec）是唯一的 v1 实例，显式 `.ACQ_EN(1'b1)`。
 * ============================================================================= */
module xadc_sampler #(
    parameter int CLK_HZ  = 50_000_000,
    parameter int POLL_HZ = 200_000,
    parameter int FIFO_AW = 10,         // 1024 深 × 16 位 = 2 KB
    parameter bit ACQ_EN  = 1'b0,       // 0 = 旧行为（兼容老 TB）；1 = v1 采集引擎
    parameter bit TRIG_GATE = 1'b0      // 0 = 写闸门只有 RUN（兼容老 TB）；1 = 再与触发
) (
    input  logic        clk,
    input  logic        rst,

    input  logic        en,
    input  logic [6:0]  ch0,
    input  logic [6:0]  ch1,
    input  logic        ch1_en,

    /* ---- XADC DRP ---- */
    output logic [6:0]  daddr,
    output logic        den,
    output logic        dwe,
    output logic [15:0] di,
    input  logic [15:0] do_,
    input  logic        drdy,

    /* ---- FIFO 读出侧 ---- */
    input  logic        rd_en,
    input  logic        clr_ovf,
    output logic [15:0] rd_data,
    output logic [FIFO_AW:0] level,
    output logic        full,
    output logic        overflow,
    output logic [31:0] sample_cnt,

    /* ---- 最新一次转换结果（独立于 FIFO）----
     * ★ 为什么需要它：FIFO 一旦满了就不再写入，rd_data(=队头) 会**永远停在**
     *   第一次填满时的内容。调试阶段（软件还没跑、只能靠 JTAG 看）就完全看不到
     *   "现在输入是什么电压"。这一路每转换一次就更新，直接反映当前值。
     *   软件正常工作时仍然读写 FIFO，两者互不影响。 */
    output logic [15:0] last_data,

    /* 每拿到一次新转换结果给一拍（给 trigger_unit 用：触发判定必须踩在样本节拍上） */
    output logic        sample_stb,

    /* ---- v1 采集引擎（ACQ_EN=0 时以下输入全部被忽略、输出无意义）----
     * 控制全部来自 rec_mmio 的 idx47..50；抽点/写闸门/帧边界都做在这颗模块里，
     * 因为 FIFO 就在这里 —— 把 FIFO 搬出去反而多一层握手，还容易踩"一个寄存器
     * 两个 always 抢着赋值"的老坑。 */
    input  logic        run,            // GCTL.RUN：0 = 停止写 FIFO（转换不停）
    input  logic [8:0]  rate_div,       // idx48 RATE_DIV：1..256，写 0 当 1
    input  logic [10:0] frame_ns,       // idx49 FRAME_NS：16..1024（这里再钳一次）
    input  logic        acq_reset,      // GCTL.RESET 单拍：清 FIFO/计数/帧状态
    /* ---- v1 触发闸门（TRIG_GATE=1 时才生效，见文件头）---- */
    input  logic        trig_en,        // idx44 TRIG_CTL.bit0
    input  logic        trig_fired,     // trigger_unit.fired（粘滞，等 clear）
    output logic        frame_stb,      // 每收满 NS 个入队样本打一拍
    output logic [15:0] frame_cnt,      // 已完成的帧数（16 位回绕）
    output logic [10:0] frame_pos       // 当前帧已收样本数（0..NS-1）
);

    localparam int PERIOD = (CLK_HZ / POLL_HZ < 2) ? 2 : (CLK_HZ / POLL_HZ);
    localparam logic [FIFO_AW:0] DEPTH = (1 << FIFO_AW);

    /* ------------------------------ 轮询节拍 ------------------------------ */
    logic [15:0] ph;
    logic        tick;

    always_ff @(posedge clk) begin
        if (rst) begin
            ph   <= 16'd0;
            tick <= 1'b0;
        end else begin
            tick <= 1'b0;
            if (ph == (PERIOD - 1)) begin
                ph   <= 16'd0;
                tick <= en;
            end else begin
                ph <= ph + 16'd1;
            end
        end
    end

    /* ------------------------------ DRP 状态机 ------------------------------
     * IDLE → ISSUE（den 一拍）→ WAIT（等 drdy）→ CAP（数据已被 FIFO 块取走）
     * ---------------------------------------------------------------- */
    typedef enum logic [1:0] { S_IDLE, S_ISSUE, S_WAIT, S_CAP } st_t;
    st_t         st;
    logic        ch_sel;
    logic [15:0] rx;
    logic [ 7:0] wdog;

    assign dwe = 1'b0;
    assign di  = 16'h0000;

    /* 状态机只做"该不该写"这个决定，不碰指针 */
    wire cap_now = (st == S_CAP);            // 本拍刚拿到一次转换结果

    /* ---------------------- v1 采集引擎：抽取 / RUN 闸门 / 帧边界 ----------------------
     * ★ 位置纪律：抽点与写闸门都放在**这里**（cap_now 之后、FIFO 之前）。
     *   上面的 DRP 状态机与 XADC 序列器一波不动 ⇒ 采样节拍永远是 312 拍；
     *   RATE_DIV 只决定"哪些转换结果进 FIFO"，不改 ADC 的转换率。
     * ★ ACQ_EN=0 时把控制输入换成常数，老 TB 的行为与改前逐拍相同。
     * ---------------------------------------------------------------------------- */
    wire [8:0]  rate_div_i = ACQ_EN ? rate_div  : 9'd1;
    wire [10:0] frame_ns_i = ACQ_EN ? frame_ns  : 11'd1024;
    wire        acq_run    = ACQ_EN ? run       : 1'b1;   // 1 = 允许写
    wire        acq_rst    = ACQ_EN ? acq_reset : 1'b0;   // 单拍清空

    /* 触发闸门（见文件头「v1 触发闸门」）：
     *   TRIG_GATE=0 ⇒ 恒 1，写闸门只剩 RUN，与改前逐拍一致；
     *   TRIG_GATE=1 ⇒ !trig_en || trig_fired。
     * 参数为 0 时三元式选常数分支，老 TB 上悬空的 trig_*（z）不会污染 do_wr。 */
    wire        trig_ok    = (TRIG_GATE && ACQ_EN) ? (!trig_en || trig_fired) : 1'b1;

    wire [8:0]  rate_n = (rate_div_i == 9'd0)  ? 9'd1   :
                         (rate_div_i > 9'd256) ? 9'd256 : rate_div_i;
    wire [10:0] ns_n   = (frame_ns_i < 11'd16)   ? 11'd16   :
                         (frame_ns_i > 11'd1024) ? 11'd1024 : frame_ns_i;

    /* 抽取相位：0 = 本拍的转换结果入选。每来一次转换结果，要么"写并重装 R-1"，
     * 要么"跳过并减 1"。R=1 时永远为 0（每个转换结果都进 FIFO）。
     * 相位在 GCTL.RESET 时归零；RUN=0 时**不推**（停了就不该偷偷吃掉抽取相位），
     * 这样 RUN 恢复后的第一个入选点仍按 R 的节拍来。 */
    logic [8:0] rate_ph;
    wire        dec_sel = !ACQ_EN || (rate_ph == 9'd0);

    always_ff @(posedge clk) begin
        if (rst || acq_rst) begin
            rate_ph <= 9'd0;
        end else if (cap_now && acq_run && trig_ok) begin
            rate_ph <= dec_sel ? (rate_n - 9'd1) : (rate_ph - 9'd1);
        end
    end

    wire do_wr  = cap_now && dec_sel && acq_run && trig_ok && !full;   // 真的写进 FIFO
    wire wr_ovf = cap_now && dec_sel && acq_run && trig_ok &&  full;   // 想写但满了 —— 溢出就是这么丢的

    /* 帧边界：只在"样本真的进了 FIFO"时推进，所以 RATE_DIV / FIFO 满 / RUN=0
     * 都不会让帧长和实际收到的点数对不上。边界那个样本本身照常写入
     * （do_wr 与 frame_stb 同拍），因此 FIFO 里的样本一个不少。 */
    always_ff @(posedge clk) begin
        if (rst || acq_rst) begin
            frame_pos <= 11'd0;
            frame_cnt <= 16'd0;
            frame_stb <= 1'b0;
        end else begin
            frame_stb <= 1'b0;                       // 默认单拍
            if (do_wr) begin
                if (frame_pos == (ns_n - 11'd1)) begin
                    frame_pos <= 11'd0;
                    frame_cnt <= frame_cnt + 16'd1;
                    frame_stb <= 1'b1;               // 第 NS 个样本处打一拍
                end else begin
                    frame_pos <= frame_pos + 11'd1;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            st     <= S_IDLE;
            daddr  <= 7'h16;
            den    <= 1'b0;
            ch_sel <= 1'b0;
            rx     <= 16'd0;
            wdog   <= 8'd0;
        end else begin
            den <= 1'b0;

            case (st)
                S_IDLE: begin
                    wdog <= 8'd0;
                    if (tick) begin
                        daddr <= ch_sel ? ch1 : ch0;
                        den   <= 1'b1;
                        st    <= S_ISSUE;
                    end
                end

                S_ISSUE: st <= S_WAIT;

                S_WAIT: begin
                    if (drdy) begin
                        rx <= do_;
                        st <= S_CAP;
                    end else if (wdog == 8'hFF) begin
                        /* 看门狗：DRP 没回应也要往前走，不能把整条链路卡死。
                         * 256 拍 = 5.12 us @50MHz，远大于 DRP 的 2~3 拍延迟。 */
                        st <= S_IDLE;
                    end else begin
                        wdog <= wdog + 8'd1;
                    end
                end

                S_CAP: begin
                    ch_sel <= ch1_en ? ~ch_sel : 1'b0;
                    st     <= S_IDLE;
                end

                default: st <= S_IDLE;
            endcase
        end
    end

    /* ------------------------------ FIFO ------------------------------
     * 环形缓冲 + 显式计数。level 直接就是软件要的"现在能取多少样本"。
     * ---------------------------------------------------------------- */
    logic [15:0] mem [0:(1 << FIFO_AW) - 1];
    logic [FIFO_AW-1:0] wp, rp;
    logic [FIFO_AW:0]   cnt;

    logic do_rd;
    assign do_rd = rd_en && (cnt != '0);

    assign sample_stb = cap_now;
    assign full    = (cnt == DEPTH);
    assign level   = cnt;
    assign rd_data = mem[rp];

    always_ff @(posedge clk) begin
        if (rst) begin
            wp         <= '0;
            rp         <= '0;
            cnt        <= '0;
            overflow   <= 1'b0;
            sample_cnt <= 32'd0;
            last_data  <= 16'd0;
        end else if (acq_rst) begin
            /* GCTL.RESET：清 FIFO 指针/level/溢出/ADC_CNT。
             * ★ mem 不清：它不参与"空/非空"判定（level 才是判据），
             *   也绝不能为了清内容去动 RAM 的推断模板（[Synth 8-7186] 的坑）。 */
            wp         <= '0;
            rp         <= '0;
            cnt        <= '0;
            overflow   <= 1'b0;
            sample_cnt <= 32'd0;
        end else begin
            if (cap_now) last_data <= rx;    // 最新值，与 FIFO 是否满无关

            /* ★ ADC_CNT(idx40) 按**真实转换次数**计：cap_now 一次 +1，
             *   与 RATE_DIV / RUN / FIFO 满都无关。固件读 idx40 的差分
             *   就是硬件实际转换率（fclk/312），这正是 STAT fshw= 的判据。
             *   旧写法（只在 do_wr 里 +1）在 RATE_DIV>1 时会把实测速率报小
             *   RATE 倍，FIFO 满时还会停住（老上板症状"adc_cnt 卡在 1024"）。 */
            if (cap_now) sample_cnt <= sample_cnt + 32'd1;

            if (do_wr) begin
                mem[wp]    <= rx;
                wp         <= wp + 1'b1;
            end
            if (do_rd) rp <= rp + 1'b1;

            /* 计数：同拍读写各不改变总数 */
            case ({do_wr, do_rd})
                2'b10:   cnt <= cnt + 1'b1;
                2'b01:   cnt <= cnt - 1'b1;
                default: ;
            endcase

            if (wr_ovf)                     overflow <= 1'b1;
            if (clr_ovf)                    overflow <= 1'b0;
        end
    end

endmodule
