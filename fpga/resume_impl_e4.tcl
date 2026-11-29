# SPDX-License-Identifier: Apache-2.0
# =============================================================================
# fpga/resume_impl_e4.tcl -- resume the core_e4 build after synthesis.
#
# Why this file exists: fpga/build_min.tcl line 1295 used `$(_bad_ibuf)` (a Tcl
# syntax error) inside the "analog port has an IBUF" warning. The warning is only
# reached when the IBUF filter matches, and in core_e4 it matched the two
# Vaux11 IBUFs -- so the script died AFTER synth_1 completed and BEFORE
# launch_runs impl_1. Re-running build_min.tcl would redo the 15-minute
# synthesis; this script opens the finished project and runs implementation
# only. build_min.tcl itself is fixed for the next full build.
#
# Usage:
#   vivado -mode batch -notrace -source fpga/resume_impl_e4.tcl
# =============================================================================
set OUT  "D:/work/ees331_scope2/artifacts/core_e4"
set PROJ "$OUT/min_proj"

open_project "$PROJ/min_proj.xpr"
puts "RESULT synth status = [get_property STATUS [get_runs synth_1]]"
if {![string match -nocase "*complete*" [get_property STATUS [get_runs synth_1]]]} {
    error "synth_1 is not Complete; cannot resume implementation"
}

puts "==> launch impl_1 -> write_bitstream"
launch_runs impl_1 -to_step write_bitstream -jobs 2
wait_on_run impl_1

set _ist [get_property STATUS [get_runs impl_1]]
puts "RESULT impl status = $_ist"
if {![string match -nocase "*complete*" $_ist]} {
    error "implementation failed: STATUS=$_ist  <- see $PROJ/min_proj.runs/impl_1/runme.log"
}

open_run impl_1
report_utilization    -file "$OUT/util_post_route.rpt"
report_timing_summary -file "$OUT/timing_post_route.rpt"
report_drc            -file "$OUT/drc.rpt"
set _wns ""
catch { set _wns [get_property SLACK [get_timing_paths -delay_type max]] }
set _whs ""
catch { set _whs [get_property SLACK [get_timing_paths -delay_type min]] }
puts "RESULT WNS = $_wns ns    RESULT WHS = $_whs ns"
close_design

set _top [get_property top [current_fileset]]
set _bit "$PROJ/min_proj.runs/impl_1/$_top.bit"
if {![file exists $_bit]} { error "bitstream not found: $_bit" }
puts "RESULT bit    = $_bit ([expr {[file size $_bit]/1024}] KB)"
file copy -force $_bit "$OUT/soc_min_wrapper.bit"
puts "RESULT bitcopy = $OUT/soc_min_wrapper.bit"
close_project
puts "RESULT build OK"
