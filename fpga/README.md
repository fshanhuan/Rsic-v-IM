<!-- SPDX-License-Identifier: Apache-2.0 -->
# fpga/ —— 最小上板工程（B1'）

这个目录只有一个可执行的东西：**`build_min.tcl`**。
一条 Vivado 命令建出「PS7 + `M_AXI_GP0` + AXI-Lite 从口」的最小工程并（可选）跑到位流。
它**不**含 HDMI / ILA / SD / QSPI / PCAP / FSBL —— 那些在 v1 里都不做。

- 为什么启动路径是 JTAG（而不是 SD/Flash 自启动）：[`../docs/决策_启动路径.md`](../docs/决策_启动路径.md)
- 板上协议（命令/数据帧）：[`../docs/协议_v1.md`](../docs/协议_v1.md)
- 接口契约（谁写哪个文件）：[`../SPEC.md`](../SPEC.md)

---

## 1. 怎么跑

```powershell
# ① 最快的一步：只建到 BD 通过 validate（1~3 分钟，改 BD 时反复跑这个）
& 'D:\vivado\2025.2\Vivado\bin\vivado.bat' -mode batch -notrace `
    -source 'D:\work\ees331_scope2\fpga\build_min.tcl' -tclargs -stage bd

# ② 最小空壳的完整位流（默认，只把 board/axil_slave.sv 编进设计）
vivado -mode batch -notrace -source fpga/build_min.tcl

