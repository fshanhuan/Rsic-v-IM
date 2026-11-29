# EES331 示波器 / 记录仪（v0.1.2）

Zynq-7020（xc7z020）上的开源示波器/记录仪：**PC 伴随式台架仪器**。
板上只负责采集、触发、计算；PC 负责显示、导出、历史。启动方式是
**JTAG / 串口下载**（`rst -system` → `fpga -file` → `dow` → `con`），
不做 SD / QSPI / PCAP 自启动。

- 单通道，`fs = fclk/312`。**实测** `fclk = 36,324,338 Hz`、`fs = fshw = 116,424 Sa/s`
  （`PLCLK fps100=31200` 证明 312.00 拍/次转换）；`36,111,110 / 115,740` 是丢失项目的
  名义值，只作固件兜底，见 [`docs/上板记录_v1.md`](docs/上板记录_v1.md) §7.3
- 一帧 ≤1024 点。**实测**控制台吞吐 `11.16 KB/s`（115200 8N1 上限 11.25 KB/s）：
  整帧 1024 点 / 2060 B 线上数据 ≈ 5.6 fps，`ENV 1` 包络档 512 B ≈ 22 fps
- 命令今天**既不走 JTAG 邮箱也不走 PS UART**：A9 跑着时 xsdb 停不下核，PS UART1 的 RX
  读回来是噪声（SPEC H2）。命令只能在 `dow` 与 `con` 之间一次性写进 OCM 的启动脚本窗口
  `0x1F000`；可选方案见 [`docs/决策_PL_UART命令通道.md`](docs/决策_PL_UART命令通道.md)
- 接口契约是 [`SPEC.md`](SPEC.md)，**所有交付物与它冲突时以它为准**

---

## 快速开始（5 条命令）

**当前诚实状态**：v1 采集链已在 EES-331 真板上跑通（真板抓包重放 **10 PASS / 0 FAIL**），
但档案的 22 项判据里有 **18 项在 v1 命令集内不可能 PASS**（要靠第二轮的 AWG / FFT /
软核桥等功能），所以这里的“绿”只代表 v1 这条链站得住，不代表丢失项目做过的功能全都回来了。

前置条件（缺了只影响对应步骤）：

| 步骤 | 需要什么 | 怎么给 |
|---|---|---|
| 1 / 2 / 4 / 5（离线） | Python 3.7+；第 3 条真实抓包还要 `pyserial` | `python` 在 PATH 上；`scripts\offline_gate.ps1` 另外认 `$env:PYTHON` |
| 3（上板） | EES-331 板卡、Vivado 2025.2 + `xsdb`、位流 + ELF | 位流/ELF 在 `artifacts/`，**不在 git 里**，要先用 `fpga/build_min.tcl` 重新综合；`--xsdb` 或 `$env:XSDB` 指到 `xsdb.bat` |
| 5 的仿真 / 固件段（可选） | `iverilog` + `vvp`、`arm-none-eabi-gcc` | `$env:IVERILOG` / `$env:VVP` / `$env:ARM_GCC`；缺了那几行只是 SKIP，SKIP 不算 PASS |

```powershell
# 1. 装依赖（只装 Python 包；iverilog / ARM gcc / Vivado / xsdb 只有可选步骤才需要）
python -m pip install pyserial

# 2. 离线自查：打印将发给 xsdb 的 Tcl，不碰板子、不写文件
python tools\capture.py --dry-run

# 3. 上板：一条命令完成 flash + 预置命令 + 抓串口（需要板子）
python tools\capture.py --cap 8 --cmds "VER,PLCHK,STAT,CAP"
#    抓包落在 artifacts\logs\cap_<stamp>.bin / .txt（另有 ts_<stamp>.txt 行时间戳），artifacts/ 不入库

# 4. 不接板子复现验收判据：重放真板抓包
python diag\accept.py --transport raw --replay-file diag\fixtures\real_20261129_153907.txt
#    末行应为 10 PASS / 109 SKIP / 0 FAIL（退出码 0）：
#    10 = 真板抓包能判过的判据（含 2 条 v1 原生判据）；
#    109 = 22 项档案判据里 v1 没有对应功能的逐项 SKIP（其中 18 项要第二轮功能）；
#    0 FAIL = 没有一条判据真的挂掉。

# 5. 全套离线回归（不需要板子；缺工具的行标 SKIP，SKIP 不算 PASS）
powershell -NoProfile -File scripts\offline_gate.ps1
```

证据与细节：[`docs/交付_v0.1.2.md`](docs/交付_v0.1.2.md)（交付结论）、
[`docs/上板记录_v1.md`](docs/上板记录_v1.md) §7（实测数字、两份夹具、P1/P2 记录）、
[`diag/evidence/p1_20261129.md`](diag/evidence/p1_20261129.md)（P1 原始记录；抓包本体在
`artifacts/logs/`，未入库）。

---

## 目录结构

