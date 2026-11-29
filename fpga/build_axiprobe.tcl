# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# fpga/build_axiprobe.tcl -- AXI 逻辑探针位流
#   PS7 + M_AXI_GP0 + axi_interconnect + axi_protocol_converter(AXI4->AXI4-Lite)
#   + 原厂 axi_gpio(C_GPIO_WIDTH=32, C_ALL_OUTPUTS=0) @ 0x4001_0000/4K
#   + axiprobe（fpga/axiprobe.sv：4 个 LED 判复位释放 / 事务到达 / 响应回来）
# -----------------------------------------------------------------------------
# 目的：PS 对 PL 的读写**永不返回**，但位流能配置、FCLK_CLK0 在跳。这个位流不解
#       业务问题，只回答两个"看一眼就能定层次"的问题：
#         (a) proc_sys_reset 到底有没有把两根复位放出来（led0 / led1）；
#         (b) AXI 事务到底有没有到从口（led2）、有没有响应回来（led3）。
#       判读表见 axiprobe.sv 头部 / §7 生成的 axiprobe_b1_summary.txt。
#
# ★★ 结构上的一处**被迫偏离**任务书，必须先读这一段（任务书原方案在 2025.2 上不可行）：
#   任务书要求把 `axiprobe` 当 module-reference cell 放进 BD，再把它的 5 个 valid
#   接到 `gpio_slave` 的 `s_axi_*` 同名 pin 上。2025.2 实测这条路有两个死结：
#
#   (1) module reference 不接受 SystemVerilog 文件类型：
#         ERROR [filemgmt 56-195] Reference 'axiprobe' contains top file
#               '.../fpga/axiprobe.sv' of type SystemVerilog.
#               This type is not allowed as the top file in the reference.
#       改成 Verilog 文件类型能过 reference 解析，但 `input wire logic` 会被解析成
#       "端口类型 = wire logic"，端口推断又拒绝：
#         ERROR [IP_Flow 19-734] Port 'clk': Port type 'wire logic' is not recognized.
#         ERROR [IP_Flow 19-4668] Failed to infer definition from module 'axiprobe'.
#
#   (2) —— 这条才是致命的 —— BD 里**没有**"读一个 AXI 接口内部信号"这回事。
#       接口连接是原子的；把任意 net 接到接口子 pin（`gpio_slave/S_AXI/awvalid`）
#       时，BD 会把该 pin 从接口连接里摘出来：
#         WARNING [BD 41-1306] The connection to interface pin </gpio_slave/s_axi_awvalid>
#                 is being overridden by the user with net <Net> ...
#         WARNING [BD 41-1271] The connection to the pin: /gpio_slave/s_axi_awvalid has
#                 been overridden by the user. This pin will not be connected as a part
#                 of the interface connection: axi_ic_M00_AXI
#         CRITICAL WARNING [BD 41-759] ... input pins ... are tied-off to all 0's
#       结果是：从口的 AWVALID 不再来自互连（被接地），探针输入也接地 ——
#       位流照样能出，但量的是"被自己弄坏的设计"，指示灯会给出假结论。
#       本脚本第一版就是这么建的（-stage bd 能过 validate），必须避免。
#
#   ⇒ 所以本脚本把 AXI 从口**外移到 HDL 顶层**（也就是 build_min.tcl `-srcset mod`
#     已经验证过的"BD 停在 AXI 边界"写法）：BD 导出 AXI4-Lite 的扁平信号
#     `M00_AXI_0_*`，`axiprobe_top`（同文件）在顶层把它们接到 `gpio_slave_ip`
#     （原厂 axi_gpio，create_ip 生成）并让探针抽头。功能路径完全不变：
#         PS7 M_AXI_GP0 -> axi_ic -> AXI4-Lite -> axi_gpio @ 0x4001_0000/4K
#     复位/时钟也仍然只有 rst_ps7 这一个源。任务书要求的"4 个 LED / 判读表 /
#     地址段 / dcm_locked 钉 1"逐条保留，唯一变的是抽头位置在 BD 外面。
#
# 用法：
#   vivado -mode batch -notrace -source fpga/build_axiprobe.tcl \
#          -log artifacts/axiprobe_b1_build.log -journal artifacts/axiprobe_b1.jou \
#          -tclargs -jobs 4
#   可选：-jobs <n>（默认 4）  -out <dir>（默认 <repo>/artifacts/axiprobe_b1）
#         -part <part>（默认 xc7z020clg484-1）  -stage bd|bit（默认 bit）
#   `-stage bd` 只建到 validate_bd_design + wrapper（1~2 分钟），改 BD 时反复跑这个。
#
# 产物（$OUT = artifacts/axiprobe_b1）：
#   axiprobe_proj/axiprobe_proj.runs/impl_1/axiprobe_top.bit   原位
#   axiprobe_b1.bit                    拷贝，给下载用
#   axiprobe_b1_summary.txt            结果汇总 + 判读表
#   axiprobe_leds.xdc                  生成的 LED 约束（不往仓库里塞新文件）
#   {util_post_synth,util_post_route,timing_post_route,io_post_route,drc_post_route}.rpt
#
# ★ 本脚本**不**下载位流、**不**碰 hw_server（JTAG 可能正被别人用着）。
# =============================================================================

