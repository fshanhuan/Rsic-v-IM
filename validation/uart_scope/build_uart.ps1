param(
 [string]$SourceRoot=(Split-Path -Parent (Split-Path -Parent $PSScriptRoot)),
 [string]$BuildRoot='D:\scope_uart_rebuild',
 [string]$VivadoBin='D:\Xilinx\Vivado\2022.2\bin',
 [switch]$SkipVivado
)
$ErrorActionPreference='Stop'
if($BuildRoot -match '[^\x00-\x7F]'){throw 'Use an ASCII build path'}
& (Join-Path $SourceRoot 'prepare_scope_stage.ps1') -SourceRoot $SourceRoot -BuildRoot $BuildRoot
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'scope_uart_diag.c') -Destination (Join-Path $BuildRoot 'scope_selftest.c') -Force
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'tb_scope_uart.sv') -Destination (Join-Path $BuildRoot 'sim\tb_scope_uart.sv')
$linuxBuild='/mnt/'+$BuildRoot.Substring(0,1).ToLower()+$BuildRoot.Substring(2).Replace('\','/')
wsl.exe -e bash -lc "cd '$linuxBuild' && bash build_firmware.sh"
if($LASTEXITCODE){throw 'Firmware build failed'}
if(!$SkipVivado){
 Push-Location -LiteralPath $BuildRoot
 try{& (Join-Path $VivadoBin 'vivado.bat') -mode batch -notrace -source build_project_rec.tcl -log uart_build.log -journal uart_build.jou
 if($LASTEXITCODE){throw 'Vivado build failed'}}finally{Pop-Location}
}
