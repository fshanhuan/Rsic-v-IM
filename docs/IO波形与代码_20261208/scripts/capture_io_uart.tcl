open_vcd D:/scope_uart_20261208/checks/io_datapath.vcd
foreach path {
 /tb_scope_uart/rst_n /tb_scope_uart/rx /tb_scope_uart/tx
 /tb_scope_uart/addr /tb_scope_uart/den /tb_scope_uart/delay /tb_scope_uart/data
 /tb_scope_uart/led /tb_scope_uart/hs /tb_scope_uart/vs /tb_scope_uart/de
 /tb_scope_uart/pixels /tb_scope_uart/status /tb_scope_uart/commits
 /tb_scope_uart/capture_requested /tb_scope_uart/expected_count
 /tb_scope_uart/dut/rst /tb_scope_uart/dut/xadc_drdy
 /tb_scope_uart/dut/adc_en /tb_scope_uart/dut/adc_rd_en
 /tb_scope_uart/dut/adc_rd_data /tb_scope_uart/dut/adc_last
 /tb_scope_uart/dut/adc_level /tb_scope_uart/dut/adc_full
 /tb_scope_uart/dut/adc_ovf /tb_scope_uart/dut/adc_cnt
 /tb_scope_uart/dut/adc_stb /tb_scope_uart/dut/sample_valid
 /tb_scope_uart/dut/u_xadc/st /tb_scope_uart/dut/u_xadc/rx
 /tb_scope_uart/dut/u_xadc/do_wr /tb_scope_uart/dut/u_xadc/do_rd
 /tb_scope_uart/dut/ext_we /tb_scope_uart/dut/ext_idx
 /tb_scope_uart/dut/ext_wdata /tb_scope_uart/dut/ext_rdata
 /tb_scope_uart/dut/col_wr /tb_scope_uart/dut/col_col
 /tb_scope_uart/dut/col_min /tb_scope_uart/dut/col_max
 /tb_scope_uart/dut/disp_commit /tb_scope_uart/dut/col_wr_bank
 /tb_scope_uart/dut/commit_count /tb_scope_uart/dut/frame_tick
 /tb_scope_uart/dut/trig_fired /tb_scope_uart/dut/trig_above
 /tb_scope_uart/dut/trig_count /tb_scope_uart/dut/trig_en
 /tb_scope_uart/dut/trig_th /tb_scope_uart/dut/meas_min
 /tb_scope_uart/dut/meas_max /tb_scope_uart/dut/meas_mean
 /tb_scope_uart/dut/meas_cnt
 /tb_scope_uart/dut/u_soc/cpu_rst /tb_scope_uart/dut/u_soc/led_reg
 /tb_scope_uart/dut/u_soc/perip_ren /tb_scope_uart/dut/u_soc/perip_wen
 /tb_scope_uart/dut/u_soc/perip_addr /tb_scope_uart/dut/u_soc/perip_wdata
 /tb_scope_uart/dut/u_soc/bus_mmio_idx
 /tb_scope_uart/dut/u_soc/mmio_rdata /tb_scope_uart/dut/u_soc/bus_hit_mmio
 /tb_scope_uart/dut/u_soc/uart_busy
 /tb_scope_uart/dut/u_soc/con_rx_valid /tb_scope_uart/dut/u_soc/con_rx_data
 /tb_scope_uart/dut/u_soc/rx_avail /tb_scope_uart/dut/u_soc/rx_cnt
 /tb_scope_uart/dut/u_soc/rx_pop /tb_scope_uart/dut/u_soc/rx_ovf
 /tb_scope_uart/dut/u_display/commit_tgl /tb_scope_uart/dut/u_display/commit_s1
 /tb_scope_uart/dut/u_display/commit_s2 /tb_scope_uart/dut/u_display/commit_s3
 /tb_scope_uart/dut/u_display/commit_pend /tb_scope_uart/dut/u_display/bank_r
 /tb_scope_uart/dut/u_display/bank_r_s1 /tb_scope_uart/dut/u_display/bank_r_s2
 /tb_scope_uart/dut/u_display/trace_on /tb_scope_uart/dut/u_display/de_d
} {
 set objects [get_objects $path]
 if {![llength $objects]} {error "Missing requested signal $path"}
 log_vcd $objects
}
run all
close_vcd
quit
