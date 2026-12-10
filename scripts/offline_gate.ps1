# SPDX-License-Identifier: MIT
# =============================================================================
# scripts/offline_gate.ps1  --  one offline regression gate for the whole repo.
#
#   usage:  powershell -NoProfile -File scripts\offline_gate.ps1
#           powershell -NoProfile -File scripts\offline_gate.ps1 -SkipSlow
#             `-SkipSlow` 跳过 `tb_rv_deep_prog`（本机 ~8.5 min，是剩下 46 项的 2 倍多），
#             只给"改一行看一眼"的迭代用：它记成 **SKIP（不算 PASS）**，
#             发版前必须跑不带该开关的完整 47 项。
#             ★ v1.12.0（M.4）：完整跑法现在把 `tb_rv_deep_prog` **后台并行**执行
#             （其余 46 项同时跑），墙钟从 ~12 min 降到 **~9 min**（下限就是该台子
#             自己的 8.5 min）；判据/期望值/计数 47 一个没变。
#
# What it checks (nothing here needs the board):
#   * the python self-tests and the offline accept.py transports;
#   * one dry jtag_cmd invocation (prints the mailbox sequence, touches nothing);
#   * iverilog lint of board/rec_mmio.sv;
#   * compile + run of the seventeen testbenches;
#   * a syntax-only compile of the ARM firmware (ARM_GCC);
#   * the committed generated files (prog.hex, sw/ps/rv_prog.h,
#     sw/ps/rv_zip_prog.h, sw/ps/rv_deep_prog.h, sw/ps/rv_dispatch_prog.h,
#     sim/prog_zip.hex, sim/prog_deep.hex, sim/prog_dispatch.hex,
#     sim/zip_ref.hex) still match what their generators produce today --
#     "generated AND committed, but no drift".
#
# Every check prints one row:   <name>  rc=<n>  <last line>
# The last line is the real last non-empty line of that tool, so a failure keeps
# its diagnostic next to the row.
#
# This script NEVER opens a serial port and NEVER starts xsdb or Vivado: the
# board may be in use by another agent.  Testbench .vvp files are written to
# $env:TEMP, never into the repo.
#
# Exit code:
#   0 = nothing FAILed.  A SKIP (missing tool) is NOT a pass: it is reported as
#       SKIP and counted separately in the final summary.
#   1 = at least one check FAILed.
#
# Tool overrides (environment variables):
#   DSH_PYTHON (or PYTHON), IVERILOG, VVP, ARM_GCC
# The FIRST one that is set wins; unset -> the built-in path of this machine ->
# the command name on PATH.  A missing tool turns its checks into SKIP whose
# reason names the variable to set, instead of crashing or silently passing.
#
# Pure ASCII on purpose: Windows PowerShell 5.1 parses .ps1 files as ANSI, so a
# non-ASCII byte in here would break parsing on a non-UTF-8 code page.
# =============================================================================

param(
    # v1.4.3：跳过最慢的一套台子（`tb_rv_deep_prog`，本机 ≈8.5 min —— 全套 ≈12 min 的
    # 大头）。**只给迭代用**：它会被记成 SKIP（SKIP 不算 PASS），门禁的计数照实打印，
    # 所以发版前必须跑不带 `-SkipSlow` 的完整 47 项（见 docs\发版检查单.md）。
    [switch] $SkipSlow
)

$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $root

# --- default tool locations (LAST-RESORT fallback only, P3) ------------------
# Every tool is looked up in this order: environment variable(s) -> the absolute
# path below -> the command name on PATH.  The absolute paths are this development
# machine's installs and exist only so `powershell -File scripts\offline_gate.ps1`
# still works here without exporting anything; a machine without them gets a SKIP
# whose reason names the variable to set (never a crash, never a silent pass).
$defaultPython = 'C:\Users\14000\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe'
$defaultIverilog = 'D:\eda_tools\iverilog\bin\iverilog.exe'
$defaultVvp = 'D:\eda_tools\iverilog\bin\vvp.exe'
$defaultArmGcc = 'D:\tools\arm-none-eabi\bin\arm-none-eabi-gcc.exe'

$script:total = 0
$script:passCount = 0
$script:failNames = New-Object System.Collections.ArrayList
$script:skipNames = New-Object System.Collections.ArrayList
$script:tempFiles = New-Object System.Collections.ArrayList

function Resolve-Tool {
    param(
        [string[]] $EnvNames,
        [string] $DefaultPath,
        [string] $CommandName
    )
    # Environment first: the FIRST variable that is set wins, so DSH_PYTHON
    # overrides the older PYTHON alias, and either overrides the built-in path.
    foreach ($envName in $EnvNames) {
        $fromEnv = [Environment]::GetEnvironmentVariable($envName)
        if ($fromEnv) {
            if (Test-Path -LiteralPath $fromEnv -PathType Leaf) {
                return @{ Path = $fromEnv; Reason = '' }
            }
            return @{
                Path = $null
                Reason = ('environment ' + $envName + ' points at a missing file: ' +
                          $fromEnv + '; fix it or unset ' + $envName)
            }
        }
    }
    if ($DefaultPath -and (Test-Path -LiteralPath $DefaultPath -PathType Leaf)) {
        return @{ Path = $DefaultPath; Reason = '' }
    }
    $cmd = Get-Command $CommandName -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and ($cmd.Source -notlike '*WindowsApps*')) {
        return @{ Path = $cmd.Source; Reason = '' }
    }
    return @{
        Path = $null
        Reason = ('not found: set ' + ($EnvNames -join ' (or ') + ') to the ' +
                  $CommandName + ' executable, or put it on PATH (looked for ' +
                  $DefaultPath + ')')
    }
}

function Get-LastLine {
    param([object[]] $Output)
    $text = @($Output | ForEach-Object { ([string]$_).TrimEnd() } |
              Where-Object { $_.Length -gt 0 })
    if ($text.Count -eq 0) { return '(no output)' }
    $last = [string]$text[$text.Count - 1]
    if ($last.Length -gt 200) { $last = $last.Substring(0, 197) + '...' }
    return $last
}

function Add-Pass {
    param([string] $Name, [string] $Last)
    $script:total++
    $script:passCount++
    Write-Output ('{0,-30} rc=0  {1}' -f $Name, $Last)
}

function Add-Fail {
    param([string] $Name, [string] $Rc, [string] $Last)
    $script:total++
    [void]$script:failNames.Add($Name)
    Write-Output ('{0,-30} rc={1}  FAIL: {2}' -f $Name, $Rc, $Last)
}

function Add-Skip {
    param([string] $Name, [string] $Reason)
    $script:total++
    [void]$script:skipNames.Add($Name)
    Write-Output ('{0,-30} rc=SKIP  SKIP: {1}' -f $Name, $Reason)
}

