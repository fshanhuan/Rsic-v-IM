`timescale 1ns / 1ps
/* =============================================================================
 * sim/tb_deep_mem.sv — W4 自检台：131072 点环形深存储 + 真预触发 + 回读窗口
 * -----------------------------------------------------------------------------
 * 被测：`board/deep_mem.sv`（**只例化它**，没有采样器、没有 rec_mmio）
 *
 * 为什么必须有这一条：深存储这一类设计最容易坏的地方**全都不会报错**：
 *   · 触发后的计数差一个 ⇒ 记录区整体偏移 1 点，波形看着"就是有点不对"；
 *   · 冻结没真的停写 ⇒ 回读到的"触发前历史"其实已经被后来的样本覆盖；
 *   · 回读基址算成 trig_ptr 而不是 trig_ptr-pre ⇒ 前 pre 个点读到的是
 *     触发**之后**的数据（自洽、长度也对，肉眼看不出来）；
 *   · pre+post 越界没钳 ⇒ 回读地址绕出记录区，读到别人写的垃圾；
 *   · 环形回绕时用绝对地址而不是 2^17 回绕 ⇒ 跨 0 地址那一段全错。
 * 所以这里逐条钉死（对应题面 1..7）：
 *   1) 自由写 1000 个：wptr 前进、done=0；
 *   2) arm + 写 100 + trig + 写 8 + post=8 ⇒ 冻结；depth=pre+post；
 *      回读 [trig_ptr-pre, trig_ptr+post) 与写入序列**逐点相等**；
 *   3) 冻结后再写 1000 个 ⇒ done 仍 1、wptr 不动、回读内容不变（不覆盖）；
 *   4) pre+post > 131072 ⇒ cfg_err=1、post 被钳（正好收满 131072-pre 个就冻结，
 *      不越界、不死锁）；
 *   5) 环形回绕：写 131072+20 个后触发，记录区跨过物理 0 地址，
 *      回读 80 点全部正确；
 *   6) abort/clear 之后能重新 arm（wptr 恢复前进、能再次冻结）；含 pre=0 用例
 *      （记录区从 trig_ptr 开始）；
 *   7) 复位后 done/armed/cfg_err 全 0。
 *
 * 观察方式：`wptr` / `rec_base` / `post_l` 用**层次引用**直接看（这是 tb，不是
 * RTL）；回读一律走 DUT 的 rd_addr/rd_en/rd_data 端口，按"写地址、下一拍读数据"
 * 的契约取数 —— 与 PS 侧（写 idx68、读 idx69）逐拍同义。
 *
 * 编译/运行（仓库根目录）：
 *   iverilog -g2012 -o %TEMP%\w4\tb.vvp -s tb_deep_mem sim\tb_deep_mem.sv board\deep_mem.sv
 *   vvp %TEMP%\w4\tb.vvp
 * 最后一行固定为 `== RESULT: n pass / 0 fail ==`（scripts/offline_gate.ps1 判它）。
 * ============================================================================= */
module tb_deep_mem;

    localparam int WORDS = 131072;      // 2^17

    /* ------------------------------ 时钟 / 复位 ------------------------------ */
    logic clk = 1'b0;
    always #5 clk = ~clk;               // 10 ns 周期（拍数才是判据）
    logic rst = 1'b1;

    /* ------------------------------ DUT 端口 ------------------------------ */
    logic        wr_en;
    logic [15:0] wr_data;
    logic        arm, abort, trig;
    logic [16:0] pre, post;
    logic [16:0] rd_addr;
    logic        rd_en;
    logic [15:0] rd_data;
    logic        done, armed, cfg_err;
    logic [16:0] trig_ptr, depth;

    deep_mem #(.AW (17)) dut (
        .clk      (clk),
        .rst      (rst),
        .wr_en    (wr_en),
        .wr_data  (wr_data),
        .arm      (arm),
        .abort    (abort),
        .trig     (trig),
        .pre      (pre),
        .post     (post),
        .rd_addr  (rd_addr),
        .rd_en    (rd_en),
        .rd_data  (rd_data),
        .done     (done),
        .armed    (armed),
        .cfg_err  (cfg_err),
        .trig_ptr (trig_ptr),
        .depth    (depth)
    );

    /* ------------------------------ 判据 / 记账 ------------------------------ */
    integer pass_n;
    integer fail_n;
    logic   finished;                   // 主流程跑完（给总看门狗用）
    integer total_writes;               // 自上一次复位起**真正落地**的写次数
    integer i;
    logic   ok;
    logic [15:0] rd;
    logic [15:0] exp16;
    logic [15:0] snap [0:23];           // 用例 2 回读到的 24 个字（用例 3 比对）
    logic [16:0] w0;                    // 临时：wptr 快照（17 位，与 wptr 同宽）
    logic [15:0] v_a, v_b;              // 临时：读数据打一拍的判据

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

    /* 一拍写：negedge 驱动、posedge 被 DUT 采到，正好一个样本 */
    task automatic do_wr(input logic [15:0] d);
        begin
            @(negedge clk); wr_en = 1'b1; wr_data = d;
            @(negedge clk); wr_en = 1'b0;
            total_writes = total_writes + 1;
        end
    endtask

    task automatic do_arm;
        begin
            @(negedge clk); arm = 1'b1;
            @(negedge clk); arm = 1'b0;
        end
    endtask

    task automatic do_abort;
        begin
            @(negedge clk); abort = 1'b1;
            @(negedge clk); abort = 1'b0;
        end
    endtask

    task automatic do_trig;
        begin
            @(negedge clk); trig = 1'b1;
            @(negedge clk); trig = 1'b0;
        end
    endtask

    /* 读一个点：rd_en 那一拍给地址，**下一拍**取数据（与 sync_mem_dp 的读契约一致）
     * 这里还顺手钉住"1 拍延迟"本身：rd_data 只能在 rd_en 之后的那一拍变。 */
    task automatic do_rd(input logic [16:0] a, output logic [15:0] d);
        begin
            @(negedge clk); rd_addr = a; rd_en = 1'b1;
            @(negedge clk); rd_en = 1'b0; d = rd_data;
        end
    endtask

    task automatic do_reset;
        begin
            rst   = 1'b1;
            wr_en = 1'b0; arm = 1'b0; abort = 1'b0; trig = 1'b0; rd_en = 1'b0;
            repeat (4) @(posedge clk);
            rst = 1'b0;
            total_writes = 0;
            repeat (2) @(posedge clk);
        end
    endtask

    /* 回绕用例的"可预测数据"：只看 n 的低 16 位（n 是自复位起的写序号） */
    function automatic logic [15:0] data_of(input integer n);
        data_of = 16'hA000 ^ (n & 32'h0000_FFFF);
    endfunction

    /* 物理地址 addr 上最后一次写入的序号：总共写了 total 个（序号 0..total-1），
     * 环长 131072 ⇒ 最多回看一圈。 */
    function automatic integer last_n(input integer addr, input integer total);
        integer nn;
        begin
            nn = addr;
            while ((nn + WORDS) <= (total - 1)) nn = nn + WORDS;
            last_n = nn;
        end
    endfunction

    /* ------------------------------ 主流程 ------------------------------ */
    initial begin
        pass_n       = 0;
        fail_n       = 0;
        finished     = 1'b0;
        total_writes = 0;

        wr_en = 1'b0; wr_data = 16'd0;
        arm = 1'b0; abort = 1'b0; trig = 1'b0;
        pre = 17'd0; post = 17'd0;
        rd_addr = 17'd0; rd_en = 1'b0;

        repeat (8) @(posedge clk);
        rst <= 1'b0;
        repeat (4) @(posedge clk);

        $display("=== tb_deep_mem: 131072 点环形深存储 + 真预触发（board/deep_mem.sv） ===");

        /* ---------- 7) 复位后 done/armed/cfg_err 全 0（先查复位态） ---------- */
        check("复位后 done=0",   (done    === 1'b0));
        check("复位后 armed=0",  (armed   === 1'b0));
        check("复位后 cfg_err=0",(cfg_err === 1'b0));
        check("复位后 wptr=0",   (dut.wptr === 17'd0));
        check("复位后 depth=0",  (depth   === 17'd0));

        /* ---------- 1) 自由写 1000 个：wptr 前进、done=0 ---------- */
        for (i = 0; i < 1000; i = i + 1) do_wr(16'h1000 + i);
        check($sformatf("自由写 1000 个后 wptr=1000（实测 %0d）", dut.wptr),
              (dut.wptr === 17'd1000));
        check("自由写期间 done=0（没 arm 也能录，预触发样本就是这么攒的）",
              (done === 1'b0));
        check("自由写期间 armed=0（还没 arm）", (armed === 1'b0));
        check("自由写期间 depth=0（还没 arm）", (depth === 17'd0));

        /* ---------- 2) arm + 100 + trig + 8（post=8）⇒ 冻结 ---------- */
        pre  = 17'd16;
        post = 17'd8;
        do_arm();
        check("arm 后 armed=1 / done=0", ((armed === 1'b1) && (done === 1'b0)));
        check($sformatf("arm 后 depth = pre+post = %0d（实测 %0d）", 24, depth),
              (depth === 17'd24));
        check("arm 后 cfg_err=0", (cfg_err === 1'b0));

        for (i = 0; i < 100; i = i + 1) do_wr(16'h1000 + i);
        check("trig 之前仍在记录（done=0）", (done === 1'b0));
        check($sformatf("trig 前 wptr = 1100（实测 %0d）", dut.wptr),
              (dut.wptr === 17'd1100));

        do_trig();
        check("trig 后 done=0（还要再收满 post=8 个）", (done === 1'b0));
        check($sformatf("trig_ptr = 1100（实测 %0d）", trig_ptr),
              (trig_ptr === 17'd1100));
        check($sformatf("记录区起点 rec_base = trig_ptr-pre = 1084（实测 %0d）", dut.rec_base),
              (dut.rec_base === 17'd1084));

        for (i = 0; i < 7; i = i + 1) do_wr(16'h2000 + i);
        check("写满 post-1 = 7 个后仍未冻结（差一个就不许冻结）", (done === 1'b0));
        do_wr(16'h2000 + 16'd7);
        check("写满 post = 8 个后冻结（done=1）", (done === 1'b1));
        check("冻结后 armed=0", (armed === 1'b0));
        check($sformatf("冻结后 wptr 停在 1108（实测 %0d）", dut.wptr),
              (dut.wptr === 17'd1108));
        check($sformatf("冻结后 depth = 24（实测 %0d）", depth), (depth === 17'd24));

        ok = 1'b1;
        for (i = 0; i < 24; i = i + 1) begin
            do_rd(i, rd);
            /* 记录区 = [1084, 1108)：前 16 个是 s84..s99（0x1000+84+i），
             * 后 8 个是触发后写的 0x2000+j。 */
            exp16 = (i < 16) ? (16'h1000 + (84 + i)) : (16'h2000 + (i - 16));
            snap[i] = rd;
            if (rd !== exp16) begin
                ok = 1'b0;
                $display("       [k=%0d] 读到 %04h，应为 %04h", i, rd, exp16);
            end
        end
        check("回读 [trig_ptr-pre, trig_ptr+post) 共 24 点与写入序列逐点相等", ok);

        /* ---- 读口契约：rd_data 必须**打一拍**（不是组合读 BRAM）----
         * PS 侧是"写 idx68 的同一拍把 mem[addr] 打进读寄存器、下一拍读 idx69"，
         * 若这里退化成组合读，别的时序组合下会读到上一拍的地址。 */
        @(negedge clk); rd_addr = 17'd0; rd_en = 1'b1;
        @(negedge clk); rd_en = 1'b0; v_a = rd_data;
        @(negedge clk); rd_addr = 17'd1; rd_en = 1'b1;
        check($sformatf("读数据打一拍：rd_en 当拍 rd_data 仍是上一个地址的值（%04h）", v_a),
              (rd_data === v_a));
        @(negedge clk); rd_en = 1'b0; v_b = rd_data;
        check($sformatf("读数据打一拍：下一拍才变成新地址的值（%04h → %04h）", v_a, v_b),
              (v_a !== v_b));

        /* ---------- 3) 冻结后再写 1000 个：done 仍 1、内容不变（不覆盖） ---------- */
        for (i = 0; i < 1000; i = i + 1) do_wr(16'hDEAD);
        check("冻结后再写 1000 个：done 仍为 1", (done === 1'b1));
        check($sformatf("冻结后再写 1000 个：wptr 仍是 1108（实测 %0d）", dut.wptr),
              (dut.wptr === 17'd1108));
        ok = 1'b1;
        for (i = 0; i < 24; i = i + 1) begin
            do_rd(i, rd);
            if (rd !== snap[i]) begin
                ok = 1'b0;
                $display("       [k=%0d] 读到 %04h，冻结时是 %04h", i, rd, snap[i]);
            end
        end
        check("冻结后再写 1000 个：回读 24 点内容一个都没变（不覆盖）", ok);

        /* ---------- 4) pre+post > 131072 ⇒ cfg_err + 钳 post ---------- */
        do_reset();
        pre  = 17'd130072;                  // pre = 131072 - 1000
        post = 17'd2000;                    // 2000 > 131072-pre = 1000 ⇒ 越界
        do_arm();
        check("pre+post = 132072 > 131072 ⇒ cfg_err=1", (cfg_err === 1'b1));
        check($sformatf("post 被钳到 131072-pre = 1000（实测 %0d）", dut.post_l),
              (dut.post_l === 17'd1000));
        check($sformatf("depth = pre+post_eff = 131072（17 位字段回绕读 0，实测 %0d）", depth),
              (depth === 17'd0));

        for (i = 0; i < 100; i = i + 1) do_wr(16'h3000 + i);   // 0..99
        do_trig();
        check($sformatf("满环用例 trig_ptr = 100（实测 %0d）", trig_ptr),
              (trig_ptr === 17'd100));
        check($sformatf("满环用例 rec_base = 100-130072 = 1100（实测 %0d）", dut.rec_base),
              (dut.rec_base === 17'd1100));
        for (i = 0; i < 999; i = i + 1) do_wr(16'h4000 + i);
        check("钳位后写 999 个（< post_eff=1000）仍未冻结", (done === 1'b0));
        do_wr(16'h4000 + 16'd999);
        check("钳位后正好写满 1000 个就冻结（用钳后的 post，不是原始 2000）",
              (done === 1'b1));
        check($sformatf("钳位用例：冻结后 wptr = 1100（实测 %0d）", dut.wptr),
              (dut.wptr === 17'd1100));
        /* 满环 131072 点：post 区落在记录区**尾部**（k = pre .. pre+999）。
         * 这两点同时验证"钳位真的生效"和"回读地址跨过 2^17 回绕"。 */
        do_rd(17'd130072, rd);
        check($sformatf("满环用例：k=pre=130072 → 第 1 个 post 样本（读到 %04h）", rd),
              (rd === 16'h4000));
        do_rd(17'd131071, rd);
        check($sformatf("满环用例：k=131071 → 最后 1 个 post 样本（读到 %04h）", rd),
              (rd === 16'h4000 + 16'd999));

        /* ---------- 6) abort/clear 之后能重新 arm（含 pre=0） ---------- */
        do_reset();
        pre  = 17'd0;
        post = 17'd4;
        do_arm();
        for (i = 0; i < 10; i = i + 1) do_wr(16'h5000 + i);
        do_trig();
        check($sformatf("pre=0：trig_ptr = 10（记录区从 trig_ptr 开始，实测 %0d）", trig_ptr),
              (trig_ptr === 17'd10));
        for (i = 0; i < 4; i = i + 1) do_wr(16'h6000 + i);
        check("pre=0 + post=4 ⇒ 冻结", (done === 1'b1));
        check($sformatf("pre=0 + post=4 ⇒ depth = 4（实测 %0d）", depth),
              (depth === 17'd4));
        ok = 1'b1;
        for (i = 0; i < 4; i = i + 1) begin
            do_rd(i, rd);
            if (rd !== (16'h6000 + i)) begin
                ok = 1'b0;
                $display("       [k=%0d] 读到 %04h，应为 %04h", i, rd, 16'h6000 + i);
            end
        end
        check("pre=0：回读 4 点 = 触发后写的 4 个样本（不多读 pre 个）", ok);

        do_abort();
        check("abort 后 done=0 / armed=0 / depth=0",
              ((done === 1'b0) && (armed === 1'b0) && (depth === 17'd0)));
        w0 = dut.wptr;
        for (i = 0; i < 5; i = i + 1) do_wr(16'h7000 + i);
        check("abort 后写指针恢复前进（不再冻结）",
              (dut.wptr === (w0 + 17'd5)));

        do_arm();
        check("abort 后重新 arm：armed=1 / done=0",
              ((armed === 1'b1) && (done === 1'b0)));
        for (i = 0; i < 6; i = i + 1) do_wr(16'h8000 + i);
        do_trig();
        for (i = 0; i < 4; i = i + 1) do_wr(16'h9000 + i);
        check("重新 arm 后能再次冻结（done=1）", (done === 1'b1));
        ok = 1'b1;
        for (i = 0; i < 4; i = i + 1) begin
            do_rd(i, rd);
            if (rd !== (16'h9000 + i)) begin
                ok = 1'b0;
                $display("       [k=%0d] 读到 %04h，应为 %04h", i, rd, 16'h9000 + i);
            end
        end
        check("重新 arm 后回读 4 点正确", ok);

        /* ---------- 5) 环形回绕：写 131072+20 个后触发，记录区跨物理 0 地址 ---------- */
        do_reset();
        pre  = 17'd64;
        post = 17'd16;
        do_arm();
        for (i = 0; i < WORDS + 20; i = i + 1) do_wr(data_of(i));
        check($sformatf("回绕用例：trig 前 wptr = 20（实测 %0d）", dut.wptr),
              (dut.wptr === 17'd20));
        do_trig();
        check($sformatf("回绕用例：trig_ptr = 20（实测 %0d）", trig_ptr),
              (trig_ptr === 17'd20));
        for (i = 0; i < 16; i = i + 1) do_wr(data_of(WORDS + 20 + i));
        check("回绕用例：写满 post=16 后冻结", (done === 1'b1));
        check($sformatf("回绕用例：depth = 80（实测 %0d）", depth), (depth === 17'd80));
        check($sformatf("回绕用例：rec_base = 20-64 = 131028（实测 %0d）", dut.rec_base),
              (dut.rec_base === 17'd131028));
        check("回绕用例：记录区确实跨过物理 0 地址（rec_base+depth > 131072）",
              (({1'b0, dut.rec_base} + {1'b0, depth}) > 18'd131072));

        ok = 1'b1;
        for (i = 0; i < 80; i = i + 1) begin
            do_rd(i, rd);
            exp16 = data_of(last_n(({1'b0, dut.rec_base} + i) % WORDS, total_writes));
            if (rd !== exp16) begin
                ok = 1'b0;
                $display("       [k=%0d addr=%0d] 读到 %04h，应为 %04h",
                         i, ({1'b0, dut.rec_base} + i) % WORDS, rd, exp16);
            end
        end
        check("回绕用例：跨 0 地址的 80 点回读全部与写入序列一致", ok);

        /* ------------------------------ 收尾 ------------------------------ */
        $display("-------------------------------------------------------------");
        $display(" 写次数=%0d  trig_ptr=%0d  depth=%0d  cfg_err=%0d",
                 total_writes, trig_ptr, depth, cfg_err);
        $display("== RESULT: %0d pass / %0d fail ==", pass_n, fail_n);
        finished = 1'b1;
        $finish;
    end

    /* 总看门狗：主流程若被卡住（例如冻结条件写错导致永远等不到 done），
     * 也要给出 RESULT 行，否则门禁只看到超时、看不到是哪条坏了。 */
    initial begin
        #30_000_000;
        if (!finished) begin
            $display("[FAIL] 总看门狗超时（30 ms 仿真时间）");
            $display("== RESULT: %0d pass / %0d fail ==", pass_n, fail_n + 1);
            $finish;
        end
    end

endmodule
