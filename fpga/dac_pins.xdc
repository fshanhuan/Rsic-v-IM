# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# fpga/dac_pins.xdc — DAC0832 的 13 根引脚（v2 新增，2026-11-29）
# -----------------------------------------------------------------------------
# 归属：board/board_top_ps_rec.sv 的 dac_* 端口 → board/dac0832.sv。
# 只在 `-srcset core` 的位流里生效（build_min.tcl §4.3 默认加本文件）。
#
# ★ 引脚表从哪来：`board/dac0832.sv` 文件头的引脚表，那张表本身抄自
#   **EES-331 手册 §17「DAC0832 管脚 IO 分配」**（U24 那颗 DAC0832 与 FPGA 的连法）：
#       CS#   H17    WR1#  D17    WR2#  F16    XFER# D16    BYTE2/ILE E16
#       D7..D0 = E15 D15 G15 G16 F18 E18 G17 F17
#   数据总线**不是**顺序排的（D5=G15、D4=G16、D3=F18…），所以下面一根一根写，
#   不用 `-dict` 批量，避免"看起来整齐、其实错位"。
#
# ★ 电平标准：LVCMOS33。依据（不是猜的）：
#   这 13 个脚全部落在 **bank 35**（xc7z020clg484-1，2026-11-29 用 Vivado 查
#   `get_package_pins` 逐个确认过，PIN_FUNC 形如 IO_L*_35）；同一 bank 上工程
#   已经在用的 A16/A17（PL_RS232_RX/TX，见 v9_board_boot.xdc:129,149）就是
#   **LVCMOS33** ⇒ bank 35 的 VCCO = 3.3 V，DAC 这 13 根同一个标准。
#
# ★★ 模拟安全警告（上板前必读，别跳）：
#   DAC0832 后级是 LM324 反相 + 负参考（VREF = −3.98 V），最终输出
#       **码 0x00 → 0 V，码 0xFF → +3.98 V（正输出，与码值同向）**。
#   而板上 XADC 的辅助输入（AD11/AD6，J5 排针）量程是 **0 .. 1.0 V**，
#   超过 ~1 V 有损坏风险。⇒ **DAC 输出绝不能直连 XADC 输入**，必须经过
#       · 载板上已有的分压（S2 自环那一路，1:4.3，满量程 3.98 V → 0.926 V），或
#       · 自己焊的 100 Ω / 330 Ω 分压（同样是 1:4.3）。
#   本文件只约束**引脚**，不（也无法）保证模拟通路的衰减比 —— 那条由接线决定。
#   量之前先用万用表确认分压比，再往 XADC 上接。
#
# ★ 复用/冲突提醒：这 13 个脚里有 8 个是 bank 35 的 **XADC 模拟复用脚**
#   （PIN_FUNC 里带 AD0/AD1/AD8/AD9）：
#       F16/E16 = AD0P/AD0N (VAUX0)   E15/D15 = AD1P/AD1N (VAUX1)
#       D16/D17 = AD8P/AD8N (VAUX8)   F18/E18 = AD9P/AD9N (VAUX9)
#       F17     = bank 35 的 VREF 脚
#   本工程的 XADC 只开**片内温度**通道（`INIT_48=0x0100`、`INIT_49=0x0000`、
#   VAUXP/VAUXN 全接 0），所以现在没有冲突；但**将来若要开 VAUX0/1/8/9 做外部
#   采样，就必须先把对应引脚从 DAC 上让出来**（一个脚不能同时当数字输出和模拟输入）。
#   F17 当普通 I/O 用是允许的（只有把它当 VREF 时才特殊）。
#
# ★ 弱上下拉与压摆率：加了的都是为了"FPGA 配置完成之前"那段窗口 ——
#   那时所有 I/O 是**高阻**，而 DAC0832 的 CS#/WR1#/WR2#/XFER# 是**低有效**：
#   悬空的低有效脚被 DAC 读成低 = "允许写入"，可能把数据总线的随机电平锁进去。
#     · dac_cs_n / dac_wr1_n / dac_wr2_n / dac_xfer_n  → PULLUP（= 都不动作）
#     · dac_ile（高有效：ILE=1 输入锁存器才透明）      → PULLDOWN（= 不透明）
#     · dac_d[*]  → PULLDOWN（万一真被锁，锁进 0x00 = 0 V，而不是 3.98 V）
#   这些都只在"没人驱动"时起作用，FPGA 配置完就开始正常推挽输出，不影响功能。
#   SLEW SLOW / DRIVE 8：这条线是出板子去一颗 TTL 输入的模拟器件，DAC 更新率
#   最高也就 115.7 kHz（= 采样节拍），快速沿只会带来过冲/串扰，没有任何收益。
# =============================================================================