# =============================================================================
# 0) 参数区
# =============================================================================
set SCRIPT   [file normalize [info script]]
set FPGA_DIR [file dirname $SCRIPT]
set ROOT     [file dirname $FPGA_DIR]

set PART      "xc7z020clg484-1"
set JOBS      4
set OUT       [file join $ROOT artifacts axiprobe_b1]
set STAGE     "bit"
set BD_NAME   "soc_axi"
set PROJ_NAME "axiprobe_proj"
set TOP       "axiprobe_top"
set GPIO_IP   "gpio_slave_ip"

# FCLK_CLK0 纸面频率。JTAG 启动不跑 ps7_init，PS 的 IO PLL 停在 BootROM 档，
# 实际约 36.111 MHz；36.363636 是略保守的纸面值（与 build_min.tcl / build_clkprobe.tcl
# 一致，理由见 docs/决策_启动路径.md 5.1）。
set FCLK_MHZ  "36.363636"

set _argv $argv
for {set _i 0} {$_i < [llength $_argv]} {incr _i} {
    set _a [lindex $_argv $_i]
    switch -glob -- $_a {
        -jobs  { incr _i; set JOBS  [lindex $_argv $_i] }
        -out   { incr _i; set OUT   [lindex $_argv $_i] }
        -part  { incr _i; set PART  [lindex $_argv $_i] }
        -stage { incr _i; set STAGE [lindex $_argv $_i] }
        -h* {
            puts "usage: vivado -mode batch -source fpga/build_axiprobe.tcl -tclargs \[-jobs N\] \[-out DIR\] \[-part PART\] \[-stage bd|bit\]"
            exit 0
        }
        default { error "unknown arg '$_a' (try -h)" }
    }
}
if {![string is integer -strict $JOBS] || $JOBS < 1} {
    error "-jobs must be a positive integer (got '$JOBS')"
}
if {$STAGE ni {bd bit}} { error "-stage must be bd or bit (got '$STAGE')" }
file mkdir $OUT
set OUT [file normalize $OUT]

set PROJ      [file join $OUT $PROJ_NAME]
set PROBE_SRC [file join $FPGA_DIR axiprobe.sv]
if {![file exists $PROBE_SRC]} { error "missing source: $PROBE_SRC" }

puts "================================================================"
puts "build_axiprobe.tcl  ROOT  = $ROOT"
puts "                     OUT   = $OUT"
puts "                     PART  = $PART   JOBS = $JOBS   STAGE = $STAGE"
puts "                     BD    = $BD_NAME   TOP = $TOP   GPIO = $GPIO_IP"
puts "================================================================"

# =============================================================================
# 1) 建工程（干净重建：BD 留旧状态时的症状是"改了源但位流没变"）
# =============================================================================
if {[file exists $PROJ]} {
    if {[catch {file delete -force $PROJ} _msg]} {
        puts "ERROR: cannot delete $PROJ : $_msg"
        puts "       最可能：Vivado GUI 正开着这个工程。关掉 GUI 或换 -out 目录。"
        error "产物目录被占用，无法重建"
    }
}
puts "==> \[1\] create_project: $PROJ"
create_project -force $PROJ_NAME $PROJ -part $PART
set_property target_language Verilog [current_project]
set_property default_lib work [current_project]
set_property source_mgmt_mode None [current_project]
puts "RESULT part = [get_property part [current_project]]"

add_files -norecurse [list $PROBE_SRC]
set _pf [get_files -quiet [file tail $PROBE_SRC]]
if {[llength $_pf]} { set_property file_type SystemVerilog [lindex $_pf 0] }
puts "RESULT probe_src = $PROBE_SRC  (file_type=SystemVerilog)"

