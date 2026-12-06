// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

/* =============================================================================
 * board/rv_bridge.sv — Tier 2「软核桥」：PS 侧的软核寄存器面 + IROM 写窗口
 * -----------------------------------------------------------------------------
 * 它做四件事，**全部**是"PS 与 RISC-V 软核共享 IROM / 共享几个寄存器"：
 *
 * 1) 发布寄存器（软核 → PS，全部只读；唯一写者是 CPU 的 MMIO 写口）：
 *      idx55 FEATVER  : 软核特征版本。载入镜像写 0x46540001，固化镜像写 0x46540000
 *                       ⇒ 判据 #22 就判这个值（只有 RVLOAD 载进去的新程序能写 1）
 *      idx56 PLSEQ    : 软核发布帧序号。**每次写 +1**（写什么数据都行）⇒ #20
 *      idx57 RV_MAGIC : 0x53434F50（"SCOP"）⇒ #19
 *      idx59 RV_WORDS : 软核自报"我到底收到了多少字"（程序读 IROM 头字得到）
 *      idx21 RV_RESULT: FEATX 的结果 {items[7:0], mismatch[7:0], seq[15:0]}
 *
 * 2) IROM 写窗口 60..63（寄存器号与位域照 docs/寄存器表_v1.md 表 B）：
 *      idx60 WDATA  W=要写的字，R=IROM[ADDR] 的回读值（仅 CPU 停机时有效）
 *      idx61 ADDR   RW 字地址 0..16383
 *      idx62 CMD    W  bit0=wr（单拍写一个字）bit1=inc（写完 addr+1）
 *                      bit2=HOLD（**电平**：1 = 把 CPU 按在复位里，交出 IROM 口；
 *                      0 = 放行，CPU 从复位向量 0x0 重新开始跑）
 *                      bit3=CLR_ST（清 done/err）
 *      idx63 ST     R  bit0=busy（本设计写是同步单拍，恒 0）bit1=done bit2=held bit3=err
 *
 * 3) 安全门（**硬约束**）：写 IROM 会改 CPU 的取指内容。所以
 *      · 只有 HOLD=1（CPU 真的停机）时 `idx62.bit0` 才生效；
 *      · CPU 在跑时写 → 丢弃，并置 `idx63.bit3=err`（可读、可判）；
 *      · 读回（idx60）也只在停机时给真值，CPU 运行时读 0，免得 PS 拿旧快照。
 *    这也是"写-读自洽 / CPU 运行时写被拒 / 停机时写生效"三条断言的落点
 *    （sim/tb_rv_prog.sv）。
 *
 * 4) 把 CPU 的 MMIO 写口（board_top 的 EXT_MMIO 扩展口）接成"发布口"：
 *    CPU 写 idx55/56/57/59 只到这里，**不**进 rec_mmio（记录仪寄存器仍然只有 PS
 *    能写，软核不会把采集配置搞乱）。CPU 的**读**仍然走 rec_mmio 的只读视图
 *    （idx40 采样计数、idx54 帧状态），这样程序能自己节流。
 *
 * 5) ★ core_v13（2026-12-07）：**RV_TASK / RV_ACK 邮箱**（idx79 / idx80）。
 *    idx79 `RV_TASK`：PS 写、软核读（[15:0] task id、[31:16] 参数）。软核读**必须**
 *      走本模块的 `cpu_rd_idx/cpu_rd_data` 第二读视图，否则 PS 一发事务就把软核
 *      的 idx 抢走（`rvz=badcmp` 那一类静默错帧）。
 *    idx80 `RV_ACK`：软核写、PS 读（软核回写"我认下了哪个 task id"）。
 *    ⇒ 功能切换从"停核 + 重载 IROM（HOLD=1）"变成"写 1 个字 + 等 ACK"。
 *    ★ CPU 写白名单**只加 idx80 这一条**：邮箱只告诉软核该干哪件事，**不给**
 *      任何配置写权限（DAC / 采样率 / 触发 / 通道 —— `docs/规格_W7软核压缩.md:35`）。
 *
 * 为什么 IROM 里的程序能改变这些寄存器
 * ------------------------------------
 *   board_top 的 EXT_MMIO=0 时 CPU 根本到不了 rec_mmio。本桥把 EXT_MMIO 打开，
 *   把 `ext_we/ext_idx/ext_wdata` 只接到这里（PRT 发布口），因此软核的写权限
 *   被限制在"发布几个数"这一件事上；rec_mmio 的 `we` 依旧只有 PS。
 *
 * IROM 内存布局（字地址，见 sim/gen_rv_prog.py 头部的同一张表）：
 *   0..4095 代码 · 8192..9215 帧缓冲 · 9232 ARM 特征块 · 9248 软核特征块
 *   16240..16367 Hann 表 · 16368 头字 {16'hA55A, words} · 16369 cfg
 *   16370 req {16'hF00D, seq} · 16371 ack · 16372 mismatch · 16373 items
 * ============================================================================= */
