connect
targets -set -filter {name =~ "xc7z020*"}
fpga -file D:/fpga_wifi_bringup/wifi_proj/wifi_proj.runs/impl_1/wifi_top.bit
puts "PROGRAMMED_OK"
exit
