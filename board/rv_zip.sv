// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

/* =============================================================================
 * board/rv_zip.sv — W7 硬件半边：抽头(tap) 双缓冲 + 结果区 + 寄存器面 idx26..33
 * -----------------------------------------------------------------------------
 * 契约 = docs/规格_W7软核压缩.md §1/§2/§2.1/§3.1。本模块只做**数据搬运与握手**：
 * RISC-V 软核在 PL 里把一整帧（1024 点）压成 0.2–0.8 KB，ARM 只读压缩结果。
 * 压缩算法（RVZ-v1 残差/位打包/CRC32）在软核程序里，**不在本模块**。
 *
 * 两张存储体（都按同步 BRAM 模板写，读数据全部寄存，rd_data 组合路径上没有 RAM）：
 *   tap  2048×16 = 两半各 1024，写缓冲 = wr_sel、冻结缓冲 = rd_sel。
 *        写口吃 xadc_sampler 的**弹出**（pop_en/pop_data，不是 do_wr）；
 *        读口地址 = {rd_sel, tap_addr_r}，读数据打一拍。idx26 写 tap_addr_r，
 *        idx27 读 {16'h0, tap_rd}。
 *   res  1024×32，写口 = 软核 push（idx29）；读口地址 = PS 写的 idx28，
 *        读数据打一拍直接就是 idx29 的读视图（PS 拉压缩流用）。
 *
 * 冻结规则（§2.1）：
 *   · PS 写 idx32 = 武装（tap_arm=1, tap_cnt=0）—— 固件放在 flush 之后、drain 之前
 *   · 武装期间每**弹出** 1 个样本录 1 个；第 1024 个落盘那一拍：
 *       !tap_ready && !tap_busy ⇒ rd_sel <= wr_sel; wr_sel <= ~wr_sel;
 *                                  tap_ready <= 1; tap_seq <= sample_cnt[15:0]
 *       否则                     ⇒ tap_drop <= 1（不覆盖冻结缓冲）
 *   · 软核写 idx28 ⇒ tap_ready <= 0; tap_busy <= 1（"我取走这一帧了"）
 *   · 软核写 idx30 ⇒ tap_busy <= 0; res_done <= 1; pub_cnt++; res_err <= 0
 *   · PS 写 idx30（应答）⇒ res_done <= 0; tap_ready <= 0
 *   · acq_reset（GCTL.RESET）⇒ tap_ready <= 0; tap_drop <= 0（**不碰** res_done）
 *
 * ★ 三条必须守住的不变量：
 *   1) rd_data 是纯组合 mux，只认 idx26..33，其余给 0 —— 组合路径上没有 BRAM
 *      （tap/res 的读数据都是 always_ff 里的寄存器）。
 *   2) tap 的冻结半区**永远不被写**：rd_sel 复位成 1、wr_sel 复位成 0，
 *      之后每帧冻结时两者交换，任何时刻 wr_sel != rd_sel ⇒ 写地址与读地址的
 *      最高位不同，物理上就是两块不同的 1024×16。
 *   3) cpu_we 一个脉冲只 push 一个字：idx29 的 push 是单拍动作，写指针只 +1。
 *
 * ★ 地址对齐（与 NS=1024 契约绑死，写在这里免得以后有人拆）：
 *   tap 的写地址用的是 FIFO 的 `wp`（1024 环形）。因为每帧恰好 1024 个样本、
 *   且 ARM 每帧排空 1024 个，`wp` 在冻结那一刻恒 ≡ 0（每帧 1024 次写 ⇒ wp mod
 *   1024 不变；GCTL.RESET 清成 0），所以 tap[a] 就是 ARM 帧里的第 a 个样本。
 *   若固件改成"只排空一部分"或 NS != 1024，这个对齐就破了 —— 那是契约层面
 *   的违约，RTL 不做旋转补偿（§3.2 的 `rvz=skip` 就是防这个）。
 *
 * ★ 复位值：idx26..32 全 0（idx33 是常量 0x525A0001）。老位流没有 26..33，
 *   rec_mmio 读 0 ⇒ 固件据 idx33==0 跳过 W7（§2 最后一段）。
 *
 * ★ idx28 的两个写主（§2 表把它写成一个寄存器，但两边的语义不同）：
 *     PS  写 = 结果区**读**地址（`res_raddr_r`，驱动 BRAM 读口）
 *     CPU 写 = 结果区**写**指针（`res_wptr`）+ 清 tap_ready、置 tap_busy
 *   所以内部拆成两个寄存器，各自只被各自的写主改；idx28 的**读回**按表给
 *   "最近写入的地址"（`res_addr_view_r`，谁最后写就回谁）。程序不读 idx28，
 *   固件只在拉流时写它，两边互不干扰。
 * ============================================================================= */
