# EES331 示波器 / 记录仪（v0.3.2）

Zynq-7020（xc7z020）上的开源示波器/记录仪：**PC 伴随式台架仪器**。
板上只负责采集、触发、计算；PC 负责显示、导出、历史。启动方式是
**JTAG / 串口下载**（`rst -system` → `fpga -file` → `dow` → `con`），
不做 SD / QSPI / PCAP 自启动。

- `fs = fclk/312`。**实测** `fclk ≈ 36,324,900 Hz`、`fs = fshw = 116,434 Sa/s`
  （`PLCLK fps100=31199` 证明 312.00 拍/次转换）；`36,111,110 / 115,740` 是丢失项目的
  名义值，只作固件兜底，见 [`docs/上板记录_v1.md`](docs/上板记录_v1.md) §7.3
- 一帧 ≤1024 点。**实测**控制台吞吐 `11.16 KB/s`（115200 8N1 上限 11.25 KB/s）：
  整帧 1024 点 / 2060 B 线上数据 ≈ 5.6 fps，`ENV 1` 包络档 512 B ≈ 22 fps
- **三通道**：XADC 上电即 3 路连续序列（`{AD11, AD10, AD2}`），`CH 0|1|2` 在运行时切换
  并回读自证（`# OK CH 1 rb41=0x000021a0 rb49=0x00000c04`）。**只有 AD11 外部接了信号**，
  AD10/AD2 的两对脚已进 ADC 但外部悬空（读到的是浮空噪声）
- **命令通道（2026-11-30 实测，旧结论已推翻）**：
  - ✅ **JTAG 邮箱可用**：A9 跑着就能 `mwr` 写 `g_jtag_line/len/req`，固件下一圈执行；
    板子不停、不重烧、不改固件。工具：`tools/jtag_shell.py`、`tools/live_capture.py`、
    `scope_serial.py --transport mailbox`（GUI 旋钮真的能改板子设置）。
    旧 README 说"xsdb 停不下核、命令不走邮箱"——**那是错的**，原因是当时用了别的固件的邮箱地址。
  - ❌ **PS UART1 的 RX 收不到东西**：发 474 字节后 `STAT` 仍报 `urx=0`，串口只能出不能进。
  - ⚠ **第二条串口（PS UART0 → EMIO → A16/A17 = J8 的 PL_RS232）已实现**：固件自证
    `# UART0 emio ok ... uartclk=0x00001003 aper=0x017c000d`；**外部 USB-TTL 的线测还没做**。
  - 📦 **boot-script**（`dow` 与 `con` 之间写 OCM `0x1F000`）仍在用，是**批量/回归**通道，
    9 份夹具里 8 份就是它抓的。
  - 通道选型的来龙去脉见 [`docs/决策_PL_UART命令通道.md`](docs/决策_PL_UART命令通道.md)（§8 是实测修订）
- 接口契约是 [`SPEC.md`](SPEC.md)，**所有交付物与它冲突时以它为准**

---

## 快速开始（5 条命令）

**当前诚实状态**：第二轮功能集（AWG / FFT / BODE / MEAS / RVLOAD / FEATX / 软核桥）已在
EES-331 真板上跑通，档案 22 项判据 **19/22 已真板 PASS**；#4/#6 是契约黑名单，
#15 在本硬件上物理不成立（环路上没有模拟低通）。七份真板夹具重放全部 0 FAIL。

前置条件（缺了只影响对应步骤）：

| 步骤 | 需要什么 | 怎么给 |
|---|---|---|
| 1 / 2 / 4 / 5（离线） | Python 3.7+；第 3 条真实抓包还要 `pyserial` | `python` 在 PATH 上；`scripts\offline_gate.ps1` 另外认 `$env:PYTHON` |
| 3（上板） | EES-331 板卡、Vivado 2025.2 + `xsdb`、位流 + ELF | 位流/ELF 在 `artifacts/`，**不在 git 里**，要先用 `fpga/build_min.tcl` 重新综合；`--xsdb` 或 `$env:XSDB` 指到 `xsdb.bat` |
| 5 的仿真 / 固件段（可选） | `iverilog` + `vvp`、`arm-none-eabi-gcc` | `$env:IVERILOG` / `$env:VVP` / `$env:ARM_GCC`；缺了那几行只是 SKIP，SKIP 不算 PASS |

**本机 git（2026-12-01 实测）**：`E:\Git\cmd\git.exe` 的 DLL 全部缺失，一跑就
`0xC0000135`（`STATUS_DLL_NOT_FOUND`）。在本仓库一律用 **`D:\tools\MinGit\cmd\git.exe`**；
要恢复系统 git，重装 Git for Windows（只补 `git.exe` 不解决问题）。

