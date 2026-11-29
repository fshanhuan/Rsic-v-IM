# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# fpga/adc_no_ibuf.xdc — 禁止给 XADC 模拟输入插 IBUF（core_e2 的关键一条）
# -----------------------------------------------------------------------------
# 问题（core_e1 真板 + 网表实证）：
#   `adc_p11` / `adc_n11` 在**综合**时被当成普通数字输入，Vivado 自动插了
#   `adc_p11_IBUF_inst` / `adc_n11_IBUF_inst`。于是 XADC 的 VAUXP[11] 被一个
#   **数字缓冲的输出**驱动 ⇒ 模拟开关根本没接到引脚，MEAS 恒 0 且无噪声。
#
# 为什么属性写在 RTL 端口上不够：
#   `board_top_ps_rec.sv` 的两个端口已经带 `(* io_buffer_type = "none" *)`，
#   但 core 流程的顶层是 BD wrapper（`soc_min_wrapper`），IBUF 是在**那一层**
#   给 wrapper 的顶层端口插的；IP 内部那个端口属性影响不到 wrapper 的端口。
#
# 为什么不能只写在 dac_pins.xdc 里：
#   synth_1 的日志明说
#     "Implementation specific constraints were found while reading constraint file
#      [fpga/dac_pins.xdc]. These constraints will be ignored for synthesis"
#   ⇒ PACKAGE_PIN/IOSTANDARD 那类东西综合阶段不读，IBUF 照插。
#   所以本文件单独存在，并在 build_min.tcl 里显式
#       set_property used_in_synthesis true [get_files adc_no_ibuf.xdc]
#   让它**进综合**。`IO_BUFFER_TYPE` 是综合属性（NONE / IBUF / OBUF）。
#
# 验证（build_min.tcl -srcset core 会在写 bit 之前自己查）：
#   · 综合后网表里 `get_cells -hier -filter {REF_NAME == IBUF}` 不含 adc_*
#   · `u_xadc/VAUXP[11]` 的 net 就是端口网线（中间没有 buffer）
#   · place 后 DRC {BIVC-1 NSTD-1 UCIO-1} 0 Error
#
# ★ 不要在这里加 PACKAGE_PIN / IOSTANDARD —— 那两个在 dac_pins.xdc 里（实现用）。
#   这么拆的另一个原因：本文件必须 used_in_synthesis=true，
#   而含 PACKAGE_PIN 的文件如果也进综合，会被 Vivado 归到"实现专用"并打警告。
# =============================================================================

set_property IO_BUFFER_TYPE NONE [get_ports adc_p11]
set_property IO_BUFFER_TYPE NONE [get_ports adc_n11]
