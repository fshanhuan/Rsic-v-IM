// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

/* =============================================================================
 * board/rv_deep.sv — J1 软核深存储只读窗口（idx16..20）
 * -----------------------------------------------------------------------------
 * 为什么需要这个窗口：
 *   deep_mem 是 131072×16 的环形记录，PS 侧靠 idx68（写偏移）/ idx69（读数据）
 *   一个字一个字地拉，131072 点 ≈ 40 ms 且**独占命令通道**；J1 要软核在 PL 里
 *   扫完整个记录区、只把 1024 对 min/max 交给 ARM。可软核的 MMIO 索引只有
 *   6 位（soc_bus.sv:107 `mmio_idx = addr[7:2]`，board_top.sv:335 显式零扩展），
 *   **根本到不了 idx68/69**（写 0x100 还会回卷到 idx0，soc_bus.sv:105-107），
 *   所以必须给 deep_mem 的读口再开一个落在 idx16..20 的窗。
 *
 * 寄存器面（docs/寄存器表_v1.md:256 的空号；契约已定稿，别改号）：
 *   16 RV_DP_ADDR RW [16:0] 记录区内偏移；**写 = 同拍发一次 rd_en**；读回 = 影子
 *   17 RV_DP_DATA RO [15:0] = deep_mem.rd_data（写 idx16 的**下一拍**起有效并保持）
 *   18 RV_DP_ST   RO bit0 valid / bit1 done / bit2 res_err 影子
 *   19 RV_DP_CTL  W  bit0 置 done / bit1 清 done；**读回同 idx18**
 *   20 RV_DP_ID   RO 常量 0x4450_3031（"DP01"）；老位流读 0 ⇒ 固件据此回 501
 *
 * ★ 不变量 1（读数据时序）：idx17 就是 `deep_mem.rd_data` 本身，**不再打一拍**。
 *   原因：deep_mem 的读口已经是"rd_en 单拍 → 下一拍 rd_data 有效并保持"
 *   （deep_mem.sv:19-20 / 261-268），这里再寄存一次就变成"写 idx16 之后第二拍
 *   才有效"。软核按"写地址、隔一条 MMIO 读数据"的节奏取数时就会拿到上一桶的
 *   样本 —— 包络整体错 1 桶，而帧长/CRC 仍全自洽（与 W7 真板 `rvz=badcmp`
 *   同一类静默错帧，只有逐点比对能发现）。所以 idx17 组合直出。
 *
 * ★ 不变量 2（两个读视图）：本模块内部译**两份**读 mux（rd_idx 给 PS、
 *   cpu_rd_idx 给软核），照 rv_zip.sv:346-360 的套路。原因：board_top_ps_rec.sv:267
 *   的 `mmio_idx = m_req ? PS_idx : ext_idx` 是 **PS 优先**，PS 发事务那一拍
 *   软核的 idx 会被抢走 —— 软核读 idx17 可能拿到 PS 那笔事务的寄存器（最坏是
 *   idx37 = FIFO level，奇数时 bit0=1 与别的标志同形），算出来的 min/max 就
 *   差一个样本，而 ARM 侧看起来帧长/CRC 全对。板级由 board_top_ps_rec 用
 *   cpu_rd_data 直接覆盖 ext_rdata，PS 侧照旧走 rd_data。
 *
 * ★ 不变量 3（done 是软核与 PS 共享的一把**软件闩**，不是 deep_mem.done）：
 *   软核扫完一整帧写 idx19.bit0 置它；ARM 读到 done=1、取走结果后写 idx19.bit1
 *   清它（重新武装）。PS 的写走 rec_mmio 的写通路（同一拍 m_req&m_we +
 *   m_addr[8:2]），两条写通路都接到本模块。为什么不能直接用 deep_mem.done：
 *   那是"记录区已冻结"的硬件状态，只能被 arm/abort 清（deep_mem.sv:184-192），
 *   PS 没法用它重新武装软核；而且软核要报的是"我扫完了"，与"环冻结了"不是
 *   同一件事。bit1 与 bit0 同拍写入时**清赢**（ack 优先，见 always_ff 注释）。
 *
 * ★ 不变量 4（valid）：复位 0，写 idx16 置 1 后**粘滞**。软核用它判"idx17 里
 *   是不是真有一个读回来的样本"：复位后没读过时 idx17 读 0，与"读到了 0 号
 *   样本"逐位同形，光看数据分不开。
 *
 * ★ res_err（idx18.bit2）是 `deep_cfg_err` 的**寄存器影子**：软核读不到
 *   idx65/70（6 位索引），而 cfg_err 说明"这一轮 pre+post 被钳过、记录区不是
 *   你以为的长度"（deep_mem.sv:39-46），扫描程序必须先判它再相信包络。
 *   每拍跟随，复位 0。
 *
 * ★ 两个写主（CPU/PS）同拍的处理：写 idx16 时地址取**CPU 优先**（与板级读口
 *   两主 mux 的优先级一致）；写 idx19 时整块按 PS 先、CPU 后的顺序赋值，所以
 *   也是 CPU 赢。两个主同时写同一个号在板上不会发生（PS 只在 FMT 6 结束后
 *   写 idx19 清零，那时软核已经收工），但状态机不能靠"不会发生"活着。
 * ============================================================================= */
