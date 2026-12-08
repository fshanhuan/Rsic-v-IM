@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp009_bank.vcd" -a "%~dp009_bank.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp009_bank.tcl"
