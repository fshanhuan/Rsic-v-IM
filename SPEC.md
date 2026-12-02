# SPEC v1 —— 所有交付物必须遵守的接口约定

> 这是本次「5 天并行计划」的唯一接口契约。**任何交付物与本文冲突，以本文为准**；
> 本文未覆盖的细节，按 11-22 仓既有风格处理（`docs/_legacy_11-22/` 是那版的原文）。

---

## 0. 现状与硬边界

- **工程根**：`D:\work\ees331_scope2`（已 `git init`，基线是 11-22 快照：`rtl/ board/ sim/ sw/ tools/ syn/ teach/` + `docs/_legacy_11-22/`）。
- **启动方式（已决策）**：串口/JTAG 下载 —— `rst -system` → `fpga -file` → `dow` → `con`。**不做** SD / QSPI / PCAP 自启动，不写 FSBL/bootgen。
- **产品形态**：PC 伴随式台架仪器。板上只负责采、触发、算；PC 负责显示、导出、历史。
- **目标性能**：单通道，`fclk/312` 采样，一帧 ≤1024 点，115200 下预览 20–30 fps。
- **硬件事实（代码不得违背）**：

| # | 事实 | 后果 |
|---|---|---|
| H1 | JTAG 启动 `fclk = 36,111,110 Hz`，`fs = fclk/312 = 115,740` Sa/s（4 分频 × 3 通道 × 26 周期）。**2026-11-29 上板实测修正**：真板 `FCLK0 = 0x0100_0121`（`DIVISOR0=33`、`SRCSEL=IO PLL`）实测 `fclk = 36,324,338 Hz`、`fs = 116,424 Sa/s`；`36,111,110` 是丢失项目的旧实测值，两者差 0.7%。**公式 `fs = fclk/312` 不变**，且已由 `Δidx42/Δidx40 = 312.00`（`PLCLK fps100=31200`）在线验证 | 一切频率换算按此式；写死常量要带注释。`STAT fclk=` 与 `PLCLK fclk_m=` 现在是**实测值**，常量只在没有 `idx42` 的老位流上兜底 |
| H2 | PS UART1 **收方向坏死**（空跑 71,000 假字节/秒） | 命令走 **JTAG 邮箱**（`g_jtag_line[64]/len/req`）或 PL UART；**回复**照旧走 UART1 TX（COM13） |
| H3 | `ADC_CTL`(idx38 / 字节地址 `0x98`) **绝不能写 `0x2`** | 会顺手关掉 ADC；清溢出用 `0x3`，块门控 `| (blk<<3)` |
| H4 | `REC_DDS`(idx51) 非 0 时硬件接管 DAC，MMIO 写无效 | 软件控制 DAC 前必须先写 `0` |
| H5 | `REC_CH`(idx39) **没有读回通路**（读恒 0） | 通道状态用软件影子，不读寄存器 |
| H6 | `dac_byte_eff`(idx58) 在 PS 变体里硬接 `8'hFF` | 不可作为 DAC 回读判据 |
| H7 | OCM 链接区 `0x0..0x2E000`（188,416 B），历史余量 1,304 B | 固件预算 ≤180 KB，全局量先算再加 |
| H8 | 开机标志不能放 `.bss`，用 OCM 固定地址 `0x1FFF0` | 一次性、读完清零 |
| H9 | **UART1 参考时钟 = 86.4 MHz（`ps7_init` 之后实测）** ⇒ `BAUDGEN=124, BAUDDIV=6` = 115200 | 旧假设 62.5 MHz（BAUDGEN=89）给出 ~160 kbaud，PC 端 **0 字节**；不跑 `ps7_init` 时时钟档不同，v1 流程一律带 `ps7_init` |
| H10 | **`proc_sys_reset.dcm_locked` 必须显式钉 1** | 悬空=0 ⇒ `peripheral_aresetn` 永不释放 ⇒ PS 读 AXI-Lite **挂死**（不是 abort，是不返回）；表现为"串口一个字都没有、PC 停在 main" |
| H11 | JTAG 下载流程必须含 `ps7_init` + `ps7_post_config` | `rst -system` 后不跑 `ps7_init`：MIO48/49 不复用成 UART（FIFO 有数据、引脚无波形）；不跑 `post_config`：PL 重配后 level shifter 关着 |

---

## 1. 目录归属（谁写哪里，不要越界）

