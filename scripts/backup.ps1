# SPDX-License-Identifier: MIT
# =============================================================================
# scripts/backup.ps1  --  snapshot the project onto ANOTHER disk.
#
#   usage:  powershell -NoProfile -File scripts/backup.ps1 -WhatIf
#           powershell -NoProfile -File scripts/backup.ps1 -Destination E:\backup\ees331_scope2
#           powershell -NoProfile -File scripts/backup.ps1 -Compressor python
#
# HARD RULES (read before editing this file):
#   * NEVER use `rd /s /q`, `del /s`, `rm -rf` or any recursive delete on a
#     directory tree. That is how projects die.
#   * Before deleting ANY file or directory, print its ABSOLUTE path first, and
#     then remove exactly that already-printed path (one path at a time).
#   * This script is pure ASCII on purpose: Windows PowerShell 5.1 reads .ps1
#     files as ANSI, so non-ASCII characters get mangled.
#
# Compressor chain (7-Zip is OPTIONAL -- it does not have to be installed):
#   1. 7z.exe            .7z, the original command line, used when one is found;
#   2. Compress-Archive  .zip, the PowerShell 5.1 built-in cmdlet;
#   3. python zipfile    .zip, stdlib only, any Python 3.3 or newer.
#   -Compressor auto (default) walks that chain and falls through when a step is
#   missing, throws, or produces fewer files than the source tree has.
#   -Compressor 7z|zip|python forces one step and makes its failure fatal.
#
# Layout note: the .7z keeps the top-level folder name (ees331_scope2/...), a
# .zip stores paths relative to the project root. Both hold the same files and
# both include hidden items such as .git.
#
# Env overrides: EES331_7Z     = full path to 7z.exe.
#                EES331_PYTHON = python.exe for the zipfile fallback.
# The python interpreter is resolved in this order: -Python parameter,
# $env:EES331_PYTHON, python.exe/python3.exe on PATH, then the bench runtime
# path (same candidates dev_env.ps1 prints). The Microsoft Store alias stub is
# rejected on purpose. Python 3.3+ is enough; no pyserial is needed here.
# =============================================================================
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    # Target directory. Put it on a DIFFERENT physical disk than the project.
    [string] $Destination = 'E:\backup\ees331_scope2',

    # Project root; defaults to the parent of this script's folder.
    [string] $ProjectRoot,

    # How many archives to keep in $Destination (0 = keep everything).
    [int] $Keep = 10,

    # 7z compression level 0..9. For .zip: 0 = store, 1..4 = Fastest,
    # 5..9 = Optimal.
    [ValidateRange(0, 9)]
    [int] $Compression = 7,

    # Escape hatch: allow archiving onto the same disk (not recommended).
    [switch] $AllowSameDrive,

    # auto = 7z -> Compress-Archive -> python zipfile; or force one of them.
    [ValidateSet('auto', '7z', 'zip', 'python')]
    [string] $Compressor = 'auto',

    # python.exe used by the zipfile fallback (overrides EES331_PYTHON / PATH).
    [string] $Python
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# The stdlib-only zip writer handed to `python -c`. Single quotes only: this
# string travels through the native command line, and PowerShell 5.1 cannot
# escape embedded double quotes for native arguments. It prints nothing on
# success; an exception exits python non-zero.
$pythonZipCode = @'
import os, sys, zipfile
root = os.path.abspath(sys.argv[1])
out = os.path.abspath(sys.argv[2])
level = int(sys.argv[3])
out_key = os.path.normcase(out)
base = os.path.basename(root.rstrip(os.sep))
def add(zf, src, arc):
    for name in sorted(os.listdir(src)):
        path = os.path.join(src, name)
        if os.path.normcase(os.path.abspath(path)) == out_key:
            continue
        rel = name if arc == '' else arc + '/' + name
        if os.path.isdir(path):
            add(zf, path, rel)
        else:
            zf.write(path, rel)
kwargs = {'compression': zipfile.ZIP_DEFLATED}
if level > 0:
    kwargs['compresslevel'] = level
try:
    zf = zipfile.ZipFile(out, 'w', **kwargs)
except TypeError:
    zf = zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED)
