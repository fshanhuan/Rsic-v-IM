# EES331 示波器 / 记录仪（v0.1.0-rebuild）

Zynq-7020（xc7z020）上的开源示波器/记录仪：**PC 伴随式台架仪器**。
板上只负责采集、触发、计算；PC 负责显示、导出、历史。启动方式是
**JTAG / 串口下载**（`rst -system` → `fpga -file` → `dow` → `con`），
不做 SD / QSPI / PCAP 自启动。

- 单通道，`fs = fclk/312 = 115,740 Sa/s`（JTAG 启动下 `fclk = 36,111,110 Hz`）
- 一帧 ≤1024 点；115200 8N1 下预览 20–30 fps（`ENV 1` 包络档）
- 命令走 **JTAG 邮箱**或 PL UART，回复走 UART1 TX（PS UART1 收方向坏死，见 H2）
- 接口契约是 [`SPEC.md`](SPEC.md)，**所有交付物与它冲突时以它为准**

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
#   必须指向另一块盘；同名 7z 按时间戳保留最近 10 份。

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

**v0.1.0-rebuild** —— 基于 2025-11-22 快照重建的骨架版：

- 代码/文档来自 11-22 快照，寄存器语义按 `board/rec_mmio_11-22.sv` 与
  `docs/_legacy_11-22/` 反推，**没有新增硬件功能**
- **尚未上板验证**：本版本的时序、采样率、触发与 UART 行为均未在真实板卡上
  复测；H1–H8 是按历史记录固化的约束，不是本次实测结论
- 重建设想是把「一次能跑通的快照」先固化成可复现的仓库（治理文件、CI、
  自检、备份），再往上加功能
- 已知缺口：固件与 PC 工具仍在并行开发中；缺 Vivado 工程文件（只保留
  `fpga/build_min.tcl` 脚本化构建）

路线图（第二轮）：FFT / BODE / THD / 自动校准 / SD 卡记录 / 自启动镜像。