| 路径 | 内容 | 归属 |
|---|---|---|
| `LICENSE` `NOTICE` `THIRD_PARTY.md` `LICENSES/` `.github/workflows/ci.yml` `CONTRIBUTING.md` `scripts/` | 仓库治理 | S1 |
| `docs/寄存器表_v1.md` `board/rec_mmio.sv`（裁剪版） `board/rec_mmio_11-22.sv`（原文件留档） | C1 | S2 |
| `sw/ps/scope_v1.c` `sw/ps/scope_v1.h` `sw/ps/link_ps_v1.ld` `sw/build_v1.sh` | C4/C5 | S3 |
| `tools/scope_serial.py` `tools/board_flash.py` | D2/D3 | S4 |
| `diag/accept.py` `diag/reset_state.py` `diag/chk_timing.py` | F1/F2 | S5 |
| `docs/协议_v1.md` `docs/决策_启动路径.md` `fpga/build_min.tcl` | D1/B1' | S6 |
| `README.md` | 入口 | S1 |

---

## 2. MMIO 寄存器约定

- 编址：`addr = base + idx*4`。`base` 由 BD 决定（旧 `0x4004_0000`，新 BD `0x4001_0000`）——**代码里不得硬编码 base**，一律用宏。
- **v1 保留原 idx 编号，不重新编号**（旧的 30+ 条命令、文档、肌肉记忆都按这套号）。
- ⚠ **`idx 0–15` 是 `rtl/soc_map.sv` 的私有区**（`0=TXDATA / 2=RXDATA / 5=BOOTREQ` …），
  `board_top.sv:307` 只把 `idx>=16` 转发给 `rec_mmio`。**新寄存器一律 ≥16**，否则写 GCTL 会把字节发到串口 TX、写 MAGIC 会触发重新引导。
- ⚠ **`idx22` / `idx51` 在 11-22 版里分别是 `I2C_A_TX` / `TEXT_PUT`**（I2C 与文本层在 v1 已整体删除），
  v1 把它们**重新分配**为 `AWG_CFG` / `REC_DDS`。v2.1 起 RTL 已译码这两个号
  （`board/awg_dds.sv`），`AWG <hz>` 真的能出波形；但两者仍然**只写**（读回 0），
  固件留影子。老位流（如 `artifacts/core_c4`）上写它们等于写进空气 ——
  `AWG` 仍回 OK（回包里带 `inc/div/f/mode`），"位流有没有 AWG"由 `BODE` 探测后回 501。
- v1 新增寄存器（原版空闲号）：`47=PRE_DEPTH / 48=RATE_DIV / 49=FRAME_NS / 50=GCTL / 52=MAGIC(0x53434F50 "SCOP") / 53=VER`；
  `54=FRAME_ST` **留号未用**（分配口令里留的"帧状态"，CSV 没有这一行、固件不读不写，
  协议**不依赖**它：`STAT ovf` 走 36、触发帧标记走 44/45）；诊断用的 `58=ADC_PAIR`。
- 权威编号以 `docs/寄存器表_v1.csv` 为准（由 RTL 反推、逐行可指到 SV 行号）。
- v1 必须保留的 16 个功能（具体 idx 以 `board/rec_mmio_11-22.sv` 反推为准，**但不得改号**）：

| 功能 | 已知编号 | 读/写 | 备注 |
|---|---|---|---|
| ADC 控制 | idx38 (`0x98`) | W/部分R | `en/clr/blk`，见 H3 |
| ADC 计数 | idx40 | R | 32 位，回绕 ≈10.25 h @ 116,424 Sa/s（实测；名义 115,740 时 10.3 h） |
| ADC 数据 | idx35 | R | **只是 peek**，弹出需写 idx38 bit2（历史上踩过） |
| 通道选择 | idx39 | W | 无读回（H5） |
| DAC 硬件 DDS 增量 | idx51 | W | 非 0 硬件接管（H4） |
| 波形发生器 | idx22 | W/R | 幅度/偏置/分频/占空比/形状 |
| DAC 字节回读 | idx58 | R | PS 变体恒 `0xFF`（H6） |
| IROM 写窗口 | idx60–63 | W | RV32 程序热加载 |
| 触发 | 44 (ctl) / 45 (st) / 46 (cnt) | W/R | `trg_en/edge/lvl/width` |
| 预触发深度 | idx47 | W/R | 0..1023（v1 RTL 未接 → 软件影子） |
| 采样率分频 | idx48 | W/R | 默认 1 → `fs=fclk/312`（v1 RTL 未接 → 软件抽取） |
| 帧长 | idx49 | W/R | ≤1024（v1 RTL 未接 → 影子） |
| 全局控制 | idx50 | W/R | `run/stop/reset/arm`（v1 RTL 未接 → 影子） |
| 版本/魔术 | idx52 / idx53 | R | 必须能读出 `fw_ver/bit_build/xdc_ver` 三件套（idx52 魔术被 `PLCHK` 复用） |

