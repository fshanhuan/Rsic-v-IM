# EES331 示波器 / 记录仪（v1.2.0）

Zynq-7020（xc7z020）上的开源示波器/记录仪：**PC 伴随式台架仪器**。
板上只负责采集、触发、计算；PC 负责显示、导出、历史。启动方式是
**JTAG / 串口下载**（`rst -system` → `fpga -file` → `dow` → `con`），
不做 SD / QSPI / PCAP 自启动。

- `fs = fclk/312`。**实测** `fclk ≈ 36,324,338 Hz`、`fs = fshw = 116,424 Sa/s`
  （`PLCLK fps100=31200` 证明 312.00 拍/次转换）；`36,111,110 / 115,740` 是丢失项目的
  名义值，只作固件兜底，见 [`docs/上板记录_v1.md`](docs/上板记录_v1.md) §7.3
- **`RATE 1 104` 时是 349.3 kSa/s**（单通道 3×，`fs=349,272`）—— 这个数**只在 `RATE 1 104`
  下成立**，`RATE 1` 就回到 116.4 kSa/s（见 [`docs/协议_v1.md`](docs/协议_v1.md) §2.5-5）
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
- 接口契约是 [`SPEC.md`](SPEC.md)，**所有交付物与它冲突时以它为准**；
  文档地图见 [`docs/README.md`](docs/README.md)，三条命令上手见 [`docs/QUICKSTART.md`](docs/QUICKSTART.md)

---

## 快速开始（5 条命令）

**当前诚实状态（v1.2.0）**：第二轮功能集（W3 采样率 / W4 深存储 / W5A ETS / W7 软核压缩 /
AWG / FFT / BODE / MEAS / RVLOAD / FEATX）已在 EES-331 真板上跑通，v1.1.0 叠加
**J1 全深度 min/max 包络**（`FMT 6`，软核读口），v1.2.0 再把 **`BODE` 点数上限做到 256**
（纯固件、位流没变）；档案 22 项判据
**19/22 已真板 PASS**；#4/#6 是契约黑名单，#15 在本硬件上物理不成立（环路上没有模拟低通）。
七份真板夹具重放全部 0 FAIL。**"已验证 / 未达标 / 未做"三张清单在文末「当前状态」**，
不把 SKIP 当成 PASS。

前置条件（缺了只影响对应步骤）：

| 步骤 | 需要什么 | 怎么给 |
|---|---|---|
| 1 / 2 / 4 / 5（离线） | **Python 3.9+**；第 3 条真实抓包还要 `pyserial` | `python` 在 PATH 上；`scripts\offline_gate.ps1` 另外认 `$env:PYTHON` |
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
| `docs/` | 寄存器表、协议、决策记录；**先看 [`docs/README.md`](docs/README.md)（文档索引）与 [`docs/QUICKSTART.md`](docs/QUICKSTART.md)（三条命令）**；`docs/_legacy_11-22/` 是上一版文档（**只读**）。提频/降延迟/ETS 的方案见 [`docs/计划_提频与降延迟_v2.md`](docs/计划_提频与降延迟_v2.md)（v1 是保守版，`计划_提频与降延迟_v1.md` 里的分频算术仍有效） | CC BY 4.0 |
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
| 15 | `PRE <0..8>` | 连拍 n 帧（`0` = 等一次触发再取一帧；`FMT 4` 深存储共用这个深度） |
| 16 | `PROD <0\|1\|2>` | 连续出帧；`2` = 触发 + 块门控 |
| 17 | `DAC <0..255>` | 软件 DAC（清 `REC_DDS` 与使能） |
| 18 | `AWG <hz> [amp] [off] [shape]` | DDS 波形：`0-3` / `sin` / `tri` / `sq` / `saw` |
| 19 | `BODE [points]` | 扫 AWG->FFT：点数 **4..256**，默认 12 点（档案频点）；**扫频期间命令通道被占 ≈9.4 s**（后台扫频要等 PL 扫频器，见 `docs\决策_J2_BODE.md` §7） |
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
- 第三方组件：**有 4 处 vendored 代码**（`sw/coremark`、`sw/freertos`、`sw/ps/sdps`、
  `sim/wavedrom/vendor`）+ 若干"仅参考"项目，逐条见 [`THIRD_PARTY.md`](THIRD_PARTY.md)
  与 [`NOTICE`](NOTICE) 第 3 节。