`default_nettype none

module rv_zip #(
    // 与 xadc_sampler 的 FIFO_AW 一致（1024 深）。idx26/27 的地址域就是 [9:0]。
    parameter int FIFO_AW = 10
) (
    /* ★ 端口一律 `input wire` / `output logic`（与 rv_bridge.sv 逐字同风格）。
     *   不能写 `input logic`：本文件顶端有 `default_nettype none`，Vivado 会报
     *   [Synth 8-6735] "net type must be explicitly specified for 'clk'" —— 2026-12-01
     *   第一次 W7 构建就是死在这一条上（iverilog 不报，Vivado 才报）。 */
    input  wire                clk,
    input  wire                rst,

    /* ---- 读口：idx 来自 board_top_ps_rec 的"PS 优先"两主 mux（与 u_rv 同源）----
     * 读没有选通（与 rec_mmio/rv_bridge 一样是组合地址译码）。 */
    input  wire  [6:0]         rd_idx,
    output logic [31:0]        rd_data,

    /* ---- 软核**专用**读口（★ 2026-12-01 修并发抢读，见下面 rd_view 的注释）----
     * board_top_ps_rec 用它直接覆盖 ext_rdata，所以软核轮询 idx32/读 tap 时
     * 不会被"PS 正在发事务"那一拍抢走 idx。 */
    input  wire  [6:0]         cpu_rd_idx,
    output logic [31:0]        cpu_rd_data,

    /* ---- PS 写口（AXI-Lite 桥给的单拍 we + 原始地址/数据）---- */
    input  wire                ps_we,
    input  wire  [6:0]         ps_idx,
    input  wire  [31:0]        ps_wdata,

    /* ---- 软核写口（board_top 的 EXT_MMIO 扩展写口；只认 26..33）---- */
    input  wire                cpu_we,
    input  wire  [6:0]         cpu_idx,
    input  wire  [31:0]        cpu_wdata,

    /* ---- 采样器抽头（★ 抓的是 ARM 的**弹出**，不是 FIFO 写入）----
     * pop_en   = adc_rd_en && (level != 0)   ← 这一次 AXI 写真的弹出一个样本
     * pop_data = adc_rd_data                 ← 被弹出的那个样本（FIFO 队头）
     *
     * ★★ 为什么抓 pop 而不是抓 write（2026-12-01 上板实测逼出来的）：
     *   `frame_grab()` 里的 `fifo_drain()` 是"边到边弹"（等一个、弹一个、再等），
     *   所以 FIFO 的 level 永远到不了 1024 —— **`full` 的上升沿根本不会出现**。
     *   抓 write + 等 full 的旧写法于是永远冻不住正在读的那一帧，软核压到的是
     *   8.8 ms 之后才填满的**另一窗**数据：CRC 自洽、长度也在量级内，只有逐点
     *   比对能发现（真板症状 `rvz=badcmp`，rvzn=163/266 而参考编码器给 262/255）。
     *   抓 pop 则**按构造对齐**：ARM 读到的第 a 个样本就是 tap[a]，不需要任何
     *   基址/旋转，也不依赖 full/blk 的任何细节。
     *   武装（tap_arm）由 PS 写 idx32 触发，固件把它放在 `fifo_flush_stale()`
     *   之后、`fifo_drain()` 之前 —— 这样被丢弃的陈旧样本不会被录进 tap。 */
    input  wire                pop_en,
    input  wire  [15:0]        pop_data,
    input  wire                acq_reset,   // = GCTL.RESET 单拍
    input  wire  [31:0]        sample_cnt   // = ADC_CNT（冻结时把 [15:0] 记进 tap_seq）
);

    localparam int RES_AW    = 10;                    // 结果区 1024×32
    localparam int RES_WORDS = 1 << RES_AW;
    localparam int TAP_AW    = FIFO_AW + 1;           // 2048×16 = 两半
    localparam int TAP_WORDS = 1 << TAP_AW;
    localparam int FRAME_N   = 1 << FIFO_AW;          // 一帧 = 1024 个弹出样本

    /* ============================== 存储体 ==============================
     * 两张表都按 sync_mem_dp.sv 的模板写：读数据在 always_ff 里寄存，
     * 存储阵列本身不被复位（复位只清读数据寄存器），初值用 initial 清零，
     * 这样仿真里复位后读 idx27/29 是确定的 0，综合侧仍是 BRAM（ram_style）。 */
    (* ram_style = "block" *) logic [15:0] tap_mem [0:TAP_WORDS-1];
    (* ram_style = "block" *) logic [31:0] res_mem [0:RES_WORDS-1];

    integer im;
    initial begin
        for (im = 0; im < TAP_WORDS; im = im + 1) tap_mem[im] = 16'h0000;
        for (im = 0; im < RES_WORDS; im = im + 1) res_mem[im] = 32'h0000_0000;
    end

    /* ------------------------------ 寄存器面 ------------------------------ */
    logic [FIFO_AW-1:0] tap_addr_r;       // idx26 影子（冻结半区内的样本号）
    logic               wr_sel;           // 当前写缓冲（0/1）
    logic               rd_sel;           // 冻结缓冲（0/1），复位成 1 保证 != wr_sel
    logic               tap_arm;          // PS 写 idx32 = 武装：下一帧从这里开始录
    logic [FIFO_AW-1:0] tap_cnt;          // 已录多少个弹出样本（0..1023）
    logic               tap_ready;        // idx32.bit0
    logic               tap_busy;         // 软核已取走、还没发布（内部，不直接可读）
    logic               tap_drop;         // idx32.bit3（粘滞，idx30 写/acq_reset 清）
    logic [15:0]        tap_seq;          // idx32[31:16]
    logic [7:0]         pub_cnt;          // idx32[15:8]

    logic [RES_AW:0]    res_wptr;         // 结果区写指针 0..1024（CPU 写 idx28）
    logic [RES_AW-1:0]  res_raddr_r;      // 结果区读地址（PS 写 idx28）
    logic [RES_AW-1:0]  res_addr_view_r;  // idx28 的读回：最后一次写进去的地址
    logic [15:0]        res_len;          // idx30
    logic [31:0]        res_crc;          // idx31
    logic               res_done;         // idx32.bit1
    logic               res_err;          // idx32.bit2

    /* ------------------------------ 读数据寄存器 ------------------------------ */
    logic [15:0]        tap_rd_r;
    logic [31:0]        res_rd_r;

    /* ------------------------------ 地址 ---------------------------------- */
    logic [TAP_AW-1:0] tap_waddr;
    logic [TAP_AW-1:0] tap_raddr;
    /* 写地址 = {当前写缓冲, 已录样本数}：从 0 开始顺序长，**不跟 FIFO 的 wp 走**。
     * 这正是"ARM 读到的第 a 个样本 = tap[a]"的来源（见端口处那段注释）。 */
    assign tap_waddr = {wr_sel, tap_cnt};
    assign tap_raddr = {rd_sel, tap_addr_r};

    logic [RES_AW-1:0] res_waddr;
    assign res_waddr = res_wptr[RES_AW-1:0];

    /* 单拍写选通（组合）：越界后**不再写**，只置 res_err（结果区里已有的字不动）。
     * 一个 cpu_we 脉冲最多对应一次 push —— 这里是组合判决，真正 +1 只发生一次。 */
    wire cpu_push = cpu_we && (cpu_idx == 7'd29) && (res_wptr < RES_WORDS);
    wire res_ovf_push = cpu_we && (cpu_idx == 7'd29) && (res_wptr >= RES_WORDS);

    /* ============================== tap 存储体 ==============================
     * 写：**弹出**有效且已武装时 tap[{wr_sel, tap_cnt}] <= 被弹出的样本。
     *     冻结半区与写半区最高位不同，所以"冻结缓冲永远不被写"是地址层面就
     *     成立的（不靠使能去挡）。
     * 读：地址 {rd_sel, tap_addr_r}，同步 BRAM 1 拍延迟 ⇒ tap_rd_r。 */
    always_ff @(posedge clk) begin
        if (rst) begin
            tap_rd_r <= 16'd0;
        end else begin
            tap_rd_r <= tap_mem[tap_raddr];
            if (pop_en && tap_arm) tap_mem[tap_waddr] <= pop_data;
        end
    end

    /* ============================== 结果区存储体 ==============================
     * 写口 = 软核 push（idx29），读口 = PS 写的 idx28。读数据寄存 ⇒ idx29 读视图。
     * 注意：读口每拍都跟随 res_raddr_r，PS 写 idx28 之后隔一条 AXI 事务读 idx29
     * 拿到的一定是那个字（AXI 事务间隔 > 1 拍）。 */
    always_ff @(posedge clk) begin
        if (rst) begin
            res_rd_r <= 32'd0;
        end else begin
            res_rd_r <= res_mem[res_raddr_r];
            if (cpu_push) res_mem[res_waddr] <= cpu_wdata;
        end
    end

    /* ============================== 控制/状态 ==============================
     * 一个 always 块管全部寄存器。这里是**顺序赋值、后者覆盖前者**，所以优先级
     * 从高到低是：
     *   acq_reset > PS idx30（应答）> CPU idx30（发布）> CPU idx28/29/31
     *             > PS idx28（读地址）> idx26（tap 地址）> 录帧（第 1024 个弹出样本）
     * acq_reset 放最高是刻意的：它同时清采样器 FIFO，冻结到的那一帧本来就作废。
     * CPU 与 PS 的写口可以同拍（软核在跑、ARM 随时来事务），上面的顺序保证
     * 每一对竞争都有确定结果，不产生"同一拍两个写各写一半"的中间态。 */
    always_ff @(posedge clk) begin
        if (rst) begin
            wr_sel          <= 1'b0;
            rd_sel          <= 1'b1;      // ★ 与 wr_sel 相反：冻结半区从复位起就是"另一半"
            tap_arm         <= 1'b0;
            tap_cnt         <= {FIFO_AW{1'b0}};
            tap_addr_r      <= {FIFO_AW{1'b0}};
            tap_ready       <= 1'b0;
            tap_busy        <= 1'b0;
            tap_drop        <= 1'b0;
            tap_seq         <= 16'd0;
            pub_cnt         <= 8'd0;
            res_wptr        <= {(RES_AW+1){1'b0}};
            res_raddr_r     <= {RES_AW{1'b0}};
            res_addr_view_r <= {RES_AW{1'b0}};
            res_len         <= 16'd0;
            res_crc         <= 32'd0;
            res_done        <= 1'b0;
            res_err         <= 1'b0;
        end else begin
            /* ---- 0) PS 写 idx32 = 武装：从下一个弹出样本开始录一整帧 ---- */
            if (ps_we && (ps_idx == 7'd32)) begin
                tap_arm <= 1'b1;
                tap_cnt <= {FIFO_AW{1'b0}};
            end

            /* ---- 1) 录帧：每弹出 1 个样本录 1 个，第 1024 个落盘即冻结 ----
             * 冻结条件仍守 §2.1：软核忙 / 上一帧还没被应答 ⇒ 这一帧丢掉（tap_drop），
             * 不覆盖冻结缓冲（写的是另一半，地址层面就碰不到冻结区）。 */
            if (pop_en && tap_arm) begin
                if (tap_cnt == (FRAME_N - 1)) begin
                    tap_arm <= 1'b0;
                    tap_cnt <= {FIFO_AW{1'b0}};
                    if (!tap_ready && !tap_busy) begin
                        rd_sel    <= wr_sel;
                        wr_sel    <= ~wr_sel;
                        tap_ready <= 1'b1;
                        tap_seq   <= sample_cnt[15:0];
                    end else begin
                        tap_drop  <= 1'b1;
                    end
                end else begin
                    tap_cnt <= tap_cnt + 1'b1;
                end
            end

            /* ---- 2) idx26 RV_TAP_ADDR：CPU 或 PS 写 ---- */
            if (cpu_we && (cpu_idx == 7'd26)) tap_addr_r <= cpu_wdata[FIFO_AW-1:0];
            if (ps_we  && (ps_idx  == 7'd26)) tap_addr_r <= ps_wdata[FIFO_AW-1:0];

            /* ---- 3) idx28 PS：结果区读地址（只影响读口，不改写指针） ---- */
            if (ps_we && (ps_idx == 7'd28)) begin
                res_raddr_r     <= ps_wdata[RES_AW-1:0];
                res_addr_view_r <= ps_wdata[RES_AW-1:0];
            end

            /* ---- 4) idx28 CPU：结果区写指针 + "我取走这一帧了" ----
             * ★ 写指针**总是**重置（软核每次压缩都从 0 开始写）。
             * ★ 但"取走这一帧"只在这**真的有一帧冻结**时才受理（tap_ready）。
             *   为什么：软核是轮询 `idx32.bit0` 决定要不要开工的，而碰到
             *   并发抢读（见 rd_view 注释）时它可能把 idx37 的 FIFO level 读成
             *   `bit0=1 bit1=0`，看起来正好是"有一帧等我压"。若这一笔照样清
             *   tap_ready、置 tap_busy，真正那一帧到齐时就会被当成"软核忙"丢掉
             *   （tap_drop），而软核压的是上一帧、还会发布出去 ⇒ ARM 每次
             *   `rvz=badcmp`。受理条件加上 tap_ready 之后，误启动变成"白压一次
             *   + 发布被下一条挡住"，冻结帧原封不动留给下一圈。 */
            if (cpu_we && (cpu_idx == 7'd28)) begin
                res_wptr        <= {1'b0, cpu_wdata[RES_AW-1:0]};
                res_addr_view_r <= cpu_wdata[RES_AW-1:0];
                if (tap_ready) begin
                    tap_ready <= 1'b0;
                    tap_busy  <= 1'b1;
                end
            end

            /* ---- 5) idx29 CPU：压一个字进结果区，写指针 +1 ---- */
            if (cpu_we && (cpu_idx == 7'd29)) begin
                if (cpu_push)         res_wptr <= res_wptr + 1'b1;
                else if (res_ovf_push) res_err <= 1'b1;   // 越过 1023：置错，不写
            end

            /* ---- 6) idx31 CPU：CRC32 ---- */
            if (cpu_we && (cpu_idx == 7'd31)) res_crc <= cpu_wdata;

            /* ---- 7) idx30 CPU：发布 ----
             * ★ 只在**真的开工过**（tap_busy）时受理：误启动那一轮压出来的是
             *   旧帧，不能把它发布成"这一帧的结果"（否则 ARM 会读到上一次的
             *   len/crc 并判 badcmp）。被挡住时 res_done 保持 0，ARM 那一帧
             *   报 rvz=none —— 这是"没压成"，不是"压错了"。 */
            if (cpu_we && (cpu_idx == 7'd30) && tap_busy) begin
                res_len  <= cpu_wdata[15:0];
                res_done <= 1'b1;
                res_err  <= 1'b0;
                tap_busy <= 1'b0;
                tap_drop <= 1'b0;
                pub_cnt  <= pub_cnt + 8'd1;
            end

            /* ---- 8) idx30 PS：应答 + 解锁 ---- */
            if (ps_we && (ps_idx == 7'd30)) begin
                res_done  <= 1'b0;
                tap_ready <= 1'b0;
                tap_drop  <= 1'b0;
            end

            /* ---- 9) GCTL.RESET：只清 tap 侧（不碰 res_done，§2.1） ---- */
            if (acq_reset) begin
                tap_ready <= 1'b0;
                tap_drop  <= 1'b0;
            end
        end
    end

    /* ============================== 读 mux ==============================
     * ★ 纯组合、只认 idx26..33；26/28/30/31/32 是寄存器，27/29 是 BRAM 的读寄存器。
     *   组合路径上没有任何 RAM 输出 ⇒ 不会出现"组合读 BRAM"的时序/综合问题。
     *
     * ★★ 为什么是**两个**读视图（rd_idx 给 PS、cpu_rd_idx 给软核）：
     *   rec_mmio 的读口是**一个**组合 mux，board_top_ps_rec 用
     *   `mmio_idx = m_req ? PS_idx : ext_idx` 把两个主复用到它上面 ⇒
     *   "PS 正在发事务的那一拍"，软核看到的 idx 会被抢成 PS 的 idx。
     *   软核轮询 idx32 时只要撞上这一拍，读回的就是 PS 那笔事务的寄存器
     *   （最坏是 idx37 = FIFO level：奇数时 bit0=1、bit1=0，与
     *   "有一帧等我压" 逐位同形）。真板上 PS 在等帧时会持续读 idx36/37，
     *   撞上的概率是百分之几/次轮询 ⇒ 每帧都会误判，必须在译码层面隔开。
     *   所以软核那一路用 ext_idx 单独译码（cpu_rd_data），由
     *   board_top_ps_rec 直接覆盖 ext_rdata；PS 那一路（rd_data）不变。 */
    always_comb begin
        rd_data = 32'b0;
        case (rd_idx)
            7'd26: rd_data = {22'b0, tap_addr_r};
            7'd27: rd_data = {16'b0, tap_rd_r};
            7'd28: rd_data = {22'b0, res_addr_view_r};
            7'd29: rd_data = res_rd_r;
            7'd30: rd_data = {16'b0, res_len};
            7'd31: rd_data = res_crc;
            7'd32: rd_data = {tap_seq, pub_cnt, 4'b0,
                              tap_drop, res_err, res_done, tap_ready};
            7'd33: rd_data = 32'h525A_0001;
            default: rd_data = 32'b0;
        endcase
    end

    always_comb begin
        cpu_rd_data = 32'b0;
        case (cpu_rd_idx)
            7'd26: cpu_rd_data = {22'b0, tap_addr_r};
            7'd27: cpu_rd_data = {16'b0, tap_rd_r};
            7'd28: cpu_rd_data = {22'b0, res_addr_view_r};
            7'd29: cpu_rd_data = res_rd_r;
            7'd30: cpu_rd_data = {16'b0, res_len};
            7'd31: cpu_rd_data = res_crc;
            7'd32: cpu_rd_data = {tap_seq, pub_cnt, 4'b0,
                                  tap_drop, res_err, res_done, tap_ready};
            7'd33: cpu_rd_data = 32'h525A_0001;
            default: cpu_rd_data = 32'b0;
        endcase
    end

endmodule

`default_nettype wire
