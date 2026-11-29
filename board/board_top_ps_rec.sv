`timescale 1ns / 1ps

/* =============================================================================
 * board/board_top_ps_rec.sv -- S5：把**记录仪的 MMIO** 挂到 Zynq PS 的 AXI 上
 * -----------------------------------------------------------------------------
 * 目的：让 A9（ARM）能通过 AXI 读记录仪的寄存器/FIFO —— 这是"ARM 排空 + CSV"的
 *       硬件前提。现有的 `board_top_ps` 只把 **DRAM** 挂出去，MMIO 还在 CPU 私有总线上，
 *       ARM 看不见（原因见 docs/记录仪_HDMI_方案.md §31）。
 *
 * 结构：
 *     PS7 M_AXI_GP0 ──┬─ axi_interconnect M00 ─> s_axil_*       ─> board_top(AXIL_EN=1) ─> DRAM
 *                     └─ axi_interconnect M01 ─> s_axil_mmio_*  ─> axil_slave ─> rec_mmio
 *
 * 两个关键取舍（都为了"先跑通、可验证"）：
 *   1. **CPU 不进这个回路**：board_top 用 EXT_MMIO=0，记录仪寄存器只由 PS 访问，
 *      避免"CPU 和 PS 同时写同一个寄存器"的仲裁问题。IROM 里放 v18 的小程序（prog.hex），
 *      IROM_BOOT=0，CPU 跑它自己的演示，不影响 AXI。
 *   2. **ADC 用真 XADC**（片内温度通道），不占模拟引脚、不需要 DMA。
 *      假 DRP（方波码值）留在 `ifdef REC_FAKE_DRP 后面，默认不定义。
 *
 * 时钟/复位（**S5 的硬约束**）：fclk 与 periph_resetn 都来自 PS。
 *   必须先让 PS 把 FCLK0 打开、把 peripheral_aresetn 释放，ARM 才能访问 —— 否则
 *   从端不出响应。axil_slave 现在有 64 拍超时保护（回 SLVERR），不会再锁死 PS 互连。
 *
 * ★ 2026-11-29 采样率修正：`CLK_HZ/POLL_HZ` 现在按 **PS 实测 fclk = 36,111,000 Hz**
 *   来算，并且整数除法必须正好是 312：
 *       36_111_000 / 115_740 = 312（余 120，整数除法 = 312）
 *   ⇒ 采样节拍 = 312 拍 = SPEC H1 的 4(DCLK→ADCCLK) × 3(序列通道) × 26(conv/ADCCLK)，
 *     fs = 36_111_000/312 = 115,740.4 Sa/s ⇒ `STAT fshw=` 应为 115740。
 *   旧值 50_000_000/200_000 = 250 拍 ⇒ 真板上实际写 FIFO 是 ~144.4 kHz（fclk=36.111M），
 *   比 115.74 kHz 快 25%，这就是固件判 `fsbad=1` 的根因。
 *   ★ `board/board_top.sv` 的 CLK_HZ 默认值**不动**（仍是 50 MHz ——
 *     tb_board_top_uart / tb_console / tb_boot / tb_irq / tb_clint 都依赖它）；
 *     36.111 MHz 只从这里传下去，且**只影响采样器分频**，不影响 board_top 内部。
 * ============================================================================= */
