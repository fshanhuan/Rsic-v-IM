// SPDX-License-Identifier: Apache-2.0
// =============================================================================
// fpga/axiprobe.sv -- LED 逻辑探针（+ 板级顶层 axiprobe_top）
// -----------------------------------------------------------------------------
// 目的：PS 对 PL 的读写**永不返回**，但位流能配置、FCLK_CLK0 在跳。这个位流不解
//       业务问题，只回答两个"看一眼就能定层次"的问题：
//         (a) proc_sys_reset 到底有没有把两根复位放出来（led0 / led1）；
//         (b) AXI 事务到底有没有到从口（led2）、有没有响应回来（led3）。
//
// 判读表（LED0..LED3 = V4/U6/U5/V7，LVCMOS33）：
//   LED0=1 LED1=1 LED2=0 LED3=0  复位已释放，但事务根本没到从口 → 互连地址译码 / PS GP0 侧
//   LED0=1 LED1=1 LED2=1 LED3=0  事务到了从口，但没有响应回来 → 从口/互连返回通路
//   LED0=1 LED1=1 LED2=1 LED3=1  事务完整往返 → AXI 其实是通的（问题在别处）
//   LED0=0 LED1=0 LED2=0 LED3=0  proc_sys_reset 没释放（dcm_locked / ext_reset）
//   LED0=0 LED1=1 LED2=0 LED3=0  只有互连复位释放、外设复位没释放
//
// 结构（为什么 AXI 从口在 HDL 里、而不在 BD 里 —— 这一段是本次唯一的硬约束，
// 详见 build_axiprobe.tcl §2 的注释与报告）：
//
//   soc_axi (BD)                : processing_system7_0 --> axi_ic --> axi_pc
//        导出 M00_AXI_0 (AXI4-Lite，扁平信号) + FCLK_CLK0 + 两根复位
//                                   │
//   axiprobe_top (本文件，顶层)   ├── axiprobe  u_probe（抽头 5 个 valid）
//                                └── gpio_slave_ip u_gpio（原厂 axi_gpio 2.0，
//                                     C_GPIO_WIDTH=32 / C_ALL_OUTPUTS=0）
//
//   ★ 2025.2 实测：BD 内部**没法**抽 AXI 接口的单个信号。把 module-reference cell
//     接到 `gpio_slave/S_AXI/awvalid` 这类子 pin 时，BD 会用一条新 net 把该 pin
//     从接口连接里**摘出来**：
//       WARNING [BD 41-1306] The connection to interface pin </gpio_slave/s_axi_awvalid>
//                           is being overridden by the user with net <Net> ...
//       WARNING [BD 41-1271] The connection to the pin: /gpio_slave/s_axi_awvalid has
//                           been overridden by the user. This pin will not be connected
//                           as a part of the interface connection: axi_ic_M00_AXI
//       CRITICAL WARNING [BD 41-759] ... input pins ... are tied-off to all 0's
//     结果是从口压根收不到 AWVALID、探针输入还被接地 —— 位流能出，但测的是坏设计。
//     所以 AXI 从口外移到 HDL：BD 在 AXI 边界上结束，探针看到的是**真正的顶层线**。
//     功能路径与"从口放 BD 里"完全等价（PS7 → axi_ic → AXI4-Lite → axi_gpio），
//     地址段仍是 0x4001_0000 / 4K。
//
// 设计要点（探针本身）：
//   * led0/led1 是**组合直出**复位电平（1 = 已释放），不打拍 —— 肉眼看到的就是
//     那一刻复位线的真实电平，任何"复位慢释放 / 没释放"都能被看见。
//   * led2/led3 是 **sticky** 标志：清零**只**在 !aresetn_periph。一旦外设复位释放，
//     任何一次 AW/AR/W valid 就永久点亮 led2；任何一次 B/R valid 永久点亮 led3。
//     为什么 sticky 而不是直接透传：AXI 的 valid 是单拍脉冲，36.11 MHz 下肉眼绝对
//     看不见；sticky 把"历史上发生过至少一次"变成可长时间观察的稳态。
//   * 清零用 peripheral_aresetn 而不是 interconnect_aresetn：判读表要把两种复位分开
//     看，sticky 只跟"外设域"走；若用互连复位清零，LED0=0/LED1=1 那一行就看不出
//     led2 到底是被清掉了还是一直没亮过。
//   * 端口一律 `input wire logic` / `output wire logic`：文件顶部有
//     `default_nettype none`，只写 `input logic` 时 Vivado 会报 VRFC 10-1103。
// =============================================================================
`timescale 1ns / 1ps
`default_nettype none

