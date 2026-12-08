@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp006_column.vcd" -a "%~dp006_column.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp006_column.tcl"
