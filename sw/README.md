# 固件 v1（PS 侧，Cortex-A9 裸机）

> `SPDX-License-Identifier: Apache-2.0`
> 单文件、无 malloc、表驱动、≤2000 行的示波器/记录仪固件。
> **命令从 JTAG 邮箱进，数据从 UART1 TX 出**（PS UART1 收方向坏死，SPEC H2）。

---

## 0. 一句话架构

```
   PC (xsdb / tools/scope_serial.py)         板子
   ┌──────────────────────┐          ┌──────────────────────────────┐
   │ 写 g_jtag_line[64]   │  JTAG    │ scope_v1.c                   │
   │ 写 g_jtag_len        │ ───────► │  poll_cmd() → 命令表(14 条)  │
   │ 写 g_jtag_req = 1    │          │      │                       │
   └──────────────────────┘          │      ├─ MMIO → PL (0x4001_0000)
                                     │      └─ UART1 TX ────────────┼──► COM13 115200
                                     └──────────────────────────────┘
```

- **只有 TX**：`uart_init()` 只开 TXEN；RX FIFO 一个字节都不读（H2）。
- **fs 不写死**：`fs = fclk / 312 / rate`，`fclk = 36,111,110 Hz`（JTAG 启动，H1）
  ⇒ `fshw = 115,740 Sa/s`。换 BD 只改 `SCOPE_FCLK_HZ` 一个宏。
- **寄存器号唯一来源**：`sw/ps/scope_v1.h`，逐个抄自 `docs/寄存器表_v1.csv`。

## 1. 文件清单

| 文件 | 作用 | 行数 |
|---|---|---|
| `sw/ps/scope_v1.h` | 寄存器 idx / OCM 地址 / 帧格式 / fs 换算 / 错误码（**唯一常量表**） | 316 |
| `sw/ps/scope_v1.c` | 固件本体 + `#ifdef SCOPE_HOST_TEST` 的自测 main | 1623 |
| `sw/ps/link_ps_v1.ld` | 链接区 `0x0..0x2E000`，栈 6 KB + IRQ 栈 2 KB，开机标志 `0x1FFF0` | 110 |
| `sw/build_v1.sh` | 一条命令编译（`ARM_GCC` 可覆盖） | 117 |
| `sw/ps/start_ps_sd.S` | **复用**（只读）：0x0 的异常向量表 + 入口；固件提供它要的 `port_fault()` | — |

写这 5 个文件之外**没有改动任何已有文件**。

---

## 2. 编译

### 2.1 工具链

xPack GNU Arm Embedded GCC 15.2.1：

```
D:\tools\arm-none-eabi\bin\arm-none-eabi-gcc.exe
```

脚本里**没有写死**，可用环境变量覆盖（换机器/换版本用）：

```sh
ARM_GCC=/opt/gcc-arm/bin/arm-none-eabi-gcc bash sw/build_v1.sh
```

### 2.2 一条命令

```sh
bash sw/build_v1.sh            # 语法检查 + 编译 + 链接 + size（默认）
bash sw/build_v1.sh syntax     # 只做 -fsyntax-only -Wall -Wextra
bash sw/build_v1.sh host       # 编 + 跑 host 自测（不需要板子/ARM 工具链）
bash sw/build_v1.sh clean      # 删 sw/build/v1
```

产物：`sw/build/v1/scope_v1.elf` / `.bin` / `.map`，末尾自动打 `arm-none-eabi-size`。

**本机（Windows，没有 Git Bash）**：`bash` 只有 WSL，而 WSL **驱动不了 Windows 版
gcc**（实测报 `fatal error: cannot execute 'cc1': CreateProcess`，是 WSL interop
的已知限制，不是脚本问题）。所以在 PowerShell 里用下面这段，效果与脚本完全一致：

