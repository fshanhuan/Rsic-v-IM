# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# fpga/build_autoprobe.tcl -- 对照组：**纯 Vivado 标准 apply_bd_automation 流程**
#   的 PS7 + AXI GPIO，GPIO 输出直接拉 LED。
# -----------------------------------------------------------------------------
# 目的（只回答一个问题）：
#   手写 BD（build_min.tcl / build_axiprobe.tcl）在真板上访问 AXI 一律无响应。
#   本设计把"互连 / proc_sys_reset / 地址段 / 时钟复位连接"全部交给 Vivado 的
#   apply_bd_automation 生成 —— 也就是 Vivado 自己认的标准接法。
#
#   判读：PS 写 GPIO_DATA（地址见 summary/日志 addr_seg 行）的 bit0 = 1，
#     led[0] / V4 亮  -> 事务真的落到了 AXI 从口（地址译码 + W 握手都通过）；
#     led[0] 不亮     -> 这条最标准的路径也不通，问题在 PS 侧初始化/时钟复位，
#                        不可能是"手写 BD 接错"。
#
# 与任务书完全一致的硬性要求：
#   part xc7z020clg484-1，BD 名 soc_auto，PCW_USE_M_AXI_GP0=1，
#   PCW_FPGA0_PERIPHERAL_FREQMHZ=36.363636，PCW_UART1_UART1_IO="MIO 48 .. 49"。
#
# 结构（全部由 automation 长出来，脚本不手工建互连/复位/地址段）：
#   apply_bd_automation processing_system7  -> FIXED_IO / DDR 变外部端口
#   create_bd_cell axi_gpio (4 位全输出)
#   apply_bd_automation axi4                -> axi_interconnect + proc_sys_reset
#                                              + FCLK_CLK0/复位连线 + 地址段
#   create_bd_port led[3:0] <- gpio/gpio_io_o
#   make_wrapper -> 顶层 autoprobe_top（fpga/autoprobe_top.sv）只接 led
#
# ★ 本脚本**不**手写 create_bd_addr_seg / assign_bd_address / proc_sys_reset /
#   axi_interconnect / connect_bd_net 时钟复位 —— 这正是要对照的地方。
#   脚本只在最后**读取**并打印 automation 生成的结果（地址段、复位参数、连线）。
# ★ 本脚本**不**下载位流、**不**碰 hw_server。
#
# 用法：
#   vivado -mode batch -notrace -source fpga/build_autoprobe.tcl \
#          -log artifacts/autoprobe_b1_build.log \
#          -journal artifacts/autoprobe_b1.jou -tclargs -jobs 4
#   可选：-jobs <n>（默认 4）  -out <dir>（默认 <repo>/artifacts/autoprobe_b1）
#         -part <part>（默认 xc7z020clg484-1）  -stage bd|bit（默认 bit）
#   `-stage bd` 只建到 validate + wrapper（约 1~2 分钟），改 BD 时先跑这个。
#
# 产物（$OUT = artifacts/autoprobe_b1）：
#   autoprobe_proj/autoprobe_proj.runs/impl_1/autoprobe_top.bit   原位
#   autoprobe_b1.bit                   拷贝，给下载用
#   autoprobe_b1_summary.txt           结果汇总 + 判读表
#   bd_addr_map.txt                    automation 生成的地址段（get_bd_addr_segs）
#   autoprobe_leds.xdc                 生成的 LED 约束（不往仓库里塞新文件）
#   {util_post_synth,util_post_route,timing_post_route,io_post_route,drc_post_route}.rpt
# =============================================================================

# =============================================================================
# 0) 参数区
# =============================================================================
set SCRIPT   [file normalize [info script]]
set FPGA_DIR [file dirname $SCRIPT]
set ROOT     [file dirname $FPGA_DIR]

set PART      "xc7z020clg484-1"
set JOBS      4
set OUT       [file join $ROOT artifacts autoprobe_b1]
set STAGE     "bit"
set BD_NAME   "soc_auto"
set PROJ_NAME "autoprobe_proj"
set TOP       "autoprobe_top"

# GPIO 位宽。任务书给了两条路：C_GPIO_WIDTH=32 + 顶层取低 4 位（BD 里做不了 slice，
# 得在 HDL 里切），或者直接 4 位。这里取 **4 位**：gpio_io_o 与 BD 端口 led 同宽，
# 一条 connect_bd_net 就够，PL 侧没有 RTL，判读最简单。
#   bit0 -> led[0]/V4, bit1 -> U6, bit2 -> U5, bit3 -> V7
set GPIO_W    4