function Invoke-Check {
    param(
        [string] $Name,
        [string] $Exe,
        [string] $SkipReason,
        [string[]] $Arguments,
        [string] $Expect = '',
        [string] $ExpectWhat = ''
    )
    if (-not $Exe) {
        Add-Skip -Name $Name -Reason $SkipReason
        return
    }
    $out = @(& $Exe @Arguments 2>&1)
    $rc = $LASTEXITCODE
    $last = Get-LastLine -Output $out
    if ($rc -ne 0) {
        Add-Fail -Name $Name -Rc ([string]$rc) -Last $last
        return
    }
    if ($Expect) {
        $joined = (($out | ForEach-Object { [string]$_ }) -join "`n")
        if ($joined -notmatch $Expect) {
            Add-Fail -Name $Name -Rc ([string]$rc) `
                -Last ('expected ' + $ExpectWhat + '; got: ' + $last)
            return
        }
    }
    Add-Pass -Name $Name -Last $last
}

function Invoke-Sim {
    param(
        [string] $Name,
        [string] $Iverilog,
        [string] $Vvp,
        [string] $IverilogSkip,
        [string] $VvpSkip,
        [string[]] $Sources,
        # v1.4.2: not every bench prints a `== RESULT: N pass / 0 fail ==` line.
        # `tb_bus` ends with `[BUS-SMOKE-SELFCHECK] status=PASS` followed by iverilog's
        # own `$finish called at ...` message, so the default RESULT probe finds
        # nothing.  -Expect/-ExpectWhat let such a bench declare its own success
        # marker (matched against the WHOLE output, like Invoke-Check does).
        [string] $Expect = '',
        [string] $ExpectWhat = ''
    )
    if (-not $Iverilog) {
        Add-Skip -Name $Name -Reason $IverilogSkip
        return
    }
    if (-not $Vvp) {
        Add-Skip -Name $Name -Reason $VvpSkip
        return
    }
    $safeName = $Name -replace '[^A-Za-z0-9_]', '_'
    $vvpPath = Join-Path $env:TEMP ('offline_gate_' + $safeName + '.vvp')
    [void]$script:tempFiles.Add($vvpPath)

    $compiled = @(& $Iverilog '-g2012' '-o' $vvpPath @Sources 2>&1)
    $compileRc = $LASTEXITCODE
    if ($compileRc -ne 0) {
        Add-Fail -Name $Name -Rc ([string]$compileRc) `
            -Last ('compile: ' + (Get-LastLine -Output $compiled))
        return
    }

    $ran = @(& $Vvp $vvpPath 2>&1)
    $runRc = $LASTEXITCODE
    $runLast = Get-LastLine -Output $ran
    if ($runRc -ne 0) {
        Add-Fail -Name $Name -Rc ([string]$runRc) -Last ('run: ' + $runLast)
        return
    }

    # --- v1.4.2: a bench may declare its own success marker -------------------
    if ($Expect) {
        $joined = ($ran | ForEach-Object { [string]$_ }) -join "`n"
        if ($joined -notmatch $Expect) {
            Add-Fail -Name $Name -Rc '0' `
                -Last ('expected ' + $ExpectWhat + '; last output: ' + $runLast)
            return
        }
        $hit = @($ran | ForEach-Object { [string]$_ } |
                 Where-Object { $_ -match $Expect } | Select-Object -Last 1)
        Add-Pass -Name $Name -Last ([string]$hit[0])
        return
    }

    $result = @($ran | ForEach-Object { [string]$_ } |
                Where-Object { $_ -match 'RESULT:' } | Select-Object -Last 1)
    if ($result.Count -eq 0) {
        Add-Fail -Name $Name -Rc '0' `
            -Last ('no RESULT line; last output: ' + $runLast)
        return
    }
    if ($result[0] -notmatch '0 fail') {
        Add-Fail -Name $Name -Rc '0' -Last ([string]$result[0])
        return
    }
    Add-Pass -Name $Name -Last ([string]$result[0])
}

# --- v1.12.0 (M.4): async variant, used for the ONE expensive bench -----------
# tb_rv_deep_prog 独占整套门禁的 ~8.5 min（其余 46 项合计 ~3.5 min）。把它从"串行"
# 改成"先编译、后台跑 vvp"，让它的 8.5 min 与其余 46 项重叠；判据/计数/期望值
# 一个都不变（结果仍然要 RESULT 行 + '0 fail'）。整套门禁因此从 ~12 min 降到
# ~9 min（下限就是这套台子自己的 8.5 min）。
function Start-SimAsync {
    param(
        [string] $Name,
        $Iverilog,
        $Vvp,
        [string[]] $Sources
    )
    if (-not $Iverilog) { Add-Skip -Name $Name -Reason 'iverilog: missing'; return $null }
    if (-not $Vvp) { Add-Skip -Name $Name -Reason 'vvp: missing'; return $null }
    $safeName = $Name -replace '[^A-Za-z0-9_]', '_'
    $vvpPath = Join-Path $env:TEMP ('offline_gate_' + $safeName + '.vvp')
    $outPath = Join-Path $env:TEMP ('offline_gate_' + $safeName + '.out.txt')
    $errPath = $outPath + '.err'
    [void]$script:tempFiles.Add($vvpPath)
    [void]$script:tempFiles.Add($outPath)
    [void]$script:tempFiles.Add($errPath)

    $compiled = @(& $Iverilog '-g2012' '-o' $vvpPath @Sources 2>&1)
    $compileRc = $LASTEXITCODE
    if ($compileRc -ne 0) {
        Add-Fail -Name $Name -Rc ([string]$compileRc) `
            -Last ('compile: ' + (Get-LastLine -Output $compiled))
        return $null
    }
    # ★ 不能用 `Start-Process`：Windows PowerShell 5.1 的 Start-Process 会把环境变量
    #   枚举进一个**大小写不敏感**的字典，而本机环境里同时存在 `NO_PROXY` 与 `no_proxy`
    #   （代理软件/DSH 注入），于是它自己抛
    #   `ArgumentException: Item has already been added. Key in dictionary: 'NO_PROXY'`。
    #   （v1.12.0 第一版实测踩到：async 句柄拿不到，门禁误报 timeout。）
    #   这里用 .NET Process 直接起 `cmd /c "vvp <file> > <log> 2>&1"`：不经过 cmdlet
    #   的环境字典，stdout/stderr 直接落在文件里，vrs/vvp 都不占管道缓冲。
    $cmdLine = '/c ""{0}" "{1}" > "{2}" 2>&1"' -f $Vvp, $vvpPath, $outPath
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $env:ComSpec
    $psi.Arguments = $cmdLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    # ★ 用 Write-Host 而不是 Write-Output：Write-Output 会进函数的**返回值流**，
    #   调用方 `$script:slowSim = Start-SimAsync ...` 就会拿到 @(消息, 句柄) 数组，
    #   后面 `$Handle.Proc` 变 null（v1.12.0 第一版实测踩到：门禁 3:53 就报 timeout）。
    Write-Host ('  [async] ' + $Name + ' 已在后台启动（与其余项并行）')
    return [pscustomobject]@{ Name = $Name; Proc = $proc; Out = $outPath; Err = $errPath }
}

function Complete-SimAsync {
    param($Handle)
    if (-not $Handle -or -not $Handle.Proc) {
        Add-Fail -Name 'tb_rv_deep_prog' -Rc '0' -Last 'async handle missing (gate bug, not a bench failure)'
        return
    }
    # 上限 15 min：比该台子本机 8.5 min 留足余量；真超时按 FAIL（不是 SKIP）。
    $finished = $Handle.Proc.WaitForExit(900000)
    if (-not $finished) {
        try { $Handle.Proc.Kill() } catch { }
        Add-Fail -Name $Handle.Name -Rc 'timeout' -Last 'did not finish within 15 min'
        return
    }
    $rc = $Handle.Proc.ExitCode
    $ran = @(Get-Content -LiteralPath $Handle.Out -ErrorAction SilentlyContinue)
    $last = Get-LastLine -Output $ran
    if ($rc -ne 0) {
        Add-Fail -Name $Handle.Name -Rc ([string]$rc) -Last ('run: ' + $last)
        return
    }
    $result = @($ran | ForEach-Object { [string]$_ } |
                Where-Object { $_ -match 'RESULT:' } | Select-Object -Last 1)
    if ($result.Count -eq 0) {
        Add-Fail -Name $Handle.Name -Rc '0' `
            -Last ('no RESULT line; last output: ' + $last)
        return
    }
    if ($result[0] -notmatch '0 fail') {
        Add-Fail -Name $Handle.Name -Rc '0' -Last ([string]$result[0])
        return
    }
    Add-Pass -Name $Handle.Name -Last ([string]$result[0])
}

# --- resolve the toolchain once ----------------------------------------------
$python = Resolve-Tool -EnvNames @('DSH_PYTHON', 'PYTHON') -DefaultPath $defaultPython -CommandName 'python.exe'
$iverilog = Resolve-Tool -EnvNames @('IVERILOG') -DefaultPath $defaultIverilog -CommandName 'iverilog.exe'
$vvp = Resolve-Tool -EnvNames @('VVP') -DefaultPath $defaultVvp -CommandName 'vvp.exe'
$armGcc = Resolve-Tool -EnvNames @('ARM_GCC') -DefaultPath $defaultArmGcc -CommandName 'arm-none-eabi-gcc.exe'

$pythonSkip = 'python: ' + $python.Reason
$iverilogSkip = 'iverilog: ' + $iverilog.Reason
$vvpSkip = 'vvp: ' + $vvp.Reason
$armSkip = 'arm-none-eabi-gcc: ' + $armGcc.Reason

Write-Output ('== offline_gate: repo ' + $root + ' ==')
Write-Output ('   python : ' + $(if ($python.Path) { $python.Path } else { 'MISSING' }))
Write-Output ('   iverilog: ' + $(if ($iverilog.Path) { $iverilog.Path } else { 'MISSING' }))
Write-Output ('   vvp    : ' + $(if ($vvp.Path) { $vvp.Path } else { 'MISSING' }))
Write-Output ('   arm gcc: ' + $(if ($armGcc.Path) { $armGcc.Path } else { 'MISSING' }))
Write-Output ''

# --- v1.12.0 (M.4): 最早启动最慢的台子，与其余 46 项并行 ---------------------
# `tb_rv_deep_prog` 真 CPU 跑 5 个向量（含整环 131072），本机 ≈8.5 min，是整套门禁的
# 大头；其余 46 项合计 ≈3.5 min。这里在跑任何其它项之前就编译+后台启动它，
# 结果在 check_doc_counts 之前统一 join（见文末 Complete-SimAsync）——
# **判据、期望值、计数 47 都不变**，只是墙钟从 ~12 min 降到 ~9 min。
# `-SkipSlow` 仍然把它记成 SKIP（迭代用），SKIP 不算 PASS。
$deepProgSources = @('-I', 'rtl', 'sim\tb_rv_deep_prog.sv',
    'board\board_top.sv', 'board\rv_bridge.sv', 'board\rv_deep.sv',
    'board\rec_mmio.sv', 'board\axil_slave.sv', 'board\soc_bus.sv',
    'board\sync_mem.sv', 'board\sync_mem_dp.sv', 'board\dram_shared.sv',
    'board\reset_sync.sv', 'board\ps_ctrl.sv', 'board\uart_tx.sv',
    'board\uart_rx.sv', 'board\trigger_unit.sv', 'board\awg_dds.sv',
    'board\dac0832.sv', 'board\xadc_sampler.sv', 'board\boot_loader.sv')
$deepProgSources += @(Get-ChildItem (Join-Path $root 'rtl') -Filter '*.sv' |
                      ForEach-Object { $_.FullName })
$script:slowSim = $null
if (-not $SkipSlow) {
    $script:slowSim = Start-SimAsync -Name 'tb_rv_deep_prog' `
        -Iverilog $iverilog.Path -Vvp $vvp.Path -Sources $deepProgSources
}

# --- python tools -------------------------------------------------------------
Invoke-Check -Name 'protocol.py' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\protocol.py')
Invoke-Check -Name 'scope_serial --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\scope_serial.py', '--selftest')
Invoke-Check -Name 'board_flash --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\board_flash.py', '--selftest')
Invoke-Check -Name 'jtag_cmd --dry' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\jtag_cmd.py', '--cmd', 'STAT', '--mb-line', '0x2718',
                 '--mb-len', '0x2714', '--mb-req', '0x2710', '--dry')
# jtag_shell.py is the interactive form of the same mailbox protocol: it keeps ONE
# xsdb process alive (xsdb is a Tcl shell, it reads stdin) instead of paying a
# 5-second reconnect per command, and it keeps the COM port open while the write
# happens so the reply is actually captured.  Verified on the board 2026-11-30:
# STAT / "NS 256" / AWG / MEAS / "PRE 4" all answered while the A9 kept running,
# on the UNMODIFIED firmware -- no cache surgery, no halt, no reflash.
# Offline we pin the Tcl it would write: little-endian word packing, the payload
# LENGTH, and req written LAST (the firmware clears req the instant it sees it, so
# body and length must already be in memory -- the reverse order is a real race).
Invoke-Check -Name 'jtag_shell --dry-run' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\jtag_shell.py', '--cmd', 'STAT', '--mb-line', '0x6820',
                 '--mb-len', '0x681c', '--mb-req', '0x6818', '--dry-run') `
    -Expect '(?s)0x00006820 0x54415453.*0x0000681C 0x00000004.*0x00006818 0x00000001' `
    -ExpectWhat 'payload, then len=4, then req=1 (that order)'
# live_capture.py drives the mailbox and writes a .bin/.txt pair that accept.py
# can eat as --transport raw.  The marker it writes is HOST-generated ("[STAT]"
# before each reply) -- the firmware only prints that in boot_script_run(), not
# on the mailbox path -- and `src=mailbox` is what tells accept.py that criterion
# #7 (console throughput) is not measurable on this capture.
Invoke-Check -Name 'live_capture --dry-run' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\live_capture.py', '--cmds', 'STAT', '--mb-line', '0x6820',
                 '--mb-len', '0x681c', '--mb-req', '0x6818', '--dry-run') `
    -Expect '(?s)# SCAP bytes=0 secs=0\.000 tbin=0\.000 com=COM13 src=mailbox cmds=STAT' `
    -ExpectWhat 'a parseable SCAP first line tagged src=mailbox'
Invoke-Check -Name 'accept --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--selftest')
Invoke-Check -Name 'accept --transport fake' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--transport', 'fake')
Invoke-Check -Name 'reset_state --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\reset_state.py', '--selftest')
Invoke-Check -Name 'chk_timing --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\chk_timing.py', '--selftest')
# --- v1.3.2: the two A-side judges must be self-tested ------------------------
# `verify_deep_trig.py` decides "is this record really edge-triggered" from the
# pre/post seam alone, and `verify_bode.py`'s C6 decides "do the two BODE paths
# agree".  Both are the ONLY evidence for A1/A2, and both would silently pass a
# wrong record if their own logic drifted -- so their `--selftest` (which feeds
# them hand-built waveforms/tables with known answers) is a gate item.
Invoke-Check -Name 'verify_deep_trig --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\verify_deep_trig.py', '--selftest') `
    -Expect '== selftest: PASS ==' -ExpectWhat 'T3/T4/T5 + the force negative control all behave'
# --- v1.4.1: the RVZ frame judge must be self-tested too -----------------------
# `verify_rvz.py` is the *independent* decoder for a `FMT 3` frame (board_regress
# G.6).  Its own self-test builds a real RVZ frame, flips one bit (must be caught
# by CRC16) and feeds a raw frame (must be rejected by the flags rules) -- if that
# logic drifted the gate would happily green a wrong stream.
Invoke-Check -Name 'verify_rvz --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\verify_rvz.py', '--selftest') `
    -Expect '== SELFTEST: PASS' -ExpectWhat 'a real RVZ frame / a flipped bit / a raw frame'

# --- 2026-12-07: the .ps1 files themselves (encoding + parse) ------------------
# Two encoding accidents in ONE day (2026-12-07), both invisible until runtime:
#   * board_regress.ps1 lost its UTF-8 BOM during an edit => `powershell -File`
#     reported "Try statement is missing its Catch or Finally block" on a file
#     that HAS a catch (PS 5.1 read the file as ANSI);
#   * build_fw.ps1 never had a BOM and contains Chinese => an ANSI-read byte pair
#     ate a newline, the next line merged into a comment, `$BitTag` defaulted to
#     empty, the build "succeeded" and the firmware printed `bit=` (blank).
# check_ps1.py requires BOM-when-Chinese AND a real PowerShell PSParser pass for
# every .ps1 under the repo root / scripts\ / tools\.  Note it also parses THIS
# file: if an editor eats offline_gate.ps1's own BOM, this item goes red on the
# next gate run instead of at `powershell -File` time.
Invoke-Check -Name 'check_ps1' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\check_ps1.py') `
    -Expect '== check_ps1: PASS' -ExpectWhat 'BOM + PowerShell parse for every .ps1'

# --- v1.4.2 (K.1): the ETS period estimator itself ------------------------------
# `analyze_ets_period.py` re-implements the firmware's `period_bins` / `rms` / `zero`
# arithmetic from the captured `FMT 5` frames.  It is what finally settled the
# "512 vs 341" question (answer: the inputs differ, the estimator has ONE answer --
# see docs/分析_period_bins_双稳.md).  Its self-test pins the three formulas against
# hand-computed expectations, so a silent drift in either side shows up here.
Invoke-Check -Name 'analyze_ets_period --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\analyze_ets_period.py', '--selftest') `
    -Expect '自测全绿' -ExpectWhat 'period_bins / rms / zero match the firmware formulas (9 cases)'

Invoke-Check -Name 'verify_bode --selftest' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\verify_bode.py', '--selftest') `
    -Expect '6/6 ok' -ExpectWhat 'C6 cross-mode: PASS/FAIL/SKIP/unpaired fixtures'
Invoke-Check -Name 'test_raw_replay' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\test_raw_replay.py')
# Documented baseline for this fixture is "8 PASS / <skip> / 0 FAIL"
# (111 SKIP as of 2026-11-29 17:00, and it will drift again).
# Do NOT hardcode the SKIP count: every new SKIP-only criterion (for example the
# v1-native group) legitimately changes it while the gate's meaning stays the
# same.  The invariant is 8 PASS and zero FAIL (accept.py exits 1 on any FAIL,
# so rc=0 plus "8 PASS" is exactly that).
Invoke-Check -Name 'accept raw replay' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--transport', 'raw', '--replay-file',
                 'diag\fixtures\real_20261129_150312.txt') `
    -Expect '8 PASS / \d+ SKIP' `
    -ExpectWhat '8 PASS / N SKIP (real-board fixture; rc=0 means 0 FAIL)'

