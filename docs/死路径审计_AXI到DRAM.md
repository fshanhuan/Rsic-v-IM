# 死路径审计：ARM（PS）→ DRAM 的 AXI 通路

> 写于 2026-12-11。执行者：lead。状态：**已落地并上板验收**（v1.14.0 / `core_v20`，
> 产品门槛 13/13、段 F 3/3；见 [`上板记录_v1.md`](上板记录_v1.md) §37）。
> 本文是 `sw/ps/ps_axil_test.c` / `ps_irq_test.c` / `riscv_loader.c` 头部 `@dead` 注记指向的那份说明。

---

## 1. 结论

这条通路在**位流里是活的**，在**软件里没有任何调用者**。

- 活的：`board_top_ps_rec.sv` 曾把 `AXIL_EN` 硬接成 `1`，于是 DRAM 变成 `dram_shared`
  （CPU 口 + AXI 借用口），并例化 `axil_slave` 与 `ps_ctrl`，BD 里 M00 从口占着 `0x4000_0000`。
- 死的：产品固件的 MMIO 基址是 `0x4001_0000`（`sw/ps/scope_v1.h:69` 的 `SCOPE_MMIO_BASE`），
  它**从不访问** `0x4000_0000`（DRAM）与 `0x4002_0000`（`ps_ctrl` 控制面）。

## 2. 三边对账

| 层 | 事实 | 出处 |
|---|---|---|
| RTL | `AXIL_EN(1)`；DRAM 走 `dram_shared`，例化 `axil_slave u_axil` + `ps_ctrl u_ps_ctrl` | `board/board_top_ps_rec.sv:242`（改前）、`board/board_top.sv:892`（`g_dram_axil` 支） |
| BD | M00_AXI @ `0x4000_0000`（SEG_DRAM）→ 该从口；M01 @ `0x4001_0000`（SEG_MMIO）→ rec_mmio | `fpga/build_min.tcl`（`core` 分支的 `_map`） |
| 固件 | `SCOPE_MMIO_BASE = 0x40010000`；`0x4000_0000` 只在**探针程序**里出现 | `sw/ps/scope_v1.h:69`；`ps_axil_test.c` / `ps_irq_test.c` / `riscv_loader.c` |
| 门禁 | 只有 `tb_axil_slave_ps` 这个**单模块 TB**；没有任何板级判据读 `0x4000_0000` | `scripts/offline_gate.ps1:606` |

补充：`ps_ctrl` 的 HOLD 早已被 MMIO 的 `idx62/idx63`（`rv_bridge` 那套）替代，
产品固件走的是 idx 通道，不经过这个 AXI 窗口。

## 3. 这条死路径的代价

1. `dram_shared` 让 CPU 的读地址/读数据/使能前面多一层仲裁 mux —— 在 **load 数据路径**上；
2. `axil_slave` 的 64 拍超时 FSM；
3. `ps_ctrl` 整个模块（MAGIC / SCRATCH / STATUS 寄存器组）；
4. BD 里多一个从口：IP 打包多一组 `s_axil_*` 端口、interconnect 多一个 master port。

BRAM 不变（DRAM 照旧是软核的数据存储器），省下来的是纯组合与寄存器逻辑。

## 4. 已做的改动（B 档）

| 文件 | 改动 |
|---|---|
| `board/board_top_ps_rec.sv` | `.AXIL_EN(1)` → **`.AXIL_EN(0)`**（带注释说明理由） |
| `fpga/build_min.tcl` | `core` 分支的 `_map` 里**摘掉 `SEG_DRAM`**（不再映射 `0x4000_0000`），只留 `SEG_MMIO` |
| `sw/ps/ps_axil_test.c`、`ps_irq_test.c`、`riscv_loader.c` | 文件头加 `@dead` 注记：窗口已移除，**不要再烧到板上** |

原文件备份：同目录 `*.bak_b_20261211`。

### 验证结果（2026-12-11 22:35）