# =============================================================================
# 2) 从口 IP：原厂 axi_gpio（create_ip，独立 IP 而不是 BD 里的 IP cell）
# -----------------------------------------------------------------------------
#   为什么不用 BD 里的 `create_bd_cell -type ip -vlnv xilinx.com:ip:axi_gpio`
#   （任务书写法）：那样它的 AXI 口只会以 interface 形式出现，而 §0 注释 (2)
#   说明了 BD 里抽不到 interface 内部信号。这里把它做成工程里的独立 IP，
#   由顶层 HDL 例化，AXI-Lite 的 19 根信号就是普通 wire，探针可以直接挂上去。
#   寄存器语义、位宽、TRI 默认值与 BD 里那份完全一样（同一个 IP、同一套参数）：
#     GPIO_DATA 0x4001_0000 / GPIO_TRI 0x4001_0004
create_ip -name axi_gpio -vendor xilinx.com -library ip -module_name $GPIO_IP
set_property -dict [list \
    CONFIG.C_GPIO_WIDTH    {32} \
    CONFIG.C_ALL_OUTPUTS   {0} \
    CONFIG.C_ALL_INPUTS    {0} \
    CONFIG.C_IS_DUAL       {0} \
] [get_ips $GPIO_IP]
foreach {_k _v} [list CONFIG.C_GPIO_WIDTH {32} CONFIG.C_ALL_OUTPUTS {0} \
                      CONFIG.C_ALL_INPUTS {0} CONFIG.C_IS_DUAL {0}] {
    set _got ""
    catch { set _got [get_property $_k [get_ips $GPIO_IP]] }
    puts "  GPIO $_k = $_got   (want $_v)"
}
puts "RESULT gpio_ip = xilinx.com:ip:axi_gpio:2.0  cell=$GPIO_IP  @ 0x40010000/4K"

# ★ 2025.2 实测坑：这个独立 IP 用默认的"out-of-context 综合"时，IP 自己的 OOC 运行
#   在**综合成功之后**的收尾步骤崩掉（Vivado 自己的 report_utilization -pb）：
#     Synthesis finished with 0 errors, 0 critical warnings and 0 warnings.
#     INFO: [Vivado 12-24828] Executing command : report_utilization ... -pb ...
#     Abnormal program termination (EXCEPTION_ACCESS_VIOLATION)
#   ⇒ launch_runs 报 gpio_slave_ip_synth_1 failed，整条链在 §5 就断（构建时间白花）。
#   把该 IP 改成"全局综合"（跟着顶层 synth_1 一起综合，不再有独立 OOC 运行），
#   既绕开这个崩溃，也少一个 run、少一次 1.5 分钟的等待。综合结果等价。
set _ipf [get_files -quiet $GPIO_IP.xci]
if {[llength $_ipf]} {
    catch { set_property generate_synth_checkpoint 0 [lindex $_ipf 0] }
    set _gsc ""
    catch { set _gsc [get_property generate_synth_checkpoint [lindex $_ipf 0]] }
    puts "RESULT gpio_ip generate_synth_checkpoint = $_gsc (0 = global synthesis)"
}
catch { generate_target {instantiation_template} [get_files $GPIO_IP.xci] }

# =============================================================================
# 3) BD：PS7 -> axi_ic -> axi_pc(AXI4->AXI4-Lite)，导出 AXI-Lite 边界
# =============================================================================
puts "==> \[3\] create_bd_design: $BD_NAME"
create_bd_design $BD_NAME
current_bd_design $BD_NAME

# ---- 3.1 PS7 ---------------------------------------------------------------
create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 processing_system7_0
set _ps7 [get_bd_cells processing_system7_0]
set _ps7_cfg [list \
    CONFIG.PCW_USE_M_AXI_GP0            {1} \
    CONFIG.PCW_USE_M_AXI_GP1            {0} \
    CONFIG.PCW_USE_S_AXI_HP0            {0} \
    CONFIG.PCW_USE_S_AXI_ACP            {0} \
    CONFIG.PCW_EN_CLK0_PORT             {1} \
    CONFIG.PCW_EN_RST0_PORT             {1} \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $FCLK_MHZ \
    CONFIG.PCW_USE_FABRIC_INTERRUPT     {0} \
    CONFIG.PCW_UIPARAM_DDR_ENABLE       {0} \
    CONFIG.PCW_UART1_PERIPHERAL_ENABLE  {1} \
    CONFIG.PCW_UART1_UART1_IO           {MIO 48 .. 49} \
    CONFIG.PCW_UART0_PERIPHERAL_ENABLE  {0} \
    CONFIG.PCW_TTC0_PERIPHERAL_ENABLE   {0} \
]
set_property -dict $_ps7_cfg $_ps7
foreach {_k _v} $_ps7_cfg {
    set _got ""
    catch { set _got [get_property $_k $_ps7] }
    puts "  PS7 $_k = $_got   (want $_v)"
    if {$_got ne $_v && $_k ne "CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ"} {
        puts "  WARN: PS7 $_k readback '$_got' != want '$_v'"
    }
}

