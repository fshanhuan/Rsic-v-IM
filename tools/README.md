# tools/ —— 上位机 + 上板工具（D2/D3）

Zynq-7020 台架示波器的 PC 侧两件套：

| 文件 | 作用 | 需要 | 自检 |
|---|---|---|---|
| `scope_serial.py` | 示波器上位机：波形/游标/包络/FFT/CSV 导出 | pyqtgraph + PyQt5（可选）、pyserial（仅 `--port`） | `--selftest` |
| `board_flash.py` | 上板：ps7_init + xsdb 烧 bit + dow elf + con，等 UART banner | xsdb（仅真烧）、pyserial（仅 banner） | `--selftest` |
| `jtag_cmd.py` | 经 JTAG 邮箱下发**一条**命令（地址从 banner 抓） | xsdb、pyserial（仅 `--from-banner`） | `--dry` |
| `jtag_shell.py` | 经 JTAG 邮箱**连续**下发（一个常驻 xsdb，串口常开；`--stdin` 即交互式）。实板验证：A9 不停、不重烧、不改固件 | xsdb、pyserial | `--dry-run` |
| `live_capture.py` | 经 JTAG 邮箱跑一批命令，产出 `accept.py --transport raw` 能吃的 `.bin/.txt`（`src=mailbox` 标记让 #7 吞吐自动 SKIP） | xsdb、pyserial | `--dry-run` |
| `protocol.py` | 三档协议编解码（纯标准库，被上面两个 import） | 无 | 无参数运行即自测 |
| `README.md` | 本文件 | — | — |

三个脚本都遵守 SPEC §5：**模块加载时不 import Qt、不打开串口**，所以
`--selftest` 在没有板子、甚至没有 PyQt 的机器上也返回 0。

Python 解释器（本机）：
`C:\Users\14000\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe`
（PATH 里的 `python` 是 Store 别名，不可用。）

```powershell
$py = "C:\Users\14000\.dsh\dsh-runtimes\dsh-primary-runtime\dependencies\python\python.exe"
& $py -m pip install pyserial pyqtgraph PyQt5    # 已有可跳过
```

---

## 1. scope_serial.py

### 1.1 三种跑法

```powershell
# 无板演示（内置伪造帧源，三角波 + 触发）
& $py tools\scope_serial.py --sim

# 真串口
& $py tools\scope_serial.py --port COM13 --transport serial

# 自检（不需要 Qt / 板子 / 串口）
& $py tools\scope_serial.py --selftest

# 无界面抓 200 帧导 CSV（CI / 无显示器时用）
& $py tools\scope_serial.py --sim --headless --frames 200 --out artifacts\cap.csv
```

### 1.2 命令行参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `--sim` / `--port COM13` | 二选一必填 | 数据源 |
| `--baud` | 115200 | 8N1 |
| `--sim-format bin\|csv` | bin | 仿真源发二进制帧还是 `CAP ...` 文本帧 |
| `--shape sine\|triangle\|square\|noise` | triangle | 仿真波形 |
| `--period` | 64 | 仿真波形周期（样点），`fs/period` 就是基频 |
| `--noise` | 6.0 | 噪声 sigma（LSB 0..4095） |
| `--no-trigger` | off | 仿真源不模拟触发（波形会"跑"） |
| `--ns` | 256 | 仿真帧长（16..1024） |
| `--env` | off | 从包络模式（ENV 1）开始 |
| `--trig-pos` | 0.5 | 触发标记在帧内的位置比例，见 §3.3 |
| `--transport dry\|serial\|mailbox` | dry | 命令通道 |
| `--fs` | 115740 | 采样率，默认 `fclk/312` |
| `--out-dir` | artifacts | CSV / 截图落盘目录 |
| `--headless --frames N --out P` | — | 无界面抓取 |
| `--autoquit 2` / `--shot P` / `--offscreen` | — | 演示与无头验证 |
| `--selftest` | — | 无依赖自检 |

### 1.3 界面怎么用

