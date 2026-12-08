open_vcd D:/scope_uart_20261208/checks/io_blocks.vcd
foreach path {
 /tb_io_blocks/clk /tb_io_blocks/pix_clk /tb_io_blocks/rst
 /tb_io_blocks/sample /tb_io_blocks/sample_stb
 /tb_io_blocks/min_v /tb_io_blocks/max_v /tb_io_blocks/mean_v
 /tb_io_blocks/vpp /tb_io_blocks/win_cnt
 /tb_io_blocks/u_meas/cnt /tb_io_blocks/u_meas/acc
 /tb_io_blocks/text_we /tb_io_blocks/text_addr /tb_io_blocks/text_data
 /tb_io_blocks/u_display/fifo_wfull /tb_io_blocks/u_display/fifo_rempty
 /tb_io_blocks/u_display/text_pop /tb_io_blocks/u_display/fifo_rdata
 /tb_io_blocks/text_cell0
} {log_vcd [get_objects $path]}
run all
close_vcd
quit
