# SPDX-License-Identifier: MIT
# =============================================================================
# scripts/backup.ps1  --  snapshot the project into a 7z archive on ANOTHER disk.
#
#   usage:  powershell -NoProfile -File scripts/backup.ps1 -WhatIf
#           powershell -NoProfile -File scripts/backup.ps1 -Destination E:\backup\ees331_scope2
#
# HARD RULES (read before editing this file):
#   * NEVER use `rd /s /q`, `del /s`, `rm -rf` or any recursive delete on a
#     directory tree. That is how projects die.
#   * Before deleting ANY file or directory, print its ABSOLUTE path first, and
#     then remove exactly that already-printed path (one path at a time).
#   * This script is pure ASCII on purpose: Windows PowerShell 5.1 reads .ps1
#     files as ANSI, so non-ASCII characters get mangled.
#
# Env overrides: EES331_7Z = full path to 7z.exe. (dev_env.ps1 honours
# EES331_PYTHON / EES331_IVERILOG / EES331_GIT the same way.)
# =============================================================================
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    # Target directory. Put it on a DIFFERENT physical disk than the project.
    [string] $Destination = 'E:\backup\ees331_scope2',

    # Project root; defaults to the parent of this script's folder.
    [string] $ProjectRoot,

    # How many archives to keep in $Destination (0 = keep everything).
    [int] $Keep = 10,

    # 7z compression level 0..9.
    [int] $Compression = 7,

    # Escape hatch: allow archiving onto the same disk (not recommended).
    [switch] $AllowSameDrive
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Write-Step {
    param([string] $Message)
    Write-Host ('[backup] ' + $Message)
}