- **主图**：网格 + 波形；`ENV 1` 时改画 MIN/MAX 包络（两条线 + 填充），x 轴变"包络 bin"。
- **游标**：两条可拖竖线，顶上一行实时读数
  `A=#64 (+553.0 µs)  B=#160 (+1382.4 µs)  Δt = 829.4 µs / 96 样点  ΔV = -2406 LSB`
  （`Δt = 样点差 × 1e6/fs`，所以 `fs` 是准的，读数才准）
- **触发标记**：粉色虚线 `TRG`，位置见 §3.3。
- **控制面板**：`RATE/NS/CH/LVL/PRE` 各有 `SET` 按钮发送当前值；
  `TRG`（0/1 切换）、`EDGE`（R/F 切换）、`ENV`（0/1 切换）、`CAP`、`PROD 1`、`STOP`。
  另外有手敲命令行（回车发送，走 SPEC §3 的命令表）。
- **导出 CSV / FFT / 截图 / 清屏**：右上一排。FFT 会在下方展开第二个图（Hann 窗，numpy）。
- **日志框**：每条命令与回复（`# ...`）都打印，dry-run 也在这里显示。
- **状态栏**：`fps / bad(CRC) / fs / ns / seq / RAW|ENV / transport`。

### 1.4 接自己的串口 / 命令通道

命令通道是**可插拔的 transport**，三选一（`--transport`）：

| transport | 行为 | 什么时候用 |
|---|---|---|
| `dry`（默认） | 只 `[dry-run] CMD` 打印 | 接板前验证命令拼装 |
| `serial` | 写 `CMD\n` 到同一个串口 TX | 调试 PL UART 路径 |
| `mailbox` | 占位：打印"未实现"，返回 False（**单条命令请用 `tools\jtag_cmd.py`，见 §2.4**） | 真机正式路径 |

**注意 H2**：PS UART1 收方向坏死（空跑 71,000 假字节/秒），所以板上收不到串口命令。
正式命令走 **JTAG 邮箱** `g_jtag_line[64]/len/req`（xsdb 写内存）。邮箱 transport 需要
S3 固件的这三个符号地址，地址定下来后只要实现一个 `send()`：

```python
class MyMailbox(Transport):
    name = "mailbox"
    def send(self, cmd, *args):
        line = protocol.build_command(cmd, *args)     # 已做 <=64 B / ASCII 校验
        # 把 line.encode('ascii') 写进 g_jtag_line，置 len，再置 req
        return True
```

数据方向不用改：回复照旧从 UART1 TX 出（COM13），同一个 `StreamDecoder` 解析。

### 1.5 CSV 导出格式

文件是 UTF-8 **带 BOM**（Excel 在中文 Windows 上直接双击不乱码），`#` 开头是元数据：

```
# scope_serial.py v0.1.0 CSV 导出
# exported_at=2026-11-28T23:51:35
# source=sim(ns=256 shape=triangle env=0 fmt=bin trg=1 noise=6.0)
# fclk=36111110 fs=115740 rate=1 ns=256 ch=0 env=0
# trigger=1 edge=R level=2048 pre=0
# frames=50 bad_frames=0 protocol=v1
seq,idx,t_us,adc
0,0,0.000000,3254
```

三种表头，按捕获内容自动选：

| 情况 | 表头 |
|---|---|
| 全是普通帧 | `seq,idx,t_us,adc` |
| 全是包络帧 | `seq,bin,t_us,min,max` |
| 两者混在一起 | `seq,idx,t_us,adc,role`（`role=raw/min/max`，长表） |

---

## 2. board_flash.py

上板序列固定四步（SPEC §0，不做 SD/QSPI/PCAP 自启动）：

```
rst -system        # 复位 PS+PL
fpga -file <bit>   # 配置 PL
dow <elf>          # 下载 PS ELF 到 OCM
con                # 放开 CPU
```

### 2.1 用法

```powershell
# 只看会执行什么（本机没板子时的默认验证路径，恒返回 0）
& $py tools\board_flash.py --dry --bit artifacts\fake.bit --elf artifacts\fake.elf

# 真烧 + 等 banner
& $py tools\board_flash.py --bit build\top.bit --elf sw\app.elf --com COM13

# 自检：Tcl 四步、路径引号、banner 匹配/超时
& $py tools\board_flash.py --selftest
```

