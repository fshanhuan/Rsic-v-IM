`timescale 1ns / 1ps
/* =============================================================================
 * sim/tb_period.sv — W3 自检台：采样节拍 `period` 真的是运行时的吗？
 * -----------------------------------------------------------------------------
 * 被测：`board/xadc_sampler.sv`（ACQ_EN=1，TRIG_GATE/BLK_EN/CFG_EN=0 ⇒ 只测节拍）
 *
 * 为什么必须有这一条：W3 把"每个采样节拍多少拍"从编译期常量 `PERIOD` 改成了
 * 运行时端口 `period`（板级来自 `rec_mmio idx64 SAMPLE_PERIOD`）。这类改动最坏的
 * 失败模式不是"报错"，而是**静默**：
 *   · 节拍计数器用 `ph == period-1` ⇒ period 在计数中途变小时 ph 已经越过终点，
 *     要等 16 位绕回（65536 拍）才再 tick —— 板上表现就是"写完 104 后采样停住"，
 *     看起来像死锁，实际是等一圈；
 *   · period 写成 0 ⇒ 若没钳位，"period-1" 变成 0xFFFF，同样要等一整圈；
 *   · 改 period 时如果顺手把 FIFO/帧状态动了 ⇒ 指针/帧计数错乱，波形整体错位，
 *     而 CRC 自洽、长度也对（真板上极难发现）。
 * 所以这里逐条钉死：
 *   1) period=312 跑一段，sample_stb 间隔 ≈ 312（允许 ±2）；
 *   2) 写 period=104，间隔必须变成 ≈ 104（±2）——3 倍速的判据；
 *   3) **运行中**把 312 改成 104：不许溢出、不许死锁、sample_cnt 单调 +1，
 *      FIFO level 不跳变（本台持续排空 ⇒ level 只能是 0/1）；
 *   4) period=0 与 period=0xFFFF 必须被钳住（8 / 4095）：不死锁、不产生 0 间隔；
 *   5) 改回 312 后必须恢复 —— 证明变化是"自然继续"而不是靠某次复位。
 *
 * 观察方式：tb 自己数 `clk` 拍。`sample_stb` 是采样器的 `cap_now`（S_CAP 拍），
 * 恒定 period 时两次 stb 之间**正好** period 拍（DRP 的 4 拍固定延迟前后抵消）。
 *
 * 编译/运行（仓库根目录）：
 *   iverilog -g2012 -o %TEMP%\tb_period.vvp sim\tb_period.sv board\xadc_sampler.sv
 *   vvp %TEMP%\tb_period.vvp
 * 最后一行固定为 `== RESULT: n pass / 0 fail ==`（scripts/offline_gate.ps1 判它）。
 * ============================================================================= */
module tb_period;

    /* 板级参数：board_top_ps_rec 传的就是这一对 ⇒ PERIOD_DEF = 312。
     * 本台显式驱动 period 端口，PERIOD_DEF 只用于"算错了会有多大偏差"的对照。 */
    localparam int CLK_HZ  = 36_111_000;
    localparam int POLL_HZ = 115_740;
    localparam int PERIOD_DEF = CLK_HZ / POLL_HZ;   // 312

    /* 判据常量 */
    localparam int P_TRI = 312;     // 三通道序列（4 × 3 × 26）
    localparam int P_ONE = 104;     // 单通道序列（4 × 1 × 26）
    localparam int P_MIN = 8;       // 合法下限（钳位目标）
    localparam int P_MAX = 4095;    // 合法上限（钳位目标）
    localparam int TOL   = 2;       // 允许 ±2 拍（题面口径）

    /* ------------------------------ 时钟 / 复位 ------------------------------ */
    logic clk = 1'b0;
    always #5 clk = ~clk;           // 10 ns 周期（拍数才是判据，频率无所谓）
    logic rst = 1'b1;

    /* ------------------------------ DUT 端口 ------------------------------ */
    logic        en;
    logic [15:0] period;
    logic [6:0]  ch0, ch1;
    logic        ch1_en;

    logic [6:0]  daddr;
    logic        den, dwe;
    logic [15:0] di, do_;
    logic        drdy;

    logic [6:0]  cfg_addr;
    logic [15:0] cfg_data;
    logic        cfg_req, cfg_busy, cfg_done;

    logic        rd_en, clr_ovf;
    logic [15:0] rd_data;
    logic [10:0] level;
    logic        full, overflow;
    logic [31:0] sample_cnt;
    logic [15:0] last_data;
    logic        sample_stb;

    logic        run;
    logic [8:0]  rate_div;
    logic [10:0] frame_ns;
    logic        acq_reset;
    logic        trig_en, trig_fired;
    logic        blk;
    logic        frame_stb;
    logic [15:0] frame_cnt;
    logic [10:0] frame_pos;

    /* 本台**持续排空** FIFO（与固件 fifo_drain 同语义）：level 只能是 0/1，
     * 于是"溢出"与"指针跳变"都能被 level/overflow 直接看出来。 */
    assign rd_en = (level != 11'd0);

    xadc_sampler #(
        .CLK_HZ    (CLK_HZ),
        .POLL_HZ   (POLL_HZ),
        .FIFO_AW   (10),
        .ACQ_EN    (1'b1),
        .TRIG_GATE (1'b0),
        .BLK_EN    (1'b0),
        .CFG_EN    (1'b0)
    ) dut (
        .clk (clk), .rst (rst),
        .en  (en), .period (period),
        .ch0 (ch0), .ch1 (ch1), .ch1_en (ch1_en),

        .daddr (daddr), .den (den), .dwe (dwe), .di (di),
        .do_ (do_), .drdy (drdy),

        .cfg_addr (cfg_addr), .cfg_data (cfg_data), .cfg_req (cfg_req),
        .cfg_busy (cfg_busy), .cfg_done (cfg_done),

        .rd_en (rd_en), .clr_ovf (clr_ovf),
        .rd_data (rd_data), .level (level), .full (full),
        .overflow (overflow), .sample_cnt (sample_cnt),
        .last_data (last_data), .sample_stb (sample_stb),

        .run (run), .rate_div (rate_div), .frame_ns (frame_ns),
        .acq_reset (acq_reset),
        .trig_en (trig_en), .trig_fired (trig_fired),
        .blk (blk),
        .frame_stb (frame_stb), .frame_cnt (frame_cnt), .frame_pos (frame_pos)
    );

    /* ------------------------------ DRP 从机模型 ------------------------------
     * 和真 XADC 同量级：den 之后 2 拍给 drdy，do_ 是"通道号 + 计数"的可预测码。
     * 采样器不看码值（只数拍），所以给什么都行，给个递增值便于肉眼确认"还在转"。
     * ---------------------------------------------------------------------- */
    logic [1:0]  drp_dly;
    logic [15:0] conv_n;

    always @(posedge clk) begin
        if (rst) begin
            drp_dly  <= 2'd0;
            drdy     <= 1'b0;
            do_      <= 16'h0000;
            conv_n   <= 16'd0;
        end else begin
            drp_dly <= {drp_dly[0], den};
            drdy    <= drp_dly[1];          // den 后 2 拍
            if (drdy) begin
                conv_n <= conv_n + 16'd1;
                do_    <= {daddr, 9'h000} + conv_n;
            end
        end
    end

    /* ------------------------------ 计数器 / 判据 ------------------------------ */
    integer pass_n;
    integer fail_n;
    logic [31:0] cyc;            // 拍计数（判据的单位）
    integer stb_cnt;             // sample_stb 的累计个数
    logic [31:0] prev_cyc;
    logic   have_prev;
    logic   stb_q;               // 上一拍有过 sample_stb（ADC_CNT 的增量晚一拍落地）
    logic [31:0] cnt_at_stb;
    logic [31:0] last_delta;     // 最近一次 stb 的**拍间隔**
                                 // ★ 必须是 32 位：用 16 位算间隔时，"绕一圈"的 65640 拍
                                 //   会截成 65640 mod 65536 = 104 拍，正好伪装成"正常"——
                                 //   这条 tb 的存在意义就是抓那个绕圈，绝不能自己把它吃掉。
    logic [15:0] last_cnt_delta; // 同一次 stb 之间 ADC_CNT 的增量（应恒为 1）
    logic [31:0] cnt_q;
    logic [31:0] cnt_delta;
    integer ovf_seen;            // overflow 被误置的拍数（必须是 0）
    integer lvl_seen;            // level > 1 的拍数（必须是 0）
    integer cnt_bad;             // sample_cnt 不是"原地或 +1"的拍数（必须是 0）
    integer full_seen;           // full=1 的拍数（持续排空时必须是 0）
    logic   done;                // 主流程结束标志（给看门狗用）

    /* 每个 sample_stb：记间隔、记 ADC_CNT 增量，并检查单调性/单位步进 */
    always @(posedge clk) begin
        if (rst) begin
            cyc            <= 32'd0;
            stb_cnt        <= 0;
            prev_cyc       <= 32'd0;
            have_prev      <= 1'b0;
            stb_q          <= 1'b0;
            cnt_at_stb     <= 32'd0;
            last_delta     <= 32'd0;
            last_cnt_delta <= 16'd0;
            cnt_q          <= 32'd0;
            ovf_seen       <= 0;
            lvl_seen       <= 0;
            cnt_bad        <= 0;
            full_seen      <= 0;
        end else begin
            cyc <= cyc + 32'd1;

            /* ADC_CNT 语义：每次转换 +1 ⇒ 只能是"不变"或"+1"，绝不回退/跳变 */
            cnt_delta = sample_cnt - cnt_q;
            if (!((cnt_delta == 32'd0) || (cnt_delta == 32'd1))) cnt_bad <= cnt_bad + 1;

            if (sample_stb) begin
                if (have_prev) last_delta <= cyc - prev_cyc;
                prev_cyc  <= cyc;
                have_prev <= 1'b1;
                stb_cnt   <= stb_cnt + 1;
                /* ★ ADC_CNT 在 sample_stb **那一拍之后**才 +1（cap_now 进 FIFO 块
                 * 的 same-edge 逻辑），所以增量要晚一拍取，否则永远量到 0。 */
                cnt_at_stb <= sample_cnt;
                stb_q      <= 1'b1;
            end else begin
                stb_q <= 1'b0;
            end
            if (stb_q) last_cnt_delta <= (sample_cnt - cnt_at_stb);

            if (overflow === 1'b1) ovf_seen <= ovf_seen + 1;
            if (level > 11'd1)     lvl_seen <= lvl_seen + 1;
            if (full === 1'b1)     full_seen <= full_seen + 1;

            cnt_q <= sample_cnt;
        end
    end

    task automatic check(input string what, input bit ok);
        begin
            if (ok) begin
                pass_n = pass_n + 1;
                $display("[ ok ] %s", what);
            end else begin
                fail_n = fail_n + 1;
                $display("[FAIL] %s", what);
            end
        end
    endtask

    /* 等 n 个新的 sample_stb；带 300k 拍看门狗 ⇒ 死锁会被判 FAIL 而不是挂住 */
    task automatic wait_stb(input integer n);
        integer target;
        integer guard;
        begin
            target = stb_cnt + n;
            guard  = 0;
            while ((stb_cnt < target) && (guard < 300000)) begin
                @(posedge clk);
                guard = guard + 1;
            end
            if (stb_cnt < target) begin
                check($sformatf("死锁检查：等 %0d 个 sample_stb 超时", n), 1'b0);
                done = 1'b1;
                finish_up();
            end
            repeat (2) @(posedge clk);      // 让 last_delta 落定
        end
    endtask

    function automatic bit near(input integer got, input integer want);
        near = (got >= (want - TOL)) && (got <= (want + TOL));
    endfunction

    task automatic finish_up;
        begin
            /* 全局不变量（整段仿真的累计值） */
            check("overflow 从未被置起（正常排空 + 节拍可变）", ovf_seen == 0);
            check("FIFO level 从未 > 1（指针/计数不跳变）", lvl_seen == 0);
            check("full 从未为 1", full_seen == 0);
            check("sample_cnt 单调 +1（ADC_CNT 语义不变）", cnt_bad == 0);
            check("ADC_CNT 总增量 == sample_stb 总个数", sample_cnt == stb_cnt);
            $display("-------------------------------------------------------------");
            $display(" stb=%0d  runs=%0d cyc  ADC_CNT=%0d", stb_cnt, cyc, sample_cnt);
            $display("== RESULT: %0d pass / %0d fail ==", pass_n, fail_n);
            $finish;
        end
    endtask

    /* ------------------------------ 主流程 ------------------------------ */
    initial begin
        pass_n = 0;
        fail_n = 0;
        done   = 1'b0;

        /* 复位 + 静态配置（只跑节拍：不触发、不块门控、不抽点、满速写 FIFO） */
        rst       = 1'b1;
        en        = 1'b1;
        period    = P_TRI;
        ch0       = 7'h1B;
        ch1       = 7'h16;
        ch1_en    = 1'b0;
        cfg_addr  = 7'd0;
        cfg_data  = 16'd0;
        cfg_req   = 1'b0;
        clr_ovf   = 1'b0;
        run       = 1'b1;
        rate_div  = 9'd1;
        frame_ns  = 11'd1024;
        acq_reset = 1'b0;
        trig_en   = 1'b0;
        trig_fired= 1'b0;
        blk       = 1'b0;

        repeat (8) @(posedge clk);
        rst <= 1'b0;
        repeat (4) @(posedge clk);

        $display("=== tb_period: period 运行时自检（xadc_sampler, ACQ_EN=1） ===");
        $display("    fclk 参数 %0d Hz / POLL_HZ %0d ⇒ PERIOD_DEF = %0d 拍", CLK_HZ, POLL_HZ, PERIOD_DEF);

        /* ---------- 1) period = 312：间隔必须 ≈ 312 ---------- */
        period = P_TRI;
        wait_stb(3);                            // 跳过第一个（相位从复位开始）
        $display(" [p=312] 第 %0d 个 stb 间隔 = %0d 拍", stb_cnt, last_delta);
        check($sformatf("period=312 ⇒ 间隔 ≈312（实测 %0d）", last_delta),
              near(last_delta, P_TRI));
        wait_stb(3);
        $display(" [p=312] 第 %0d 个 stb 间隔 = %0d 拍", stb_cnt, last_delta);
        check($sformatf("period=312 连续 2 次都 ≈312（实测 %0d）", last_delta),
              near(last_delta, P_TRI));
        check("period=312 时 ADC_CNT 每次转换 +1", last_cnt_delta == 16'd1);

        /* ---------- 2) 写成 104：间隔必须立刻变成 ≈104 ---------- */
        @(posedge clk);
        period = P_ONE;
        $display(" [----] 写 period=104（三通道 → 单通道口径）");
        wait_stb(3);
        $display(" [p=104] 第 %0d 个 stb 间隔 = %0d 拍", stb_cnt, last_delta);
        check($sformatf("period=104 ⇒ 间隔 ≈104（实测 %0d，3 倍速）", last_delta),
              near(last_delta, P_ONE));
        wait_stb(3);
        check($sformatf("period=104 连续 2 次都 ≈104（实测 %0d）", last_delta),
              near(last_delta, P_ONE));
        check("period=104 期间没有溢出", ovf_seen == 0);
        check("period=104 期间 FIFO level 不跳变", lvl_seen == 0);

        /* ---------- 3) 运行中 312 → 104：不许溢出/死锁/指针跳变 ---------- */
        period = P_TRI;
        wait_stb(3);
        check($sformatf("回到 312 后间隔 ≈312（实测 %0d）", last_delta),
              near(last_delta, P_TRI));
        /* 在**采样节拍的任意相位**改（不等 tick），模拟固件随手写寄存器 */
        repeat (37) @(posedge clk);
        period = P_ONE;                          // 相位：tick 之后 37 拍（不是整倍数）
        $display(" [----] 运行中（任意相位）312 → 104");
        wait_stb(4);                             // 头 1~2 个可能被旧相位影响
        check($sformatf("运行中改 104 后节拍仍连续（实测 %0d）", last_delta),
              near(last_delta, P_ONE));
        wait_stb(6);
        check($sformatf("运行中改 104 后稳定在 104（实测 %0d）", last_delta),
              near(last_delta, P_ONE));
        check("运行中改 period 期间 overflow 仍为 0", ovf_seen == 0);
        check("运行中改 period 期间 level 未跳变", lvl_seen == 0);
        check("运行中改 period 期间 sample_cnt 仍单调 +1", cnt_bad == 0);
        check("运行中改 period 期间没有出现 full", full_seen == 0);
        check("运行中改 period 期间 frame_pos 仍在界内（0..1023）",
              frame_pos <= 11'd1023);

        /* ---------- 3b) 相位**越过新终点**时改：这才是 `==` 实现会挂的那条 ----------
         * 上面那次改在 tick 之后 37 拍（37 < 104-1），ph 还没越界，`==` 也能过。
         * 这次在 tick 之后 200 拍（200 > 104-1）：用 `==` 的写法要等 ph 数到 65535
         * 再绕回 0 才再 tick（≈65536 拍 ≈ 板上"采样停住"），用 `>=` 则下一拍就落拍。
         * 判据：改完 4 个样本内间隔必须回到 104 —— 绕一圈的实现会量到 ~65000。 */
        period = P_TRI;
        wait_stb(3);
        repeat (200) @(posedge clk);             // 相位 = 200 > 104-1（越过新终点）
        period = P_ONE;
        $display(" [----] 相位 200（>104-1）时 312 → 104：不许绕 65536 拍");
        /* ★ 只看**紧接改动的那个间隔**：用 `==` 的实现会量到 ~65000（等 ph 绕回），
         * 而 4 个样本之后它又会回到 104 —— 所以"等几个样本再看"是抓不到这个 bug 的。 */
        wait_stb(1);
        $display(" [ph=200] 改动后的第一个间隔 = %0d 拍", last_delta);
        check($sformatf("相位越过新终点时改 period 不绕圈（首个间隔 %0d < 312）", last_delta),
              (last_delta > 32'd0) && (last_delta <= 32'd312));
        wait_stb(4);
        check($sformatf("相位越界改 period 后稳定在 104（实测 %0d）", last_delta),
              near(last_delta, P_ONE));
        check("相位越界改 period 期间没有溢出/不跳变", (ovf_seen == 0) && (lvl_seen == 0));

        /* ---------- 4a) period = 0 ⇒ 钳到下限 8 ---------- */
        period = 16'd0;
        $display(" [----] 写 period=0（必须钳到 8）");
        wait_stb(3);
        $display(" [p=0]   第 %0d 个 stb 间隔 = %0d 拍", stb_cnt, last_delta);
        check($sformatf("period=0 ⇒ 钳到 8 拍（实测 %0d，不是 0/不是等一圈）", last_delta),
              near(last_delta, P_MIN));
        wait_stb(2);
        check($sformatf("period=0 不死锁、不产生 0 间隔（实测 %0d）", last_delta),
              (last_delta >= 32'd6) && (last_delta <= 32'd10));

        /* ---------- 4b) period = 0xFFFF ⇒ 钳到上限 4095 ---------- */
        period = 16'hFFFF;
        $display(" [----] 写 period=0xFFFF（必须钳到 4095）");
        wait_stb(3);
        $display(" [p=FFFF] 第 %0d 个 stb 间隔 = %0d 拍", stb_cnt, last_delta);
        check($sformatf("period=0xFFFF ⇒ 钳到 4095 拍（实测 %0d）", last_delta),
              near(last_delta, P_MAX));
        check("period=0xFFFF 期间没有溢出/不跳变", (ovf_seen == 0) && (lvl_seen == 0));

        /* ---------- 5) 改回 312：必须恢复（证明是"自然继续"） ---------- */
        period = P_TRI;
        $display(" [----] 改回 period=312");
        wait_stb(3);
        $display(" [p=312] 第 %0d 个 stb 间隔 = %0d 拍", stb_cnt, last_delta);
        check($sformatf("改回 312 后恢复 ≈312（实测 %0d）", last_delta),
              near(last_delta, P_TRI));

        finish_up();
    end

    /* 总看门狗：主流程若被卡住，也要给出 RESULT 行（否则门禁只看到超时） */
    initial begin
        #50_000_000;
        if (!done) begin
            $display("[FAIL] 总看门狗超时（50 ms 仿真时间）");
            $display("== RESULT: %0d pass / %0d fail ==", pass_n, fail_n + 1);
            $finish;
        end
    end

endmodule
