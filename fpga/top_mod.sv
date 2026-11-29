`timescale 1ns / 1ps

/* =============================================================================
 * fpga/top_mod.sv -- `-srcset mod` 的顶层：BD 之外直接例化 RTL（不打包 IP）
 * -----------------------------------------------------------------------------
 * 背景：`-srcset core` 把 board/board_top_ps_rec.sv 用 ipx::package_project +
 *       ipx::infer_bus_interfaces 包成 IP，再在 BD 里例化。那条链一旦上板异常，
 *       "IP 打包/接口推断"和"RTL/BD 连线"两件事就混在一起，无法区分。
 *
 * 本文件是**对照实验**（-srcset mod）的另一半：
 *   BD（soc_min.bd）只到 AXI 边界 —— PS7 + axi_ic(1SI/2MI)，两个 MI 用
 *   `make_bd_intf_pins_external` 导出成顶层口 M00_AXI_0 / M01_AXI_0，
 *   时钟/复位也各导出一个口（FCLK_CLK0 / periph_resetn）。
 *   wrapper 把这些接口摊成**扁平信号**，本文件把同名信号原样接到
 *   board_top_ps_rec 的 s_axil_* / s_axil_mmio_* 上。
 *
 * 为什么不在 BD 里用 `create_bd_cell -type module -reference board_top_ps_rec`：
 *   那个命令会把 RTL 变成一堆**离散 pin**，而 BD 互连只认 **interface**；
 *   Tcl 里没有把离散 pin 打组成 AXI 接口的官方途径（GUI 的 Create Interface Pin
 *   或 ipx::infer_bus_interfaces 才做这件事，也就是 core 分支的 IP 打包）。
 *   所以"绕过 IP 打包"只能让 BD 在 AXI 边界上结束、RTL 在 BD 外接 —— 就是本文件。
 *
 * AXI 连线（与 core 分支的地址段一一对应）：
 *   M00_AXI_0  @ 0x4000_0000 / 64 KB  →  u_rtl.s_axil_*       （board_top 的 DRAM 从口）
 *   M01_AXI_0  @ 0x4001_0000 /  4 KB  →  u_rtl.s_axil_mmio_*  （axil_slave → rec_mmio）
 *   每条总线 19 根扁平信号（AWPROT/ARPROT 等按 AXI4-Lite 全集逐根连）。
 *
 * ★ 板级侧端口本版不引出（与 core 分支的 BD 一致）：
 *     uart_rx 拉 0；uart_tx / led / irq_ps 悬空（输出不接不产生 DRC）。
 *   这样顶层**没有任何 PL 引脚**，不需要 -xdc，也不会有 NSTD-1/UCIO-1。
 *
 * ★ 端口名与 `soc_min_wrapper.v` 必须逐字一致（wrapper 由 build_min.tcl §6 生成）。
 *   若改了 BD 的导出名，这里同步改；build_min.tcl 里对 -bdname 有检查（必须 soc_min）。
 * ============================================================================= */

module top_mod;

    /* ---------------- BD 导出的时钟 / 复位 ---------------- */
    logic fclk;             // PS FCLK_CLK0（BD 内已接 axi_ic / M_AXI_GP0_ACLK）
    logic periph_resetn;    // rst_ps7/peripheral_aresetn（dcm_locked 已在 BD 内钉 1）

    /* ---------------- M00_AXI_0：DRAM 窗（AXI4-Lite 从口） ---------------- */
    logic [31:0] m00_awaddr;
    logic [2:0]  m00_awprot;
    logic        m00_awvalid;
    logic        m00_awready;
    logic [31:0] m00_wdata;
    logic [3:0]  m00_wstrb;
    logic        m00_wvalid;
    logic        m00_wready;
    logic [1:0]  m00_bresp;
    logic        m00_bvalid;
    logic        m00_bready;
    logic [31:0] m00_araddr;
    logic [2:0]  m00_arprot;
    logic        m00_arvalid;
    logic        m00_arready;
    logic [31:0] m00_rdata;
    logic [1:0]  m00_rresp;
    logic        m00_rvalid;
    logic        m00_rready;

    /* ---------------- M01_AXI_0：记录仪 MMIO 窗（AXI4-Lite 从口） ---------------- */
    logic [31:0] m01_awaddr;
    logic [2:0]  m01_awprot;
    logic        m01_awvalid;
    logic        m01_awready;
    logic [31:0] m01_wdata;
    logic [3:0]  m01_wstrb;
    logic        m01_wvalid;
    logic        m01_wready;
    logic [1:0]  m01_bresp;
    logic        m01_bvalid;
    logic        m01_bready;
    logic [31:0] m01_araddr;
    logic [2:0]  m01_arprot;
    logic        m01_arvalid;
    logic        m01_arready;
    logic [31:0] m01_rdata;
    logic [1:0]  m01_rresp;
    logic        m01_rvalid;
    logic        m01_rready;

    /* =========================================================================
     * 1) BD：只有 PS7 + 互连 + 导出的 AXI/时钟/复位口
     * ========================================================================= */
    soc_min_wrapper u_bd (
        /* 时钟 / 复位（BD 内部已经是同一个源） */
        .FCLK_CLK0       (fclk),
        .periph_resetn   (periph_resetn),

        /* M00_AXI_0：DRAM 窗 → u_rtl.s_axil_* */
        .M00_AXI_0_awaddr (m00_awaddr),
        .M00_AXI_0_awprot (m00_awprot),
        .M00_AXI_0_awvalid(m00_awvalid),
        .M00_AXI_0_awready(m00_awready),
        .M00_AXI_0_wdata  (m00_wdata),
        .M00_AXI_0_wstrb  (m00_wstrb),
        .M00_AXI_0_wvalid (m00_wvalid),
        .M00_AXI_0_wready (m00_wready),
        .M00_AXI_0_bresp  (m00_bresp),
        .M00_AXI_0_bvalid (m00_bvalid),
        .M00_AXI_0_bready (m00_bready),
        .M00_AXI_0_araddr (m00_araddr),
        .M00_AXI_0_arprot (m00_arprot),
        .M00_AXI_0_arvalid(m00_arvalid),
        .M00_AXI_0_arready(m00_arready),
        .M00_AXI_0_rdata  (m00_rdata),
        .M00_AXI_0_rresp  (m00_rresp),
        .M00_AXI_0_rvalid (m00_rvalid),
        .M00_AXI_0_rready (m00_rready),

        /* M01_AXI_0：MMIO 窗 → u_rtl.s_axil_mmio_* */
        .M01_AXI_0_awaddr (m01_awaddr),
        .M01_AXI_0_awprot (m01_awprot),
        .M01_AXI_0_awvalid(m01_awvalid),
        .M01_AXI_0_awready(m01_awready),
        .M01_AXI_0_wdata  (m01_wdata),
        .M01_AXI_0_wstrb  (m01_wstrb),
        .M01_AXI_0_wvalid (m01_wvalid),
        .M01_AXI_0_wready (m01_wready),
        .M01_AXI_0_bresp  (m01_bresp),
        .M01_AXI_0_bvalid (m01_bvalid),
        .M01_AXI_0_bready (m01_bready),
        .M01_AXI_0_araddr (m01_araddr),
        .M01_AXI_0_arprot (m01_arprot),
        .M01_AXI_0_arvalid(m01_arvalid),
        .M01_AXI_0_arready(m01_arready),
        .M01_AXI_0_rdata  (m01_rdata),
        .M01_AXI_0_rresp  (m01_rresp),
        .M01_AXI_0_rvalid (m01_rvalid),
        .M01_AXI_0_rready (m01_rready)
    );

    /* =========================================================================
     * 2) RTL：board_top_ps_rec（A 口 = DRAM，B 口 = 记录仪 MMIO）
     *    端口是**扁平的 s_axil_***，所以直接逐根接 BD 导出的扁平信号。
     * ========================================================================= */
    board_top_ps_rec u_rtl (
        .fclk           (fclk),
        .periph_resetn  (periph_resetn),

        /* 板级侧：本版不引出（uart_rx 钉 0，输出悬空） */
        .uart_rx        (1'b0),
        .uart_tx        (),
        .led            (),
        .irq_ps         (),

        /* 从口 0：DRAM */
        .s_axil_awaddr  (m00_awaddr),
        .s_axil_awprot  (m00_awprot),
        .s_axil_awvalid (m00_awvalid),
        .s_axil_awready (m00_awready),
        .s_axil_wdata   (m00_wdata),
        .s_axil_wstrb   (m00_wstrb),
        .s_axil_wvalid  (m00_wvalid),
        .s_axil_wready  (m00_wready),
        .s_axil_bresp   (m00_bresp),
        .s_axil_bvalid  (m00_bvalid),
        .s_axil_bready  (m00_bready),
        .s_axil_araddr  (m00_araddr),
        .s_axil_arprot  (m00_arprot),
        .s_axil_arvalid (m00_arvalid),
        .s_axil_arready (m00_arready),
        .s_axil_rdata   (m00_rdata),
        .s_axil_rresp   (m00_rresp),
        .s_axil_rvalid  (m00_rvalid),
        .s_axil_rready  (m00_rready),

        /* 从口 1：记录仪 MMIO（axil_slave → rec_mmio） */
        .s_axil_mmio_awaddr  (m01_awaddr),
        .s_axil_mmio_awprot  (m01_awprot),
        .s_axil_mmio_awvalid (m01_awvalid),
        .s_axil_mmio_awready (m01_awready),
        .s_axil_mmio_wdata   (m01_wdata),
        .s_axil_mmio_wstrb   (m01_wstrb),
        .s_axil_mmio_wvalid  (m01_wvalid),
        .s_axil_mmio_wready  (m01_wready),
        .s_axil_mmio_bresp   (m01_bresp),
        .s_axil_mmio_bvalid  (m01_bvalid),
        .s_axil_mmio_bready  (m01_bready),
        .s_axil_mmio_araddr  (m01_araddr),
        .s_axil_mmio_arprot  (m01_arprot),
        .s_axil_mmio_arvalid (m01_arvalid),
        .s_axil_mmio_arready (m01_arready),
        .s_axil_mmio_rdata   (m01_rdata),
        .s_axil_mmio_rresp   (m01_rresp),
        .s_axil_mmio_rvalid  (m01_rvalid),
        .s_axil_mmio_rready  (m01_rready)
    );

endmodule
