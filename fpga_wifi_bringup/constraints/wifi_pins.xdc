# EES-331 WiFi 透传最小验证 —— 引脚约束（手册 §25 "PL----WIFI"）
# Board: xc7z020clg484-1

create_clock -period 10.000 -name sys_clk [get_ports sys_clk]

set_property -dict {PACKAGE_PIN M19 IOSTANDARD LVCMOS33} [get_ports sys_clk]
set_property -dict {PACKAGE_PIN L18 IOSTANDARD LVCMOS33} [get_ports btn_rst_n]

# ---- WiFi 模块（USR-WIFI232-A，UART 透传）----
# 实测正确：FPGA 发送到 AB17（模块 RX），AA17 是模块 TX
set_property -dict {PACKAGE_PIN AB17 IOSTANDARD LVCMOS33} [get_ports wf_tx]
set_property -dict {PACKAGE_PIN AA17 IOSTANDARD LVCMOS33} [get_ports wf_rx]
set_property -dict {PACKAGE_PIN U19  IOSTANDARD LVCMOS33} [get_ports wf_reset]

# ---- LED ----
set_property -dict {PACKAGE_PIN U6 IOSTANDARD LVCMOS33} [get_ports {led[0]}]
set_property -dict {PACKAGE_PIN U5 IOSTANDARD LVCMOS33} [get_ports {led[1]}]
set_property -dict {PACKAGE_PIN V7 IOSTANDARD LVCMOS33} [get_ports {led[2]}]
set_property -dict {PACKAGE_PIN W7 IOSTANDARD LVCMOS33} [get_ports {led[3]}]
set_property -dict {PACKAGE_PIN W6 IOSTANDARD LVCMOS33} [get_ports {led[4]}]
set_property -dict {PACKAGE_PIN W5 IOSTANDARD LVCMOS33} [get_ports {led[5]}]
set_property -dict {PACKAGE_PIN U7 IOSTANDARD LVCMOS33} [get_ports {led[6]}]
set_property -dict {PACKAGE_PIN V4  IOSTANDARD LVCMOS33} [get_ports debug_dead]

set_false_path -from [get_ports {btn_rst_n wf_rx}]
set_false_path -to   [get_ports {wf_tx wf_reset led[*] debug_dead}]
