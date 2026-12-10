# tools/ 手工工具清单（KEEP / LABEL）—— v1.13.0 / T4c

> **这份文件回答一个问题**：`tools/`、`sw/`、`teach/` 里那些**不在门禁 / CI / 产品构建路径**
> 的文件，哪些还有用、哪些是"只手工用"的历史工具、哪些已经退役？
>
> 门禁/CI/产品构建真正用到的工具**不在这里重复**：那份清单以
> `scripts/offline_gate.ps1`（47 项）与 `.github/workflows/ci.yml` 为准。
> 本表只登记 T4c 复核过"手工工具"这一层。

## 0. 判据（T4c 用的那一套）

1. **引用检索**：`git ls-files` 拿被跟踪路径 → 对每个文件基名跑
   `git grep -nI -F <basename>`，范围默认排除 `artifacts/` 与
   `docs/_legacy_11-22/`（历史快照，不算现行引用）。
2. **路径判定**：再单独查它是否出现在 `scripts/`、`.github/`、门禁 47 项、
   产品/设备固件构建路径（`scripts/build_fw.ps1` / `board_regress.ps1`）里。
3. **三种结论**：
   * **KEEP**：仍有现行引用（源码/脚本/构建/门禁），必须留；
   * **LABEL**：不在任何构建路径里，但被现行注释/文档引用或属于某条手工流程的
     配套件 —— 保留，但在本文档标成"手工 / 历史"；
   * **DELETE**：**零现行引用 + 确属退役簇**。删除前按三重确认：
     `git ls-files --error-unmatch`（被跟踪）→ 基名再 grep 一遍（排除删除簇自身）
     → `git rm -- <逐路径>`（禁止通配符/递归删目录）。
4. **拿不准就 KEEP/LABEL**：删错工具比留一个死文件贵得多。
5. 历史文档引用不构成"现行引用"，但会记录在案：本仓 `docs/README.md` 把
   `情况报告_队友开工_v1.md` 明确标成"历史，v0.x 时代"。T4c 因此**没有删**
   HDMI 手工诊断簇（见 §2）。

## 1. T4c 删除（18 文件 / 61,131 B）

| 簇 | 文件 | 字节 | 判定依据 |
|---|---|---:|---|
| ILA 抓取/解码（11） | `tools/ps/ila_after_wake.tcl`、`ila_capture_busy.tcl`、`ila_frame_assemble.py`、`ila_i2c_decode.py`、`ila_i2c_grab.tcl`、`ila_i2c_rescan.tcl`、`ila_pix_capture.tcl`、`ila_pixels_to_png.py`、`ila_read_txn.tcl`、`ila_sda_low.tcl`、`ila_text_decode.py` | 31,477 | HDMI/显示线（原产品线）已退役（`docs/门禁清单.md` §2："示波器线不再驱动 HDMI"）。除 `docs/_legacy_11-22/` 外**全仓零引用**，门禁/TB/构建都不用 ILA。 |
| A9 调试（3） | `tools/ps/arm_exec.tcl`、`arm_mailbox.tcl`、`arm_slcr_up.tcl` | 10,597 | 零现行引用；A9 时代的临时调试脚本，现行命令通道是 `tools/jtag_cmd.py` / `jtag_shell.py`（门禁有 dry-run 项）。 |
| 烧 PL / 探链（2） | `tools/ps/prog_pl.tcl`、`tools/ps/jtag_probe.tcl` | 1,459 | 零现行引用；被 `tools/board_flash.py`（门禁 `board_flash --selftest`）与 xsdb 链路取代。 |
| SD/FAT 验证（1） | `tools/ps/fat32_verify.py` | 8,889 | SD/FAT 栈已在 T4 整簇删除，本文件零现行引用（只剩 `docs/_legacy_11-22` 与旧交接提及）。 |
| 旧端口检查（1） | `tools/ps/check_inst_ports.py` | 8,709 | 零现行引用；门禁的第 `check_ports` 项用的是 `sim/check_ports.py`（`offline_gate.ps1` L489-507），本文件是被取代的 PS 时代版本。 |

