set root [file normalize [file dirname [info script]]]
set hw [hsi::open_hw_design [file join $root artifacts riscv_soc_platform.xsa]]
hsi::generate_app -hw $hw -proc ps7_cortexa9_0 -os standalone -app zynq_fsbl -dir [file join $root fsbl] -compile
puts "RESULT FSBL_GENERATED"
hsi::generate_app -hw $hw -proc ps7_cortexa9_0 -os standalone -app hello_world -dir [file join $root arm_app]
file copy -force [file join $root arm_idle.c] [file join $root arm_app helloworld.c]
puts "RESULT ARM_APP_GENERATED"
hsi::close_hw_design $hw
