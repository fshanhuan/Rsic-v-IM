// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

/* =============================================================================
 * sim/tb_rv_deep_prog.sv — J1 软核深存储程序的端到端仿真（真 CPU 跑真 prog_deep.hex）
 * -----------------------------------------------------------------------------
 * 为什么需要这个台子：
 *   W7 有 tb_rv_zip_prog.sv（真 CPU 执行 prog_zip.hex，23 条断言），而 J1 一直
 *   只有 sim/gen_rv_deep.py --selftest（Python 解释器跑同一份程序）——**没有真
 *   CPU + 真总线**的证据。本台子补上这一块：IROM 里放 sim/prog_deep.hex，CPU 从
 *   0x0 真跑，经 board_top 的 EXT_MMIO 写口写 idx16/19/28/29/30、读 idx17，由
 *   **真的 board/rv_deep.sv** 译码，deep_mem 是行为级 1R1W 模型（时序与
 *   board/deep_mem.sv:261-268 逐拍一致：rd_en 单拍、rd_data 下一拍有效并保持）。
 *
 * 测的是什么：
 *   1. **逐桶相等**：1024 个结果字 = {max[15:0], min[15:0]}，与
 *      sim/deep_env_ref.hex（sim/gen_rv_deep_ref.py 生成）**逐字相等**。参考里的
 *      ramp 行同时由 gen_rv_deep.ref_buckets() 交叉验证（生成脚本里 assert），
 *      所以这是"软核实现 == 规格"的证据，不是自报值。
 *   2. **4+1 组向量**（n / G / 记录内容都不同，seq 每轮不同）：
 *        ramp G=3 (n=3072) / tri G=8 (8192) / noise G=32 (32768) /
 *        boundary G=1 (1024，min=max，覆盖 0xFFF 种子与 0 max 种子) /
 *        full G=128 (131072，与 gen_rv_deep.ref_buckets 的满深度参考同源)
 *      每轮都重写 descriptor（PS 经 IROM 窗口写）、重灌 deep_mem、清 done、放行
 *      CPU 从 0x0 重跑；每轮都要求：res_err=0、1024 桶逐字相等、CPU 每次读
 *      idx17 的总线返回值都等于该地址的记录字。
 *   3. **发布顺序**：程序先写 idx19.bit0（DP done）再写 idx30（结果区 len）。
 *      台子用拍号记录两次写，断言 done 在 len 之前、len 到达时 done 已经是 1、
 *      此刻结果区已经压满 1024 个字、len=1024。PS 侧再读 idx18/idx19 验证
 *      done 与读回一致，并写 idx19.bit1 清 done（重新武装）。
 *   4. ★★ **PS 抢读**：CPU 读 idx17 的**同一拍**（以及下一拍、即 CPU 真正采数据
 *      的那一拍）让 PS 发一笔 idx16 事务。rv_deep 用 cpu_rd_idx 第二视图译码，
 *      所以 CPU 必须仍拿到自己的 deep_mem 数据，而 PS 视图拿到 idx16 影子；
 *      两个视图在这一拍必须**不同**（防止将来有人把第二视图删掉/接错）。
 *   5. **CPU 读通路本身**：不是只看最终桶，还在每个 idx17 读的返回拍把
 *      board_top 的 perip_rdata 与 deep_mem[rv_deep.addr_r] 逐值比对（0 错），
 *      并统计读数（每轮应 ≥ n，正常 == n）。
 *
 * 只例化 rv_deep + 行为级 deep_mem + 行为级结果区（idx28/29/30/32/33，照
 * rv_zip.sv 的 J1 子集）；rv_bridge 只用来收 idx55/56/57/59 的发布和 IROM 窗口。
 * 不把整块 board_top_ps_rec 拉进来：那层的 AXI/XADC/DRP 与 J1 无关，而 PS 抢读
 * 的关键两行（rd_idx 的 PS 优先 mux 与 ext_rdata 的 cpu 视图覆盖）在本台子里
 * 按 board_top_ps_rec.sv:307-310 逐字重写。
 *
 * 跑法（仓库根目录）：
 *   iverilog -g2012 -I rtl -o %TEMP%\tb_rv_deep_prog.vvp -s tb_rv_deep_prog ^
 *       sim/tb_rv_deep_prog.sv board/board_top.sv board/rv_bridge.sv ^
 *       board/rv_deep.sv board/rec_mmio.sv board/axil_slave.sv board/soc_bus.sv ^
 *       board/sync_mem.sv board/sync_mem_dp.sv board/dram_shared.sv ^
 *       board/reset_sync.sv board/ps_ctrl.sv board/uart_tx.sv board/uart_rx.sv ^
 *       board/trigger_unit.sv board/awg_dds.sv board/dac0832.sv ^
 *       board/xadc_sampler.sv board/boot_loader.sv rtl\*.sv
 *   vvp %TEMP%\tb_rv_deep_prog.vvp      # 工作目录 = 仓库根（$readmemh 用相对路径）
 * ============================================================================= */