# --- instance port completeness (check_ports.py) ------------------------------
# Why this check exists: two real BOARD bugs came from ONE unconnected input on a
# module instantiation, and neither was caught before the board found it --
#   * 2026-11-19  xadc_sampler  .en   -> tick never fired, zero samples
#   * 2026-11-29  xadc_sampler  .blk  -> PROD 2 block gate silently tied to 0
# Vivado prints "port is unconnected" as a mere WARNING and still writes a
# bitstream. check_ports.py is a static check for exactly that. Here we only
# demand zero ERROR for the modules this project actually synthesises; the
# diagnostic tops and the recovered soft-core under rtl\ have pre-existing
# unconnected ports and are deliberately out of scope.
# `rv_deep.sv` (J1, 2026-12-02): the soft-core read port (idx16..20) in front of
# deep_mem -- same role for J1 that rv_zip.sv plays for W7, so it gets the same
# port-completeness treatment (a name in this list that no file carries is
# harmless: the pattern simply never matches).
$synthNames = @('board_top_ps_rec.sv', 'xadc_sampler.sv', 'rec_mmio.sv',
                'deep_mem.sv', 'rv_deep.sv', 'awg_dds.sv', 'dac0832.sv',
                'trigger_unit.sv', 'axil_slave.sv', 'board_top.sv', 'meas_unit.sv')