寄存器表的每一行必须有：`idx / 偏移 / 读语义 / 写语义 / 复位值 / 是否有读回 / 副作用`。

---

## 3. 命令集（v1 **16 条** → v2.0 **18 条** → v2.1 **19 条** → v2.2 **21 条**；增补契约见 `docs/SPEC_v2_增量.md` §2）

格式：`<CMD> [args]`，ASCII，`\n` 结尾，**≤64 字节**。回复以 `# ` 开头；出错 `# ERR <code> <msg>`。

| 命令 | 语义 | 回复示例 |
|---|---|---|
| `HELP` | 命令表自文档化 | `# HELP ...` 每行一条（v2.2：21 条 + 3 别名） |
| `VER` | 三件套配对 | `# VER fw=0.1.0 bit=b0 xdc=v1` |
| `STAT` | 全部状态 | `# STAT fclk=36111110 fshw=115740 fs=115740 rate=1 ns=1024 ch=0 trg=0 lvl=2048 cnt=... ovf=0 run=1 env=0 fmt=0 dbg=0x.../... duty=0 gap=0 alm=0 almn=0 pst=0 cnt64h=0 cnt64l=... blk=0` |
| `PLCHK` | PL 与采集链自检（2026-11-29 新增） | `# PLCHK id=0x53434f50 ver=0x00010001 ok=1 cnt=... st=0x... lvl=...`；失败 `# ERR 500 pl_not_ready id=0x...` |
| `PLCLK` | 只读 SLCR 的 FCLK0/LVL/RST 诊断 | `# PLCLK clk=0x01000121 act=1 div0=33 div1=1 sel=0 lvl=0x0000000f rst=0x00000000`；`act=0` 时行尾追加 ` warn=clkoff` |
| `RATE <1..256>` | 采样率分频 | `# OK RATE 2 fs=57870` |
| `NS <16..1024>` | 每帧点数 | `# OK NS 1024` |
| `ENV <0\|1>` | 预览包络（256 值 MIN-MAX） | `# OK ENV 1` |
| `CH <0\|1\|2>` | 通道 | `# OK CH 1` |
| `LVL <0..4095>` | 触发电平（v2.0 可带 `[margin] [0\|1]` 配越界报警） | `# OK LVL 2048` / `# OK LVL 2557 margin=64 en=1` |
| `TRG <0\|1>`（别名 `EDGE <R\|F>`） | 触发开关/边沿 | `# OK TRG 1` / `# OK EDGE R` |
| `CAP` | 取一帧（当前档） | 数据帧（见 §4） |
| `MEAS` | 窗内测量（一帧 min/max/vpp/mean，v2.0） | `# MEAS min=100 max=900 vpp=800 mean=500 cnt=1024 frames=1` |
| `FFT [N]` | 帧内定点频谱（N=128/256/512/1024，v2.0） | `# FFT n=1024 fs=116424 bin=64 f=7277 mag=256610 dc=4865 thd=1` |
| `PRE <n>` | 预触发 n 帧（n≤8） | 连续数据帧 |
| `PROD <0\|1\|2>`（别名 `STOP`） | 连续出帧；2 = 触发门控 + **块门控**（`idx38.bit3`，v2.1） | `# OK PROD 2` / `# OK STOP`；块门控生效时 `STAT blk=1` |
| `DAC <0..255>` | 软件写 DAC（先清 idx22.en + idx51，两条都交还 DDS） | `# OK DAC 128 dds=0` |
| `AWG <hz> [amp] [off] [shape]`（`AWG 0` 关） | 硬件波形发生器（v2.1：`idx22`/`idx51` 已译码；shape = 0/1/2/3 或 sin/tri/sq/saw） | `# OK AWG hz=1000 f=1000 div=15 inc=0x0232e872 shape=1 amp=128 off=128 mode=fine` / `# OK AWG off` |
| `BODE [points]` | 扫频幅频/相频（**4..256** 点，缺省 12；v2.1 起，依赖 AWG）；`a=` 为**时域峰峰值**（12 位码），`re/im` 为 128 点 FFT。v1.2.0 起点数到 256（命令占住约 9.4 s，逐点喂狗）；v1.3.0 起另有 `BODE <n> auto`（PL 自主扫，立刻返回，只出 `a=`） | 三行：`# BODE n=12 f=100,…,19953 a=…` / `# BODE re=… im=…` / `# BODE done=1` |

