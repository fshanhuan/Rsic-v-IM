# SPDX-License-Identifier: MIT
# =============================================================================
# scripts/dev_env.ps1  --  tell you whether this machine can build/run the
#                          project, and what to install if it cannot.
#
#   usage:  powershell -NoProfile -File scripts/dev_env.ps1
#           powershell -NoProfile -File scripts/dev_env.ps1 -Strict
#           powershell -NoProfile -File scripts/dev_env.ps1 -RunVivadoVersion
#
# What it does:
#   * finds python / iverilog / git / Vivado (plus 7-Zip, used by backup.ps1);
#   * prints the resolved absolute path and version of each;
#   * prints an install hint for anything missing. It NEVER installs anything,
#     never edits PATH, never writes a file.
#
# Exit codes:
#   0 = all four core tools found (or -Strict not given and something missing)
#   1 = -Strict was given and at least one core tool is missing
#
# Pure ASCII on purpose: Windows PowerShell 5.1 reads .ps1 files as ANSI.
# =============================================================================
[CmdletBinding()]
param(
    # Make the exit code non-zero when a core tool is missing.
    [switch] $Strict,

    # Actually run `vivado -version` (slow, ~10 s). Off by default.
    [switch] $RunVivadoVersion
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Continue'

$script:missing = New-Object System.Collections.ArrayList

function Write-Head {
    param([string] $Text)
    Write-Host ''
    Write-Host ('== ' + $Text)
}

function Show-Tool {
    param(
        [string] $Name,
        [string] $Path,
        [string] $Version,
        [string] $Note,
        [switch] $Core
    )
    $nameCol = $Name.PadRight(9)
    if ($Path) {
        $v = $Version
        if (-not $v) { $v = '?' }
        $width = 26
        if ($v.Length -ge $width) {
            Write-Host ('  [ ok ] ' + $nameCol + ' ' + $v + '  -> ' + $Path)
        }
        else {
            Write-Host ('  [ ok ] ' + $nameCol + ' ' + $v.PadRight($width) + '-> ' + $Path)
        }
        if ($Note) { Write-Host ('         ' + $Note) }
    }
    else {
        Write-Host ('  [MISS] ' + $nameCol + ' not found')
        if ($Note) { Write-Host ('         ' + $Note) }
        if ($Core) { [void]$script:missing.Add($Name) }
    }
}

function Get-FirstLine {
    param([string] $Exe, [string[]] $Arguments)
    try {
        $out = & $Exe @Arguments 2>&1
        foreach ($l in $out) {
            $s = [string]$l
            if ($s -and $s.Trim().Length -gt 0) { return $s.Trim() }
        }
    }
    catch {
        return $null
    }
    return $null
}

# -------------------------------------------------------------------- python
function Find-Python {
    $candidates = New-Object System.Collections.ArrayList
    # Environment first (P3): DSH_PYTHON is the generic harness variable,
    # EES331_PYTHON is the old repo-specific name and stays as an alias.
    # The long path below is THIS machine's interpreter and is only the last
    # explicit fallback before the PATH lookup.
    if ($env:DSH_PYTHON) { [void]$candidates.Add($env:DSH_PYTHON) }
    if ($env:EES331_PYTHON) { [void]$candidates.Add($env:EES331_PYTHON) }
    [void]$candidates.Add('C:\Users\14000\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe')
    [void]$candidates.Add('C:\Python312\python.exe')
    [void]$candidates.Add('C:\Python311\python.exe')
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    foreach ($n in @('python.exe', 'python3.exe')) {
        $cmd = Get-Command $n -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) {
            if ($cmd.Source -like '*WindowsApps*') {
                # Microsoft Store alias stub: it opens the Store, does not run.
                return ('STORE_ALIAS:' + $cmd.Source)
            }
            return $cmd.Source
        }
    }
    return $null
}