# ------------------------------- 控制脚 -------------------------------
set_property -dict {PACKAGE_PIN H17 IOSTANDARD LVCMOS33 PULLTYPE PULLUP SLEW SLOW DRIVE 8} [get_ports dac_cs_n]     ;# CS#
set_property -dict {PACKAGE_PIN D17 IOSTANDARD LVCMOS33 PULLTYPE PULLUP SLEW SLOW DRIVE 8} [get_ports dac_wr1_n]    ;# WR1#
set_property -dict {PACKAGE_PIN F16 IOSTANDARD LVCMOS33 PULLTYPE PULLUP SLEW SLOW DRIVE 8} [get_ports dac_wr2_n]    ;# WR2#
set_property -dict {PACKAGE_PIN D16 IOSTANDARD LVCMOS33 PULLTYPE PULLUP SLEW SLOW DRIVE 8} [get_ports dac_xfer_n]   ;# XFER#
set_property -dict {PACKAGE_PIN E16 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports dac_ile]    ;# BYTE2 / ILE

# ------------------------------- 数据总线 D7..D0 -------------------------------
# 手册顺序：D7=E15 D6=D15 D5=G15 D4=G16 D3=F18 D2=E18 D1=G17 D0=F17
set_property -dict {PACKAGE_PIN E15 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports {dac_d[7]}]
set_property -dict {PACKAGE_PIN D15 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports {dac_d[6]}]
set_property -dict {PACKAGE_PIN G15 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports {dac_d[5]}]
set_property -dict {PACKAGE_PIN G16 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports {dac_d[4]}]
set_property -dict {PACKAGE_PIN F18 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports {dac_d[3]}]
set_property -dict {PACKAGE_PIN E18 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports {dac_d[2]}]
set_property -dict {PACKAGE_PIN G17 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports {dac_d[1]}]
set_property -dict {PACKAGE_PIN F17 IOSTANDARD LVCMOS33 PULLTYPE PULLDOWN SLEW SLOW DRIVE 8} [get_ports {dac_d[0]}]