**三重确认记录**（2026-12-11）：① 18 条 `git ls-files --error-unmatch` 全部命中，
字节合计 61,131；② 基名 `git grep`（排除 `artifacts/`、`docs/_legacy_11-22/`）只剩
删除簇内部互相引用或历史文档；③ `git rm -- <逐路径>` 逐条执行，`git diff --cached`
= 18 files changed。

## 2. KEEP / LABEL（保留）

### 2.1 `tools/ps/` 剩余（13 文件）

| 文件 | 状态 | 用途一句话 | 现行引用 / 保留理由 |
|---|---|---|---|
| `arm_drain.tcl` | **KEEP（手工）** | S5/S7 流程：让 A9 把记录仪 FIFO 排空到 PL DRAM，再经 JTAG 导出 CSV。 | 被现行固件头注释引用：`sw/ps/scope_v1.h:66`（解释寄存器语义时引它的头注释）。要板子。 |
| `arm_a32_disasm.py` | **KEEP（手工）** | 没有 ARM 工具链时，对 `arm_drain.tcl` 生成的机器码做离线反汇编核对。 | `tools/ps/arm_drain.tcl:156` 自检引用；与上一行配套。 |
| `s5_demo.ps1` | **LABEL（手工）** | 一条命令复现 S5/S7：烧 S5 位流 → ARM 排空 N 样本导 CSV → 烧回记录仪 → VIO 复核。 | 驱动上面的 `arm_drain.tcl`；要板子；不在任何构建/门禁路径。 |
| `hdmi_check.tcl` | **LABEL（历史）** | 一条命令判 HDMI/I2C 通没通（ADV7511 ACK、两根线电平、视频流水线）。 | HDMI 线已退役；引用只在 `docs/情况报告_队友开工_v1.md`（`docs/README.md:68` 标"历史"）。 |
| `hdmi_bus_clear.tcl`、`hdmi_bus_clear_bisect.tcl`、`hdmi_pull_test.tcl`、`hdmi_rdback2.tcl`、`hdmi_reg41.tcl`、`hdmi_hold_threshold.tcl`、`hdmi_audio_ctl_test.tcl` | **LABEL（历史）** | HDMI 调试期的寄存器/总线清理与读回探针。 | 同上（`docs/情况报告_队友开工_v1.md:239` 列为一组"板级诊断工具"）。 |
| `hdmi_grab.ps1` + `hdmi_frame_stats.py` | **LABEL（历史）** | USB 采集卡抓一帧 + 判 `NO_SIGNAL / GRID_80 / FRAME_NO_GRID` 的 PC 端判据。 | 同上（`docs/情况报告` §C3/C4、§239/§240）。**注意**：`hdmi_grab.ps1` 在 M.6 后已纳入 `check_ps1` 扫描面。 |

> 为什么不删 HDMI 簇：它们是**一组**可复现的板级诊断工具，且被一份仍在仓库里的
> 历史报告逐个点名；T4c 的 DELETE 门槛是"零现行引用"，这组不满足（历史报告不是
> 现行构建路径，但确实是引用）。要删的话，应连同 `docs/情况报告_队友开工_v1.md`
> 的对应段落一起在下一轮做。

### 2.2 `tools/` 根下（本批复核的 4 个）

| 文件 | 状态 | 用途一句话 | 现行引用 / 保留理由 |
|---|---|---|---|
| `gen_soc_map.py` | **KEEP** | 由 `rtl/soc_map.sv` 生成 `sw/soc_map.h` 与地址表（`--check` 比对）。 | 生成物 `sw/soc_map.h` 是 committed 的：`sw/soc_map.h:5`、`rtl/soc_map.sv:111`、`sw/monitor.c:64` 都写明"重跑 `tools/gen_soc_map.py`"。 |
| `check_all.py` | **KEEP（工具链）** | 注释迭代的批量安全校验（剥注释后逐字符比代码等价性 + 统计注释行数）。 | `tools/COMMENT_STYLE.md:12/128/129` 是它的使用说明；`tools/acceptance_report.py` 引用。 |
| `check_tcl.py` | **KEEP（手工）** | 用 Tcl 自己的 `info complete` 检查脚本括号/引号是否闭合。 | `fpga/build_min.tcl:1519` 注释记载了它抓到的那类事故；改 `build_project_*.tcl` 时手工跑。 |
| `tcl_dryrun.py` | **LABEL（手工）** | 在沙箱里"跑"一遍 Tcl，只验证语法/命令名、不产生副作用。 | 零现行引用；属于 Tcl 构建脚本的手工检查工具，与 `check_tcl.py` 配套保留。 |

