# Copy the restored project to an English path before rebuilding with Vivado.
param(
 [string]$SourceRoot=$PSScriptRoot,
 [string]$BuildRoot='D:\fpga_scope_rebuild'
)
$ErrorActionPreference='Stop'
if($BuildRoot -match '[^\x00-\x7F]'){throw 'BuildRoot must use an ASCII path'}
if(Test-Path -LiteralPath $BuildRoot){throw 'Use a new build directory to preserve existing build results'}
$names=@('board_top','reset_sync','sync_mem_dp','soc_bus','uart_rx','uart_tx','boot_loader',
 'axil_slave','dram_shared','ps_ctrl','rec_mmio','i2c_mmio','i2c_master','xadc_sampler',
 'meas_unit','trigger_unit','scope_display','hdmi_timing','hdmi_meas','async_fifo','font5x7',
 'sync_mem','recorder_core')
$files=@(Get-ChildItem -LiteralPath (Join-Path $SourceRoot 'rtl') -Filter '*.sv' | ForEach-Object {'rtl\'+$_.Name})
$files+=@($names | ForEach-Object {'board\'+$_+'.sv'})
$files+=@('project_src\board_top_rec.sv','project_src\boot_rec.hex','project_src\boot_rec_dram.hex',
 'build_project_rec.tcl','v9_board_rec.xdc','scope_selftest.c','build_firmware.sh',
 'sw\crt0.S','sw\link.ld','tools\elf_to_mem.py','scope_run_checks.py','scope_run_fault_checks.py',
 'sim\tb_scope_system.sv','sim\tb_trigger_unit.sv','sim\tb_meas_unit.sv','sim\tb_xadc_sampler.sv',
 'sim\tb_scope_display.sv','sim\tb_hdmi_meas.sv','sim\tb_reset_modes.sv',
 'tools\pack_boot.ps1','tools\verify_boot_image.py')
foreach($relative in $files){if(-not(Test-Path -LiteralPath (Join-Path $SourceRoot $relative))){throw "Missing $relative"}}
foreach($relative in $files){
 $dest=Join-Path $BuildRoot $relative
 New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
 Copy-Item -LiteralPath (Join-Path $SourceRoot $relative) -Destination $dest
}
New-Item -ItemType Directory -Path (Join-Path $BuildRoot 'checks') -Force | Out-Null
Write-Output "SCOPE_STAGE_READY $BuildRoot"
