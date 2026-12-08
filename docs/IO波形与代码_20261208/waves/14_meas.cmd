@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp014_meas.vcd" -a "%~dp014_meas.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp014_meas.tcl"