function Find-SevenZip {
    $candidates = New-Object System.Collections.ArrayList
    if ($env:EES331_7Z) { [void]$candidates.Add($env:EES331_7Z) }
    if ($env:ProgramFiles) { [void]$candidates.Add((Join-Path $env:ProgramFiles '7-Zip\7z.exe')) }
    if (${env:ProgramFiles(x86)}) { [void]$candidates.Add((Join-Path ${env:ProgramFiles(x86)} '7-Zip\7z.exe')) }
    if ($env:LOCALAPPDATA) { [void]$candidates.Add((Join-Path $env:LOCALAPPDATA 'Programs\7-Zip\7z.exe')) }
    [void]$candidates.Add('D:\tools\7-Zip\7z.exe')
    [void]$candidates.Add('C:\tools\7-Zip\7z.exe')

    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    $cmd = Get-Command '7z.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cmd = Get-Command '7za.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

# ---------------------------------------------------------------- 1.7z present
$sevenZip = Find-SevenZip
if (-not $sevenZip) {
    Write-Step '7z.exe not found -- 7-Zip is required to build the archive.'
    Write-Step 'This is NOT an error for -WhatIf runs, so the script exits 0 here.'
    Write-Step 'Install hint: choco install 7zip   (or https://www.7-zip.org/download.html)'
    Write-Step 'Then re-run: powershell -NoProfile -File scripts/backup.ps1'
    exit 0
}
Write-Step ('7z: ' + $sevenZip)

# ------------------------------------------------------------ 2. project root
if (-not $ProjectRoot) {
    $ProjectRoot = Split-Path -Parent $PSScriptRoot
}
if (-not (Test-Path -LiteralPath $ProjectRoot -PathType Container)) {
    Write-Step ('project root not found: ' + $ProjectRoot)
    exit 2
}
$ProjectRoot = (Resolve-Path -LiteralPath $ProjectRoot).ProviderPath
if (-not (Test-Path -LiteralPath (Join-Path $ProjectRoot 'SPEC.md') -PathType Leaf)) {
    Write-Step ('refusing to back up: SPEC.md is missing under ' + $ProjectRoot)
    exit 2
}
$leaf = Split-Path -Leaf $ProjectRoot
Write-Step ('project root: ' + $ProjectRoot)

# --------------------------------------------------------------- 3. destination
$Destination = [System.IO.Path]::GetFullPath($Destination)
$srcRoot = [System.IO.Path]::GetPathRoot($ProjectRoot)
$dstRoot = [System.IO.Path]::GetPathRoot($Destination)
if ($srcRoot -and $dstRoot -and (-not $AllowSameDrive)) {
    if ($srcRoot.TrimEnd('\').ToLowerInvariant() -eq $dstRoot.TrimEnd('\').ToLowerInvariant()) {
        Write-Step ('destination is on the SAME volume as the project (' + $dstRoot.TrimEnd('\') + ').')
        Write-Step 'A backup on the same disk is not a backup. Pass another -Destination,'
        Write-Step 'or pass -AllowSameDrive if you really mean it.'
        exit 3
    }
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$archiveName = 'ees331_scope2_' + $stamp + '.7z'
$archivePath = Join-Path $Destination $archiveName

$files = @(Get-ChildItem -LiteralPath $ProjectRoot -Recurse -Force -File -ErrorAction SilentlyContinue)
$totalBytes = 0
foreach ($f in $files) { $totalBytes = $totalBytes + $f.Length }
$totalMb = [math]::Round($totalBytes / 1MB, 2)

Write-Step ('source size: ' + $files.Count + ' files, ' + $totalMb + ' MB')
Write-Step ('archive    : ' + $archivePath)

# ---------------------------------------------------------------- 4. WhatIf
if ($WhatIfPreference) {
    Write-Step 'WHATIF: nothing is written, nothing is deleted. Plan follows.'
    Write-Step ('  would create dir : ' + $Destination)
    Write-Step ('  would create file: ' + $archivePath)
    Write-Step ('  would run        : "' + $sevenZip + '" a -t7z -mx=' + $Compression + ' -mmt=on -y -- "' + $archivePath + '" "' + $leaf + '"')
    Write-Step ('  working dir      : ' + (Split-Path -Parent $ProjectRoot))
    if ($Keep -gt 0 -and (Test-Path -LiteralPath $Destination -PathType Container)) {
        $existing = @(Get-ChildItem -LiteralPath $Destination -File -Filter 'ees331_scope2_*.7z' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending)
        $stale = @($existing | Select-Object -Skip ($Keep - 1))
        Write-Step ('  retention        : keep newest ' + $Keep + ', would delete ' + $stale.Count + ' old archive(s)')
        foreach ($s in $stale) {
            Write-Step ('    would delete: ' + $s.FullName)
        }
    }
    exit 0
}

# -------------------------------------------------------------- 5. archive it
if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
    Write-Step ('creating destination: ' + $Destination)
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
}

$sevenArgs = @(
    'a',
    '-t7z',
    ('-mx=' + $Compression),
    '-mmt=on',
    '-y',
    '--',
    $archivePath,
    $leaf
)

Push-Location -LiteralPath (Split-Path -Parent $ProjectRoot)
try {
    Write-Step 'archiving...'
    & $sevenZip @sevenArgs
    $code = $LASTEXITCODE
}
finally {
    Pop-Location
}

if ($code -ne 0) {
    Write-Step ('7z failed with exit code ' + $code + '; no retention cleanup was run.')
    exit 4
}
if (-not (Test-Path -LiteralPath $archivePath -PathType Leaf)) {
    Write-Step ('7z reported success but the archive is missing: ' + $archivePath)
    exit 4
}

$item = Get-Item -LiteralPath $archivePath
$hash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash
Write-Step ('done: ' + $item.FullName)
Write-Step ('size: ' + [math]::Round($item.Length / 1MB, 2) + ' MB')
Write-Step ('sha256: ' + $hash)

# -------------------------------------------------------------- 6. retention
if ($Keep -gt 0) {
    $archives = @(Get-ChildItem -LiteralPath $Destination -File -Filter 'ees331_scope2_*.7z' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    $stale = @($archives | Select-Object -Skip $Keep)
    foreach ($old in $stale) {
        # Print the absolute path BEFORE deleting it. Always.
        Write-Step ('deleting old archive: ' + $old.FullName)
        Remove-Item -LiteralPath $old.FullName -Force
        if (Test-Path -LiteralPath $old.FullName) {
            Write-Step ('  WARNING: still present after delete: ' + $old.FullName)
        }
    }
    Write-Step ('retention: kept ' + [math]::Min($Keep, $archives.Count) + ' of ' + $archives.Count + ' archive(s)')
}

exit 0
