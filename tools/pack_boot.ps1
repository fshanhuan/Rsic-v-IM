# Create a local BOOT.BIN after the hardware and both ARM ELFs are ready.
# This script never formats a card, writes raw sectors or programs hardware.
param(
    [Parameter(Mandatory = $true)][string]$Fsbl,
    [Parameter(Mandatory = $true)][string]$SocBit,
    [Parameter(Mandatory = $true)][string]$ArmApp,
    [string]$Bootgen = 'C:\Xilinx\Vivado\2022.2\bin\bootgen.bat',
    [string]$OutDir = ''
)
$ErrorActionPreference = 'Stop'

function Require-ArmElf([string]$Path, [string]$Label) {
    $resolved = (Resolve-Path -LiteralPath $Path).Path
    $bytes = [System.IO.File]::ReadAllBytes($resolved)
    if ($bytes.Length -lt 52 -or $bytes[0] -ne 0x7F -or
        $bytes[1] -ne 0x45 -or $bytes[2] -ne 0x4C -or $bytes[3] -ne 0x46) {
        throw "$Label is not an ELF file: $resolved"
    }
    if ($bytes[4] -ne 1 -or $bytes[5] -ne 1) {
        throw "$Label must be a 32-bit little-endian Cortex-A9 ELF"
    }
    $machine = [int]$bytes[18] + 256 * [int]$bytes[19]
    if ($machine -ne 40) {
        throw "$Label must target ARM (ELF e_machine=40), got $machine. Do not use a RISC-V ELF here."
    }
    return $resolved
}

$fsblPath = Require-ArmElf $Fsbl 'FSBL'
$appPath = Require-ArmElf $ArmApp 'ARM application'
$bitPath = (Resolve-Path -LiteralPath $SocBit).Path
if ([System.IO.Path]::GetExtension($bitPath) -ne '.bit') {
    throw 'SocBit must be a Vivado .bit file'
}
$bitBytes = [System.IO.File]::ReadAllBytes($bitPath)
$header = [System.Text.Encoding]::ASCII.GetString($bitBytes, 0, [Math]::Min(1024, $bitBytes.Length))
if ($header -notmatch '7z020clg484') {
    throw 'The bitstream header does not identify xc7z020clg484 for EES-331'
}
if (-not (Test-Path -LiteralPath $Bootgen -PathType Leaf)) {
    throw "bootgen not found: $Bootgen"
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $PSScriptRoot 'boot_output'
}
$outputPath = [System.IO.Path]::GetFullPath($OutDir)
if ($outputPath -match '[^\x00-\x7F]') {
    throw 'Use an ASCII-only OutDir, for example D:\fpga_sd\boot_output'
}
New-Item -ItemType Directory -Path $outputPath -Force | Out-Null
Copy-Item -LiteralPath $fsblPath -Destination (Join-Path $outputPath 'fsbl.elf') -Force
Copy-Item -LiteralPath $bitPath -Destination (Join-Path $outputPath 'riscv_soc.bit') -Force
Copy-Item -LiteralPath $appPath -Destination (Join-Path $outputPath 'arm_idle.elf') -Force
$bif = @'
the_ROM_image:
{
    [bootloader] fsbl.elf
    riscv_soc.bit
    arm_idle.elf
}
'@
[System.IO.File]::WriteAllText((Join-Path $outputPath 'boot.bif'), $bif, [System.Text.Encoding]::ASCII)
Push-Location -LiteralPath $outputPath
try {
    & $Bootgen -arch zynq -image boot.bif -o BOOT.BIN -w on
    if ($LASTEXITCODE -ne 0) {
        throw "bootgen failed with exit code $LASTEXITCODE"
    }
    $bootPath = Join-Path $outputPath 'BOOT.BIN'
    if (-not (Test-Path -LiteralPath $bootPath -PathType Leaf)) {
        throw 'bootgen did not produce BOOT.BIN'
    }
    Write-Host "BOOT image created locally: $bootPath"
    Write-Host 'Packaging success does not verify the board PS settings or RISC-V firmware.'
    Get-FileHash -LiteralPath $bootPath -Algorithm SHA256
} finally {
    Pop-Location
}