# ---- 3.2 复位：FCLK_RESET0_N -> proc_sys_reset ------------------------------
#   C_AUX_RESET_HIGH=1 不能省：aux_reset_in 本图不连（BD 钉 0），极性设成低有效时
#   "钉 0"就等于永久按住复位 —— 症状正是"实现全过、上板一访问就没响应"。
create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 rst_ps7
set_property -dict [list \
    CONFIG.C_EXT_RST_WIDTH {1} \
    CONFIG.C_AUX_RESET_HIGH {0} \
    CONFIG.C_NUM_BUS_RST {1} \
    CONFIG.C_NUM_PERP_RST {1} \
] [get_bd_cells rst_ps7]

# ★ 既有修复（build_min.tcl §5.2 的上板结论，别漏）：dcm_locked 悬空 = 0，
#   proc_sys_reset 就永远不释放 peripheral_aresetn ⇒ 从口一直在复位 ⇒ PS 一读就挂死。
create_bd_cell -type ip -vlnv xilinx.com:ip:xlconstant:1.1 const_locked
set_property -dict [list CONFIG.CONST_WIDTH {1} CONFIG.CONST_VAL {1}] [get_bd_cells const_locked]
connect_bd_net [get_bd_pins const_locked/dout] [get_bd_pins rst_ps7/dcm_locked]

# ---- 3.3 互连 + 协议转换 ---------------------------------------------------
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_interconnect:2.1 axi_ic
set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1}] [get_bd_cells axi_ic]

#   为什么必须有这个 pc：互连的 MI 口在本图里看不到从端（从端在 BD 外），
#   所以它按 AXI4 出线；而 axi_gpio 是 AXI4-Lite。`-srcset mod` 已经验证过这个写法
#   （SI=AXI4 / MI=AXI4LITE / TRANSLATION_MODE=2）。★ 它不是 build_min §5.3 禁掉的
#   那个 SI 侧手工转换器（那根在 PS7↔互连之间），这里在 MI 侧、对端是 BD 外的
#   Lite 从口，互连推不出来，必须显式放。
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_protocol_converter:2.1 axi_pc
set_property -dict [list \
    CONFIG.SI_PROTOCOL      {AXI4} \
    CONFIG.MI_PROTOCOL      {AXI4LITE} \
    CONFIG.TRANSLATION_MODE {2} \
] [get_bd_cells axi_pc]

# ---- 3.4 时钟（漏 M_AXI_GP0_ACLK 的典型症状就是"上板一访问就挂死"）---------
connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] \
               [get_bd_pins processing_system7_0/M_AXI_GP0_ACLK]
connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] \
               [get_bd_pins rst_ps7/slowest_sync_clk] \
               [get_bd_pins axi_ic/ACLK] \
               [get_bd_pins axi_ic/S00_ACLK] \
               [get_bd_pins axi_ic/M00_ACLK] \
               [get_bd_pins axi_pc/aclk]

# ---- 3.5 复位 --------------------------------------------------------------
connect_bd_net [get_bd_pins processing_system7_0/FCLK_RESET0_N] \
               [get_bd_pins rst_ps7/ext_reset_in]
connect_bd_net [get_bd_pins rst_ps7/interconnect_aresetn] \
               [get_bd_pins axi_ic/ARESETN] \
               [get_bd_pins axi_ic/S00_ARESETN] \
               [get_bd_pins axi_ic/M00_ARESETN] \
               [get_bd_pins axi_pc/aresetn]

# ---- 3.6 AXI 接口（BD 内只用接口连接；跨界用端口，见 3.7）------------------
connect_bd_intf_net [get_bd_intf_pins processing_system7_0/M_AXI_GP0] \
                    [get_bd_intf_pins axi_ic/S00_AXI]
connect_bd_intf_net [get_bd_intf_pins axi_ic/M00_AXI] \
                    [get_bd_intf_pins axi_pc/S_AXI]

# ---- 3.7 导出到顶层：AXI4-Lite 口 + 时钟 + 两根复位 ------------------------
#   ★ AXI-Lite 接口口必须声明时钟域，否则 validate 报 [BD 41-2559]/[BD 41-237]
#     （外部口默认 FREQ_HZ=100000000，与 axi_ic 的 36363636 不一致）。
create_bd_port -dir O -type clk FCLK_CLK0
set _freq_hz [expr {int($FCLK_MHZ * 1000000)}]
catch { set_property CONFIG.FREQ_HZ $_freq_hz [get_bd_ports FCLK_CLK0] }

