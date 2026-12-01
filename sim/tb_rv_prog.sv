// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

/* =============================================================================
 * sim/tb_rv_prog.sv — Tier 2 软核桥的端到端仿真（真 CPU 跑真 prog.hex）
 * -----------------------------------------------------------------------------
 * 这套 TB 证明的不是"寄存器写进去读回来"（那只是壳），而是：
 *   1. **CPU 真的在跑** IROM 里的程序，并通过 MMIO 发布
 *      idx57=0x53434F50 / idx55=0x46540000 / idx59=0，PLSEQ(idx56) 随转换计数增长
 *      ⇒ 判据 #19 / #20 的输入真的存在；
 *   2. **IROM 写窗口的安全门**：CPU 在跑时写 idx62.bit0 被拒（idx63.bit3=err，
 *      IROM 内容不变）；HOLD=1（CPU 停机）时写生效、idx60 回读自洽；
 *   3. **FEATX 的十项比对是真的**：PS 把一帧写进 IROM、把 ARM 自己算的 10 项特征
 *      写进特征块、置 REQ；CPU 从复位重新跑，读同一帧、自己算 10 项、逐项比对，
 *      把 {items, mismatch, seq} 写进 idx21。TB 先用**一致的**特征块拿到 mismatch=0，
 *      再故意改一项拿到 mismatch=1（证明它不是写死的 0）；
 *   4. **RVLOAD 的效果**：把载入镜像与固化镜像唯一不同的一条指令（idx6 的 addi
 *      立即数 0->1）写进 IROM，再写头字 {0xA55A,145}，CPU 重启后 idx55 变成
 *      0x46540001、idx59 变成 145 ⇒ 判据 #22 的因果链。
 *
 * 为什么不用 board_top_ps_rec + AXI：那需要把两路 AXI-Lite 全驱动起来（tb_axil_slave_ps
 * 那一套），而这里要测的是"CPU + IROM 窗口 + 发布口"，PS 侧的 AXI 已经在 tb 里用
 * 任务 ps_write/ps_read 直接打 rv_bridge 的 ps_* 端口，等价且快得多。rec_mmio 的
 * idx40 读视图在 TB 里用一个转换计数器代替（程序只用它做发布节流）。
 *
 * 跑法（仓库根目录）：
 *   iverilog -g2012 -o sim/build/tb_rv_prog.vvp sim/tb_rv_prog.sv \
 *       rtl plus board/board_top.sv board/rv_bridge.sv board/rec_mmio.sv \
 *       board/axil_slave.sv board/soc_bus.sv board/sync_mem.sv board/sync_mem_dp.sv \
 *       board/dram_shared.sv board/reset_sync.sv board/ps_ctrl.sv \
 *       board/uart_tx.sv board/uart_rx.sv board/trigger_unit.sv board/awg_dds.sv \
 *       board/dac0832.sv board/xadc_sampler.sv
 *   vvp sim/build/tb_rv_prog.vvp
 * ============================================================================= */

