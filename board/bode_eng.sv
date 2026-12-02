// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

/* =============================================================================
 * board/bode_eng.sv — J2 阶段 B 的**最小可用切片**：PL 侧自主扫频器
 * -----------------------------------------------------------------------------
 * 一句话：**arm 一次、后台自己跑完** —— N 个等比频点（N ≤ 256），每点改 AWG
 * 频率字 → 等 settle → 从 FIFO 弹 1024 个 ADC 样本 → 算 min/max（vpp）→ 存表。
 * 相位 / I-Q **不做**（相位仍由固件那条 ARM 路径给），扫频表只有幅值一列。
 *
 * 为什么需要它（结论抄自 docs/决策_J2_BODE.md §7，别在这里重开讨论）：
 *   1) 软核（RISC-V）**物理上到不了**这些寄存器：`soc_bus.sv:107` 的 MMIO 索引
 *      只有 6 位（`addr[7:2]`），`board_top.sv:335` 显式零扩展 ⇒ 软核只能看
 *      idx 0..63，而 16..63 已被 rv_deep/rv_bridge/rv_zip 占满 ⇒ **BODE 的寄存器
 *      只能落在 64..127 这一段（PS 专页），软核不参与**。这里的"自主"是
 *      **系统自主**（PL 自己扫），不是"软核自主"。
 *   2) ARM 侧 256 点扫频必然踩 2 s 私有看门狗（`决策_J2_BODE.md` §2）：所以
 *      "写描述字 + arm"必须**立刻返回**，扫的动作交给本模块在后台做。
 *   3) settle 从固件的 10 ms 降到可配的 1 ms（默认）是安全的：DDS 是相位累加器，
 *      改 `tuning` **不重置相位、也没有模拟瞬态**（awg_dds.sv 头 "频率" 一节），
 *      所以"等"只是在等 FIFO 里那些**改频之前采的旧样本**被排掉 —— 那一步由下面
 *      的 FLUSH 状态**确定性**完成，比固定等待更严格。
 *
 * ★ 寄存器面（PS 专页 idx72..78，由 board/rec_mmio.sv 译码；号是怎么选的见
 *   rec_mmio.sv 文件头 J2 那一段的核实记录）：
 *     72 BODE_CFG   RW  bit0 arm（写 1 触发一次） bit1 abort（写 1 停）
 *                       [23:8] settle_us（µs，0..65535，复位 1000 = 1 ms）
 *                       [7:2] 保留 0；[31:24] 保留 0
 *     73 BODE_F0    RW  起始频率 Hz（u32；> 0x00FF_FFFF 被钳到 0x00FF_FFFF）
 *     74 BODE_RATIO RW  等比因子 Q16（**与固件同口径**：f ← (f·ratio + 32768) >> 16）
 *     75 BODE_N     RW  点数（1..256；**不钳位**，越界由本模块在 arm 时报 cfg_err）
 *     76 BODE_AMP   RW  AWG 幅度（0..255，直送 awg_dds.amp）
 *     77 BODE_ST    RO  bit0 busy / bit1 done / bit2 cfg_err
 *                       bit3 pop_err / bit4 stall_err（本模块新增的两个"为什么停"）
 *                       [15:8]=已完成点数（**8 位，n=256 时饱和到 255**，见 §vpp 量纲后）
 *                       [23:16]=当前点索引
 *     78 BODE_TBL   RW  写 = 设表地址（0..255）；读 = 该点的 **12 位码值 vpp（0..4095）**
 *
 *   ★ BODE_TBL 为什么是**一个号**而不是 ADDR/DATA 两个号：本设计的扩展口
 *     **没有读选通**（`rec_mmio.sv` 读数据是纯组合窥视，只有 `ext_we`），
 *     所以"分成两个号"对硬件一点好处都没有 —— 地址照样得先锁进影子，而 DATA 号
 *     读的还是同一个影子。一个号 = 少一个号、少一处译码，语义就是"设地址、再窥视"。
 *     实现上**写地址那一拍就把该点锁进读寄存器**（下一拍起读回有效，见下面 §3 的表）。
 *
 * ★★ 分工写清楚（防止后人以为这里漏了一半功能）：
 *   · 本模块给的是**幅值**：每点 min/max → vpp = max − min，**单位是 12 位 ADC 码值**
 *     （见下面 §vpp 量纲；与固件 `a=`/`MEAS vpp` 同量纲）。
 *   · **相位 / re / im 不在这里**：仍由固件那条 ARM 路径（FFT/I-Q）给，硬件这条
 *     只为"表更细"（16 → 256 点）与"命令快返回"服务。
 *   · 固件那条路径会把末点**钉死**在 `SCOPE_BODE_F_HI`，本模块**不钉**：它就是
 *     纯粹的定点递推 `f(k) = f0·ratio^k`（差几 Hz 是 Q16 递推的截断，见 §2）。
 *
 * ★★ vpp 量纲（2026-12-02 上板暴露并修正 —— 这条是新读者最容易踩的坑）
 * -----------------------------------------------------------------------------
 * 症状：上板 `BODE auto` 的 `a=` 全在 **27 000 ~ 29 600**，而固件那条 ARM 路径的
 *   `a=` 是 **≈3126**（协议定义 = 12 位码值的时域峰峰值）—— 大了约 **13 倍**。
 *
 * 根因：**FIFO 里的样本是"12 位码左对齐的 16 位字"**（XADC 的 `do_[15:4]` 是码、
 *   低 4 位恒 0；`sw/ps/scope_v1.c:35` 与 `fifo_drain()` 的 `>>SCOPE_ADC_SHIFT`
 *   都是这个口径）。所以 `max-min` 直接拿 16 位字来算 = **16 × 12 位码的 vpp**
 *   （27 578 / 16 = 1724，正是"和 MEAS vpp≈2068 同量级"的那个数）。
 *
 * 修法（**只改 RTL 侧，固件不用动**）：min/max 直接在 **12 位码**上取 ——
 *       samp12 = fifo_data[15:4];
 *       if (samp12 < min_r) min_r <= samp12;   // min_r/max_r 是 logic [11:0]
 *       vpp    = max_r - min_r;                // 天然就是 12 位码值的 vpp
 *   好处：① 与固件 `a=`/`MEAS vpp`/`FMT 6` 的 `min/max` 逐位同口径；
 *         ② 出口不再需要"再右移 4"（少一个 16 位减法 + 移位，表里也不会出现
 *            `65520>>4=4095` 这种贴边的中间量）；
 *         ③ 每个样本的低 4 位本来就恒 0 ⇒ `(max-min)>>4` 与 `(max>>4)-(min>>4)`
 *            在数学上相等，这里取了后者，语义更直白。
 *
 * 与固件 `a=` 的**剩余差异不是量纲问题**（量纲已经一致）：板上的 1724 对 3126
 * 差 1.8×，而固件自己的 `a=`(3126) 与 `MEAS vpp`(2068) 之间本来就差 1.5× ——
 * 那是"两条路径的波形（sine vs 当前 idx22 残留的 shape/offset/amp）、窗口、
 * 模拟环路增益"的差别，属于固件/上位机的口径核对，本模块不再掺和。
 *
 * ★ `a=` 在 256 点里近乎一条平线（27.5k~29.6k，末端微扬）：**不是跨点累加**。
 *   `min_r/max_r` 在 arm 与每个点的 S_TUNE 都重置（两处都在代码里，见 §1/§4），
 *   而且 `sim/tb_bode_eng.sv` 的 T2 拿 8 个**互不相同**的参考 vpp 逐点比对过
 *   （181/40/21/967/1085/14/25/1625，全中）—— 跨点累加不可能通过那条。
 *   平线是因为"DAC→ADC 直连"这条回路的增益本来就平（固件那条路径同样平，
 *   ±20/3126 = 0.6%）；末端微扬是低频点覆盖不足一个整周期（100 Hz 时
 *   1024 样本 = 0.88 周期 ⇒ vpp 只剩 ~97%）的物理效应。
 *
 * ★★★ 时序：`tuning` 的 2:1 mux **必须先打一拍再交给 awg_dds**（这条最容易翻车）
 *   `docs/决策_100MHz可行性.md` 记着：全设计 10 条最差 setup 路径**全部**在 `u_awg`
 *   （`ph_reg[0] → code_reg[2]`，26.207 ns，WNS 只剩 +0.854 ns）。给频率字加一级
 *   mux 等于把"PS 写口 / 本模块"这条新的组合路径塞进 `awg_dds` 的输入端，而
 *   `tuning` 在 DDS 里直接进 `inc`（→ 相位加法器 → 查表 → DSP 乘法），所以：
 *       **mux 的输出必须先打进一拍寄存器，再把寄存器输出接到 awg_dds.tuning。**
 *   频率字延迟 1 拍**无害**（相位累加器只关心`每个 sample_tick 加多少`，晚一拍
 *   只是晚一拍开始，settle 之后完全等价）。这条不在本文件里实现 —— 落点是
 *   `board/board_top_ps_rec.sv` §3e 的 `awg_tuning_q`（那里连 `amp` 一起打拍，
 *   因为 `amp` 也进 awg_dds 的乘法链 `amp_scale`）。
 *   ★ 本模块自己的 `tuning` 输出是**寄存器输出**（在 always_ff 里赋值），
 *     mux 的另一个输入 `dds_tuning`（idx51 的影子）本身就是寄存器
 *     （`rec_mmio.sv` 的 `dds_tuning_r`），所以板级那一级打拍之后，
 *     `awg_dds.tuning` 前面只有 **2 个 D 触发器串联**、没有组合逻辑。
 *
 * ★★ FIFO / `frame_grab` 的互斥（**做了互斥，不是留给固件串行化**）
 *   取数**复用现有弹出通路**（`main` 侧 `adc_rd_en` / 采样器 `do_rd` 那条），
 *   没有另开采样路径：本模块只输出 `fifo_pop`（单拍），板级把它与 rec_mmio 的
 *   `adc_rd_en` **相或**后才进 `xadc_sampler.rd_en`（§3e）。数据就是
 *   `adc_rd_data`（= `mem[rp]` 的组合窥视，与 `rv_zip` 的 tap 抽头**同一个口径**：
 *   弹出那一拍的队头）。
 *   `ps_pop` 输入 = rec_mmio 的 `adc_rd_en`（**固件那一路**，`CAP`/`MEAS`/
 *   `RECORDER` 的 `fifo_drain()` 就是它）。策略：
 *       **busy 期间只要出现一次外部弹出 ⇒ 立刻收工**（busy=0、done=0），
 *       置 `pop_err`（ST.bit3），已经完成的点保留在表里、`ndone` 是对的。
 *   为什么这么定：
 *     1) 别人的弹出会**从我们的捕获窗口里偷走一个样本** —— 我们无法区分"偷走的"
 *        与"自己弹的"以外的东西，继续跑下去会得到一张**看似完整、其实少样本**的
 *        表。这种静默错表比"停下来报错"坏得多（同 W7 `rvz=badcmp` 的教训）。
 *     2) 反过来让本模块去**挡** PS 的弹出（busy 时丢弃 idx38.bit2）会改掉
 *        `rec_mmio` 既有契约 —— `idx38` 的位语义是被上板判据钉死过的（H3），
 *        为 BODE 改它不值。所以"不挡、但一撞就停"是最小侵入的互斥。
 *   固件那份"串行化"仍然需要（BODE 期间别发 `CAP`/`MEAS`）：本模块只是把
 *   "违规时的后果"从**静默错表**变成**可见的 pop_err + done=0**。
 *   ★ 与 W7 的 tap（`rv_zip`）不冲突：tap 只在固件写 idx32 arm 之后才记，
 *     而固件在 BODE 期间不 arm（`sw/ps/scope_v1.c` 的 `g_bode_busy` 段落）。
 *
 * ★ 采样看门狗（`stall_err`，ST.bit4）：CAP 状态里如果**连续 `4·period + 64` 拍
 *   没有一个样本**（period = idx64 的那个"拍/样本"），就认为采样停了
 *   （`GCTL.STOP`、块门控已填满、ADC 没使能…）⇒ 收工 + 置位，而不是无限 busy。
 *   没有它，一次"忘了开采样"就会让固件轮询到自己的 2 s 看门狗，现场无法区分
 *   "硬件卡死"和"配置没开"。
 *
 * ★ 定点运算（Hz → 相位字），**一次都不能含糊**：
 *   awg_dds 的细调是 `f = tuning·fs/2^32`，`fs = CLK_HZ/period`，所以
 *       tuning = round(f · 2^32 / fs) = round(f · period · 2^32 / CLK_HZ)
 *   本模块把它拆成"一个常量 × 一次乘法"：
 *       RQ       = floor(2^48 / CLK_HZ)                ← localparam，编译期算
 *       inc_q16  = period · RQ                          ← = 2^48·period/CLK_HZ
 *       tuning   = (f · inc_q16 + 32768) >> 16          ← 四舍五入
 *   误差：RQ 的 +1 取整被 period 放大 ≤ 4095，摊到 `>>16` 之后 ≤ f/16 LSB，
 *   相对误差 < 2e-6（58 kHz 处 < 0.12 Hz）。**没有再引入除法器**，也没有
 *   DSP 级联的长路径 —— 每个点只算一次（TUNE 状态），一次 24×44 乘法。
 *   ★ 频率误差的第二项是 **CLK_HZ 这个参数本身**：板级实际 fclk 的两次文档值
 *     是 36,111,000（`board_top_ps_rec` 的 CLK_HZ）与 36,324,338（固件实测），
 *     差 0.59% ⇒ 扫频点的**绝对频率**有 0.6% 的系统误差。幅值扫频对这个不敏感；
 *     要绝对准就由上位机按实测 fs 缩放 `BODE_F0`（本模块不做在线标定）。
 *
 * ★ 定点递推（频率序列，**与固件逐位同口径**）：
 *       f(0) = BODE_F0
 *       f(k+1) = (f(k)·BODE_RATIO_Q16 + 32768) >> 16      ← 固件 bode_freq_list 的写法
 *   每步都把 f 钳在 [1, 0x00FF_FFFF]（24 位）：下限 1 Hz 是为了不让 `tuning`
 *   退化成 0（**`tuning == 0` 在 awg_dds 里是"交还软件 DAC"的语义，不是一个频率**），
 *   上限 24 位是"远超 Nyquist（fs/2 ≈ 58 kHz）"的兜底，同时把乘法宽度钉死。
 *
 * ★ 表（256×16）：标准**简单双口**。写口 = 本模块每点写完 vpp；读口 = PS 分页读，
 *   **寄存器读**（写地址那一拍把该点锁进读寄存器，下一拍起读回有效并保持到下一次
 *   写地址）。为什么不做组合读：① 组合读会从 LUTRAM 一路穿到 rec_mmio 的读 mux
 *   再进 AXI 读寄存器，白送一条长组合路径；② "always_comb 读数组 + initial 初始化"
 *   在 iverilog 里只会在**地址变化**时重算，复位后第一次读会拿到 X。
 *   未写过的点读 0（`initial` 把表清零 ⇒ 仿真里不会读到 X，综合成 INIT）。
 *   ★ 代价（写在这里就是契约）：**扫频进行中读表是旧值** —— 表的读写是同一块
 *     RAM 的两个口，本模块写完某点后，PS 必须重新写一次 `BODE_TBL` 的地址
 *     才能把这个点的**新**值锁进读寄存器。正常用法是等 `done=1` 再逐点读。
 *
 * ★ 复位：全部状态/表回 0；`tuning/amp` 输出回 0 ⇒ **上电不抢 DAC**
 *   （`owns = busy`，复位后 busy=0，板级 mux 选 PS 的 idx51）。
 *
 * ★★ §偏离（**与任务说明书的差异，逐条列出，没有偷偷改契约**）
 *   1) **号段**：说明书说"取 72..79 里空闲的 4~5 个"，实际这条寄存器面需要 **7 个**
 *      号（CFG/F0/RATIO/N/AMP/ST/TBL）。定 **72..78**，79 留空。核实依据写在
 *      `rec_mmio.sv` 文件头 "J2" 段：RTL 侧 72..79 一个都没被译码；只有
 *      `docs/决策_ETS_TDC方案.md:49` 有一条**文档级计划**想用 72..75（TDC 直方图，
 *      RTL 一行没有）。⇒ **以后 TDC 真要落地，它的计划号应挪到 80..83**，
 *      这是文档任务，不在本次范围。
 *   2) `BODE_TBL` 用**一个号**（而不是 ADDR/DATA 两个）：本设计扩展口没有读选通，
 *      拆两个号拿不到任何好处（见上 §寄存器面）。写 = 设地址，读 = 该点 vpp；
 *      写地址的**同一拍**就把该点锁进读寄存器（下一拍起读回有效，直到下一次写地址）。
 *   3) `cfg_err` 的判据在说明书的 3 条（N=0 / N>256 / ratio=0）之外**多了第 4 条：
 *      `f0 == 0`**。理由：`tuning == 0` 在 awg_dds 里不是一个频率，而是 **H4 的
 *      "交还软件 DAC"** 语义（`run = en | (tuning != 0)`），放它过去只会得到一条
 *      平直采集 + 一个说不清的状态。
 *   4) `BODE_ST` 的 bit3/bit4（`pop_err` / `stall_err`）是**新增的两个状态位**
 *      （说明书的 ST 只定义了 bit0..bit2 与两个计数段，bit3..bit7 空着）。
 *      加它们是因为"为什么停了"必须能从寄存器面上看见，否则一次 abort/超时在
 *      固件侧看起来与"还没跑完"分不开。
 *   5) 互斥策略选了**"一撞就停 + pop_err"**，而不是"busy 时挡掉 PS 的弹出"
 *      （会改 idx38 的既有契约）也不是"完全交给固件串行化"（那样违规时得到的是
 *      一张静默少样本的表）。详见上面 §互斥。
 *   6) `settle` 是**每个点都一样**的固定值（说明书的"可配，默认 1 ms"），
 *      没有跟固件那样"每点按频率算 ≥5 个周期"—— 因为 DDS 没有模拟瞬态，
 *      而这个固定的等 + 确定性的 FLUSH 已经足够（§为什么需要它 第 3 条）。
 *   7) 硬件**不钉末点**（固件 `bode_freq_list()` 会把最后一个点钉到 F_HI）。
 *      本模块是纯递推，末点就是 `f0·ratio^(N-1)`（差几 Hz 是 Q16 截断）。
 *      要"末点严格等于某个值"应由上位机/固件反算 ratio —— 那是固件任务。
 *   8) 扫频期间 PS 写 `idx51`/`idx22.amp` **不生效**（mux 选 bode）：这是 mux 的
 *      必然结果，写进去的影子仍在，扫完立刻生效。
 *   9) `BODE_ST[15:8]`（ndone）**饱和到 255**，不扩成 9 位。理由：扩位要把 `cur`
 *      从 [23:16] 挪走、固件同步改，而"n=256 时显示 0"是个显示问题（取表靠
 *      `done=1` + `BODE_N`）。**要精确 256 的话**这才是该做的改动：
 *        BODE_ST = {7'b0, ndone9[8:0], 7'b0, cur8, 3'b0, err..., busy}
 *      即 ndone 占 [16:8]、cur 占 [24:17] —— 需要固件一起改，留给下一轮。
 *  10) **vpp 的量纲是 12 位 ADC 码值**（不是 FIFO 里的 16 位左对齐字）。这条是
 *      上板后按固件 `a=` 的实测口径改的：见上面 §vpp 量纲。改的是"取 min/max 的
 *      位选"，**寄存器面/位宽/协议一个字都没动**（表值仍是 16 位字段，只是值域
 *      从 0..65520 变成 0..4095）。
 * ============================================================================= */
