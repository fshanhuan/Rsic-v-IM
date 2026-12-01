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

# =============================================================================
# v3.1（2026-11-30）：PS UART0(EMIO) → J8 的 PL_RS232，A16 = RX / A17 = TX
# -----------------------------------------------------------------------------
# 这两根脚属于 `-srcset core` 的 BD 端口 pl_uart_rx / pl_uart_tx
# （fpga/build_min.tcl §5.6d：PS7 的 UART0_RX/UART0_TX 走 EMIO）。
# 用途：板上 J8 有 CP2103（VID_10C4）USB-TTL 桥，它的 UART 侧就接在这两根脚上；
# 用户已把 J8 跳线拨到 PL 侧 ⇒ 插 USB 后 PC 上应出现**第二个 COM 口**，
# 固件在那里收命令、并把回包镜像回去（COM13 仍是同一个 UART1 控制台）。
#
# ★ 方向依据（三方一致，不是猜的）：
#   1) `v9_board_boot.xdc:129`  `PACKAGE_PIN A16 ... [get_ports uart_rx]`
#      `v9_board_boot.xdc:149`  `PACKAGE_PIN A17 ... [get_ports uart_tx]`
#      —— 那份 xdc 是上板跑通过的（RISC-V console = COM9）；
#   2) `board/board_top.sv:141` 注释原文："串口发送：接板上 J8-2 (PL_RS232_TX,
#      引脚 A17)" ⇒ **A17 是 FPGA 发**；
#   3) 手册 §27 的 J8 表（docs/_legacy_11-22/串口与console.md:96-103）：
#      J8-1 = PL_RS232_**RX** 方向 **IN**  → A16（FPGA 收）
#      J8-2 = PL_RS232_**TX** 方向 **OUT** → A17（FPGA 发）
#      ★ 坑：手册里的 "RX/TX" 是**站在电脑/桥那侧**说的？不是 —— 表里明确写了
#        方向列（IN/OUT 相对 FPGA），而且上面第 2 条是同一块板上的实测用法。
#   ⇒ pl_uart_rx（input）→ A16、pl_uart_tx（output）→ A17。
#     如果真板验出"发不出去"，第一个要怀疑的是这里把 RX/TX 当成了"模块视角"，
#     那就把这两行对调再试 —— 但改之前先看 J8 丝印，别凭感觉。
#
# ★ 必须写 IOSTANDARD LVCMOS33：A16/A17 与 13 根 DAC 脚**同在 bank 35**，
#   引脚名 IO_L9P/N_T1_DQS_AD3P/N_35（docs/档案再挖_第二回.md:62）。漏写会被
#   Vivado 落默认 LVCMOS18 ⇒ `Place 30-372 / 30-374`（bank 35 的 VCCO 记两套账）。
#   §2.7 第 3 条踩过；core_e1 就是死在 BIVC-1 上。
# ★ 这里**不加** PULLTYPE/SLEW/DRIVE：串口是双向、常态驱动的推挽信号，
#   加弱上拉只会和 CP2103 的驱动打架那几十毫秒；板子配置完成前悬空也无害
#   （UART 空闲态是高，CP2103 的 TX 侧自己会保持高）。
# ★ 也不要加存在性保护（`if {[llength [get_ports -quiet X]]}`）：
#   解析阶段端口还没 elaborate，保护会把整条约束跳过 ⇒ 端口落默认 LVCMOS18，
#   反而制造 Place 30-372（§2.7 第 7 条）。
# =============================================================================
set_property -dict {PACKAGE_PIN A16 IOSTANDARD LVCMOS33} [get_ports pl_uart_rx]
set_property -dict {PACKAGE_PIN A17 IOSTANDARD LVCMOS33} [get_ports pl_uart_tx]


# =============================================================================
# XADC 模拟前端 AD10 / AD2（v3.0 新增，2026-11-30）
# -----------------------------------------------------------------------------
# 为什么加这两对：档案的 v9 序列是 {AD11, AD10, AD2}（docs/档案再挖_第二回.md:92），
#   而 fs=fclk/312 里的 "3" 正是"序列 3 路通道"（312 = 4 × 3 × 26）。
#   只开 AD11 时 312 拍里 ADC 其实转换了 3 次、我们只读 1 次 —— 多通道一开，
#   每个通道的更新周期正好 = 312 拍 = 我们的轮询周期，采样率一个数都不变。
#
# 引脚依据（EES-331 手册 §27 的接插件管脚表，**手册原文**）：
#   J12-1 AD10P_35 B16   J12-2 AD10P_35 B17  ← 手册末行把 N 写成 "P"，是笔误，
#                                             按 §27「两路辅助模拟通道」的差分语义
#                                             应读作 AD10N（docs/档案再挖_第二回.md:72-74）
#   J21-1 AD2P_35  C15   J21-2 AD2N_35  B15
#   引脚名形如 IO_L*_AD10P_35 ⇒ 都在 bank 35，与 13 根 DAC 脚同 bank 同 VCCO，
#   所以 IOSTANDARD 必须写 LVCMOS33（漏了会落默认 LVCMOS18 ⇒
#   DRC BIVC-1 / Place 30-372，§2.7 第 3 条踩过）。
#
# ★ 端口名来自 wrapper 的摊平结果（`Vaux11_0_v_p` 的同款规则）：
#     input Vaux10_0_v_p / Vaux10_0_v_n / Vaux2_0_v_p / Vaux2_0_v_n
#   ⇒ 不要写存在性保护，直接 set_property（§2.7 第 7 条：加了保护会被跳过，
#     端口落默认电平 → Place 30-372）。
# ★ 负端 B17 / B15 **没有上板验证过**（手册笔误 + 从未接过这两个 J 排针）；
#   上板第一件事是量 J12-2 / J21-2 到底连到哪，见报告里的"待确认"清单。
# =============================================================================
set_property -dict {PACKAGE_PIN B16 IOSTANDARD LVCMOS33} [get_ports Vaux10_0_v_p]
set_property -dict {PACKAGE_PIN B17 IOSTANDARD LVCMOS33} [get_ports Vaux10_0_v_n]
set_property -dict {PACKAGE_PIN C15 IOSTANDARD LVCMOS33} [get_ports Vaux2_0_v_p]
set_property -dict {PACKAGE_PIN B15 IOSTANDARD LVCMOS33} [get_ports Vaux2_0_v_n]
# ★ 为什么这两个端口现在真的存在（2026-11-29 core_e3 的卡点与解法，别删）：
#   `xadc_wiz` 在本版本里 `SEQUENCER_MODE` 是**禁用参数**（`[IP_Flow 19-3374]`），
#   它永远跑 single-channel 模式；单通道转换哪一路由
#   `CONFIG.SINGLE_CHANNEL_SELECTION` 决定，**默认是 TEMPERATURE** ⇒ IP 生成的 HDL 里
#   只有温度通道、没有 `vauxp11/vauxn11` ⇒ synth 报
#   `[Synth 8-11365] named port connection 'vauxp11' does not exist`。
#   改成 `CONFIG.SINGLE_CHANNEL_SELECTION {VAUXP11_VAUXN11}`（`fpga/build_min.tcl` 里已固化）
#   之后，`soc_min_xadc_0_0.v` 里才出现 `input vauxp11;` / `input vauxn11;`。

