`timescale 1ns / 1ps

/* =============================================================================
 * deep_mem.sv — W4 深存储：131072 点（2^17）环形记录 + 真预触发 + 回读窗口
 * -----------------------------------------------------------------------------
 * 为什么需要它：现在的记录深度就是 FIFO 的 1024 点（一帧）。1024 点 @115.7 kSa/s
 *   = 8.8 ms，想看一个 100 ms 的包络或"触发点之前发生了什么"根本不够；而 DDR
 *   缓冲（Red Pitaya 那套）要动 AXI HP 口 + DMA + cache 一致性，代价远超本工程的
 *   时间预算。BRAM 还空 92 块 ⇒ 直接拿 64 块做 **2^17 × 16 bit = 2 Mb** 的环形
 *   深缓存，一帧 131072 点 @115.7 kSa/s ≈ **1.13 s**（@347 kSa/s ≈ 0.38 s）。
 *
 * 结构（单写口 + 单读口，都同步）：
 *   · 写：`wr_en` 有效 ⇒ `mem[wptr] <= wr_data; wptr++`，**自由运行、环形**。
 *     写指针不因 arm 停、不因 trig 跳，只在**冻结（done=1）**之后停住 ——
 *     这样"触发前的样本"本来就还在环里，不需要搬移（真预触发就是这么来的）。
 *   · 触发：`arm` 的上升沿记 `base = wptr` 并清 done；`trig` 的上升沿记
 *     `trig_ptr = wptr`；之后**再收满 post 个样本**才 done=1（停止覆盖）。
 *     冻结后记录区 = **[trig_ptr - pre, trig_ptr + post)**（地址按 2^17 回绕）。
 *   · 回读：`rd_addr`（相对**记录区起点**的 17 位偏移）→ `rd_data`（**1 拍延迟**）。
 *     PS 侧就是"写 idx68 = 偏移，读 idx69 = 数据"两次 MMIO，不经过 AXI 突发。
 *
 * ★ 为什么 trig 要取上升沿：顶层的 `trig_fired` 是 trigger_unit 的**粘滞位**
 *   （一次触发后一直高，直到 clear）。若按电平判，arm 之后只要它还高着就立刻
 *   "触发"了 —— 那是上一轮的触发。所以这里对 `trig` 做边沿检测，语义是
 *   "arm 之后**又发生了一次**触发"。同理，软件强制触发（idx65.bit1）由 rec_mmio
 *   打成**一拍脉冲**，边沿检测照样成立。
 *
 * ★★ R10（v1.0.0）：**arm 那一拍同时清边沿检测器**（`trig_q <= 1'b0`，见下面
 *   `arm_ev` 分支里的 R10 注释）。修的病：arm 时 `trig`（= fired | 强制）如果还
 *   高着 —— 具体就是"重新 arm 之前忘了先清 fired"，而 fired 是粘滞位 ——
 *   旧代码会在 arm 那一拍把 `trig_q` 写成 1，之后 `trig` 一直高、**再也没有
 *   上升沿** ⇒ `trig_ev` 永不成立 ⇒ 永远不冻结（`done` 卡 0，PS 侧看起来就是
 *   "arm 了但录不下来"）。arm 清 0 之后，下一拍就能重新看见这次触发，记录照常
 *   收满 post 后冻结；语义仍然是"arm 之后的第一次触发"。
 *   ★ 正常路径（先 `TRIG_CTL.clear` / `GCTL.RESET` / RUN 下降沿把 fired 清掉，
 *     然后再 arm）**逐位不变**：那时 arm 那一拍 `trig=0`，`trig_q <= trig` 与
 *     `trig_q <= 1'b0` 写的是同一个值。
 *
 * ★ 溢出语义（pre + post > 131072）：**钳住 post、保留 pre**，并置 `cfg_err`。
 *   为什么是钳 post 而不是报错不采：pre 是"触发前必须留多少"（用户关心的历史），
 *   post 是"触发后还要收多少"（可以让步）；钳完记录区正好是整环 131072 点，
 *   不会越界、不会死锁。`cfg_err` 只在 arm 那一拍按当时的 pre/post 计算，
 *   写 pre/post 本身不改它（SW 要判就先 arm 再读 DEEP_CTL）。
 *   ★ 代价（写清楚，别指望 17 位装下 2^17）：满环 131072 点的记录，`depth`
 *     读回是 **0**（17 位字段回绕）。cfg_err=1 时必然是这种满环情形，SW 据
 *     cfg_err + 自己写的 pre/post 就能还原真实长度。
 *
 * ★ 深度语义：`depth` = 本次记录的**点数** = pre + post_eff（post_eff 是钳位后的
 *   post）。它在 **arm 那一拍**就定下来（读 pre/post 的生效值当场锁存），所以
 *   冻结前后读到的都是同一个数；arm 之前是 0。
 *
 * ★ 与 FIFO 的关系：`wr_en` 接的是采样器的 `fifo_wr`（= `do_wr`，已经含
 *   run / 触发闸门 / 块门控 / `!full`）。⇒ **FIFO 满的时候深存储也停**。
 *   这是按 W4 题面"接采样器写侧抽头"的必然结果：深存储记的是"真正进了 FIFO 的
 *   样本"。要在板上连续录满 131072 点，PS 必须同时排空 FIFO（或把 RATE_DIV 调大
 *   让 FIFO 不满）—— 这一点写进 docs/寄存器表_v1.md §12.4。
 *
 * ★ 不变量（tb_deep_mem 逐条钉住）：
 *   1) arm 之前 done=0；
 *   2) done=1 之后写指针停住（不再覆盖），直到下一次 arm 或 abort；
 *   3) 写 DEEP_ADDR 不改变写指针（读通路与写通路完全分离）；
 *   4) pre=0 时记录区从 trig_ptr 开始（只留触发后的 post 个点）；
 *   5) abort（idx65.bit2）清 done/armed/depth，环继续写，之后可以重新 arm。
 *
 * ★ 模板（综合）：
 *   · 阵列 `(* ram_style = "block" *)`、**不复位**、`initial` 清零（仿真确定性）；
 *   · 读与写在**同一个 always_ff**、同一个时钟里 ⇒ Vivado 推成一块简单双口
 *     BRAM（1R1W），不会因为拆成两个 always 而翻倍（sync_mem_dp.sv 头部的坑）；
 *   · 读数据打一拍（`if (rd_en) rd_data <= mem[rd_ptr]`），组合路径上**没有**
 *     RAM 输出 ⇒ 不会出现"组合读 BRAM"的时序问题。
 *   · 用量：131072 × 16 = 2,097,152 bit；RAMB36 = 36 Kb ⇒ 位宽 16 要用 18 位的
 *     粒度（2K×18 / 4K×9 两片），实际推断 **64 块 RAMB36**（板级 50 + 64 = 114/140）。
 * ============================================================================= */
