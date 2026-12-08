@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp002_uart_rx.vcd" -a "%~dp002_uart_rx.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp002_uart_rx.tcl"