- 贡献方式：DCO 签核（`git commit -s`），不用 CLA，见 [`CONTRIBUTING.md`](CONTRIBUTING.md)。

---

## 当前状态 —— **v1.2.0**

一条能用的示波器产品线（**v1.2.0 = v1.1.0 + J2 阶段 A**；v1.1.0 = v1.0.0 + J1）：
采样/触发/测量/FFT/扫频/波形发生器 + ETS 放大视图 + 深存储 + PL 软核帧压缩 +
**J1 全深度 min/max 包络** + **BODE 256 点** + 上位机可调参，在三通道与两条串口上都有真板证据。
**产品报告见 [`docs/产品报告_v1.md`](docs/产品报告_v1.md)**；版本变更见 [`CHANGELOG.md`](CHANGELOG.md)。

- **22 项档案判据 19 项真板 PASS**；`#4 CALFS` / `#6 WIFI` 是 SPEC §3 契约黑名单（永远不做），
  `#15 幅频滚降` 在本硬件上物理不成立（环路里没有模拟低通，实测 100 Hz…20 kHz 全平）。
  额外三条不变量 `#101 cnt64l==cnt`、`#102 触发链路`、`#103 RATE 抽点` 全部 PASS。
- 位流 `artifacts/core_v11/.../impl_1/soc_min_wrapper.bit`（**v1.1.0 / v1.2.0 共用**：v1.0.0 的 R4/R10/R11/R7/R1
  + J1 的 `board/rv_deep.sv` 与顶层接线，含 W3+W4+W5A+W7；**v1.2.0 是纯固件，这颗位流一个字节没变**，
  sha256 仍是 `AE39D959…A0E05630`），**WNS 0.631 / WHS 0.026 / 0 failing，DRC 0 Error**
  （42 条全 Warning）；表里的 WNS/WHS 已扣掉我们加的 UU（0.300/0.100），**真实余量 setup 0.931 /
  hold 0.126 ns**（都比 v1.0.0 的 0.896/0.118 好；LUT +112、FF +20，BRAM/DSP 不变）。时序门定稿为
  **`WNS ≥ 0.30` 且 `WHS ≥ 0.00`**（= 真实 hold ≥0.10 ns，即"保留 100 ps 之后不许负"）。
  上一颗 `core_v1`（WNS 0.596 / WHS 0.018，真实 0.896/0.118）降为历史对照；
  `core_w5ai`（0.854/0.013，没有 UU，值不可直接比）只作更早的历史
- 固件 **v1.2.0 / 21 条命令 = 契约上限**（含 `CH`/`MEAS`/`FFT`/`BODE`/`RVLOAD`/`FEATX`；J1 的 `FMT 6`
  与 `BODE` 的点数都只是参数值，不占命令），**`fw=1.2.0 bit=core_v11 xdc=v1`**，host 自测
  **403 ok / 0 FAIL**
- **J1 全深度 min/max 包络**（`FMT 6`）：软核扫**已冻结**的记录区（`n` 点，按 1024 个桶算 min/max，
  写 4 KB 结果区），ARM 读出后发 **2 帧 ENV**（每帧 512 对，2061 B）+ 一行 `# DEEP_ENV`。
  前置：先 `RVLOAD deep` 装镜像（`featver=0x46540002`，没装 ⇒ `501`），再 `PRE n` + `FMT 4` + `CAP`
  冻结一帧（`done=0` 时 `FMT 6` 直接 `500`，不许扫正在写的环）；`n` 必须是 1024 的倍数。
  实测 **n=3072（G=3）** 与 **n=9216（G=9，`PRE 8` 能造出的最大记录）** 两种深度；扫描 ≈
  `n×9.5×3/36.3 MHz`（2.4 ms / 7.2 ms，全环 131072 → 103 ms 为理论值），整条命令 n=3072 实测
  **≈0.36 s**（主要是 2 帧 2061 B 走 115200）。失败码 `501`（无镜像/无 DP 窗口）、`503 deepenv_timeout`、
  `500 hw_fail`（cfg_err / 结果区溢出 / depth 不合法）