```powershell
# 1. 装依赖（只装 Python 包；iverilog / ARM gcc / Vivado / xsdb 只有可选步骤才需要）
python -m pip install pyserial

# 2. 离线自查：打印将发给 xsdb 的 Tcl，不碰板子、不写文件
python tools\capture.py --dry-run

# 3. 上板：一条命令完成 flash + 预置命令 + 抓串口（需要板子）
python tools\capture.py --cap 8 --cmds "VER,PLCHK,STAT,CAP"
#    抓包落在 artifacts\logs\cap_<stamp>.bin / .txt（另有 ts_<stamp>.txt 行时间戳），artifacts/ 不入库

# 4. 不接板子复现验收判据：重放真板抓包（这一份是 v1 固件时代抓的）
python diag\accept.py --transport raw --replay-file diag\fixtures\real_20261129_153907.txt
#    末行应为 10 PASS / 109 SKIP / 0 FAIL（退出码 0）：
#    10 = 这份抓包当时能判过的判据（含 2 条 v1 原生判据）；
#    109 = 当时的固件没有 v2 功能（MEAS/FFT/BODE/RVLOAD/FEATX），逐项 SKIP；
#    0 FAIL = 没有一条判据真的挂掉。要看 19/22 的真板证据，见下面的“真板证据”。

# 5. 全套离线回归（不需要板子；缺工具的行标 SKIP，SKIP 不算 PASS）
powershell -NoProfile -File scripts\offline_gate.ps1
```

证据与细节：[`docs/交付_v0.2.0.md`](docs/交付_v0.2.0.md)（交付结论）、
[`docs/上板记录_v1.md`](docs/上板记录_v1.md) §7（逐项实测数字、P1/P2 记录）、
[`diag/evidence/p1_20261129.md`](diag/evidence/p1_20261129.md)（P1 原始记录；抓包本体在
`artifacts/logs/`，未入库）。

---

## 真板证据（七份夹具，全部 0 FAIL）

| 夹具（`diag/fixtures/`） | PASS / SKIP | 本夹具 PASS 的判据（去重） |
|---|---|---|
| `real_20261129_150312` | 8 / 111 | #3 #7 #8 #10 |
| `real_20261129_153907` | 10 / 109 | #3 #7 #8 #10 #102 #103 |
| `real_20261129_181716` | 9 / 110 | #3 #5 #9 #16 #17 #18 #101 |
| `real_20261129_222209` | 16 / 103 | #2 #3 #5 #7 #9 #10 #11 #12 #13 #14 #16 #18 #101 |
| `real_20261129_221837` | 3 / 116 | #7 #21 |
| `real_20261129_222851` | 15 / 104 | #2 #3 #5 #7 #8 #9 #16 #17 #18 #101 #102 #103 |
| `real_20261129_235014` | 12 / 107 | #1 #3 #5 #9 #16 #18 #19 #20 #22 #101 |

复现一条（不需要板子）：

```powershell
python diag\accept.py --transport raw --replay-file diag\fixtures\real_20261129_235014.txt
```

分数是本次重放的 PASS 总数（同一条判据在批处理与 inline 组里可能各判一次）；
每份夹具另有一条 `#0` PLCHK 前置（不算档案 22 项）。19 项档案 PASS 的并集是
#1 #2 #3 #5 #7 #8 #9 #10 #11 #12 #13 #14 #16 #17 #18 #19 #20 #21 #22；
`#101`/`#102`/`#103` 是额外不变量。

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
| `docs/` | 寄存器表、协议、决策记录；`docs/_legacy_11-22/` 是上一版文档（**只读**）。**新队友先看 [`docs/情况报告_队友开工_v1.md`](docs/情况报告_队友开工_v1.md)**（串口/启动/HDMI 三条战线的开工说明）；提频/降延迟/ETS 的方案见 [`docs/计划_提频与降延迟_v2.md`](docs/计划_提频与降延迟_v2.md)（v1 是保守版，`计划_提频与降延迟_v1.md` 里的分频算术仍有效） | CC BY 4.0 |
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

常用串口命令（`\n` 结尾，≤64 字节，回复以 `# ` 开头；下表按 `sw/ps/scope_v1.c` 的
`CMDS[]` 顺序，共 **21 条**）：

