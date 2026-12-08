@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp010_video.vcd" -a "%~dp010_video.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp010_video.tcl"