- **J2 阶段 A：`BODE` 点数 4..256**（纯固件、零位流）：`n=12` 走档案那 12 个频点，`n>12` 走
  Q16 等比频点；**回包格式一个字没改**（还是三行），256 点实测 **2497 / 2971 / 13 B**、`done=1`。
  板上逐档量过：128/160/192/224/256 = **4.72 / 5.89 / 7.07 / 8.24 / 9.42 s**（36.8 ms/点，逐点
  `wdt_feed()`）。**命令会占住约 9.4 s**（`fn_bode()` 里出不来）—— 要"≤5 ms 返回 + 后台扫"得等
  PL 扫频器，见 [`docs/决策_J2_BODE.md`](docs/决策_J2_BODE.md) §7。本版顺带修掉 BODE 每帧白等
  W7 tap **222 ms**（128 点 **65.8 s → 4.72 s**），并给每点加硬超时（超限 ⇒ `503 bode_timeout`）
- 门禁 `scripts\offline_gate.ps1` **35 项**、`diag/test_raw_replay.py` 32 项、
  `tools/gui_smoke.py` **106** 项、`tools/scope_serial.py --selftest` **39** 项、
  `tools/protocol.py`（自测，含 FMT 5 + 三条坏帧禁令）与
  `tools/plot_capture.py --selftest`（**17 项**）
- 真板夹具 **9 份**（8 份 boot-script + 1 份**交互式** `live_20261130_104518`，18 PASS / 0 FAIL）

### ✅ 已验证（真板证据）

| 项 | 证据（原文/数字） |
|---|---|
| 时基 | `fshw == fclk/312`：`fclk=36,324,338`、`fshw=116,424`；`RATE 1 104` ⇒ 349.3 kSa/s（`PLCLK TICK 1000` 的 ADC_CNT 差分同值） |
| 三通道 | `CH 0/1/2` 切换 + 回读自证 `rb41=0x21A0 rb49=0x0C04`；第二条串口 PS UART0→EMIO→A16/A17 已实现（**外部 dongle 线测未做**） |
| 触发/命令 | `PROD 0/STOP` 之后取帧自愈；`PLCHK` 的 `trig=/tcnt=` 补齐硬件触发链路证据；`BODE 12` 出 12 个频点（`n=12` 走档案表） |
| BODE 256 点 | `BODE 256` 三行 **2497 / 2971 / 13 B** + `done=1`，整条 **9.42 s**（128→256 五档 4.72/5.89/7.07/8.24/9.42 s）；**修前同一个 128 点命令 65.8 s**（每帧白等 W7 tap 222 ms）；期间与之后 `STAT rvz=skip`、后续命令照常（上板记录 §20） |
| 帧型 | `FMT 1/2/3/4/5/6` 全部上线：`FMT 3` 真板 `rvz=ok`（帧 `flags=0x08`，协议解码 1024 点）、`FMT 4` `# DEEP n=3072 frames=3`、`FMT 5` `period_bins=1024 zero=2 rms=18…24`、`FMT 6` 见下一行 |
| J1 全深度包络 | `FMT 6`：先 `RVLOAD deep`（`featver=0x46540002`）+ `PRE n`/`FMT 4`/`CAP` 冻结一帧，再 `FMT 6` 出 **2 帧 ENV**（512 对/帧，2061 B）+ `# DEEP_ENV`；实测 **n=3072（G=3）** 与 **n=9216（G=9，`PRE 8` 的最大记录）** 两种深度，`tools/verify_deep_env.py` 用同一份冻结记录**逐桶比对 1024/1024 桶完全相等**；n=3072 整条命令 **≈0.36 s**（扫描 2.4 ms；全环 131072 扫描理论 103 ms） |
| W7 软核压缩 | `RVLOAD words=1280 … img=zip`；v2 流头 `52 5A 02 40`；29 kHz 三角 1608 B、稀疏折点 448 B、1 kHz 自环 1068 B |
| 快档串口 | 28 个候选速率逐一试读，**只有 `--baud 1843200` 能读出 `# VER/# PLCHK/# STAT`**；`--fast` = 同义 |

### ⚠️ 未达标（有数、有原因，**不是** PASS）

