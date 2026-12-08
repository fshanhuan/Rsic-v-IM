@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp001_reset.vcd" -a "%~dp001_reset.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp001_reset.tcl"