```powershell
$g = 'D:\tools\arm-none-eabi\bin\arm-none-eabi-gcc.exe'
$b = 'D:\tools\arm-none-eabi\bin'
$c = '-std=c99','-Os','-g','-mcpu=cortex-a9','-marm','-mfloat-abi=soft',
     '-mno-unaligned-access','-ffreestanding','-fno-builtin','-fno-common',
     '-fno-stack-protector','-ffunction-sections','-fdata-sections',
     '-Wall','-Wextra','-Wshadow','-Isw/ps','-Isw/ps/port'
New-Item -ItemType Directory -Force -Path sw\build\v1 | Out-Null
& $g @c -c sw/ps/scope_v1.c -o sw/build/v1/scope_v1.o
& $g -mcpu=cortex-a9 -marm -mfloat-abi=soft -c sw/ps/start_ps_sd.S -o sw/build/v1/start_ps_sd.o
& $g -mcpu=cortex-a9 -marm -mfloat-abi=soft -nostdlib '-Wl,--gc-sections' `
    '-Wl,-Map,sw/build/v1/scope_v1.map' '-Wl,--print-memory-usage' `
    -T sw/ps/link_ps_v1.ld sw/build/v1/start_ps_sd.o sw/build/v1/scope_v1.o `
    -o sw/build/v1/scope_v1.elf -lgcc
& "$b\arm-none-eabi-objcopy.exe" -O binary sw/build/v1/scope_v1.elf sw/build/v1/scope_v1.bin
& "$b\arm-none-eabi-size.exe" sw/build/v1/scope_v1.elf
```

> 链接时若看到 `has a LOAD segment with RWX permissions`，**是正常的**：裸机单段
> 映射，没有 OS 加载器；`dow` 按 ELF 段写入，不受影响。

### 2.3 预期结果（本机实测）

```
   text	   data	    bss	    dec	    hex	filename
  10000	     72	  14504	  24576	   6000	sw/build/v1/scope_v1.elf
```

`size -A` 明细：`.text 7504 / .rodata 2496 / .data 72 / .bss 2760 / .stack 6144 /
.irq_stack 2048`，`.sd_buf` 预留 106,480 B（`0x6000..0x1FFF0`），开机标志 `0x1FFF0`。

`.data` 只有 72 B —— 正好是 JTAG 邮箱三件套（64 + 4 + 4）。

---

## 3. 烧写

### 3.1 标准路径

```powershell
python tools\board_flash.py --bit <位流.bit> --elf sw\build\v1\scope_v1.elf --com COM13
```

它做的事（四步，顺序不能变）：`rst -system` → `fpga -file <bit>` → `dow <elf>` → `con`，
然后等 UART 上的 banner（默认正则 `READY|SCOPE|HELLO`）。

### 3.2 手动（xsdb）

```tcl
connect
targets -set -filter {name =~ "*Cortex-A9 MPCore #0*"}
rst -system
fpga -file D:/path/to/board_top_ps_rec.bit
dow D:/work/ees331_scope2/sw/build/v1/scope_v1.elf
con
```

### 3.3 期望的 banner（COM13，115200 8N1）

```
# BOOT scope_v1 fw=0.1.0 bit=b0 xdc=v1
# PL lvl=0x0000000f rst=0x00000000 fclk0_act=1 mmio_magic=0x53434f50 pl_ver=0x00010001
# BOOT cold
# MB line=0x00002718 len=0x00002714 req=0x00002710
# READY fshw=115740 ns=1024 (cmd via JTAG mailbox g_jtag_line/len/req)
```

- `mmio_magic` 不是 `0x53434f50` ⇒ 位流不是 v1（或 `SYS_ID`(idx52) 没实现）。
- `fclk0_act=0` ⇒ BD 没开 FCLK0，PL 不跑，后面读 MMIO 一定异常。
- **`# MB ...` 这行的地址每次编译都可能变**，PC 侧别写死：banner 读，或
  `arm-none-eabi-nm sw/build/v1/scope_v1.elf | findstr g_jtag`。

---

## 4. 发一条命令