try:
    add(zf, root, base)
finally:
    zf.close()
'@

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
    foreach ($n in @('7z.exe', '7za.exe')) {
        $cmd = Get-Command $n -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) { return $cmd.Source }
    }
    return $null
}

function Find-Python {
    $candidates = New-Object System.Collections.ArrayList
    if ($Python) { [void]$candidates.Add($Python) }
    if ($env:EES331_PYTHON) { [void]$candidates.Add($env:EES331_PYTHON) }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c }
    }
    if ($Python) {
        Write-Step ('warning: -Python does not point at a file: ' + $Python)
    }
    # PATH next, but never the Microsoft Store alias stub (it opens the Store).
    foreach ($n in @('python.exe', 'python3.exe')) {
        $cmd = Get-Command $n -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source -and ($cmd.Source -notlike '*WindowsApps*')) {
            return $cmd.Source
        }
    }
    # Last resort: the bench runtime (the same path dev_env.ps1 advertises).
    foreach ($c in @('C:\Users\14000\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe',
                     'C:\Python312\python.exe',
                     'C:\Python311\python.exe')) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Get-ZipCompressionLevel {
    param([int] $Level)
    if ($Level -le 0) { return 'NoCompression' }
    if ($Level -le 4) { return 'Fastest' }
    return 'Optimal'
}