| 项 | 实测 | 原因（已定位） |
|---|---|---|
| `FMT 3` 压缩比（目标 ≤800 B） | 真板自环 **1068 B**（2:1）、最差 **1608 B** | **信息量下限 ≈640 B**：8 位 DAC 量化把二阶差分抬到 ±30…60，参考编码器算同一帧也是 1048–1060 B；块 16 + 逃逸只把最差档从 1832 压到 1608（−12%），1 kHz 档几乎不动（+0.4%） |
| `FMT 3` 一定更小 | **不成立** | 白噪声 1621 B（v2）/ 1845 B（v1）、`BODE` 过渡 1704 B，都 > `FMT 2` 的 **1549 B** ⇒ 固件 v1.0.0 起按 **min** 选档，自动回落 `FMT 2` |
| 单帧端到端 ≤5 ms | 现在 **10–13.5 ms** | 传输已够（@1.8432 M 下 921 B 才 ≤5 ms），**采集窗口 8.85 ms** 是瓶颈 ⇒ 要 W3 的 100 MHz 域（1.07 ms，**未做**） |
| ETS 形状 | 与理想三角残差 **≈15%**（395 码） | `rms=` 只量相邻 bin 差分（18…24 码，1.1%）；平台/台阶是确定性形状偏差，根因未定位（上板记录 §17.7） |

### ⛔ 未做（明确不在 v1.2.0 里）

- **J2 阶段 B：`BODE` 自主/后台扫频**（命令 ≤5 ms 返回、扫频不占命令通道、256 点 + 相位表）——
  **要新位流**：现在 `BODE 256` 会把命令通道占住 ≈9.4 s。方案、成本与两条硬约束（`awg_dds` 时序、
  6 位 MMIO 窗口）见 [`docs/决策_J2_BODE.md`](docs/决策_J2_BODE.md) §7。
- **W3 的 100 MHz 快速时钟域**（做完才谈单帧 ≤5 ms）、**W5B 随机 ETS/TDC 时间戳**（台架没有
  >Nyquist 信号源）、**W6 换介质**（UART 已够 50 fps，不值得立项）。
- `#4 CALFS` / `#6 WIFI`：SPEC §3 契约黑名单；`#15 幅频滚降`：缺模拟低通，本硬件物理不成立。
- **外部 USB-TTL dongle 的线测**（第二条串口只做了自证）；**CI 尚未在 GitHub 上真跑**；
  B17/B15 未单独量线；CP2103 不枚举（从未枚举成功）。

### 已知限制（组 6 的五条物理限制，写代码前必须知道）

| # | 限制 | 量/后果 | 规避 |
|---|---|---|---|
| 1 | **没有抗混叠低通** | Nyquist 只到 **58.2 kHz**（312 档）/ **175 kHz**（`RATE 1 104` 档），>Nyquist 的信号会**混叠**到低频；`RATE` 是纯抽取（无 FIR） | 输入先外部低通；或把 `RATE` 降到信号 ≤fs/2 的档；看包络用 `ENV 1` |
| 2 | **ETS 只对 AWG 自产信号成立**，且**只有 spp=4.000** 时"一屏一周期" | 外部信号相位不可编程 ⇒ `awg=0`，图只能当预览；`spp≠4` 时 `period_bins≈1024×spp/4`；且 `p=4` 只当 `hz == fshw/(2*div)` 为整数时成立（不变式） | 用 `AWG 29107`（312 档，= `STAT` 里 `fshw/4` 的整数部分）；104 档同理取该档 `fshw/4` 的整数部分，**别写死**（写死 `AWG 29106` 会落到 fine 档：`p=1`、`period_bins=512`） |
| 3 | **三路是轮询，不是同时采样** | 相邻通道时偏 **≈2.86 µs**、每路刷新 **≈8.59 µs** | 跨通道比相位要先扣 2.86 µs；要同时性只能上多 ADC（不在本板） |
| 4 | **`FMT 3` 可能比 `FMT 2` 更大** | 白噪声 1621 B > 1549 B；过渡帧 1704 B | 固件已按 min 选档（v1.0.0）；上位机别假设"`flags.bit4=1` 一定更短" |
| 5 | **速率/时基五小条** | ①`period` 下限 **104**（<104 读到重复样本）②`fsbad` 只比"每样本拍数"比值，**检不出整体时钟偏慢** ③`cnt` 回绕 **10.25 h**（312 档）/ **3.42 h**（`RATE 1 104`）④`ovf=` 是上电起粘滞位，开机很快即 1 属正常 ⑤`gap=` 在 `PRE` 连发期间不可信 | 每 <3.4 h 读一次 `STAT`；判溢出前先 `GCTL.RESET`；判时基用 `PLCLK fclk_m=` |