| 检查 | 结果 |
|---|---|
| `iverilog -g2012 -t null -s board_top_ps_rec`（59 个 .sv） | **exit 0**（只有历史遗留的 `constant selects in always_*` sorry 提示） |
| `vivado -mode batch -source fpga/build_min.tcl -tclargs -srcset core -stage bd` | **`RESULT bd_validate = passed` / `RESULT build OK`**，约 75 s |
| BD 段表 | 只剩 `SEG_MMIO 0x40010000 4K`；`0x4000_0000` 已无映射 |
| 遗留提示 | 一条 `CRITICAL WARNING: [BD 41-1356] Slave segment </slave_0/s_axil/reg0> is not assigned` |

**关于那条 CRITICAL WARNING**：它是"该从口没有地址"的提示，正是本改动的目的（访问 `0x4000_0000`
走 DECERR 而不是挂死），validate 仍然 passed。脚本化 `exclude_bd_addr_seg` 试过两种写法都不成立：
未映射的段不在 Data 空间里（`get_bd_addr_segs -of_objects $space` 取不到），直接传段名又要求
address space，多传一个位置参数报 `[Common 17-165]`。要彻底消掉只能在 GUI 的 Address Editor 里
对该段点 **Exclude**。取舍：保留这条提示，不为了日志干净去动 BD 结构。

验证用的 scratch 工程留在 `artifacts/bdcheck_b5/`（`min_proj.xpr` 可直接打开看 Address Editor）。

### 为什么 BD 必须同时改（不能只改 `AXIL_EN`）

`AXIL_EN=0` 之后 `axil_slave` 不存在，`s_axil_*` 输出被钉死（`awready=0`）。
若 BD 仍把 `0x4000_0000` 映射到这个从口，PS 一旦读该地址就**永远等不到响应**，
把 AXI 互连锁死 —— 症状即 `build_min.tcl` §5.7 记的「第一次读不回、连 JTAG 都 halt 不进、只能断电」。

摘掉地址段之后，访问 `0x4000_0000` 由互连直接回 **DECERR → A9 data abort**，是可恢复的错误。

## 5. 功能等价性

```
cpu_rst_eff = cpu_rst | boot_busy | ps_hold | cpu_hold
```

- `PS_HOLD_INIT = 1'b0`（`board_top_ps_rec.sv:246`），且没有任何主机会写 HOLD
  ⇒ `ps_hold` 恒 `0` ⇒ `cpu_rst_eff` 退化成 `cpu_rst | boot_busy | cpu_hold`，与改前一致。
- `irq_ps_clr` / `alive_clr` 变恒 `0`：产品固件不用 PLIC、不读这两个标志位，可接受。
- `boot_busy` 由 `boot_loader`（`IROM_BOOT!=0` 时）或常量 `0` 驱动，与 `ps_ctrl` 无关。

## 6. 怎么验

```powershell
# 1) elaboration（秒级，不需要 Vivado）
iverilog -g2012 -t null -I rtl -I board -s board_top_ps_rec <rtl/*.sv + board/*.sv>

# 2) BD 段表与连接
vivado -mode batch -source fpga\build_min.tcl -tclargs -srcset core -stage bd

# 3) 重出位流后，确认 0x4000_0000 现在回 abort 而不是挂死
#    用全量设备固件里仍可到达的探针，或临时写一个只读一次 0x4000_0000 的小程序
```

## 7. 回滚

恢复 `*.bak_b_20261211` 三个文件即可；`AXIL_EN(1)` 与 `SEG_DRAM` 必须**成对**回滚，
不能只回一个（否则又回到「映射了但不响应」的挂死态）。

## 8. 未做（C 档，留待以后）

- 删 `board/dram_shared.sv` / `board/ps_ctrl.sv`（现在不再被例化，仅剩文件）；
- 删 `board_top.sv` 与 `board_top_ps_rec.sv` 的 `s_axil_*` 端口、BD 的 M00 口本身；
- 删 `sim/tb_axil_slave_ps.sv`（`axil_slave` 仍被 MMIO 路径 `u_mmio_bridge` 使用，模块不能删）；
- 删三个探针程序（现在只标记，因为 `sw/build_ps_app.ps1` 的默认 `-App` 仍是 `ps_axil_test`）。
- 另需核实：`build_min.tcl` 的 `mod` 分支仍写 `0x40000000 / 64K`，与 `board_top.sv`
  注释里的 256 KB（控制面 `0x4002_0000`）不一致 —— `mod` 是探针专用 srcset，暂不动。
