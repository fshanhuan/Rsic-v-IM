# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# fpga/build_clkprobe.tcl -- 极小 LED 探针位流（只含 PS7 + top_clkprobe）
# -----------------------------------------------------------------------------
# 目的：一条命令建出可 `fpga -file` 下载的位流，用眼睛在板子上判断两件事：
#   (a) PS 的 FCLK_CLK0 有没有在跳  -> led0 闪 / led2 暗亮
#   (b) 位流有没有真的配置进 PL     -> led1 恒亮、led3 恒灭
#
# 结构（刻意最小，照 build_min.tcl 的 mod 分支写法）：
#   top_clkprobe (fpga/top_clkprobe.sv)
#     +-- soc_clk_wrapper   <- 本脚本生成的 BD wrapper
#           +-- processing_system7 only
#                 +-- FCLK_CLK0 用 create_bd_port 引到 wrapper 端口
#   **没有** board_top_ps_rec、没有 AXI 互连、没有 proc_sys_reset、
#   没有 ps7_init、没有 DDR —— PL 这边只有 1 个 24 位计数器 + 4 个 LED 输出。
#
# 用法：
#   vivado -mode batch -notrace -source fpga/build_clkprobe.tcl \
#          -log artifacts/clkprobe_b1_build.log -journal artifacts/clkprobe_b1.jou \
#          -tclargs -jobs 4
#   可选：-jobs <n>（默认 4）  -out <dir>（默认 <repo>/artifacts/clkprobe_b1）
#         -part <part>（默认 xc7z020clg484-1）
#
# 产物：
#   <out>/clkprobe_proj/...runs/impl_1/top_clkprobe.bit   （原位置）
#   <out>/clkprobe_b1.bit                                （拷贝，给下载用）
#   <out>/clkprobe_b1_summary.txt                        （结果汇总）
#   <out>/{util_post_synth,util_post_route,timing_post_route,io_post_route,drc_post_route}.rpt
# =============================================================================

# =============================================================================
# 0) 参数区
# =============================================================================
set SCRIPT   [file normalize [info script]]
set FPGA_DIR [file dirname $SCRIPT]
set ROOT     [file dirname $FPGA_DIR]

set PART      "xc7z020clg484-1"
set JOBS      4
set OUT       [file join $ROOT artifacts clkprobe_b1]
set BD_NAME   "soc_clk"
set TOP       "top_clkprobe"
set PROJ_NAME "clkprobe_proj"

# FCLK_CLK0 纸面频率。为什么是 36.363636 而不是 50：JTAG 启动不跑 ps7_init，
# PS 的 IO PLL 停在 BootROM 档，实际约 36.111 MHz；36.363636 是略保守的纸面值
# （与 build_min.tcl 一致，细节见 docs/决策_启动路径.md 5.1）。
set FCLK_MHZ  "36.363636"

set _argv $argv
for {set _i 0} {$_i < [llength $_argv]} {incr _i} {
    set _a [lindex $_argv $_i]
    switch -glob -- $_a {
        -jobs { incr _i; set JOBS [lindex $_argv $_i] }
        -out  { incr _i; set OUT  [lindex $_argv $_i] }
        -part { incr _i; set PART [lindex $_argv $_i] }
        -h* {
            puts "usage: vivado -mode batch -source fpga/build_clkprobe.tcl -tclargs -jobs N -out DIR"
            exit 0
        }
        default { error "unknown arg '$_a' (try -h)" }
    }
}
if {![string is integer -strict $JOBS] || $JOBS < 1} {
    error "-jobs must be a positive integer (got '$JOBS')"
}
file mkdir $OUT
set OUT [file normalize $OUT]

set PROJ  [file join $OUT $PROJ_NAME]
set TOP_SRC [file join $FPGA_DIR top_clkprobe.sv]
if {![file exists $TOP_SRC]} { error "missing source: $TOP_SRC" }

puts "================================================================"
puts "build_clkprobe.tcl  ROOT = $ROOT"
puts "                    OUT  = $OUT"
puts "                    PART = $PART   JOBS = $JOBS"
puts "                    BD   = $BD_NAME   TOP = $TOP"
puts "================================================================"

# =============================================================================
# 1) 建工程
# =============================================================================
puts "==> \[1\] create_project: $PROJ"
create_project -force $PROJ_NAME $PROJ -part $PART
set_property target_language Verilog [current_project]
set_property default_lib work [current_project]
set_property source_mgmt_mode None [current_project]
puts "RESULT part = [get_property part [current_project]]"

# =============================================================================
# 2) BD `soc_clk`：只有 PS7，只导出 FCLK_CLK0
# -----------------------------------------------------------------------------
#   PCW_USE_M_AXI_GP0=0：本探针不访问 PL 寄存器，PS 不需要 AXI 主口。
#   PCW_EN_CLK0_PORT=1 + PCW_FPGA0_PERIPHERAL_FREQMHZ：让 FCLK_CLK0 存在。
#   UART1 保持 MIO48/49：与现有流程一致（本设计不用，但别把 PS 配置改坏）。
# =============================================================================
puts "==> \[2\] create_bd_design: $BD_NAME"
create_bd_design $BD_NAME
current_bd_design $BD_NAME

create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 processing_system7_0
set _ps7 [get_bd_cells processing_system7_0]