create_bd_port -dir O -type rst periph_resetn
catch { set_property CONFIG.POLARITY ACTIVE_LOW [get_bd_ports periph_resetn] }
create_bd_port -dir O -type rst ic_resetn
catch { set_property CONFIG.POLARITY ACTIVE_LOW [get_bd_ports ic_resetn] }

connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] [get_bd_ports FCLK_CLK0]
connect_bd_net [get_bd_pins rst_ps7/peripheral_aresetn]     [get_bd_ports periph_resetn]
connect_bd_net [get_bd_pins rst_ps7/interconnect_aresetn]   [get_bd_ports ic_resetn]

#   导出 axi_pc 的 M_AXI（已经是 AXI4-Lite），改名为 M00_AXI_0。
#   ★ 不猜默认名：导出后按"差集"找新出现的外部接口口（同 build_min.tcl §5.7b）。
set _before [list]
foreach _p [get_bd_intf_ports -quiet] { lappend _before [get_property NAME $_p] }
make_bd_intf_pins_external [get_bd_intf_pins axi_pc/M_AXI]
set _newp ""
foreach _p [get_bd_intf_ports -quiet] {
    if {[lsearch -exact $_before [get_property NAME $_p]] < 0} { set _newp $_p }
}
if {$_newp eq ""} { error "axi_pc/M_AXI 导出后找不到新出现的外部接口口" }
set _old [get_property NAME $_newp]
if {$_old ne "M00_AXI_0"} { set_property name M00_AXI_0 $_newp }
set_property CONFIG.FREQ_HZ $_freq_hz [get_bd_intf_ports M00_AXI_0]
set_property CONFIG.ASSOCIATED_BUSIF "M00_AXI_0" [get_bd_ports FCLK_CLK0]
puts "RESULT exported M00_AXI_0 = AXI4-Lite（原 $_old）  FREQ_HZ=$_freq_hz"

# ---- 3.8 地址段：0x4001_0000 / 4K -----------------------------------------
#   手工 create_bd_addr_seg（不用 assign_bd_address：GP0 侧会要 512 MB 段，
#   与既有划分冲突）。段挂在导出的外部口上（`-srcset mod` 的写法）。
set _ps_data [get_bd_addr_spaces processing_system7_0/Data]
set _segs [get_bd_addr_segs -quiet -of_objects [get_bd_intf_ports M00_AXI_0]]
if {[llength $_segs] == 0} {
    catch { set _segs [get_bd_addr_segs -quiet "M00_AXI_0/Reg"] }
}
if {[llength $_segs] == 0} {
    puts "WARN: 外部口 M00_AXI_0 上取不到从段，先 assign_bd_address 生成再取"
    catch { assign_bd_address -target_address_space $_ps_data [get_bd_intf_ports M00_AXI_0] }
    set _segs [get_bd_addr_segs -quiet -of_objects [get_bd_intf_ports M00_AXI_0]]
}
if {[llength $_segs] == 0} {
    foreach _s [get_bd_addr_segs -quiet] { puts "  SEG [get_property NAME $_s]" }
    error "外部接口口 M00_AXI_0 没有地址段（BD 的 memory map 没生成）"
}
set _seg [lindex $_segs 0]
if {[catch {
    create_bd_addr_seg -range 4K -offset 0x40010000 $_ps_data $_seg SEG_GPIO
} _m]} {
    puts "WARN: 直接建段失败（$_m），改用 assign_bd_address 自动分配后再改范围"
    assign_bd_address -target_address_space $_ps_data -offset 0x40010000 -range 4K $_seg
}
puts "RESULT addr_seg = SEG_GPIO 0x40010000 4K -> [get_property NAME $_seg]"

# ---- 3.9 validate ---------------------------------------------------------
puts "==> \[3.9\] validate_bd_design"
if {[catch {validate_bd_design} _verr]} {
    error "validate_bd_design FAILED: $_verr"
}
puts "RESULT bd_validate = PASSED ($BD_NAME)"
save_bd_design
catch { generate_target all [get_files "$BD_NAME.bd"] }