# =============================================================================
# R11（v1.0.0）：13 根 DAC 脚 + pl_uart_tx 的 I/O 时序 —— 显式 set_false_path
# -----------------------------------------------------------------------------
# 症状（真板前的实现阶段）：这 14 根输出脚没有**任何** I/O 时序约束，Vivado 报
#   [TIMING-18] "no input/output delay / no clock relationship"（同一组脚 8 条）。
#   它的意思不是"漏了一条约束"，而是"工具不知道这根脚要在多久之内稳定"。
#   ⇒ 对准静态（quasi-static）输出，正确的回答是"**这条路径不该参与时序分析**"，
#     也就是 set_false_path；而不是编一个 set_output_delay 去假装有时序关系。
#
# 为什么 false path 对（逐条，别改成 set_output_delay）：
#   · dac_cs_n / dac_wr1_n / dac_wr2_n / dac_xfer_n / dac_ile / dac_d[7:0]
#     （13 根）：DAC0832 是**准静态写**器件 —— board/dac0832.sv 在 `wr` 那一拍
#     把字节锁进 dac_d，然后只翻 CS#/WR1#/WR2#/XFER#。它的建立/保持窗口是
#     **100 ns 级**（数据手册 tDS/tDH ≈ 100 ns，WR 脉宽 tWR ≈ 500 ns），
#     而本工程一个采样节拍 = 312 拍 × 27.5 ns ≈ 8.6 µs ⇒ 慢 3 个数量级。
#     这根线上根本没有"相对某个时钟沿多少 ns 稳定"的概念。
#   · pl_uart_tx（1 根）：PS UART0 的 EMIO 输出，115200 波特 ⇒ 一位 8.68 µs；
#     1.84 Mbaud ⇒ 一位 543 ns —— 都远大于 27.5 ns 的时钟周期。UART 是**异步**
#     串行线，接收端（板上 CP2103 桥）按自己的波特率、16× 过采样去采样，
#     与 PL 时钟没有任何相位关系可约束（真去约束反而是错的：会把 fclk 的抖动
#     硬塞进一条串行位流里）。
#   ⇒ 这 14 根脚的正确约束 = 不参与时序分析。
#
# ★ 故意**不**写 `-from [get_clocks clk_fpga_0]`：
#   1) XDC 在**综合阶段**就会被读，那一刻 PS7 生成的 clk_fpga_0 还不存在
#      （它随 BD/IP 的约束一起注入）⇒ `-from` 取到空列表，整条 set_false_path
#      会被静默丢掉，本段等于没写（同一个坑见本文件 §2.7 第 7 条：解析期的
#      存在性保护会把约束跳过）；
#   2) 本约束的语义本来就与源时钟无关（准静态 = 哪个时钟来都无所谓），
#      只写 `-to` 正是它的意思。
# ★ 也不要给这三条加存在性保护（`if {[llength [get_ports -quiet ...]]}`）：
#   同样的理由，解析阶段端口还没 elaborate 出来，保护会把约束跳过。
# ★ 本文件只在 `-srcset core` 里生效（build_min.tcl §4.3），而那 14 根脚只在
#   core 的 BD 里导出（§5.6c / §5.6d）⇒ 这里不会出现"端口不存在"的情况。
# =============================================================================
set_false_path -to [get_ports {dac_cs_n dac_wr1_n dac_wr2_n dac_xfer_n dac_ile}]  ;# DAC0832 控制脚：准静态写，WR 脉宽 ~500 ns >> 27.5 ns 时钟周期
set_false_path -to [get_ports {dac_d[*]}]                                        ;# DAC 数据 D7..D0：同一次准静态写，建立/保持 ~100 ns，无时钟沿关系
set_false_path -to [get_ports pl_uart_tx]                                        ;# PL UART TX：异步串行，一位 >= 543 ns，接收端自己 16x 过采样
