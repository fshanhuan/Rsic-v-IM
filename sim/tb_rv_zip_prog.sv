// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

/* =============================================================================
 * sim/tb_rv_zip_prog.sv — W7 软核压缩程序的端到端仿真（真 CPU 跑真 prog_zip.hex）
 * -----------------------------------------------------------------------------
 * 测的是什么（对应 docs/规格_W7软核压缩.md）：
 *   1. **真 CPU 真程序**：IROM 里跑 `sim/prog_zip.hex`（1280 字 = 代码 + 0 填充 +
 *      256 字 CRC 表），程序自己发布 idx55/57/59、等帧、压 1024 个样本、把结果
 *      逐字压进 idx29、写 idx31 CRC 与 idx30 len。
 *   2. **逐字比对**：结果区前 `len` 个字与 `sim/zip_ref.hex`（Python 参考编码器对
 *      §9 的 `tri100` 向量算出来的字）**逐字相等** —— 这是"软核实现 == 规格"的
 *      唯一证据，比任何自报值都强。
 *   3. **握手**：程序只在 idx32[0]=1 且 idx32[1]=0 时才 `sw 0 idx28`；发布后
 *      idx32[1]=1。TB 按 §3.2 扮演 ARM：应答（清 res_done）+ 重新武装 tap，再让
 *      它压第二帧，**第二帧结果必须与第一帧逐字相同**（证明没有跨帧残留状态）。
 *   4. **一帧多少拍**：模型数 idx28 写 → idx30 写之间的时钟数，直接给出 §6.3
 *      预算的实测值。
 *
 * 为什么用行为模型顶替 rv_zip：本 TB 要验的是**软核程序**（board/rv_zip.sv 是 RTL
 * 侧的另一半活，由它的 own TB 去验寄存器面）。模型严格照 §2 的寄存器面实现：
 *     idx26 写 → tap_addr      idx27 读 → tap[tap_addr]（组合、无副作用）
 *     idx28 写 → wptr=0, tap_ready=0, tap_busy=1（"我取走这一帧"）
 *     idx29 写 → res_mem[wptr]=wd, wptr++（1023 越界置 res_err）
 *     idx30 写 → len、res_done=1、pub_cnt++、tap_busy=0
 *     idx31 写 → crc          idx32 读 → 状态字（§2 位定义）
 *     idx33 读 → 0x525A0001
 *   ★ push 只在**一个 `always_ff`** 里按 ext_we 有效的时钟沿计数（一次 store 一个
 *     字）。另外两个计数器把"一次 store 只有一个脉冲"这件事量化掉：
 *       we_max_run —— ext_we 连续为高的最长拍数（实测 2：两句相邻 store 各占一拍）
 *       we_dup     —— 相邻两拍 idx 与数据都相同（= 一次 store 被算成了两次），必须 0
 *     两者合起来等价于"按上升沿计数"：同一次 store 从不重复，两个 store 也从不会
 *     被合成一次（合成会让 len/crc 直接对不上参考文件）。
 *
 * 跑法（仓库根目录）：
 *   iverilog -g2012 -I rtl -o %TEMP%\w7_prog\tb.vvp -s tb_rv_zip_prog \
 *       sim/tb_rv_zip_prog.sv board/board_top.sv board/rv_bridge.sv \
 *       board/rec_mmio.sv board/axil_slave.sv board/soc_bus.sv board/sync_mem.sv \
 *       board/sync_mem_dp.sv board/dram_shared.sv board/reset_sync.sv \
 *       board/ps_ctrl.sv board/uart_tx.sv board/uart_rx.sv board/trigger_unit.sv \
 *       board/awg_dds.sv board/dac0832.sv board/xadc_sampler.sv board/boot_loader.sv \
 *       rtl (all of it)
 *   vvp %TEMP%\w7_prog\tb.vvp        # 工作目录 = 仓库根（$readmemh 用相对路径）
 * ============================================================================= */

