// SPDX-License-Identifier: Apache-2.0
// =============================================================================
// fpga/top_clkprobe.sv -- 极小 LED 探针：用 4 个 LED 判断两件事
//   (a) PS 的 FCLK_CLK0 到底有没有在跳；
//   (b) 位流到底有没有真的配置进 PL。
// -----------------------------------------------------------------------------
// 判读（fclk = PS FCLK_CLK0，纸面 36.363636 MHz；JTAG 启动实测约 36.11 MHz）：
//   led0 (V4 / LED0)：cnt[23]，约 2.17 Hz 闪（半周期 0.23 s）
//                     → **在闪** = FCLK0 在跳
//   led1 (U6 / LED1)：恒 1
//                     → **亮** = 位流已配置、PL 有电
//   led2 (U5 / LED2)：cnt[11]，约 8.9 kHz 方波（50% 占空）
//                     → 肉眼**看不出闪**，表现为"常亮但比 led1 暗"；
//                        FCLK 停住时它会是**灭**，所以仍能当第二判据
//   led3 (V7 / LED3)：恒 0
//                     → **灭** = 对照位（证明不是整排 LED 被别的东西点亮）
//
// 层次：top_clkprobe（本文件，工程顶层）
//         └─ soc_clk_wrapper（build_clkprobe.tcl 由 BD `soc_clk` 生成，里面只有 PS7）
//              └─ 只引出 FCLK_CLK0 一个端口
//
// ★ 与任务书给的端口表**只差一处**：这里没有 `input wire logic fclk`。
//   时钟就在本模块内部由 PS7 的 BD 产生：若把 fclk 保留成顶层输入口，它要么
//   悬空（write_bitstream 时 DRC UCIO-1/NSTD-1 报"顶层端口未约束"），要么和
//   BD 的 FCLK_CLK0 输出同时驱动同一根网（多驱动）。所以 fclk 做成**内部
//   wire**，由 u_soc.FCLK_CLK0 驱动；LED 端口、模块名与工程顶层名都照任务书。
//   其余输出口一律用 `output wire logic`（`default_nettype none` 下的安全写法）。
// =============================================================================
`timescale 1ns / 1ps
`default_nettype none

module top_clkprobe (
    output wire logic led0,        // ~2.2 Hz 心跳：证明 FCLK0 在跳
    output wire logic led1,        // 恒 1：证明位流已配置且 PL 有电
    output wire logic led2,        // fclk/2^12 ≈ 8.9 kHz：亮但比 led1 暗
    output wire logic led3         // 恒 0
);

    // PS FCLK_CLK0：由 BD wrapper 输出，不经顶层端口
    logic        fclk;
    logic [23:0] cnt = 24'd0;

    // BD 只导出 FCLK_CLK0；端口名与 soc_clk_wrapper.v 必须逐字一致
    soc_clk_wrapper u_soc (
        .FCLK_CLK0 (fclk)
    );

    // 24 位自由计数器：唯一时钟 = PS FCLK0。没有复位（Xilinx FF 上电为 0）。
    always_ff @(posedge fclk) begin
        cnt <= cnt + 24'd1;
    end

    assign led0 = cnt[23];
    assign led1 = 1'b1;
    assign led2 = cnt[11];
    assign led3 = 1'b0;

endmodule

`default_nettype wire