`default_nettype none

module rv_deep (
    /* ★ 端口一律 `input wire` / `output logic`（与 rv_zip.sv / rv_bridge.sv 逐字
     *   同风格）：本文件顶端有 `default_nettype none`，`input logic` 在 iverilog
     *   下能过，Vivado 会报 [Synth 8-6735] —— 2026-12-01 rv_zip 和 deep_mem
     *   都死在这一条上（tools/check_nettype.py 就是为此存在的）。 */
    input  wire        clk,
    input  wire        rst,

    /* ---- 读口：idx 来自 board_top_ps_rec 的"PS 优先"两主 mux（PS 视图）---- */
    input  wire [ 6:0] rd_idx,
    output logic [31:0] rd_data,

    /* ---- 软核**专用**读口：idx 恒为 ext_idx，不被 PS 事务抢（见不变量 2）---- */
    input  wire [ 6:0] cpu_rd_idx,
    output logic [31:0] cpu_rd_data,

    /* ---- PS 写口（AXI-Lite 桥给的单拍 we + 原始地址/数据，与 rv_zip 同源）---- */
    input  wire        ps_we,
    input  wire [ 6:0] ps_idx,
    input  wire [31:0] ps_wdata,

    /* ---- 软核写口（board_top 的 EXT_MMIO 扩展写口，只认 idx>=16）---- */
    input  wire        cpu_we,
    input  wire [ 6:0] cpu_idx,
    input  wire [31:0] cpu_wdata,

    /* ---- deep_mem 读口（板级再与 rec_mmio idx68 做"CPU 优先"两主 mux）----
     * deep_rd_en 单拍；deep_rd_addr 与它**同一拍**有效（与 rec_mmio 的
     * `deep_rd_addr = deep_rd_en ? wdata : deep_addr_r` 同一写法）。 */
    output logic        deep_rd_en,
    output logic [16:0] deep_rd_addr,
    input  wire  [15:0] deep_rd_data,

    /* ---- deep_mem 状态（只取 cfg_err 当 idx18.bit2 的影子；done 不用，见
     *      不变量 3 —— 本模块的 done 是软件闩，与 deep_mem.done 无关）---- */
    input  wire         deep_cfg_err
);

    /* 老位流的"窗口不在线"判据：idx20 读 0 ⇒ 固件回 501。
     * 位序按 ASCII：'D'=0x44 'P'=0x50 '0'=0x30 '1'=0x31。 */
    localparam logic [31:0] DP_ID = 32'h4450_3031;

    /* ------------------------------ 寄存器面 ------------------------------ */
    logic [16:0] addr_r;      // idx16 影子（最近一次写进去的偏移）
    logic        valid_r;     // idx18.bit0
    logic        done_r;      // idx18.bit1 / idx19.bit0/1
    logic        res_err_r;   // idx18.bit2 = deep_cfg_err 的寄存器影子

    /* ---------------------------- 写事件（组合） ----------------------------
     * 都是单拍选通：`we` 本身在 AXI-Lite / EXT_MMIO 那一侧就已经是单拍。
     * 地址用**写入数据**而不是影子：写 idx16 的同一拍就让 deep_mem 读新地址，
     * 这样"写地址"这条 MMIO 写自己就把读动作发完了，软核不需要多写一次。 */
    wire cpu_wr16 = cpu_we && (cpu_idx == 7'd16);
    wire ps_wr16  = ps_we  && (ps_idx  == 7'd16);
    wire wr16     = cpu_wr16 | ps_wr16;    // 任一主写 idx16 = 一次读

    wire cpu_wr19 = cpu_we && (cpu_idx == 7'd19);
    wire ps_wr19  = ps_we  && (ps_idx  == 7'd19);

    /* deep_mem 读口：同拍单拍使能 + 同拍地址（CPU 优先，与板级 mux 同规则）。
     * 没有读的时候把影子地址挂在线上，与 rec_mmio.sv:618 的写法一致 —— 反正
     * deep_mem 只在 rd_en=1 的那一拍采地址。 */
    assign deep_rd_en   = wr16;
    assign deep_rd_addr = cpu_wr16 ? cpu_wdata[16:0] :
                          ps_wr16  ? ps_wdata[16:0]  : addr_r;

    /* ============================== 控制/状态 ==============================
     * 一个 always 块管全部寄存器（本仓库硬规矩：一个寄存器只在一个 always 里
     * 赋值）。真正可能有**两个写主同拍**的只有两个变量，顺序按"后者覆盖前者"：
     *   addr_r ← PS 先、CPU 后 ⇒ CPU 赢（与读口 mux 同优先级）
     *   done_r ← PS 先、CPU 后 ⇒ CPU 赢
     * 其余（valid_r / res_err_r）只有一个来源，顺序无意义。
     * 写 idx16 与写 idx19 是不同的号，互不干扰。
     * -------------------------------------------------------------------- */
    always_ff @(posedge clk) begin
        if (rst) begin
            addr_r    <= 17'd0;
            valid_r   <= 1'b0;
            done_r    <= 1'b0;
            res_err_r <= 1'b0;
        end else begin
            /* ---- idx16 影子：先 PS 后 CPU，CPU 优先 ---- */
            if (ps_wr16)  addr_r <= ps_wdata[16:0];
            if (cpu_wr16) addr_r <= cpu_wdata[16:0];

            /* valid 是粘滞位：只要读过一次就再也不会回到 0（复位除外）。
             * 不随"下一次读"清除，是为了让软核在很慢的轮询节奏下也不会把
             * "数据有效"与"这一拍刚写的地址"之间的先后关系搞错。 */
            if (wr16) valid_r <= 1'b1;

            /* ---- idx19：置/清 done（bit0 置、bit1 清，清赢） ----
             * 为什么"清赢"：PS 的 ack 是重新武装的那一步，必须能盖过任何同拍
             * 的置位（比如软核刚发完 done、ARM 已经应答）。反过来让置赢，ACK
             * 会丢，固件下一轮就再也等不到 done=1。 */
            if (ps_wr19) begin
                if (ps_wdata[1])      done_r <= 1'b0;
                else if (ps_wdata[0]) done_r <= 1'b1;
            end
            if (cpu_wr19) begin
                if (cpu_wdata[1])      done_r <= 1'b0;
                else if (cpu_wdata[0]) done_r <= 1'b1;
            end

            /* ---- res_err 影子：每拍跟随 deep_mem 的 cfg_err ----
             * 不做粘滞：cfg_err 本身在 deep_mem 里就是个"本轮 arm 的结论"，
             * 下一次 arm/abort 会自己更新；这里再粘滞只会让软核看到上一轮
             * 的错误而误判这一轮。 */
            res_err_r <= deep_cfg_err;
        end
    end

    /* ============================== 读 mux（PS 视图） ==============================
     * 纯组合、只认 idx16..20；组合路径上没有 RAM（deep_rd_data 是 deep_mem
     * 的读寄存器输出），不会出现"组合读 BRAM"的时序/综合问题。
     * idx19 的读回**逐位等于 idx18**（契约：读回同 idx18）。
     * -------------------------------------------------------------------------- */
    always_comb begin
        rd_data = 32'b0;
        case (rd_idx)
            7'd16: rd_data = {15'b0, addr_r};
            7'd17: rd_data = {16'b0, deep_rd_data};
            7'd18: rd_data = {29'b0, res_err_r, done_r, valid_r};
            7'd19: rd_data = {29'b0, res_err_r, done_r, valid_r};
            7'd20: rd_data = DP_ID;
            default: rd_data = 32'b0;
        endcase
    end

    /* ========================= 读 mux（软核专用视图） =========================
     * 与上面逐行相同，只是索引换成 ext_idx（由 board_top_ps_rec 覆盖
     * ext_rdata）。两份 mux 必须**逐位一致** —— 软核看到的与 PS 看到的不能
     * 是两个窗口；测试台 T7 就是主动撞"PS 同一拍发事务"来钉这一条。
     * ---------------------------------------------------------------------- */
    always_comb begin
        cpu_rd_data = 32'b0;
        case (cpu_rd_idx)
            7'd16: cpu_rd_data = {15'b0, addr_r};
            7'd17: cpu_rd_data = {16'b0, deep_rd_data};
            7'd18: cpu_rd_data = {29'b0, res_err_r, done_r, valid_r};
            7'd19: cpu_rd_data = {29'b0, res_err_r, done_r, valid_r};
            7'd20: cpu_rd_data = DP_ID;
            default: cpu_rd_data = 32'b0;
        endcase
    end

endmodule

`default_nettype wire
