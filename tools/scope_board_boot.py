# SPDX-License-Identifier: MIT
"""Cold-start a single EES331 over USB-JTAG after checking the FPGA DONE pin."""

from pathlib import Path
import re
import subprocess
import tempfile

import board_flash


DONE_PROBE = r"""
open_hw_manager
connect_hw_server -url localhost:3121
set cables [get_hw_targets -quiet]
if {[llength $cables] != 1} { error "Expected exactly one local JTAG cable" }
open_hw_target [lindex $cables 0]
set devices [get_hw_devices -quiet]
set matches {}
foreach device $devices {
    if {[string match -nocase "xc7z020*" [get_property PART $device]]} {
        lappend matches $device
    }
}
if {[llength $matches] != 1} { error "Expected exactly one XC7Z020" }
set device [lindex $matches 0]
refresh_hw_device -update_hw_probes false $device
set done ""
foreach property [list_property $device] {
    if {[regexp -nocase {^REGISTER\.CONFIG_STATUS\.BIT14_DONE(_PIN)?$} $property]} {
        set done [string trim [get_property $property $device]]
        break
    }
}
if {$done ni {0 1}} { error "FPGA DONE pin state unavailable" }
puts "EES331_PL_DONE=$done"
close_hw_target
disconnect_hw_server
close_hw_manager
"""


def files_from_release(folder):
    folder = Path(folder).resolve()
    bit = folder / "soc_min_wrapper.bit"
    if not bit.is_file():
        bit = folder / "bitstream" / bit.name
    files = (bit, folder / "scope_v1.elf", folder / "ps7_init.tcl")
    missing = [file.name for file in files if not file.is_file() or not file.stat().st_size]
    if missing:
        raise ValueError("板卡发布目录缺少文件：" + "、".join(missing))
    return files


def run_tcl(program, script, arguments, timeout):
    with tempfile.TemporaryDirectory(prefix="ees331-jtag-") as folder:
        path = Path(folder) / "board.tcl"
        wrapped = ("if {[catch {\n" + script + "\n} detail]} {\n"
                   "    puts stderr \"EES331_ERROR=$detail\"\n    exit 1\n}\nexit 0\n")
        board_flash.write_tcl(path, wrapped)
        result = subprocess.run([str(program), *arguments, str(path)], cwd=folder,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                encoding=board_flash.tcl_encoding(), errors="replace",
                                timeout=timeout, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    output = result.stdout
    if result.returncode or re.search(r"(?mi)^\s*(?:ERROR:|EES331_ERROR=)", output):
        lines = [line for line in output.splitlines() if "error" in line.lower()]
        raise RuntimeError("\n".join(lines[-4:]) or output[-1200:] or f"JTAG 工具退出码 {result.returncode}")
    return output


def pl_configured(xsdb):
    xsdb = Path(xsdb)
    vivado = xsdb.with_name("vivado.bat" if xsdb.suffix.lower() == ".bat" else "vivado.exe")
    if not vivado.is_file():
        raise ValueError("没有找到与 XSDB 同目录的 Vivado，无法检查 FPGA 配置状态。")
    output = run_tcl(vivado, DONE_PROBE, ("-mode", "batch", "-nolog", "-nojournal", "-source"), 60)
    states = re.findall(r"(?m)^EES331_PL_DONE=([01])\s*$", output)
    if len(states) != 1:
        raise RuntimeError("JTAG 没有返回明确的 FPGA DONE 状态。")
    return states[0] == "1"


def download_release(xsdb, folder):
    if not folder:
        raise ValueError("FPGA 尚未配置。请在数据源设置中选择解压后的板卡发布目录。")
    bit, elf, ps7_init = files_from_release(folder)
    script = board_flash.build_tcl(bit, elf, ps7_init=ps7_init, require_single_target=True)
    output = run_tcl(xsdb, script, (), 90)
    if not re.search(r"(?m)^board_flash: done\b", output):
        raise RuntimeError("XSDB 没有确认下载完成。")
