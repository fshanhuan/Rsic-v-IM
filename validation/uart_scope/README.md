# 串口示波器验证

`scope_uart_diag.c` 是真实 RV32IM 固件；`tb_scope_uart.sv` 用数字 DRP 模型驱动完整 CPU 系统并按位校验 UART。`ScopeViewer.ps1` 是 PC 串口波形查看器。实板 115200、8N1、无流控，仿真为缩短运行时间使用 1 Mbaud。

在仓库根目录执行（PowerShell，需 WSL RISC-V 工具链和 Vivado 2022.2）：

```powershell
& ./validation/uart_scope/build_uart.ps1 -BuildRoot D:\scope_uart_new -VivadoBin D:\Xilinx\Vivado\2022.2\bin
$env:VIVADO_BIN='D:\Xilinx\Vivado\2022.2\bin'
python ./validation/uart_scope/run_uart_sim.py D:\scope_uart_new
& ./validation/uart_scope/ScopeViewer.ps1 -SelfTest
& ./validation/uart_scope/ScopeViewer.ps1
```

`build_uart.ps1` 在独立目录准备硬件并替换该构建的 C 固件，不覆盖仓库原始数字自检程序。默认路径仅方便本机；可通过参数或环境变量修改。历史操作说明的绝对路径指向旧交付目录。

当前为采集 800 点后停止采样并发送，不能据此声称连续实时采样。查看器中的标称电压换算未经外部非零电压校准。
