@echo off
start "" "C:\iverilog\bin\gtkwave.exe" -f "%~dp005_adc_mmio.vcd" -a "%~dp005_adc_mmio.gtkw" -r "%~dp0io.gtkwaverc" -S "%~dp005_adc_mmio.tcl"
