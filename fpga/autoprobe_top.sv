// SPDX-License-Identifier: Apache-2.0
// =============================================================================
// fpga/autoprobe_top.sv -- 对照组顶层：BD 自动生成的 soc_auto_wrapper 只引出 led
// -----------------------------------------------------------------------------
// BD `soc_auto` 由 fpga/build_autoprobe.tcl 用**标准 apply_bd_automation** 建成：
//   processing_system7_0 (M_AXI_GP0)
//     -> axi_interconnect（automation 建）
//       -> axi_gpio（4 位全输出，GPIO_DATA/GPIO_TRI 两个寄存器）
//   FCLK_CLK0 / FCLK_RESET0_N / proc_sys_reset / dcm_locked 也全部由 automation 接。
//
// 本文件只做一件事：把 wrapper 的 4 位 `led` 端口引到顶层。BD 里 GPIO 的
// gpio_io_o 已经直接连到 BD 端口 `led`，所以 PL 侧没有任何逻辑 —— 写 GPIODATA
// 的 bit0 就应该直接让 LED0/V4 亮。这样"灯亮不亮"就是 AXI 事务有没有到从口的
// 判据，中间不存在任何可能出错的 RTL。
//
// 层次：autoprobe_top（本文件，工程顶层）
//         └─ soc_auto_wrapper（build_autoprobe.tcl 由 BD `soc_auto` 生成）
//              ├─ led[3:0]   -> 顶层 led[3:0] -> V4/U6/U5/V7
//              ├─ DDR        （PS 专用引脚，本设计不用，顶层不接）
//              └─ FIXED_IO   （PS MIO，本设计不用，顶层不接）
//
// DDR/FIXED_IO 是 PS7 的硬核专用引脚，不接不会产生 PL 侧的未约束 I/O：它们不出现
// 在顶层端口表里，实现阶段也就没有需要 PACKAGE_PIN 的端口。综合会报几条
// "port is not connected" 之类的 warning，属预期。
// =============================================================================
`timescale 1ns / 1ps
`default_nettype none

module autoprobe_top (
    output wire logic [3:0] led        // led[0]=V4 ... led[3]=V7, LVCMOS33
);

    // 端口名 `led` 与 BD 里 create_bd_port 的名字、wrapper 的端口名必须逐字一致
    soc_auto_wrapper u_soc (
        .led (led)
    );

endmodule

`default_nettype wire