> 计数口径：命令表 **v1 = 16 条，v2.0 = 18 条，v2.1 = 19 条，v2.2 = 21 条**
> （`= 固件 CMDS[]` 的正式命令数，`HELP` 逐条打出来）。
> v2.0 在 **`CAP` 之后**追加 `MEAS`（第 17 条）与 `FFT`（第 18 条）；v2.1 在**末尾**追加
> `BODE`（第 19 条，紧跟 `AWG`）；v2.2 追加 `RVLOAD`（第 20 条）与 `FEATX`（第 21 条），
> **契约上限 21 条已满**（`docs/SPEC_v2_增量.md` §2）。v2.2 只改语义、不加命令：
> `CH` 从"只写影子"变成**真的切通道**并回读自证；`STAT` 尾部追加 `rv/plseq/featver` 与 `pux/puxe/puxr`。
> v1 的 16 条**名字、顺序、参数、回包原文一个都没动**；条数/字段的权威契约是
> `docs/SPEC_v2_增量.md`（§2 命令、§1 STAT 尾字段），字节级细节见 `docs/协议_v1.md` §2.5。
> `STOP` / `EDGE` / `FMT` 是 `ALIASES[]` 里的**别名**（分派到 `PROD` / `TRG` / `ENV`），
> 不占名额；`HELP` 会额外打 3 行 `# HELP STOP (alias of PROD)` 这样。
>
> `PLCLK` 已裁定为**v1 的第 16 条正式命令**（2026-11-29 裁决；v2.0 在它前面追加
> `MEAS`/`FFT`、v2.1 在末尾追加 `BODE`，PLCLK 的编号/语义/回包都不变，全仓仍按
> "PLCLK = 第 16 条"记）：
> 它只读 PS 私有 SLCR 的 `FPGA0_CLK_CTRL` / `LVL_SHFTR_EN` / `FPGA_RST_CTRL`，不走 MMIO、
> 不碰 AXI，所以 AXI 挂死时也能回；`act=0` 时行尾追加 ` warn=clkoff`。
>
> `STAT`：前 11 个字段（`fclk/fshw/fs/rate/ns/ch/trg/lvl/cnt/ovf/run`）顺序冻结；
> **`fshw` 是实测值**（读 idx40 两次、200 ms 窗口，FIFO 满时计数会停所以先抽干），
> `fs` 仍是理论值 `fclk/312/rate`；末尾追加固件档位 `env`/`fmt` 与可选的 `fsbad`（偏差 >2% 时出现）/`dbg`。
> **v2.0 再在 `dbg` 之后固定追加七个字段**（顺序冻结、整段原子打印）：
> ` duty=<pct> gap=<ms> alm=<0|1> almn=<n> pst=<n> cnt64h=<h> cnt64l=<l>`
> （定义见 `docs/SPEC_v2_增量.md` §1 与 `docs/协议_v1.md` §2.5 的字段表；`cnt64l` 必须与本行 `cnt=` 逐位相等）。
> **v2.1 再在最末尾追加 ` blk=<0|1>`**（块门控影子，判据 #2）：只追加、前七个顺序不动。
> 字节级细节见 `docs/协议_v1.md` §2.5。

**v1 不允许**出现的命令：`THD` `CAL` `AUTOCAL` `WIFI` `SD*` `RVLOAD`（第二轮其他阶段再加）。
**v2.1 白名单**：`MEAS`/`FFT`（v2.0）与 `BODE`（v2.1）已解禁；`AWG` 从"回 501"改为真实现。
**v2.2**：`RVLOAD`/`FEATX` 已落地 ⇒ 命令表 **21 条 = 契约上限**，不再有"待加命令"；
仍不允许的只剩黑名单那一族（`THD` `CAL` `AUTOCAL` `WIFI` `SD*`）。

---

## 4. 串口协议 v1（三档，同一物理链路）

1. **文本档**：命令与回复（§3）。115200 8N1。
2. **CSV 档**（给 Serial Studio / 演示）：
   `CAP <seq> <n> v0,v1,...,v{n-1}\n`，值域 `0..4095` 十进制。
