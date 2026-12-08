@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp012_led.vcd" -a "%~dp012_led.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp012_led.tcl"