Write-Head 'EES331 scope2 -- development environment'
Write-Host ('  machine : ' + $env:COMPUTERNAME + '   powershell ' + $PSVersionTable.PSVersion.ToString())
Write-Host ('  project : ' + (Split-Path -Parent $PSScriptRoot))

# ------------------------------------------------------------------- 1. python
$python = Find-Python
$pythonNote = ''
$pythonVersion = ''
if ($python -and $python.StartsWith('STORE_ALIAS:')) {
    $stub = $python.Substring('STORE_ALIAS:'.Length)
    $python = $null
    $pythonNote = 'Only the Microsoft Store alias was found (' + $stub + '); it does not run python.'
}
if ($python) {
    $pythonVersion = Get-FirstLine -Exe $python -Arguments @('--version')
    if ($pythonVersion -and $pythonVersion -notlike 'Python*') { $pythonVersion = 'Python ' + $pythonVersion }
}
Show-Tool -Name 'python' -Path $python -Version $pythonVersion -Note $pythonNote -Core

if (-not $python) {
    Write-Host '         hint: winget install Python.Python.3.12   or   https://www.python.org/downloads/'
    Write-Host '         hint: this repo expects 3.9+; pyserial is needed by tools/ (pip install pyserial)'
    Write-Host '         hint: or set DSH_PYTHON=<python.exe> (EES331_PYTHON also works) to pin the interpreter'
}

# ----------------------------------------------------------------- 2. iverilog
function Find-Iverilog {
    $candidates = New-Object System.Collections.ArrayList
    # Environment first (P3): IVERILOG is the name scripts/offline_gate.ps1
    # reads, EES331_IVERILOG is the old alias; the paths are last-resort.
    if ($env:IVERILOG) { [void]$candidates.Add($env:IVERILOG) }
    if ($env:EES331_IVERILOG) { [void]$candidates.Add($env:EES331_IVERILOG) }
    [void]$candidates.Add('D:\eda_tools\iverilog\bin\iverilog.exe')
    [void]$candidates.Add('C:\iverilog\bin\iverilog.exe')
    [void]$candidates.Add('C:\Program Files\iverilog\bin\iverilog.exe')
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    $cmd = Get-Command 'iverilog.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$iverilog = Find-Iverilog
$iverilogVersion = ''
if ($iverilog) { $iverilogVersion = Get-FirstLine -Exe $iverilog -Arguments @('-V') }
Show-Tool -Name 'iverilog' -Path $iverilog -Version $iverilogVersion -Core
if (-not $iverilog) {
    Write-Host '         hint: choco install iverilog   or   http://bleyer.org/icarus/'
    Write-Host '         hint: needed only for the syntax check: iverilog -g2012 -o nul board/rec_mmio.sv'
    Write-Host '         hint: or set IVERILOG=<iverilog.exe> (EES331_IVERILOG also works)'
}

# ---------------------------------------------------------------------- 3. git
function Find-Git {
    $candidates = New-Object System.Collections.ArrayList
    # Environment first (P3); the MinGit path is this machine's toolchain and is
    # only the last fallback before the PATH lookup.
    if ($env:DSH_GIT) { [void]$candidates.Add($env:DSH_GIT) }
    if ($env:EES331_GIT) { [void]$candidates.Add($env:EES331_GIT) }
    [void]$candidates.Add('D:\tools\MinGit\cmd\git.exe')
    [void]$candidates.Add('C:\Program Files\Git\cmd\git.exe')
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    $cmd = Get-Command 'git.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$git = Find-Git
$gitVersion = ''
if ($git) { $gitVersion = Get-FirstLine -Exe $git -Arguments @('--version') }
Show-Tool -Name 'git' -Path $git -Version $gitVersion -Core
if (-not $git) {
    Write-Host '         hint: winget install Git.Git   or   https://git-scm.com/download/win'
    Write-Host '         hint: or set DSH_GIT=<git.exe> (EES331_GIT also works)'
}

# -------------------------------------------------------------------- 4. Vivado
function Find-Vivado {
    $roots = New-Object System.Collections.ArrayList
    if ($env:XILINX_VIVADO) { [void]$roots.Add($env:XILINX_VIVADO) }
    [void]$roots.Add('C:\Xilinx\Vivado')
    [void]$roots.Add('D:\Xilinx\Vivado')
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r -PathType Container)) { continue }
        # $r may itself be a versioned install dir (XILINX_VIVADO), or a parent.
        $direct = Join-Path $r 'bin\vivado.bat'
        if (Test-Path -LiteralPath $direct -PathType Leaf) { return $direct }
        $versions = @(Get-ChildItem -LiteralPath $r -Directory -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending)
        foreach ($v in $versions) {
            $bat = Join-Path $v.FullName 'bin\vivado.bat'
            if (Test-Path -LiteralPath $bat -PathType Leaf) { return $bat }
        }
    }
    foreach ($n in @('vivado.bat', 'vivado.exe')) {
        $cmd = Get-Command $n -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) { return $cmd.Source }
    }
    return $null
}