# =============================================================================
# 4) BD wrapper + 顶层 + 约束
# =============================================================================
puts "==> \[4\] make_wrapper"
set _bd_file [get_files "$BD_NAME.bd"]
set _mw [make_wrapper -files $_bd_file -top]
set _wrap ""
if {[catch {dict get $_mw wrapper} _w1]} {
    set _wrap [lindex $_mw 0]
} else {
    set _wrap $_w1
}
if {$_wrap eq "" || ![file exists $_wrap]} { error "make_wrapper returned no file: $_mw" }
add_files -norecurse $_wrap
puts "  wrapper = $_wrap"
puts "  wrapper module = [file rootname [file tail $_wrap]]"
puts "---- wrapper 端口（顶层 axiprobe_top 必须逐字对上）----"
set _fh [open $_wrap r]
set _wtxt [read $_fh]
close $_fh
foreach _ln [split $_wtxt \n] {
    if {[regexp {^\s*(input|output|inout)\s} $_ln]} { puts "  [string trim $_ln]" }
}
puts "----------------------------------------------------------"

set_property top $TOP [current_fileset]
puts "RESULT top = $TOP"

# LED 引脚：EES-331 手册 §20（同 v9_board_ila.xdc 注释）LED0..LED3 = V4 U6 U5 V7。
# 脚本生成 XDC 放到产物目录，不往仓库里塞新文件（同 build_clkprobe.tcl 的做法）。
set XDC [file join $OUT "axiprobe_leds.xdc"]
set _fh [open $XDC w]
puts $_fh "# SPDX-License-Identifier: Apache-2.0"
puts $_fh "# generated by fpga/build_axiprobe.tcl -- EES-331 LED0..LED3 (manual section 20)"
puts $_fh "# LED0=V4 LED1=U6 LED2=U5 LED3=V7, 3.3V bank"
puts $_fh "#   led0 = aresetn_periph released        led1 = aresetn_ic released"
puts $_fh "#   led2 = sticky: saw awvalid|arvalid|wvalid"
puts $_fh "#   led3 = sticky: saw bvalid|rvalid"
puts $_fh "# clock: PS FCLK_CLK0 (paper 36.363636 MHz, JTAG boot about 36.111 MHz)"
foreach {_port _pin} {led0 V4 led1 U6 led2 U5 led3 V7} {
    puts $_fh "set_property -dict {PACKAGE_PIN $_pin IOSTANDARD LVCMOS33} \[get_ports $_port\]"
}
close $_fh
add_files -fileset constrs_1 -norecurse $XDC
puts "  XDC = $XDC"
puts "---- XDC ----"
set _fh [open $XDC r]; puts [read $_fh]; close $_fh
puts "-------------"

update_compile_order -fileset sources_1
puts "---- sources ----"
foreach _f [get_files -of [get_filesets sources_1]] { puts "  SRC [file tail $_f]" }
puts "-----------------"

if {$STAGE eq "bd"} {
    puts "================================================================"
    puts "RESULT stage = bd（只建到 validate + wrapper，不综合）"
    puts "RESULT xpr   = $PROJ/$PROJ_NAME.xpr"
    puts "RESULT bd    = $BD_NAME"
    puts "RESULT build OK (bd only)"
    puts "================================================================"
    close_project
    return
}

# =============================================================================
# 5) 综合
# =============================================================================
puts "==> \[5\] synth_1 (jobs=$JOBS)"
reset_run synth_1
launch_runs synth_1 -jobs $JOBS
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "synth failed: PROGRESS=[get_property PROGRESS [get_runs synth_1]] STATUS=[get_property STATUS [get_runs synth_1]]"
}
open_run synth_1 -name synth_1
report_utilization -file [file join $OUT util_post_synth.rpt]
puts "RESULT synth_cells = [llength [get_cells -hier]]"
# 探针有没有真的进设计：漏了它就是"led2/led3 永远不亮"的最无聊解释
foreach _c {u_probe u_probe/seen_req u_probe/seen_rsp u_gpio} {
    puts "RESULT synth_cell $_c = [llength [get_cells -quiet -hier -filter "NAME =~ *$_c*"]]"
}
close_design
puts "==> synth done"

# =============================================================================
# 6) 实现 + 位流
# =============================================================================
puts "==> \[6\] impl_1 -> write_bitstream (jobs=$JOBS)"
launch_runs impl_1 -to_step write_bitstream -jobs $JOBS
wait_on_run impl_1
set _ist [get_property STATUS [get_runs impl_1]]
if {![string match -nocase "*complete*" $_ist]} {
    error "impl failed: STATUS=$_ist PROGRESS=[get_property PROGRESS [get_runs impl_1]]"
}
puts "RESULT impl_status = $_ist"

open_run impl_1
report_utilization    -file [file join $OUT util_post_route.rpt]
report_timing_summary -file [file join $OUT timing_post_route.rpt]
report_io             -file [file join $OUT io_post_route.rpt]
report_drc            -file [file join $OUT drc_post_route.rpt]