// =============================================================================
// axiprobe -- 探针本体（任务书给定的端口表，逐字不动）
// =============================================================================
module axiprobe (
    input  wire logic clk,
    input  wire logic aresetn_periph,   // rst_ps7/peripheral_aresetn（低有效）
    input  wire logic aresetn_ic,       // rst_ps7/interconnect_aresetn
    input  wire logic awvalid,          // 从口 S_AXI_AWVALID
    input  wire logic arvalid,          // 从口 S_AXI_ARVALID
    input  wire logic wvalid,           // 从口 S_AXI_WVALID
    input  wire logic bvalid,           // 从口 S_AXI_BVALID
    input  wire logic rvalid,           // 从口 S_AXI_RVALID
    output wire logic led0,             // = aresetn_periph（1=已释放）
    output wire logic led1,             // = aresetn_ic
    output wire logic led2,             // sticky：见过 awvalid|arvalid|wvalid
    output wire logic led3              // sticky：见过 bvalid|rvalid
);

    // ---- 事务"到过从口"：请求通道任意一个 valid --------------------------------
    logic seen_req = 1'b0;
    // ---- 事务"有响应"：响应通道任意一个 valid ---------------------------------
    logic seen_rsp = 1'b0;

    always_ff @(posedge clk) begin
        if (!aresetn_periph) begin
            seen_req <= 1'b0;
            seen_rsp <= 1'b0;
        end else begin
            if (awvalid || arvalid || wvalid) seen_req <= 1'b1;
            if (bvalid  || rvalid)            seen_rsp <= 1'b1;
        end
    end

    assign led0 = aresetn_periph;
    assign led1 = aresetn_ic;
    assign led2 = seen_req;
    assign led3 = seen_rsp;

endmodule