$vivado = Find-Vivado
$vivadoVersion = ''
if ($vivado) {
    # Cheap version: the install folder is named after the release (2020.2 ...).
    $parent = Split-Path -Parent (Split-Path -Parent $vivado)
    $leafName = Split-Path -Leaf $parent
    if ($leafName -match '^\d{4}\.\d') { $vivadoVersion = $leafName }
    else { $vivadoVersion = 'installed' }
    if ($RunVivadoVersion) {
        Write-Host '         (running vivado -version, this takes ~10 s)'
        $vivadoVersion = Get-FirstLine -Exe $vivado -Arguments @('-version')
    }
}
Show-Tool -Name 'vivado' -Path $vivado -Version $vivadoVersion -Core
if (-not $vivado) {
    Write-Host '         hint: install Vivado from https://www.xilinx.com/support/download.html'
    Write-Host '         hint: free WebPACK edition is enough for xc7z020; ~20 GB download.'
    Write-Host '         hint: not needed for CI -- the RTL check uses iverilog instead.'
}

# ------------------------------------------------------- 5. 7-Zip (bonus, no core)
function Find-SevenZip {
    $candidates = New-Object System.Collections.ArrayList
    if ($env:ProgramFiles) { [void]$candidates.Add((Join-Path $env:ProgramFiles '7-Zip\7z.exe')) }
    if (${env:ProgramFiles(x86)}) { [void]$candidates.Add((Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe')) }
    [void]$candidates.Add('D:\tools\7-Zip\7z.exe')
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    $cmd = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

$sevenZip = Find-SevenZip
$sevenVersion = ''
if ($sevenZip) { $sevenVersion = Get-FirstLine -Exe $sevenZip -Arguments @('i') }
Show-Tool -Name '7-Zip' -Path $sevenZip -Version $sevenVersion
if (-not $sevenZip) {
    Write-Host '         hint: choco install 7zip   (optional: backup.ps1 falls back to Compress-Archive / python zipfile)'
}

# ---------------------------------------------------------------------- summary
Write-Head 'summary'
if ($script:missing.Count -eq 0) {
    Write-Host '  All four core tools are present. You can build, sim-check and back up.'
}
else {
    Write-Host ('  Missing core tool(s): ' + ($script:missing -join ', '))
    Write-Host '  Nothing was installed automatically -- install by hand using the hints above.'
}

Write-Host ''
Write-Host 'Next commands (from the project root):'
Write-Host '  powershell -NoProfile -File scripts/backup.ps1 -WhatIf        # dry-run the backup'
Write-Host '  python tools/scope_serial.py --selftest                       # no hardware needed'
Write-Host '  python diag/accept.py --selftest'
Write-Host '  python diag/chk_timing.py --selftest'
Write-Host '  iverilog -g2012 -o nul board/rec_mmio.sv'
Write-Host '  python tools/board_flash.py --dry                             # print the JTAG sequence'

if ($Strict -and $script:missing.Count -gt 0) { exit 1 }
exit 0