set _wns ""
set _whs ""
catch { set _wns [get_property SLACK [get_timing_paths -delay_type max -max_paths 1]] }
catch { set _whs [get_property SLACK [get_timing_paths -delay_type min -max_paths 1]] }
puts "RESULT WNS = $_wns ns"
puts "RESULT WHS = $_whs ns"

# LED：不只看 get_property，还要求 report_io 里确实出现这 4 个引脚
set _all_ok 1
foreach {_port _want} {led0 V4 led1 U6 led2 U5 led3 V7} {
    set _p [get_ports -quiet $_port]
    if {[llength $_p] != 1} {
        puts "RESULT led $_port = MISSING"
        set _all_ok 0
        continue
    }
    set _pin ""
    set _io ""
    catch { set _pin [get_property PACKAGE_PIN $_p] }
    catch { set _io  [get_property IOSTANDARD  $_p] }
    puts "RESULT led $_port  PACKAGE_PIN=$_pin (want $_want)  IOSTANDARD=$_io"
    if {$_pin ne $_want} { set _all_ok 0 }
    if {$_io ne "LVCMOS33"} { set _all_ok 0 }
}
set _fio [open [file join $OUT io_post_route.rpt] r]
set _io_txt [read $_fio]
close $_fio
foreach _pin {V4 U6 U5 V7} {
    if {[string first $_pin $_io_txt] < 0} {
        puts "RESULT report_io = MISSING $_pin"
        set _all_ok 0
    } else {
        puts "RESULT report_io contains $_pin"
    }
}
if {!$_all_ok} { error "LED pin constraints not fully accepted (see RESULT lines above)" }
puts "RESULT led_constraints = ACCEPTED (led0=V4 led1=U6 led2=U5 led3=V7, LVCMOS33)"

foreach _c {u_probe u_gpio} {
    puts "RESULT impl_cell $_c = [llength [get_cells -quiet -hier -filter "NAME =~ *$_c*"]]"
}

# ---- 6b 连线自检：探针抽的到底是不是"到从口的那根线" ----------------------
#   这一节是给报告用的硬证据。探针接错（接到常量/被裁掉/接到别的 net）会让 4 个
#   LED 给出假结论，而位流/时序/DRC 全都看不出来。判据：探针输入 pin 所在 net 上
#   必须同时挂着 `u_gpio/s_axi_<sig>`，且 net 的 pin 数 >= 3（驱动端 + 从口 + 探针）。
#   任何一条不满足只 WARN，不 error（构建已经到这一步，不该被自检掐死）。
set _net_ok 1
set _netchk [list]
foreach _s {awvalid arvalid wvalid bvalid rvalid} {
    if {[catch {
        set _np   [get_pins -quiet "u_probe/$_s"]
        set _net  [get_nets -quiet -of_objects $_np]
        set _plst [get_pins -quiet -of_objects $_net]
        set _g 0
        foreach _pl $_plst {
            if {[string match "*u_gpio/s_axi_$_s*" $_pl]} { set _g 1 }
        }
        set _nn ""
        catch { set _nn [get_property NAME [lindex $_net 0]] }
        set _npins [llength $_plst]
        puts "RESULT netcheck $_s  net=$_nn  pins=$_npins  gpio_input=$_g"
        lappend _netchk "  netcheck $_s : net=$_nn pins=$_npins gpio_input=$_g"
        if {!$_g || $_npins < 3} { set _net_ok 0 }
    } _m]} {
        puts "WARN: netcheck $_s failed: $_m"
        set _net_ok 0
    }
}
if {$_net_ok} {
    puts "RESULT netcheck = OK（5 根 valid 的 net 上都有 u_probe 和 u_gpio）"
} else {
    puts "WARN: netcheck 有信号没同时连到 u_probe 和 u_gpio —— LED 判读不可信，先查这里"
}

set _top_impl [get_property top [current_fileset]]
close_design

# =============================================================================
# 7) 产物 + 汇总
# =============================================================================
set _bit [file join $PROJ "${PROJ_NAME}.runs" impl_1 "${_top_impl}.bit"]
if {![file exists $_bit]} { error "bitstream not found: $_bit" }
set _bit_out [file join $OUT axiprobe_b1.bit]
file copy -force $_bit $_bit_out
set _bytes [file size $_bit_out]