`default_nettype none

module bode_eng #(
    /* 期望的 fclk（Hz）。板级传 `board_top_ps_rec` 的 CLK_HZ（同源），
     * 用来把 Hz 换成相位字（见文件头 §定点运算）。 */
    parameter int CLK_HZ     = 36_111_000,
    /* 1 µs 多少拍 = floor(CLK_HZ/1e6)。settle 的 µs 预分频就靠它。 */
    parameter int CYC_PER_US = CLK_HZ / 1_000_000,
    /* 每点抓多少个 ADC 样本 */
    parameter int CAP_NS     = 1024,
    /* 表深（点数上限） */
    parameter int MAX_PTS    = 256
) (
    input  wire         clk,
    input  wire         rst,

    /* ---- 描述字（全部是 board/rec_mmio.sv 的影子，复位 0）---- */
    input  wire [31:0]  cfg_f0,          // idx73 起始频率 Hz
    input  wire [31:0]  cfg_ratio_q16,   // idx74 等比因子 Q16
    input  wire [ 8:0]  cfg_n,           // idx75 点数（1..256；0 与 >256 都算错）
    input  wire [ 7:0]  cfg_amp,         // idx76 AWG 幅度
    input  wire [15:0]  cfg_settle_us,   // idx72[23:8] settle（µs，0 = 不等）
    input  wire         cfg_arm,         // idx72.bit0：**单拍**（写 1 就触发一次）
    input  wire         cfg_abort,       // idx72.bit1：**单拍**
    input  wire [15:0]  sample_period,   // idx64：每样本多少拍（只给看门狗定标）
    input  wire [ 8:0]  sample_rate_div, // idx48 RATE_DIV：1..256（同上，看门狗要乘它）

    /* ---- FIFO 弹出通路（与 frame_grab 共用，见文件头 §互斥）---- */
    input  wire [10:0]  fifo_level,      // xadc_sampler.level
    input  wire [15:0]  fifo_data,       // xadc_sampler.rd_data（队头，组合窥视）
    output logic        fifo_pop,        // 单拍弹出请求
    input  wire         ps_pop,          // 固件那一路的弹出（rec_mmio.adc_rd_en）

    /* ---- AWG（板级再与 PS 的 idx51/idx22 做 2:1 mux，并**打一拍**）---- */
    output logic [31:0] tuning,          // 当前点的相位增量
    output logic [ 7:0]  amp,            // idx76 的影子（改点时才更新）
    output logic        owns,            // 1 = 本模块在驱动 tuning/amp（= busy）

    /* ---- 结果表分页读口（PS：写 = 设地址，读 = 该点 vpp）---- */
    input  wire [ 7:0]  tbl_addr,        // 写 TBL 那一拍的地址
    input  wire         tbl_wr,          // 单拍：锁地址（下一拍起读回有效）
    output logic [15:0] tbl_rdata,       // 当前地址那个点的 vpp

    /* ---- 状态（rec_mmio 打包成 idx77 BODE_ST）---- */
    output logic        busy,
    output logic        done,
    output logic        cfg_err,
    output logic        pop_err,
    output logic        stall_err,
    output logic [ 7:0] ndone,           // 已完成点数
    output logic [ 7:0] cur              // 当前点索引
);

    /* =========================================================================
     * 0) 参数换算 / 常量
     * ====================================================================== */
    localparam int unsigned CAP_LAST  = CAP_NS - 1;
    localparam int unsigned US_MAX    = (CYC_PER_US <= 1) ? 1 : CYC_PER_US;
    /* FLUSH 的有界上限（拍 = 连续弹出次数）：CAP_NS + 64 足够排空一整个 FIFO。 */
    localparam int unsigned FLUSH_LIMIT = CAP_NS + 64;

    /* RQ = floor(2^48 / CLK_HZ)：64 位上下文里算，赋值截到 32 位。
     * 36.111 MHz ⇒ RQ = 7,794,046（23 位）。CLK_HZ 只要 ≥ 4 MHz 就装得下，
     * 板上是 36.111 MHz。 */
    localparam logic [31:0] RQ = (64'h1_0000_0000_0000 / CLK_HZ);

    /* 状态编码 */
    localparam logic [2:0] S_IDLE   = 3'd0,   // 空闲 / 等 arm
                           S_TUNE   = 3'd1,   // 算下一点的频率字（1 拍）
                           S_SETTLE = 3'd2,   // 等 settle（cfg_settle_us 微秒）
                           S_FLUSH  = 3'd3,   // 把改频之前的陈旧样本弹干净
                           S_CAP    = 3'd4,   // 抓 CAP_NS 个样本、累 min/max
                           S_STORE  = 3'd5,   // 写表（1 拍）
                           S_DONE   = 3'd6;   // 跑完（done=1，等下一次 arm/abort）

    /* =========================================================================
     * 1) 寄存器
     * ====================================================================== */
    logic [ 2:0] st;

    logic [ 8:0] n_r;              // 点数（9 位：能装 0..511，好判 >256）
    logic [31:0] ratio_r;          // 等比因子 Q16
    logic [15:0] settle_r;         // settle（µs）
    logic [23:0] f_cur;            // 当前点频率（24 位钳位，见文件头）
    logic [ 8:0] k_r;              // 当前点索引（9 位，好做 k+1 == n）
    logic [ 8:0] k_p1;             // k_r + 1（组合）

    logic [15:0] settle_cnt;       // 还剩多少 µs
    logic [ 7:0] us_cnt;           // µs 内的拍计数
    logic [10:0] cap_cnt;          // 已抓样本数
    logic [23:0] wd_cnt;           // 采样看门狗的"多久没样本"计数
    /* ★ 量纲（2026-12-02 上板修正，见文件头 §vpp 量纲）：
     *   min/max 存的是 **12 位 ADC 码值**，不是 FIFO 里那个 16 位左对齐字。
     *   ADC 结果是左对齐的：12 位码在 `do_[15:4]`（低 4 位恒 0，固件
     *   `sw/ps/scope_v1.c:35` 也是这么写的），所以直接比较 `fifo_data[15:4]`
     *   ⇒ 表里的 vpp 天然就是"12 位码值的峰峰值"，与固件 `a=`/`MEAS vpp` 同量纲，
     *   不需要出口再右移（那样还会多一次 16 位减法 + 移位）。 */
    logic [11:0] min_r, max_r;     // 本点的 min/max（12 位码值）
    logic [11:0] samp12;           // 当前弹出样本的 12 位码值

    assign samp12 = fifo_data[15:4];

    logic [ 7:0] ndone_r, cur_r;
    logic        busy_r, done_r, cfg_err_r, pop_err_r, stall_err_r;

    assign k_p1 = k_r + 9'd1;

    /* =========================================================================
     * 2) 定点：频率 → 相位字（文件头 §定点运算）
     * ====================================================================== */

    /* period 的硬窗口（与 rec_mmio idx64 的钳位一致，这里再钳一次：
     * 本模块可能被别的 TB/集成直接驱动，不能假设上游钳过）。
     * ★ 低 12 位先在外面切好：iverilog 对 always_* 内的**常量位选**只发一句
     *   `sorry: constant selects ... all bits will be included`（本仓库的老坑，
     *   见 rec_mmio.sv 里 deep_st_w / adc_last_b 的同一处理）。 */
    logic [11:0] sp_lo;
    assign sp_lo = sample_period[11:0];

    logic [11:0] period_c;
    always_comb begin
        if      (sample_period < 16'd8)    period_c = 12'd8;
        else if (sample_period > 16'd4095) period_c = 12'd4095;
        else                               period_c = sp_lo;
    end

    /* 每 Hz 的相位增量（Q16）= period·2^48/CLK_HZ。
     * 12 位 × 32 位 = 44 位（真实值 @36.111 MHz、period≤4095 时 ≤ 2^35）。 */
    logic [43:0] inc_q16;
    always_comb begin
        inc_q16 = period_c * RQ;
    end

    /* 每点的看门狗上限：4 个**进 FIFO 的**采样周期 + 64 拍余量。
     * ★ 必须乘 RATE_DIV（idx48）：抽取比 R 时"进 FIFO 的样本"每 R 次转换才来一个，
     *   间隔 = period×R 拍。漏了它，`RATE 1 256` 一档（≈80 k 拍/样本）会在 CAP 里
     *   被自己误判成"采样停了"（stall_err 假报警）。
     *   period≤4095、R≤256 ⇒ 上限 ≤ 4×4095×256 + 64 < 2^23。 */
    logic [23:0] wd_limit;
    logic [ 8:0] rd_c;
    always_comb begin
        rd_c     = (sample_rate_div == 9'd0) ? 9'd1 : sample_rate_div;
        wd_limit = ({4'd0, period_c} * {3'd0, rd_c} * 24'd4) + 24'd64;
    end

    /* f (Hz, 24 位) → tuning (32 位相位增量)，四舍五入，见文件头。
     * ★ 这是本模块**唯一**的组合长路径（24×44 乘法 + 加法 + 钳位），只在
     *   S_TUNE / arm 那一拍用一次；不变量：`tuning` 一定是寄存器输出。 */
    function automatic logic [31:0] tun_of(input logic [23:0] f_hz);
        logic [67:0] prod;
        logic [51:0] q;
        begin
            prod = f_hz * inc_q16;                 // 24 + 44 = 68 位
            q    = (prod + 68'd32768) >> 16;       // 四舍五入到整数 LSB
            if      (q > 52'h000F_FFFF_FFFF) tun_of = 32'hFFFF_FFFF;
            else if (q == 52'd0)                  tun_of = 32'd1;   // 见文件头：0 不是一个频率
            else                                  tun_of = q[31:0];
        end
    endfunction

    /* f(k+1) = (f(k)·ratio + 32768) >> 16，与固件 bode_freq_list 逐位同口径。
     * 钳在 [1, 0x00FF_FFFF]。 */
    function automatic logic [23:0] f_next_of(input logic [23:0] f_hz,
                                             input logic [31:0] r_q16);
        logic [55:0] prod;
        logic [23:0] v;
        logic [39:0] q;
        begin
            prod = f_hz * r_q16;                   // 24 + 32 = 56 位
            q    = (prod + 56'd32768) >> 16;       // 40 位
            if      (q == 40'd0)                 v = 24'd1;
            else if (q > 40'h00_00FF_FFFF)       v = 24'hFF_FFFF;
            else                                 v = q[23:0];
            f_next_of = v;
        end
    endfunction

    /* f0 的钳位（0 在 arm 时已被拒掉，这里只做 24 位上限）。
     * ★ 低 24 位先在外面切：always_comb 里的常量位选会让 iverilog 报 sorry。 */
    logic [23:0] f0_lo;
    assign f0_lo = cfg_f0[23:0];

    logic [23:0] f0_c;
    always_comb begin
        f0_c = (cfg_f0 > 32'h00FF_FFFF) ? 24'hFF_FFFF : f0_lo;
    end

    /* =========================================================================
     * 3) 结果表：256×16，写 = 本模块，读 = PS 分页（**寄存器读**，见文件头 §表）
     * ====================================================================== */
    logic [15:0] tbl_ram [0:MAX_PTS-1];
    /* 表里的值 = 本点 12 位码值的峰峰值（max - min），0..4095。
     * ★ 不在这里再右移：min/max 已经是在 12 位码上取的（见 §1 的 min_r/max_r），
     *   所以 `max_r - min_r` 就是"12 位码值的 vpp"，与固件 `a=` 同量纲。 */
    logic [15:0] vpp_now;

    assign vpp_now = (max_r >= min_r) ? ({4'd0, max_r} - {4'd0, min_r}) : 16'd0;

    /* 上电清零：仿真里"没写过的点"必须是 0 而不是 X（综合成 INIT_xx，
     * 与 deep_mem 的 `initial` 用法同一套）。 */
    integer ti;
    initial begin
        for (ti = 0; ti < MAX_PTS; ti = ti + 1) tbl_ram[ti] = 16'd0;
    end

    always_ff @(posedge clk) begin
        if (st == S_STORE) tbl_ram[k_r[7:0]] <= vpp_now;
    end

    /* 读口：**寄存器读**，用"写地址那一拍的新地址"当读地址。
     * 为什么不用组合读：① 组合读会从 LUTRAM 一路穿到 rec_mmio 的读 mux 再进 AXI
     * 读寄存器，白送一条长组合路径；② iverilog 对"always_comb 读数组 + initial
     * 初始化数组"只会在**地址变化**时重算，复位后第一次读会读到 X（本台子踩过）。
     * 寄存器读的语义 = "设地址那一拍把该点锁进读寄存器"，下一拍起读回有效，
     * 之后一直保持到下一次写地址 —— 与文件头 §寄存器面 的说法一字不差。
     * 综合上这是标准的简单双口 RAM（写口 = 本模块、读口 = PS 分页）。 */
    always_ff @(posedge clk) begin
        if (rst)          tbl_rdata <= 16'd0;
        else if (tbl_wr)  tbl_rdata <= tbl_ram[tbl_addr];
    end

    /* =========================================================================
     * 4) 步骤/状态机
     * -------------------------------------------------------------------------
     * 每个点的固定节奏（A = arm 时、B = 后续点）：
     *   A: arm ──(1 拍算 tuning)──> SETTLE ─> FLUSH ─> CAP ─> STORE
     *   B: STORE ─> TUNE(1 拍) ─> SETTLE ─> FLUSH ─> CAP ─> STORE …
     * 为什么 TUNE 单独一拍：`f_next_of` 与 `tun_of` 是**两级乘法**，串在同一个
     * 时钟周期里会变成一条 24×32×44 的长路径（本设计 WNS 只剩 0.854 ns，
     * 全在 u_awg）—— 拆成两拍各自只用一级乘法，且它们每点只跑一次，
     * 256 点才多 256 拍（= 7 µs @36 MHz），换来的时序余量是白赚的。
     * arm 那一拍只需要一级（f0 是输入，不是递推结果），所以不占 TUNE。
     * ====================================================================== */

    /* arm 的合法性（文件头 §寄存器面：N=0 / N>256 / ratio=0 是主判据，
     * f0=0 是**新增**的第 4 条 —— 理由：`tuning=0` 在 awg_dds 里的语义是
     * "交还软件 DAC"，不是一个频点，放它过去会得到一条平直的采集） */
    logic arm_bad;
    always_comb begin
        arm_bad = (cfg_n == 9'd0) || (cfg_n > 9'd256)
                  || (cfg_ratio_q16 == 32'd0) || (cfg_f0 == 32'd0);
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            st          <= S_IDLE;
            n_r         <= 9'd0;
            ratio_r     <= 32'd0;
            settle_r    <= 16'd0;
            f_cur       <= 24'd0;
            k_r         <= 9'd0;
            settle_cnt  <= 16'd0;
            us_cnt      <= 8'd0;
            cap_cnt     <= 11'd0;
            wd_cnt      <= 24'd0;
            min_r       <= 12'hFFF;
            max_r       <= 12'h000;
            ndone_r     <= 8'd0;
            cur_r       <= 8'd0;
            busy_r      <= 1'b0;
            done_r      <= 1'b0;
            cfg_err_r   <= 1'b0;
            pop_err_r   <= 1'b0;
            stall_err_r <= 1'b0;
            tuning      <= 32'd0;
            amp         <= 8'd0;
        end else begin
            /* ---- 优先级：外部弹出(互斥) > abort > arm > 状态机 ----
             * 三个事件都是**不同寄存器**里的单拍选通，同拍撞上的概率极低，
             * 但顺序必须写死（这里 abort 赢 arm：一次写里两个位都置时"停"优先，
             * 与 rec_mmio 里 idx65 abort 的写法同型）。 */
            if (busy_r && ps_pop) begin
                /* ★ 互斥：固件那一侧抢弹了一个样本 ⇒ 本次捕获窗口已不可信。
                 * 立刻收工（保留已完成的点），把原因留在 pop_err 里。
                 * 这一条**不做**"继续跑"，见文件头 §互斥 的理由 1。 */
                pop_err_r <= 1'b1;
                busy_r    <= 1'b0;
                done_r    <= 1'b0;
                st        <= S_IDLE;
            end else if (cfg_abort) begin
                /* abort 立刻停：busy=0、done=0（错误位与表不动，见文件头）。
                 * 空闲时 abort 等价于"清 done"，与 idx65.bit2 的 abort/clear 同型。 */
                busy_r <= 1'b0;
                done_r <= 1'b0;
                st     <= S_IDLE;
            end else if (cfg_arm) begin
                /* 每次 arm 写都把 done 清 0（"我开始新一轮了"），被拒的 arm 也一样 */
                done_r <= 1'b0;
                if (busy_r) begin
                    /* 忙时 arm 被忽略（不重启、不报错）：固件要先 abort。
                     * 为什么不是"隐式重启"：重启会丢掉正在写的那个点却把
                     * busy 继续拉高，固件无法从 ST 分辨"新一轮"与"旧一轮"。 */
                end else if (arm_bad) begin
                    /* 配置不合法：不启动，只置 cfg_err（粘滞到下一次成功 arm/复位） */
                    cfg_err_r <= 1'b1;
                    busy_r    <= 1'b0;
                    st        <= S_IDLE;
                end else begin
                    cfg_err_r   <= 1'b0;
                    pop_err_r   <= 1'b0;
                    stall_err_r <= 1'b0;
                    busy_r      <= 1'b1;
                    n_r         <= cfg_n;
                    ratio_r     <= cfg_ratio_q16;
                    settle_r    <= cfg_settle_us;
                    k_r         <= 9'd0;
                    cur_r       <= 8'd0;
                    ndone_r     <= 8'd0;
                    f_cur       <= f0_c;
                    tuning      <= tun_of(f0_c);
                    amp         <= cfg_amp;
                    cap_cnt     <= 11'd0;
                    wd_cnt      <= 24'd0;
                    us_cnt      <= 8'd0;
                    min_r       <= 12'hFFF;
                    max_r       <= 12'h000;
                    if (cfg_settle_us == 16'd0) st <= S_FLUSH;
                    else begin
                        settle_cnt <= cfg_settle_us - 16'd1;
                        st         <= S_SETTLE;
                    end
                end
            end else begin
                case (st)
                    /* ---------------------------- 空闲 ---------------------------- */
                    S_IDLE: ;

                    /* ------------------------ 算下一点的频率字 --------------------- */
                    S_TUNE: begin
                        tuning  <= tun_of(f_cur);      // ← 第二级乘法（只在这里）
                        cap_cnt <= 11'd0;
                        wd_cnt  <= 24'd0;
                        us_cnt  <= 8'd0;
                        min_r   <= 12'hFFF;
                        max_r   <= 12'h000;
                        if (settle_r == 16'd0) st <= S_FLUSH;
                        else begin
                            settle_cnt <= settle_r - 16'd1;
                            st         <= S_SETTLE;
                        end
                    end

                    /* ---------------------------- 等 settle ----------------------- */
                    /* settle_us 个 µs（预付 0..CYC_PER_US-1 拍的分频相位）。
                     * 注意 settle 期间**不弹 FIFO**：让旧的样本继续积在 FIFO 里，
                     * 交给下一个状态一次性排掉（比"边等边弹"更容易推理）。 */
                    S_SETTLE: begin
                        if (us_cnt == (US_MAX - 1)) begin
                            us_cnt <= 8'd0;
                            if (settle_cnt == 16'd0) st <= S_FLUSH;
                            else                     settle_cnt <= settle_cnt - 16'd1;
                        end else begin
                            us_cnt <= us_cnt + 8'd1;
                        end
                    end

                    /* ------------------------- 排空陈旧样本 ----------------------- */
                    /* 一边等一边每拍弹一个（弹出速率 ≫ 采样率 ⇒ 一定排得空）。
                     * 这是"settle 之后 FIFO 里每个样本都是改频之后采的"的**确定性**
                     * 保证（固件那条路径靠 `fifo_flush_stale()`，同一套思路）。
                     * 这里不会卡死：`fifo_pop` 在 level≠0 时恒为 1，所以最多
                     * FIFO 深度（1024）拍就空。 */
                    S_FLUSH: begin
                        /* 排空速率恒 ≥ 1 个/拍，而板上的写出速率 ≤ 1/(period×RATE_DIV) ≤ 1/8 拍
                         * （idx64 下限 8）⇒ 一定排得空。但 FSM 不能靠"不会发生"活着：
                         * 万一某个集成让写出 ≥ 排空（本仓库的 TB 用 prod_period=1 就能造出来），
                         * FLUSH 会永远出不去（busy 卡死）。所以**有界**：连续弹 CAP_NS+64 个还
                         * 没空 ⇒ 当成"采样太快/配置错"报案（stall_err），与 CAP 里等不到样本
                         * 同一套收尾。 */
                        wd_cnt <= (fifo_pop) ? (wd_cnt + 24'd1) : 24'd0;
                        if (fifo_level == 11'd0) st <= S_CAP;
                        else if (wd_cnt >= FLUSH_LIMIT) begin
                            stall_err_r <= 1'b1;
                            busy_r      <= 1'b0;
                            done_r      <= 1'b0;
                            st          <= S_IDLE;
                        end
                    end

                    /* ---------------------------- 抓样本 -------------------------- */
                    /* 每个弹出拍采一个：`fifo_data` 就是队头（与 rv_zip 的 tap 同口径）。*/
                    S_CAP: begin
                        if (fifo_level != 11'd0) begin
                            wd_cnt <= 24'd0;
                            if (samp12 < min_r) min_r <= samp12;
                            if (samp12 > max_r) max_r <= samp12;
                            if (cap_cnt == CAP_LAST) st <= S_STORE;
                            else                     cap_cnt <= cap_cnt + 11'd1;
                        end else if (wd_cnt >= wd_limit) begin
                            /* 采样停了（run=0 / 块门控满 / en=0）：收工 + 报 stall。
                             * 不这样做的话固件只能靠自己的 2 s 看门狗收场。 */
                            stall_err_r <= 1'b1;
                            busy_r      <= 1'b0;
                            done_r      <= 1'b0;
                            st          <= S_IDLE;
                        end else begin
                            wd_cnt <= wd_cnt + 24'd1;
                        end
                    end

                    /* ---------------------------- 写表 ---------------------------- */
                    /* 表写在同一拍由下面那个独立 always_ff 完成（`st == S_STORE`）。 */
                    S_STORE: begin
                        /* ★ ndone 是 **8 位**字段（BODE_ST[15:8]），n=256 时第 256 个点
                         * 会让它回绕成 0 —— 上板就撞到了（`bauto=2/0/256`，看起来像
                         * "一个点都没跑"）。这里**饱和到 255**：
                         *   · 位宽/位域一个都没动 ⇒ 固件现有的 `(st>>8)&0xFF` 不用改；
                         *   · 看真实点数请结合 `BODE_N`（=256）与 `done=1`，两者一起
                         *     读不会歧义；
                         *   · 想要"精确 256"就得把字段扩成 9 位（[16:8]），那要把
                         *     `cur` 从 [23:16] 挪走、固件同步改 —— 见文件头 §偏离 第 9 条。 */
                        if (ndone_r != 8'hFF) ndone_r <= ndone_r + 8'd1;
                        if (k_p1 == n_r) begin
                            busy_r <= 1'b0;
                            done_r <= 1'b1;
                            st     <= S_DONE;
                        end else begin
                            k_r   <= k_p1;
                            cur_r <= k_p1[7:0];
                            f_cur <= f_next_of(f_cur, ratio_r);   // ← 第一级乘法
                            st    <= S_TUNE;
                        end
                    end

                    /* ------------------------------ 跑完 -------------------------- */
                    S_DONE: ;

                    default: st <= S_IDLE;
                endcase
            end
        end
    end

    /* =========================================================================
     * 5) 输出
     * ====================================================================== */
    assign busy      = busy_r;
    assign done      = done_r;
    assign cfg_err   = cfg_err_r;
    assign pop_err   = pop_err_r;
    assign stall_err = stall_err_r;
    assign ndone     = ndone_r;
    assign cur       = cur_r;
    /* `owns` = busy：本模块**只在扫频期间**接管 tuning/amp。跑完/中止立刻交还
     * PS（idx51/idx22）—— 否则固件下一次 `AWG`/`DAC` 命令会被这里的旧值顶着，
     * 而 ST 里看不出"谁在驾车"。代价是 done 之后 AWG 回到固件最后一次写的状态，
     * 想留住末点频率就由固件自己写 idx51（tuning 值不在寄存器面里）。 */
    assign owns      = busy_r;

    /* 弹出请求：只有 FLUSH/CAP 两个状态要样本，且只在 FIFO 非空时发单拍请求
     * （与 `do_rd = rd_en && cnt != 0` 同义 —— 空 FIFO 的弹出在采样器里本来也
     * 会被忽略，这里再挡一次是为了让 `fifo_pop` 在 TB 里能直接当"取了一个"看）。 */
    always_comb begin
        fifo_pop = ((st == S_FLUSH) || (st == S_CAP)) && (fifo_level != 11'd0);
    end

endmodule

`default_nettype wire