// =============================================================================
// axiprobe_top -- 板级顶层：BD wrapper + 探针 + 原厂 axi_gpio 从口
// -----------------------------------------------------------------------------
//   一切都在同一根 PS 时钟上（FCLK_CLK0 = 纸面 36.363636 MHz），复位也同源
//   （rst_ps7 的两根输出），所以探针看到的 valid 就是从口真正的 valid。
//
//   ★ axi_gpio 的地址宽度只有 9 位（C_S_AXI_ADDR_WIDTH=9），而协议转换器导出的
//     M00_AXI_0_awaddr/araddr 是 32 位 ⇒ 这里显式切片 `[8:0]`（与 BD 里
//     axi_ic→gpio 自动握手时互连做的是一样的截断，寄存器偏移只有 0x0/0x4）。
//   ★ gpio_io_o 回环到 gpio_io_i：C_ALL_OUTPUTS=0 时 GPIO_TRI 复位值是
//     0xFFFF_FFFF（全输入），读 GPIO_DATA 走引脚电平；不回环就永远读回 0。
//     软件也可以先写 GPIO_TRI=0 绕开，两条路都留着。
// =============================================================================
module axiprobe_top (
    output wire logic led0,        // V4  = aresetn_periph 已释放
    output wire logic led1,        // U6  = aresetn_ic 已释放
    output wire logic led2,        // U5  = sticky：见过 AW/AR/W valid
    output wire logic led3         // V7  = sticky：见过 B/R valid
);

    // ---- BD 导出的时钟 / 复位 ----
    logic fclk;
    logic periph_resetn;
    logic ic_resetn;

    // ---- BD 导出的 AXI4-Lite 扁平信号（M00_AXI_0_*）----
    logic [31:0] axi_awaddr;
    logic [2:0]  axi_awprot;
    logic        axi_awvalid;
    logic        axi_awready;
    logic [31:0] axi_wdata;
    logic [3:0]  axi_wstrb;
    logic        axi_wvalid;
    logic        axi_wready;
    logic [1:0]  axi_bresp;
    logic        axi_bvalid;
    logic        axi_bready;
    logic [31:0] axi_araddr;
    logic [2:0]  axi_arprot;
    logic        axi_arvalid;
    logic        axi_arready;
    logic [31:0] axi_rdata;
    logic [1:0]  axi_rresp;
    logic        axi_rvalid;
    logic        axi_rready;

    // ---- axi_gpio 的引脚侧 ----
    logic [31:0] gpio_io;         // gpio_io_o 驱动，gpio_io_i 读（回环）
    logic [31:0] gpio_io_t;       // 输出使能（不接硬件，仅在 RTL 里留个落点）

    soc_axi_wrapper u_soc (
        .FCLK_CLK0          (fclk),
        .periph_resetn      (periph_resetn),
        .ic_resetn          (ic_resetn),
        .M00_AXI_0_awaddr   (axi_awaddr),
        .M00_AXI_0_awprot   (axi_awprot),
        .M00_AXI_0_awvalid  (axi_awvalid),
        .M00_AXI_0_awready  (axi_awready),
        .M00_AXI_0_wdata    (axi_wdata),
        .M00_AXI_0_wstrb    (axi_wstrb),
        .M00_AXI_0_wvalid   (axi_wvalid),
        .M00_AXI_0_wready   (axi_wready),
        .M00_AXI_0_bresp    (axi_bresp),
        .M00_AXI_0_bvalid   (axi_bvalid),
        .M00_AXI_0_bready   (axi_bready),
        .M00_AXI_0_araddr   (axi_araddr),
        .M00_AXI_0_arprot   (axi_arprot),
        .M00_AXI_0_arvalid  (axi_arvalid),
        .M00_AXI_0_arready  (axi_arready),
        .M00_AXI_0_rdata    (axi_rdata),
        .M00_AXI_0_rresp    (axi_rresp),
        .M00_AXI_0_rvalid   (axi_rvalid),
        .M00_AXI_0_rready   (axi_rready)
    );

    // ---- 探针：5 个 valid + 2 根复位 + 时钟，全部是上面的真实顶层线 ----
    axiprobe u_probe (
        .clk            (fclk),
        .aresetn_periph (periph_resetn),
        .aresetn_ic     (ic_resetn),
        .awvalid        (axi_awvalid),
        .arvalid        (axi_arvalid),
        .wvalid         (axi_wvalid),
        .bvalid         (axi_bvalid),
        .rvalid         (axi_rvalid),
        .led0           (led0),
        .led1           (led1),
        .led2           (led2),
        .led3           (led3)
    );

    // ---- 从口：原厂 axi_gpio（IP 由 build_axiprobe.tcl 的 create_ip 生成）----
    gpio_slave_ip u_gpio (
        .s_axi_aclk    (fclk),
        .s_axi_aresetn (periph_resetn),
        .s_axi_awaddr  (axi_awaddr[8:0]),
        .s_axi_awvalid (axi_awvalid),
        .s_axi_awready (axi_awready),
        .s_axi_wdata   (axi_wdata),
        .s_axi_wstrb   (axi_wstrb),
        .s_axi_wvalid  (axi_wvalid),
        .s_axi_wready  (axi_wready),
        .s_axi_bresp   (axi_bresp),
        .s_axi_bvalid  (axi_bvalid),
        .s_axi_bready  (axi_bready),
        .s_axi_araddr  (axi_araddr[8:0]),
        .s_axi_arvalid (axi_arvalid),
        .s_axi_arready (axi_arready),
        .s_axi_rdata   (axi_rdata),
        .s_axi_rresp   (axi_rresp),
        .s_axi_rvalid  (axi_rvalid),
        .s_axi_rready  (axi_rready),
        .gpio_io_i     (gpio_io),
        .gpio_io_o     (gpio_io),
        .gpio_io_t     (gpio_io_t)
    );

    // axi_awprot / axi_arprot 在 AXI4-Lite 的 axi_gpio 上没有对应端口（该 IP 不实现
    // 保护位），所以这两根只挂在 wrapper 输出上、不往下传（综合时会被裁掉）。
    // 不写 assign，是为了不额外造一个 1 bit 的组合负载。

endmodule

`default_nettype wire