set _ps7_cfg [list \
    CONFIG.PCW_USE_M_AXI_GP0            {0} \
    CONFIG.PCW_USE_M_AXI_GP1            {0} \
    CONFIG.PCW_USE_S_AXI_HP0            {0} \
    CONFIG.PCW_USE_S_AXI_ACP            {0} \
    CONFIG.PCW_EN_CLK0_PORT             {1} \
    CONFIG.PCW_EN_RST0_PORT             {0} \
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

# 把 FCLK_CLK0 引出成 BD 端口（不是 interface，所以用 create_bd_port + connect_bd_net；
# 该 pin 在本 BD 里没有别的负载，等价于 make_bd_pins_external，但端口名确定）。
create_bd_port -dir O -type clk FCLK_CLK0
set _freq_hz [expr {int($FCLK_MHZ * 1000000)}]
catch { set_property CONFIG.FREQ_HZ $_freq_hz [get_bd_ports FCLK_CLK0] }
connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] [get_bd_ports FCLK_CLK0]
puts "  BD port FCLK_CLK0: dir=O type=clk freq=[get_property CONFIG.FREQ_HZ [get_bd_ports FCLK_CLK0]] Hz"

puts "==> \[2b\] validate_bd_design"
if {[catch {validate_bd_design} _verr]} {
    error "validate_bd_design FAILED: $_verr"
}
puts "RESULT bd_validate = PASSED ($BD_NAME)"
save_bd_design
catch { generate_target all [get_files "$BD_NAME.bd"] }

# =============================================================================
# 3) BD wrapper
# =============================================================================
puts "==> \[3\] make_wrapper"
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
puts "RESULT wrapper = [file tail $_wrap]"

# =============================================================================
# 4) 顶层源 + XDC
# =============================================================================
puts "==> \[4\] sources + constraints"
add_files -norecurse [list $TOP_SRC]
set _tf [get_files -quiet [file tail $TOP_SRC]]
if {[llength $_tf]} { set_property file_type SystemVerilog [lindex $_tf 0] }
set_property top $TOP [current_fileset]

# LED 引脚：EES-331 手册 §20（同 v9_board_ila.xdc 注释）LED0..LED3 = V4 U6 U5 V7，
# 3.3 V 板载 LED -> LVCMOS33。脚本生成 XDC 放到产物目录，不往仓库里塞新文件。
set XDC [file join $OUT "clkprobe_leds.xdc"]
set _fh [open $XDC w]
puts $_fh "# SPDX-License-Identifier: Apache-2.0"
puts $_fh "# generated by fpga/build_clkprobe.tcl -- EES-331 LED0..LED3 (manual section 20)"
puts $_fh "# LED0=V4 LED1=U6 LED2=U5 LED3=V7, 3.3V bank"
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
puts "RESULT top = [get_property top [current_fileset]]"
puts "---- sources ----"
foreach _f [get_files -of [get_filesets sources_1]] { puts "  SRC [file tail $_f]" }
puts "-----------------"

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

set _top_impl [get_property top [current_fileset]]
close_design

# =============================================================================
# 7) 产物 + 汇总
# =============================================================================
set _bit [file join $PROJ "${PROJ_NAME}.runs" impl_1 "${_top_impl}.bit"]
if {![file exists $_bit]} { error "bitstream not found: $_bit" }
set _bit_out [file join $OUT clkprobe_b1.bit]
file copy -force $_bit $_bit_out
set _bytes [file size $_bit_out]

# SHA256：certutil（Windows 自带）；失败就记 n/a，不让整个构建因为这一行挂掉。
set _sha "n/a"
if {[catch {exec certutil -hashfile $_bit_out SHA256} _cout]} {
    puts "WARN: certutil failed, sha256 = n/a"
} else {
    foreach _ln [split $_cout \n] {
        set _t [string tolower [string map {" " "" "\r" "" "\t" ""} $_ln]]
        if {[regexp {^[0-9a-f]{64}$} $_t]} { set _sha $_t; break }
    }
}

set _sum [file join $OUT clkprobe_b1_summary.txt]
set _f [open $_sum w]
puts $_f "clkprobe_b1 summary"
puts $_f "part            = $PART"
puts $_f "top             = $_top_impl"
puts $_f "bd              = $BD_NAME"
puts $_f "bd_validate     = PASSED"
puts $_f "fclk_mhz        = $FCLK_MHZ (paper; JTAG boot measures about 36.111)"
puts $_f "bit             = $_bit_out"
puts $_f "bit_bytes       = $_bytes"
puts $_f "sha256          = $_sha"
puts $_f "WNS_ns          = $_wns"
puts $_f "WHS_ns          = $_whs"
puts $_f "led0            = V4 LVCMOS33"
puts $_f "led1            = U6 LVCMOS33"
puts $_f "led2            = U5 LVCMOS33"
puts $_f "led3            = V7 LVCMOS33"
close $_f

puts "================================================================"
puts "RESULT stage = bit"
puts "RESULT xpr   = $PROJ/$PROJ_NAME.xpr"
puts "RESULT top   = $_top_impl"
puts "RESULT bit   = $_bit"
puts "RESULT bit_out = $_bit_out"
puts "RESULT bit_bytes = $_bytes"
puts "RESULT sha256 = $_sha"
puts "RESULT WNS = $_wns"
puts "RESULT WHS = $_whs"
puts "RESULT summary = $_sum"
puts ""
puts "download (same flow as before, does NOT touch hw_server):"
puts "  xsdb -eval \"connect; targets; fpga -file {$_bit_out}\""
puts "then PS writes 0xF8000140 = 0x01002121 to enable FCLK0."
puts "RESULT build OK"
puts "================================================================"

close_project