邮箱协议（三个符号都是 `volatile`、非 `static`、固定在 `.data.mailbox`）：

1. 把命令文本写进 `g_jtag_line[]`（**不含**结尾 `\0`）；
2. 写 `g_jtag_len` = 字节数（1..63）；
3. 写 `g_jtag_req = 1` ← **最后这一步才是投递**。

`xsdb` 例子（地址取上面 banner 的值；`mwr` 一次写一个 32 位字，小端）：

```tcl
# "STAT" = 53 54 41 54 -> 0x54415453
mwr -force 0x00002718 0x54415453
mwr -force 0x00002714 4
mwr -force 0x00002710 1
```

"RATE 2"（6 字节 `52 41 54 45 20 32`）分两个字写：`0x45415452`、`0x00003220`，len=6。

更省事的办法是 `python tools\scope_serial.py --real --com COM13`（它按 SPEC 的三档
协议收帧；邮箱地址从 banner 里读）。

**注意**：处理期间固件会先把 `g_jtag_req` 清 0，再把 `g_jtag_len` 清 0；所以
**一条命令处理完再投下一条**（发数据时一条 `CAP` 可能占用串口 100~200 ms）。

---

## 5. 命令表（14 条 + 3 个别名）

| 命令 | 参数 | 语义 | 回复 |
|---|---|---|---|
| `HELP` | — | 命令表自文档化（含别名） | `# HELP <name> <help>` 每行一条 |
| `VER` | — | 三件套配对 | `# VER fw=0.1.0 bit=b0 xdc=v1` |
| `STAT` | — | 全部状态一行 | 见下 |
| `RATE` | `1..256` | 采样率分频，写 idx48 | `# OK RATE 2 fs=57870` |
| `NS` | `16..1024` | 每帧点数，写 idx49 | `# OK NS 1024` |
| `ENV` | `0\|1` | 预览包络（128 对 MIN/MAX） | `# OK ENV 1` |
| `CH` | `0\|1\|2` | 通道，写 idx39 | `# OK CH 1` |
| `LVL` | `0..4095` | 触发电平，写 idx43 | `# OK LVL 2048` |
| `TRG` | `[0\|1] [R\|F]` | 触发开关 / 边沿，写 idx44 | `# OK TRG 1 edge=F` |
| `CAP` | — | 取一帧（当前档） | 数据帧（CSV 或二进制） |
| `PRE` | `1..8` | 连发 n 帧 | n 个数据帧 |
| `PROD` | `0\|1\|2` | 连续出帧（0=停，2=只发触发帧） | `# OK PROD 1` |
| `DAC` | `0..255` | 先清 idx51 再写 idx34（H4） | `# OK DAC 128 dds=0` |
| `AWG` | `<hz> [amp] [off]` | **v1 未实现** | `# ERR 501 not_impl (AWG_CFG idx22 has no RTL in v1)` |
| `STOP` | — | 别名 = `PROD 0` | `# OK STOP` |
| `EDGE` | `R\|F` | 别名 = 只改边沿 | `# OK EDGE R` |
| `FMT` | `0\|1` | 别名：输出档 CSV(0) / 二进制(1) | `# OK FMT 1` |

`STAT` 一行（字段顺序固定，`fs` 实时算）：

```
# STAT fclk=36111110 fshw=115740 fs=115740 rate=1 ns=1024 ch=0 trg=0 lvl=2048 cnt=123456 ovf=0 run=1 env=0 fmt=0
```

> 前 11 个字段是 SPEC §3 要求的；末尾 `env=`/`fmt=` 是本固件的档位状态（按名字取，
> 不影响按字段位置解析前 11 个）。所有配置字段**来自软件影子**（H5：34/38/39/43/44
> 没有读回通路），只有 `cnt`(idx40) 与 `ovf`(idx36) 是真读回来的。

错误一律 `# ERR <code> <msg>`：`400` 参数越界、`405` 参数个数、`404` 没这条命令、
`409` 状态不对、`500` 硬件、`501` 未实现、`503` 等 FIFO 超时。

