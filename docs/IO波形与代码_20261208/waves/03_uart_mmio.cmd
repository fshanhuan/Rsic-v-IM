@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp003_uart_mmio.vcd" -a "%~dp003_uart_mmio.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp003_uart_mmio.tcl"
