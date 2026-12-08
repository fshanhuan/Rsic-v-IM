@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp008_commit.vcd" -a "%~dp008_commit.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp008_commit.tcl"
