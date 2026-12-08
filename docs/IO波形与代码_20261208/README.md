# I/O波形与代码验证

先打开：示波器IO波形与代码说明.html（可放大、检索）或同名PDF。

- 文档前置86个信号说明表；15张真实GTKWave截图，颜色分类、红框A/B和代码行号对应。
- sources/scope_uart_diag.c：代表性demo完整源码，与当前串口诊断固件一致；文档重点说明rx/capture/tx。
- waves/01～15的.cmd：双击恢复GTKWave对应信号、颜色和时间范围。用现有C:/iverilog/bin/gtkwave.exe。
- images：红框标注后的图；screenshots：原始GTKWave窗口截图，保留时间轴和真实数值。
- 信号说明表.csv：完整层次路径、位宽、用途、关联图号。
- raw/*.vcd.gz：原始VCD压缩存档，GTKWave支持gzip；完整时间148.263010ms。
- sources：本次使用的C/SV/汇编源码快照；source_hashes.json记录原项目来源文件SHA-256。
- checks：仿真通过日志、从本次完整VCD的真实tx逐位解码得到的全文、解析校验结果。
- scripts：捕获、裁剪、补充测试和文档生成脚本。

本次系统仿真使用数字DRP源、真实RISC-V程序，UART为缩短仿真改为1Mbaud，实板仍115200；图14～15为模块直接刺激，不能误认成CPU软件测试。核心不含物理XADC模拟前端、MMCM、SW0、PS/DDR引脚模型；外部HDMI/LCD/DAC未接入，不编造其波形。

复现主捕获（在D:/scope_uart_20261208执行，需保留已编译的uart_system快照）：

    D:/Xilinx/Vivado/2022.2/bin/xsim.bat uart_system -tclbatch IO_Waveforms/scripts/capture_io_uart.tcl -wdb checks/io_datapath.wdb -log checks/io_datapath_xsim.log

如果改过RTL/C，先用UART_Test_Package/run_uart_sim.py重新编译快照再捕获。补充测试用scripts/tb_io_blocks.sv和capture_io_blocks.tcl，可在io_block_sim目录重跑。

本次工作只增加仿真、图和文档；未修改已下载位流，未写TF卡。800点采集与发送分时，不能当连续无间断采样；触发仅检测，未作触发位置帧对齐。源代码中的旧200kHz注释不代表当前配置，recorder_core实际POLL_HZ=20000。
