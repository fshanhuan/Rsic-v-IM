@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp015_text.vcd" -a "%~dp015_text.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp015_text.tcl"