| 参数 | 默认 | 说明 |
|---|---|---|
| `--bit` / `--elf` | `artifacts\fake.bit/.elf` | 位流 / ELF |
| `--com` | `COM13` | banner 串口；空串 `--com ""` 表示不等 |
| `--xsdb` | `D:\vivado\2025.2\Vivado\bin\xsdb.bat` | xsdb |
| `--timeout` | 30 s | banner 超时 |
| `--xsdb-timeout` | 180 s | xsdb 进程超时 |
| `--expect` | `READY|SCOPE|HELLO` | banner 正则（大小写不敏感） |
| `--mode file\|eval` | file | file=写临时 .tcl 传路径；eval=`xsdb -eval "<tcl>"` |
| `--tcl-out` | — | 把生成的 Tcl 存一份 |
| `--no-banner` | off | 不等 banner |
| `--dry` | off | 只打印命令 + Tcl，不跑 xsdb、不开串口、不落临时文件 |

### 2.2 生成的 Tcl 长这样

```tcl
# Generated by board_flash.py v0.1.0 -- Zynq-7020 boot sequence (SPEC 0).
#   Steps: rst -system -> fpga -file -> dow -> con. One-shot JTAG download;
#   no SD/QSPI/PCAP autoboot logic. ...

set bit_file "D:/work/ees331_scope2/artifacts/fake.bit"
set elf_file "D:/work/ees331_scope2/artifacts/fake.elf"

puts "board_flash: 1/4 rst -system"
rst -system
...
con
puts "board_flash: done (bit+elf downloaded, waiting for UART banner)"
```

路径处理：反斜杠统一换成正斜杠，再用 Tcl 双引号包起来，对 `"` `[` `]` `$` 做转义；
`selftest` 里用 tkinter 的 Tcl 解释器真的 eval 一遍再 compare，不是只做字符串比对。

编码：xsdb 的 `source` 按**系统 ANSI 编码**读文件（中文 Windows = cp936），不是 UTF-8。
所以生成的 Tcl 注释一律 ASCII、文件按本地编码落盘（纯 ASCII 时字节完全一致）；
带中文的路径也能正确往返（`selftest` 里有 `D:\项目 档案\...` 的用例）。
编不进去的字符（例如 emoji 路径）会直接报错并建议改用 `--mode eval`，不会写出半个坏文件。

### 2.3 banner 等待

- **先开串口再烧**：`con` 之后 banner 往往立刻出来，晚开串口会漏掉开头几行。
- `reader.read()` 循环到正则命中或超时，打印 `命中 'READY'，用时 2.31 s（共收 512 字节）`。
- 分片到达没问题：`BannerWaiter` 保留跨 chunk 的尾部字节。
- 超时会打印最近收到的 200 字节内容，方便判断板子到底跑到哪。
- xsdb 输出里出现 `ERROR` 但退出码是 0 时只告警（xsdb 有这种坏习惯）。

### 2.4 jtag_cmd.py —— 经 JTAG 邮箱下发一条命令

**为什么需要它**：H2 —— PS UART1 的**收方向坏死**，命令只能从 JTAG 邮箱进
（固件轮询 `g_jtag_line[64] / g_jtag_len / g_jtag_req`，写 `req=1` 才算提交）。
`board_flash.py` 只负责"把程序放上去"，`jtag_cmd.py` 负责"放上去之后发命令"。

**邮箱地址每次编译都会变**（`.data.mailbox` 里的三个符号），所以**不许写死**：
从固件 banner 的 `# MB line=0x.. len=0x.. req=0x..` 那一行抓。抓法有两种：

```powershell
# ① 自动：先复位板子让固件重打 banner，脚本自己抓三个地址
& $py tools\jtag_cmd.py --cmd "STAT" --from-banner COM13

# ② 手动：banner 已经打过了（或从串口日志里抄的地址），直接给
& $py tools\jtag_cmd.py --cmd "VER" --mb-line 0x2718 --mb-len 0x2714 --mb-req 0x2710

# 只看看会生成什么 Tcl（不开 xsdb、不碰板子；CI 用这个）
& $py tools\jtag_cmd.py --cmd "CAP" --mb-line 0x2718 --mb-len 0x2714 --mb-req 0x2710 --dry
```