# ③ 真记录仪顶层（rtl/ 全 + board/ 依赖集；BD 里换成 board_top_ps_rec 的 IP）
vivado -mode batch -notrace -source fpga/build_min.tcl -tclargs -srcset core
```

> 想在 GUI 里看：跑完①或②之后 `start_gui`，或直接打开
> `<out>/min_proj/min_proj.xpr`（默认 `<out>` = `fpga/build`）。

### 参数

| 参数 | 取值 | 默认 | 说明 |
|---|---|---|---|
| `-srcset` | `axil` / `core` / `all` | `axil` | 源文件集合，见 §2 |
| `-stage` | `bd` / `synth` / `impl` / `bit` | `bit` | 跑到哪一步停 |
| `-top` | 模块名 | `board_top_ps_rec` | 被包成 IP 的 RTL 顶层（`-srcset axil` 时实际用 `axil_slave`） |
| `-part` | 器件 | `xc7z020clg484-1` | EES-331 |
| `-jobs` | 整数 | `4` | 综合/实现的并行 job 数 |
| `-out` | 目录 | `<repo>/fpga/build` | 产物根；改它就能并存多份工程 |
| `-xdc` | 文件 | 无 | 额外约束，见 §5 |
| `-bdname` | 名字 | `soc_min` | BD 名 |
| `-h` / `-help` | — | — | 打印用法 |

### 跑完在哪看

```
<out>/
├── ip_repo/min_slave_ip/          ← 从口打成的 IP（BD 例化的就是它）
├── ip_pack/                       ← 打包用的临时工程（可删）
├── src/prog.hex                   ← core/all 模式：给 IROM 的初始化文件副本
├── min_proj/
│   ├── min_proj.xpr               ← GUI 打开这个
│   └── min_proj.runs/
│       ├── synth_1/               ← 综合 dcp + runme.log（报错先看 runme.log）
│       └── impl_1/soc_min_wrapper.bit   ← 位流（-stage bit 时）
├── util_post_synth.rpt
├── util_post_route.rpt
├── timing_post_route.rpt          ← WNS/WHS 在这里
└── drc.rpt
```

脚本最后会打一串 `RESULT ...`：`stage / xpr / bd / top / bit / WNS / WHS`。
**验收看 `RESULT bit`**（含字节数）与 `RESULT WNS`。

---

## 2. `-srcset` 三个值到底差什么

| 值 | 加进工程的源文件 | BD 里的从口 | 首次综合 | 用途 |
|---|---|---|---|---|
| `axil` | **只有** `board/axil_slave.sv` | `axil_slave` 空壳（`m_gnt/m_rvalid` 钉 1、`m_rdata` 钉 `0xDEADBEEF`） | 1~2 分钟 | 先证明「PS → M_AXI_GP0 → 互操作 → AXI-Lite」这条链活着 |
| `core` | `rtl/*.sv` + `board/` 的 board_top 依赖集（13 个） | `board_top_ps_rec`（两个从口：DRAM `0x4000_0000` / MMIO `0x4001_0000`） | 10~20 分钟 | v1 目标形态 |
| `all` | `rtl/*.sv` + `board/*.sv` 全部 | 同 `core` | 更慢 | 找东西/对照用，不是上板路径 |

**为什么默认是 `axil`**：CPU（`rtl/` 那 24 个文件）跟"AXI 通路通不通"完全无关，
先把它排除，第一次综合才会快到你愿意反复试。

`core` 模式下 `board_top_ps_rec` 的 `led/uart_rx/uart_tx/irq_ps` **不引到引脚**
（BD 里不引出 ⇒ 顶层的 PL 侧一个 pin 都不用）——所以默认不需要 XDC，也不会撞
`NSTD-1`/`UCIO-1`。要接引脚的时侯再走 §5。

---

## 3. 这个工程显式写死了哪几个必须对的设置

| 设置 | 值 | 为什么 |
|---|---|---|
| `FCLK_CLK0` 频率 | **36.363636 MHz** | JTAG 启动不跑 `ps7_init` ⇒ 真实是 **36.111 MHz**；这个纸面值只影响时序约束的口径。写 50 = 让工具按不存在的时钟收时序；更不许写 25/30（约束过松，上板实际违例）。推导见 [`../docs/决策_启动路径.md`](../docs/决策_启动路径.md) §5.1 |
| `M_AXI_GP0_ACLK` | 接 `FCLK_CLK0` | PS 的 AXI 主口自己的时钟；漏接的症状是"综合实现全过、上板一访问就挂死" |
| 复位 | `FCLK_RESET0_N` → `proc_sys_reset` → 互连/从口**同一源** | 归档 §31.5 的硬约束：先有 PL 侧复位与时钟，ARM 才能访问；`C_AUX_RESET_HIGH` **必须为 0**：BD 把 `aux_reset_in` 钉在常数 `1'b1`（不是不连），设 1 会让 `peripheral_aresetn` 永不释放、PS 一访问 AXI 就永久挂住 —— 2026-11-29 上板实测的根因，见 `docs/上板记录_v1.md` §7.1 |
| UART1 | MIO48/49 使能 | COM13 是 PS UART1，**只有 TX 方向可用**（H2）；命令走 JTAG 邮箱，见协议 §1 |
| DDR | **不用**（`PCW_UIPARAM_DDR_ENABLE 0`） | PS 程序跑 OCM（256 KB），B1' 不需要 DDR，也就不需要 DDR 校准那一堆坑 |

脚本在设置完 PS7 后会**逐条读回并打印**：

```
  PS7 CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ = 36.363636   (want 36.363636)
```

**这行就是"属性名有没有写错"的判据** —— 读回空字符串 = 那个 `PCW_*` 名字在
2025.2 里不叫这个，Vivado 不会报错，只会静默不生效。

---

## 4. 常见报错（按出现频率排）

### 4.1 IP 同名遮蔽（"我改了 RTL，位流没变"）

现象：改 `board/axil_slave.sv` 后重跑，综合日志里的路径还是旧副本、或者行为不变。

原因：`ipx::package_project -import_files` 会把源文件**复制**进 `ip_repo/`。
BD 例化的是 IP 工程里的那份拷贝，**不是你仓库里的那份**。

处理：
1. 本脚本每次都会先删 `ip_repo/` 再重打包，所以正常情况下不会踩到；
2. 如果你手工在 GUI 里跑过 IP 打包，或者用了 `-out` 复用同一目录而跳过重建，
   `update_ip_catalog` 可能仍指向旧 IP ⇒ **删掉 `<out>/ip_repo` 后重跑**；
3. 判断是否踩到：看 `<out>/ip_pack/ip_pack.xpr` 里 source 的时间戳，或直接
   `puts [ipx::get_files ...]`；最省事的办法是**换个 `-out`** 重跑一次对比。

### 4.2 端口漏接（"综合过、上板不响应"）

这是本项目历史上最贵的一类 bug（`board_top_ps_rec.sv` 里 `.en(adc_en)` 漏接，
导致一个样本都没有，查了很久）。

本脚本的对策是"能查的都显式查"：
- `M_AXI_GP0_ACLK`、`ACLK`/`ARESETN`、`S00/M0x_*` 全部**逐条** `connect_bd_net`；
- 从口的时钟/复位连不上时**打印 `WARN` 而不是静默跳过**；
- 从口 AXI 接口数量与 `-srcset` 期望不符时**直接 error**。

自己加东西时的检查清单：
1. `validate_bd_design` 有没有过（脚本会跑）；
2. 日志里有没有 `WARN:`（脚本打的）；
3. `-stage synth` 之后看 `util_post_synth.rpt` 里 BRAM/LUT 数对不对（空壳应该极小）；
4. 上板后用固件写一个**可读回**的寄存器（如 `idx22`）再读回，能变才说明写通路活着。

### 4.3 BD 未重置（"validate 过了，综合还是旧图"）

BD 是有状态的对象：改了源文件/地址段之后，必须

```tcl
validate_bd_design
save_bd_design
# 更彻底：
reset_target all [get_files soc_min.bd]
```

本脚本每次重建工程，所以 **别在一个旧工程上手改 BD**。要手改就在 GUI 里改完
**Save Block Design**，再 `reset_target all` 后重跑实现，否则综合用的是
`.gen` 里上一次生成的网表 —— 典型的"改了没生效"。

### 4.4 `make_wrapper` 报错 / 找不到 wrapper

- 报 `[BD 41-...] ... is not a valid block design` ⇒ BD 没 save；
- 报 `already exists` ⇒ 上一次的 wrapper 还在 fileset 里，删工程重来（脚本会删）；
- 脚本已兜住 `make_wrapper` 返回 dict 与返回 list 两种形态（2023+ 变了），
  若仍报"没给出 wrapper 文件"，把日志里那行 `make_wrapper` 的返回值贴出来。

### 4.5 `write_bitstream` 卡在 DRC

| DRC | 含义 | 处理 |
|---|---|---|
| `NSTD-1` | 端口没有 IOSTANDARD | 你没给 `-xdc`，而 BD 里把 pin 引出来了 ⇒ 给 `-xdc`，或别把 pin 引出来 |
| `UCIO-1` | 端口没有 PACKAGE_PIN | 同上 |
| `BIVC-1` | bank 电压冲突 | 只有 AD6(V13/W13) 那类脚会撞（`LVCMOS18` vs 3.3 V bank），v1 不用那个通道 |

> 历史做法（**不要**当常态）：11-22 那版为了拿到位流，把这两条 DRC 降级成 Warning
> （`_diag/drc_waive.tcl`）。**能补引脚就补引脚**，降级只用于"证明能布局布线"。

### 4.6 删不掉产物目录（`permission denied`）

Vivado GUI 正开着 `<out>/min_proj/min_proj.xpr` 时，脚本删目录会失败并**给三段人话提示**。
照做：GUI 里 `File → Close Project`，或换 `-out`。

---

## 5. 加约束（`-xdc`）

B1' 的默认配置**一个 PL 引脚都不用**：

- PS UART1 走 **MIO**（COM13），不占 PL 引脚、不需要 XDC；
- 时钟/复位由 PS 给，是 BD 内部网络；
- `led/uart/irq` 在 BD 里没引出。

所以默认 `-xdc` 为空是**正确**的，不是遗漏。真要把引脚引出来（例如点个灯）：

1. 在 BD 里 `make_bd_pins_external`（或在 GUI 里右键 `Make External`）；
2. 写一份 XDC（引脚号**必须**取手册的「FPGA IO 约束」列，不要用原理图位号 ——
   `'S5' is not a valid site or package pin name` 这个坑踩过）；
3. `-xdc <你的.xdc>` 重跑。

可参考的现存约束：仓库根的 `v9_board_ila.xdc`（LED0=V4、按键=L18、M19=100M 输入），
但**注意**它是给 `board_top_gui` 那种 PL 顶层用的，**不能直接套**到 PS 工程上
（PS 工程里没有 `sys_clk` 这个端口）。

---

## 6. `docs/寄存器表_v1.csv` 的读方约定（**构建脚本不读**）

> 这一节是给"以后想偷懒"的人看的：**请不要**让 `build_min.tcl` 去读寄存器表。

- **构建脚本（本目录的 tcl）不读、不解析、不校验 CSV。** 构建只关心"源码 + BD + 约束"，
  与寄存器编号无关。
- **读方只有两个**：固件（S3，编译期把 idx 生成 `#define`，或运行期按表自检）
  和上位机（S4，运行期按表把名字映射到地址）。
- 数据是**单向下游**的：

  ```
  RTL(board/rec_mmio.sv)  →  docs/寄存器表_v1.csv  →  ┬─ 固件常量
  （S2 反推/手写）              （S2 交付）            └─ 上位机校验表
  ```

- 理由（三条，都是踩过的）：
  1. **耦合会把构建搞红**：CSV 改一列（加个"备注"），构建立刻失败 —— 这是纯粹的
     "文档改动导致构建失败"，最没价值的一类红；
  2. **构建不需要它**：位流里寄存器的号是 RTL 写死的，CSV 只是**描述**，
     让构建去"校验描述"等于把工具变成第二个 S2；
  3. **读方错位会掩盖真问题**：如果构建悄悄读了 CSV 并"修正"了什么，
     固件与 RTL 不一致这件事就再也不会在构建时暴露。
- 实际格式（照 `docs/寄存器表_v1.csv` 的现状写，**读方按这个写就够**）：
  - **UTF-8 无 BOM**、逗号分隔、**首行表头**、**没有注释行**；
  - 表头：`idx,offset_hex,name,rw,reset,readback,desc`
    （`idx` 十进制、`offset_hex` 带 `0x`；`rw` ∈ `R/W/RW/WO`；`readback` 是 `Y/N/-`）；
  - 一行**一个**寄存器；`desc` 里用 `[impl]` / `[todo]` 前缀区分"v1 已实现"和"只占号"，
    字段位域直接写在 `desc` 里（如 `[7:4]div [15:8]amp`）；
  - 读方要容忍：`-`（不适用）、`[todo]` 条目（**号在、硬件不在** → 协议层回 `501`）、
    以及 `desc` 里的中文与英文混排；
  - **行序不保证**（读方按 `idx` 建索引，不要按行号）；
  - 半角逗号是唯一分隔符 ⇒ `desc` 里**不许**出现半角逗号（要列举就用 `/` 或全角 `，`）。
- 真要"从表生成 C 头文件"：写一个**离线**脚本放 `tools/`（跑一次、提交产物），
  不要塞进构建链。

---

## 7. 验证状态（**先读这段再看结论**）

| 检查 | 手段 | 结果 |
|---|---|---|
| Tcl 词法/结构 | `tclsh`：`info complete` + 花括号深度扫描 | ✅ `info complete = 1`，EOF 深度 0 |
| Tcl 控制流/变量名 | 自建"Vivado 命令桩"环境 `source` 全脚本（`-stage bd/synth/bit`、`-srcset axil/core`、`-h`、非法参数） | ✅ 全部按预期走到底（非法参数按预期报错） |
| **IP 打包 + BD（`-srcset axil`）** | 真机 `vivado -mode batch -source fpga/build_min.tcl -tclargs -stage bd`（Vivado v2025.2） | ✅ `validate_bd_design` 通过 |
| **IP 打包 + BD（`-srcset core`）** | 同上 + `-srcset core` | ✅ `validate_bd_design` 通过（两个从口 + 两段地址都对） |
| 综合（`-srcset axil`） | `-stage bit` | ✅ `synth_design completed successfully`，0 error（约 1 分钟，1695 cells） |
| **实现 + 位流（`-srcset axil`）** | `-stage bit`（**连续两次**，第二次跑的是本节定稿后的脚本） | ✅ 两次都 `route_design completed successfully` + `Writing bitstream`，0 error；`soc_min_wrapper.bit` = **4,045,691 B**；**WNS +21.527 ns / WHS +0.067 ns**（两次一致）；脚本自报 `实现完成（STATUS=write_bitstream Complete!）`；耗时 **3–8 分钟**（取决于机器负载） |
| 综合/实现（`-srcset core`，真记录仪顶层） | — | ❌ **没跑过**（`rtl/` 22 个模块 + 13 个 board 文件，本地估 10–20 分钟） |

> 也就是说：**`-stage bd` 与 `-stage bit` 都在 2025.2 上真跑过，位流真的出来了**。
> 唯一没验的是 `-srcset core` 的综合（以及所有"上板"的事，见 §7.3）。

### 7.1 实跑记录（`-stage bd`，两种从口都验过）

`-srcset axil`：

```
  BUSIF  name=s_axil   type=  busdef=
  BUSIF  name=aresetn  ...
  BUSIF  name=aclk     ...
  PS7 CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ = 36.363636   (want 36.363636)
  PS7 CONFIG.PCW_UART1_UART1_IO = MIO 48 .. 49   (want MIO 48 .. 49)
  intf pin s_axil  mode=Slave  vlnv=xilinx.com:interface:aximm_rtl:1.0
==> M00 → s_axil
  地址: SEG_M00  0x40010000  4K  → /slave_0/s_axil/reg0
==> BD "soc_min" validate 通过
==> 顶层 = soc_min_wrapper
```

`-srcset core`（关键区别就三行）：

```
  BUSIF  name=s_axil / s_axil_mmio / fclk / periph_resetn
==> M00 → s_axil，M01 → s_axil_mmio
  地址: SEG_DRAM  0x40000000  64K  → /slave_0/s_axil/reg0
  地址: SEG_MMIO  0x40010000   4K  → /slave_0/s_axil_mmio/reg0
```

> 自检块里 `type=` / `busdef=` 打印为空是**正常的**：那两个属性名在 `ipx` 的
> bus interface 对象上不叫 `type`/`busDefinition`（脚本里已经 catch 住了）。
> 看 `name=` 就够了 —— 它决定后面所有连线。

### 7.2 实跑里出现的警告（都无害，但要知道是哪来的）

| 警告 | 意思 | 要不要处理 |
|---|---|---|
| `IP_Flow 19-5101 Packaging a component with a SystemVerilog top file is not fully supported` | 用 SV 顶层打包 IP 不是官方"完全支持"的路径 | 本次没出问题；将来若 IP 出问题，先换 Verilog 包装层 |
| `IP_Flow 19-3158 FREQ_HZ bus parameter missing`（core 模式两个从口） | 接口没关联到时钟，所以 IP 自己不知道频率 | 在 BD 里连着 `FCLK_CLK0`，频率由连线传下去；不影响功能 |
| `BD 5-1043 ... xlconstant ... will not be supported from release 2025.2` | `xlconstant` 在 2025.2 起建议换 `ilconstant` | 本次仍可用；升 2026.x 前换掉 |
| `IP_Flow 19-2187 Product Guide file is missing` | 自打 IP 没有产品手册 | 忽略 |
| `Vivado 12-818 No files matched '*'` | 某个 fileset（`constrs_1`）在这套配置下为空 | 忽略（默认确实不加 XDC，见 §5） |
| **21 条 `Netlist 29-160 Cannot set property 'PACKAGE_PIN'/'iostandard'/'pullup'/'slew'/'drive'/'PIO_DIRECTION' ...`**（`-stage bit` 时出现） | 来自 PS7 **自动生成的** `soc_min_processing_system7_0_0.xdc`：它想给 **MIO** 脚设 PL 侧的引脚属性，但本机没有 board file（`get_board_parts *zed*` 为空），MIO 不是 PL 的 pin，所以设不上 | **无害但要知道**：MIO 是 PS 专用脚（UART1 在 MIO48/49），走 PS 硬核、不经过 PL 的 PACKAGE_PIN；位流照出。⚠ 但这**不能**当作"引脚都约束好了"的证据 —— 上板前的 MIO 电平常量（1.8 V bank）仍是硬件事实 |

### 7.3 **没有做到的事**（明确声明，别当成已做）

- **没有下载过位流、没有跑过 PS 侧软件** ⇒ B1' 的"COM13 看到 banner"**尚未验证**；
  位流在磁盘上（4,045,691 B）不等于板子上跑过；
- **没有跑过 `-srcset core` 的综合/实现**（SPEC §6 要求它最终能出位流）；
- **没有上过板**：`WNS/WHS` 是工具报的，MIO 的实际电平、COM13 的实际字节速率都没测过；
- 没有 ILA ⇒ 上板后不工作只能靠 `xsdb` 读寄存器排查（先把 `idx35/37/40` 和 `idx45` 读一遍）；
- 所有"线时间/fps"数字都是按 115200 算的**理论值**，没有在板上跑过吞吐测试。

---

## 8. 相关

| 要什么 | 看哪里 |
|---|---|
| 启动路径为什么这样定（以及什么时候重评） | [`../docs/决策_启动路径.md`](../docs/决策_启动路径.md) |
| `FCLK=36.111 MHz` 不变量 | `D:\FPGA_项目档案_20261128\01_状态与决策\04_决策_永远JTAG启动_重建.md` |
| 命令/数据帧/错误码 | [`../docs/协议_v1.md`](../docs/协议_v1.md) |
| 寄存器号表 | `docs/寄存器表_v1.md` + `board/rec_mmio.sv` 文件头（S2） |
| 老工程怎么建的（对照） | `build_project_ila.tcl`、`build_project_boot.tcl`（仓库根） |
| 归档里那条 BD 路的原始经验 | `docs/_legacy_11-22/AXI_总线化_6_7.md` §#7、`docs/_legacy_11-22/记录仪_HDMI_方案.md` §32 |

License: Apache-2.0（代码）/ CC BY 4.0（本文）