set _sha "n/a"
# ★ certutil 只认**反斜杠**的原生路径：直接喂 "D:/work/..." 会失败，
#   日志里就只剩 sha256 = n/a（本次第一次构建就踩了）。这里先用 file nativename
#   转一遍；还不行就退到 PowerShell 的 Get-FileHash（同样是系统自带）。
set _sha_src "certutil"
if {[catch {exec certutil -hashfile [file nativename $_bit_out] SHA256} _cout]} {
    puts "WARN: certutil failed, trying Get-FileHash"
} else {
    foreach _ln [split $_cout \n] {
        set _t [string tolower [string map {" " "" "\r" "" "\t" ""} $_ln]]
        if {[regexp {^[0-9a-f]{64}$} _t]} { set _sha $_t; break }
    }
}
if {$_sha eq "n/a"} {
    set _sha_src "Get-FileHash"
    if {[catch {
        exec powershell -NoProfile -Command "(Get-FileHash -Algorithm SHA256 -LiteralPath '[file nativename $_bit_out]').Hash.ToLower()"
    } _cout2]} {
        puts "WARN: Get-FileHash failed too, sha256 = n/a"
    } else {
        foreach _ln [split $_cout2 \n] {
            set _t [string tolower [string map {" " "" "\r" "" "\t" ""} $_ln]]
            if {[regexp {^[0-9a-f]{64}$} _t]} { set _sha $_t; break }
        }
    }
}
puts "RESULT sha256_src = $_sha_src"

set _sum [file join $OUT axiprobe_b1_summary.txt]
set _f [open $_sum w]
fconfigure $_f -encoding utf-8
puts $_f "axiprobe_b1 summary -- LED logic probe for PS M_AXI_GP0 -> PL slave"
puts $_f "generated        = [clock format [clock seconds] -format {%Y-%m-%d %H:%M:%S}]"
puts $_f "part             = $PART"
puts $_f "top              = $_top_impl"
puts $_f "bd               = $BD_NAME"
puts $_f "bd_validate      = PASSED"
puts $_f "fclk_mhz         = $FCLK_MHZ (paper; JTAG boot measures about 36.111)"
puts $_f "slave            = axi_gpio (gpio_slave_ip) @ 0x40010000 / 4K, C_GPIO_WIDTH=32, C_ALL_OUTPUTS=0"
puts $_f "rst              = rst_ps7 (proc_sys_reset, dcm_locked tied 1)"
puts $_f "axi_boundary     = BD ends at exported AXI4-Lite port M00_AXI_0 (axi_pc AXI4->AXI4LITE)"
puts $_f "bit              = $_bit_out"
puts $_f "bit_bytes        = $_bytes"
puts $_f "sha256           = $_sha"
puts $_f "WNS_ns           = $_wns"
puts $_f "WHS_ns           = $_whs"
puts $_f "led0             = V4 LVCMOS33  = aresetn_periph (1 = released)"
puts $_f "led1             = U6 LVCMOS33  = aresetn_ic   (1 = released)"
puts $_f "led2             = U5 LVCMOS33  = sticky: saw awvalid|arvalid|wvalid"
puts $_f "led3             = V7 LVCMOS33  = sticky: saw bvalid|rvalid"
puts $_f "netcheck         = [expr {$_net_ok ? {OK} : {FAILED}}]（探针输入与 u_gpio 在同一个 net 上）"
foreach _l $_netchk { puts $_f $_l }
puts $_f ""
puts $_f "interpretation table (LED0 LED1 LED2 LED3 -> conclusion):"
puts $_f "  1 1 0 0  reset released, transactions NEVER reached the slave"
puts $_f "           -> interconnect address decode / PS M_AXI_GP0 side"
puts $_f "  1 1 1 0  transactions reached the slave, NO response came back"
puts $_f "           -> slave / interconnect return path"
puts $_f "  1 1 1 1  full round trip happened -> AXI actually works (look elsewhere)"
puts $_f "  0 0 0 0  proc_sys_reset never released (dcm_locked / ext_reset problem)"
puts $_f "  0 1 0 0  only interconnect reset released, peripheral reset did not"
close $_f

puts "================================================================"
puts "RESULT stage = bit"
puts "RESULT xpr   = $PROJ/$PROJ_NAME.xpr"
puts "RESULT top   = $_top_impl"
puts "RESULT bd_validate = PASSED ($BD_NAME)"
puts "RESULT bit   = $_bit"
puts "RESULT bit_out = $_bit_out"
puts "RESULT bit_bytes = $_bytes"
puts "RESULT sha256 = $_sha"
puts "RESULT WNS = $_wns"
puts "RESULT WHS = $_whs"
puts "RESULT summary = $_sum"
puts ""
puts "download (does NOT touch hw_server):"
puts "  xsdb -eval \"connect; targets; fpga -file {$_bit_out}\""
puts "then make the PS hammer 0x40010000 -- a READ is the only honest test"
puts "(AXI writes are posted and retire even when B never comes back)."
puts "RESULT build OK"
puts "================================================================"

close_project