# FILE members in an archive (directory entries are not files). A .zip is read
# from its central directory, which does not decompress anything. A .7z listing
# counts directory entries too, so it is reported as unknown (-1) rather than
# pretending to be a file count.
function Get-ArchiveFileCount {
    param([string] $Path)
    if ($Path -like '*.zip') {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [System.IO.Compression.ZipFile]::OpenRead($Path)
        try {
            $count = 0
            foreach ($entry in $zip.Entries) {
                $name = [string]$entry.FullName
                if (-not ($name.EndsWith('/') -or $name.EndsWith('\'))) { $count++ }
            }
            return $count
        }
        finally {
            $zip.Dispose()
        }
    }
    return -1
}

# ------------------------------------------------------------ 1. project root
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

# --------------------------------------------------------------- 2. destination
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
if ($Destination -like ($ProjectRoot.TrimEnd('\') + '\*')) {
    Write-Step ('refusing to back up into the project tree itself: ' + $Destination)
    Write-Step 'Pick a directory outside ' + $ProjectRoot + '.'
    exit 3
}

# ------------------------------------------------------------- 3. compressor
$sevenZip = Find-SevenZip
$hasZipCmdlet = [bool](Get-Command -Name 'Compress-Archive' -ErrorAction SilentlyContinue)
$pythonExe = Find-Python
$zipLevel = Get-ZipCompressionLevel -Level $Compression

$chain = New-Object System.Collections.ArrayList
if ($Compressor -eq '7z') {
    if ($sevenZip) { [void]$chain.Add(@{ Name = '7z'; Path = $sevenZip; Ext = '.7z' }) }
}
elseif ($Compressor -eq 'zip') {
    if ($hasZipCmdlet) { [void]$chain.Add(@{ Name = 'Compress-Archive'; Path = $null; Ext = '.zip' }) }
}
elseif ($Compressor -eq 'python') {
    if ($pythonExe) { [void]$chain.Add(@{ Name = 'python zipfile'; Path = $pythonExe; Ext = '.zip' }) }
}
else {
    if ($sevenZip) { [void]$chain.Add(@{ Name = '7z'; Path = $sevenZip; Ext = '.7z' }) }
    if ($hasZipCmdlet) { [void]$chain.Add(@{ Name = 'Compress-Archive'; Path = $null; Ext = '.zip' }) }
    if ($pythonExe) { [void]$chain.Add(@{ Name = 'python zipfile'; Path = $pythonExe; Ext = '.zip' }) }
}

if ($chain.Count -eq 0) {
    Write-Step ('no usable compressor for -Compressor ' + $Compressor + '.')
    if (-not $sevenZip) { Write-Step '  7z      : not found (hint: choco install 7zip)' }
    if (-not $hasZipCmdlet) { Write-Step '  zip     : Compress-Archive is not available in this PowerShell' }
    if (-not $pythonExe) { Write-Step '  python  : not found (pass -Python <path> or set EES331_PYTHON)' }
    exit 2
}
if (-not $sevenZip) {
    Write-Step '7z.exe not found -- using the built-in fallback chain instead.'
}

# --------------------------------------------------------------- 4. source
$files = @(Get-ChildItem -LiteralPath $ProjectRoot -Recurse -Force -File -ErrorAction SilentlyContinue)
$totalBytes = 0
foreach ($f in $files) { $totalBytes = $totalBytes + $f.Length }
$totalMb = [math]::Round($totalBytes / 1MB, 2)
Write-Step ('source: ' + $files.Count + ' files, ' + $totalMb + ' MB')

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

# ---------------------------------------------------------------- 5. WhatIf
if ($WhatIfPreference) {
    $first = $chain[0]
    $plannedArchive = Join-Path $Destination ('ees331_scope2_' + $stamp + $first.Ext)
    Write-Step 'WHATIF: nothing is written, nothing is deleted. Plan follows.'
    Write-Step ('  compressor       : ' + $first.Name)
    Write-Step ('  would create dir : ' + $Destination)
    Write-Step ('  would create file: ' + $plannedArchive)
    if ($first.Name -eq '7z') {
        Write-Step ('  would run        : "' + $first.Path + '" a -t7z -mx=' + $Compression + ' -mmt=on -y -- "' + $plannedArchive + '" "' + $leaf + '"')
    }
    elseif ($first.Name -eq 'Compress-Archive') {
        Write-Step ('  would run        : Compress-Archive -Path (top-level children of ' + $ProjectRoot + ') -DestinationPath "' + $plannedArchive + '" -CompressionLevel ' + $zipLevel)
    }
    else {
        Write-Step ('  would run        : "' + $first.Path + '" -c <zipfile helper> "' + $ProjectRoot + '" "' + $plannedArchive + '" ' + $Compression)
    }
    if ($chain.Count -gt 1) {
        $fallbacks = @($chain | Select-Object -Skip 1 | ForEach-Object { $_.Name })
        Write-Step ('  fallbacks        : ' + ($fallbacks -join ' -> ') + ' (on failure, in that order)')
    }
    if ($Keep -gt 0 -and (Test-Path -LiteralPath $Destination -PathType Container)) {
        $existing = @(Get-ChildItem -LiteralPath $Destination -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like 'ees331_scope2_*.7z' -or $_.Name -like 'ees331_scope2_*.zip' } |
            Sort-Object LastWriteTime -Descending)
        $stale = @($existing | Select-Object -Skip ($Keep - 1))
        Write-Step ('  retention        : keep newest ' + $Keep + ', would delete ' + $stale.Count + ' old archive(s)')
        foreach ($s in $stale) {
            Write-Step ('    would delete: ' + $s.FullName)
        }
    }
    exit 0
}

# -------------------------------------------------------------- 6. archive it
if (-not (Test-Path -LiteralPath $Destination -PathType Container)) {
    Write-Step ('creating destination: ' + $Destination)
    New-Item -ItemType Directory -Path $Destination -Force | Out-Null
}

$chosen = $null
$archivePath = $null
$archiveFiles = -1
$failure = ''

foreach ($step in $chain) {
    $ext = [string]$step.Ext
    $archivePath = Join-Path $Destination ('ees331_scope2_' + $stamp + $ext)
    Write-Step ('compressor: ' + $step.Name + ' -> ' + $archivePath)
    $ok = $false
    $failure = ''
    try {
        if ($step.Name -eq '7z') {
            $sevenArgs = @(
                'a', '-t7z', ('-mx=' + $Compression), '-mmt=on', '-y', '--',
                $archivePath, $leaf
            )
            Push-Location -LiteralPath (Split-Path -Parent $ProjectRoot)
            try {
                Write-Step 'archiving...'
                & $step.Path @sevenArgs
                $code = $LASTEXITCODE
            }
            finally {
                Pop-Location
            }
            if ($code -ne 0) { $failure = ('7z exit code ' + $code) }
            else { $ok = $true }
        }
        elseif ($step.Name -eq 'Compress-Archive') {
            # Pass every TOP-LEVEL item by name from inside the project root:
            # Compress-Archive is given each hidden item explicitly, otherwise
            # PS 5.1 silently skips it (and .git is a hidden directory).
            $children = @(Get-ChildItem -LiteralPath $ProjectRoot -Force | ForEach-Object { $_.Name })
            if ($children.Count -eq 0) { throw ('project root has no children: ' + $ProjectRoot) }
            Write-Step ('archiving ' + $children.Count + ' top-level items (this can take minutes on a large tree)...')
            Push-Location -LiteralPath $ProjectRoot
            try {
                Compress-Archive -Path $children -DestinationPath $archivePath -CompressionLevel $zipLevel -Force -ErrorAction Stop
            }
            finally {
                Pop-Location
            }
            $ok = $true
        }
        else {
            $pyArgs = @('-c', $pythonZipCode, $ProjectRoot, $archivePath, [string]$Compression)
            Write-Step 'archiving with python zipfile...'
            $pyOut = @(& $step.Path @pyArgs 2>&1)
            $code = $LASTEXITCODE
            if ($code -ne 0) {
                $last = '(no output)'
                $text = @($pyOut | ForEach-Object { ([string]$_).TrimEnd() } |
                          Where-Object { $_.Length -gt 0 })
                if ($text.Count -gt 0) { $last = [string]$text[$text.Count - 1] }
                $failure = ('python exit code ' + $code + ': ' + $last)
            }
            else { $ok = $true }
        }
    }
    catch {
        $ok = $false
        $failure = $_.Exception.Message
    }

    if ($ok -and (Test-Path -LiteralPath $archivePath -PathType Leaf)) {
        $archiveFiles = Get-ArchiveFileCount -Path $archivePath
        Write-Step ('files in archive: ' + $(if ($archiveFiles -ge 0) { [string]$archiveFiles } else { 'unknown' }))
        # Guard against a zip that lost files (the PS 5.1 hidden-item trap).
        # Re-count the tree too: another agent may have added files meanwhile.
        $nowCount = @(Get-ChildItem -LiteralPath $ProjectRoot -Recurse -Force -File -ErrorAction SilentlyContinue).Count
        if ($ext -eq '.zip' -and $archiveFiles -ge 0 -and $archiveFiles -lt $files.Count -and $archiveFiles -lt $nowCount) {
            $failure = ('archive has ' + $archiveFiles + ' files but the tree has ' + $files.Count +
                        ' files (incomplete archive)')
            $ok = $false
        }
    }
    elseif ($ok) {
        $failure = ('compressor reported success but the archive is missing: ' + $archivePath)
        $ok = $false
    }

    if ($ok) {
        $chosen = $step
        break
    }

    if (Test-Path -LiteralPath $archivePath) {
        # HARD RULE: print the absolute path BEFORE deleting it.
        Write-Step ('removing incomplete archive: ' + $archivePath)
        Remove-Item -LiteralPath $archivePath -Force
    }
    Write-Step ('compressor failed: ' + $failure)
    if ($Compressor -ne 'auto') { exit 4 }
    $index = $chain.IndexOf($step)
    if ($index -lt ($chain.Count - 1)) {
        Write-Step ('falling back to: ' + $chain[$index + 1].Name)
    }
}

if (-not $chosen) {
    Write-Step 'no compressor succeeded; nothing was kept.'
    exit 4
}

$item = Get-Item -LiteralPath $archivePath
$hash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash
Write-Step ('compressor used: ' + $chosen.Name)
Write-Step ('archive: ' + $item.FullName)
Write-Step ('size: ' + [math]::Round($item.Length / 1MB, 2) + ' MB')
if ($archiveFiles -ge 0) { Write-Step ('files in archive: ' + $archiveFiles) }
Write-Step ('sha256: ' + $hash)

# -------------------------------------------------------------- 7. retention
if ($Keep -gt 0) {
    $archives = @(Get-ChildItem -LiteralPath $Destination -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'ees331_scope2_*.7z' -or $_.Name -like 'ees331_scope2_*.zip' } |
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