module tb_rv_zip_prog;

    localparam int IROM_WORDS = 16384;
    localparam int HDR_WORD   = 16368;      // {16'hA55A, words}, written by RVLOAD
    localparam int N_REF      = 512;        // zip_ref.hex is <= 512 words
    localparam int TMO_NS     = 20_000_000; // 20 ms wall clock for the whole run

    logic clk = 1'b0;
    logic rstn = 1'b0;
    always #10 clk = ~clk;                  // 50 MHz, 20 ns

    integer pass_cnt = 0;
    integer fail_cnt = 0;

    /* ---------------- board_top：EXT_MMIO=1，IROM 里跑 prog_zip.hex ---------- */
    logic        ext_we;
    logic [6:0]  ext_idx;
    logic [31:0] ext_wdata, ext_rdata;

    logic        cpu_hold;
    logic        irom_we, irom_rd;
    logic [31:0] irom_addr, irom_wdata, irom_rdata;
    logic [31:0] rv_rd_data;

    logic        ps_we, ps_rd;
    logic [6:0]  ps_idx;
    logic [31:0] ps_wdata;
    wire  [6:0]  rd_idx = ps_rd ? ps_idx : ext_idx;

    board_top #(
        .IROM_WORDS   (IROM_WORDS),
        .DRAM_WORDS   (32768),
        .IROM_INIT    ("sim/prog_zip.hex"),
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

    /* ---------------- 软核桥（idx55..63 的发布口 + IROM 窗口） ---------------- */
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

    /* =====================================================================
     * rv_zip 的行为模型（§2 的寄存器面 + §5 的 tap 双缓冲简化成一帧）
     * ===================================================================== */
    localparam logic [31:0] ZIP_VER = 32'h525A0001;

    logic [15:0] tap [0:1023];              // tap = tri100 向量, 16 位: v << 4
    logic [31:0] res_mem [0:1023];          // 结果区

    logic [9:0]  tap_addr, wptr, res_rd;
    logic [15:0] res_len;
    logic [31:0] res_crc;
    logic        tap_ready, tap_busy, res_done, res_err, tap_drop;
    logic [7:0]  pub_cnt;
    logic [15:0] tap_seq;

    logic        ps_ack;                    // TB 扮演 ARM：应答 idx30 + 重新武装
    logic [31:0] zip_st;
    logic [31:0] zip_rdata;

    /* 诊断 / 计时 */
    logic [31:0] push_cnt;                  // ext_we 有效的拍数（= push 次数）
    logic [31:0] we_run, we_max_run;        // 连续为高的长度（必须停在 1）
    logic [31:0] we_dup;                    // 相邻两拍同 idx 同数据 = 一次 store 被当成两次
    logic        ext_we_q;
    logic [6:0]  ext_idx_q;
    logic [31:0] ext_wdata_q;
    logic [31:0] frame_cyc, frame_words;    // idx28 -> idx30 的拍数
    logic [31:0] cnt26, cnt29, cnt28, cnt30;  // 每类写的次数（诊断）

    always_comb begin
        zip_st = {tap_seq, pub_cnt, 4'h0,
                  tap_drop, res_err, res_done, tap_ready};
    end

    always_ff @(posedge clk) begin
        if (!rstn) begin
            tap_addr  <= 10'd0;
            wptr      <= 10'd0;
            res_rd    <= 10'd0;
            res_len   <= 16'd0;
            res_crc   <= 32'd0;
            tap_ready <= 1'b1;              // 上电就有一整帧等着（TB 直接给）
            tap_busy  <= 1'b0;
            res_done  <= 1'b0;
            res_err   <= 1'b0;
            tap_drop  <= 1'b0;
            pub_cnt   <= 8'd0;
            tap_seq   <= 16'h1234;          // 冻结那一帧时的 sample_cnt（诊断）
            push_cnt  <= 32'd0;
            we_run    <= 32'd0;
            we_max_run<= 32'd0;
            we_dup    <= 32'd0;
            cnt26     <= 32'd0;
            cnt29     <= 32'd0;
            cnt28     <= 32'd0;
            cnt30     <= 32'd0;
            frame_cyc <= 32'd0;
            frame_words <= 32'd0;
        end else begin
            /* ---- 一次 store = 一个字：只在时钟沿上看 ext_we ---- */
            if (ext_we) begin
                push_cnt <= push_cnt + 32'd1;
                we_run   <= we_run + 32'd1;
                if (we_run + 32'd1 > we_max_run)
                    we_max_run <= we_run + 32'd1;
                /* 相邻两拍 idx 与数据都一样 ⇒ 一次 store 被算了两次（真双脉冲） */
                if (ext_we_q && (ext_idx_q == ext_idx) && (ext_wdata_q == ext_wdata))
                    we_dup <= we_dup + 32'd1;
            end else begin
                we_run <= 32'd0;
            end
            ext_we_q    <= ext_we;
            ext_idx_q   <= ext_idx;
            ext_wdata_q <= ext_wdata;

            frame_cyc <= frame_cyc + 32'd1;

            /* ---- ARM 侧应答：清 res_done，并重新武装一帧 ---- */
            if (ps_ack) begin
                res_done  <= 1'b0;
                tap_ready <= 1'b1;
                tap_drop  <= 1'b0;
            end

            if (ext_we) begin
                case (ext_idx)
                    6'd26: begin
                        tap_addr <= ext_wdata[9:0];
                        cnt26 <= cnt26 + 32'd1;
                    end
                    6'd28: begin
                        /* 软核声明"我取走这一帧" */
                        wptr      <= 10'd0;
                        tap_ready <= 1'b0;
                        tap_busy  <= 1'b1;
                        res_err   <= 1'b0;
                        frame_cyc <= 32'd0;
                        cnt28     <= cnt28 + 32'd1;
                    end
                    6'd29: begin
                        res_mem[wptr] <= ext_wdata;
                        if (wptr == 10'd1023) res_err <= 1'b1;
                        wptr  <= wptr + 10'd1;
                        cnt29 <= cnt29 + 32'd1;
                    end
                    6'd30: begin
                        res_len     <= ext_wdata[15:0];
                        res_done    <= 1'b1;
                        tap_busy    <= 1'b0;
                        pub_cnt     <= pub_cnt + 8'd1;
                        res_err     <= 1'b0;
                        frame_words <= frame_cyc;
                        cnt30       <= cnt30 + 32'd1;
                    end
                    6'd31: res_crc <= ext_wdata;
                    default: ;
                endcase
            end

            /* idx28 写也锁存读地址（PS 读结果区用；软核自己不回读） */
            if (ext_we && (ext_idx == 6'd28)) res_rd <= ext_wdata[9:0];
        end
    end

    /* 模型的读口：纯函数，只看 idx（组合、无副作用，与 §2 的 idx27 契约一致） */
    function automatic [31:0] zip_rdata_of(input [5:0] idx);
        begin
            zip_rdata_of = 32'h0;
            case (idx)
                6'd26: zip_rdata_of = {22'b0, tap_addr};
                6'd27: zip_rdata_of = {16'b0, tap[tap_addr]};
                6'd28: zip_rdata_of = {22'b0, wptr};
                6'd29: zip_rdata_of = res_mem[res_rd];
                6'd30: zip_rdata_of = {16'b0, res_len};
                6'd31: zip_rdata_of = res_crc;
                6'd32: zip_rdata_of = zip_st;
                6'd33: zip_rdata_of = ZIP_VER;
                default: zip_rdata_of = 32'h0;
            endcase
        end
    endfunction

    always_comb zip_rdata = zip_rdata_of(ext_idx);

    /* ★ CPU 的 MMIO 读**只按总线地址（ext_idx）**回数据。
     *   这一点很重要：如果像 tb_rv_prog 那样把 PS 读也做成
     *   `rd_idx = ps_rd ? ps_idx : ext_idx` 的优先级 mux，那么 TB 在轮询 idx57 时
     *   ps_rd 会一直为 1 —— 软核这一侧的 MMIO 读就被 PS 抢走了（实测：诊断程序读
     *   idx27 全是 0，压缩流退化成 140 B）。PS 读用下面 ps_read 自己的 mux，与 CPU
     *   的读口彻底分开。 */
    always_comb begin
        if ((ext_idx >= 6'd26) && (ext_idx <= 6'd33)) ext_rdata = zip_rdata;
        else                                          ext_rdata = rv_rd_data;
    end

    /* ---------------- tap = §9 的 tri100 向量（整数公式，与 Python 同源） ---- */
    integer k, t_mod, v_tri;
    initial begin
        for (k = 0; k < 1024; k = k + 1) begin
            t_mod = k % 100;
            v_tri = 200 + (3600 * ((t_mod < 50) ? t_mod : (100 - t_mod))) / 50;
            tap[k] = v_tri[15:0] << 4;      // 16 位字，低 4 位为 0（v = w >> 4）
        end
    end

    /* ---------------- 期望结果字：sim/zip_ref.hex ---------------- */
    logic [31:0] ref_words [0:N_REF-1];
    integer ref_n;
    integer n;
    initial begin
        for (n = 0; n < N_REF; n = n + 1) ref_words[n] = 32'hxxxx_xxxx;
        $readmemh("sim/zip_ref.hex", ref_words);
        ref_n = 0;
        while ((ref_n < N_REF) && (ref_words[ref_n] !== 32'hxxxx_xxxx))
            ref_n = ref_n + 1;
    end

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
            /* PS 读 idx26..33 用模型自己的 mux（不走 CPU 的读口），
             * 其余（55..63）走 rv_bridge（它按 ps_idx 回数据）。 */
            if ((idx >= 6'd26) && (idx <= 6'd33)) dat = zip_rdata_of(idx);
            else                                  dat = rv_rd_data;
            ps_rd  = 1'b0;
        end
    endtask

    /* ARM 侧应答（§3.2）：清 res_done + 重新武装一帧。
     * ★ 在 negedge 上驱动，避开"initial 块与 always_ff 在同一 posedge 抢 ps_ack"
     *   的竞争（踩过：脉冲只维持半个周期时 always_ff 可能采到 0，第二帧根本没跑，
     *   而 TB 因为 res_done 仍是 1 直接"通过"。） */
    task automatic ps_arm();
        begin
            @(negedge clk);
            ps_ack = 1'b1;
            @(negedge clk);
            ps_ack = 1'b0;
        end
    endtask

    /* 通过 IROM 窗口写一个字（调用者必须已 HOLD） */
    task automatic win_word(input [13:0] wa, input [31:0] wd);
        begin
            ps_write(6'd60, wd);
            ps_write(6'd61, {18'b0, wa});
            ps_write(6'd62, 32'h5);          // wr|HOLD
        end
    endtask

    task automatic check(input string what, input bit cond);
        begin
            if (cond) begin
                pass_cnt = pass_cnt + 1;
                $display("[PASS] %s", what);
            end else begin
                fail_cnt = fail_cnt + 1;
                $display("[FAIL] %s", what);
            end
        end
    endtask

    /* 从结果字重算 CRC32（逐位，poly 0xEDB88320）—— 独立于软核的查表实现 */
    task automatic crc32_words(input integer cnt, output [31:0] crc);
        integer i, b, bitn;
        logic [31:0] c, w;
        begin
            c = 32'hFFFF_FFFF;
            for (i = 0; i < cnt; i = i + 1) begin
                w = ref_words[i];
                for (b = 0; b < 4; b = b + 1) begin
                    c = c ^ ((w >> (8*b)) & 32'hFF);
                    for (bitn = 0; bitn < 8; bitn = bitn + 1)
                        c = (c & 32'h1) ? ((c >> 1) ^ 32'hEDB8_8320) : (c >> 1);
                end
            end
            crc = c ^ 32'hFFFF_FFFF;
        end
    endtask

    /* ---------------- 可选：+dbg 时每 2000 拍打一行 CPU 现场 ---------------- */
    integer dbg_cyc = 0;
    always_ff @(posedge clk) begin
        if (!rstn) dbg_cyc <= 0;
        else begin
            dbg_cyc <= dbg_cyc + 1;
            if ($test$plusargs("dbg") && ((dbg_cyc % 2000) == 0))
                $display("  [dbg] t=%0t pc=0x%08x trap=%0b mcause=0x%08x ext_idx=%0d push=%0d st=0x%08x",
                         $time, u_board.debug_wb_pc, u_board.debug_trap_take,
                         u_board.debug_mcause, ext_idx, push_cnt, zip_st);
        end
    end

    /* ---------------- 可选：+dbg2 时逐拍打 MMIO 读通路 ---------------- */
    always_ff @(posedge clk) begin
        if ($test$plusargs("dbg2") && rstn) begin
            if (u_board.perip_ren)
                $display("  [dbg2] t=%0t REN addr=%08x idx=%0d mmio=0x%08x ext_in=0x%08x zipr=0x%08x",
                         $time, u_board.perip_addr, u_board.bus_mmio_idx,
                         u_board.mmio_rdata, ext_rdata, zip_rdata);
            if (u_board.perip_wen)
                $display("  [dbg2] t=%0t WEN addr=%08x idx=%0d wd=0x%08x",
                         $time, u_board.perip_addr, u_board.bus_mmio_idx,
                         u_board.perip_wdata);
        end
    end

    /* ---------------- 主流程 ---------------- */
    integer i, g;
    logic [31:0] v, st, len, crc, st2;
    logic [31:0] exp_crc;
    logic [31:0] hb0, hb1;
    logic [31:0] n_mismatch;
    integer      first_bad;

    initial begin
        /* IROM 的 4096 字以后 store 区在 sync_mem_dp 的 initial 里没清（真 BRAM 是 0）。
         * 不清就会读到 X：头字/暂存区都会烂，这是"仿真与上电不一致"的经典坑。 */
        for (i = 4096; i < IROM_WORDS; i = i + 1)
            u_board.irom_inst.mem[i] = 32'h0;

        rstn = 1'b0;
        repeat (20) @(posedge clk);
        rstn = 1'b1;

        /* --- 0) 先按住 CPU，写 IROM 头字（{0xA55A,1280}），武装 tap，再放行 --- */
        ps_write(6'd62, 32'h4);              // HOLD
        win_word(14'd16368, {16'hA55A, 16'h0500});   // HDR_WORD = {0xA55A, 1280}
        repeat (4) @(posedge clk);           // BRAM 同步读：给窗口一拍回读时间
        ps_read(6'd60, v);
        check("IROM 头字 {0xA55A,1280} 写进去了", v == 32'hA55A_0500);
        if (v !== 32'hA55A_0500) $display("       idx60=0x%08x", v);
        ps_arm();                            // tap_ready = 1（复位值本来就是 1）
        ps_write(6'd62, 32'h0);              // 放行 → CPU 从 0x0 重跑
        $display("== tb_rv_zip_prog: CPU boots from sim/prog_zip.hex ==");

        /* --- 1) 身份发布 --- */
        g = 0;
        ps_read(6'd57, v);
        while ((v != 32'h5343_4F50) && (g < 20000)) begin
            g = g + 1;
            ps_read(6'd57, v);
        end
        check("idx57 RV_MAGIC = 0x53434F50", v == 32'h5343_4F50);
        repeat (60) @(posedge clk);          // 程序先写 57、再写 55
        ps_read(6'd55, v);
        check("idx55 FEATVER = 0x46540001", v == 32'h4654_0001);
        $display("       featver=0x%08x", v);
        ps_read(6'd59, v);
        check("idx59 RV_WORDS = 1280（读 IROM 头字）", v == 32'd1280);
        $display("       rv_words=%0d", v);
        ps_read(6'd33, v);
        check("idx33 ZIP_VER = 0x525A0001", v == 32'h525A_0001);
        $display("       zip_ver=0x%08x", v);

        /* --- 2) 第一帧：等 res_done --- */
        g = 0;
        st = 32'h0;
        ps_read(6'd32, st);
        while (!st[1] && (g < 600000)) begin
            g = g + 1;
            ps_read(6'd32, st);
        end
        check("第一帧发布：idx32[1] res_done = 1", st[1] === 1'b1);
        if (st[1] !== 1'b1) begin
            $display("       TIMEOUT waiting res_done, last idx32=0x%08x", st);
            $display("       idx30 len=%0d idx31 crc=0x%08x push=%0d",
                     res_len, res_crc, push_cnt);
        end

        ps_read(6'd30, len);
        ps_read(6'd31, crc);
        ps_read(6'd32, st2);
        $display("       len=%0d words (%0d bytes), crc=0x%08x, st=0x%08x",
                 len, len * 4, crc, st2);
        $display("       one frame = %0d clocks (idx28 -> idx30), pushes=%0d",
                 frame_words, push_cnt);
        $display("       writes: idx26=%0d idx28=%0d idx29=%0d idx30=%0d (期望 1024/1/198/1)",
                 cnt26, cnt28, cnt29, cnt30);
        check("每帧写 1024 次 idx26（每样本一次）", cnt26 == 32'd1024);
        check("每帧只写 1 次 idx28（声明取走这一帧）", cnt28 == 32'd1);

        check("idx30 len = 参考编码器的字数", len == ref_n);
        check("idx32[2] res_err = 0（没有写越界）", st2[2] === 1'b0);
        check("idx32[3] tap_drop = 0（没有丢帧）", st2[3] === 1'b0);
        check("idx32[15:8] pub_cnt = 1", st2[15:8] === 8'd1);
        check("idx32[31:16] tap_seq = 0x1234（诊断字段）", st2[31:16] === 16'h1234);

        /* CRC：由参考字重算，独立于软核的查表 */
        crc32_words(ref_n, exp_crc);
        $display("       crc(ref words)=0x%08x  crc(soft core)=0x%08x",
                 exp_crc, crc);
        check("idx31 CRC32 == 参考字流的 CRC32", crc == exp_crc);

        /* --- 3) 结果区逐字比对 --- */
        if ($test$plusargs("dbg")) begin
            $display("  [dbg] result area (%0d words):", len);
            for (i = 0; i < len; i = i + 1)
                $display("    [%3d] %08x   ref %08x  %s", i, res_mem[i],
                         (i < ref_n) ? ref_words[i] : 32'h0,
                         (res_mem[i] === ref_words[i]) ? "ok" : "BAD");
            $display("  [dbg] staging (block 31 residuals) IROM words 4096..4127:");
            for (i = 0; i < 32; i = i + 1)
                $display("    [%2d] %08x", i, u_board.irom_inst.mem[4096 + i]);
        end
        n_mismatch = 0;
        first_bad  = -1;
        for (i = 0; i < ref_n; i = i + 1) begin
            if (res_mem[i] !== ref_words[i]) begin
                n_mismatch = n_mismatch + 1;
                if (first_bad < 0) first_bad = i;
            end
        end
        $display("       compare %0d words: %0d mismatch", ref_n, n_mismatch);
        if (first_bad >= 0)
            $display("       first bad word %0d: got 0x%08x want 0x%08x",
                     first_bad, res_mem[first_bad], ref_words[first_bad]);
        check("结果区前 len 个字与 sim/zip_ref.hex 逐字相等", n_mismatch == 0);

        /* --- 4) 第二帧：应答后重压，结果必须一模一样 --- */
        ps_read(6'd30, len);                 // ARM 侧读走 len 之后才应答
        ps_arm();
        g = 0;
        ps_read(6'd32, st);
        check("应答后 res_done 被清掉（ARM 读走的这一帧作废）", st[1] === 1'b0);
        while ((!st[1]) && (g < 600000)) begin
            g = g + 1;
            ps_read(6'd32, st);
        end
        check("第二帧发布：idx32[1] res_done = 1", st[1] === 1'b1);
        ps_read(6'd30, len);
        ps_read(6'd31, crc);
        ps_read(6'd32, st2);
        check("第二帧 len 与第一帧相同", len == ref_n);
        check("第二帧 CRC 与第一帧相同", crc == exp_crc);
        n_mismatch = 0;
        first_bad  = -1;
        for (i = 0; i < ref_n; i = i + 1) begin
            if (res_mem[i] !== ref_words[i]) begin
                n_mismatch = n_mismatch + 1;
                if (first_bad < 0) first_bad = i;
            end
        end
        if (first_bad >= 0)
            $display("       first bad word %0d: got 0x%08x want 0x%08x",
                     first_bad, res_mem[first_bad], ref_words[first_bad]);
        check("第二帧结果区逐字相等（无跨帧残留）", n_mismatch == 0);
        $display("       second frame: st=0x%08x len=%0d crc=0x%08x cnt26=%0d cnt29=%0d",
                 st2, len, crc, cnt26, cnt29);
        check("第二帧 pub_cnt = 2", st2[15:8] === 8'd2);

        /* --- 5) 心跳：发布后 CPU 在 loop 里空转，idx56 必须还在涨 --- */
        ps_read(6'd56, hb0);
        repeat (400) @(posedge clk);
        ps_read(6'd56, hb1);
        $display("       heartbeat idx56: %0d -> %0d", hb0, hb1);
        check("idx56 心跳在推进（#20）", hb1 > hb0);

        /* --- 6) 一次 store 只有一个脉冲 --- */
        $display("       ext_we pushes=%0d max run=%0d dup=%0d", push_cnt, we_max_run, we_dup);
        check("没有一次 store 被当成两次（相邻拍同 idx 同数据）", we_dup == 32'd0);

        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) begin
            $display("FAIL %0d", fail_cnt);
            $fatal(1, "tb_rv_zip_prog FAIL");
        end
        $display("PASS %0d", pass_cnt);
        $finish;
    end

    /* 兜底：整场仿真 20 ms（100 万拍）还没跑完就 FAIL，并报最后到过的 idx32 */
    initial begin
        #(TMO_NS);
        $display("[FAIL] timeout: 20 ms 仿真时间用完");
        $display("       last idx32 (RES_ST) = 0x%08x  (tap_ready=%0d res_done=%0d)",
                 zip_st, zip_st[0], zip_st[1]);
        $display("       len=%0d crc=0x%08x pushes=%0d frame_cyc=%0d",
                 res_len, res_crc, push_cnt, frame_cyc);
        fail_cnt = fail_cnt + 1;
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $display("FAIL %0d", fail_cnt);
        $finish;
    end

endmodule