if (-not $python.Path) {
    Add-Skip -Name 'check_ports' -Reason $pythonSkip
} else {
    $cpSrc = @(Get-ChildItem (Join-Path $root 'board\*.sv') |
               Where-Object { $_.Name -notlike 'tb_*' } |
               ForEach-Object { $_.FullName })
    $cpOut = @(& $python.Path (Join-Path $root 'sim\check_ports.py') @cpSrc 2>&1)
    $cpPat = '^\[ERROR\].*[\\/](' + (($synthNames | ForEach-Object { [regex]::Escape($_) }) -join '|') + '):'
    $cpBad = @($cpOut | Where-Object { [string]$_ -match $cpPat })
    if ($cpBad.Count -eq 0) {
        Add-Pass -Name 'check_ports' -Last '0 ERROR in the synthesised modules'
    } else {
        Add-Fail -Name 'check_ports' -Rc '1' `
            -Last ([string]$cpBad[0] + ' (+' + [string]($cpBad.Count - 1) + ' more)')
    }
}

# The 2026-11-29 evening captures are the first ones with a real analog signal
# on AD11 (core_e3 = XADC wizard + AWG).  They pin the v2 capability:
#   real_20261129_222209 -> 16 PASS / 103 SKIP / 0 FAIL
#     (DAC calibration, AWG 29106 = 256 periods/frame, four-frame history,
#      AWG linearity, BODE 12 points, PROD 2 block-gate shadow 1 -> 0)
#   real_20261129_221837 ->  3 PASS / 116 SKIP / 0 FAIL
#     (PROD 2 frames with the trigger on: #21 sees real data, not a flat line)
# Same rule as above: assert the PASS count, never the SKIP count.
Invoke-Check -Name 'accept raw replay (v2 wave)' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--transport', 'raw', '--replay-file',
                 'diag\fixtures\real_20261129_222209.txt') `
    -Expect '16 PASS / \d+ SKIP' `
    -ExpectWhat '16 PASS / N SKIP (core_e3 capture with a real waveform on AD11)'
Invoke-Check -Name 'accept raw replay (PROD 2)' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--transport', 'raw', '--replay-file',
                 'diag\fixtures\real_20261129_221837.txt') `
    -Expect '3 PASS / \d+ SKIP' `
    -ExpectWhat '3 PASS / N SKIP (core_e3 PROD 2 block frames)'

# The 22:28:51 capture is the only one where the whole alarm cycle is on record:
# lvl=2048 alarms (every sample is under the window), `LVL 1770` re-arms and
# clears it (alm=0), lvl=1600 alarms again (every sample is over the window).
# That lights #17 "the alarm can be cleared" together with PROD 1 frames, duty,
# out-of-window alarm, the sticky pst count, the trigger chain and RATE
# decimation -- 15 PASS / 104 SKIP / 0 FAIL.
# Why this check matters: #17 used to demand "every STAT row after the LAST
# alm=1 is alm=0", so a capture that alarms again after the clear was SKIPped.
# The gate now pins the honest shape: alm=1 -> a `LVL` re-load -> alm=0.
Invoke-Check -Name 'accept raw replay (alarm)' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--transport', 'raw', '--replay-file',
                 'diag\fixtures\real_20261129_222851.txt') `
    -Expect '15 PASS / \d+ SKIP' `
    -ExpectWhat '15 PASS / N SKIP (core_e3 capture, alarm cleared by LVL re-load)'

# core_e4 (soft-core bridge) capture: the four Tier 2 checks that were
# impossible before -- soft-core magic, a growing plseq, RVLOAD reloading the
# IROM, and FEATX's ten features matching the ARM side.  12 PASS.
Invoke-Check -Name 'accept raw replay (rv)' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--transport', 'raw', '--replay-file',
                 'diag\fixtures\real_20261129_235014.txt') `
    -Expect '12 PASS / \d+ SKIP' `
    -ExpectWhat '12 PASS / N SKIP (core_e4 soft-core bridge)'

# v0.2.0 stale-frame regression: this capture was taken with NO extra MEAS before
# the PRE 4 groups, so it only scores 11 PASS if frame_grab really flushes the
# stale samples itself (the same script scored 10 PASS with one bogus flat frame
# before the fix).  It is the hardware proof of `fifo_flush_stale()`.
Invoke-Check -Name 'accept raw replay (fresh)' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--transport', 'raw', '--replay-file',
                 'diag\fixtures\real_20261130_003117.txt') `
    -Expect '11 PASS / \d+ SKIP' `
    -ExpectWhat '11 PASS / N SKIP (no MEAS workaround: proves the stale flush)'

# The only fixture taken over the MAILBOX (interactive JTAG channel) instead of a
# boot script, and the first one where nothing is faked: the session drove CH,
# the three AWG settings, BODE 12, both PROD modes and the STOP-then-CAP path in
# one go, on core_e5 with the v0.3.2 firmware.  It pins three fixes at once --
# frame commands healing themselves after STOP (#L1), BODE's AWG probe accepting a
# real bitstream, and the section attribution that used to let the trailing
# `PROD 1` stream leak into the last `PRE 4` group (which made #13 report
# 1017/13514 Hz instead of 1017/2035).  #7 and #9 SKIP by design here: the host
# inserts ~300 ms of silence between commands, so wall-clock throughput and the
# firmware's 1 s duty window are not measurable over this transport.
Invoke-Check -Name 'accept raw replay (live mailbox)' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('diag\accept.py', '--transport', 'raw', '--replay-file',
                 'diag\fixtures\live_20261130_104518.txt') `
    -Expect '18 PASS / \d+ SKIP' `
    -ExpectWhat '18 PASS / N SKIP (interactive session, zero FAIL)'

# GUI smoke: builds the real Qt window offscreen and drives it with fixture data.
# It was always run by hand before; the v0.2.0 GUI rework (stat fields parsed by
# name, real waveforms, adaptive Y range) is exactly the kind of change that
# needs a gate, so it is check 23 now.  It needs Qt + pyqtgraph, so it SKIPs
# rather than fails when they are missing (CI on Linux installs neither).
$guiSmoke = Join-Path $root 'tools\gui_smoke.py'
if (-not $python.Path) {
    Add-Skip -Name 'gui_smoke' -Reason $pythonSkip
} else {
    $gsOut = @(& $python.Path $guiSmoke 2>&1)
    $gsRc = $LASTEXITCODE
    $gsLast = Get-LastLine -Output $gsOut
    if ($gsRc -eq 0) {
        Add-Pass -Name 'gui_smoke' -Last $gsLast
    } elseif ((($gsOut | ForEach-Object { [string]$_ }) -join "`n") -match 'No module named|ImportError|PyQt5|pyqtgraph') {
        Add-Skip -Name 'gui_smoke' -Reason ('Qt/pyqtgraph missing: ' + $gsLast)
    } else {
        Add-Fail -Name 'gui_smoke' -Rc ([string]$gsRc) -Last $gsLast
    }
}