3. **二进制档**（全速）：

```
A5 5A | ver(1)=0x01 | seq(4, LE) | ns(2, LE) | ch(1) | flags(1) | payload(ns*2, LE) | crc16(2, LE)
flags: bit0 = 包络(MIN-MAX 交错)  bit1 = 触发帧  bit2 = 溢出
crc16: CCITT-FALSE, init 0xFFFF, poly 0x1021，从 ver 到 payload 末尾
```

- **包络档（预览）**：`ENV 1` 后**每帧固定 256 个值 = 128 对 (min,max) = 512 B payload**，
  即帧头 `ns=256`、`flags.bit0=1`；抽取比 = `FRAME_NS / 256`（每**值**覆盖多少原始点：
  `FRAME_NS=1024` 时每 4 点出 1 个值、每 8 点出一对）。
  512 B payload + 13 B 头尾 = **525 B ≈ 45.6 ms @115200 → 约 21.9 fps**（链路是天花板）。
  **包络点数与 `NS` 解耦**，`NS` 只决定抽取比。
  （**每值 2 字节 LE，12 位原值不压缩**：256 个 LE16 = 512 B；`flags.bit0=1` 只表示
  "值是交错 (min,max) 对、对数 = `ns/2`"，**不改变宽度** —— payload 恒为 `ns*2` 字节。
  旧文"bit0=1 ⇒ 每值 1 字节 / 256 B"的口径已作废。）
- **全速档**：`ENV 0` + `NS 1024`（2048 B ≈ 200 ms/帧），只在导出/分析时用。

---

## 5. 代码约定

- **Python**：3.9+ 语法；UTF-8；**模块加载时不得 import Qt / 打开串口**（全部延迟到 `main()`）；每个脚本必须支持 `--selftest`（无硬件、无界面、返回码 0/1）。
- **C**：C99；**不用 malloc**；静态分配；单文件 ≤2000 行；命令用 `struct {name, argc, help, fn}` 表驱动；不得出现 `#include <string.h>` 之外的动态分配。
- **SystemVerilog**：SV-2012，`default_nettype none`，与 11-22 风格一致（`always_ff`/`logic`/同步复位）。
  ⚠ **端口必须写 `input wire logic`**：`default_nettype none` + `input logic` 会被 Vivado 判 `VRFC 10-1103`（本机实测 20 条）。
- **PowerShell**：**必须纯 ASCII**（PS 5.1 按 ANSI 读脚本，中文会炸）。
- **文件头 SPDX**（三行内）：
  - `rtl/ board/ fpga/ sw/` → `SPDX-License-Identifier: Apache-2.0`
  - `tools/ diag/ scripts/` → `SPDX-License-Identifier: MIT`
  - `docs/` → 文末一句 `License: CC BY 4.0`

---

## 6. 验收（每个交付物自带，不依赖板子）

| 交付物 | 自检命令 | 通过标准 |
|---|---|---|
| `board/rec_mmio.sv` | `iverilog -g2012 -o nul board/rec_mmio.sv`（或 `xvlog`） | 0 error |
| `sw/ps/scope_v1.c` | `arm-none-eabi-gcc -fsyntax-only -I sw/ps ...` | 0 error、0 warning |
| `tools/scope_serial.py` | `python tools/scope_serial.py --selftest` | 退出码 0 |
| `tools/board_flash.py` | `python tools/board_flash.py --dry` | 打印完整命令序列、退出码 0 |
| `diag/accept.py` | `python diag/accept.py --selftest` | 22 项判据全部可执行 + PLCHK 前置，退出码 0 |
| `diag/chk_timing.py` | `python diag/chk_timing.py --selftest` | 用假报表跑通、退出码 0 |
| `fpga/build_min.tcl` | 语法走查（无 Vivado 时）+ `vivado -mode batch -source` 可跑 | 生成位流 |

> 本机 Python 用 `C:\Users\14000\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe`
> （`python` 命令是 Store 别名，不要用）。iverilog 在 `D:\eda_tools\iverilog\bin\iverilog.exe`。

---

## 7. 沟通纪律

- 只写 §1 里属于你的文件；不要改别人的文件、不要改 `docs/_legacy_11-22/`。
- 交付时报告：写了哪些文件、自检命令与结果、已知未完成项。
- 不确定的技术细节，**照 11-22 仓的实现**（`docs/_legacy_11-22/` + `board/` + `sw/`），不要臆造寄存器语义。