module tb_rv_prog;

    localparam int IROM_WORDS = 16384;
    localparam int FRAME_WORD = 8192;
    localparam int FEAT_ARM   = 9232;
    localparam int HDR_WORD   = 16368;
    localparam int CFG_WORD   = 16369;
    localparam int REQ_WORD   = 16370;
    localparam int RV_FEAT    = 9248;

    logic clk = 1'b0;
    logic rstn = 1'b0;
    always #10 clk = ~clk;           // 50 MHz

    integer pass_cnt = 0;
    integer fail_cnt = 0;

    /* ---------------- board_top：EXT_MMIO=1，IROM 里跑 prog.hex ---------------- */
    logic        ext_we;
    logic [6:0]  ext_idx;
    logic [31:0] ext_wdata, ext_rdata;

    logic        cpu_hold;
    logic        irom_we, irom_rd;
    logic [31:0] irom_addr, irom_wdata, irom_rdata;
    logic [31:0] rv_rd_data;

    // CPU 读模型：idx40 = 转换计数器（每拍 +1），其余由 rv_bridge 给
    logic [31:0] conv_cnt;
    always_ff @(posedge clk) begin
        if (!rstn) conv_cnt <= 32'd0;
        else       conv_cnt <= conv_cnt + 32'd1;
    end

    logic        ps_we, ps_rd;
    logic [6:0]  ps_idx;
    logic [31:0] ps_wdata;
    wire  [6:0]  rd_idx = ps_rd ? ps_idx : ext_idx;

    always_comb begin
        ext_rdata = rv_rd_data;      // idx55/56/57/59/21/60..63 来自软核桥
        if (rd_idx == 6'd40) ext_rdata = conv_cnt;
    end

    board_top #(
        .IROM_WORDS   (IROM_WORDS),
        .DRAM_WORDS   (32768),
        .IROM_INIT    ("prog.hex"),
        .IROM_BOOT    (0),
        .AXIL_EN      (0),
        .EXT_MMIO     (1),
        .PS_HOLD_INIT (1'b0)
    ) u_board (
        .sys_clk   (clk),
        .btn_rst_n (rstn),
        .uart_rx   (1'b1),
        .uart_tx   (),
        .led       (),
        .irq_ps    (),
        .axil_aclk    (clk),
        .axil_aresetn (rstn),
        .s_axil_awaddr (32'b0), .s_axil_awprot (3'b0),
        .s_axil_awvalid(1'b0),  .s_axil_awready(),
        .s_axil_wdata  (32'b0), .s_axil_wstrb (4'b0),
        .s_axil_wvalid (1'b0),  .s_axil_wready(),
        .s_axil_bresp  (),      .s_axil_bvalid(),
        .s_axil_bready (1'b0),
        .s_axil_araddr (32'b0), .s_axil_arprot (3'b0),
        .s_axil_arvalid(1'b0),  .s_axil_arready(),
        .s_axil_rdata  (),      .s_axil_rresp (),
        .s_axil_rvalid (),      .s_axil_rready (1'b0),
        .ext_we    (ext_we),
        .ext_idx   (ext_idx),
        .ext_wdata (ext_wdata),
        .ext_rdata (ext_rdata),
        .cpu_hold        (cpu_hold),
        .irom_win_we     (irom_we),
        .irom_win_addr   (irom_addr),
        .irom_win_wdata  (irom_wdata),
        .irom_win_rd     (irom_rd),
        .irom_win_rdata  (irom_rdata)
    );

    /* ---------------- 软核桥（PS 侧端口直连任务） ---------------- */
    rv_bridge u_rv (
        .clk        (clk),
        .rst        (~rstn),
        .rd_idx     (rd_idx),
        .rd_data    (rv_rd_data),
        .ps_we      (ps_we),
        .ps_idx     (ps_idx),
        .ps_wdata   (ps_wdata),
        .cpu_we     (ext_we),
        .cpu_idx    (ext_idx),
        .cpu_wdata  (ext_wdata),
        .irom_we    (irom_we),
        .irom_addr  (irom_addr),
        .irom_wdata (irom_wdata),
        .irom_rd    (irom_rd),
        .irom_rdata (irom_rdata),
        .cpu_hold   (cpu_hold)
    );

    /* ---------------- PS 侧寄存器访问任务 ---------------- */
    task ps_write(input [5:0] idx, input [31:0] dat);
        begin
            @(posedge clk);
            ps_idx   = idx;
            ps_wdata = dat;
            ps_we    = 1'b1;
            @(posedge clk);
            #1 ps_we = 1'b0;
        end
    endtask

    task automatic ps_read(input [5:0] idx, output [31:0] dat);
        begin
            ps_idx = idx;
            ps_rd  = 1'b1;
            #2;
            dat   = ext_rdata;
            ps_rd  = 1'b0;
        end
    endtask

    /* ---------------- 十项特征：与 sim/gen_rv_prog.py 逐字同一算法 ----------------
     * 顺序：min max sum zc zcf zcl above alm almn trig
     *   THR=2048, 窗口 [1536,2560]（margin=512），zc 相对 2048，trig=(zcf!=0)。 */
    task automatic feat_compute(input int base_word, input int n);
        integer i;
        logic [31:0] v, prev, mn, mx, sum, zcf, zcl, above, almn;
        begin
            v    = u_board.irom_inst.mem[base_word] & 32'hFFF;
            mn   = v;
            mx   = v;
            prev = v;
            sum  = 0;
            zcf  = 0;
            zcl  = 0;
            above = 0;
            almn  = 0;
            for (i = 0; i < n; i = i + 1) begin
                v = u_board.irom_inst.mem[base_word + i] & 32'hFFF;
                if (v < mn) mn = v;
                if (v > mx) mx = v;
                sum = sum + v;
                if (v > 32'd2048) above = above + 1;
                if ((v < 32'd1536) || (v > 32'd2560)) almn = almn + 1;
                if (i > 0) begin
                    if ((prev < 32'd2048) && (v >= 32'd2048)) zcf = zcf + 1;
                    if ((prev >= 32'd2048) && (v < 32'd2048)) zcl = zcl + 1;
                end
                prev = v;
            end
            af[0] = mn;
            af[1] = mx;
            af[2] = sum;
            af[3] = zcf + zcl;
            af[4] = zcf;
            af[5] = zcl;
            af[6] = above;
            af[7] = (almn != 0) ? 32'd1 : 32'd0;
            af[8] = almn;
            af[9] = (zcf != 0) ? 32'd1 : 32'd0;
        end
    endtask

    /* 通过 IROM 窗口写一个字（调用者必须已 HOLD） */
    task automatic win_word(input [13:0] wa, input [31:0] wd);
        begin
            ps_write(6'd60, wd);
            ps_write(6'd61, {18'b0, wa});
            ps_write(6'd62, 32'h5);          // wr|HOLD（bit2 必须带着，否则就是放行）
        end
    endtask

    task automatic check(input string what, input bit cond);
        begin
            if (cond) begin
                pass_cnt = pass_cnt + 1;
                $display("  ok   %s", what);
            end else begin
                fail_cnt = fail_cnt + 1;
                $display("  FAIL %s", what);
            end
        end
    endtask

    /* ---------------- 主流程 ---------------- */
    integer i, guard;
    logic [31:0] v, feat [0:9], af [0:9];
    integer we_cnt;
    always_ff @(posedge clk) begin
        if (!rstn) we_cnt <= 0;
        else if (ext_we) we_cnt <= we_cnt + 1;
    end

    initial begin
        /* IROM 的 4096 字以后在 sync_mem_dp 的 initial 里没清（真 BRAM 是 0）。
         * 仿真里必须自己清，否则程序读头字/REQ 读到 X —— 这正是"仿真与上电不一致"
         * 的经典坑，写在这里当注释。 */
        for (i = 4096; i < IROM_WORDS; i = i + 1) begin
            u_board.irom_inst.mem[i] = 32'h0;
        end

        rstn = 1'b0;
        repeat (20) @(posedge clk);
        rstn = 1'b1;
        $display("== tb_rv_prog: CPU boots from prog.hex ==");

        /* --- 1) 软核发布：magic / featver(boot) / words=0 --------------- */
        guard = 0;
        ps_read(6'd57, v);
        while ((v != 32'h5343_4F50) && (guard < 40000)) begin
            guard = guard + 1;
            ps_read(6'd57, v);
        end
        check("CPU 发布 idx57 magic = 0x53434F50（#19）", v == 32'h5343_4F50);
        repeat (40) @(posedge clk);          // 程序先写 57、再写 55/59，隔几条指令
        ps_read(6'd55, v);
        check("固化镜像的 featver = 0x46540000（不是载入值）", v == 32'h4654_0000);
        $display("       featver=0x%08x", v);
        ps_read(6'd59, v);
        check("未载入时 idx59 RV_WORDS = 0", v == 32'd0);

        /* --- 2) PLSEQ 随转换计数增长（#20） ---------------------------- */
        ps_read(6'd56, v);
        we_cnt = 0;
        repeat (6000) @(posedge clk);       // ~5 个 1024 拍窗口
        ps_read(6'd56, feat[0]);            // 借用 feat[0] 当临时
        $display("       conv=%0d ext_we pulses=%0d plseq=%0d->%0d",
                 conv_cnt, we_cnt, v, feat[0]);
        check("PLSEQ 在 CPU 运行时增长（#20）", feat[0] > v);

        /* --- 3) 安全门：CPU 在跑时写 IROM 被拒 ------------------------- */
        ps_write(6'd60, 32'hDEAD_BEEF);
        ps_write(6'd61, 32'h0000_0100);
        ps_write(6'd62, 32'h1);             // 没有 HOLD：必须被拒
        ps_read(6'd63, v);
        check("CPU 运行时写 IROM 被拒：idx63.bit3=err", ((v >> 3) & 1) == 1'b1);
        check("被拒的写没有改 IROM（word 0x100 仍是 0）",
              u_board.irom_inst.mem[16'h100] != 32'hDEAD_BEEF);

        /* --- 4) HOLD=1：写生效 + 回读自洽 ------------------------------ */
        ps_write(6'd62, 32'h4);             // HOLD
        ps_read(6'd63, v);
        check("HOLD 后 idx63.bit2=1（CPU 停机）", ((v >> 2) & 1) == 1'b1);
        win_word(16'h0100, 32'h1234_5678);
        check("停机时写生效（IROM word 0x100 = 0x12345678）",
              u_board.irom_inst.mem[16'h100] == 32'h1234_5678);
        ps_write(6'd61, 32'h0000_0100);
        repeat (3) @(posedge clk);
        ps_read(6'd60, v);
        check("停机时 idx60 回读到同一个字", v == 32'h1234_5678);
        ps_read(6'd63, v);
        check("写完成后 idx63.bit1 done=1", ((v >> 1) & 1) == 1'b1);

        /* --- 5) FEATX：写一帧 + ARM 特征块 + REQ，CPU 算完回 ACK ------- */
        // 三角波 0..4088（跨过 2048 两次），保证十项都非平凡
        for (i = 0; i < 1024; i = i + 1) begin
            v = (i < 512) ? (i * 8) : ((1023 - i) * 8);
            win_word(FRAME_WORD + i, v);
        end
        feat_compute(FRAME_WORD, 1024);
        for (i = 0; i < 10; i = i + 1) begin
            feat[i] = af[i];
            win_word(FEAT_ARM + i, af[i]);
        end
        win_word(CFG_WORD, 32'd1024);
        win_word(REQ_WORD, 32'hF00D_0001);
        ps_write(6'd62, 32'h0);             // 放行 → CPU 从 0 重启并处理 REQ

        guard = 0;
        repeat (60000) @(posedge clk);     // 1024 点特征循环约 40k 拍，留 3 倍余量
        ps_read(6'd21, v);
        while (((v & 16'hFFFF) != 16'h1) && (guard < 20000)) begin
            guard = guard + 1;
            repeat (100) @(posedge clk);
            ps_read(6'd21, v);
        end
        check("FEATX 收到 ACK seq=1", (v & 16'hFFFF) == 16'h1);
        check("FEATX items=10", ((v >> 24) & 8'hFF) == 8'd10);
        check("FEATX mismatch=0（#1）", ((v >> 16) & 8'hFF) == 8'h0);
        $display("       idx21 = 0x%08x (items/mismatch/seq)", v);
        check("软核特征块与 ARM 逐项相等（IROM 审计块）",
              (u_board.irom_inst.mem[RV_FEAT + 0] == feat[0]) &&
              (u_board.irom_inst.mem[RV_FEAT + 1] == feat[1]) &&
              (u_board.irom_inst.mem[RV_FEAT + 2] == feat[2]) &&
              (u_board.irom_inst.mem[RV_FEAT + 3] == feat[3]) &&
              (u_board.irom_inst.mem[RV_FEAT + 4] == feat[4]) &&
              (u_board.irom_inst.mem[RV_FEAT + 5] == feat[5]) &&
              (u_board.irom_inst.mem[RV_FEAT + 6] == feat[6]) &&
              (u_board.irom_inst.mem[RV_FEAT + 7] == feat[7]) &&
              (u_board.irom_inst.mem[RV_FEAT + 8] == feat[8]) &&
              (u_board.irom_inst.mem[RV_FEAT + 9] == feat[9]));

        /* --- 6) 故意改一项 ARM 特征 ⇒ mismatch=1（证明比对不是写死 0） --- */
        ps_write(6'd62, 32'h4);             // HOLD
        win_word(FEAT_ARM, feat[0] + 32'd1);
        win_word(REQ_WORD, 32'hF00D_0002);
        ps_write(6'd62, 32'h0);
        guard = 0;
        repeat (60000) @(posedge clk);
        ps_read(6'd21, v);
        while (((v & 16'hFFFF) != 16'h2) && (guard < 20000)) begin
            guard = guard + 1;
            repeat (100) @(posedge clk);
            ps_read(6'd21, v);
        end
        check("改一项后 FEATX mismatch=1", ((v >> 16) & 8'hFF) == 8'h1);
        check("改一项后 items 仍是 10", ((v >> 24) & 8'hFF) == 8'd10);

        /* --- 7) RVLOAD 效果：换掉 FEATVER 那条指令 + 写头字 ------------- */
        ps_write(6'd62, 32'h4);             // HOLD
        win_word(14'd6, 32'h0012_8293);     // addi t0,t0,1（载入镜像与固化镜像的唯一差异）
        win_word(HDR_WORD, {16'hA55A, 16'd145});
        ps_write(6'd62, 32'h0);             // 放行
        guard = 0;
        ps_read(6'd55, v);
        while ((v != 32'h4654_0001) && (guard < 200000)) begin
            guard = guard + 1;
            ps_read(6'd55, v);
        end
        check("载入镜像跑起来后 idx55 = 0x46540001（#22）", v == 32'h4654_0001);
        repeat (40) @(posedge clk);          // featver 先于 words 写，等两条指令
        ps_read(6'd59, v);
        check("载入镜像自报 idx59 = 145（头字）", v == 32'd145);
        ps_read(6'd57, v);
        check("magic 仍然在（idx57）", v == 32'h5343_4F50);

        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) $fatal(1, "tb_rv_prog FAIL");
        $finish;
    end

    /* 兜底：整场仿真别超过 200 万拍（否则 iverilog 会一直跑到手动杀） */
    initial begin
        #8_000_000;
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $fatal(1, "tb_rv_prog TIMEOUT");
    end

endmodule