---

## 6. 输出两档

- **CSV 档**（`FMT 0`，默认）：`CAP <seq> <n> v0,v1,...,v{n-1}\n`，值域 0..4095。
  这一档**不带 `# ` 前缀**（SPEC §4 就是这么定的），方便直接喂 Serial Studio。
- **二进制档**（`FMT 1`）：

```
A5 5A | ver(1)=1 | seq(4 LE) | ns(2 LE) | ch(1) | flags(1) | payload(ns*2 LE) | crc16(2 LE)
flags: bit0 包络 / bit1 触发帧 / bit2 溢出
crc16: CCITT-FALSE, init 0xFFFF, poly 0x1021，覆盖 ver..payload
```

**包络帧的 ns 是 256**（=128 对 MIN/MAX 交错的 u16，payload 512 字节）。原因是
SPEC §4 里"256 对"和"512 字节"不能同时成立（12 位下 256 对 = 1024 字节），
`tools/protocol.py` 按"payload 恒为 ns 个 LE16"解析、两种都收。这里选 **512 字节**，
因为 512+13 B @115200 ≈ 45 ms ⇒ **22 fps**，正好是预览档 20–30 fps 的目标；
要改成 256 对（1024 B，约 11 fps）只需把 `SCOPE_ENV_PAIRS` 改成 256。

---

## 7. 常见错误

| 症状 | 根因 | 处理 |
|---|---|---|
| 串口**一个字节都没有** | ① `con` 没执行/程序没跑；② ps7_init 没跑，MIO/时钟没配 | 重走 `rst -system → fpga → dow → con`；或用 `-DSCOPE_UART_FULL_BRINGUP` 重编（照抄 `uart_beacon.c` 的 SLCR 序列） |
| 串口**全是乱码** | UART 时钟不是 62.5 MHz（ps7_init 按 86.4 MHz 算 ⇒ 129,600） | 用 `uart_beacon.c` 扫波特率反推时钟，再改 `SCOPE_UART_BAUDGEN`（115200 = 62.5e6/(6×(89+1))） |
| `# FAULT type=3 ... DFAR=0x400100xx` | PL 没配好：位流没烧 / `LVL_SHFTR_EN=0` / `RST_FPGA` 没释放 ⇒ AXI 从端不应答 | 确认烧的是记录仪位流；看 banner `lvl=0x…f`；`.bit` **只配 PL、不配 PS** |
| `# WARN fclk0 off` | BD 里 FCLK0 没使能 | 改 BD/ps7_init；固件**故意不写** `FPGA0_CLK_CTRL`（改了 fclk 就不是 H1，fs 全错） |
| `# WARN mmio magic mismatch` | 位流不是 v1，或 `SYS_ID`(idx52) 没实现 | 换位流；或先用 `STAT`/`CAP` 确认数据在动 |
| `# ERR 503 fifo_timeout`（CAP 一个样本都取不到） | ADC 没在采样：PL 采样器没使能，或**有人往 idx38 写了 0x2** 把 en 关掉了（H3） | 固件每帧都写安全值 `0x3`（en=1 + 清溢出）；检查 PL 端 `en` 连线（11-22 漏过 `.en` 一根线） |
| 写了命令**毫无反应** | ① 邮箱地址过期（每次编译都变）；② 只写了 line 没写 `req`；③ `len=0` | 从 banner 的 `# MB` 行取地址；顺序必须是 line → len → **req** |
| 上电后每 2 s 重启一次 | 看门狗（节拍健康 3 s 后武装，超时 2 s） | 正常情况下说明主循环真的卡住了；排查可用 `-DSCOPE_WDT_EN=0` 重编 |
| 链接报 `SD buffer below 16 KB` | 固件超了 OCM 预算（代码/数据涨太多） | 看 `size -A`，瘦身；别去改断言 |
| 链接报 `sections grew into/past the boot flag` | 段长大到压到 `0x1FFF0` | 同上；这个断言就是防"偶发开机异常"的 |
| 链接 warn `RWX permissions` | 裸机单段映射 | 可忽略 |
| `CAP` 回来的点数与 `NS` 不一致 | FIFO 没跟上（短帧） | 看一眼 `STAT cnt=` 是否在涨；`ovf=1` 说明溢出过 |

