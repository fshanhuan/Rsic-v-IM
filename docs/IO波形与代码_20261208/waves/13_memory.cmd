@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp013_memory.vcd" -a "%~dp013_memory.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp013_memory.tcl"
