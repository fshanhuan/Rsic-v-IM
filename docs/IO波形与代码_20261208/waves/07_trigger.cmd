@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp007_trigger.vcd" -a "%~dp007_trigger.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp007_trigger.tcl"
