param([string]$BuildRoot = 'D:\fpga_sd_work', [string]$XilinxRoot = 'D:\Xilinx')
$ErrorActionPreference = 'Stop'
$vitis = Join-Path $XilinxRoot 'Vitis\2022.2'
$xsct = Join-Path $vitis 'bin\xsct.bat'
$make = Join-Path $vitis 'gnuwin\bin\make.exe'
$gccBin = Join-Path $vitis 'gnu\aarch32\nt\gcc-arm-none-eabi\bin'
if ($BuildRoot -match '[^\x00-\x7F]') { throw 'Use an ASCII build path' }
$savedPath = $env:PATH
$savedPlatform = $env:RDI_PLATFORM
Push-Location -LiteralPath $BuildRoot
try {
    $env:PATH = "$gccBin;$(Join-Path $vitis 'gnuwin\bin');$savedPath"
    $env:RDI_PLATFORM = 'win64'
    & $xsct (Join-Path $BuildRoot 'build_arm.tcl') *> (Join-Path $BuildRoot 'arm_build.log')
    if ($LASTEXITCODE -ne 0) { throw 'XSCT failed; see arm_build.log' }
    & $make -C (Join-Path $BuildRoot 'arm_app') all *> (Join-Path $BuildRoot 'arm_app_build.log')
    if ($LASTEXITCODE -ne 0) { throw 'ARM app compile failed; see arm_app_build.log' }
    $artifacts = Join-Path $BuildRoot 'artifacts'
    New-Item -ItemType Directory -Path $artifacts -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $BuildRoot 'fsbl\executable.elf') -Destination (Join-Path $artifacts 'fsbl.elf') -Force
    Copy-Item -LiteralPath (Join-Path $BuildRoot 'arm_app\executable.elf') -Destination (Join-Path $artifacts 'arm_idle.elf') -Force
    Write-Host 'RESULT ARM_BUILD_PASS'
} finally {
    Pop-Location
    $env:PATH = $savedPath
    $env:RDI_PLATFORM = $savedPlatform
}