# --- iverilog lint -----------------------------------------------------------
$lintVvp = Join-Path $env:TEMP 'offline_gate_lint_rec_mmio.vvp'
[void]$script:tempFiles.Add($lintVvp)
Invoke-Check -Name 'iverilog rec_mmio' -Exe $iverilog.Path -SkipReason $iverilogSkip `
    -Arguments @('-g2012', '-o', $lintVvp, 'board\rec_mmio.sv')

# --- testbenches (compile + run; .vvp lives in $env:TEMP) --------------------
Invoke-Sim -Name 'tb_axil_slave_ps' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_axil_slave_ps.sv', 'board\axil_slave.sv')

Invoke-Sim -Name 'tb_acq_engine' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_acq_engine.sv', 'board\rec_mmio.sv', 'board\xadc_sampler.sv')

Invoke-Sim -Name 'tb_trig_gate' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_trig_gate.sv', 'board\rec_mmio.sv', 'board\xadc_sampler.sv',
               'board\trigger_unit.sv')

Invoke-Sim -Name 'tb_rec_mmio_cap' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_rec_mmio_cap.sv', 'sim\acq_stub.sv', 'board\rec_mmio.sv',
               'board\axil_slave.sv')
# The XADC DRP write channel (v3.0, three channels) sits in the SAME FSM as the
# 312-cycle result read.  The design claim is "reads win, writes only in S_IDLE",
# and if that claim is ever false the sampler silently loses conversion slots --
# fshw would drift and NOTHING on the board would explain it.  tb_awg only covers
# the read FSM, so this bench is the one that proves the two coexist.
Invoke-Sim -Name 'tb_xadc_cfg' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_xadc_cfg.sv', 'board\rec_mmio.sv', 'board\xadc_sampler.sv')

# W3 (2026-12-01): "cycles per sample" is a runtime register now (idx64
# SAMPLE_PERIOD -> xadc_sampler.period): 312 = three channels (115.7 kSa/s),
# 104 = one channel (347.2 kSa/s), same bitstream.  The two failure modes are
# SILENT, which is why this is a gate item and not a bench note:
#   * a period that shrinks mid-count leaves the 16-bit phase past the new end
#     => with a `==` compare the tick generator stalls for 65536 cycles (looks
#     exactly like a deadlock on the board, no error anywhere);
#   * a period of 0 (unclamped) stalls for a full wrap the same way.
# The bench pins 312 -> 312, 104 -> 104, a mid-run 312 -> 104 (no overflow, no
# FIFO level jump, ADC_CNT still +1 per conversion) and the 0 / 0xFFFF clamps.
Invoke-Sim -Name 'tb_period' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_period.sv', 'board\xadc_sampler.sv')

# --- W4: deep storage (2026-12-01) -------------------------------------------
# 131072 x 16 single-write/single-read ring (2 Mb = 64 RAMB36) with a REAL
# pre-trigger window: the record is [trig_ptr-pre, trig_ptr+post), read back
# through "write an offset, read one 16-bit word" MMIO.  Every failure mode here
# is silent on the bench: an off-by-one in the post counter shifts the whole
# frame, a freeze that does not really stop the ring overwrites the history the
# host just asked for, and an unclamped pre+post walks the read address out of
# the record.  The bench pins all of them (free run / arm+trig+freeze / no
# overwrite after done / pre+post > 131072 clamp / ring wrap across address 0 /
# abort then re-arm / reset state) plus the registered-read contract.
Invoke-Sim -Name 'tb_deep_mem' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_deep_mem.sv', 'board\deep_mem.sv')

# --- A1 (v1.3.2): the missing half of "real trigger" --------------------------
# `trig_en` used to gate BOTH the edge detector and the FIFO write enable, and
# deep_mem taps fifo_wr -- so with `TRG 1` no sample entered the ring before the
# edge and the "pre-trigger history" was simply the previous run's leftovers
# (frame length and CRC still perfect). idx65.bit3 (TRIGOPEN) opens only the
# write gate; the edge detector still obeys trig_en.  This bench pins the three
# things that would each be silent on the board: (a) trig_open=0 behaves bit for
# bit like before, (b) trig_open=1 lets samples through with fired=0, (c) an arm
# followed by one real threshold crossing freezes with the crossing exactly on
# the pre/post seam -- plus an ABLATION (trig_open tied 0 => never freezes) so
# the bit cannot be decoration, and idx81 RTL_CAPS == 0x0000_0D01 write-ignored.
Invoke-Sim -Name 'tb_deep_trigopen' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_deep_trigopen.sv', 'board\rec_mmio.sv',
               'board\xadc_sampler.sv', 'board\trigger_unit.sv',
               'board\deep_mem.sv')

# --- B1 (core_v13): the PS->softcore mailbox (idx79 RV_TASK / idx80 RV_ACK) ----
# Today the ONLY way the PS can talk to the soft core is the IROM window, and it
# is bolted to HOLD -- so every "switch function" is stop-the-core + rewrite +
# restart from 0x0.  RV_TASK gives the core a task word it can READ while
# running; RV_ACK lets it answer.  Two failure modes are invisible on the board:
#   * the CPU reads the PS-priority mux (idx>=16) and gets whatever the PS was
#     touching that cycle -- the core would accept the WRONG task and every reply
#     would still look well formed (this is the `rvz=badcmp` class), so the bench
#     deliberately drives a PS write on every cycle while the CPU samples;
#   * the CPU-write whitelist is widened by accident, which would hand a core
#     with wild pointers the right to change DAC/sample-rate config (docs/规格_W7
#     软核压缩.md:35) -- the bench pins "CPU may write idx80 and nothing else".
Invoke-Sim -Name 'tb_rv_task' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_rv_task.sv', 'board\rec_mmio.sv', 'board\rv_bridge.sv',
               'board\rv_zip.sv', 'board\rv_deep.sv')

# --- W5A: ETS phase offset (2026-12-01) ---------------------------------------
# awg_dds gets a 32-bit output phase offset (idx71 ETS_PHASE).  The phase
# accumulator keeps free-running; only the TABLE-lookup phase becomes
# ph + phase_off.  That one line is the whole W5A idea ("phase offset == time
# shift"), and every way it can go wrong is SILENT:
#   * the offset leaking into the accumulator => the frequency drifts and the
#     256-step ETS grid stops being evenly spaced (the reconstruction just looks
#     smeared, nothing reports an error);
#   * the offset truncated to 8 bits => only whole 1/256-period steps survive,
#     which is exactly the sub-step resolution ETS is bought for;
#   * an offset that walks the table index out of range => on the FPGA that
#     reads whatever BRAM is next door (wrong values, no error at all).
# The bench pins: phase_off=0 against a HARDCODED 256-point sine table (bit
# exact, three configs incl. a non-grid tuning and amp/offset != 1), 2^32/4 ==
# a 64-sample delay (and it MEASURES that by scanning all 256 candidate shifts,
# so the number in the report is not assumed), 8 equally spaced offsets == 8
# samples of one period at two different ph, ph increment == inc over 600 ticks
# x 3 offsets plus a 256-tick zero-crossing period, and phase_off=0xFFFFFFFF
# (-1 LSB, the borrow wraps) with no X/Z and no out-of-range read.
Invoke-Sim -Name 'tb_ets_phase' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_ets_phase.sv', 'board\awg_dds.sv')

# --- W7: soft-core offload (2026-12-01) ---------------------------------------
# rv_zip is the pair of windows the RISC-V core reads a whole frame through
# (tap, 2048x16 double buffered) and writes its compressed stream into (result
# area, 1024x32).  Both are BRAM with a REGISTERED read, so the only things that
# can break them silently are the "write the address, read one cycle later"
# contract and "one store = one push" -- neither shows up on the bench (the frame
# would just come back shifted or duplicated), so both are pinned here.
Invoke-Sim -Name 'tb_rv_zip' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_rv_zip.sv', 'board\rv_zip.sv')

# --- J1: the deep-storage READ-ONLY window (2026-12-02) ----------------------
# rv_deep is the idx16..20 window the RISC-V core reads the 131072x16 deep
# memory through (rv_zip's counterpart on the deep side): idx16 = "issue one
# rd_en, read the address shadow back", idx17 = deep_mem.rd_data one cycle
# later, idx18/19 = {res_err, done, valid} with done set/clear, idx20 = a
# constant.  Every failure here is SILENT: a stale shadow returns the PREVIOUS
# address's data, AND the two masters (PS write, CPU read) share one deep_mem
# port, so a lost priority decision hands the CPU the PS bucket -- a frame that
# looks shifted, with nothing reporting an error.  The bench pins all of it
# against a behavioural 1R1W model (12 checks: shadow/timing/valid/done stick,
# res_err, the CPU-wins arbiter ruling, idx20 constant, no cross-talk into
# rv_bridge/rv_zip indices, mid-run reset).  It needs ONLY these two files.
Invoke-Sim -Name 'tb_rv_deep' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_rv_deep.sv', 'board\rv_deep.sv')

# --- J1: the deep-envelope PROGRAM on a real CPU -------------------------------
# `tb_rv_deep` only drives the register window with bus transactions; it never
# executes sim/prog_deep.hex.  This bench runs the real myCPU against the real
# rv_deep + a behavioural deep_mem and compares all 1024 buckets byte for byte
# against sim/deep_env_ref.hex over 5 vectors (n up to the full 131072 ring),
# plus the "PS steals idx17 on the very cycle the CPU samples it" case.
#
# ★ v1.12.0 (M.4)：这套台子已经在文件开头 `Start-SimAsync` 里后台跑起来了，
#   这里只处理 `-SkipSlow`（记 SKIP）与说明；结果在 check_doc_counts 之前 join。
if ($SkipSlow) {
    # v1.4.3：只给"改一行看一眼"的迭代用。SKIP **不算 PASS**，门禁照实打印，
    # 所以发版前必须跑不带 -SkipSlow 的完整 47 项（见 docs\发版检查单.md）。
    Add-Skip -Name 'tb_rv_deep_prog' -Reason ('-SkipSlow (iteration only; ' +
        'run the full gate before release -- this TB is ~8.5 min of the ~9 min)')
} else {
    Write-Output '  [async] tb_rv_deep_prog 的 RESULT 在 check_doc_counts 之前统一结算'
}

# --- J2: the PL sweep engine (idx72..78) ---------------------------------------
# Arm once, walk N geometric points, fill a 256x16 table; the firmware only packs
# the reply.  Covers the register face (reset values, no clamping, idx79 free),
# bit-exact `tuning`, the table vs a Python fixed-point reference, abort, cfg_err,
# the frame_grab collision (pop_err) and the sample watchdog (stall_err).
Invoke-Sim -Name 'tb_bode_eng' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources @('sim\tb_bode_eng.sv', 'board\bode_eng.sv', 'board\rec_mmio.sv')

# The compressor program itself.  The RV32 image sim\prog_zip.hex is executed by
# the real myCPU against a behavioural model of idx26..33, and the 198-word
# stream it produces must equal the Python reference encoder byte for byte
# (tri100 vector, 792 bytes).  The product criterion "CAP -> STAT rvz=ok" rests
# on exactly this equality, so it is a gate item and not a bench note.
# ★ `-I rtl` is required: board_top.sv does `include "para.sv"`.
$zipProgSources = @('-I', 'rtl', 'sim\tb_rv_zip_prog.sv',
    'board\board_top.sv', 'board\rv_bridge.sv', 'board\rec_mmio.sv',
    'board\axil_slave.sv', 'board\soc_bus.sv', 'board\sync_mem.sv',
    'board\sync_mem_dp.sv', 'board\dram_shared.sv', 'board\reset_sync.sv',
    'board\ps_ctrl.sv', 'board\uart_tx.sv', 'board\uart_rx.sv',
    'board\trigger_unit.sv', 'board\awg_dds.sv', 'board\dac0832.sv',
    'board\xadc_sampler.sv', 'board\boot_loader.sv')
$zipProgSources += @(Get-ChildItem (Join-Path $root 'rtl') -Filter '*.sv' |
                     ForEach-Object { $_.FullName })
Invoke-Sim -Name 'tb_rv_zip_prog' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources $zipProgSources

# --- B1 (v1.4.0): the resident dispatcher --------------------------------------
# One `RVLOAD`, then every function switch is one word written to `idx79`.  The
# bench runs the real myCPU against the real board_top and pins the three things
# a board can never show by itself:
#   * the IROM window is written exactly once (1281 words) and HOLD rises exactly
#     once -- i.e. no later switch stops the core;
#   * `idx56 PLSEQ` only ever grows across three switches + a re-request (a CPU
#     restart would rewind it);
#   * the same task with a NEW epoch must run again (done events +1), while the
#     same task with the SAME epoch must not (that is the stale-bucket bug).
# It also proves `n` is a runtime input (k=1 => 1024 buckets == single-sample ref)
# and that the PS-steal case cannot corrupt idx79.
$dispatchSources = @('-I', 'rtl', 'sim\tb_rv_dispatch_prog.sv',
    'board\board_top.sv', 'board\rv_bridge.sv', 'board\rv_deep.sv',
    'board\rv_zip.sv', 'board\rec_mmio.sv', 'board\axil_slave.sv',
    'board\soc_bus.sv', 'board\sync_mem.sv', 'board\sync_mem_dp.sv',
    'board\dram_shared.sv', 'board\reset_sync.sv', 'board\ps_ctrl.sv',
    'board\uart_tx.sv', 'board\uart_rx.sv', 'board\trigger_unit.sv',
    'board\awg_dds.sv', 'board\dac0832.sv', 'board\xadc_sampler.sv',
    'board\boot_loader.sv')
$dispatchSources += @(Get-ChildItem (Join-Path $root 'rtl') -Filter '*.sv' |
                      ForEach-Object { $_.FullName })
Invoke-Sim -Name 'tb_rv_dispatch_prog' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources $dispatchSources

# --- v1.4.2 (K.2): the bus smoke test, now that it is actually green -----------
# `tb_bus` sat red for weeks OUTSIDE the gate (4 failures).  Root cause: the bench
# never got the `cpu_hold` / `irom_win_{we,addr,wdata,rd}` ports that commit
# 2c306f1 added to board_top, so `cpu_rst_eff` became x and the CPU never retired
# a single instruction (pc=0, mcycle=300088).  Fixed in v1.4.2 (judgments
# untouched), and it is cheap (8,200 cycles) *and* the only end-to-end
# "CPU -> bus -> LED / DRAM / IROM window / UART" check we have.  A fixed bench
# that nobody runs rots again -- that is exactly how it got here, so it enters the
# gate (see docs\门禁清单.md).
$busSources = @($dispatchSources)
$busSources[2] = 'sim\tb_bus.sv'
Invoke-Sim -Name 'tb_bus' -Iverilog $iverilog.Path -Vvp $vvp.Path `
    -IverilogSkip $iverilogSkip -VvpSkip $vvpSkip `
    -Sources $busSources `
    -Expect '\[BUS-SMOKE-SELFCHECK\] status=PASS' `
    -ExpectWhat 'the 4 bus smoke judgments (LED / DRAM / IROM window / UART)'

# --- the trap that has now cost two bitstreams -------------------------------
# `input logic` inside a file that declares `default_nettype none` is legal for
# iverilog and 35 x [Synth 8-6735] for Vivado, so it passes this very gate and
# then kills synthesis eight minutes into a thirty-five minute build (rv_zip and
# deep_mem both did it on 2026-12-01).  Two seconds of grep now beats that.
Invoke-Check -Name 'check_nettype' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\check_nettype.py') `
    -Expect 'check_nettype: PASS' `
    -ExpectWhat 'no `input logic` under default_nettype none'

# --- ARM firmware syntax -----------------------------------------------------
Invoke-Check -Name 'arm fw syntax' -Exe $armGcc.Path -SkipReason $armSkip `
    -Arguments @('-fsyntax-only', '-std=c99', '-Wall', '-Wextra', '-Wshadow',
                 '-mcpu=cortex-a9', '-mfloat-abi=soft',
                 '-Isw\ps', '-Isw\ps\port', 'sw\ps\scope_v1.c')