| 参数 | 默认 | 说明 |
|---|---|---|
| `--cmd` | 必填 | 命令字符串（≤63 B，不含 `\n`），如 `STAT` / `VER` / `PLCHK` |
| `--from-banner COM` | — | 从该串口读 banner，正则抓 `# MB line=... len=... req=...` |
| `--mb-line` / `--mb-len` / `--mb-req` | — | 三个符号地址（十进制或 `0x..`）；给了就不再读 banner |
| `--banner-timeout` | 25 s | 等 banner 的最长时间 |
| `--xsdb` | `D:\vivado\2025.2\Vivado\bin\xsdb.bat` | xsdb 路径 |
| `--dry` | off | 只打印 Tcl，退出码 0 |

- **写成三步、顺序不能换**：先写 `line[]`（按 32 位小端打包，最多 16 个 word），
  再写 `len`，**最后**写 `req=1`。先写 `req` 会让固件读到半截命令。
- 用 `targets -set -filter {name =~ "APU*"}`（APU 层）而不是 A9 核：CPU 在跑的时候
  xsdb 的 `mrd` 会被拒绝，但 APU 层的 `mwr -force` 写通路可用；读回校验交给固件
  （它会回 `# OK` / `# ERR`），回复从 UART1 TX 出来 —— 所以 `--from-banner` 那条链路
  同时也是看回复的那条。
- **别在 halted 状态用 `mrd` 读 `0x4001_xxxx`**（见 `docs/上板记录_v1.md` §3：会把 DAP 打进粘滞态）。

---

## 3. 协议（SPEC §4 的实现口径）

### 3.1 二进制帧

| 偏移 | 长度 | 字段 | 说明 |
|---|---|---|---|
| 0 | 1 | `A5` | 前导 1 |
| 1 | 1 | `5A` | 前导 2 |
| 2 | 1 | `ver` | `0x01` |
| 3 | 4 | `seq` | LE32，帧序号（回绕用 `&0xFFFFFFFF`） |
| 7 | 2 | `ns` | LE16，payload 里的 **uint16 个数** |
| 9 | 1 | `ch` | 通道 0/1/2 |
| 10 | 1 | `flags` | 见下 |
| 11 | `ns*2` | `payload` | LE16 采样值 0..4095 |
| `11+2ns` | 2 | `crc16` | CCITT-FALSE，覆盖 `ver`..`payload` 末尾 |

`flags`：bit0 包络（MIN/MAX 交错）、bit1 触发帧、bit2 溢出。

CRC16-CCITT-FALSE：`init=0xFFFF, poly=0x1021`，MSB first、不反转、xorout=0。
已知向量：`crc16(b"123456789") == 0x29B1`（自测里断言）。

### 3.2 包络帧已定稿：`ns=256` / payload 512 B / 128 对

以前 SPEC §4 同时写"256 对 MIN/MAX"和"512 字节"，12 bit 下这两个数不能同时成立
（256 对 = 1024 B）。**2026-11-29 固件定稿**：`ns=256` → **128 对** → **payload 512 B**
（整帧 525 B，`flags.bit0=1`）。

工具的口径和它一致、而且不猜：payload 恒为 `ns` 个 LE16，`flags.bit0=1` 时解释成交错
(min,max) 对，所以 **对数 = ns//2**、**值个数 = ns**。于是：

| 固件发 | ns 字段 | payload | 对数 | 帧长 |
|---|---|---|---|---|
| **v1 定稿（现状）** | 256 | 512 B | 128 对 | 525 B |
| 若改发 256 对 | 512 | 1024 B | 256 对 | 1037 B |

解析器两种都能吃（长度全由帧头 `ns` 驱动），**不需要按 `flags.bit0` 切宽度**。

### 3.3 触发位置

协议头里没有"触发点在帧内第几个样点"这个字段，界面的 `TRG` 线按 `--trig-pos`
（默认 50%）画。等 S3 固件把触发偏移放进 flags 之外的空位（或 `PRE` 语义定下来）再改成真值。