| 路径 | 内容 | 许可 |
|---|---|---|
| `rtl/` `board/` | SystemVerilog RTL、板级顶层、MMIO 寄存器、触发/采集/显示 | Apache-2.0 |
| `fpga/` | Vivado 构建脚本（`build_min.tcl`）、约束入口 | Apache-2.0 |
| `sw/` | PS 固件（C99，`sw/ps/` 下 `.c/.h/.ld/.S`）、串口命令层 | Apache-2.0 |
| `sim/` `msim/` `wave/` | testbench、ModelSim 运行目录、黄金波形 | Apache-2.0 |
| `tools/` | PC 侧工具：`scope_serial.py`（串口客户端）、`board_flash.py`（下载）等 | MIT |
| `diag/` | 诊断与验收：`accept.py`（22 项判据）、`reset_state.py`、`chk_timing.py` | MIT |
| `scripts/` | 运维脚本：`dev_env.ps1`（环境体检）、`backup.ps1`（异地备份） | MIT |
| `docs/` | 寄存器表、协议、决策记录；`docs/_legacy_11-22/` 是上一版文档（**只读**） | CC BY 4.0 |
| `syn/` `teach/` | 综合/教学材料 | Apache-2.0 |
| `artifacts/` | 构建产物（位流等），**不入库** | — |
| `.github/workflows/ci.yml` | Windows CI：自检 + `iverilog` 语法检查 | MIT |
| `LICENSE` `NOTICE` `LICENSES/` `THIRD_PARTY.md` `CONTRIBUTING.md` | 仓库治理 | — |

根目录的 `SPEC.md` 是唯一的接口契约（硬件事实 H1–H8、目录归属、代码约定）。

---

## 5 分钟上手

```powershell
# 1. 取代码
git clone <this-repo> ees331_scope2
cd ees331_scope2

# 2. 环境体检：python / iverilog / git / Vivado 在不在、什么版本
powershell -NoProfile -File scripts/dev_env.ps1
#   缺什么它会打印安装提示，不会自动装。Vivado 只有要生成位流时才必需。

# 3. 先备份再动手（-WhatIf 只演一遍，不写盘、不删文件）
powershell -NoProfile -File scripts/backup.ps1 -WhatIf
powershell -NoProfile -File scripts/backup.ps1 -Destination E:\backup\ees331_scope2
#   必须指向另一块盘；归档按时间戳保留最近 10 份（有 7-Zip 就出 .7z，
#   没有就退回 Compress-Archive / python zipfile 的 .zip）。

# 4. 上板：串口/JTAG 下载（板子接好后，先看它要执行什么）
python tools/board_flash.py --dry
python tools/board_flash.py

# 5. 自检（无硬件也能跑，全部返回 0 才算过）
python tools/scope_serial.py --selftest
python diag/accept.py --selftest
python diag/chk_timing.py --selftest
iverilog -g2012 -o nul board/rec_mmio.sv
```

常用串口命令（`\n` 结尾，≤64 字节，回复以 `# ` 开头）：

```
VER                     # -> # VER fw=0.1.0 bit=b0 xdc=v1
STAT                    # -> # STAT fclk=36111110 fs=115740 rate=1 ns=1024 ch=0 ...
RATE 2                  # 采样率分频 -> fs=57870
CAP                     # 取一帧（文本档 CSV / 二进制档见 SPEC §4）
```

> `tools/`、`diag/`、`sw/` 下的脚本与固件由并行子任务产出；如果某个文件
> 还不存在，说明对应子任务尚未合入，CI 里这些步骤会自动跳过。

硬件红线（写代码前必须知道，细节见 `SPEC.md` §0）：
`ADC_CTL`(idx38) **绝不能写 `0x2`**；`REC_CH`(idx39) 无读回；`REC_DDS`(idx51)
非 0 时硬件接管 DAC；`dac_byte_eff`(idx58) 恒 `0xFF`；开机标志放 OCM
`0x1FFF0` 而不是 `.bss`。

---

## 许可

| 范围 | 许可 | 全文 |
|---|---|---|
| `rtl/` `board/` `fpga/` `sw/` | Apache License 2.0 | [`LICENSE`](LICENSE) |
| `tools/` `diag/` `scripts/` | MIT | [`LICENSES/MIT.txt`](LICENSES/MIT.txt) |
| `docs/` | CC BY 4.0 | [`LICENSES/CC-BY-4.0.txt`](LICENSES/CC-BY-4.0.txt) |

- 位流（`.bit`）由 AMD/Xilinx Vivado 生成，**受 AMD EULA 约束**，不属于上述
  开源许可；详见 [`NOTICE`](NOTICE) 第 2 节。
- 第三方组件（**当前未 vendor 任何代码**，仅参考）：[`THIRD_PARTY.md`](THIRD_PARTY.md)。
- 贡献方式：DCO 签核（`git commit -s`），不用 CLA，见 [`CONTRIBUTING.md`](CONTRIBUTING.md)。

---

## 当前状态

**v0.1.2** —— 基于 2025-11-22 快照重建，并已在 EES-331 真板上跑通 v1 采集链（真板抓包重放 10 PASS / 0 FAIL，见 `docs/交付_v0.1.2.md`）：

- 代码/文档来自 11-22 快照，寄存器语义按 `board/rec_mmio_11-22.sv` 与
  `docs/_legacy_11-22/` 反推，**没有新增硬件功能**
- **已上板验证（2026-11-29）**：位流上板 → banner → 命令 → `STAT` 实测
  `fshw == fclk/312`（116,424）→ `CAP` 真实帧 → `PROD`/`PRE` 出帧 CRC 全对；
  触发 / RATE / NS / ENV / PRE 8 逐项过了一遍真板（`docs/上板记录_v1.md` §7.7）
- 仍然**没有回归**的是：18 项档案判据要第二轮功能（AWG/FFT/BODE/MEAS/软核桥），
  PS UART1 的 RX 在软件层面到头了（§7.8），core_c4 里 DAC 通路未接
- 重建设想是把「一次能跑通的快照」先固化成可复现的仓库（治理文件、CI、
  自检、备份），再往上加功能
- 已知缺口：固件与 PC 工具仍在并行开发中；缺 Vivado 工程文件（只保留
  `fpga/build_min.tcl` 脚本化构建）

路线图（第二轮）：FFT / BODE / THD / 自动校准 / SD 卡记录 / 自启动镜像。