module tb_rv_deep_prog;

    localparam int IROM_WORDS = 16384;
    localparam int IMAGE_WORDS = 72;         // prog_deep.hex：72 字
    localparam int HDR_WORD    = 16368;      // {16'hA55A, words}
    localparam int DESC_WORD   = 16374;      // descriptor 4 words
    localparam int BUCKETS     = 1024;
    localparam int N_VEC       = 5;
    localparam int DEEP_WORDS  = 131072;
    localparam int N_REF       = N_VEC * BUCKETS;
    localparam int TMO_NS      = 400_000_000; // 400 ms 兜底（满深度约 100 ms）

    localparam logic [31:0] DP_ID     = 32'h4450_3031; // "DP01"
    localparam logic [31:0] RV_MAGIC  = 32'h5343_4F50; // "SCOP"
    localparam logic [31:0] FEATVER   = 32'h4654_0002; // J1 镜像
    localparam logic [31:0] REQ_WORD0 = 32'h4A31_0400; // {16'h4A31, 1024}
    localparam logic [31:0] ZIP_VER   = 32'h525A_0001;

    logic clk = 1'b0;
    logic rstn = 1'b0;
    always #10 clk = ~clk;                   // 50 MHz

    integer pass_cnt = 0;
    integer fail_cnt = 0;

    /* =========================================================================
     * 向量表（与 sim/gen_rv_deep_ref.py 的 VECTORS 逐项一致；改一边必须改另一边）
     *   v0 ramp      n=3072    G=3    seq=0x11
     *   v1 tri       n=8192    G=8    seq=0x22
     *   v2 noise     n=32768   G=32   seq=0x33
     *   v3 boundary  n=1024    G=1    seq=0x44
     *   v4 ramp      n=131072  G=128  seq=0x55
     * ====================================================================== */
    function automatic int vec_n(input int v);
        case (v)
            0: vec_n = 3072;
            1: vec_n = 8192;
            2: vec_n = 32768;
            3: vec_n = 1024;
            4: vec_n = 131072;
            default: vec_n = 0;
        endcase
    endfunction

    function automatic int vec_pat(input int v);
        case (v)
            0: vec_pat = 0;   // ramp
            1: vec_pat = 1;   // tri
            2: vec_pat = 2;   // noise
            3: vec_pat = 3;   // boundary
            4: vec_pat = 0;   // ramp
            default: vec_pat = 0;
        endcase
    endfunction

    function automatic [31:0] vec_seq(input int v);
        case (v)
            0: vec_seq = 32'h0000_0011;
            1: vec_seq = 32'h0000_0022;
            2: vec_seq = 32'h0000_0033;
            3: vec_seq = 32'h0000_0044;
            4: vec_seq = 32'h0000_0055;
            default: vec_seq = 32'h0;
        endcase
    endfunction

    function automatic string vec_name(input int v);
        case (v)
            0: vec_name = "ramp G=3";
            1: vec_name = "tri G=8";
            2: vec_name = "noise G=32";
            3: vec_name = "boundary G=1";
            4: vec_name = "full G=128";
            default: vec_name = "?";
        endcase
    endfunction

    /* ---- 记录内容：16 位左对齐（code = word >> 4）----
     * ramp / tri / noise / boundary 与 gen_rv_deep_ref.py 的四个函数逐位同式。 */
    function automatic [15:0] pat_of(input int v, input int a);
        logic [31:0] x;
        int t;
        int code;
        begin
            pat_of = 16'h0000;
            case (vec_pat(v))
                0: pat_of = ((a * 7) & 32'h0000_0FFF) << 4;       // ramp
                1: begin                                                  // tri, 周期 128
                    t = a & 127;
                    code = (t < 64) ? (t * 64) : ((127 - t) * 64);
                    pat_of = (code & 12'hFFF) << 4;
                end
                2: begin                                                  // noise: splitmix32-ish
                    x = a + 32'h9E37_79B9;
                    x = x ^ (x >> 16);
                    x = x * 32'h7FEB_352D;
                    x = x ^ (x >> 15);
                    x = x * 32'h846C_A68B;
                    x = x ^ (x >> 16);
                    pat_of = (x & 32'h0000_0FFF) << 4;
                end
                3: pat_of = ((a & 1) != 0) ? 16'hFFF0 : 16'h0000;          // boundary
                default: pat_of = 16'h0000;
            endcase
        end
    endfunction

    /* =========================================================================
     * 计分 / 通用任务
     * ====================================================================== */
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

    /* =========================================================================
     * board_top：EXT_MMIO=1，IROM 里跑 sim/prog_deep.hex
     * （接法与 sim/tb_rv_zip_prog.sv 的 CPU 接法逐字相同）
     * ====================================================================== */
    logic        ext_we;
    logic [6:0]  ext_idx;
    logic [31:0] ext_wdata, ext_rdata;

    logic        cpu_hold;
    logic        irom_we, irom_rd;
    logic [31:0] irom_addr, irom_wdata, irom_rdata;
    logic [31:0] rv_rd_data;                  // rv_bridge 读口（PS / 未命中回 0）

    logic        ps_we = 1'b0;
    logic [6:0]  ps_idx = 7'd0;
    logic [31:0] ps_wdata = 32'd0;

    /* PS 读事务（tasks 驱动）与 CPU 的 PS 优先读视图 */
    logic        ps_task_rd = 1'b0;
    logic [6:0]  ps_task_idx = 7'd0;

    board_top #(
        .IROM_WORDS   (IROM_WORDS),
        .DRAM_WORDS   (32768),
        .IROM_INIT    ("sim/prog_deep.hex"),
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

    /* ---- 软核桥（idx21/55..63 发布口 + IROM 窗口）：只用来观察发布与灌镜像 ---- */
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

    /* =========================================================================
     * deep_mem 行为模型（1R1W 读半）
     * -------------------------------------------------------------------------
     * 时序与 board/deep_mem.sv:261-268 逐拍相同：rd_en 那一拍采地址，**下一拍**
     * rd_data 有效，之后保持到下一次读。内容按记录区偏移 = 向量的 pattern 填，
     * 正好对上 gen_rv_deep.py 里"记录内容 = f(offset)"的参考模型。
     * ====================================================================== */
    logic [15:0] deep_mem [0:DEEP_WORDS-1];
    logic [16:0] deep_rd_addr;
    logic        deep_rd_en;
    logic [15:0] deep_rd_data;
    logic [16:0] deep_last_addr;

    always_ff @(posedge clk) begin
        if (!rstn) begin
            deep_rd_data   <= 16'd0;
            deep_last_addr <= 17'd0;
        end else if (deep_rd_en) begin
            deep_rd_data   <= deep_mem[deep_rd_addr];
            deep_last_addr <= deep_rd_addr;
        end
    end

    /* =========================================================================
     * J1 的 DUT：board/rv_deep.sv（idx16..20 真 RTL）
     * ====================================================================== */
    logic [6:0]  rd_idx;                      // PS 视图（真板 = mmio_idx，PS 优先）
    logic [31:0] rv_deep_rd_data;
    logic [31:0] rv_deep_cpu_rd_data;

    rv_deep u_dut (
        .clk          (clk),
        .rst          (~rstn),
        .rd_idx       (rd_idx),
        .rd_data      (rv_deep_rd_data),
        .cpu_rd_idx   (ext_idx),
        .cpu_rd_data  (rv_deep_cpu_rd_data),
        .ps_we        (ps_we),
        .ps_idx       (ps_idx),
        .ps_wdata     (ps_wdata),
        .cpu_we       (ext_we),
        .cpu_idx      (ext_idx),
        .cpu_wdata    (ext_wdata),
        .deep_rd_en   (deep_rd_en),
        .deep_rd_addr (deep_rd_addr),
        .deep_rd_data (deep_rd_data),
        .deep_cfg_err (1'b0)
    );

    /* =========================================================================
     * 结果区行为模型：rv_zip.sv 里 J1 真正用到的那一小块（idx28/29/30/32/33）
     * -------------------------------------------------------------------------
     * J1 的程序往 idx28/29/30 写（结果区是 rv_zip 的地盘，不是 rv_deep 的）。
     * 这里只建模"写指针 + push + len 发布"，语义照 rv_zip.sv:269-299：
     *   idx28 写 → wptr=0（CPU 视图）
     *   idx29 写 → res_mem[wptr]=wd, wptr++
     *   idx30 写 → len=wd[15:0], res_done=1, pub_cnt++
     * 读口：idx28 地址 / 29 数据 / 30 len / 32 状态 / 33 ZIP_VER。
     * ★ 真板 rv_zip 还把 idx30 门控在 tap_busy 上（J1 不 arm tap ⇒ 会被丢弃，
     *   见 sim/gen_rv_deep.py 的注释）。本台子按"结果区发布语义"受理这一写，因为
     *   要验的是**程序是否按顺序发布了正确的 len**；J1 真正的完成信号 idx19 由
     *   rv_deep 真 RTL 验，两者分开看。
     * ====================================================================== */
    logic [31:0] res_mem [0:BUCKETS-1];
    logic [10:0] res_wptr;
    logic [15:0] res_len;
    logic [31:0] res_crc;
    logic        res_done;
    logic        res_err;
    logic [7:0]  pub_cnt;
    logic [9:0]  res_rd;
    logic        vec_clear = 1'b0;                   // TB 每轮开始清模型/计数器

    always_ff @(posedge clk) begin
        if (!rstn || vec_clear) begin
            res_wptr <= 11'd0;
            res_len  <= 16'd0;
            res_crc  <= 32'd0;
            res_done <= 1'b0;
            res_err  <= 1'b0;
            pub_cnt  <= 8'd0;
            res_rd   <= 10'd0;
        end else begin
            if (ext_we) begin
                case (ext_idx)
                    7'd28: begin
                        res_wptr <= 11'd0;
                        res_rd   <= ext_wdata[9:0];
                    end
                    7'd29: begin
                        if (res_wptr < 11'd1024) begin
                            res_mem[res_wptr[9:0]] <= ext_wdata;
                            res_wptr <= res_wptr + 11'd1;
                        end else begin
                            res_err <= 1'b1;
                        end
                    end
                    7'd30: begin
                        res_len  <= ext_wdata[15:0];
                        res_done <= 1'b1;
                        res_err  <= 1'b0;
                        pub_cnt  <= pub_cnt + 8'd1;
                    end
                    7'd31: res_crc <= ext_wdata;
                    default: ;
                endcase
            end
            /* PS 写 idx28 = 结果区读地址；写 idx30 = ARM 应答（清 res_done） */
            if (ps_we) begin
                case (ps_idx)
                    7'd28: res_rd <= ps_wdata[9:0];
                    7'd30: res_done <= 1'b0;
                    default: ;
                endcase
            end
        end
    end

    function automatic [31:0] zip_rdata_of(input [6:0] idx);
        begin
            zip_rdata_of = 32'b0;
            case (idx)
                7'd28: zip_rdata_of = {22'b0, res_rd};
                7'd29: zip_rdata_of = res_mem[res_rd];
                7'd30: zip_rdata_of = {16'b0, res_len};
                7'd31: zip_rdata_of = res_crc;
                7'd32: zip_rdata_of = {16'b0, pub_cnt, 4'b0,
                                       1'b0, res_err, res_done, 1'b0};
                7'd33: zip_rdata_of = ZIP_VER;
                default: zip_rdata_of = 32'b0;
            endcase
        end
    endfunction

    /* =========================================================================
     * 板级两主读 mux（照 board_top_ps_rec.sv:307-310 的形状）
     *   ext_rdata 的 16..20 恒取 rv_deep 的 **cpu 视图**（cpu_rd_idx = ext_idx），
     *   不受 PS 那一拍事务影响；PS 视图走 rd_idx（PS 优先）。
     * ====================================================================== */
    always_comb begin
        if ((ext_idx >= 7'd16) && (ext_idx <= 7'd20))
            ext_rdata = rv_deep_cpu_rd_data;
        else if ((ext_idx >= 7'd26) && (ext_idx <= 7'd33))
            ext_rdata = zip_rdata_of(ext_idx);
        else
            ext_rdata = rv_rd_data;
    end

    /* =========================================================================
     * ★★ PS 抢读发生器
     * -------------------------------------------------------------------------
     * 在 CPU 第 3 次读 idx17（样本 k=2）的**请求拍**让 PS 发一笔 idx16 读事务，
     * 并把 PS 视图保持到下一拍（CPU 真正采数据的那一拍）：
     *   rd_idx     = PS 事务优先（真板 mmio_idx = m_req ? PS_idx : ext_idx）
     *   ext_idx    = CPU 自己的地址（恒 17）
     *   ext_rdata  = rv_deep.cpu_rd_data（cpu 视图）
     * 判据：同一拍 cpu 视图 = deep_mem[2]、PS 视图 = idx16 影子(2) 且两者不同，
     *       CPU 的总线返回值 = cpu 视图。
     * ====================================================================== */
    logic        steal_want = 1'b0;           // TB 只对 v0 打开
    logic        steal_en = 1'b0;
    logic        steal_done = 1'b0;
    logic        steal_hold = 1'b0;
    logic        steal_req;
    logic        steal_captured = 1'b0;
    logic [16:0] steal_addr;
    logic [15:0] steal_exp;
    logic [31:0] steal_cpu_data;
    logic [31:0] steal_ps_data;
    logic [31:0] steal_bus_data;
    logic [31:0] steal_cyc;

    assign steal_req = steal_en && !steal_done && u_board.perip_ren &&
                       u_board.bus_hit_mmio && (u_board.bus_mmio_idx == 7'd17);

    /* PS 读索引：steal 那一拍（及其后一拍）钉成 16，否则用 PS 任务的 idx；
     * PS 空闲时 rd_idx 跟随 ext_idx（与真板 mmio_idx 的 else 分支一致）。 */
    assign rd_idx = (ps_task_rd || steal_req || steal_hold)
                    ? ((steal_req || steal_hold) ? 7'd16 : ps_task_idx)
                    : ext_idx;

    /* =========================================================================
     * CPU idx17 读的逐值记分板 + steal 捕获 + 发布顺序事件（一个 always_ff）
     * ====================================================================== */
    integer n_reads;
    integer n_rd_bad;
    logic   rd17_q;
    logic [31:0] rd_bad_got, rd_bad_exp, rd_bad_addr;

    logic [31:0] cyc;                         // 自由运行拍号
    logic [31:0] ev_done_cnt, ev_len_cnt;
    logic [31:0] cyc_done, cyc_len;
    logic [15:0] ev_len_data;
    logic [10:0] ev_wptr_at_len;
    logic        ev_done_at_len;

    always_ff @(posedge clk) begin
        if (!rstn) cyc <= 32'd0;
        else       cyc <= cyc + 32'd1;
    end

    always_ff @(posedge clk) begin
        if (!rstn || vec_clear) begin
            rd17_q        <= 1'b0;
            n_reads       <= 0;
            n_rd_bad      <= 0;
            rd_bad_got    <= 32'd0;
            rd_bad_exp    <= 32'd0;
            rd_bad_addr   <= 32'd0;
            steal_en      <= 1'b0;
            steal_done    <= 1'b0;
            steal_hold    <= 1'b0;
            steal_captured<= 1'b0;
            steal_addr    <= 17'd0;
            steal_exp     <= 16'd0;
            steal_cpu_data<= 32'd0;
            steal_ps_data <= 32'd0;
            steal_bus_data<= 32'd0;
            steal_cyc     <= 32'd0;
            ev_done_cnt   <= 32'd0;
            ev_len_cnt    <= 32'd0;
            cyc_done      <= 32'd0;
            cyc_len       <= 32'd0;
            ev_len_data   <= 16'd0;
            ev_wptr_at_len<= 11'd0;
            ev_done_at_len<= 1'b0;
        end else begin
            /* ---- 一次 MMIO 读请求：请求拍打一拍，下一拍数据才有效 ---- */
            rd17_q <= u_board.perip_ren && u_board.bus_hit_mmio &&
                      (u_board.bus_mmio_idx == 7'd17);

            /* ---- steal：请求拍拉高，下一拍保持（CPU 采数据那一拍）---- */
            steal_hold <= steal_req;
            if (steal_req) steal_done <= 1'b1;

            if (steal_hold && !steal_captured) begin
                steal_captured <= 1'b1;
                steal_addr     <= u_dut.addr_r;
                steal_exp      <= deep_mem[u_dut.addr_r];
                steal_cpu_data <= rv_deep_cpu_rd_data;
                steal_ps_data  <= rv_deep_rd_data;
                steal_bus_data <= u_board.perip_rdata;
                steal_cyc      <= cyc;
            end

            if (rd17_q) begin
                n_reads <= n_reads + 1;
                if ((u_board.perip_rdata[31:16] !== 16'h0000) ||
                    (u_board.perip_rdata[15:0] !== deep_mem[u_dut.addr_r])) begin
                    n_rd_bad <= n_rd_bad + 1;
                    if (n_rd_bad == 0) begin
                        rd_bad_got  <= u_board.perip_rdata;
                        rd_bad_exp  <= {16'b0, deep_mem[u_dut.addr_r]};
                        rd_bad_addr <= {15'b0, u_dut.addr_r};
                    end
                end
                /* 第 2 次读的返回拍之后才武装 steal ⇒ 抢读落在第 3 个样本 */
                if (steal_want && (n_reads == 1)) steal_en <= 1'b1;
            end

            /* ---- 发布顺序：idx19 置 done / idx30 写 len ---- */
            if (ext_we && (ext_idx == 7'd19) && ext_wdata[0]) begin
                ev_done_cnt <= ev_done_cnt + 32'd1;
                cyc_done    <= cyc;
            end
            if (ext_we && (ext_idx == 7'd30)) begin
                ev_len_cnt    <= ev_len_cnt + 32'd1;
                cyc_len       <= cyc;
                ev_len_data   <= ext_wdata[15:0];
                ev_wptr_at_len<= res_wptr;
                ev_done_at_len<= u_dut.done_r;
            end
        end
    end

    /* =========================================================================
     * PS / CPU 写任务
     * ====================================================================== */
    task automatic ps_write(input [6:0] idx, input [31:0] dat);
        begin
            @(posedge clk);
            ps_idx   = idx;
            ps_wdata = dat;
            ps_we    = 1'b1;
            @(posedge clk);
            #1 ps_we = 1'b0;
        end
    endtask

    /* IROM 窗口写一个字（调用者必须已 HOLD；与 tb_rv_zip_prog 同节奏） */
    task automatic win_word(input [13:0] wa, input [31:0] wd);
        begin
            ps_write(7'd60, wd);
            ps_write(7'd61, {18'b0, wa});
            ps_write(7'd62, 32'h5);           // wr | HOLD
        end
    endtask

    /* PS 读：在 negedge 起、negedge 采，读口按"PS 视图"取（与真板 mmio_idx 一致） */
    function automatic [31:0] ps_view(input [6:0] idx);
        begin
            if ((idx >= 7'd16) && (idx <= 7'd20))
                ps_view = rv_deep_rd_data;
            else if ((idx >= 7'd26) && (idx <= 7'd33))
                ps_view = zip_rdata_of(idx);
            else
                ps_view = rv_rd_data;
        end
    endfunction

    task automatic ps_read(input [6:0] idx, output [31:0] dat);
        begin
            @(negedge clk);
            ps_task_idx = idx;
            ps_task_rd  = 1'b1;
            @(negedge clk);
            dat = ps_view(idx);
            ps_task_rd  = 1'b0;
        end
    endtask

    /* 记录区内容：按向量重灌（CPU 被 HOLD 时做，不会撞读口） */
    task automatic load_vector(input int v);
        int a;
        begin
            for (a = 0; a < DEEP_WORDS; a = a + 1)
                deep_mem[a] = pat_of(v, a);
        end
    endtask

    /* =========================================================================
     * 单轮向量：按住 → 写 descriptor → 重灌记录 → 清 done → 放行 → 等发布 → 比对
     * ====================================================================== */
    task automatic run_vector(input int v);
        int i, g, mism, first_bad;
        logic [31:0] st, st19, len, dat, hb0, hb1;
        logic [31:0] limit_cyc;
        begin
            $display("");
            $display("---- v%0d %-12s n=%0d G=%0d seq=0x%08x ----",
                     v, vec_name(v), vec_n(v), vec_n(v) / BUCKETS, vec_seq(v));

            /* --- 0) 按住 CPU，经 PS 窗口写 descriptor（4 字，seq 每轮不同） --- */
            ps_write(7'd62, 32'h4);           // HOLD=1
            repeat (4) @(posedge clk);
            win_word(14'(DESC_WORD + 0), REQ_WORD0);
            win_word(14'(DESC_WORD + 1), vec_n(v));
            win_word(14'(DESC_WORD + 2), 32'h0);
            win_word(14'(DESC_WORD + 3), vec_seq(v));
            repeat (2) @(posedge clk);
            /* idx61 现在指向最后一个 descriptor 字（DESC+3=seq），idx60 回读它：
             * 既验 IROM 窗口写进去了，也验 PS 每轮写的是**这一轮**的 seq。 */
            ps_read(7'd60, dat);
            check("descriptor 最后 1 字（seq）经 IROM 窗口回读一致",
                  dat == vec_seq(v));

            /* --- 1) 重灌 deep_mem + 清模型/done --- */
            load_vector(v);
            ps_write(7'd19, 32'h2);           // PS 清 done（重新武装）
            /* vec_clear 必须在 negedge 起、跨一个完整周期再落：如果在 posedge
             * 同一个时间步里先置 1 再等 posedge，initial 与 always_ff 会抢同一个
             * 沿（踩过：计数器没清，5 轮累加成 5 次）。 */
            @(negedge clk);
            vec_clear = 1'b1;
            @(negedge clk);
            vec_clear = 1'b0;
            repeat (2) @(posedge clk);

            /* --- 2) v0 武装 PS 抢读，然后放行 CPU（从 0x0 重跑） --- */
            if (v == 0) steal_want = 1'b1;
            ps_write(7'd62, 32'h0);           // HOLD=0
            $display("       CPU released, scanning %0d points ...", vec_n(v));

            /* --- 3) v0：等 PS 抢读真的落在 CPU 的 idx17 读上 --- */
            if (v == 0) begin
                g = 0;
                while (!steal_captured && (g < 20000)) begin
                    @(posedge clk);
                    g = g + 1;
                end
                $display("       steal@cyc=%0d addr=%0d ps_view=0x%08x cpu_view=0x%08x bus=0x%08x exp=0x%04x",
                         steal_cyc, steal_addr, steal_ps_data, steal_cpu_data,
                         steal_bus_data, steal_exp);
                check("PS 抢读: 确实发生（CPU 读 idx17 的同一拍 PS 发 idx16）",
                      steal_captured === 1'b1);
                check("PS 抢读: PS 视图 = idx16 地址影子", 
                      steal_ps_data === {15'b0, steal_addr});
                check("PS 抢读: CPU 视图 = deep_mem[addr]，不是 PS 的影子",
                      steal_cpu_data === {16'b0, steal_exp});
                check("PS 抢读: 总线回给 CPU 的就是 CPU 视图",
                      steal_bus_data === steal_cpu_data);
                check("PS 抢读: 两个视图在这一拍确实不同（非空测）",
                      steal_cpu_data !== steal_ps_data);
                check("PS 抢读落在第 3 个样本（addr=2）", steal_addr === 17'd2);
            end
            steal_want = 1'b0;

            /* --- 4) 等 rv_deep 的 done（idx18.bit1）；PS 也按 4096 拍间询 --- */
            limit_cyc = vec_n(v) * 120 + 2_000_000;
            g = 0;
            while (!u_dut.done_r && (g < limit_cyc)) begin
                repeat (64) @(posedge clk);
                g = g + 64;
                if ((g % 4096) == 0) ps_read(7'd18, st);
            end
            ps_read(7'd18, st);
            ps_read(7'd19, st19);

            $display("       done=%0b valid=%0b res_err=%0b  cyc=%0d reads=%0d",
                     st[1], st[0], st[2], g, n_reads);
            check("idx18[1] done = 1（J1 完成信号）", st[1] === 1'b1);
            check("idx18[0] valid = 1（写过 idx16）", st[0] === 1'b1);
            check("idx18[2] res_err = 0（deep_cfg_err 影子）", st[2] === 1'b0);
            check("idx19 读回与 idx18 逐位一致", st19[2:0] === st[2:0]);

            /* --- 5) 发布顺序：idx19 先，idx30 后，且 len=1024 --- */
            ps_read(7'd30, len);
            ps_read(7'd32, dat);
            $display("       publish: idx19 sets=%0d@cyc%0d, idx30 writes=%0d@cyc%0d len=%0d wptr=%0d done@len=%0b",
                     ev_done_cnt, cyc_done, ev_len_cnt, cyc_len,
                     ev_len_data, ev_wptr_at_len, ev_done_at_len);
            check("idx30 写恰好 1 次", ev_len_cnt == 32'd1);
            check("idx19 置 done 恰好 1 次", ev_done_cnt == 32'd1);
            check("idx19 在 idx30 之前（done 先发布）", cyc_done < cyc_len);
            check("idx30 到达时 rv_deep done 已经是 1", ev_done_at_len === 1'b1);
            check("idx30 到达时结果区已压满 1024 字", ev_wptr_at_len == 11'd1024);
            check("idx30 len = 1024", ev_len_data == 16'd1024);
            check("PS 读 idx30 = 1024", len == 32'd1024);
            check("PS 读 idx32: res_done=1", dat[1] === 1'b1);
            check("PS 读 idx32: pub_cnt=1", dat[15:8] === 8'd1);
            check("模型 res_err = 0（没有写越界）", res_err === 1'b0);
            $display("       note: 真板 rv_zip 的 idx30 受 tap_busy 门控（J1 不 arm tap ⇒ 会丢），");
            $display("             本台子按结果区发布语义受理它；J1 的完成信号是 idx19（真 rv_deep 已验）");

            /* --- 6) 1024 桶逐字比对 --- */
            mism = 0;
            first_bad = -1;
            for (i = 0; i < BUCKETS; i = i + 1) begin
                if (res_mem[i] !== ref_words[v * BUCKETS + i]) begin
                    mism = mism + 1;
                    if (first_bad < 0) first_bad = i;
                end
            end
            $display("       compare 1024 words: %0d mismatch", mism);
            for (i = 0; i < 4; i = i + 1) begin
                $display("         [%4d] got %08x  ref %08x  %s", i,
                         res_mem[i], ref_words[v * BUCKETS + i],
                         (res_mem[i] === ref_words[v * BUCKETS + i]) ? "ok" : "BAD");
            end
            $display("         [ 511] got %08x  ref %08x  %s", res_mem[511],
                     ref_words[v * BUCKETS + 511],
                     (res_mem[511] === ref_words[v * BUCKETS + 511]) ? "ok" : "BAD");
            $display("         [1023] got %08x  ref %08x  %s", res_mem[1023],
                     ref_words[v * BUCKETS + 1023],
                     (res_mem[1023] === ref_words[v * BUCKETS + 1023]) ? "ok" : "BAD");
            if (first_bad >= 0)
                $display("       first bad bucket %0d: got 0x%08x want 0x%08x",
                         first_bad, res_mem[first_bad],
                         ref_words[v * BUCKETS + first_bad]);
            check("结果区 1024 桶与 deep_env_ref.hex 逐字相等", mism == 0);

            /* --- 7) CPU 读通路的逐值记分板 --- */
            $display("       CPU idx17 reads=%0d (n=%0d), mismatches=%0d",
                     n_reads, vec_n(v), n_rd_bad);
            if (n_rd_bad != 0)
                $display("       first bad read: addr=0x%08x got=0x%08x want=0x%08x",
                         rd_bad_addr, rd_bad_got, rd_bad_exp);
            check("CPU 每次读 idx17 的返回值都等于该地址的记录字", n_rd_bad == 0);
            check("CPU 扫过的样本数 >= n（每点至少读一次）", n_reads >= vec_n(v));

            /* --- 8) v0 的身份发布（真 CPU 写的） --- */
            if (v == 0) begin
                ps_read(7'd55, dat);
                check("idx55 FEATVER = 0x46540002", dat == FEATVER);
                ps_read(7'd57, dat);
                check("idx57 RV_MAGIC = 0x53434F50", dat == RV_MAGIC);
                ps_read(7'd59, dat);
                check("idx59 RV_WORDS = 72（读 IROM 头字）", dat == 32'd72);
                ps_read(7'd20, dat);
                check("idx20 DP_ID = 0x44503031", dat == DP_ID);
            end

            /* --- 9) 发布后 CPU 回到 loop：心跳 idx56 必须还在涨 --- */
            ps_read(7'd56, hb0);
            repeat (400) @(posedge clk);
            ps_read(7'd56, hb1);
            $display("       heartbeat idx56: %0d -> %0d", hb0, hb1);
            check("idx56 心跳在推进（CPU 回到 loop）", hb1 > hb0);

            /* --- 10) PS 应答：写 idx19.bit1 清 done（重新武装） --- */
            ps_write(7'd19, 32'h2);
            repeat (4) @(posedge clk);
            ps_read(7'd18, st);
            check("PS 写 idx19.bit1 清掉 done（重新武装）", st[1] === 1'b0);
        end
    endtask

    /* =========================================================================
     * 参考结果：sim/deep_env_ref.hex（5120 字，向量主序）
     * ====================================================================== */
    logic [31:0] ref_words [0:N_REF-1];
    integer ref_n;
    integer n;
    initial begin
        for (n = 0; n < N_REF; n = n + 1) ref_words[n] = 32'hxxxx_xxxx;
        $readmemh("sim/deep_env_ref.hex", ref_words);
        ref_n = 0;
        while ((ref_n < N_REF) && (ref_words[ref_n] !== 32'hxxxx_xxxx))
            ref_n = ref_n + 1;
    end

    /* =========================================================================
     * 主流程
     * ====================================================================== */
    integer i;
    integer vi;
    logic [31:0] v;

    initial begin
        /* IROM 的 72 字以后没被 $readmemh 初始化（真 BRAM 上电是 0，仿真里是 X）。
         * 先清零再写头字/descriptor 的安全值：CPU 在 reset 释放到 HOLD 之间会跑
         * 几拍，descriptor 里的 seq=0 与 s9=0 相等 ⇒ 它只会原地 loop。 */
        for (i = IMAGE_WORDS; i < IROM_WORDS; i = i + 1)
            u_board.irom_inst.mem[i] = 32'h0;
        u_board.irom_inst.mem[HDR_WORD] = {16'hA55A, 16'd72};   // IMAGE_WORDS = 72
        for (i = 0; i < 4; i = i + 1)
            u_board.irom_inst.mem[DESC_WORD + i] = 32'h0;

        rstn = 1'b0;
        repeat (20) @(posedge clk);
        rstn = 1'b1;
        $display("== tb_rv_deep_prog: real CPU executes sim/prog_deep.hex, %0d vectors ==",
                 N_VEC);
        check("sim/deep_env_ref.hex 载入 5120 字", ref_n == N_REF);

        /* 第一次 HOLD + 经 PS 窗口写 IROM 头字（后续每轮由 run_vector 重写 desc） */
        ps_write(7'd62, 32'h4);
        repeat (4) @(posedge clk);
        win_word(14'd16368, {16'hA55A, 16'd72});
        repeat (2) @(posedge clk);
        ps_read(7'd60, v);
        check("IROM 头字 {A55A,72} 经 PS 窗口写入", v == {16'hA55A, 16'd72});

        for (vi = 0; vi < N_VEC; vi = vi + 1)
            run_vector(vi);

        $display("");
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        if (fail_cnt != 0) begin
            $display("FAIL %0d", fail_cnt);
            $fatal(1, "tb_rv_deep_prog FAIL");
        end
        $display("PASS %0d", pass_cnt);
        $finish;
    end

    /* 兜底超时：报最后现场，别让 CI 挂死 */
    initial begin
        #(TMO_NS);
        $display("[FAIL] timeout: %0d ns 仿真时间用完", TMO_NS);
        $display("       rv_deep done=%0b valid=%0b addr=0x%0x",
                 u_dut.done_r, u_dut.valid_r, u_dut.addr_r);
        $display("       res_wptr=%0d res_len=%0d reads=%0d", res_wptr, res_len, n_reads);
        fail_cnt = fail_cnt + 1;
        $display("== RESULT: %0d pass / %0d fail ==", pass_cnt, fail_cnt);
        $finish;
    end

endmodule