# FCLK_CLK0 纸面频率。JTAG 启动不跑 ps7_init，PS 的 IO PLL 停在 BootROM 档，
# 实际约 36.111 MHz；36.363636 是略保守的纸面值（与 build_min.tcl /
# build_clkprobe.tcl / build_axiprobe.tcl 一致，见 docs/决策_启动路径.md 5.1）。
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
            puts "usage: vivado -mode batch -source fpga/build_autoprobe.tcl -tclargs \[-jobs N\] \[-out DIR\] \[-part PART\] \[-stage bd|bit\]"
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

set PROJ    [file join $OUT $PROJ_NAME]
set TOP_SRC [file join $FPGA_DIR autoprobe_top.sv]
if {![file exists $TOP_SRC]} { error "missing source: $TOP_SRC" }

puts "================================================================"
puts "build_autoprobe.tcl  ROOT  = $ROOT"
puts "                     OUT   = $OUT"
puts "                     PART  = $PART   JOBS = $JOBS   STAGE = $STAGE"
puts "                     BD    = $BD_NAME   TOP = $TOP   GPIO_W = $GPIO_W"
puts "================================================================"

# =============================================================================
# 1) 建工程（每次干净重建；BD 留旧状态时的典型症状是"改了源但位流没变"）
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

# =============================================================================
# 2) BD `soc_auto`：先只放 PS7，按任务书设 3 个关键参数
# -----------------------------------------------------------------------------
# 注意：这里**只**设置 PS7 参数，不加任何连线；FIXED_IO/DDR 由 §2b 的 automation
# 变外部端口，M_AXI_GP0 由 §3b 的 automation 连互连。
# =============================================================================
puts "==> \[2\] create_bd_design: $BD_NAME"
create_bd_design $BD_NAME
current_bd_design $BD_NAME

create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 processing_system7_0
set _ps7 [get_bd_cells processing_system7_0]