# --- P6: committed generated files must not drift from their generators ------
# prog.hex, sw\ps\rv_prog.h, sw\ps\rv_zip_prog.h, sw\ps\rv_deep_prog.h,
# sim\prog_zip.hex, sim\prog_deep.hex and sim\zip_ref.hex are generated AND
# committed (a fresh clone and CI must be able to elaborate the RTL without
# python).  That is only honest while re-running the generator is a no-op, so
# regenerate into a throwaway tree and compare bytes.
# gen_rv_prog.py has no "write to <path>" switch, so the generator itself is
# copied into $env:TEMP\...\sim\ (its repo root is derived from its own path);
# the generators are NOT modified and nothing under sim\ is written.
function Compare-GeneratedFile {
    param([string] $Label, [string] $Generated, [string] $Committed)
    if (-not (Test-Path -LiteralPath $Generated -PathType Leaf)) {
        return @{ Ok = $false; Text = ($Label + ': generator did not write ' + $Generated) }
    }
    if (-not (Test-Path -LiteralPath $Committed -PathType Leaf)) {
        return @{ Ok = $false; Text = ($Label + ': committed file is missing: ' + $Committed) }
    }
    $new = [System.IO.File]::ReadAllBytes($Generated)
    $old = [System.IO.File]::ReadAllBytes($Committed)
    if ($new.Length -ne $old.Length) {
        return @{ Ok = $false; Text = ($Label + ': regenerated size ' + $new.Length +
                  ' != committed ' + $old.Length + ' -- regenerate and commit') }
    }
    for ($i = 0; $i -lt $new.Length; $i++) {
        if ($new[$i] -ne $old[$i]) {
            return @{ Ok = $false; Text = ($Label + ': first byte difference at offset ' +
                      $i + ' -- regenerate and commit') }
        }
    }
    return @{ Ok = $true; Text = $Label }
}