> 附：`mk_boot_image.py` 已在 T4b 删除（本轮复核确认 `git ls-files` 已无此路径）。

### 2.3 `sw/`（本批复核的 5 个）

| 文件 | 状态 | 用途一句话 | 现行引用 / 保留理由 |
|---|---|---|---|
| `build_v1.sh` | **KEEP** | Linux/WSL 下一条命令编 v1 PS 固件（与 `build_fw.ps1` 同一套版本三元组规则）。 | `sw/README.md` §构建、`scripts/build_fw.ps1:19/119`、`diag/accept.py:57`、`sw/ps/scope_v1.c:41` 均引用；是 Windows 入口之外的**文档化**备选构建。 |
| `monitor.c` | **LABEL（历史）** | 11-22 CPU 线的板级串口 shell（内存/CSR 查看、改内存、点灯、重进引导器）。 | 无任何构建/门禁路径；但现行 RTL 注释引用它（`board/board_top.sv:704`、`board/i2c_mmio.sv:27`、`rtl/soc_map.sv:11`）——删之前应先清这些注释，不在 T4c 范围。 |
| `mkfs.py` | **LABEL（历史）** | 把一个容器文件预先"烤"进 ramdisk 镜像，供仿真 `+fs=` 直接装进 DRAM。 | 历史 TB `sim/tb_runapp.sv:11/25/154` 与 `tools/fix_tb_headers.py` 引用；不在门禁。 |
| `build_ps_app.ps1` | **LABEL（历史）** | 编 PS 侧（Cortex-A9）裸机测试程序（`ps_axil_test` / `riscv_loader`）。 | 被 `sw/ps/ps_axil_test.c:19`、`sw/ps/riscv_loader.c:21` 头注释引用；不在产品/门禁构建。**M.6 之后它已被 `check_ps1` 扫描**（纯 ASCII、无 BOM 合法）。 |
| `gen_boot_stream.py` | **LABEL（历史）** | 把 irom/dram 镜像拼成宿主会发出去的逐字节引导流。 | 历史 TB `sim/tb_boot_scan.sv:11` 引用；引导链已由真板 boot-script 覆盖（`tools/capture.py`），不在门禁。 |

### 2.4 `teach/`（教学副本）

| 路径 | 状态 | 说明 |
|---|---|---|
| `teach/`（63 文件 / 263,200 B，含 20 个 RTL 副本 + tb + 讲解 hex/gtkw + 3 个 py + 2 个 sh） | **LABEL（教学/历史，保留）** | `teach/README.md:6` 自述"本目录是独立副本，可随时删除"；它**不参与**任何构建/门禁/CI。但现行文档仍在引用它：`README.md:192`（仓库地图 `syn/` `teach/`）、`SPEC.md:10`（11-22 基线快照）、`sim/gen_rtl_concat.py:75`（讲解版 EXU 注释）。所以 T4c 不删；若下一轮要删，需同步改这三处引用（`sim/` 归别的智能体，需协调）。 |

## 3. 未动、留给下一轮的工具（零引用但身份不明）

下面这些**本次没动**（KEEP by default）：它们在 `scripts/`/`.github/`/门禁/构建里
零引用，但不属于本批复核的退役簇，用途需要逐个确认后再判——
`bin2iromhex.py`、`check_board_pins.py`、`check_ila_board.py`、`correlate_dcache.py`、
`fix_tb_split.py`、`probe_census.py`、`runlen.py`、`scan_ets_cfg.py`、
`selftest_encoding.py`、`selftest_strip.py`、`uart_loop_probe.py`、`tools/wsl/*.sh`（10 个）。

## 4. 变更记录

| 版本 | 变更 |
|---|---|
| v1.13.0（T4c） | 新建本文件；`tools/ps/` 删除 18 个退役手工工具（61,131 B），剩余 13 个 KEEP/LABEL；`tools/`、`sw/`、`teach/` 复核见上表。 |