# 任务书 3 条必须命中外，另外把 M_AXI_GP1 / S_AXI_HP0 / S_AXI_ACP 关掉（本设计
# 不用），并显式打开 CLK0 / RST0 —— axi4 automation 的 Clk "Auto" 要用 FCLK_CLK0，
# 复位要用 FCLK_RESET0_N，关掉端口它就没东西可连。
set _ps7_cfg [list \
    CONFIG.PCW_USE_M_AXI_GP0            {1} \
    CONFIG.PCW_USE_M_AXI_GP1            {0} \
    CONFIG.PCW_USE_S_AXI_HP0            {0} \
    CONFIG.PCW_USE_S_AXI_ACP            {0} \
    CONFIG.PCW_EN_CLK0_PORT             {1} \
    CONFIG.PCW_EN_RST0_PORT             {1} \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ $FCLK_MHZ \
    CONFIG.PCW_USE_FABRIC_INTERRUPT     {0} \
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

# ---- 2b) ★ PS7 automation：make_external FIXED_IO,DDR；不套 board preset ----
#   apply_board_preset 0 是必须的：套 preset 会把 PS 参数（时钟/外设/DDR）覆盖成
#   板级默认值，任务书要求的 36.363636 / MIO48-49 就没了。
puts "==> \[2b\] apply_bd_automation: processing_system7 (FIXED_IO, DDR external)"
if {[catch {
    apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 \
        -config {make_external "FIXED_IO, DDR" apply_board_preset "0" Master "Disable" Slave "Disable"} \
        [get_bd_cells processing_system7_0]
} _ps7_auto_msg]} {
    puts "ERROR: PS7 automation failed: $_ps7_auto_msg"
    error "apply_bd_automation (processing_system7) FAILED"
}
puts "  PS7 automation returned: $_ps7_auto_msg"
puts "---- BD intf ports after PS7 automation ----"
foreach _p [get_bd_intf_ports -quiet] {
    puts "  IFPORT [get_property NAME $_p]  vlnv=[get_property VLNV $_p]"
}

# =============================================================================
# 3) AXI GPIO 从口（4 位全输出） + ★ AXI4 automation 连到 PS7 M_AXI_GP0
# =============================================================================
puts "==> \[3\] create axi_gpio: width=$GPIO_W all_outputs=1 is_dual=0"
create_bd_cell -type ip -vlnv xilinx.com:ip:axi_gpio:2.0 gpio
set _gpio [get_bd_cells gpio]
set_property -dict [list \
    CONFIG.C_GPIO_WIDTH  $GPIO_W \
    CONFIG.C_ALL_OUTPUTS {1} \
    CONFIG.C_IS_DUAL     {0} \
] $_gpio
foreach {_k _v} [list CONFIG.C_GPIO_WIDTH $GPIO_W CONFIG.C_ALL_OUTPUTS {1} CONFIG.C_IS_DUAL {0}] {
    set _got ""
    catch { set _got [get_property $_k $_gpio] }
    puts "  GPIO $_k = $_got   (want $_v)"
    if {[string trim $_got] ne [string trim $_v]} {
        puts "  WARN: GPIO $_k readback '$_got' != want '$_v'"
    }
}
puts "RESULT gpio_cell = gpio (xilinx.com:ip:axi_gpio:2.0) C_GPIO_WIDTH=$GPIO_W C_ALL_OUTPUTS=1"

# ---- 3b) ★★ 关键一步：AXI4 automation ------------------------------------
#   这一条命令要 automation 自己完成：
#     - 建 axi_interconnect（intc_ip Auto）
#     - 建 proc_sys_reset，并把 FCLK_CLK0/FCLK_RESET0_N 接上去
#     - 接 gpio 的 s_axi_aclk / s_axi_aresetn
#     - 分配地址段（等价于 assign_bd_address）
#   脚本**不**做以上任何一件事，只事后读取结果（§3e）。
#
#   命令按任务书原文；2025.2 个别版本对 "Clk Auto" 这种简写不认（只认
#   Clk_master/Clk_slave/Clk_xbar），所以失败时自动退回显式键再试一次，
#   两条日志都留在 build log 里，方便判断到底走的哪条。
puts "==> \[3b\] apply_bd_automation: axi4 (Master=M_AXI_GP0, Clk=Auto, intc_ip=Auto)"
set _axi_auto_cmd "task-a"
if {[catch {
    apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
        -config {Master "/processing_system7_0/M_AXI_GP0" Clk "Auto" intc_ip "Auto"} \
        [get_bd_intf_pins gpio/S_AXI]
} _axi_auto_msg]} {
    puts "WARN: automation with {Clk Auto} failed: $_axi_auto_msg"
    puts "      retry with {Clk_master/Clk_slave/Clk_xbar Auto}"
    set _axi_auto_cmd "task-b (explicit clock keys)"
    if {[catch {
        apply_bd_automation -rule xilinx.com:bd_rule:axi4 \
            -config {Master "/processing_system7_0/M_AXI_GP0" Clk_master "Auto" Clk_slave "Auto" Clk_xbar "Auto" intc_ip "Auto"} \
            [get_bd_intf_pins gpio/S_AXI]
    } _axi_auto_msg2]} {
        puts "ERROR: both automation attempts failed: $_axi_auto_msg2"
        error "apply_bd_automation (axi4) FAILED"
    }
    set _axi_auto_msg $_axi_auto_msg2
}
puts "  axi4 automation used: $_axi_auto_cmd"
puts "  axi4 automation returned: $_axi_auto_msg"

# automation 到底建了什么：把 BD 里所有 cell 打出来（这是报告的证据之一）
puts "---- BD cells after automation ----"
foreach _c [get_bd_cells -quiet] {
    puts "  CELL [get_property NAME $_c]  vlnv=[get_property VLNV $_c]"
}

# 自检：automation 必须自己长出这几样东西，否则说明流程没按预期走
set _ic 0
set _rst 0
foreach _c [get_bd_cells -quiet] {
    set _v ""
    catch { set _v [get_property VLNV $_c] }
    if {[string match "*axi_interconnect*" $_v]} { incr _ic }
    if {[string match "*proc_sys_reset*" $_v]} { incr _rst }
}
puts "RESULT auto_interconnect_count = $_ic"
puts "RESULT auto_proc_sys_reset_count = $_rst"
if {$_ic < 1} { error "automation 没有生成 axi_interconnect —— 流程异常，先看上面的 log" }
if {$_rst < 1} { error "automation 没有生成 proc_sys_reset —— 流程异常，先看上面的 log" }

# =============================================================================
# 3c) GPIO 输出 -> BD 端口 led[3:0]
# =============================================================================
puts "==> \[3c\] create_bd_port led\[[expr {$GPIO_W-1}]:0\] <- gpio/gpio_io_o"
if {[catch {
    create_bd_port -dir O -type data -from [expr {$GPIO_W-1}] -to 0 led
} _e]} {
    puts "WARN: create_bd_port -from/-to failed ($_e)；改用 make_bd_pins_external"
    make_bd_pins_external [get_bd_pins gpio/gpio_io_o]
    set _newp ""
    foreach _p [get_bd_ports -quiet] {
        if {[get_property NAME $_p] ni {led}} { set _newp $_p }
    }
    if {$_newp ne ""} { set_property name led $_newp }
}
set _ledp [get_bd_ports -quiet led]
if {[llength $_ledp] != 1} { error "BD 端口 led 不存在（create_bd_port 失败）" }
connect_bd_net [get_bd_pins gpio/gpio_io_o] $_ledp
puts "  BD port led: dir=[get_property DIR $_ledp] type=[get_property TYPE $_ledp]"

# =============================================================================
# 3d) validate + save
# =============================================================================
puts "==> \[3d\] validate_bd_design"
if {[catch {validate_bd_design} _verr]} {
    error "validate_bd_design FAILED: $_verr"
}
puts "RESULT bd_validate = PASSED ($BD_NAME)"
save_bd_design
catch { generate_target all [get_files "$BD_NAME.bd"] }

# =============================================================================
# 3e) 读取 automation 生成的结果（只读，不改）——报告的证据全在这里
# =============================================================================
puts "================================================================"
puts "==> \[3e\] automation 生成结果（只读取/打印，不修改）"
puts "================================================================"

# ---- (1) 地址段：automation 自己分配的，脚本没写过 assign_bd_address ---------
set _ps_data [get_bd_addr_spaces -quiet processing_system7_0/Data]
if {[llength $_ps_data] != 1} { error "找不到 PS7 的 Data 地址空间" }
set _segs [get_bd_addr_segs -quiet -of_objects $_ps_data]
if {[llength $_segs] == 0} {
    foreach _s [get_bd_addr_segs -quiet] { puts "  SEG(all) [get_property NAME $_s]" }
    error "automation 没有生成地址段（GP0/Data 空间里没有任何 segment）"
}

set _am [file join $OUT bd_addr_map.txt]
set _f [open $_am w]
puts $_f "# address map generated by apply_bd_automation (read back with get_bd_addr_segs)"
puts $_f "# this script never calls create_bd_addr_seg / assign_bd_address"
puts $_f "# master address space: [get_property NAME [lindex $_ps_data 0]]"
puts $_f ""
close $_f

set _gpio_base ""
set _gpio_range ""
puts "---- automation address map (PS7 /Data) ----"
foreach _seg $_segs {
    set _nm  ""
    set _off ""
    set _rng ""
    catch { set _nm  [get_property NAME   $_seg] }
    catch { set _off [get_property OFFSET $_seg] }
    catch { set _rng [get_property RANGE  $_seg] }
    puts "  ADDR_SEG $_nm  OFFSET=$_off  RANGE=$_rng"
    set _f [open $_am a]
    puts $_f "SEG  $_nm  OFFSET=$_off  RANGE=$_rng"
    close $_f
    if {[string match -nocase "*gpio*" $_nm]} {
        set _gpio_base  $_off
        set _gpio_range $_rng
    }
}
if {$_gpio_base eq ""} {
    # 段名不一定带 gpio（有的版本叫 SEG_Reg）：退一步，取唯一一段
    puts "WARN: 段名里没有 gpio 字样，取第一个 segment 作为 GPIO 段"
    set _gpio_base  [get_property OFFSET [lindex $_segs 0]]
    set _gpio_range [get_property RANGE  [lindex $_segs 0]]
}
puts "RESULT addr_seg_gpio_base  = $_gpio_base"
puts "RESULT addr_seg_gpio_range = $_gpio_range"
puts "RESULT gpio_data_addr = [format 0x%08X [expr {$_gpio_base}]]  (GPIO_DATA, offset 0x0)"
puts "RESULT gpio_tri_addr  = [format 0x%08X [expr {$_gpio_base + 4}]]  (GPIO_TRI,  offset 0x4)"
set _f [open $_am a]
puts $_f ""
puts $_f "GPIO_DATA = [format 0x%08X [expr {$_gpio_base}]]  (offset 0x0)"
puts $_f "GPIO_TRI  = [format 0x%08X [expr {$_gpio_base + 4}]]  (offset 0x4)"
close $_f

# 官方报告命令（不同版本命令名/可用性不一，有就出，没有就跳过，不影响构建）
foreach _rc {report_bd_addr report_address} {
    if {[llength [info commands $_rc]]} {
        catch { $_rc -file [file join $OUT "${_rc}.rpt"] }
        puts "  ran $_rc -> [file join $OUT "${_rc}.rpt"]"
    }
}

# ---- (2) proc_sys_reset：参数 + dcm_locked 的实际连线 ----------------------
#   回答报告里的问题："automation 生成的 proc_sys_reset 的 C_EXT_RESET_HIGH 是多少？
#   dcm_locked 接到哪里？"
#   ★ 2025.2 实测：BD 里 dcm_locked **没有 net**（automation 不建 xlconstant），
#     BD 生成 HDL 时把这个未接输入钉成 1'b1（= 已锁定）。所以"到底怎么接的"必须看
#     生成后的 soc_auto.v，只看 .bd 会以为它悬空。两份证据下面都打出来。
puts "---- automation proc_sys_reset cells ----"
set _rst_cells [list]
foreach _c [get_bd_cells -quiet] {
    set _v ""
    catch { set _v [get_property VLNV $_c] }
    if {[string match "*proc_sys_reset*" $_v]} { lappend _rst_cells $_c }
}
set _rst_name ""; set _rst_ext ""; set _rst_aux ""; set _dcm_tie ""
foreach _c $_rst_cells {
    puts "  RST_CELL [get_property NAME $_c]  vlnv=[get_property VLNV $_c]"
    foreach _p {CONFIG.C_EXT_RESET_HIGH CONFIG.C_EXT_RST_WIDTH CONFIG.C_AUX_RESET_HIGH \
                CONFIG.C_NUM_BUS_RST CONFIG.C_NUM_PERP_RST} {
        set _pv ""
        catch { set _pv [get_property $_p $_c] }
        puts "  RST_PROP [get_property NAME $_c] $_p = $_pv"
    }
    # dcm_locked 引脚上挂的是哪根网、网上的驱动 pin 是谁
    set _dl [get_bd_pins -quiet "$_c/dcm_locked"]
    if {[llength $_dl] == 0} {
        puts "  WARN: $_c 没有 dcm_locked 引脚"
        continue
    }
    set _dlp [lindex $_dl 0]
    puts "  RST_PIN  $_c/dcm_locked  dir=[get_property DIR $_dlp]"
    set _dln [get_bd_nets -quiet -of_objects $_dlp]
    if {[llength $_dln] == 0} {
        puts "  RST_NET  (BD 里没有 net：输入未连接；生成 HDL 会钉成常量，见下面 HDL 行)"
        continue
    }
    set _dln0 [lindex $_dln 0]
    puts "  RST_NET  [get_property NAME $_dln0]"
    foreach _pn [get_bd_pins -quiet -of_objects $_dln0] {
        puts "  RST_NET_PIN [get_property NAME $_pn]  dir=[get_property DIR $_pn]"
        if {[get_property DIR $_pn] eq "O"} {
            # 驱动它的 cell（如果 automation 真的建了常量，这里能看到）
            foreach _b [get_bd_cells -quiet -of_objects $_pn] {
                puts "  RST_DRIVER_CELL [get_property NAME $_b]  vlnv=[get_property VLNV $_b]"
                foreach _bp {CONFIG.CONST_WIDTH CONFIG.CONST_VAL} {
                    set _bv ""
                    catch { set _bv [get_property $_bp $_b] }
                    puts "  RST_DRIVER_PROP [get_property NAME $_b] $_bp = $_bv"
                }
            }
        }
    }
}
if {[llength $_rst_cells] == 0} { error "BD 里没有 proc_sys_reset" }
set _rst0 [lindex $_rst_cells 0]
set _rst_name [get_property NAME $_rst0]
catch { set _rst_ext [get_property CONFIG.C_EXT_RESET_HIGH $_rst0] }
catch { set _rst_aux [get_property CONFIG.C_AUX_RESET_HIGH $_rst0] }

# ---- 读文件的通用小工具：按 token 截上下文（.bd / .xci 都是 JSON）----------
proc bd_token_windows {path token {before 180} {after 320} {maxn 4}} {
    set out {}
    if {![file exists $path]} { return $out }
    set fh [open $path r]
    fconfigure $fh -encoding utf-8
    set txt [read $fh]
    close $fh
    set start 0
    while {[llength $out] < $maxn} {
        set i [string first $token $txt $start]
        if {$i < 0} { break }
        set b [expr {$i - $before}]
        if {$b < 0} { set b 0 }
        set e [expr {$i + [string length $token] + $after}]
        if {$e > [string length $txt]} { set e [string length $txt] }
        lappend out [string range $txt $b $e]
        set start [expr {$i + [string length $token]}]
    }
    return $out
}

# ---- (3) .bd 原始值 ---------------------------------------------------------
#   ★ 2025.2 的 file 对象**没有** FILE_NAME 属性（用了会 ERROR [Common 17-54] 退出），
#     所以按工程目录拼 BD 路径，拼不到再 glob 兜底。
set _bdpath [file join $PROJ "${PROJ_NAME}.srcs" sources_1 bd $BD_NAME "$BD_NAME.bd"]
if {![file exists $_bdpath]} {
    set _cand [glob -nocomplain [file join $PROJ "*" "*" "bd" $BD_NAME "$BD_NAME.bd"]]
    if {[llength $_cand]} { set _bdpath [lindex $_cand 0] }
}
puts "---- .bd raw tokens ($_bdpath) ----"
if {[file exists $_bdpath]} {
    foreach {_tok _tag} {C_EXT_RESET_HIGH EXT_RESET_HIGH dcm_locked DCM_LOCKED} {
        set _ws [bd_token_windows $_bdpath $_tok]
        if {[llength $_ws] == 0} {
            puts "  RAW\[$_tag\] (not found in .bd: IP 参数存在 .xci 里，未连 pin 不会出现在 nets 里)"
            continue
        }
        set _n 0
        foreach _w $_ws {
            incr _n
            puts "  RAW\[$_tag #$_n\] >>> $_w <<<"
        }
    }
} else {
    puts "  WARN: .bd not found at $_bdpath"
}

# ---- (3b) proc_sys_reset 的 IP 参数在 .xci 里（.bd 只存 IP 实例引用）------
set _bddir [file dirname $_bdpath]
set _xcis [list]
foreach _pat [list [file join $_bddir "ip" "*.xci"] [file join $_bddir "ip" "*" "*.xci"]] {
    foreach _f [glob -nocomplain $_pat] {
        if {[string match -nocase "*rst*" [file tail $_f]] && [lsearch -exact $_xcis $_f] < 0} {
            lappend _xcis $_f
        }
    }
}
puts "RESULT rst_xci_count = [llength $_xcis]"
foreach _f $_xcis {
    puts "---- XCI raw reset params: $_f ----"
    foreach _tok {C_EXT_RESET_HIGH C_AUX_RESET_HIGH C_EXT_RST_WIDTH C_NUM_BUS_RST C_NUM_PERP_RST} {
        set _ws [bd_token_windows $_f $_tok 40 190 1]
        if {[llength $_ws] == 0} {
            puts "  XCI_RAW\[$_tok\] (not found)"
        } else {
            puts "  XCI_RAW >>> [lindex $_ws 0] <<<"
        }
    }
}

# ---- (3c) 生成后的 BD HDL：未接 pin 的常量值（dcm_locked 到底钉成几）------
set _genv [file join $PROJ "${PROJ_NAME}.gen" sources_1 bd $BD_NAME synth "$BD_NAME.v"]
if {![file exists $_genv]} {
    set _cand [glob -nocomplain [file join $PROJ "*.gen" sources_1 bd $BD_NAME synth "$BD_NAME.v"]]
    if {[llength $_cand]} { set _genv [lindex $_cand 0] }
}
puts "---- generated BD HDL reset ties ($_genv) ----"
if {[file exists $_genv]} {
    set _fh [open $_genv r]
    set _gtxt [read $_fh]
    close $_fh
    foreach _ln [split $_gtxt \n] {
        if {[regexp {dcm_locked|aux_reset_in|ext_reset_in|mb_debug_sys_rst|slowest_sync_clk} $_ln]} {
            set _t [string trim $_ln]
            puts "  HDL >>> $_t"
            if {[string match "*dcm_locked*" $_t]} { set _dcm_tie $_t }
        }
    }
    if {$_dcm_tie eq ""} { set _dcm_tie "(not found)" }
} else {
    puts "  WARN: generated BD HDL not found"
    set _dcm_tie "(generated HDL not found)"
}

# ---- (4) 时钟/复位/AXI 连接一览（automation 接的）-------------------------
puts "---- BD nets (automation) ----"
foreach _n [get_bd_nets -quiet] {
    set _pins [get_bd_pins -quiet -of_objects $_n]
    puts "  NET [get_property NAME $_n]  pins=[llength $_pins]"
}
puts "---- BD interface nets ----"
foreach _n [get_bd_intf_nets -quiet] {
    puts "  INTF_NET [get_property NAME $_n]"
}

# =============================================================================
# 4) BD wrapper + 顶层源 + 约束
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
puts "---- wrapper ports ----"
set _fh [open $_wrap r]
set _wtxt [read $_fh]
close $_fh
foreach _ln [split $_wtxt \n] {
    if {[regexp {^\s*(input|output|inout)\s} $_ln]} { puts "  [string trim $_ln]" }
}
puts "-----------------------"

add_files -norecurse [list $TOP_SRC]
set _tf [get_files -quiet [file tail $TOP_SRC]]
if {[llength $_tf]} { set_property file_type SystemVerilog [lindex $_tf 0] }
set_property top $TOP [current_fileset]
puts "RESULT top = $TOP"

# LED 引脚：EES-331 手册 §20（同 v9_board_ila.xdc 注释）LED0..LED3 = V4 U6 U5 V7，
# 3.3 V 板载 LED -> LVCMOS33。脚本生成 XDC 放到产物目录，不往仓库里塞新文件
# （同 build_clkprobe.tcl / build_axiprobe.tcl 的做法）。
set XDC [file join $OUT "autoprobe_leds.xdc"]
set _fh [open $XDC w]
puts $_fh "# SPDX-License-Identifier: Apache-2.0"
puts $_fh "# generated by fpga/build_autoprobe.tcl -- EES-331 LED0..LED3 (manual section 20)"
puts $_fh "# LED0=V4 LED1=U6 LED2=U5 LED3=V7, 3.3V bank"
puts $_fh "#   led\[0\] = GPIO_DATA bit0 ... led\[3\] = GPIO_DATA bit3 (C_ALL_OUTPUTS=1)"
puts $_fh "# clock: PS FCLK_CLK0 (paper 36.363636 MHz, JTAG boot about 36.111 MHz)"
set _pin_list {V4 U6 U5 V7}
for {set _i 0} {$_i < 4} {incr _i} {
    set _pin [lindex $_pin_list $_i]
    puts $_fh "set_property -dict {PACKAGE_PIN $_pin IOSTANDARD LVCMOS33} \[get_ports {led\[$_i\]}\]"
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
    puts "RESULT addr_seg_gpio_base  = $_gpio_base"
    puts "RESULT addr_seg_gpio_range = $_gpio_range"
    puts "RESULT gpio_data_addr = [format 0x%08X [expr {$_gpio_base}]]"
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
# 从口/互连/复位是不是真的进了网表（漏了它们，灯不亮就是最无聊的原因）
foreach _c {u_soc/processing_system7_0 u_soc/axi_interconnect* u_soc/*proc_sys_reset* u_soc/gpio} {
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

# LED 端口与引脚：不只看 get_property，还要求 report_io 里确实出现这 4 个引脚。
# 注意：向量端口的位名是 led[0]..led[3]，get_ports 的 [] 是 glob 元字符，所以
# 这里按"端口名精确等于 led[i]"自己筛，不用 glob 模式，避免匹配到 led0/led 上。
set _impl_ports [list]
foreach _pp [get_ports -quiet] { lappend _impl_ports [get_property NAME $_pp] }
puts "  impl ports: [join [lsort $_impl_ports] { }]"
set _all_ok 1
for {set _i 0} {$_i < 4} {incr _i} {
    set _want [lindex $_pin_list $_i]
    set _pobj ""
    foreach _pp [get_ports -quiet] {
        if {[get_property NAME $_pp] eq "led\[$_i\]"} { set _pobj $_pp; break }
    }
    if {$_pobj eq ""} {
        puts "RESULT led\[$_i\] = MISSING"
        set _all_ok 0
        continue
    }
    set _pin ""
    set _io ""
    catch { set _pin [get_property PACKAGE_PIN $_pobj] }
    catch { set _io  [get_property IOSTANDARD  $_pobj] }
    puts "RESULT led\[$_i\]  PACKAGE_PIN=$_pin (want $_want)  IOSTANDARD=$_io"
    if {$_pin ne $_want} { set _all_ok 0 }
    if {$_io ne "LVCMOS33"} { set _all_ok 0 }
}
set _fio [open [file join $OUT io_post_route.rpt] r]
set _io_txt [read $_fio]
close $_fio
foreach _pin $_pin_list {
    if {[string first $_pin $_io_txt] < 0} {
        puts "RESULT report_io = MISSING $_pin"
        set _all_ok 0
    } else {
        puts "RESULT report_io contains $_pin"
    }
}
if {!$_all_ok} { error "LED pin constraints not fully accepted (see RESULT lines above)" }
puts "RESULT led_constraints = ACCEPTED (led0=V4 led1=U6 led2=U5 led3=V7, LVCMOS33)"

set _top_impl [get_property top [current_fileset]]
close_design

# =============================================================================
# 7) 产物 + 汇总
# =============================================================================
set _bit [file join $PROJ "${PROJ_NAME}.runs" impl_1 "${_top_impl}.bit"]
if {![file exists $_bit]} { error "bitstream not found: $_bit" }
set _bit_out [file join $OUT autoprobe_b1.bit]
file copy -force $_bit $_bit_out
set _bytes [file size $_bit_out]

# SHA256：certutil 只认反斜杠原生路径（build_axiprobe 踩过），先 nativename，
# 失败再退到 PowerShell Get-FileHash；都不行记 n/a，不让构建因为这一行挂掉。
set _sha "n/a"
set _sha_src "certutil"
if {[catch {exec certutil -hashfile [file nativename $_bit_out] SHA256} _cout]} {
    puts "WARN: certutil failed, trying Get-FileHash"
} else {
    foreach _ln [split $_cout \n] {
        set _t [string tolower [string map {" " "" "\r" "" "\t" ""} $_ln]]
        if {[regexp {^[0-9a-f]{64}$} $_t]} { set _sha $_t; break }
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
            if {[regexp {^[0-9a-f]{64}$} $_t]} { set _sha $_t; break }
        }
    }
}
puts "RESULT sha256_src = $_sha_src"

set _sum [file join $OUT autoprobe_b1_summary.txt]
set _f [open $_sum w]
fconfigure $_f -encoding utf-8
puts $_f "autoprobe_b1 summary -- PS7 M_AXI_GP0 + AXI GPIO, 100% apply_bd_automation"
puts $_f "generated        = [clock format [clock seconds] -format {%Y-%m-%d %H:%M:%S}]"
puts $_f "part             = $PART"
puts $_f "top              = $_top_impl"
puts $_f "bd               = $BD_NAME"
puts $_f "bd_validate      = PASSED"
puts $_f "bd_flow          = apply_bd_automation only (no hand-written interconnect / proc_sys_reset / addr seg)"
puts $_f "fclk_mhz         = $FCLK_MHZ (paper; JTAG boot measures about 36.111)"
puts $_f "slave            = axi_gpio gpio (C_GPIO_WIDTH=$GPIO_W, C_ALL_OUTPUTS=1, C_IS_DUAL=0)"
puts $_f "gpio_data_addr   = [format 0x%08X [expr {$_gpio_base}]]  (GPIO_DATA offset 0x0)"
puts $_f "gpio_tri_addr    = [format 0x%08X [expr {$_gpio_base + 4}]]  (GPIO_TRI  offset 0x4)"
puts $_f "addr_seg         = $_gpio_base / $_gpio_range (assigned by automation)"
puts $_f "proc_sys_reset   = $_rst_name (created by automation)"
puts $_f "C_EXT_RESET_HIGH = $_rst_ext  (FCLK_RESET0_N is active-low -> 0 is correct)"
puts $_f "C_AUX_RESET_HIGH = $_rst_aux  (aux_reset_in unconnected -> tied high = deasserted)"
puts $_f "dcm_locked       = $_dcm_tie  (pin unconnected in BD; BD generator ties it high)"
puts $_f "bit              = $_bit_out"
puts $_f "bit_bytes        = $_bytes"
puts $_f "sha256           = $_sha"
puts $_f "WNS_ns           = $_wns"
puts $_f "WHS_ns           = $_whs"
puts $_f "led\[0\]           = V4 LVCMOS33 = GPIO_DATA bit0"
puts $_f "led\[1\]           = U6 LVCMOS33 = GPIO_DATA bit1"
puts $_f "led\[2\]           = U5 LVCMOS33 = GPIO_DATA bit2"
puts $_f "led\[3\]           = V7 LVCMOS33 = GPIO_DATA bit3"
puts $_f ""
puts $_f "HOW TO READ (PS writes GPIO_DATA):"
puts $_f "  PREREQ: FCLK0 must be running (SLCR 0xF8000140 = 0x01000121 in this repo's"
puts $_f "          flow). No FCLK0 -> no PL clock -> no AXI response, LED stays dark."
puts $_f "  write 0x1 -> [format 0x%08X [expr {$_gpio_base}]] : led\[0\]/V4 ON  => AXI write REACHED the slave"
puts $_f "                                                        (address decode + W handshake OK)"
puts $_f "  write 0x1 -> led\[0\]/V4 OFF                          => still no path to the slave"
puts $_f "  write 0x5 -> led\[0\]+led\[2\] ON (bit order check)"
puts $_f "  write 0xF -> all four ON"
puts $_f "  NOTE: AXI writes are posted. Even if B never comes back, a write that is"
puts $_f "        accepted by the slave still lights the LED. A hanging READ is the"
puts $_f "        complementary symptom (write accepted, response path broken)."
close $_f

puts "================================================================"
puts "RESULT stage = bit"
puts "RESULT xpr   = $PROJ/$PROJ_NAME.xpr"
puts "RESULT top   = $_top_impl"
puts "RESULT bd_validate = PASSED ($BD_NAME)"
puts "RESULT proc_sys_reset = $_rst_name  C_EXT_RESET_HIGH=$_rst_ext  C_AUX_RESET_HIGH=$_rst_aux"
puts "RESULT dcm_locked = $_dcm_tie"
puts "RESULT addr_seg_gpio_base  = $_gpio_base"
puts "RESULT addr_seg_gpio_range = $_gpio_range"
puts "RESULT gpio_data_addr = [format 0x%08X [expr {$_gpio_base}]]"
puts "RESULT bit   = $_bit"
puts "RESULT bit_out = $_bit_out"
puts "RESULT bit_bytes = $_bytes"
puts "RESULT sha256 = $_sha"
puts "RESULT WNS = $_wns"
puts "RESULT WHS = $_whs"
puts "RESULT addr_map = $_am"
puts "RESULT summary = $_sum"
puts ""
puts "download (does NOT touch hw_server):"
puts "  xsdb -eval \"connect; targets; fpga -file {$_bit_out}\""
puts "then PS writes 0x1 to [format 0x%08X [expr {$_gpio_base}]] -> LED0/V4 should light."
puts "RESULT build OK"
puts "================================================================"

close_project
