`timescale 1ns / 1ps

/* =============================================================================
 * tb_rv_zip.sv — W7 硬件半边（board/rv_zip.sv）自检台
 * -----------------------------------------------------------------------------
 * 被测的就是契约 docs/规格_W7软核压缩.md §2/§2.1/§3.1 的 RTL 那一半：
 *   tap 双缓冲冻结 / idx26/27 逐样本回读 / idx28/29 结果区 / idx30/31 发布 /
 *   idx32 状态位 / idx33 版本号 / acq_reset 语义 / 外来 idx 不串扰。
 *
 * 只例化 rv_zip（**不例化 CPU、不跑压缩程序**）：软核的行为用任务直接驱动
 * cpu_we/cpu_idx/cpu_wdata 模拟；采样器用 fifo_wr/fifo_waddr/fifo_wdata 模拟。
 * 这样失败的定位永远是"硬件这一半"，不会混进程序/编码器的错。
 *
 * 10 个用例（每条打印 [PASS]/[FAIL]，最后一行 == RESULT: n pass / m fail ==）：
 *   T1  写 1024 个样本（fifo_wr 脉冲 + 递增地址）→ adc_full 上升 → idx32[0]==1
 *   T2  通过 idx26/idx27 把 1024 个样本逐个读回来比对（**最关键**：验证
 *       "先写地址、后读数据"下 1 拍寄存读的时序是对的）
 *   T3  冻结后再写 1024 个新样本 → 冻结区内容不变（双缓冲的全部意义）
 *   T4  软核写 idx28（取帧）→ tap_busy；再抬一次 adc_full → idx32[3]==1 且
 *       冻结区不变（丢帧不覆盖）
 *   T5  软核 push 若干字 → PS 用 idx28/idx29 逐字读回；一个脉冲只 push 一个
 *   T6  idx31/idx30 写入后 idx30/idx32[1] 正确；PS 写 idx30 后 res_done 清 0
 *   T7  push 超过 1024 字 → idx32[2]==1，且结果区已有的字不被踩
 *   T8  acq_reset 后 idx32[0]==0 && idx32[3]==0，且不碰 res_done
 *   T9  外来 idx（0/21/40/55/63）读回 0（与 rv_bridge 的 21/55..63 不撞）
 *   T10 reset 后 idx26..32 全 0、idx32==0（idx33 是常量版本号）
 *
 * 跑法（工程根目录）：
 *   iverilog -g2012 -o %TEMP%\w7_rtl\tb_rv_zip.vvp -s tb_rv_zip ^
 *       sim\tb_rv_zip.sv board\rv_zip.sv
 *   vvp %TEMP%\w7_rtl\tb_rv_zip.vvp
 * ============================================================================= */
module tb_rv_zip;

    localparam int FIFO_AW = 10;

    /* ------------------------------ 时钟/复位 ------------------------------ */
    logic clk = 1'b0;
    logic rst = 1'b1;
    always #10 clk = ~clk;

    /* ------------------------------ DUT 端口 ------------------------------ */
    logic [5:0]  rd_idx   = 6'd0;
    logic [31:0] rd_data;
    /* 软核专用读视图（W7 并发抢读修复）：本 tb 里与 rd_idx 同源，另有一条
     * 专测"两个视图可以同时看不同 idx"（T11）。 */
    logic [5:0]  cpu_rd_idx = 6'd0;
    logic [31:0] cpu_rd_data;

    logic        ps_we    = 1'b0;
    logic [5:0]  ps_idx   = 6'd0;
    logic [31:0] ps_wdata = 32'd0;

    logic        cpu_we    = 1'b0;
    logic [5:0]  cpu_idx   = 6'd0;
    logic [31:0] cpu_wdata = 32'd0;

    logic        fifo_wr    = 1'b0;
    logic [9:0]  fifo_waddr = 10'd0;
    logic [15:0] fifo_wdata = 16'd0;
    logic        adc_full   = 1'b0;
    logic        acq_reset  = 1'b0;
    logic [31:0] sample_cnt = 32'd0;

    rv_zip #(.FIFO_AW (FIFO_AW)) dut (
        .clk        (clk),
        .rst        (rst),
        .rd_idx     (rd_idx),
        .rd_data    (rd_data),
        .cpu_rd_idx  (cpu_rd_idx),
        .cpu_rd_data (cpu_rd_data),
        .ps_we      (ps_we),
        .ps_idx     (ps_idx),
        .ps_wdata   (ps_wdata),
        .cpu_we     (cpu_we),
        .cpu_idx    (cpu_idx),
        .cpu_wdata  (cpu_wdata),
        .fifo_wr    (fifo_wr),
        .fifo_waddr (fifo_waddr),
        .fifo_wdata (fifo_wdata),
        .adc_full   (adc_full),
        .acq_reset  (acq_reset),
        .sample_cnt (sample_cnt)
    );

    /* 内部状态探针：tap_busy/tap_ready 在 idx32 里没有独立位（busy 不对外），
     * 但 T4/T6/T8 需要直接判"取帧后忙/发布后放行"，所以按 tb_xadc_cfg 的先例
     * （它探 dut.st）直接层次引用。 */
    wire tb_tap_ready = dut.tap_ready;
    wire tb_tap_busy  = dut.tap_busy;

    /* ------------------------------ 期望样本 ------------------------------ */
    logic [15:0] exp_tap [0:1023];

    function automatic [15:0] sval(input int i);
        sval = (i * 37 + 11) & 32'h0000_FFFF;
    endfunction

    /* ------------------------------ 计分 ------------------------------ */
    int pass_cnt = 0;
    int fail_cnt = 0;
    int case_err = 0;
    int mism     = 0;

    task automatic chk(input string nm, input int got, input int exp);
        if (got == exp) $display("  ok   %-52s = %0d", nm, got);
        else begin
            $display("  FAIL %-52s = %0d (want %0d)", nm, got, exp);
            case_err++;
        end
    endtask

    task automatic chk32(input string nm, input logic [31:0] got,
                         input logic [31:0] exp);
        if (got === exp) $display("  ok   %-52s = 0x%08h", nm, got);
        else begin
            $display("  FAIL %-52s = 0x%08h (want 0x%08h)", nm, got, exp);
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

    /* ------------------------------ 端口驱动任务 ------------------------------ */
    task automatic mmio_wr(input [5:0] i, input [31:0] d);
        @(negedge clk);
        ps_we    = 1'b1;
        ps_idx   = i;
        ps_wdata = d;
        @(negedge clk);
        ps_we    = 1'b0;
    endtask

    task automatic mmio_rd(input [5:0] i, output [31:0] d);
        @(negedge clk);
        rd_idx = i;
        @(negedge clk);
        d = rd_data;
    endtask

    task automatic cpu_wr(input [5:0] i, input [31:0] d);
        @(negedge clk);
        cpu_we    = 1'b1;
        cpu_idx   = i;
        cpu_wdata = d;
        @(negedge clk);
        cpu_we    = 1'b0;
    endtask

    int wr_cnt = 0;
    task automatic tap_push(input [9:0] a, input [15:0] d);
        @(negedge clk);
        fifo_wr    = 1'b1;
        fifo_waddr = a;
        fifo_wdata = d;
        wr_cnt     = wr_cnt + 1;
        @(negedge clk);
        fifo_wr    = 1'b0;
    endtask

    /* adc_full 的**上升沿**（先确保低一拍，再抬起来）：冻结/丢弃都踩这个沿 */
    task automatic full_rise;
        @(negedge clk); adc_full = 1'b0;
        @(negedge clk); adc_full = 1'b1;
        @(negedge clk);
    endtask

    /* 先写 idx26 再读 idx27：中间隔了一次 mmio_rd 的 negedge→negedge，
     * 里面有一个 posedge 让 tap 的同步 BRAM 把数据打进读寄存器。 */
    task automatic read_tap(input [9:0] a, output [31:0] d);
        mmio_wr(6'd26, {22'b0, a});
        mmio_rd(6'd27, d);
    endtask

    /* 先写 idx28（结果区读地址）再读 idx29（读寄存器）。 */
    task automatic read_res(input [9:0] a, output [31:0] d);
        mmio_wr(6'd28, {22'b0, a});
        mmio_rd(6'd29, d);
    endtask

    /* =========================================================================
     * T1：填满一整帧 → adc_full 上升 → tap_ready
     * ====================================================================== */
    task automatic t1_fill;
        int i;
        logic [31:0] rv;
        case_err = 0;
        wr_cnt   = 0;
        sample_cnt = 32'h0000_ABCD;
        for (i = 0; i < 1024; i = i + 1) begin
            exp_tap[i] = sval(i);
            tap_push(i[9:0], exp_tap[i]);
        end
        full_rise();
        mmio_rd(6'd32, rv);
        chk("T1 idx32.bit0 tap_ready", rv[0], 1);
        chk("T1 idx32[31:16] tap_seq = sample_cnt[15:0]", rv[31:16], 16'hABCD);
        chk("T1 tap_ready internal", tb_tap_ready, 1);
        chk("T1 exactly 1024 FIFO writes", wr_cnt, 1024);
        case_done("T1 fill one frame -> tap_ready");
    endtask

    /* =========================================================================
     * T2：idx26/27 把 1024 个样本逐个读回来（1 拍寄存读的时序）
     * ====================================================================== */
    task automatic t2_readback;
        int i;
        int upper_bad;
        logic [31:0] rv;
        case_err = 0;
        mism      = 0;
        upper_bad = 0;
        for (i = 0; i < 1024; i = i + 1) begin
            read_tap(i[9:0], rv);
            if (rv[15:0] !== exp_tap[i]) mism++;
            if (rv[31:16] !== 16'd0)     upper_bad++;
        end
        chk("T2 all 1024 tap words read back", mism, 0);
        chk("T2 idx27 upper 16 bits are 0", upper_bad, 0);
        case_done("T2 read 1024 samples via idx26/idx27");
    endtask

    /* =========================================================================
     * T3：冻结后再写 1024 个新样本 → 冻结区不变
     * ====================================================================== */
    task automatic t3_frozen_immune;
        int i;
        logic [31:0] rv;
        case_err = 0;
        mism     = 0;
        @(negedge clk); adc_full = 1'b0;      // ARM 排空 FIFO
        @(negedge clk);
        for (i = 0; i < 1024; i = i + 1)
            tap_push(i[9:0], ~sval(i));       // 写另一半（wr_sel 已翻转）
        for (i = 0; i < 1024; i = i + 1) begin
            read_tap(i[9:0], rv);
            if (rv[15:0] !== exp_tap[i]) mism++;
        end
        chk("T3 frozen half unchanged after 1024 new writes", mism, 0);
        mmio_rd(6'd32, rv);
        chk("T3 tap_ready still 1", rv[0], 1);
        case_done("T3 frozen half is write-protected");
    endtask

    /* =========================================================================
     * T4：软核取帧（idx28）→ tap_busy；再来一帧 → tap_drop，冻结区不变
     * ====================================================================== */
    task automatic t4_take_and_drop;
        int i;
        logic [31:0] rv;
        case_err = 0;
        mism     = 0;
        cpu_wr(6'd28, 32'd0);                 // wptr=0，声明"我取走这一帧"
        chk("T4 tap_ready cleared by CPU idx28", tb_tap_ready, 0);
        chk("T4 tap_busy set by CPU idx28", tb_tap_busy, 1);
        full_rise();                          // 又一整帧到齐：软核忙 ⇒ 丢
        mmio_rd(6'd32, rv);
        chk("T4 idx32.bit3 tap_drop", rv[3], 1);
        chk("T4 tap_ready stayed 0", tb_tap_ready, 0);
        for (i = 0; i < 1024; i = i + 1) begin
            read_tap(i[9:0], rv);
            if (rv[15:0] !== exp_tap[i]) mism++;
        end
        chk("T4 frozen half unchanged after drop", mism, 0);
        case_done("T4 take frame -> busy -> drop");
    endtask

    /* =========================================================================
     * T5：软核 push → PS 读回；一个脉冲只 push 一个
     * ====================================================================== */
    task automatic t5_push_readback;
        int i;
        int bad;
        logic [31:0] rv, rv2;
        case_err = 0;
        bad = 0;
        /* T4 已把写指针清 0 */
        for (i = 0; i < 8; i = i + 1)
            cpu_wr(6'd29, 32'h1111_0000 + i);
        for (i = 0; i < 8; i = i + 1) begin
            read_res(i[9:0], rv);
            if (rv !== (32'h1111_0000 + i)) bad++;
        end
        chk("T5 8 pushed words read back", bad, 0);
        read_res(10'd8, rv);
        chk32("T5 word 8 untouched (exactly 8 pushes)", rv, 32'h0000_0000);
        read_res(10'd3, rv);
        read_res(10'd3, rv2);
        chk32("T5 idx29 read is non-destructive", rv2, rv);
        case_done("T5 CPU push -> PS readback, one pulse = one word");
    endtask

    /* =========================================================================
     * T6：idx31/idx30；PS 写 idx30 清 res_done
     * ====================================================================== */
    task automatic t6_publish;
        logic [31:0] rv;
        case_err = 0;
        cpu_wr(6'd31, 32'hDEAD_BEEF);
        mmio_rd(6'd31, rv);
        chk32("T6 idx31 CRC32 readback", rv, 32'hDEAD_BEEF);
        cpu_wr(6'd30, 32'h0000_0123);
        mmio_rd(6'd30, rv);
        chk32("T6 idx30 res_len readback", rv, 32'h0000_0123);
        mmio_rd(6'd32, rv);
        chk("T6 idx32.bit1 res_done", rv[1], 1);
        chk("T6 idx32[15:8] pub_cnt == 1", rv[15:8], 1);
        chk("T6 tap_drop cleared by publish", rv[3], 0);
        chk("T6 tap_busy cleared by publish", tb_tap_busy, 0);
        mmio_wr(6'd30, 32'd0);                // PS 应答
        mmio_rd(6'd32, rv);
        chk("T6 res_done cleared by PS idx30", rv[1], 0);
        case_done("T6 idx31/idx30 publish + PS ack");
    endtask

    /* =========================================================================
     * T7：push 超过 1024 字 → res_err
     * ====================================================================== */
    task automatic t7_overflow;
        int i;
        logic [31:0] rv;
        case_err = 0;
        cpu_wr(6'd28, 32'd0);                 // 写指针归零
        for (i = 0; i < 1024; i = i + 1)
            cpu_wr(6'd29, 32'h2000_0000 + i); // 正好 1024 个字：0..1023
        mmio_rd(6'd32, rv);
        chk("T7 res_err still 0 after exactly 1024 pushes", rv[2], 0);
        cpu_wr(6'd29, 32'hDEAD_0000);         // 第 1025 个：越界
        mmio_rd(6'd32, rv);
        chk("T7 idx32.bit2 res_err set by 1025th push", rv[2], 1);
        read_res(10'd0, rv);
        chk32("T7 word 0 intact after overflow", rv, 32'h2000_0000);
        case_done("T7 more than 1024 pushes -> res_err");
    endtask

    /* =========================================================================
     * T8：acq_reset 只清 tap_ready/tap_drop，不碰 res_done
     * ====================================================================== */
    task automatic t8_acq_reset;
        logic [31:0] rv;
        case_err = 0;
        /* ★ W7 并发抢读修复后：发布只在**真的开工过**（tap_busy=1）时受理，
         *   所以这里必须先冻结一帧再取走，不能凭空发布。 */
        full_rise();                          // 冻结一帧（tap_ready=1）
        cpu_wr(6'd28, 32'd0);                 // 合法开工：受理，busy=1
        cpu_wr(6'd30, 32'd0);                 // 发布：busy=0、res_done=1（pub_cnt=2）
        full_rise();                          // 再冻结一帧 → tap_ready=1
        mmio_rd(6'd32, rv);
        chk("T8 tap_ready before reset", rv[0], 1);
        full_rise();                          // tap_ready=1 时又来一帧 ⇒ 只置 drop
        mmio_rd(6'd32, rv);
        chk("T8 tap_ready still 1 before reset", rv[0], 1);
        chk("T8 tap_drop set before reset", rv[3], 1);
        @(negedge clk); acq_reset = 1'b1;
        @(negedge clk); acq_reset = 1'b0;
        mmio_rd(6'd32, rv);
        chk("T8 idx32.bit0 tap_ready cleared", rv[0], 0);
        chk("T8 idx32.bit3 tap_drop cleared", rv[3], 0);
        chk("T8 res_done untouched by acq_reset", rv[1], 1);
        case_done("T8 acq_reset clears tap_ready/tap_drop only");
    endtask

    /* =========================================================================
     * T9：外来 idx 读回 0
     * ====================================================================== */
    task automatic t9_foreign_idx;
        logic [31:0] rv;
        case_err = 0;
        mmio_rd(6'd0,  rv); chk32("T9 idx0  reads 0", rv, 32'd0);
        mmio_rd(6'd21, rv); chk32("T9 idx21 reads 0 (rv_bridge's)", rv, 32'd0);
        mmio_rd(6'd40, rv); chk32("T9 idx40 reads 0 (rec_mmio's)", rv, 32'd0);
        mmio_rd(6'd55, rv); chk32("T9 idx55 reads 0 (rv_bridge's)", rv, 32'd0);
        mmio_rd(6'd63, rv); chk32("T9 idx63 reads 0 (rv_bridge's)", rv, 32'd0);
        case_done("T9 foreign idx read 0");
    endtask

    /* =========================================================================
     * T10：reset 后所有状态 0（idx33 是常量版本号）
     * -------------------------------------------------------------------------
     * ★ 判据口径：reset 清的是**寄存器面**。tap/res 两块 BRAM 的**内容**按
     *   sync_mem_dp 的模板不被复位（复位只清读数据寄存器），所以"复位值全 0"
     *   要在 rst 有效期间读（那时 tap_rd_r/res_rd_r 被按在 0）—— 一旦释放复位，
     *   读寄存器就重新跟随存储阵列，读到的是上一轮留下的字，这是物理事实，
     *   不是 bug。真板上电时 BRAM 由位流初值清零，仿真里由 rv_zip 的 initial 清。
     * ====================================================================== */
    task automatic t10_reset;
        int i;
        int bad;
        logic [31:0] rv;
        case_err = 0;
        bad = 0;
        rst = 1'b1;
        repeat (4) @(posedge clk);
        for (i = 26; i <= 32; i = i + 1) begin
            mmio_rd(i[5:0], rv);              // rst 有效期间读：寄存器面全 0
            if (rv !== 32'd0) begin
                $display("  FAIL idx%0d during reset = 0x%08h", i, rv);
                bad++;
            end
        end
        chk("T10 idx26..32 all 0 during reset", bad, 0);
        mmio_rd(6'd33, rv);
        chk32("T10 idx33 = RVZ version", rv, 32'h525A_0001);
        chk("T10 tap_ready during reset", tb_tap_ready, 0);
        chk("T10 wr_sel != rd_sel during reset", (dut.wr_sel != dut.rd_sel) ? 1 : 0, 1);
        /* 复位同时把采样器 FIFO 清了 ⇒ full 落回 0（真板就是这个顺序；
         * 否则释放复位的第一拍会被当成一次"满帧上升沿"而误冻一帧）。 */
        @(negedge clk); adc_full = 1'b0;
        @(negedge clk); rst = 1'b0;
        repeat (2) @(posedge clk);
        mmio_rd(6'd32, rv);
        chk32("T10 idx32 after reset release", rv, 32'd0);
        chk("T10 tap_ready after reset release", tb_tap_ready, 0);
        case_done("T10 reset -> all zero");
    endtask

    /* =========================================================================
     * T11：两个读视图同时看不同 idx（W7 并发抢读修复的落点）
     * -------------------------------------------------------------------------
     * 真板上 PS 在等帧时会持续读 idx36/37，而 rec_mmio 的读口只有一个、优先级
     * 是"PS 优先"⇒ 软核读 idx32 的那一拍会被抢成 PS 的 idx37（FIFO level，
     * 奇数时 bit0=1 bit1=0，与"有一帧等我压"同形）。所以 rv_zip 给软核单独
     * 一份译码（cpu_rd_idx）。这条用例把两个视图摆成不同 idx，同时读。
     * ====================================================================== */
    task automatic t11_two_views;
        logic [31:0] pv, cv;
        case_err = 0;
        mmio_wr(6'd26, 32'd0);                // tap 地址 = 0（两个视图读同一样本）
        @(negedge clk);
        rd_idx     = 6'd27;                   // PS 在看样本
        cpu_rd_idx = 6'd33;                   // 软核同时在看版本号
        repeat (2) @(posedge clk);
        @(negedge clk);
        pv = rd_data;
        cv = cpu_rd_data;
        chk("T11 PS view idx27 returns a tap sample", (pv[31:16] == 16'd0) ? 1 : 0, 1);
        chk32("T11 softcore view idx33 = RVZ version (independent)",
              cv, 32'h525A_0001);
        /* 反过来：PS 看版本号、软核看同一个样本 —— 两条都必须各自正确 */
        rd_idx     = 6'd33;
        cpu_rd_idx = 6'd27;
        repeat (2) @(posedge clk);
        @(negedge clk);
        chk32("T11 PS view idx33 = RVZ version", rd_data, 32'h525A_0001);
        chk("T11 softcore view idx27 == the sample PS saw on idx27",
            (cpu_rd_data[15:0] == pv[15:0]) ? 1 : 0, 1);
        case_done("T11 two independent read views");
    endtask

    /* =========================================================================
     * T12：没有冻结帧时，"取走"与"发布"都不受理（误启动的防线）
     * -------------------------------------------------------------------------
     * 软核若因抢读误判而开工，硬件必须**不**消费冻结帧、**不**发布结果：
     *   ① idx28 只在 tap_ready=1 时清 ready/置 busy（写指针照旧归零）；
     *   ② idx30 只在 tap_busy=1 时受理。
     * 这样误启动只浪费一次压缩，冻结帧原封不动留给下一圈，ARM 那一帧报
     * rvz=none（"没压成"），而不是把上一帧当成这一帧发出去（badcmp）。
     * ====================================================================== */
    task automatic t12_gate;
        logic [31:0] rv;
        int i;
        case_err = 0;
        /* 上一段 T10 刚复位过，这里先造一个"没有冻结帧"的干净状态 */
        @(negedge clk); adc_full = 1'b0;
        @(negedge clk);
        chk("T12 precondition: tap_ready 0", tb_tap_ready, 0);
        chk("T12 precondition: tap_busy 0", tb_tap_busy, 0);
        cpu_wr(6'd28, 32'd0);                 // 误启动
        chk("T12 spurious idx28 does NOT set tap_busy", tb_tap_busy, 0);
        chk("T12 spurious idx28 does NOT touch tap_ready", tb_tap_ready, 0);
        cpu_wr(6'd29, 32'hCAFE_0000);         // 误压一个字（push 不设防，允许）
        cpu_wr(6'd31, 32'h5A5A_5A5A);
        cpu_wr(6'd30, 32'h0000_0007);         // 误发布：必须被挡
        mmio_rd(6'd32, rv);
        chk("T12 spurious publish does NOT set res_done", rv[1], 0);
        chk("T12 pub_cnt unchanged by spurious publish", rv[15:8], 0);
        mmio_rd(6'd30, rv);
        chk32("T12 res_len unchanged by spurious publish", rv, 32'd0);
        /* 真帧到齐 ⇒ 受理，且结果区从 0 开始写（写指针每次开工都归零） */
        for (i = 0; i < 1024; i = i + 1) tap_push(i[9:0], sval(i));
        full_rise();
        mmio_rd(6'd32, rv);
        chk("T12 real frame freezes (tap_ready=1)", rv[0], 1);
        chk("T12 real frame not dropped", rv[3], 0);
        cpu_wr(6'd28, 32'd0);
        chk("T12 real idx28 accepted (busy=1)", tb_tap_busy, 1);
        cpu_wr(6'd29, 32'h1234_5678);
        read_res(10'd0, rv);
        chk32("T12 result word 0 = the real push (wptr was reset)", rv, 32'h1234_5678);
        case_done("T12 spurious start/publish rejected, real frame kept");
    endtask

    /* =========================================================================
     * 主流程
     * ====================================================================== */
    initial begin
        $display("== tb_rv_zip: W7 tap + result area + idx26..33 ==");
        rst = 1'b1;
        repeat (8) @(posedge clk);
        @(negedge clk);
        rst = 1'b0;
        repeat (4) @(posedge clk);

        t1_fill();
        t2_readback();
        t3_frozen_immune();
        t4_take_and_drop();
        t5_push_readback();
        t6_publish();
        t7_overflow();
        t8_acq_reset();
        t9_foreign_idx();
        t10_reset();
        t11_two_views();
        t12_gate();

        if (fail_cnt == 0) $display("PASS %0d", pass_cnt);
        else               $display("FAIL %0d", fail_cnt);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) $fatal(1, "tb_rv_zip FAILED");
        $finish;
    end

    initial begin
        #40_000_000;
        $display("[FAIL] timeout at %0t", $time);
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $fatal(1, "timeout");
    end

endmodule