`default_nettype none

module deep_mem #(
    /* 记录深度 = 2^AW 点。只支持 AW=17（131072）：再大就把 92 块空闲 BRAM 吃穿，
     * 再小则"深存储"没意义。参数留着只是为了 TB 可以按同一个算式核对。 */
    parameter int AW = 17
) (
    input  wire         clk,
    input  wire         rst,

    /* ---- 写侧：采样器的 FIFO **写**抽头（xadc_sampler 的 fifo_wr / fifo_wdata）----
     * 不是 `pop`（W7 的 tap 抽的是弹出），两者互不冲突：一个是"进队列"，
     * 一个是"出队列"。深存储记的是进队列的那个样本。 */
    input  wire         wr_en,
    input  wire  [15:0] wr_data,

    /* ---- 控制（rec_mmio idx65 / idx66 / idx67）---- */
    input  wire         arm,            // 电平，**上升沿**：清 done、armed=1、base=wptr
    input  wire         abort,          // 电平，**单拍**：清 done/armed/depth（不碰 mem/wptr）
    input  wire         trig,           // 电平，**上升沿**：trig_ptr = wptr（顶层 fired | 强制）
    input  wire  [16:0] pre,            // idx66 DEEP_PRE：触发前点数 [16:0]
    input  wire  [16:0] post,           // idx67 DEEP_POST：触发后点数 [16:0]

    /* ---- 回读窗口（rec_mmio idx68 / idx69）----
     * rd_addr 是相对**记录区起点**（= trig_ptr - pre）的偏移；rd_en 单拍；
     * rd_data 在 rd_en 之后**下一拍**有效（与 sync_mem_dp 的读契约一致）。 */
    input  wire  [16:0] rd_addr,
    input  wire         rd_en,
    output logic [15:0] rd_data,

    /* ---- 状态（rec_mmio idx65 读 / idx70 DEEP_ST）---- */
    output logic        done,           // 1 = 已收满 pre+post，冻结
    output logic        armed,          // 1 = 已 arm、还没冻结
    output logic        cfg_err,        // 1 = arm 时 pre+post > 131072（post 被钳）
    output logic [16:0] trig_ptr,       // 触发那一刻的写指针（绝对，按 2^17 回绕）
    output logic [16:0] depth           // 本次记录长度 = pre + post_eff
);

    localparam int          WORDS   = (1 << AW);        // 131072
    /* 131072 装不进 17 位 ⇒ 比较/加法一律用 18 位。写成 18'h 常量而不是
     * `WORDS[17:0]`（对 int 参数做位选在个别工具上不干净）。 */
    localparam logic [17:0] WORDS18 = 18'd131072;

    /* ------------------------------ 存储阵列 ------------------------------
     * 17 位指针、16 位数据、单写口 + 单读口。阵列**不复位**（清 2 Mb 触发器是
     * 综合/时序灾难，而且复位值对"空/满"判定毫无用处 —— 判据全在指针上）。
     * initial 只为了让仿真从确定值开始（Vivado 会把它折成 INIT 位，全 0）。
     * -------------------------------------------------------------------- */
    (* ram_style = "block" *) logic [15:0] mem [0:WORDS-1];

    logic [16:0] wptr;                  // 自由运行写指针（环形）
    logic [16:0] base;                  // arm 那一刻的 wptr（诊断：trig_off 的参考点）
    logic [16:0] trig_off;              // trig_ptr - base（"arm 之后过多少个样本才触发"）
    logic [16:0] trig_ptr_r;
    logic [16:0] rec_base;              // 记录区起点 = trig_ptr - pre（回读基址）
    logic [16:0] pre_l, post_l;         // arm 时锁存的生效值（post_l 已钳位）
    logic [17:0] depth_r;               // pre_l + post_l（18 位：131072 要 18 位）
    logic [16:0] post_cnt;              // 触发后已收的样本数
    logic        trig_seen;             // 本次 arm 之后已经触发过
    logic        arm_q, trig_q;         // 边沿检测

    wire arm_ev  = arm  & ~arm_q;
    wire trig_ev = trig & ~trig_q;

    /* ------------------------- 溢出：钳 post、保 pre -------------------------
     * pre 是 17 位（≤131071），post 也是 17 位（≤131071），所以 pre+post 最多
     * 262142，必须用 18 位加。钳位后 post_eff = 131072 - pre ≤ 131070（因为
     * 只有 pre ≥ 2 时才可能越界），一定装得进 17 位。
     * -------------------------------------------------------------------- */
    wire [17:0] sum18      = {1'b0, pre} + {1'b0, post};
    wire        cfg_over   = (sum18 > WORDS18);
    wire [17:0] post_eff18 = cfg_over ? (WORDS18 - {1'b0, pre}) : {1'b0, post};
    wire [16:0] post_eff   = post_eff18[16:0];

    /* 冻结后彻底不写（"done=1 后写指针停住，不再覆盖"）。
     * ★ 注意用的是 `!done` 而不是 `!armed`：arm 之前环也在写（预触发样本就是
     *   这么攒出来的），arm/trig 都不影响写指针，只有冻结才停。 */
    wire wr_ok  = wr_en && !done;

    /* 回读地址 = 记录区起点 + 偏移（17 位加法自动按 2^17 回绕）。 */
    wire [16:0] rd_ptr = rec_base + rd_addr;

    /* ------------------------------ 控制状态机 ------------------------------
     * 一个 always_ff 管所有控制寄存器（本仓库的硬规矩：一个寄存器只能在一个
     * always 块里被赋值）。优先级：rst > abort > arm > trig > post 计数。
     * -------------------------------------------------------------------- */
    always_ff @(posedge clk) begin
        if (rst) begin
            wptr       <= 17'd0;
            base       <= 17'd0;
            trig_off   <= 17'd0;
            trig_ptr_r <= 17'd0;
            rec_base   <= 17'd0;
            pre_l      <= 17'd0;
            post_l     <= 17'd0;
            depth_r    <= 18'd0;
            post_cnt   <= 17'd0;
            trig_seen  <= 1'b0;
            done       <= 1'b0;
            armed      <= 1'b0;
            cfg_err    <= 1'b0;
            arm_q      <= 1'b0;
            trig_q     <= 1'b0;
        end else begin
            arm_q  <= arm;
            trig_q <= trig;

            /* 写指针：自由运行，冻结后停（见 wr_ok） */
            if (wr_ok) wptr <= wptr + 17'd1;

            if (abort) begin
                /* abort/clear：只是"放开冻结"，环的内容与写指针都不动
                 * （下一次 arm 重新记 base 才决定新的记录区）。 */
                done      <= 1'b0;
                armed     <= 1'b0;
                trig_seen <= 1'b0;
                post_cnt  <= 17'd0;
                depth_r   <= 18'd0;
                cfg_err   <= 1'b0;
            end else if (arm_ev) begin
                /* arm：清 done、武装、记 base；pre/post 的**生效值**当场锁存，
                 * 之后 SW 再改 pre/post 不会把这一轮的记录区改掉（也不会改
                 * depth/cfg_err —— 要改就重新 arm）。 */
                done       <= 1'b0;
                armed      <= 1'b1;
                trig_seen  <= 1'b0;
                /* ★ R10（v1.0.0）：arm 那一拍把**触发边沿检测器**清 0。
                 *   为什么：`trig` = 顶层的 `trig_fired | 强制`，而 fired 是
                 *   trigger_unit 的粘滞位（一次触发后一直高）。若 arm 时它还高着，
                 *   上面那句 `trig_q <= trig` 会把 trig_q 写成 1 ⇒ 之后 trig 一直
                 *   高、**不会再有上升沿** ⇒ 本模块永远不冻结（done 卡 0）。
                 *   清 0 之后，下一拍 `trig_ev = trig & ~trig_q` 成立 ⇒ 那次"已经
                 *   发生过的触发"被当成 arm 之后的那一次照常记账，收满 post 就冻结。
                 *   ★ 正常路径（先清 fired 再 arm）逐位不变：trig=0 时
                 *     `trig_q <= trig` 本来就是 0，这两句写的是同一个值。 */
                trig_q     <= 1'b0;
                base       <= wptr;
                trig_ptr_r <= 17'd0;
                trig_off   <= 17'd0;
                rec_base   <= wptr - pre;
                pre_l      <= pre;
                post_l     <= post_eff;
                depth_r    <= {1'b0, pre} + {1'b0, post_eff};
                cfg_err    <= cfg_over;
                post_cnt   <= 17'd0;
            end else if (trig_ev && armed && !trig_seen) begin
                /* 触发那一拍：trig_ptr = 当前写指针。
                 * ★ 同拍若正好有一个样本在写，那个样本落在 **post 区**（它的地址
                 *   就是 wptr = trig_ptr），所以它算 post 的第 1 个。
                 *     pre=0 时记录区就从 trig_ptr 开始（不变量 #4）。 */
                trig_seen  <= 1'b1;
                trig_ptr_r <= wptr;
                trig_off   <= wptr - base;
                rec_base   <= wptr - pre_l;
                if (wr_ok) begin
                    post_cnt <= 17'd1;
                    if (post_l <= 17'd1) begin
                        done  <= 1'b1;
                        armed <= 1'b0;
                    end
                end else begin
                    post_cnt <= 17'd0;
                    if (post_l == 17'd0) begin
                        done  <= 1'b1;
                        armed <= 1'b0;
                    end
                end
            end else if (trig_seen && !done && wr_ok) begin
                /* 触发后逐样本计数：收满 post 个就冻结。 */
                post_cnt <= post_cnt + 17'd1;
                if ((post_cnt + 17'd1) >= post_l) begin
                    done  <= 1'b1;
                    armed <= 1'b0;
                end
            end
        end
    end

    /* ------------------------------ RAM 读写口 ------------------------------
     * ★ 读与写必须在**同一个 always_ff**（sync_mem_dp.sv 头部的综合要点），
     *   否则 Vivado 会推成两块 RAM（占用翻倍）。阵列本身不复位。
     * -------------------------------------------------------------------- */
    integer i;
    initial begin
        for (i = 0; i < WORDS; i = i + 1) mem[i] = 16'h0000;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            rd_data <= 16'd0;
        end else begin
            if (rd_en) rd_data <= mem[rd_ptr];      // 1 拍延迟（rd_addr → rd_data）
            if (wr_ok) mem[wptr] <= wr_data;        // 自由运行写（冻结后停）
        end
    end

    assign trig_ptr = trig_ptr_r;
    /* depth 是 17 位字段：满环（pre+post_eff == 131072）时读回 0（见文件头）。 */
    assign depth    = depth_r[16:0];

endmodule

`default_nettype wire