if (-not $python.Path) {
    Add-Skip -Name 'gen_drift' -Reason $pythonSkip
} else {
    $driftRoot = Join-Path $env:TEMP ('offline_gate_drift_' + [guid]::NewGuid().ToString('N'))
    $driftOk = $true
    $driftProblems = New-Object System.Collections.ArrayList
    try {
        $driftSim = Join-Path $driftRoot 'sim'
        $driftPs = Join-Path $driftRoot 'sw\ps'
        New-Item -ItemType Directory -Force -Path $driftSim | Out-Null
        New-Item -ItemType Directory -Force -Path $driftPs | Out-Null
        Copy-Item -LiteralPath 'sim\gen_rv_prog.py' -Destination $driftSim
        Copy-Item -LiteralPath 'sim\gen_rv_zip.py' -Destination $driftSim
        Copy-Item -LiteralPath 'sim\gen_rv_deep.py' -Destination $driftSim
        # ★ v1.4.0（B1）：常驻分派器镜像的生成器。它 import 上面两个同目录的生成器
        #   （复用它们的 `build_body()`），所以三个必须一起拷。
        Copy-Item -LiteralPath 'sim\gen_rv_dispatch.py' -Destination $driftSim

        $genOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_prog.py') 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_prog.py rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $genOut))
        }
        $genOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_zip.py') 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_zip.py rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $genOut))
        }
        $driftHdr = Join-Path $driftPs 'rv_zip_prog.h'
        $genOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_zip.py') '--header' $driftHdr 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_zip.py --header rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $genOut))
        }

        # J1 (2026-12-02): the deep-envelope soft-core image -- same contract as the
        # other two generators: what is committed must be exactly what the generator
        # emits (sim\prog_deep.hex next to the script, the C header wherever asked).
        $genOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_deep.py') 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_deep.py rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $genOut))
        }
        $driftDeepHdr = Join-Path $driftPs 'rv_deep_prog.h'
        $genOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_deep.py') '--header' $driftDeepHdr 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_deep.py --header rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $genOut))
        }

        # ★ v1.4.0（B1）：常驻分派器镜像的两个生成物 + 它自己的解释器自测。
        #   **必须排在下面 $driftPairs 的比较之前** —— 第一版写在比较之后，
        #   于是"文件还没生成就拿去比"，门禁直接红（不是文件漂了）。
        #   ★ 源路径用 $root 锚定、并且在**用之前**再确认一次：上面那批 Copy-Item 用的是
        #   相对路径，实测在这个脚本里曾经出现"拷贝没落到漂移目录"（门禁报
        #   `can't open file ...\sim\gen_rv_dispatch.py`，rc=2）。锚定 + 复查后稳定。
        if (-not (Test-Path -LiteralPath (Join-Path $driftSim 'gen_rv_dispatch.py'))) {
            Copy-Item -LiteralPath (Join-Path $root 'sim\gen_rv_dispatch.py') -Destination $driftSim
        }
        $genOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_dispatch.py') 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_dispatch.py rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $genOut))
        }
        $driftDispHdr = Join-Path $driftPs 'rv_dispatch_prog.h'
        $genOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_dispatch.py') '--header' $driftDispHdr 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_dispatch.py --header rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $genOut))
        }

        $driftPairs = @(
            @('prog.hex',            (Join-Path $driftRoot 'prog.hex'),          (Join-Path $root 'prog.hex')),
            @('sw/ps/rv_prog.h',     (Join-Path $driftPs 'rv_prog.h'),           (Join-Path $root 'sw\ps\rv_prog.h')),
            @('sw/ps/rv_zip_prog.h', (Join-Path $driftPs 'rv_zip_prog.h'),       (Join-Path $root 'sw\ps\rv_zip_prog.h')),
            @('sw/ps/rv_deep_prog.h',(Join-Path $driftPs 'rv_deep_prog.h'),      (Join-Path $root 'sw\ps\rv_deep_prog.h')),
            @('sim/prog_zip.hex',    (Join-Path $driftSim 'prog_zip.hex'),       (Join-Path $root 'sim\prog_zip.hex')),
            @('sim/prog_deep.hex',   (Join-Path $driftSim 'prog_deep.hex'),      (Join-Path $root 'sim\prog_deep.hex')),
            @('sim/zip_ref.hex',     (Join-Path $driftSim 'zip_ref.hex'),        (Join-Path $root 'sim\zip_ref.hex')),
            @('sim/prog_dispatch.hex',     (Join-Path $driftSim 'prog_dispatch.hex'),    (Join-Path $root 'sim\prog_dispatch.hex')),
            @('sw/ps/rv_dispatch_prog.h',  (Join-Path $driftPs 'rv_dispatch_prog.h'),   (Join-Path $root 'sw\ps\rv_dispatch_prog.h'))
        )
        foreach ($pair in $driftPairs) {
            $cmp = Compare-GeneratedFile -Label $pair[0] -Generated $pair[1] -Committed $pair[2]
            if (-not $cmp.Ok) {
                $driftOk = $false
                [void]$driftProblems.Add($cmp.Text)
            }
        }

        # ★ 2026-12-02：生成物"没漂移"只证明文件一致，不证明**软核程序算得对**。
        #   J1 的 `prog_deep.hex` 是"扫 131072 点算 1024 桶"的 RV32I 程序，它至今
        #   没有 `tb_rv_deep_prog`（W7 有 `tb_rv_zip_prog`，J1 没有），所以这块
        #   唯一的功能证据就是生成器自带的解释器自测：它在本机跑一遍程序，与
        #   Python 参考实现逐桶比对。**并进 `gen_drift` 这一项**（不新增项数）：
        #   两者都是"生成物的可信度"，而且都只需要 python，不额外花时间。
        $selfOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_deep.py') '--selftest' 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_deep.py --selftest rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $selfOut))
        }

        # ★ v1.4.0（B1）：常驻分派器镜像的解释器自测（生成物可信度那一半）。
        $selfOut = @(& $python.Path (Join-Path $driftSim 'gen_rv_dispatch.py') '--selftest' 2>&1)
        if ($LASTEXITCODE -ne 0) {
            $driftOk = $false
            [void]$driftProblems.Add('gen_rv_dispatch.py --selftest rc=' + $LASTEXITCODE + ': ' +
                                     (Get-LastLine -Output $selfOut))
        }
    }
    finally {
        Remove-Item -LiteralPath $driftRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($driftOk) {
        Add-Pass -Name 'gen_drift' -Last '9 generated files match their generators byte for byte'
    }
    else {
        $last = [string]$driftProblems[0]
        if ($driftProblems.Count -gt 1) {
            $last += ' (+' + ($driftProblems.Count - 1) + ' more)'
        }
        Add-Fail -Name 'gen_drift' -Rc '1' -Last $last
    }
}