module board_top_ps_rec #(
    parameter IROM_WORDS = 16384,
    parameter DRAM_WORDS = 32768,
    parameter IROM_INIT  = "prog.hex",
    parameter IROM_BOOT  = 0,
    parameter int CLK_HZ  = 36_111_000,   // = PS FCLK_CLK0 实测值（JTAG 启动档）
    parameter int POLL_HZ = 115_740       // = CLK_HZ/312（整数除法正好 312）
) (
    input  logic        fclk,             // PS FCLK_CLK0（XDC 按 36.36 MHz 约束；实测 36.111 MHz）
    input  logic        periph_resetn,    // PS peripheral_aresetn

    input  logic        uart_rx,
    output logic        uart_tx,
    output logic [6:0]  led,
    output logic        irq_ps,

    // ---------------- AXI4-Lite 从口 0：DRAM（接 board_top 的存储口） ----------------
    input  logic [31:0] s_axil_awaddr,
    input  logic [2:0]  s_axil_awprot,
    input  logic        s_axil_awvalid,
    output logic        s_axil_awready,
    input  logic [31:0] s_axil_wdata,
    input  logic [3:0]  s_axil_wstrb,
    input  logic        s_axil_wvalid,
    output logic        s_axil_wready,
    output logic [1:0]  s_axil_bresp,
    output logic        s_axil_bvalid,
    input  logic        s_axil_bready,
    input  logic [31:0] s_axil_araddr,
    input  logic [2:0]  s_axil_arprot,
    input  logic        s_axil_arvalid,
    output logic        s_axil_arready,
    output logic [31:0] s_axil_rdata,
    output logic [1:0]  s_axil_rresp,
    output logic        s_axil_rvalid,
    input  logic        s_axil_rready,

    // ---------------- AXI4-Lite 从口 1：记录仪 MMIO（rec_mmio 的寄存器） ----------------
    input  logic [31:0] s_axil_mmio_awaddr,
    input  logic [2:0]  s_axil_mmio_awprot,
    input  logic        s_axil_mmio_awvalid,
    output logic        s_axil_mmio_awready,
    input  logic [31:0] s_axil_mmio_wdata,
    input  logic [3:0]  s_axil_mmio_wstrb,
    input  logic        s_axil_mmio_wvalid,
    output logic        s_axil_mmio_wready,
    output logic [1:0]  s_axil_mmio_bresp,
    output logic        s_axil_mmio_bvalid,
    input  logic        s_axil_mmio_bready,
    input  logic [31:0] s_axil_mmio_araddr,
    input  logic [2:0]  s_axil_mmio_arprot,
    input  logic        s_axil_mmio_arvalid,
    output logic        s_axil_mmio_arready,
    output logic [31:0] s_axil_mmio_rdata,
    output logic [1:0]  s_axil_mmio_rresp,
    output logic        s_axil_mmio_rvalid,
    input  logic        s_axil_mmio_rready
);

    localparam int unsigned MMIO_IDX_W = 6;   // 只用低 6 位当寄存器索引（m_addr[7:2]）

    logic rst;
    assign rst = ~periph_resetn;

    /* ================= 1. SoC 本体（CPU + IROM/DRAM + DRAM 的 AXI 从口） ================= */
    logic        ext_we;
    logic [5:0]  ext_idx;
    logic [31:0] ext_wdata;
    logic [31:0] ext_rdata;

    board_top #(
        .IROM_WORDS (IROM_WORDS),
        .DRAM_WORDS (DRAM_WORDS),
        .IROM_INIT  (IROM_INIT),
        .IROM_BOOT  (IROM_BOOT),
        .AXIL_EN    (1),        // 打开 DRAM 的 AXI 从口
        .EXT_MMIO   (0)         // ★ 记录仪寄存器不从 CPU 侧走（见文件头取舍 1）
    ) u_top (
        .sys_clk   (fclk),
        .btn_rst_n (periph_resetn),
        .uart_rx   (uart_rx),
        .uart_tx   (uart_tx),
        .led       (led),
        .irq_ps    (irq_ps),

        .axil_aclk    (fclk),
        .axil_aresetn (periph_resetn),
        .s_axil_awaddr (s_axil_awaddr), .s_axil_awprot (s_axil_awprot),
        .s_axil_awvalid(s_axil_awvalid),.s_axil_awready(s_axil_awready),
        .s_axil_wdata  (s_axil_wdata),  .s_axil_wstrb (s_axil_wstrb),
        .s_axil_wvalid (s_axil_wvalid), .s_axil_wready(s_axil_wready),
        .s_axil_bresp  (s_axil_bresp),  .s_axil_bvalid(s_axil_bvalid),
        .s_axil_bready (s_axil_bready),
        .s_axil_araddr (s_axil_araddr), .s_axil_arprot (s_axil_arprot),
        .s_axil_arvalid(s_axil_arvalid),.s_axil_arready(s_axil_arready),
        .s_axil_rdata  (s_axil_rdata),  .s_axil_rresp (s_axil_rresp),
        .s_axil_rvalid (s_axil_rvalid), .s_axil_rready(s_axil_rready),

        .ext_we    (ext_we),
        .ext_idx   (ext_idx),
        .ext_wdata (ext_wdata),
        .ext_rdata (ext_rdata)
    );

    assign ext_rdata = 32'h0;   // EXT_MMIO=0 时 CPU 不读这段

    /* ================= 2. AXI-Lite → rec_mmio 的桥 ================= */
    logic [31:0] m_addr, m_wdata, m_rdata;
    logic        m_req, m_we, m_gnt, m_rvalid;
    logic [3:0]  m_wstrb;
    logic [31:0] mmio_rdata_comb;      // rec_mmio 的组合读数据

    axil_slave #(.GNT_TMO(64)) u_mmio_bridge (
        .aclk (fclk), .aresetn (periph_resetn),
        .s_axil_awaddr (s_axil_mmio_awaddr), .s_axil_awprot (s_axil_mmio_awprot),
        .s_axil_awvalid(s_axil_mmio_awvalid),.s_axil_awready(s_axil_mmio_awready),
        .s_axil_wdata  (s_axil_mmio_wdata),  .s_axil_wstrb (s_axil_mmio_wstrb),
        .s_axil_wvalid (s_axil_mmio_wvalid), .s_axil_wready(s_axil_mmio_wready),
        .s_axil_bresp  (s_axil_mmio_bresp),  .s_axil_bvalid(s_axil_mmio_bvalid),
        .s_axil_bready (s_axil_mmio_bready),
        .s_axil_araddr (s_axil_mmio_araddr), .s_axil_arprot (s_axil_mmio_arprot),
        .s_axil_arvalid(s_axil_mmio_arvalid),.s_axil_arready(s_axil_mmio_arready),
        .s_axil_rdata  (s_axil_mmio_rdata),  .s_axil_rresp (s_axil_mmio_rresp),
        .s_axil_rvalid (s_axil_mmio_rvalid), .s_axil_rready(s_axil_mmio_rready),
        .m_addr (m_addr), .m_req (m_req), .m_we (m_we),
        .m_wdata (m_wdata), .m_wstrb (m_wstrb),
        .m_gnt (m_gnt), .m_rvalid (m_rvalid), .m_rdata (m_rdata)
    );

    /* ---- 简单总线从端：rec_mmio（当拍收，读打一拍） ---- */
    logic        mmio_rvalid_q;
    logic [31:0] mmio_rdata_q;
    logic [5:0]  mmio_idx;

    assign mmio_idx = m_addr[7:2];
    assign m_gnt    = m_req;                 // rec_mmio 当拍就能收

    always_ff @(posedge fclk) begin
        if (rst) begin
            mmio_rvalid_q <= 1'b0;
            mmio_rdata_q  <= 32'h0;
        end else begin
            mmio_rvalid_q <= m_req & ~m_we;
            if (m_req & ~m_we) mmio_rdata_q <= mmio_rdata_comb;
        end
    end
    assign m_rvalid = mmio_rvalid_q;
    assign m_rdata  = mmio_rdata_q;

    /* ================= 3. 记录仪 MMIO + 采样（真 XADC） ================= */
    logic [15:0] adc_rd_data, adc_last;
    logic [10:0] adc_level;
    logic        adc_full, adc_ovf;
    logic [31:0] adc_cnt;
    logic        adc_en, adc_clr_ovf, adc_rd_en;
    logic [6:0]  adc_ch0, adc_ch1;
    logic        adc_ch1_en;

    /* v1 采集引擎边带：rec_mmio（idx47..50 的寄存器面）↔ xadc_sampler */
    logic        adc_run, adc_acq_reset;
    logic [8:0]  adc_rate_div;
    logic [10:0] adc_frame_ns;
    logic        adc_frame_stb;
    logic [15:0] adc_frame_cnt;
    logic [10:0] adc_frame_pos;

    /* ================= 3b. v1 触发闸门（2026-11-29） =================
     * 改前：trigger_unit 根本不在板级例化，rec_mmio 的 trig_fired/above/cnt 全钉 0，
     *       xadc_sampler 的写闸门只有 RUN ⇒ TRIG_CTL 写了等于没写，TRIG_ST 永远是 0。
     * 改后：
     *   trigger_unit 在**每个转换节拍**上判边沿/电平（sample_valid = 采样器的 cap_now
     *   打一拍，此时 adc_last 已是本次转换结果）；
     *   fired/above/cnt → rec_mmio（idx45/46 读真实值，idx50 ARM 也靠 fired 收尾）；
     *   trig_en/fired → xadc_sampler（TRIG_GATE=1：wr_en = run && (!trig_en || fired)）。
     * ★ fired 的清除 = TRIG_CTL.clear（单拍）| GCTL.RESET | RUN 下降沿：
     *   前两条是软件语义；RUN=0（STOP）也收回触发态，否则下次 RUN 一开闸门就自动开着，
     *   等于"上一轮的触发"漏到下一轮采集里。代价是 TRIG_CNT 跟着从 0 重新计 ——
     *   与 TRIG_CTL.clear 同一语义（trigger_unit 里 fired 与计数是同一条 clear）。
     * ================================================================= */
    logic [15:0] trig_th;
    logic [ 1:0] trig_mode;
    logic        trig_en, trig_clear;
    logic        trig_fired, trig_above;
    logic [31:0] trig_cnt;

    logic        adc_sample_stb;      // 采样器：每次转换结果一拍
    logic        adc_stb_q;           // 打一拍后 adc_last 已是本次结果
    logic        adc_run_q;

    wire         trig_run_fall = adc_run_q & ~adc_run;
    wire         trig_clr      = trig_clear | adc_acq_reset | trig_run_fall;

    always_ff @(posedge fclk) begin
        if (rst) begin
            adc_stb_q <= 1'b0;
            adc_run_q <= 1'b0;
        end else begin
            adc_stb_q <= adc_sample_stb;
            adc_run_q <= adc_run;
        end
    end

    trigger_unit #(.HOLDOFF(64)) u_trig (
        .clk          (fclk),
        .rst          (rst),
        .sample       (adc_last),
        .sample_valid (adc_stb_q),
        .threshold    (trig_th),
        .mode         (trig_mode),
        /* ★ RUN=0 时**不做触发判定**：ADC 转换在 STOP 之后照常跑，若不闸住，停机
         *   期间的一个边沿就会把 fired 置起来，下一次 RUN 一开闸门就直接写 ——
         *   看起来像"没触发就采了"。RUN 下降沿已经清过 fired，这里再从源头上挡住。 */
        .enable       (trig_en & adc_run),
        .clear        (trig_clr),
        .trig         (),
        .fired        (trig_fired),
        .trig_cnt     (trig_cnt),
        .last_sample  (),
        .above        (trig_above)
    );

    logic [6:0]  drp_daddr;
    logic        drp_den, drp_dwe;
    logic [15:0] drp_di, drp_do;
    logic        drp_drdy;

    rec_mmio u_rec (
        .clk (fclk), .rst (rst),
        .we (m_req & m_we), .idx (mmio_idx), .wdata (m_wdata),
        .rdata (mmio_rdata_comb),

        // I2C：本工程不接器件，全部钉住
        .h_scl_oe (), .h_sda_oe (), .h_sda_rd (1'b1),
        .a_scl_oe (), .a_sda_oe (), .a_sda_rd (1'b1),
        .f_h (16'h0000), .addr_h (7'h00),
        .id00_h (8'h00), .idf5_h (8'h00), .idf6_h (8'h00),
        .pd_h (1'b0), .h_busy (1'b0),
        .f_a (16'h0000), .addr_a (7'h00),
        .id00_a (8'h00), .idf5_a (8'h00), .idf6_a (8'h00),
        .pd_a (1'b0), .a_busy (1'b0),
        .health (8'h55),

        // 显示/DAC/文本：本工程不接，输出悬空
        .col_wr (), .col_col (), .col_min (), .col_max (),
        .col_wr_bank (1'b0), .disp_commit (),
        .text_we (), .text_addr (), .text_data (),
        .dac_wr (), .dac_data (),

        // ADC / FIFO
        .adc_en (adc_en), .adc_clr_ovf (adc_clr_ovf), .adc_rd_en (adc_rd_en),
        .adc_ch0 (adc_ch0), .adc_ch1 (adc_ch1), .adc_ch1_en (adc_ch1_en),
        .adc_rd_data (adc_rd_data), .adc_last (adc_last),
        .adc_level (adc_level), .adc_full (adc_full), .adc_ovf (adc_ovf),
        .adc_cnt (adc_cnt),

        // v1 采集引擎：idx47 PRE_DEPTH / idx48 RATE_DIV / idx49 FRAME_NS / idx50 GCTL
        .adc_run (adc_run), .adc_rate_div (adc_rate_div),
        .adc_frame_ns (adc_frame_ns), .adc_acq_reset (adc_acq_reset),
        .adc_frame_stb (adc_frame_stb),
        .adc_frame_cnt (adc_frame_cnt), .adc_frame_pos (adc_frame_pos),

        // 触发/测量：触发三根线接真 trigger_unit（见上面的「3b. v1 触发闸门」）
        .trig_th (trig_th), .trig_mode (trig_mode), .trig_en (trig_en), .trig_clear (trig_clear),
        .trig_fired (trig_fired), .trig_above (trig_above), .trig_cnt (trig_cnt),
        .meas_min (16'h0), .meas_max (16'h0), .meas_mean (16'h0), .meas_cnt (32'h0),

        // S2b 扫描器：PS 版不接（没有 DAC 自环），输入全钉 0，输出悬空
        .sweep_start (), .sweep_abort (),
        .sweep_ptr (), .sweep_settle (), .sweep_avg (),
        .sweep_busy (1'b0), .sweep_done (1'b0), .sweep_ndone (9'd0),
        .sweep_cur_code (8'd0), .sweep_rd_avg (16'd0), .sweep_rd_ok (1'b0),
        .dac_byte_eff (8'hFF)
    );

    xadc_sampler #(
        .CLK_HZ  (CLK_HZ),      // 36_111_000（PS 实测 fclk）
        .POLL_HZ (POLL_HZ),     // 115_740 ⇒ PERIOD = 312 拍 = fclk/312
        .FIFO_AW (10),
        /* ★ 打开 v1 采集引擎：RATE_DIV 抽取 / FRAME_NS 帧边界 /
         *   GCTL.RUN 写闸门 / GCTL.RESET 清空。老 TB 不传这个参数（默认 0），
         *   行为与 2026-11-28 的版本逐拍一致。 */
        .ACQ_EN  (1'b1),
        /* ★ 触发闸门（2026-11-29）：trig_en=0 时与只有 RUN 的旧行为逐拍一致；
         *   trig_en=1 时 wr_en = run && (!trig_en || trig_fired)。 */
        .TRIG_GATE (1'b1)
    ) u_adc (
        .clk (fclk), .rst (rst),
        /* ★★ 2026-11-19 23:20 修：**`.en` 这一根被漏掉了**。
         * 第一版方案 A 把 `.en (adc_en)` 连同行尾的 `.ch0/.ch1` 一起替换时丢掉了它，
         * 于是 `en` 悬空 = 0 → `tick` 永远不响 → 采样状态机卡在复位态 → 不产生 DRDY
         * → 一个样本都没有（上板表现：`adc_cnt` 起始就是 0，排空程序读回 DEADBEEF）。
         * 网络表证据：`u_xadc/DEN = <const0>`、`DADDR = 0x16`（正好是状态机的复位值）。
         * ★ 教训：改端口连接时**必须逐项对照原列表**，漏一根输入 Vivado 不报错。 */
        .en  (adc_en),
        /* ★ 2026-11-19 22:30「方案 A」：采样通道**强制读 0x00（片内温度）**。
         * 为什么不用 rec_mmio 给的 ch0 默认值 0x1B(AD11)：本版顶层的端口表里
         * **没有任何模拟脚**，加脚要重包 IP + 改 BD 连线 + XDC（那是方案 B）。
         * 方案 A 先在"不改一个端口"的前提下，把**真 ADC 转换**接进来 ——
         * 温度通道不依赖外部接线，读回来的 0xA1xx 是硅上真值，与原来假 DRP 的
         * 2016/2080 一眼可分。要外部模拟通道再做方案 B。 */
        .ch0 (7'h00), .ch1 (7'h00), .ch1_en (1'b0),
        .daddr (drp_daddr), .den (drp_den), .dwe (drp_dwe), .di (drp_di),
        .do_ (drp_do), .drdy (drp_drdy),
        .rd_en (adc_rd_en), .clr_ovf (adc_clr_ovf),
        .rd_data (adc_rd_data), .level (adc_level),
        .full (adc_full), .overflow (adc_ovf), .sample_cnt (adc_cnt),
        .last_data (adc_last), .sample_stb (adc_sample_stb),

        /* v1 采集引擎：配置来自 rec_mmio 的 idx47..50，状态回 idx54 */
        .run       (adc_run),
        .rate_div  (adc_rate_div),
        .frame_ns  (adc_frame_ns),
        .acq_reset (adc_acq_reset),
        /* v1 触发闸门：TRIG_CTL.en / trigger_unit.fired */
        .trig_en   (trig_en),
        .trig_fired(trig_fired),
        .frame_stb (adc_frame_stb),
        .frame_cnt (adc_frame_cnt),
        .frame_pos (adc_frame_pos)
    );

`ifdef REC_FAKE_DRP
    /* =====================================================================
     * 原「假 DRP」：3 拍后给数据，码值在 0x8000±0x200 之间方波跳（≈±32 码）
     * ---------------------------------------------------------------------
     * ★ 保留在 `ifdef 后面：S5 那批已归档的证据（drain_*.csv 里 2016/2080 的
     *   方波、游程 128）就是用这条路径产生的，要复现旧位流就定义 REC_FAKE_DRP。
     *   默认**不定义** ⇒ 走真 XADC。两者在同一份源码里，改的是宏不是文件。
     * ================================================================== */
    logic [2:0]  drp_dly;
    logic [7:0]  drp_sq;
    logic [15:0] drp_val;

    always_ff @(posedge fclk) begin
        if (rst) begin
            drp_dly  <= 3'd0;
            drp_sq   <= 8'd0;
            drp_do   <= 16'h8000;
            drp_drdy <= 1'b0;
        end else begin
            drp_drdy <= 1'b0;
            if (drp_den) begin
                drp_dly <= 3'd3;
            end else if (drp_dly != 3'd0) begin
                drp_dly <= drp_dly - 3'd1;
                if (drp_dly == 3'd1) begin
                    drp_drdy <= 1'b1;
                    drp_do   <= drp_val;
                    drp_sq   <= drp_sq + 8'd1;
                end
            end
        end
    end

    // 方波：低 128 个样本 -512，高 128 个样本 +512（XADC 结果左对齐，故左移 4 位）
    assign drp_val = drp_sq[7] ? (16'h8000 + 16'h0200) : (16'h8000 - 16'h0200);

`else
    /* =====================================================================
     * 「方案 A」真 XADC：只开**片内温度**通道，一个外部引脚都不占
     * ---------------------------------------------------------------------
     * 寄存器分工（UG480 表 4-1/4-2，与 board_top_rec.sv 一致）：
     *   41h SEQ[15:12]=0010 连续序列；42h = DCLK/4（fclk=50MHz → 12.5MHz，上限 26MHz）
     *   48h bit8 = 片内温度；49h = 0（不使能任何 VAUX）
     * VAUXP/VAUXN 全接 0：本版没有模拟脚，接 0 不会引入浮空。
     * ================================================================== */
    XADC #(
        .INIT_40 (16'h0000),
        .INIT_41 (16'h2EF0),
        .INIT_42 (16'h0400),
        .INIT_48 (16'h0100),
        .INIT_49 (16'h0000),
        .INIT_4A (16'h0000),
        .INIT_4B (16'h0000),
        .INIT_4C (16'h0000),
        .INIT_4D (16'h0000),
        .INIT_4E (16'h0000),
        .INIT_4F (16'h0000),
        .INIT_50 (16'hB5ED),
        .INIT_51 (16'h5999),
        .INIT_52 (16'hA147),
        .INIT_53 (16'hDD63),
        .INIT_54 (16'hA93A),
        .INIT_55 (16'h5111),
        .INIT_56 (16'h91E2),
        .INIT_57 (16'h0000),
        .SIM_DEVICE ("7SERIES"),
        .SIM_MONITOR_FILE ("design.txt")
    ) u_xadc (
        .CONVST      (1'b0),
        .CONVSTCLK   (1'b0),
        .DADDR       (drp_daddr),
        .DCLK        (fclk),
        .DEN         (drp_den),
        .DI          (drp_di),
        .DWE         (drp_dwe),
        .RESET       (rst),
        .VAUXN       (16'b0),
        .VAUXP       (16'b0),
        .ALM         (),
        .BUSY        (),
        .CHANNEL     (),
        .DO          (drp_do),
        .DRDY        (drp_drdy),
        .EOC         (),
        .EOS         (),
        .JTAGBUSY    (),
        .JTAGLOCKED  (),
        .JTAGMODIFIED(),
        .MUXADDR     (),
        .OT          ()
    );
`endif

    // 未使用的边带：rec_mmio 的通道选择在本版不生效（见上面的强制 0x00）
    wire _unused_drp = &{1'b0, drp_daddr, drp_dwe, drp_di, adc_ch0, adc_ch1, adc_ch1_en};

endmodule