### 3.4 CSV 档

```
CAP <seq> <n> v0,v1,...,v{n-1}\n
```

值 `0..4095` 十进制。解析器会校验 `n == len(values)`，不匹配算坏帧。

### 3.5 文本档

`<CMD> [args]\n`（ASCII、≤64 B），回复 `# ...`；出错 `# ERR <code> <msg>`。
`protocol.parse_reply()` 把 `# OK/# ERR/# VER/# STAT/# HELP` 都解析成 dict
（`fw=0.1.0` 那种多点的值保持字符串，不会被当成 float）。

---

## 4. 常见问题

**没有 PyQt5 / pyqtgraph？**
`--selftest`、`--headless` 照样能用；直接 `--sim` 会给出安装提示并退出码 2：
```
[启动失败] 界面需要 pyqtgraph + PyQt5，当前导入失败：...
  安装：<python> -m pip install pyqtgraph PyQt5
```

**没有显示器/远程会话想验证界面？**
`--offscreen --autoquit 2 --shot out.png`。注意 Qt 的 offscreen 平台在部分 Python
发行版里找不到字体，截图上文字会是空白——设 `QT_QPA_FONTDIR=C:\Windows\Fonts` 即可
（正常桌面运行不需要）。

**`fs` 从哪来？**
默认 `115740 = fclk/312 = 36111110/312`（H1，写死常量带注释）。
收到 `# STAT fs=...` 回复后，界面会用回复里的值覆盖。

**为什么 `--transport serial` 板上没反应？**
H2：PS UART1 收方向坏死。串口命令只在 PL UART 路径下有意义，正式命令走 JTAG 邮箱。

**坏帧计数一直涨？**
先看 `bad(CRC)` 还是坏长度：CRC 错多半是波特率/地线/流控；坏长度多半是固件 `ns`
和实际 payload 不一致。`StreamDecoder.bad_samples` 里存了最近 16 条原因。

---

## 5. 自检输出与期望

```powershell
& $py tools\scope_serial.py --selftest     # 19 项，退出码 0
& $py tools\board_flash.py --selftest      # 24 项，退出码 0
& $py tools\board_flash.py --dry --bit artifacts\fake.bit --elf artifacts\fake.elf
& $py tools\protocol.py                    # 20 项，退出码 0

# jtag_cmd.py 没有 --selftest（它只需 xsdb + 板子），离线验证用 --dry：
& $py tools\jtag_cmd.py --cmd "STAT" --mb-line 0x2718 --mb-len 0x2714 --mb-req 0x2710 --dry   # 印出 Tcl，退出码 0
```

`scope_serial.py --selftest` 的关键断言：sim 200 帧全解出、**坏帧 = 0**、
点数 = `ns*200`、seq 无缺口、CRC 独立复算一致、注入 3 个坏 CRC 被计数且能重同步、
包络 128 对且 min ≤ max、CSV 行数/表头/元数据、FFT 峰值落在 `fs/64`
（numpy 缺失时该项 `[SKIP]`，不算失败）。

---

## 6. 已知未完成项

1. **JTAG 邮箱 transport 只在 `jtag_cmd.py` 里落地了**：`scope_serial.py` 的
   `MailboxTransport` 仍是占位（它要在 GUI 进程里每发一条命令都开一次 xsdb，
   不如先把单条命令的路径跑通）。地址从 banner 抓，见 §2.4。
2. **真板全链路未验证**：本机没有板子，`--dry` 只证明命令序列/Tcl 正确；
   banner 等待只对假 reader 做过单测（匹配/超时/分片/大小写）。
3. **触发偏移**是占位（`--trig-pos`），等固件给真值。
4. **界面只在 offscreen 下截图验证**过（波形/游标/包络/网格/状态栏都渲染正确），
   没在真人桌面上点过按钮；按钮回调逻辑靠 dry-run transport 单测覆盖。
5. ~~`ENV` 的 256 对 vs 512 字节二义性~~ **已定稿**（§3.2）：`ns=256` / 128 对 / 512 B payload。

---

License: MIT（本目录按 SPEC §5 使用 MIT）
