# build_wifi.tcl — EES-331 WiFi 透传（PL-only，已跑通）
# Usage: vivado -mode batch -notrace -source D:/fpga_wifi_bringup/build_wifi.tcl
set ROOT [file dirname [file normalize [info script]]]
set PROJ "$ROOT/wifi_proj"

create_project -force wifi_proj $PROJ -part xc7z020clg484-1

add_files [list \
    "$ROOT/rtl/wifi_top.sv" \
    "$ROOT/rtl/uart_tx.sv" \
    "$ROOT/rtl/sine_lut.sv" \
]
add_files -fileset constrs_1 "$ROOT/constraints/wifi_pins.xdc"
set_property top wifi_top [current_fileset]
update_compile_order -fileset sources_1

puts "==> synth_1"
launch_runs synth_1 -jobs 4
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    puts "RESULT synth FAILED"
    exit 1
}
puts "RESULT synth OK"

puts "==> impl_1 + write_bitstream"
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
    puts "RESULT impl FAILED"
    exit 1
}

set bit "$PROJ/wifi_proj.runs/impl_1/wifi_top.bit"
puts "RESULT bit = $bit"
puts "RESULT done"
