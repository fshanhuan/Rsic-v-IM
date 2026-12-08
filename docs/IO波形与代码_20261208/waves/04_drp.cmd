@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp004_drp.vcd" -a "%~dp004_drp.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp004_drp.tcl"
