open_vcd D:/scope_e_verify/io_review.vcd
foreach path {
 /tb_scope_system/clk /tb_scope_system/pix /tb_scope_system/rst_n
 /tb_scope_system/den /tb_scope_system/daddr /tb_scope_system/delay
 /tb_scope_system/dut/xadc_drdy /tb_scope_system/dut/adc_last
 /tb_scope_system/dut/adc_stb /tb_scope_system/dut/sample_valid
 /tb_scope_system/dut/adc_rd_en /tb_scope_system/dut/adc_rd_data
 /tb_scope_system/dut/adc_level /tb_scope_system/dut/adc_cnt
 /tb_scope_system/dut/u_xadc/do_wr /tb_scope_system/dut/u_xadc/do_rd
 /tb_scope_system/dut/u_xadc/st /tb_scope_system/dut/u_xadc/rx
 /tb_scope_system/dut/ext_we /tb_scope_system/dut/ext_idx /tb_scope_system/dut/ext_wdata
 /tb_scope_system/dut/col_wr /tb_scope_system/dut/col_col
 /tb_scope_system/dut/u_soc/perip_ren /tb_scope_system/dut/u_soc/perip_wen
 /tb_scope_system/dut/u_soc/perip_addr /tb_scope_system/dut/u_soc/perip_wdata
 /tb_scope_system/dut/u_soc/bus_mmio_idx
 /tb_scope_system/dut/u_soc/u_cpu/IFU_stall
 /tb_scope_system/dut/u_soc/u_cpu/load_use_stall
 /tb_scope_system/dut/u_soc/u_cpu/dcache_hold
 /tb_scope_system/dut/u_soc/u_cpu/LSU_retire_wb
 /tb_scope_system/dut/u_soc/u_cpu/EXU_mdu_busy
} {
 set obj [get_objects $path]
 if {[llength $obj]} {log_vcd $obj} else {puts "MISSING_SIGNAL $path"}
}
run 300 us
close_vcd
quit
