# Run in an isolated ASCII-only directory prepared by prepare_scope_stage.ps1.
set root [file normalize [file dirname [info script]]]
set project_dir [file join $root scope_vivado]
set out [file join $root artifacts]
file mkdir $out
create_project scope_rec $project_dir -part xc7z020clg484-1 -force
set_property target_language Verilog [current_project]
set_property source_mgmt_mode None [current_project]
set_property verilog_define {SCOPE_NO_ILA} [get_filesets sources_1]

create_bd_design ps_init
set ps [create_bd_cell -type ip -vlnv xilinx.com:ip:processing_system7:5.5 ps7]
set_property -dict [list \
    CONFIG.PCW_PRESET_BANK0_VOLTAGE {LVCMOS 3.3V} \
    CONFIG.PCW_PRESET_BANK1_VOLTAGE {LVCMOS 1.8V} \
    CONFIG.PCW_UIPARAM_DDR_PARTNO {MT41K256M16 RE-15E} \
    CONFIG.PCW_UIPARAM_DDR_BUS_WIDTH {32 Bit} \
    CONFIG.PCW_SD0_PERIPHERAL_ENABLE {1} \
    CONFIG.PCW_SD0_SD0_IO {MIO 40 .. 45} \
    CONFIG.PCW_SD0_GRP_CD_ENABLE {1} \
    CONFIG.PCW_SD0_GRP_CD_IO {MIO 0} \
    CONFIG.PCW_UART1_PERIPHERAL_ENABLE {1} \
    CONFIG.PCW_UART1_UART1_IO {MIO 48 .. 49} \
    CONFIG.PCW_USE_M_AXI_GP0 {0} \
    CONFIG.PCW_EN_CLK0_PORT {0}] $ps
make_bd_intf_pins_external [get_bd_intf_pins ps7/DDR]
make_bd_intf_pins_external [get_bd_intf_pins ps7/FIXED_IO]
set_property name DDR [get_bd_intf_ports -filter {NAME =~ DDR*}]
set_property name FIXED_IO [get_bd_intf_ports -filter {NAME =~ FIXED_IO*}]
validate_bd_design
save_bd_design
set bd [get_files ps_init.bd]
generate_target all $bd
set wrapper [make_wrapper -files $bd -top]
add_files -norecurse $wrapper

set rtl [glob -nocomplain [file join $root rtl *.sv]]
set board {}
foreach name {board_top reset_sync sync_mem_dp soc_bus uart_rx uart_tx boot_loader axil_slave dram_shared ps_ctrl rec_mmio i2c_mmio i2c_master xadc_sampler meas_unit trigger_unit scope_display hdmi_timing hdmi_meas async_fifo font5x7 sync_mem recorder_core} {
  lappend board [file join $root board ${name}.sv]
}
set f [open [file join $root project_src board_top_rec.sv] r]
set top_text [read $f]
close $f
set top_text [string map [list @IROM@ [file join $root project_src boot_rec.hex] @DRAM@ [file join $root project_src boot_rec_dram.hex]] $top_text]
set generated_top [file join $project_dir board_top_rec.sv]
set f [open $generated_top w]
puts $f $top_text
close $f
add_files -norecurse [concat $rtl $board [list $generated_top]]
foreach name {boot_rec.hex boot_rec_dram.hex} {
  add_files -norecurse [file join $root project_src $name]
  set_property file_type {Memory Initialization Files} [get_files $name]
}
set_property include_dirs [list [file join $root rtl]] [get_filesets sources_1]
add_files -fileset constrs_1 -norecurse [file join $root v9_board_rec.xdc]
set_property top board_top_rec [get_filesets sources_1]
set_property STEPS.SYNTH_DESIGN.ARGS.FLATTEN_HIERARCHY rebuilt [get_runs synth_1]
set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED true [get_runs impl_1]
set_property STEPS.WRITE_BITSTREAM.ARGS.BIN_FILE false [get_runs impl_1]
update_compile_order -fileset sources_1
if {[info exists ::env(SOC_PLATFORM_ONLY)] && $::env(SOC_PLATFORM_ONLY) eq "1"} {
    write_hw_platform -fixed -force -file [file join $out riscv_soc_platform.xsa]
    puts "RESULT PS_PLATFORM_PASS"
    close_project
    exit
}
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "Synthesis failed; inspect $project_dir/scope_rec.runs/synth_1/runme.log"
}
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "Implementation/bitstream failed; inspect impl_1/runme.log"
}
open_run impl_1
report_timing_summary -report_unconstrained -file [file join $out timing_summary.rpt]
report_drc -file [file join $out drc.rpt]
report_io -file [file join $out io.rpt]
report_utilization -file [file join $out utilization.rpt]
set timing_paths [get_timing_paths -max_paths 1 -nworst 1]
if {![llength $timing_paths]} { error "No constrained setup timing paths found" }
if {[get_property SLACK [lindex $timing_paths 0]] < 0} {
    error "Routed design has negative setup slack; not a release build"
}
set hold_paths [get_timing_paths -delay_type min -max_paths 1 -nworst 1]
if {[llength $hold_paths] && [get_property SLACK [lindex $hold_paths 0]] < 0} {
    error "Routed design has negative hold slack; not a release build"
}
file copy -force [file join $project_dir scope_rec.runs impl_1 board_top_rec.bit] [file join $out scope_rec.bit]
write_hw_platform -fixed -include_bit -force -file [file join $out scope_rec.xsa]
puts "RESULT SCOPE_BUILD_PASS"
puts "RESULT XSA=[file join $out scope_rec.xsa]"
close_project