# =============================================================================
# XADC 模拟前端 AD11（v2 core_e1 新增）
# -----------------------------------------------------------------------------
# A18 = VAUXP11（AD11+，J5-9）、A19 = VAUXN11（AD11−，J5-10）。
# 依据（两处独立来源）：
#   · docs/档案再挖_第二回.md:74-75 的 J5 排针表原文（J5-9/10 = ADC 辅助通道 11）；
#   · docs/档案再挖_第二回.md:92 记录的原 v9 顶层端口清单里就有 adc_p11/adc_n11/adc_p10…。
# 这 16 对 VAUX 引脚在 bank 35 上是"数字 I/O + 模拟输入"复用：它们**不是**专用模拟脚，
# 而是 bank 35 里带 XADC 模拟能力的普通 IO（引脚名形如 IO_*_AD11P_35；旁证：dac_d[7]
# 在 E15 是 IO_L3P_T0_DQS_AD1P_35 —— 同样是 AD 复用脚，现在当 3.3 V 数字输出在用）。
# ⇒ 所以它们**必须和 13 根 DAC 脚用同一个 VCCO**，也就是 **LVCMOS33**。
#   ★ 2026-11-29 core_e1 第一次 impl 的教训（BIVC-1，真板前就崩在 place_design）：
#     一开始按"模拟脚不要 IOSTANDARD"只给了 PACKAGE_PIN，Vivado 给未约束的 input
#     落了**默认 LVCMOS18** ⇒ 与 DAC 的 LVCMOS33 抢同一个 bank 的 VCCO：
#       ERROR: [DRC BIVC-1] Bank IO standard Vcc: Conflicting Vcc voltages in bank 35.
#         adc_n11 (LVCMOS18) and dac_d[0] (LVCMOS33)
#     ⇒ 这里显式写 LVCMOS33。IOSTANDARD 在这里**只参与 VCCO/DRC 记账**；XADC 的
#     模拟通路走的是引脚内部到 VAUXP/VAUXN 的模拟开关，与 IOSTANDARD 无关。
#   ★ 不加 PULLTYPE（默认 NONE，避免给已接分压/接地的模拟节点加弱上下拉）、
#     不加 SLEW / DRIVE（输入脚，这两个属性无意义）。
# ★ 2026-11-29 core_e2：如果 placer/DRC 因为"无 buffer 的 device port"拦（RPBF-1 / Place 30-188），
#   要试"模拟脚不给约束"这条路时，**删掉上面这两行**即可（lead 的判决实验就是这个方向）：
#   不给 PACKAGE_PIN ⇒ 端口不是 device port ⇒ 30-188 无从触发；脚位由 XADC 的 VAUX 固定绑定决定。
# =============================================================================
# XADC 模拟前端 AD11（core_e3 / Plan D）
# -----------------------------------------------------------------------------
# 现在模拟脚来自 BD 里的 `xadc_wiz`，它的模拟口是 **diff_analog_io 接口**，
# 导出成顶层后 wrapper 把接口摊成两根扁平端口：
#     Vaux11_0_v_p  →  VAUXP11 → A18  (J5-9)
#     Vaux11_0_v_n  →  VAUXN11 → A19  (J5-10，用户已接地)
# ★ 这两个名字是从 `soc_min_wrapper.v` 的端口表里读出来的（不是猜的）：
#     input Vaux11_0_v_n;  input Vaux11_0_v_p;
# ★ 仍然给 IOSTANDARD LVCMOS33：bank 35 的 VCCO=3.3V（13 根 DAC 脚已证明），
#   不给会被落成默认 LVCMOS18 → BIVC-1。
# =============================================================================
# ★★ 2026-11-29 21:55：**不要加存在性保护**（原来写的是
#   `if {[llength [get_ports -quiet Vaux11_0_v_p]]} { set_property ... }`）。
#   实测后果：约束在解析阶段被跳过（端口那时还没 elaborate 出来），端口就落到默认
#   **LVCMOS18**，`place_design` 直接报
#       ERROR [Place 30-372] Bank 35 has terminals with incompatible standards:
#         Term: Vaux11_0_v_n / Vaux11_0_v_p
#       ERROR [Place 30-374] IO placer failed to find a solution
#   端口名是从 `soc_min_wrapper.v` 读出来的、**必然存在**，所以直接 set_property。
set_property -dict {PACKAGE_PIN A18 IOSTANDARD LVCMOS33} [get_ports Vaux11_0_v_p]
set_property -dict {PACKAGE_PIN A19 IOSTANDARD LVCMOS33} [get_ports Vaux11_0_v_n]
# ★ 为什么这两个端口现在真的存在（2026-11-29 core_e3 的卡点与解法，别删）：
#   `xadc_wiz` 在本版本里 `SEQUENCER_MODE` 是**禁用参数**（`[IP_Flow 19-3374]`），
#   它永远跑 single-channel 模式；单通道转换哪一路由
#   `CONFIG.SINGLE_CHANNEL_SELECTION` 决定，**默认是 TEMPERATURE** ⇒ IP 生成的 HDL 里
#   只有温度通道、没有 `vauxp11/vauxn11` ⇒ synth 报
#   `[Synth 8-11365] named port connection 'vauxp11' does not exist`。
#   改成 `CONFIG.SINGLE_CHANNEL_SELECTION {VAUXP11_VAUXN11}`（`fpga/build_min.tcl` 里已固化）
#   之后，`soc_min_xadc_0_0.v` 里才出现 `input vauxp11;` / `input vauxn11;`。