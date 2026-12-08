@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp011_uart_tx.vcd" -a "%~dp011_uart_tx.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp011_uart_tx.tcl"