---

## 8. OCM 预算（实测）

| 区段 | 大小 | 备注 |
|---|---|---|
| `.text` | 7,504 B | `-Os` |
| `.rodata` | 2,496 B | 常量 + 14 条命令的 help |
| `.data` | 72 B | **JTAG 邮箱三件套**（64+4+4） |
| `.bss` | 2,760 B | 一帧样本 2 KB + 包络 512 B + 影子状态 |
| `.stack` | 6,144 B | 向下增长，`_stack_top` |
| `.irq_stack` | 2,048 B | `_irq_stack_top` |
| `.sd_buf`（NOLOAD） | 106,480 B | `0x6000..0x1FFF0`，v1 不用，留给第二轮 |
| 开机标志 `0x1FFF0` | 8 B | **不归任何段**（H8），读完清零 |

链接区 `0x0..0x2E000`（188,416 B），余量 ≈ 60 KB。历史版本 490 KB / 余量 1,304 B。

---

## 9. v1 的边界（说清楚，不假装）

- **AWG 未实现**：`idx22 AWG_CFG` 的编码已经定（shape/en/div/amp/offset/duty），
  但 CSV 标 `[todo] NO RTL YET` —— v1 位流里没有这个发生器，所以命令返回
  `# ERR 501`，不写寄存器、也不回 OK。
- **`REC_DDS`(idx51) 同样没有 RTL**：`DAC` 命令照 H4 先写 0 再写 idx34，写 0 无害。
- **`CH` 只记影子**：当前 `board_top_ps_rec.sv` 把 XADC 通道硬接成 `0x00`（片内温度），
  写 idx39 不会改变采样通道；且 idx39 本身没有读回（H5）。
- **`TRIG_PRE`(idx47) 不参与取数**：硬件触发定位还没做；`PRE n` 的语义是"连发 n 帧"。
- **`RATE`/`NS`/`GCTL` 写下去在 v1 位流里可能被忽略**（CSV 标 todo）：软件影子
  照常生效（`STAT` 显示的就是影子），只是 PL 还不跟着变。**这不是 bug，是 RTL 未落地。**
- **不做**：BODE/FFT/THD/CAL/AUTOCAL/WIFI/SD/RVLOAD（SPEC §3 明令第二轮）。

---

## 10. 自检

```sh
# 1) 主机自测（不需要板子，也不需要 ARM 工具链）：44 项断言
bash sw/build_v1.sh host          # 期望最后一行：== PASS (0 failure(s)) ==

# 2) 真 ARM 编译（0 error 0 warning）
bash sw/build_v1.sh syntax
#    等价手工命令：
#    arm-none-eabi-gcc -fsyntax-only -std=c99 -Wall -Wextra -Wshadow \
#        -mcpu=cortex-a9 -mfloat-abi=soft -Isw/ps -Isw/ps/port sw/ps/scope_v1.c

# 3) 完整构建 + OCM 预算
bash sw/build_v1.sh && arm-none-eabi-size -A sw/build/v1/scope_v1.elf
```

主机自测覆盖：`VER/STAT/HELP`、`RATE`(含越界)、`NS`、`ENV`、`FMT`、`CH`、`LVL`、
`TRG`、`EDGE`、`CAP`(CSV/二进制/包络/全速，包长与 **CRC 独立复算**)、`PRE`、
`PROD`/`STOP`、`DAC`(含 DDS 清零)、`AWG`(501)、未知命令、参数个数、空邮箱、
1 kHz 节拍、开机 banner 与邮箱地址行。
