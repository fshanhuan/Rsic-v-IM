`timescale 1ns / 1ps

/* =============================================================================
 * tb_rv_deep.sv — J1 深存储只读窗口（board/rv_deep.sv）自检台
 * -----------------------------------------------------------------------------
 * 被测的是 idx16..20 的契约（docs/寄存器表_v1.md:256 的空号）：
 *   16 写 = 发一次单拍 rd_en，读回影子；17 = deep_mem.rd_data（下一拍有效）；
 *   18/19 = {res_err, done, valid}；19 写 bit0 置 done / bit1 清 done；
 *   20 = 0x4450_3031。两个读视图（PS / 软核）必须同时正确。
 *
 * 只例化 rv_deep + 一个**行为级 deep_mem 读口模型**（1R1W、rd_en 单拍、
 * rd_data 下一拍有效并保持，deep_mem.sv:19-20 / 261-268），不跑 CPU、不跑
 * 整条采集链：失败定位永远是窗口本身，不会混进程序或采样器的错。
 *
 * ★ 为什么 tb 里还有一段"两主 mux"（deep_rd_en_m/deep_rd_addr_m）：
 *   交付里那两行在 board/board_top_ps_rec.sv §3d（CPU 优先），但那个顶层还要
 *   AXI/XADC/DRP，整片拉进 iverilog 只会把 5 分钟花在无关模块上。这里按交付
 *   的两行**逐字重写**（连括号顺序都一致），并用 deep_rd_en_m/addr_m 驱动
 *   deep 模型 ⇒ T8 测的就是"PS 写 idx68 与 CPU 读并发时 CPU 赢"这条判决。
 *   若以后改板级 mux，必须同步改这里的两行（否则 T8 测的是旧判决）。
 *
 * 12 个用例（每条打印 [PASS]/[FAIL]，最后一行 == RESULT: n pass / m fail ==）：
 *   T1  复位后所有影子 0：idx16=0 idx17=0 idx18=0（valid/done/res_err 全 0）
 *   T2  idx16 写 → 影子读回一致（CPU/PS 两个视图）；地址 17 位不截断
 *   T3  valid：复位 0，写 idx16 后置 1 并粘滞
 *   T4  读时序：写 idx16 的**同拍** idx17 还是旧字，**下一拍**才是新字并保持
 *   T5  done：CPU 写 idx19.bit0 置、.bit1 清；idx19 读回逐位等于 idx18
 *   T6  done：PS 写 idx19.bit0/.bit1 同样能置/清（重新武装的那条路）
 *   T7  ★ 核心风险：PS 同一拍发事务（rd_idx 被抢成 16）时，CPU 读 idx17
 *       仍拿到自己的**数据**，不是 idx16 的地址影子
 *   T8  ★ 两主优先序：PS 写 idx68（deep_rd_en_ps）与 CPU 写 idx16 同拍，
 *       deep_mem 收到的是 CPU 的地址；CPU 读 idx17 拿到的是 CPU 那一桶
 *   T9  常量/空号：idx20=0x4450_3031（两个视图）；idx17 高 16 位为 0；
 *       外来号 0/21/26/33/63 读 0（与 rv_bridge/rv_zip 不串号）
 *   T10 res_err 影子：deep_cfg_err=1 后 idx18.bit2=1，撤掉后回 0
 *   T11 PS 写 idx16：影子更新 + 同拍发一次读（PS 也能用这个窗做诊断）
 *   T12 运行中复位：所有影子回 0，idx20 仍是常量（常量不该被复位影响）
 *
 * 跑法（工程根目录，PowerShell）：
 *   $iv='D:\eda_tools\iverilog\bin\iverilog.exe'; $vvp='D:\eda_tools\iverilog\bin\vvp.exe'
 *   & $iv -g2012 -o "$env:TEMP\tb_rv_deep.vvp" -s tb_rv_deep sim\tb_rv_deep.sv board\rv_deep.sv
 *   & $vvp "$env:TEMP\tb_rv_deep.vvp"
 * ============================================================================= */
module tb_rv_deep;

    localparam logic [31:0] DP_ID = 32'h4450_3031;

    /* ------------------------------ 时钟/复位 ------------------------------ */
    logic clk = 1'b0;
    logic rst = 1'b1;
    always #10 clk = ~clk;

    /* ------------------------------ DUT 端口 ------------------------------ */
    logic [6:0]  rd_idx   = 7'd0;          // PS 视图（真实板级 = mmio_idx）
    logic [31:0] rd_data;
    logic [6:0]  cpu_rd_idx = 7'd0;        // 软核视图（真实板级 = ext_idx）
    logic [31:0] cpu_rd_data;

    logic        ps_we    = 1'b0;
    logic [6:0]  ps_idx   = 7'd0;
    logic [31:0] ps_wdata = 32'd0;

    logic        cpu_we    = 1'b0;
    logic [6:0]  cpu_idx   = 7'd0;
    logic [31:0] cpu_wdata = 32'd0;

    logic        deep_rd_en_cpu;
    logic [16:0] deep_rd_addr_cpu;
    logic [15:0] deep_rd_data;
    logic        deep_cfg_err = 1'b0;

    /* PS 诊断口（rec_mmio idx68 的 deep_rd_en/deep_rd_addr）在本 tb 里的等效驱动：
     * 真实板上它是 `we && (idx == 68)` 的单拍选通 + 写数据（rec_mmio.sv:617-618）。 */
    logic        ps_deep_rd_en   = 1'b0;
    logic [16:0] ps_deep_rd_addr = 17'd0;

    /* ★ 与 board/board_top_ps_rec.sv §3d 的 deep_rd_*_m **逐字同形**的两主 mux。
     *   CPU 优先的理由写在那边的注释里（扫描绝不能读错一个样本）。 */
    wire        deep_rd_en_m   = deep_rd_en_cpu | ps_deep_rd_en;
    wire [16:0] deep_rd_addr_m = deep_rd_en_cpu ? deep_rd_addr_cpu : ps_deep_rd_addr;

    /* --------------------- 行为级 deep_mem 读口模型 ---------------------
     * 只实现"读"这一半，但时序与 deep_mem.sv:261-268 逐拍相同：
     *   rd_en 那一拍采地址，**下一拍** rd_data 有效，之后一直保持到下一次读。
     * 数据用地址的算术函数（不建 128K 数组）：同一个地址永远同一个字，不同
     * 地址必不同（T7/T8 判"拿到的是谁的桶"全靠这个）。 */
    logic [16:0] dmem_last_addr = 17'd0;

    function automatic [15:0] dval(input [16:0] a);
        dval = (a * 32'd17 + 32'h0000_0101) & 32'h0000_FFFF;
    endfunction

    always_ff @(posedge clk) begin
        if (rst) begin
            deep_rd_data   <= 16'd0;
            dmem_last_addr <= 17'd0;
        end else if (deep_rd_en_m) begin
            deep_rd_data   <= dval(deep_rd_addr_m);
            dmem_last_addr <= deep_rd_addr_m;
        end
    end

    /* ------------------------------ DUT ------------------------------ */
    rv_deep dut (
        .clk          (clk),
        .rst          (rst),
        .rd_idx       (rd_idx),
        .rd_data      (rd_data),
        .cpu_rd_idx   (cpu_rd_idx),
        .cpu_rd_data  (cpu_rd_data),
        .ps_we        (ps_we),
        .ps_idx       (ps_idx),
        .ps_wdata     (ps_wdata),
        .cpu_we       (cpu_we),
        .cpu_idx      (cpu_idx),
        .cpu_wdata    (cpu_wdata),
        .deep_rd_en   (deep_rd_en_cpu),
        .deep_rd_addr (deep_rd_addr_cpu),
        .deep_rd_data (deep_rd_data),
        .deep_cfg_err (deep_cfg_err)
    );

    /* ------------------------------ 计分 ------------------------------ */
    int pass_cnt = 0;
    int fail_cnt = 0;
    int case_err = 0;

    task automatic chk(input string nm, input int got, input int exp);
        if (got == exp) $display("  ok   %-58s = %0d", nm, got);
        else begin
            $display("  FAIL %-58s = %0d (want %0d)", nm, got, exp);
            case_err++;
        end
    endtask

    task automatic chk32(input string nm, input logic [31:0] got,
                         input logic [31:0] exp);
        if (got === exp) $display("  ok   %-58s = 0x%08h", nm, got);
        else begin
            $display("  FAIL %-58s = 0x%08h (want 0x%08h)", nm, got, exp);
            case_err++;
        end
    endtask

    task automatic case_done(input string nm);
        if (case_err == 0) begin
            pass_cnt++;
            $display("[PASS] %s", nm);
        end else begin
            fail_cnt++;
            $display("[FAIL] %s (%0d checks failed)", nm, case_err);
        end
    endtask

    /* ------------------------------ 端口驱动任务 ------------------------------
     * 与 tb_rv_zip.sv 同节奏：negedge 起、跨一个 posedge、下一个 negedge 撤，
     * 保证"一个写 = 恰好一拍选通"。 */
    task automatic cpu_wr(input [6:0] i, input [31:0] d);
        @(negedge clk);
        cpu_we    = 1'b1;
        cpu_idx   = i;
        cpu_wdata = d;
        @(negedge clk);
        cpu_we    = 1'b0;
    endtask

    task automatic ps_wr(input [6:0] i, input [31:0] d);
        @(negedge clk);
        ps_we    = 1'b1;
        ps_idx   = i;
        ps_wdata = d;
        @(negedge clk);
        ps_we    = 1'b0;
    endtask

    /* 组合读：两个视图同时采（读没有选通，与 rec_mmio/rv_bridge 一样）。
     * 等 #1 是为了让赋值后的组合路径稳定，不跨时钟沿。 */
    task automatic rd_both(input [6:0] ci, input [6:0] pi,
                           output [31:0] c, output [31:0] p);
        cpu_rd_idx = ci;
        rd_idx     = pi;
        #1;
        c = cpu_rd_data;
        p = rd_data;
    endtask

    /* =========================================================================
     * T1：复位后所有影子 = 0
     * ====================================================================== */
    task automatic t1_reset_state;
        logic [31:0] c, p, c18;
        case_err = 0;
        rd_both(7'd16, 7'd16, c, p);
        chk32("T1 idx16 shadow after reset", c, 32'd0);
        chk32("T1 idx16 shadow after reset (PS view)", p, 32'd0);
        rd_both(7'd17, 7'd17, c, p);
        chk32("T1 idx17 data after reset", c, 32'd0);
        rd_both(7'd18, 7'd18, c18, p);
        chk32("T1 idx18 after reset (valid/done/res_err all 0)", c18, 32'd0);
        chk("T1 valid_r internal is 0", dut.valid_r, 0);
        chk("T1 done_r internal is 0", dut.done_r, 0);
        chk("T1 res_err_r internal is 0", dut.res_err_r, 0);
        case_done("T1 reset: every shadow is 0");
    endtask

    /* =========================================================================
     * T2：idx16 写 → 影子读回（两个视图一致；17 位不截断）
     * ====================================================================== */
    task automatic t2_shadow;
        logic [31:0] c, p;
        case_err = 0;
        cpu_wr(7'd16, 32'h0001_ABCD);         // 17 位满量程：0x1ABCD
        rd_both(7'd16, 7'd16, c, p);
        chk32("T2 idx16 shadow readback (CPU view)", c, 32'h0001_ABCD);
        chk32("T2 idx16 shadow readback (PS view)",  p, 32'h0001_ABCD);
        cpu_wr(7'd16, 32'h0000_0005);
        rd_both(7'd16, 7'd16, c, p);
        chk32("T2 idx16 shadow follows the last write", c, 32'h0000_0005);
        chk("T2 addr_r internal is 17'd5", dut.addr_r, 5);
        case_done("T2 idx16 write -> shadow readback");
    endtask

    /* =========================================================================
     * T3：valid 复位 0、写 idx16 后置 1 并粘滞
     * ====================================================================== */
    task automatic t3_valid;
        logic [31:0] c, p;
        case_err = 0;
        /* 复位后的 valid=0 已由 T1 钉住；T2 写过两次 idx16，所以这里先确认它
         * 还是 1 —— 这正是"粘滞"的前半段（不会自己回 0）。 */
        rd_both(7'd18, 7'd18, c, p);
        chk("T3 valid still 1 from T2's writes (sticky)", c[0], 1);
        cpu_wr(7'd16, 32'h0000_0022);
        rd_both(7'd18, 7'd18, c, p);
        chk("T3 valid set by idx16 write", c[0], 1);
        chk("T3 done still 0 after a read", c[1], 0);
        /* 只读不写：过 4 拍还是 1（粘滞，不随读清除） */
        repeat (4) @(posedge clk);
        rd_both(7'd18, 7'd18, c, p);
        chk("T3 valid sticky across later reads", c[0], 1);
        case_done("T3 valid: reset 0, set by idx16, sticky");
    endtask

    /* =========================================================================
     * T4：读数据时序 —— 同拍旧、下一拍新
     * -------------------------------------------------------------------------
     * 先把 deep 模型打到地址 0 的字（0x0101），然后写 idx16=7 并**在写的那一拍
     * 采样** idx17：必须还是 0x0101（同拍不是新数据）；跨过 posedge 后必须变成
     * dval(7) 并一直保持。
     * ====================================================================== */
    task automatic t4_read_timing;
        logic [31:0] same_cyc, next_cyc, hold_cyc;
        logic [15:0] exp7;
        case_err = 0;
        cpu_wr(7'd16, 17'd0);                 // 让 deep 模型先给出 addr 0 的字
        rd_both(7'd17, 7'd17, same_cyc, hold_cyc);
        chk("T4 deep model served addr 0 first", dmem_last_addr, 0);
        chk32("T4 idx17 before the new read", same_cyc, {16'b0, dval(17'd0)});

        exp7 = dval(17'd7);
        @(negedge clk);
        cpu_we    = 1'b1;
        cpu_idx   = 7'd16;
        cpu_wdata = 17'd7;
        cpu_rd_idx = 7'd17;
        rd_idx     = 7'd17;
        #1;
        same_cyc = cpu_rd_data;               // 写的那一拍：还没换
        chk("T4 read issued same cycle as idx16 write", deep_rd_en_m, 1);
        chk("T4 deep_mem gets addr 7 same cycle", deep_rd_addr_m, 7);
        chk32("T4 idx17 stays OLD in the write cycle", same_cyc, {16'b0, dval(17'd0)});
        @(negedge clk);                        // posedge 已过：读数据打进来
        cpu_we = 1'b0;
        next_cyc = cpu_rd_data;
        chk32("T4 idx17 is NEW on the next cycle", next_cyc, {16'b0, exp7});
        chk("T4 deep model served addr 7", dmem_last_addr, 7);

        repeat (3) @(posedge clk);
        #1;
        hold_cyc = cpu_rd_data;
        chk32("T4 idx17 holds the new word", hold_cyc, {16'b0, exp7});
        chk("T4 idx17 upper 16 bits are 0", (hold_cyc >> 16) & 32'hFFFF, 0);
        case_done("T4 read is 1-cycle: same cycle old, next cycle new");
    endtask

    /* =========================================================================
     * T5：done 由 CPU 置/清；idx19 读回逐位等于 idx18
     * ====================================================================== */
    task automatic t5_done_cpu;
        logic [31:0] c, p, c19, p19;
        case_err = 0;
        cpu_wr(7'd19, 32'h0000_0001);         // bit0 = 置 done
        rd_both(7'd18, 7'd18, c, p);
        chk("T5 done set by CPU idx19.bit0", c[1], 1);
        rd_both(7'd19, 7'd19, c19, p19);
        chk32("T5 idx19 reads back as idx18 (CPU view)", c19, c);
        chk32("T5 idx19 reads back as idx18 (PS view)",  p19, p);
        cpu_wr(7'd19, 32'h0000_0002);         // bit1 = 清 done
        rd_both(7'd18, 7'd18, c, p);
        chk("T5 done cleared by CPU idx19.bit1", c[1], 0);
        chk("T5 valid unaffected by idx19 write", c[0], 1);
        /* bit0/bit1 都没写的写操作不改状态 */
        cpu_wr(7'd19, 32'h0000_0000);
        rd_both(7'd18, 7'd18, c, p);
        chk("T5 idx19 write with no action bits changes nothing", c[1], 0);
        case_done("T5 done set/clear via CPU idx19");
    endtask

    /* =========================================================================
     * T6：done 由 PS 置/清（"PS 要能清" —— 否则固件没法重新武装）
     * ====================================================================== */
    task automatic t6_done_ps;
        logic [31:0] c, p;
        case_err = 0;
        ps_wr(7'd19, 32'h0000_0001);
        rd_both(7'd18, 7'd18, c, p);
        chk("T6 done set by PS idx19.bit0", c[1], 1);
        chk("T6 PS view sees the same done", p[1], 1);
        ps_wr(7'd19, 32'h0000_0002);
        rd_both(7'd18, 7'd18, c, p);
        chk("T6 done cleared by PS idx19.bit1 (re-arm path)", c[1], 0);
        case_done("T6 done set/clear via PS idx19");
    endtask

    /* =========================================================================
     * T7：★ 核心风险 —— PS 同一拍发事务，CPU 读 idx17 仍拿自己的字
     * -------------------------------------------------------------------------
     * 真板上的形状：board_top_ps_rec.sv:267 `mmio_idx = m_req ? PS_idx : ext_idx`。
     * PS 读 idx16（调试地址影子）那一拍，若 rv_deep 只有一份译码，软核读 idx17
     * 会拿到 idx16 的影子（= 地址），而不是 deep_mem 的数据 —— 包络就错一桶。
     * 这里把 rd_idx 钉成 16、cpu_rd_idx 钉成 17，同一拍采两个视图。
     * ====================================================================== */
    task automatic t7_ps_steals_idx;
        logic [31:0] c, p;
        logic [15:0] expA;
        case_err = 0;
        cpu_wr(7'd16, 17'd300);                // A = 300
        expA = dval(17'd300);
        @(negedge clk);
        rd_idx     = 7'd16;                    // 这一拍 mmio_idx 被 PS 抢成 16
        cpu_rd_idx = 7'd17;                    // 软核读的是 17
        ps_we      = 1'b0;                     // PS 纯读事务
        #1;
        c = cpu_rd_data;
        p = rd_data;
        chk("T7 PS view this cycle = idx16 shadow", p, 300);
        chk32("T7 CPU idx17 gets deep_mem DATA, not the shadow", c,
              {16'b0, expA});
        chk("T7 the two views are genuinely different", (c != p) ? 1 : 0, 1);
        @(negedge clk);
        rd_idx = 7'd17;
        #1;
        chk32("T7 CPU idx17 unchanged after the PS transaction",
              {16'b0, expA}, cpu_rd_data);
        case_done("T7 PS same-cycle transaction does not steal idx17 from the CPU");
    endtask

    /* =========================================================================
     * T8：★ 两主优先序 —— PS 写 idx68（deep_rd_en_ps）与 CPU 写 idx16 同拍
     * -------------------------------------------------------------------------
     * 判决就是板级那两行：deep_rd_en_m = cpu | ps；deep_rd_addr_m = cpu ? cpu : ps。
     * 期望：deep_mem 收到 CPU 的地址、CPU 下一次读 idx17 拿到 CPU 那一桶；
     * PS 独占时仍能正常读（mux 不能把 PS 饿死）。
     * ====================================================================== */
    task automatic t8_deep_port_priority;
        logic [31:0] c, p;
        logic [15:0] expA, expB;
        case_err = 0;
        expA = dval(17'h0_0042);
        expB = dval(17'h0_1234);
        chk("T8 patterns differ (test is not vacuous)",
            (expA != expB) ? 1 : 0, 1);

        @(negedge clk);
        cpu_we          = 1'b1;
        cpu_idx         = 7'd16;
        cpu_wdata       = 17'h0_0042;
        ps_deep_rd_en   = 1'b1;                // PS 同一拍写 idx68
        ps_deep_rd_addr = 17'h0_1234;
        #1;
        chk("T8 both masters request the deep port", deep_rd_en_m, 1);
        chk("T8 deep_rd_addr_m takes the CPU address", deep_rd_addr_m, 17'h0_0042);
        @(negedge clk);
        cpu_we        = 1'b0;
        ps_deep_rd_en = 1'b0;
        chk("T8 deep_mem served the CPU address", dmem_last_addr, 17'h0_0042);
        chk32("T8 deep data is the CPU's word", {16'b0, deep_rd_data},
              {16'b0, expA});
        cpu_rd_idx = 7'd17;
        #1;
        c = cpu_rd_data;
        chk32("T8 CPU idx17 = CPU word, PS request was dropped", c, {16'b0, expA});

        /* PS 独占：mux 必须放行 PS 的地址 */
        @(negedge clk);
        ps_deep_rd_en   = 1'b1;
        ps_deep_rd_addr = 17'h0_1234;
        #1;
        chk("T8 PS-only request picks the PS address", deep_rd_addr_m, 17'h0_1234);
        @(negedge clk);
        ps_deep_rd_en = 1'b0;
        chk("T8 deep_mem served the PS address", dmem_last_addr, 17'h0_1234);
        chk32("T8 deep data is the PS's word", {16'b0, deep_rd_data},
              {16'b0, expB});
        case_done("T8 deep read port: CPU wins the same-cycle collision");
    endtask

    /* =========================================================================
     * T9：常量与空号
     * ====================================================================== */
    task automatic t9_id_and_foreign;
        logic [31:0] c, p;
        int bad;
        case_err = 0;
        rd_both(7'd20, 7'd20, c, p);
        chk32("T9 idx20 = 0x44503031 (CPU view)", c, DP_ID);
        chk32("T9 idx20 = 0x44503031 (PS view)",  p, DP_ID);
        cpu_wr(7'd19, 32'h0000_0001);          // done=1，确认 idx20 不受影响
        rd_both(7'd20, 7'd20, c, p);
        chk32("T9 idx20 constant even when done=1", c, DP_ID);
        cpu_wr(7'd19, 32'h0000_0002);

        bad = 0;
        begin
            rd_both(7'd0,  7'd0,  c, p); if (c !== 32'd0 || p !== 32'd0) bad++;
            rd_both(7'd21, 7'd21, c, p); if (c !== 32'd0 || p !== 32'd0) bad++;
            rd_both(7'd26, 7'd26, c, p); if (c !== 32'd0 || p !== 32'd0) bad++;
            rd_both(7'd33, 7'd33, c, p); if (c !== 32'd0 || p !== 32'd0) bad++;
            rd_both(7'd63, 7'd63, c, p); if (c !== 32'd0 || p !== 32'd0) bad++;
        end
        chk("T9 foreign idx (0/21/26/33/63) read 0 in both views", bad, 0);
        case_done("T9 idx20 constant + no cross-talk with rv_bridge/rv_zip");
    endtask

    /* =========================================================================
     * T10：res_err 是 deep_cfg_err 的寄存器影子（idx18.bit2）
     * ====================================================================== */
    task automatic t10_res_err_shadow;
        logic [31:0] c, p;
        case_err = 0;
        @(negedge clk);
        deep_cfg_err = 1'b1;
        @(negedge clk);
        rd_both(7'd18, 7'd18, c, p);
        chk("T10 res_err shadow set by deep_cfg_err", c[2], 1);
        chk("T10 valid stays 1 (untouched by res_err)", c[0], 1);
        chk("T10 done stays 0 (untouched by res_err)", c[1], 0);
        @(negedge clk);
        deep_cfg_err = 1'b0;
        @(negedge clk);
        rd_both(7'd18, 7'd18, c, p);
        chk("T10 res_err shadow follows cfg_err back to 0", c[2], 0);
        case_done("T10 res_err is the registered shadow of deep_cfg_err");
    endtask

    /* =========================================================================
     * T11：PS 写 idx16 —— 影子更新 + 同拍发一次读
     * ====================================================================== */
    task automatic t11_ps_addr_write;
        logic [31:0] c, p;
        logic [15:0] exp;
        case_err = 0;
        exp = dval(17'h1_0002);
        ps_wr(7'd16, 32'h0001_0002);
        rd_both(7'd16, 7'd16, c, p);
        chk32("T11 PS idx16 write updates the shadow (CPU view)", c, 32'h0001_0002);
        chk32("T11 PS idx16 write updates the shadow (PS view)",  p, 32'h0001_0002);
        chk("T11 PS idx16 write issued a deep read", dmem_last_addr, 17'h1_0002);
        chk32("T11 idx17 has the PS-requested word", {16'b0, deep_rd_data},
              {16'b0, exp});
        chk("T11 PS write also keeps valid at 1", dut.valid_r, 1);
        case_done("T11 PS can drive idx16 too (shadow + one read)");
    endtask

    /* =========================================================================
     * T12：运行中复位 —— 影子全 0，常量不变
     * ====================================================================== */
    task automatic t12_reset_again;
        logic [31:0] c, p;
        case_err = 0;
        cpu_wr(7'd19, 32'h0000_0001);
        cpu_wr(7'd16, 17'h0_00AA);
        @(negedge clk);
        rst = 1'b1;
        repeat (4) @(posedge clk);
        #1;
        rd_both(7'd16, 7'd16, c, p);
        chk32("T12 idx16 shadow 0 after reset", c, 32'd0);
        rd_both(7'd17, 7'd17, c, p);
        chk32("T12 idx17 data 0 after reset", c, 32'd0);
        rd_both(7'd18, 7'd18, c, p);
        chk32("T12 idx18 0 after reset", c, 32'd0);
        chk("T12 valid/done/res_err internals 0",
            {dut.valid_r, dut.done_r, dut.res_err_r}, 3'b000);
        rd_both(7'd20, 7'd20, c, p);
        chk32("T12 idx20 still DP01 after reset", c, DP_ID);
        @(negedge clk);
        rst = 1'b0;
        repeat (2) @(posedge clk);
        case_done("T12 reset clears every shadow, not the ID constant");
    endtask

    /* =========================================================================
     * 主流程
     * ====================================================================== */
    initial begin
        $display("== tb_rv_deep: J1 deep-memory read window idx16..20 ==");
        rst = 1'b1;
        repeat (8) @(posedge clk);
        @(negedge clk);
        rst = 1'b0;
        repeat (3) @(posedge clk);
        @(negedge clk);

        t1_reset_state();
        t2_shadow();
        t3_valid();
        t4_read_timing();
        t5_done_cpu();
        t6_done_ps();
        t7_ps_steals_idx();
        t8_deep_port_priority();
        t9_id_and_foreign();
        t10_res_err_shadow();
        t11_ps_addr_write();
        t12_reset_again();

        if (fail_cnt == 0) $display("PASS %0d", pass_cnt);
        else               $display("FAIL %0d", fail_cnt);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) $fatal(1, "tb_rv_deep FAILED");
        $finish;
    end

    initial begin
        #1_000_000;
        $display("[FAIL] timeout at %0t", $time);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $fatal(1, "timeout");
    end

endmodule
