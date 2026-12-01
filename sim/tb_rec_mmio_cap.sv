`timescale 1ns / 1ps
// SPDX-License-Identifier: Apache-2.0

/* =============================================================================
 * sim/tb_rec_mmio_cap.sv — 离线验证 "CAP 取帧" 依赖的寄存器语义
 * -----------------------------------------------------------------------------
 * 被测（未改一行 RTL）：
 *   board/axil_slave.sv   AXI4-Lite 从口 → req/gnt 简单总线
 *   board/rec_mmio.sv     寄存器 file
 *   sim/acq_stub.sv       站在 xadc_sampler 位置上的 FIFO 桩（被测模块的输入源
 *                         就是这个桩，所以它属于"驱动"，不是被测）
 *
 * 为什么这样切：
 *   没板子时，"CAP 取到真实帧数据"整条链里唯一能离线判定的就是
 *   **PS 写/读这几个 idx 之后 RTL 到底怎么反应**。XADC/模拟前端/SD 卡都不能验，
 *   但"idx35 读两次是不是同一个值""写 0x2 会不会把 en 关掉"必须能验，
 *   因为这正是历史上两次把 ADC 弄停的坑（rec_mmio.sv:218-231）。
 *
 * 关键约束（照做，别"优化"）：
 *   1. AXI-Lite 主机 BFM **只走 PS 的真实时序**：先 AW 握手，撤掉 AWVALID 之后
 *      隔 1..3 拍才给 WVALID；读是 AR 握手 → 等 RVALID。
 *      **绝不"同拍给 AW+W"** —— 那正是 11-22 记过的假绿灯（axil_slave.sv:15-23）。
 *   2. 时钟 20 ns，复位低有效（aresetn）。所有激励在**下降沿**用非阻塞赋值给出，
 *      握手在**上升沿**采样，BFM 与被测不会抢同一拍。
 *   3. 不直接驱动被测模块内部信号。TB 只驱动 AXI-Lite 引脚 + rec_mmio 的
 *      采集侧输入（经由 acq_stub 的端口，桩自己的 tb_* 控制口）。
 *      读 rec_mmio 的输出口（adc_en / adc_ch0 ...）只用于**观察**，
 *      这和用示波器夹一根引脚是一回事。
 *   4. AXI-Lite → rec_mmio 的胶合逻辑**照抄 board_top_ps_rec.sv**（它不在编译
 *      文件列表里，但它是 CAP 通路的必经环节）：
 *          mmio_idx = m_addr[7:2];  m_gnt = m_req;
 *          mmio_rvalid_q <= m_req & ~m_we;  m_rdata = 寄存一拍
 *
 * 用例：
 *   T1 SYS_ID/SYS_VER : idx52 = 0x53434F50；idx53[7:0] = xdc 版本
 *   T2 ADC_CTL 的 H3  : 0x0 停 → 0x1 起 → **0x2 把 en 关掉** → 0x3 恢复
 *   T3 peek 不弹      : 读 idx35 两次相同；写 bit2 才前进（且不动 en）
 *   T4 ADC_CNT 单调   : 样本推进后 idx40 涨；写 clr 位**不清零**
 *   T5 写不破坏读     : 写 idx39 后读回 0（H5），但 idx40 仍在涨
 *   末尾另有一段 NOTE（不计入 pass/fail）：满 FIFO 的计数/最新值行为，
 *   以及 rec_capture.h 的 0x94/0x90 映射交叉验证。
 *
 * ★ 版本前提（重要）：board/rec_mmio.sv 与 board/xadc_sampler.sv 在 2026-11-29
 *   被另一个工作流改过（新增 idx47..50/54 采集引擎边带 adc_run/rate_div/
 *   frame_ns/acq_reset/frame_*，ADC_CNT 改为按转换次数计）。本 TB 按**该版**
 *   的端口与语义写：u_rec 显式接出那 7 根边带，acq_stub 按新版建模。
 *   若这两个文件的接口再变，本 TB 的端口表要同步。
 *
 * 编译/运行：
 *   iverilog -g2012 -o cap_tb.vvp sim/tb_rec_mmio_cap.sv sim/acq_stub.sv \
 *            board/rec_mmio.sv board/axil_slave.sv
 *   vvp cap_tb.vvp
 *
 * fail>0 时以 $fatal 退出（非 0），供 CI 判。
 * ============================================================================= */
module tb_rec_mmio_cap;

    localparam int          CLK_T     = 20;              // 20 ns
    localparam int          GNT_TMO   = 64;              // 必须与下面 DUT 参数一致
    localparam logic [31:0] MMIO_BASE = 32'h4001_0000;   // PS 侧映射基址（仅用于地址长得像真的）

    /* ============================ 时钟 / 复位 ============================ */
    logic aclk    = 1'b0;
    logic aresetn = 1'b0;                    // 低有效
    always #(CLK_T/2) aclk = ~aclk;

    wire rst = ~aresetn;                     // rec_mmio / 桩是高有效 rst

    /* ============================ AXI4-Lite 主机端 ============================ */
    logic [31:0] awaddr  = 32'h0;
    logic [2:0]  awprot  = 3'b000;
    logic        awvalid = 1'b0;
    logic        awready;

    logic [31:0] wdata   = 32'h0;
    logic [3:0]  wstrb   = 4'h0;
    logic        wvalid  = 1'b0;
    logic        wready;

    logic [1:0]  bresp;
    logic        bvalid;
    logic        bready  = 1'b0;

    logic [31:0] araddr  = 32'h0;
    logic [2:0]  arprot  = 3'b000;
    logic        arvalid = 1'b0;
    logic        arready;

    logic [31:0] rdata;
    logic [1:0]  rresp;
    logic        rvalid;
    logic        rready  = 1'b0;

    /* ============================ 简单总线 / 胶合 ============================ */
    logic [31:0] m_addr, m_wdata, m_rdata, mmio_rdata_comb, mmio_rdata_q;
    logic        m_req, m_we, m_gnt, m_rvalid;
    logic [3:0]  m_wstrb;
    logic        mmio_rvalid_q;
    logic [6:0]  mmio_idx;   // W3：6 → 7 位（与 rec_mmio 的 idx 端口对齐）

    axil_slave #(.GNT_TMO(GNT_TMO)) u_bridge (
        .aclk           (aclk),
        .aresetn        (aresetn),

        .s_axil_awaddr  (awaddr),
        .s_axil_awprot  (awprot),
        .s_axil_awvalid (awvalid),
        .s_axil_awready (awready),

        .s_axil_wdata   (wdata),
        .s_axil_wstrb   (wstrb),
        .s_axil_wvalid  (wvalid),
        .s_axil_wready  (wready),

        .s_axil_bresp   (bresp),
        .s_axil_bvalid  (bvalid),
        .s_axil_bready  (bready),

        .s_axil_araddr  (araddr),
        .s_axil_arprot  (arprot),
        .s_axil_arvalid (arvalid),
        .s_axil_arready (arready),

        .s_axil_rdata   (rdata),
        .s_axil_rresp   (rresp),
        .s_axil_rvalid  (rvalid),
        .s_axil_rready  (rready),

        .m_addr         (m_addr),
        .m_req          (m_req),
        .m_we           (m_we),
        .m_wdata        (m_wdata),
        .m_wstrb        (m_wstrb),
        .m_gnt          (m_gnt),
        .m_rvalid       (m_rvalid),
        .m_rdata        (m_rdata)
    );

    /* ---- 简单总线从端胶合：与 board_top_ps_rec.sv 的 "当拍收、读打一拍" 相同 ---- */
    assign mmio_idx = m_addr[8:2];
    assign m_gnt    = m_req;                    // rec_mmio 当拍就能收

    always_ff @(posedge aclk) begin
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

    /* ============================ 被测：rec_mmio ============================ */
    logic [15:0] adc_rd_data, adc_last;
    logic [10:0] adc_level;
    logic        adc_full, adc_ovf;
    logic [31:0] adc_cnt;
    logic        adc_en, adc_clr_ovf, adc_rd_en;
    logic [6:0]  adc_ch0, adc_ch1;
    logic        adc_ch1_en;
    /* v1 采集引擎（2026-11-29 起 rec_mmio 有这组边带；本 TB 让 RUN 默认跑，
     * RATE_DIV/FRAME_NS 不参与 CAP 的取帧寄存器语义，只接出来供观察） */
    logic        adc_run, adc_acq_reset;
    logic [8:0]  adc_rate_div;
    logic [10:0] adc_frame_ns;

    rec_mmio u_rec (
        .clk  (aclk),
        .rst  (rst),

        .we    (m_req & m_we),
        .idx   (mmio_idx),
        .wdata (m_wdata),
        .rdata (mmio_rdata_comb),

        /* v1 已删外设：输入钉 0，输出悬空（与 board_top_ps_rec 的接法同义） */
        .h_scl_oe (), .h_sda_oe (), .h_sda_rd (1'b0),
        .a_scl_oe (), .a_sda_oe (), .a_sda_rd (1'b0),
        .f_h (16'h0000), .addr_h (7'h00),
        .id00_h (8'h00), .idf5_h (8'h00), .idf6_h (8'h00),
        .pd_h (1'b0), .h_busy (1'b0),
        .f_a (16'h0000), .addr_a (7'h00),
        .id00_a (8'h00), .idf5_a (8'h00), .idf6_a (8'h00),
        .pd_a (1'b0), .a_busy (1'b0),
        .health (8'h55),

        .col_wr (), .col_col (), .col_min (), .col_max (),
        .col_wr_bank (1'b0), .disp_commit (),
        .text_we (), .text_addr (), .text_data (),
        .dac_wr (), .dac_data (),

        .adc_en      (adc_en),
        .adc_clr_ovf (adc_clr_ovf),
        .adc_rd_en   (adc_rd_en),
        .adc_ch0     (adc_ch0),
        .adc_ch1     (adc_ch1),
        .adc_ch1_en  (adc_ch1_en),
        .adc_rd_data (adc_rd_data),
        .adc_last    (adc_last),
        .adc_level   (adc_level),
        .adc_full    (adc_full),
        .adc_ovf     (adc_ovf),
        .adc_cnt     (adc_cnt),

        .adc_run       (adc_run),
        .adc_rate_div  (adc_rate_div),
        .adc_frame_ns  (adc_frame_ns),
        .adc_acq_reset (adc_acq_reset),
        .adc_frame_stb (1'b0),
        .adc_frame_cnt (16'h0),
        .adc_frame_pos (11'h0),

        .trig_th (), .trig_mode (), .trig_en (), .trig_clear (),
        .trig_fired (1'b0), .trig_above (1'b0), .trig_cnt (32'h0),
        .meas_min (16'h0), .meas_max (16'h0), .meas_mean (16'h0), .meas_cnt (32'h0),

        .sweep_start (), .sweep_abort (), .sweep_play (),
        .sweep_ptr (), .sweep_settle (), .sweep_avg (),
        .sweep_busy (1'b0), .sweep_done (1'b0), .sweep_ndone (9'd0),
        .sweep_cur_code (8'd0), .sweep_rd_avg (16'd0), .sweep_rd_ok (1'b0),
        .dac_byte_eff (8'hFF),
        .rv_rdata (32'h0)
    );

    /* ============================ 采集侧桩 ============================ */
    logic        tb_hold  = 1'b0;
    logic        tb_flush = 1'b0;
    logic        tb_push  = 1'b0;
    logic [15:0] tb_push_data = 16'h0;

    acq_stub #(
        .FIFO_AW  (10),
        .TICK_DIV (8)
    ) u_acq (
        .clk (aclk),
        .rst (rst),
        .en  (adc_en),
        .run (adc_run),
        .acq_reset (adc_acq_reset),
        .clr_ovf (adc_clr_ovf),
        .rd_en   (adc_rd_en),
        .rd_data (adc_rd_data),
        .level   (adc_level),
        .full    (adc_full),
        .overflow (adc_ovf),
        .sample_cnt (adc_cnt),
        .last_data  (adc_last),
        .tb_hold  (tb_hold),
        .tb_flush (tb_flush),
        .tb_push  (tb_push),
        .tb_push_data (tb_push_data)
    );

    /* ============================ 统计 / 监视 ============================ */
    integer npass = 0;
    integer nfail = 0;

    task automatic chk(input string name, input bit cond);
        begin
            if (cond) begin
                npass = npass + 1;
                $display("[PASS] %0s", name);
            end else begin
                nfail = nfail + 1;
                $display("[FAIL] %0s", name);
            end
        end
    endtask

    function automatic [31:0] addr_of(input [5:0] idx);
        addr_of = MMIO_BASE | {24'd0, idx, 2'b00};   // idx*4，宽度先补齐再拼
    endfunction

    // 全局周期数（只有 aresetn 有效后才数）
    integer cyc = 0;
    always @(posedge aclk) if (aresetn) cyc <= cyc + 1;

    // 监视 AW→W 的实际间隔：这是"PS 真实时序"的硬证据，最后打印
    integer aw_cyc  = -1;
    integer min_sep = 9999;
    integer max_sep = 0;
    integer nwr     = 0;
    integer nrd     = 0;

    always @(posedge aclk) begin
        if (aresetn) begin
            if (awvalid && awready) begin
                aw_cyc <= cyc;
            end
            if (wvalid && wready) begin
                nwr <= nwr + 1;
                if (aw_cyc >= 0) begin
                    if ((cyc - aw_cyc) < min_sep) min_sep <= cyc - aw_cyc;
                    if ((cyc - aw_cyc) > max_sep) max_sep <= cyc - aw_cyc;
                end
            end
            if (arvalid && arready) nrd <= nrd + 1;
        end
    end

    /* ============================ AXI-Lite BFM ============================
     * 写：AW 握手 → 撤 AWVALID → 隔 wgap(1..3) 拍再给 WVALID → 等 B
     * 读：AR 握手 → 撤 ARVALID → 等 RVALID → 收下才给 RREADY
     * 全部在下降沿改激励、上升沿采样。
     * ==================================================================== */
    integer wgap = 0;

    task automatic axil_write(input [5:0] idx, input [31:0] data,
                              output bit ok, output [1:0] resp);
        integer n, g;
        begin
            ok   = 1'b0;
            resp = 2'b11;

            wgap = wgap + 1;                 // 1,2,3,1,2,3,... 让每笔间隔都不同
            if (wgap > 3) wgap = 1;

            @(negedge aclk);
            awaddr  <= addr_of(idx);
            awprot  <= 3'b000;
            awvalid <= 1'b1;

            @(posedge aclk);
            n = 1;
            while (!awready && (n < 16)) begin @(posedge aclk); n = n + 1; end

            if (!awready) begin
                $display("      [BFM] t=%0t ERROR: AW not accepted (idx=%0d)", $time, idx);
                @(negedge aclk);
                awvalid <= 1'b0;
            end else begin
                @(negedge aclk);
                awvalid <= 1'b0;             // AW 先完成，这是 PS 的真实行为

                for (g = 0; g < wgap; g = g + 1) @(posedge aclk);

                @(negedge aclk);
                wdata  <= data;
                wstrb  <= 4'hF;
                wvalid <= 1'b1;

                @(posedge aclk);
                n = 1;
                while (!wready && (n < 16)) begin @(posedge aclk); n = n + 1; end

                if (!wready) begin
                    $display("      [BFM] t=%0t ERROR: W not accepted %0d cycles after AW (idx=%0d)",
                             $time, wgap, idx);
                    @(negedge aclk);
                    wvalid <= 1'b0;
                end else begin
                    @(negedge aclk);
                    wvalid <= 1'b0;
                    bready <= 1'b1;

                    @(posedge aclk);
                    n = 1;
                    while (!bvalid && (n < 64)) begin @(posedge aclk); n = n + 1; end

                    if (!bvalid) begin
                        $display("      [BFM] t=%0t ERROR: bvalid timeout (idx=%0d)", $time, idx);
                        @(negedge aclk);
                        bready <= 1'b0;
                    end else begin
                        ok   = 1'b1;
                        resp = bresp;
                        @(negedge aclk);
                        bready <= 1'b0;
                    end
                end
            end
        end
    endtask

    task automatic axil_read(input [5:0] idx,
                             output bit ok, output [31:0] data, output [1:0] resp);
        integer n;
        begin
            ok   = 1'b0;
            data = 32'hdead_beef;
            resp = 2'b11;

            @(negedge aclk);
            araddr  <= addr_of(idx);
            arprot  <= 3'b000;
            arvalid <= 1'b1;

            @(posedge aclk);
            n = 1;
            while (!arready && (n < 16)) begin @(posedge aclk); n = n + 1; end

            if (!arready) begin
                $display("      [BFM] t=%0t ERROR: AR not accepted (idx=%0d)", $time, idx);
                @(negedge aclk);
                arvalid <= 1'b0;
            end else begin
                @(negedge aclk);
                arvalid <= 1'b0;

                @(posedge aclk);
                n = 1;
                while (!rvalid && (n < 64)) begin @(posedge aclk); n = n + 1; end

                if (!rvalid) begin
                    $display("      [BFM] t=%0t ERROR: rvalid timeout (idx=%0d)", $time, idx);
                end else begin
                    ok   = 1'b1;
                    data = rdata;
                    resp = rresp;
                end

                @(negedge aclk);
                rready <= 1'b1;
                @(posedge aclk);
                @(negedge aclk);
                rready <= 1'b0;
            end
        end
    endtask

    // 桩的确定性操作：清空 / 塞样本 / 冻结
    task automatic stub_flush_now;
        begin
            @(negedge aclk);
            tb_flush <= 1'b1;
            @(negedge aclk);
            tb_flush <= 1'b0;
        end
    endtask

    task automatic stub_push(input [15:0] v);
        begin
            @(negedge aclk);
            tb_push_data <= v;
            tb_push      <= 1'b1;
            @(negedge aclk);
            tb_push      <= 1'b0;
        end
    endtask

    /* ============================ 主流程 ============================ */
    bit          ok1, ok2;
    logic [31:0] d1, d2, d3;
    logic [1:0]  rs1, rs2;

    bit          t1, t2, t3, t4, t5;
    bit          t2a, t2b, t2c, t2d;
    bit          t3_peek, t3_pop, t3_en;

    integer      lvl_a, lvl_b, lvl_c, lvl_d, lvl_e;
    integer      lvl4, lvl3, lvl2;

    logic [31:0] c0, c1, c2, c3, c4, c5;
    integer      i;

    initial begin
        $display("================================================================");
        $display(" tb_rec_mmio_cap : registers CAP depends on (axil_slave + rec_mmio)");
        $display(" clk = %0d ns, aresetn active-low, no board required", CLK_T);
        $display(" AXI-Lite BFM: AW first, W 1..3 cycles later (PS / protocol converter)");
        $display("================================================================");

        @(negedge aclk);
        aresetn <= 1'b1;
        repeat (4) @(posedge aclk);
        $display(" reset released at t=%0t ns; reset defaults: adc_en=%0b adc_run=%0b rate_div=%0d frame_ns=%0d",
                 $time, adc_en, adc_run, adc_rate_div, adc_frame_ns);

        /* ===================== T1 : SYS_ID / SYS_VER ===================== */
        $display("-- T1: read idx52(0xD0) SYS_ID and idx53(0xD4) SYS_VER --");

        axil_read(52, ok1, d1, rs1);
        axil_read(53, ok2, d2, rs2);

        $display("      idx52 (0x%02h) = 0x%08h   expect 0x53434F50 (\"SCOP\")", 8'hD0, d1);
        $display("      idx53 (0x%02h) = 0x%08h   fw=%0d.%0d bit=b%0d xdc=v%0d",
                 8'hD4, d2, d2[31:24], d2[23:16], d2[15:8], d2[7:0]);
        if (!(ok1 && ok2)) $display("      [sub-FAIL] AXI read did not complete");
        if (rs1 !== 2'b00 || rs2 !== 2'b00) $display("      [sub-FAIL] rresp != OKAY (%0b/%0b)", rs1, rs2);

        t1 = ok1 && ok2 && (rs1 === 2'b00) && (rs2 === 2'b00) &&
             (d1 === 32'h5343_4F50) && (d2[7:0] === 8'h01);
        if (!t1) begin
            if (d1 !== 32'h5343_4F50) $display("      [sub-FAIL] SYS_ID mismatch");
            if (d2[7:0] !== 8'h01)    $display("      [sub-FAIL] xdc_ver = %0d, expect 1", d2[7:0]);
        end
        chk("T1 SYS_ID=0x53434F50 / SYS_VER[7:0]=xdc v1", t1);

        /* ============ T2 : ADC_CTL 的 H3 地雷（0x2 会关 ADC） ============ */
        $display("-- T2: ADC_CTL idx38: 0x0 -> 0x1 -> 0x2 (H3!) -> 0x3 --");

        // (a) 先关 en 并清空 FIFO，证明 en=0 时真的不产样本
        axil_write(38, 32'h0, ok1, rs1);
        stub_flush_now();
        repeat (16) @(posedge aclk);
        axil_read(37, ok2, d1, rs2);
        lvl_a = d1[10:0];
        t2a = ok1 && ok2 && (adc_en === 1'b0) && (lvl_a == 0);
        $display("      after write 0x0 : adc_en=%0b level=%0d (waiting 16 cycles, no growth)",
                 adc_en, lvl_a);

        // (b) 写 0x1 → en 起，level 开始涨
        axil_write(38, 32'h1, ok1, rs1);
        repeat (24) @(posedge aclk);
        axil_read(37, ok2, d1, rs2);
        lvl_b = d1[10:0];
        t2b = ok1 && ok2 && (adc_en === 1'b1) && (lvl_b > 0);
        $display("      after write 0x1 : adc_en=%0b level %0d -> %0d (rising)",
                 adc_en, lvl_a, lvl_b);

        // (c) 写 0x2 → 这就是 H3：bit0=0 且 bit2=0，en 被写成 0，ADC 停
        axil_write(38, 32'h2, ok1, rs1);
        axil_read(37, ok2, d1, rs2);
        lvl_c = d1[10:0];
        repeat (24) @(posedge aclk);
        axil_read(37, ok2, d1, rs2);
        lvl_d = d1[10:0];
        t2c = ok1 && ok2 && (adc_en === 1'b0) && (lvl_d == lvl_c);
        $display("      after write 0x2 : adc_en=%0b level=%0d, 24 cycles later level=%0d  <-- H3",
                 adc_en, lvl_c, lvl_d);

        // (d) 写 0x3（en|clr_ovf）→ 恢复并使能
        axil_write(38, 32'h3, ok1, rs1);
        repeat (24) @(posedge aclk);
        axil_read(37, ok2, d1, rs2);
        lvl_e = d1[10:0];
        t2d = ok1 && ok2 && (adc_en === 1'b1) && (lvl_e > lvl_d);
        $display("      after write 0x3 : adc_en=%0b level %0d -> %0d (recovered)",
                 adc_en, lvl_d, lvl_e);

        t2 = t2a && t2b && t2c && t2d;
        if (!t2) $display("      [sub-FAIL] a=%0b b=%0b c=%0b d=%0b", t2a, t2b, t2c, t2d);
        chk("T2 ADC_CTL: 0x1 enables, 0x2 kills en (H3), 0x3 restores", t2);

        /* ============ T3 : peek 不弹；bit2 才弹，且不动 en ============ */
        $display("-- T3: idx35 twice = same sample; POP via idx38 bit2 -> next sample --");

        @(negedge aclk);
        tb_hold <= 1'b1;                        // 冻结转换，但 en 保持 1
        axil_write(38, 32'h3, ok1, rs1);        // en=1 + clr_ovf；bit2=0 时 en 会被写
        stub_flush_now();

        // 造一个确定的 4 样本序列（左对齐 12 位值的样式）
        stub_push(16'h0AA0);
        stub_push(16'h0BB0);
        stub_push(16'h0CC0);
        stub_push(16'h0DD0);

        axil_read(37, ok1, d1, rs1);
        lvl4 = d1[10:0];
        axil_read(35, ok1, d1, rs1);            // 第一次窥视
        axil_read(35, ok2, d2, rs2);            // 第二次窥视
        axil_read(37, ok2, d3, rs2);
        lvl3 = d3[10:0];
        $display("      preload 0x0AA0 0x0BB0 0x0CC0 0x0DD0 -> level=%0d", lvl4);
        $display("      idx35 read #1 = 0x%04h, read #2 = 0x%04h, level after 2 reads = %0d",
                 d1, d2, lvl3);

        t3_peek = (lvl4 == 4) && (d1 === 16'h0AA0) && (d2 === 16'h0AA0) && (lvl3 == 4);

        // 写 0x4（只有 bit2）→ 弹一个，en 不许被改
        axil_write(38, 32'h4, ok1, rs1);
        axil_read(35, ok2, d2, rs2);
        axil_read(37, ok2, d3, rs2);
        lvl3 = d3[10:0];
        $display("      after write 0x4 : next idx35 = 0x%04h, level=%0d, adc_en=%0b",
                 d2, lvl3, adc_en);
        t3_pop = (d2 === 16'h0BB0) && (lvl3 == 3) && (adc_en === 1'b1);

        // 写 0x5（en|pop）→ 再弹一个，en 保持 1
        axil_write(38, 32'h5, ok1, rs1);
        axil_read(35, ok2, d2, rs2);
        axil_read(37, ok2, d3, rs2);
        lvl2 = d3[10:0];
        $display("      after write 0x5 : next idx35 = 0x%04h, level=%0d, adc_en=%0b",
                 d2, lvl2, adc_en);
        t3_en = (d2 === 16'h0CC0) && (lvl2 == 2) && (adc_en === 1'b1);

        t3 = t3_peek && t3_pop && t3_en;
        if (!t3) $display("      [sub-FAIL] peek=%0b pop=%0b en=%0b",
                          t3_peek, t3_pop, t3_en);
        chk("T3 idx35 peek does not pop; idx38 bit2 pops and preserves en", t3);

        @(negedge aclk);
        tb_hold <= 1'b0;                        // 恢复自由采样

        /* ============ T4 : ADC_CNT 单调；clr 位不清零 ============ */
        $display("-- T4: idx40 ADC_CNT rises while samples advance; clr bit does not clear it --");

        axil_read(40, ok1, c0, rs1);
        repeat (400) @(posedge aclk);
        axil_read(40, ok2, c1, rs2);
        $display("      idx40: %0d -> %0d after 400 cycles", c0, c1);

        // 写 0x3 = en|clr_ovf（= 固件 adc_prepare，scope_v1.c:991）
        axil_write(38, 32'h3, ok1, rs1);
        axil_read(40, ok2, c2, rs2);
        repeat (400) @(posedge aclk);
        axil_read(40, ok2, c3, rs2);
        $display("      after write 0x3 (en|clr): %0d -> %0d (not cleared; only rst / GCTL.RESET do)", c2, c3);

        // RTL 依据（2026-11-29 版 xadc_sampler.sv）：sample_cnt 在 rst(:267) 与
        //           acq_rst=GCTL.RESET(:277) 里清零；clr_ovf 只清 overflow(:302)。
        //           所以这里断言"clr 位不清零"是**按实现**判定，不是按期望。
        t4 = ok1 && ok2 && (c1 > c0) && (c2 >= c1) && (c3 > c2);
        if (!(c1 > c0))  $display("      [sub-FAIL] ADC_CNT did not rise");
        if (!(c2 >= c1)) $display("      [sub-FAIL] ADC_CNT was cleared by clr bit (c1=%0d c2=%0d)", c1, c2);
        if (!(c3 > c2))  $display("      [sub-FAIL] ADC_CNT stopped after clr");
        chk("T4 ADC_CNT monotonic; idx38 clr bit does NOT clear it", t4);

        /* ============ T5 : 写不破坏读（H5 无读回），ADC_CNT 仍在涨 ============ */
        $display("-- T5: write idx39 ADC_CH, read back must be 0 (H5); idx40 keeps rising --");

        axil_read(40, ok1, c4, rs1);
        axil_write(39, 32'h0000_9B16, ok1, rs1);   // ch1_en=1 ch1=0x1B ch0=0x16
        axil_read(39, ok2, d1, rs2);
        $display("      write idx39 = 0x00009B16, read idx39 = 0x%08h (H5: no readback)", d1);
        $display("      pins after write: ch0=0x%02h ch1=0x%02h ch1_en=%0b",
                 adc_ch0, adc_ch1, adc_ch1_en);
        repeat (400) @(posedge aclk);
        axil_read(40, ok2, c5, rs2);
        $display("      idx40 during T5: %0d -> %0d", c4, c5);

        t5 = ok1 && ok2 && (d1 === 32'h0) &&
             (adc_ch0 === 7'h16) && (adc_ch1 === 7'h1B) && (adc_ch1_en === 1'b1) &&
             (c5 > c4);
        if (d1 !== 32'h0)            $display("      [sub-FAIL] idx39 readback is not 0 (H5 violated)");
        if (adc_ch0 !== 7'h16)       $display("      [sub-FAIL] write did not reach the ADC_CH pins");
        if (!(c5 > c4))              $display("      [sub-FAIL] ADC_CNT stopped after the write");
        chk("T5 write idx39 has no readback (H5) but ADC_CNT keeps rising", t5);

        /* ===================== NOTE（不计入 pass/fail） =====================
         * 两件事值得在 CAP 之外留个证据：
         *  1) 满 FIFO 时 ADC_CNT 仍按"转换次数"涨、ADC_LAST 仍在动
         *     （2026-11-29 版 xadc_sampler.sv:281-286 把计数从 do_wr 挪到了
         *      cap_now；旧版满时停在 1024，正是板上那条老症状）。
         *     本桩跟的是新版语义。
         *  2) rec_capture.h:28 把 0x94 当状态口、:32 又用 bit2 判"有数据"，
         *     但 RTL 里 0x94 是 ADC_LVL([10:0] 深度)，0x90 的 bit2 才是"有数据"。
         *     level=1024 时 1024 & 4 == 0 —— 满的 FIFO 在它眼里是"空"。
         *     （CAP 走的 scope_v1.c 用的是 idx36/0x90，不受影响；见报告。） */
        $display("-- NOTE (informational, not a pass/fail case): counter + register-map cross-check --");

        axil_write(38, 32'h0, ok1, rs1);       // 关 en
        stub_flush_now();
        @(negedge aclk);
        tb_push <= 1'b1;                       // 每拍塞一个，连塞 1024 个 = 满
        for (i = 0; i < 1024; i = i + 1) begin
            tb_push_data <= i;
            @(negedge aclk);
        end
        tb_push <= 1'b0;

        axil_read(37, ok1, d1, rs1);
        axil_read(40, ok1, c0, rs1);
        axil_read(41, ok1, d2, rs1);

        axil_write(38, 32'h3, ok1, rs1);       // 重新使能：满着，样本进不了 FIFO
        repeat (200) @(posedge aclk);
        axil_read(40, ok1, c1, rs1);
        axil_read(41, ok1, d1, rs1);

        $display("      level=%0d full=%0b ovf=%0b", adc_level, adc_full, adc_ovf);
        $display("      adc_cnt  %0d -> %0d   (rising even when full: xadc_sampler.sv:286)",
                 c0, c1);
        $display("      adc_last 0x%04h -> 0x%04h (advancing: xadc_sampler.sv:279)",
                 d2[15:0], d1[15:0]);
        $display("      [finding] rec_capture.h:28/32 uses 0x94 and tests bit2: (level & 4) != 0 -> %0b",
                 ((adc_level & 11'd4) != 0));

        /* ============================ 汇总 ============================ */
        $display("----------------------------------------------------------------");
        $display(" AXI-Lite activity: %0d writes, %0d reads, AW->W separation %0d..%0d cycles",
                 nwr, nrd, min_sep, max_sep);
        if (min_sep < 2) begin
            $display(" [FAIL] BFM let W arrive too early (min separation %0d) - would be the 11-22 fake green light",
                     min_sep);
            nfail = nfail + 1;
        end
        if (u_bridge.st !== 3'd0) begin
            $display(" [FAIL] axil_slave did not return to S_IDLE (st=%0d)", u_bridge.st);
            nfail = nfail + 1;
        end

        $display("== RESULT: %0d pass / %0d fail ==", npass, nfail);
        if (nfail != 0) begin
            $display("== FAIL: CAP register semantics do NOT match the RTL ==");
            $fatal;
        end else begin
            $display("== PASS: the register sequence CAP uses behaves as documented ==");
            $finish;
        end
    end

    // 绝对看门狗：握手卡死时也不能让 vvp 永远跑下去
    initial begin
        #2000000;
        $display("== WATCHDOG: simulation exceeded 2 ms ==");
        $display("== RESULT: %0d pass / %0d fail ==", npass, nfail);
        $fatal;
    end

endmodule