| # | 命令 | 作用 |
|---|---|---|
| 1 | `HELP` | 列出命令表 |
| 2 | `VER` | fw/bit/xdc 版本三元组 |
| 3 | `STAT` | 一行给出全部状态 |
| 4 | `PLCHK` | PL 活着没：SYS_ID/SYS_VER + ADC 链 |
| 5 | `PLCLK` | FCLK0/SLCR 的 `clk/act/div/sel`（`+ TICK <ms>` 量窗口） |
| 6 | `RATE <1..256>` | 采样率分频 |
| 7 | `NS <16..1024>` | 每帧点数 |
| 8 | `ENV <0\|1>` | 预览包络（256 点 MIN-MAX） |
| 9 | `CH <0\|1\|2>` | 输入通道 |
| 10 | `LVL <0..4095> [margin] [0\|1]` | 触发/报警电平 |
| 11 | `TRG [0\|1] [R\|F]` | 触发开关与边沿 |
| 12 | `CAP` | 按当前档取一帧 |
| 13 | `MEAS` | 窗内 min/max/vpp/mean |
| 14 | `FFT [128\|256\|512\|1024]` | 定点 FFT 峰值/THD |
| 15 | `PRE <1..8>` | 连拍 n 帧 |
| 16 | `PROD <0\|1\|2>` | 连续出帧；`2` = 触发 + 块门控 |
| 17 | `DAC <0..255>` | 软件 DAC（清 `REC_DDS` 与使能） |
| 18 | `AWG <hz> [amp] [off] [shape]` | DDS 波形：`0-3` / `sin` / `tri` / `sq` / `saw` |
| 19 | `BODE [points]` | 扫 AWG->FFT，默认 12 点 |
| 20 | `RVLOAD [hex...]` | 写 IROM 并启动 RV 软核 |
| 21 | `FEATX` | 软核 10 项特征与 ARM 比对（打 mismatch） |

> `STOP` = `PROD 0`、`EDGE` = `TRG`、`FMT` = `ENV` 是别名，不占 21 条名额。

> `tools/`、`diag/`、`sw/` 下的脚本与固件由并行子任务产出；如果某个文件
> 还不存在，说明对应子任务尚未合入，CI 里这些步骤会自动跳过。

硬件红线（写代码前必须知道，细节见 `SPEC.md` §0）：
`ADC_CTL`(idx38) **绝不能写 `0x2`**；`REC_CH`(idx39) 无读回；`REC_DDS`(idx51)
非 0 时硬件接管 DAC（`AWG` 走的就是这条）；`dac_byte_eff`(idx58) 在 v1 位流里恒
`0xFF`，`core_e1` 起是引脚锁存的那一字节；开机标志放 OCM `0x1FFF0` 而不是 `.bss`。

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

**v0.3.2** —— 一条能用的示波器产品线：采样/触发/测量/FFT/扫频/波形发生器 + 上位机可调参，
在三通道与两条串口上都有真板证据。**产品报告见 [`docs/产品报告_v1.md`](docs/产品报告_v1.md)**。

- **22 项档案判据 19 项真板 PASS**；`#4 CALFS` / `#6 WIFI` 是 SPEC §3 契约黑名单（永远不做），
  `#15 幅频滚降` 在本硬件上物理不成立（环路里没有模拟低通，实测 100 Hz…20 kHz 全平）。
  额外三条不变量 `#101 cnt64l==cnt`、`#102 触发链路`、`#103 RATE 抽点` 全部 PASS。
- 位流 `artifacts/core_e5/.../impl_1/soc_min_wrapper.bit`，4,045,691 B，
  **WNS 3.817 / WHS 0.029 / 0 failing，DRC 0 Errors**
- 固件 **21 条命令 = 契约上限**（含 `CH`/`MEAS`/`FFT`/`BODE`/`RVLOAD`/`FEATX`），
  host 自测 **354 ok / 0 FAIL**、ARM **0 warning**
- 门禁 `scripts\offline_gate.ps1` **33 项**、`diag/test_raw_replay.py` 32 项、
  `tools/gui_smoke.py` **106** 项、`tools/scope_serial.py --selftest` **39** 项
- **W7 软核卸载（RVZ-v1 帧压缩）已在离线全绿**：PL 里那颗 RISC-V 现在能把一整帧
  1024 个样本压成 88…792 B（`sim/tb_rv_zip_prog.sv` 23 项），ARM 只读结果、解压、
  逐点比对（`STAT` 的 `rvz=ok`）。规格 `docs/规格_W7软核压缩.md`，
  硬件半边 `board/rv_zip.sv`（tap 2048×16 双缓冲 + 结果区 1024×32 + idx26..33）
- 真板夹具 **9 份**（8 份 boot-script + 1 份**交互式** `live_20261130_104518`，18 PASS / 0 FAIL）
- **已上板验证**：`fshw == fclk/312`（实测 `fclk≈36.324 MHz`、`fshw≈116,434`）、
  两点定标 4/873/1743/3130、三通道切换与回读（`rb41=0x21A0 rb49=0x0C04`）、
  第二条串口（PS UART0→EMIO→A16/A17）、`PROD 0/STOP` 之后取帧自愈、`BODE 12` 出 12 个频点
- 命令通道的现实：**PS UART1 的 RX 在这块板上没有信号**（发 474 字节后 `urx` 仍为 0），
  所以改设置走 **JTAG 邮箱**（`tools/jtag_shell.py`、`tools/live_capture.py`、
  `scope_serial.py --transport mailbox`）；PL UART（A16/A17）已实现，**外部 dongle 线测未做**
- 已知缺口（都需要动硬件，见产品报告 §6.1）：AD10/AD2 外部未接线、`#15` 需要抗混叠低通、
  B17/B15 未单独量线、CP2103 不枚举、CI 尚未在 GitHub 上真跑