`default_nettype none

module rv_bridge (
    input  wire        clk,
    input  wire        rst,

    /* ---- 读口：idx 来自 board_top_ps_rec 的"PS 优先" mux ----
     * 读没有选通（与 rec_mmio 一样是组合地址译码），所以 CPU 在 PS 空闲时也能读
     * idx55..57/59（软核自己不需要，但调试/TB 用得上）。 */
    input  wire [ 6:0] rd_idx,
    output logic [31:0] rd_data,

    /* ★★ core_v13（2026-12-07）：**软核专用的第二读视图**。
     * 为什么必须有：`rd_idx` 来自 board_top_ps_rec 的 `mmio_idx = m_req ? PS_idx : ext_idx`
     *   —— PS 正在发事务的那一拍，这个 mux 会把 idx 抢成 PS 的号。软核读 RV_TASK
     *   （idx79）时若撞上 PS 的一笔事务，读到的就是 PS 那个寄存器的值，而**结果
     *   看起来完全正常**（历史上踩过两次：`rvz=badcmp`）。所以软核那一路必须用
     *   `ext_idx` 单独译码（与 board/rv_zip.sv:346-360 的 cpu_rd_idx/cpu_rd_data
     *   逐字同一套写法），由 board_top_ps_rec 直接把结果覆盖进 ext_rdata。
     * ★ 这张表是**白名单**、默认拒绝（返回 0）：只放"软核真的需要读"的号。
     *   写权限**不跟着这张表走** —— 见下面 CPU 写口那条注释（铁律）。 */
    input  wire [ 6:0] cpu_rd_idx,
    output logic [31:0] cpu_rd_data,

    /* ---- PS 写口（AXI-Lite 桥给的单拍 we + 原始地址/数据）---- */
    input  wire        ps_we,
    input  wire [ 6:0] ps_idx,
    input  wire [31:0] ps_wdata,

    /* ---- 软核发布口（board_top 的 EXT_MMIO 扩展写口）---- */
    input  wire        cpu_we,
    input  wire [ 6:0] cpu_idx,
    input  wire [31:0] cpu_wdata,

    /* ---- IROM 端口 B 的窗口（接 board_top 的 irom_win_*）---- */
    output logic        irom_we,     // 单拍写选通
    output logic [31:0] irom_addr,   // **字节**地址 = {18'b0, addr[13:0], 2'b00}
    output logic [31:0] irom_wdata,
    output logic        irom_rd,     // 停机期间持续读 addr → irom_rdata 下一拍有效
    input  wire  [31:0] irom_rdata,

    /* ---- 给 board_top：1 = 把 CPU 按在复位里（交出 IROM 口）---- */
    output logic        cpu_hold
);

    /* ------------------------- 发布寄存器（唯一写者 = CPU） ------------------------- */
    logic [31:0] featver_r;
    logic [31:0] plseq_r;
    logic [31:0] magic_r;
    logic [31:0] words_r;
    logic [31:0] result_r;

    /* ---- ★ core_v13（2026-12-07）：RV_TASK(idx79) / RV_ACK(idx80) 邮箱 ----
     * 目标：PS 用"写 1 个字"通知常驻软核换一个功能，不必 `HOLD=1` 把 CPU 按进
     * 复位（那会从 0x0 重跑，切换 = 停核 + 重载 IROM）。
     *   idx79 RV_TASK：**PS 写、软核读**。[15:0] = task id、[31:16] = 参数。
     *     ★ 软核读必须走上面的 `cpu_rd_idx/cpu_rd_data` 第二视图，理由见端口注释。
     *   idx80 RV_ACK ：**软核写、PS 读**。软核回写"我认下了哪个 task id"（通常就是
     *     原样回写 idx79 的 [15:0]），PS 据此判切换完成。
     * ★★ 铁律（`docs/规格_W7软核压缩.md:35`）：这张邮箱只告诉软核"该干哪件事"，
     *   **不给任何配置写权限** —— 点名 DAC / 采样率 / 触发 / 通道。软核的 CPU 写口
     *   白名单只加"CPU 写 idx80"这一条；idx79 是 PS 写、CPU 只读。谁要把 idx22/51
     *   （AWG/DDS）或 idx43/44（触发）加进这张白名单，先回去读那条规格。
     * ★ task 字不做任何动作位/边沿检测：它就是一块普通寄存器，怎么解释由软核的
     *   分派器决定（B1 的固件工作）。PS 读 idx79 回读的是自己写进去的字（自证用）。 */
    logic [31:0] task_r;
    logic [31:0] ack_r;

    /* ------------------------- IROM 窗口寄存器 ------------------------- */
    logic [13:0] addr_r;
    logic [31:0] wdata_r;
    logic        hold_r;
    logic        done_r;
    logic        err_r;

    /* ------------------------------ 复位值 ------------------------------
     * 全 0：上电时 PS 读 idx57 得到 0 ⇒ 判据 #19 会 SKIP（"软核还没跑"），
     * 而不是把 0 当成"软核 magic 错了"判 FAIL。程序启动后才会写进来。
     * ------------------------------------------------------------------ */
    always_ff @(posedge clk) begin
        if (rst) begin
            featver_r <= 32'd0;
            plseq_r   <= 32'd0;
            magic_r   <= 32'd0;
            words_r   <= 32'd0;
            result_r  <= 32'd0;
            task_r    <= 32'd0;
            ack_r     <= 32'd0;
            addr_r    <= 14'd0;
            wdata_r   <= 32'd0;
            hold_r    <= 1'b0;
            done_r    <= 1'b0;
            err_r     <= 1'b0;
        end else begin
            /* ---------------- CPU 发布口 ----------------
             * PLSEQ 每次写 +1（不取写入值）：这样软核只要"到达一次发布点"就够，
             * 不需要在程序里维护一个递增的 32 位数（少一条指令、少一个寄存器）。 */
            if (cpu_we) begin
                case (cpu_idx)
                    7'd55: featver_r <= cpu_wdata;
                    7'd56: plseq_r   <= plseq_r + 32'd1;
                    7'd57: magic_r   <= cpu_wdata;
                    7'd59: words_r   <= cpu_wdata;
                    7'd21: result_r  <= cpu_wdata;
                    /* ★ core_v13（2026-12-07）：**白名单只加这一条**（idx80 RV_ACK）。
                     * 这是软核唯一的**新**写权限，而且它写的是"我认下了哪个 task"，
                     * 不是任何配置寄存器。铁律见上面 RV_TASK/RV_ACK 的注释：
                     * DAC（idx22/34/51）、采样率（idx64）、触发（idx43/44）、
                     * 通道（idx39）一个都不许进这张白名单。 */
                    7'd80: ack_r     <= cpu_wdata;
                    default: ;
                endcase
            end

            /* ---------------- PS 窗口口 ---------------- */
            if (ps_we) begin
                case (ps_idx)
                    /* ★ core_v13（2026-12-07）：idx79 RV_TASK —— 写 1 个字通知软核。
                     * 纯影子寄存器：没有动作位、没有边沿检测；软核侧靠"看到 task id
                     * 与它上次 ACK 的不一样"来判新任务（分派器在固件里，B1）。 */
                    7'd79: task_r <= ps_wdata;
                    7'd60: begin
                        wdata_r <= ps_wdata;
                        err_r   <= 1'b0;
                    end
                    7'd61: begin
                        addr_r <= ps_wdata[13:0];
                        err_r  <= 1'b0;
                    end
                    7'd62: begin
                        /* ★ HOLD 是电平台阶，但**只在"纯控制写"（bit0=0）时更新**。
                         * 这条是刻意的：docs/寄存器表_v1.md 表 B 给 62 的定义只有
                         * bit0=wr / bit1=inc，固件按契约写 0x2/0x3 就灌 IROM，
                         * 不应该被要求"每条命令都记得带上 HOLD 位"（漏一次就提前
                         * 放行 CPU、正在执行的代码被覆盖）。所以：
                         *   写 0x4 = 进入停机；写 0x0 = 放行；
                         *   写 0x2/0x3 = 只做写入/自增，HOLD 电平保持不变。
                         * 进入停机时把上一轮的 done/err 清掉，这样固件"写最后一个字
                         * → 读 idx63"看到的 done 一定是这一轮。 */
                        if (!ps_wdata[0]) begin
                            if (ps_wdata[2] && !hold_r) begin
                                done_r <= 1'b0;
                                err_r  <= 1'b0;
                            end
                            hold_r <= ps_wdata[2];
                        end
                        if (ps_wdata[0]) begin
                            if (!hold_r) begin
                                /* ★ 安全门：CPU 在跑，拒绝写，并留下可读证据 */
                                err_r <= 1'b1;
                            end else begin
                                done_r <= 1'b1;
                                err_r  <= 1'b0;
                                if (ps_wdata[1]) addr_r <= addr_r + 14'd1;
                            end
                        end
                        if (ps_wdata[3]) begin
                            done_r <= 1'b0;
                            err_r  <= 1'b0;
                        end
                    end
                    default: ;
                endcase
            end
        end
    end

    /* IROM 写口：只有在停机且 PS 这一拍真的写 idx62.bit0 时有效。
     * 用组合而不是 FSM：sync_mem_dp 的写是同步单拍，AXI-Lite 的写完成（B 响应）
     * 保证这一拍已经过去，固件随后读 idx63 一定看到 done=1。 */
    assign irom_we    = ps_we & (ps_idx == 7'd62) & ps_wdata[0] & hold_r;
    assign irom_addr  = {18'b0, addr_r, 2'b00};
    assign irom_wdata = wdata_r;

    /* 停机期间持续读 addr：PS 写 idx61 之后隔一条 AXI 事务再读 idx60 就能拿到值
     * （BRAM 是同步读，1 拍延迟；AXI 的一次读本身就 >1 拍）。写的那一拍不读，
     * 因为端口 B 读写同址会同拍（sync_mem_dp 的契约要求互斥）。 */
    assign irom_rd    = hold_r & ~irom_we;
    assign cpu_hold   = hold_r;

    /* ------------------------------ 读回 ------------------------------
     * 单位置一览：
     *   55 FEATVER / 56 PLSEQ / 57 MAGIC / 59 RV_WORDS / 21 RV_RESULT
     *   60 回读 IROM[addr]（停机时；运行时给 0，明确"这不是有效快照"）
     *   61 ADDR / 62 CMD 影子 / 63 状态
     *   79 RV_TASK（PS 回读自己写的任务字）/ 80 RV_ACK（软核回写的 task id）
     * ------------------------------------------------------------------ */
    always_comb begin
        rd_data = 32'b0;
        case (rd_idx)
            7'd55: rd_data = featver_r;
            7'd56: rd_data = plseq_r;
            7'd57: rd_data = magic_r;
            7'd59: rd_data = words_r;
            7'd21: rd_data = result_r;
            7'd60: rd_data = hold_r ? irom_rdata : 32'b0;
            7'd61: rd_data = {18'b0, addr_r};
            /* idx62 读回只给 HOLD 位（其余是写侧动作位） */
            7'd62: rd_data = {29'b0, hold_r, 2'b0};
            /* bit0 busy（恒 0）bit1 done bit2 held bit3 err */
            7'd63: rd_data = {28'b0, err_r, hold_r, done_r, 1'b0};
            /* ★ core_v13（2026-12-07）：RV 邮箱。PS 读 79 = 回读自己写的任务
             * 字（自证）；PS 读 80 = 软核回写的 ACK ⇒ "切换完成"的判据。 */
            7'd79: rd_data = task_r;
            7'd80: rd_data = ack_r;
            default: rd_data = 32'b0;
        endcase
    end

    /* ==================== ★ core_v13：软核专用第二读视图 ====================
     * 与上面的 `rd_data` **同一张白名单、默认拒绝**，但译码用 `cpu_rd_idx`
     * （= board_top 的 ext_idx），不会被 PS 事务抢走。
     * 白名单（只读；写权限另有一张更短的表，见上面 CPU 写口的注释）：
     *   79 RV_TASK —— 软核"我该干哪件事"的唯一来源
     *   80 RV_ACK  —— 软核读回自己上次回的 ACK（调试/重试时有用，不会写坏）
     * 其它 idx 一律 0：**不许**回"邻居寄存器的值"（那正是 rvz=badcmp 那类静默错帧
     * 的成因）。要加号就往这张表里加，不要在 board_top 里写范围判断。
     * ====================================================================== */
    always_comb begin
        cpu_rd_data = 32'b0;
        case (cpu_rd_idx)
            7'd79: cpu_rd_data = task_r;
            7'd80: cpu_rd_data = ack_r;
            default: cpu_rd_data = 32'b0;
        endcase
    end

endmodule

`default_nettype wire