# --- v1.12.0 (M.4): join 后台的 tb_rv_deep_prog（必须在 check_doc_counts 之前）
# check_doc_counts 是自包含的（$script:total+1），所以这里必须先把这个 PASS/FAIL 记完，
# 否则文档里的门禁项数会少 1。
if ($script:slowSim) { Complete-SimAsync -Handle $script:slowSim }

# --- v1.4.2 (M.8): the documented counts must match the real ones --------------
# The gate count has drifted four times (35 -> 37 -> 41 -> 42 -> 43 -> 46), always
# "the tools grew, the docs did not", and the numbers live in four places
# (README.md, docs\README.md, docs\门禁清单.md, the newest docs\交接_*.md).
# This check is **self-inclusive**: $script:total+1 is what the summary line below
# will print, so the docs have to say that exact number.
$docGate = $script:total + 1
Invoke-Check -Name 'check_doc_counts' -Exe $python.Path -SkipReason $pythonSkip `
    -Arguments @('tools\check_doc_counts.py', '--gate', [string]$docGate) `
    -Expect 'check_doc_counts: PASS' -ExpectWhat 'docs agree with the real gate count'

# --- cleanup -----------------------------------------------------------------
foreach ($tempFile in $script:tempFiles) {
    Remove-Item -LiteralPath $tempFile -ErrorAction SilentlyContinue
}

# --- summary -----------------------------------------------------------------
$failCount = $script:failNames.Count
$skipCount = $script:skipNames.Count
Write-Output ''
if ($failCount -gt 0) {
    Write-Output ('== offline_gate: FAIL (' + $script:total + ' checks, ' +
                  $failCount + ' failed: ' + ($script:failNames -join ', ') + ') ==')
    $global:LASTEXITCODE = 1
    exit 1
}
if ($skipCount -gt 0) {
    Write-Output ('== offline_gate: PASS (' + $script:total + ' checks, ' +
                  $skipCount + ' skipped -- SKIP is not a PASS; 0 FAIL) ==')
    Write-Output ('   note: SKIP is not a PASS (missing tool: ' +
                  ($script:skipNames -join ', ') + ').')
    Write-Output '   exit 0 only because nothing FAILed.'
}
else {
    Write-Output ('== offline_gate: PASS (' + $script:total + ' checks) ==')
}
$global:LASTEXITCODE = 0
exit 0
