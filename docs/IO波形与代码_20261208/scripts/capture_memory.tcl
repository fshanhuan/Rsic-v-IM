open_vcd D:/scope_uart_20261208/checks/io_memory.vcd
foreach path {
 /tb_scope_uart/clk /tb_scope_uart/rst_n
 /tb_scope_uart/dut/u_soc/cpu_rst
 /tb_scope_uart/dut/u_soc/irom_addr /tb_scope_uart/dut/u_soc/irom_data /tb_scope_uart/dut/u_soc/irom_en
 /tb_scope_uart/dut/u_soc/perip_addr /tb_scope_uart/dut/u_soc/perip_wdata
 /tb_scope_uart/dut/u_soc/perip_rdata /tb_scope_uart/dut/u_soc/perip_ren
 /tb_scope_uart/dut/u_soc/perip_wen /tb_scope_uart/dut/u_soc/perip_mask
 /tb_scope_uart/dut/u_soc/bus_hit_dram /tb_scope_uart/dut/u_soc/bus_hit_mmio
 /tb_scope_uart/dut/u_soc/bus_re_dram /tb_scope_uart/dut/u_soc/bus_we_dram
 /tb_scope_uart/dut/u_soc/dram_rdata
} {
 set obj [get_objects $path]
 if {![llength $obj]} {error "Missing $path"}
 log_vcd $obj
}
run 8 us
close_vcd
quit
