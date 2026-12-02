`timescale 1ns / 1ps
/* =============================================================================
 * sim/tb_ets_phase.sv — W5A 自检台：`awg_dds` 的相位偏置（等效时间采样第一步）
 * -----------------------------------------------------------------------------
 * 被测：`board/awg_dds.sv`（**只例化它**：没有 rec_mmio、没有采样器、没有 DAC）。
 *
 * 为什么必须有这一条：ETS 的全部价值都压在"相位偏置 == 时间平移"这一条等式上，
 * 而它能坏的方式**都不会报错**：
 *   · 偏置进了相位累加器 ⇒ 频率跟着变，256 步网格不再等间隔（重建出来是一团渐变）；
 *   · 偏置只加在输出码上、不参与查表 ⇒ 波形根本没动，"每步采到新相位"是假的；
 *   · 偏置被截断成 8 位 ⇒ 只能平移 256 个整相位格，小于一格的分辨率全丢；
 *   · 偏置把查表相位推出 0..255 ⇒ 越界读（在 FPGA 上会静默读到别的 BRAM 内容）。
 * 所以这里把任务书的 5 条逐条钉死：
 *
 *   1) `phase_off = 0` 的输出与"没有这个端口"的基线**逐点相同** ——
 *      基线是**写死在下面的 256 点正弦表** `BASE[]`（值照 `sine_q` 的四分之一表 +
 *      镜像抄的一份，与 RTL 无关），比的是 `code` 的**每一个字节**，不是"看起来像"。
 *      三种配置各扫一遍：1/256 整格步长、非整格步长（`0x1234_5678`）、
 *      以及 amp/offset ≠ 单位增益（顺带钉住输出公式没被这次改动碰到）。
 *   2) `phase_off = 2^32/4`（90°）时，输出序列正好是基线**延迟 1/4 周期 = 64 个样本**：
 *      256 点全部对上（允许 ±1 LSB 的表量化误差）；再用"扫全部 256 个候选平移量"
 *      反推出实测平移 = 64 且**唯一**（这就是报告里那个数字的来源）。
 *   3) 8 个等间隔偏置（`k·2^32/8`，k=0..7）在**同一时刻**的输出 = 连续 1/8 周期的
 *      波形采样（每个偏置正好 32 个相位格）；在 ph=0 与 ph=37 两个时刻各测一遍，
 *      免得"ph=0 是特例"。
 *   4) 改 `phase_off` **不改变累加器频率**：逐拍核对 `dut.ph` 的增量恒等于 `inc`
 *      （用 tb 自己的独立累加器对拍，600 拍 × 3 个偏置），再用向上过零间隔
 *      = 256 拍验证波形周期没变。
 *   5) `phase_off = 0xFFFF_FFFF`（≈ -1 LSB 相位）不产生越界/亚稳态/异常输出：
 *      300 点逐点等于"相位减 1"的期望值、每拍 valid=1、全程无 X/Z，并且 ph=0
 *      那一拍取到的是表的**最后一格**（32 位借位回绕，不是越界）。
 *
 *   ★ W5A 第二步（2026-12-01）：`awg_dds` 的查表加了**线性插值**，所以本台的参考模型同步，
 *     期望值 = BASE[p] + ((BASE[p+1]-BASE[p])·frac) >>> 24（frac = ph_out[23:0]）：
 *       · 1b（非整格步长 0x1234_5678）与 5（off=-1 ⇒ frac=0xFFFFFF）的 frac ≠ 0，
 *         期望值必须走插值（1b 以前是"查表值"，现在差 1 个码以内、且逐位可算）；
 *       · 整格步长（INC_1 / OFF_Q / k·2^32/8）的 frac **恒为 0** ⇒ 期望值与插值前
 *         逐位相同。若这些组红了，是插值实现错了，**不许**去改期望值迁就；
 *       · 新增第 6 条专门抓插值本身：亚格扫描逐位等于参考、相邻差 ≤1 码、端点对、
 *         以及锯齿在 p=255 的 `p+1` 必须**回绕到 0**（不是钳位）。
 *     参考数据一律来自本文件写死的 `BASE[]`，**不是**复用 RTL 的函数。
 *
 * 观察方式：`dut.ph` 用**层次引用**直接看（这是 tb，不是 RTL）；`code`/`valid`
 * 一律走端口，在 negedge 采样（RTL 在 posedge 之后更新，code 与 valid 同拍）。
 *
 * ★★ R5-lite（2026-12-02）：`awg_dds` 的输出改成**三级流水**（WNS 门禁逼的，
 *    见 board/awg_dds.sv 文件头）。所以"一个 tick 之后第几拍能看到这个样本"
 *    从 **1 拍变成 3 拍** —— 本台的 `tick_get()` 用 `PIPE_LAT` 跟着改，
 *    **所有期望值一个字节都没动**（相位 → 码值的映射逐位不变，只是晚 2 拍出）。
 *    判据还是 BASE[]/ref_interp()，只是"读的时刻"按流水深度对齐。
 *
 * 编译/运行（仓库根目录）：
 *   iverilog -g2012 -o %TEMP%\w5a\tb.vvp -s tb_ets_phase sim\tb_ets_phase.sv board\awg_dds.sv
 *   vvp %TEMP%\w5a\tb.vvp
 * 最后一行固定为 `== RESULT: n pass / 0 fail ==`（scripts/offline_gate.ps1 判它）。
 * ============================================================================= */
module tb_ets_phase;

    /* ------------------------------ 常量 ------------------------------
     * 相位格 = 2^32/256：`INC_1` 每拍走一格 ⇒ 一个周期正好 256 个样本，
     * 于是"1 个相位格" == "1 个样本"，ETS 的 1/256 步与样本延迟可以直接对着数。 */
    localparam int          NPER    = 256;             // 一个周期的样本数（= 相位格数）
    localparam logic [31:0] INC_1   = 32'h0100_0000;   // 2^32/256：每拍 1/256 周期
    localparam logic [31:0] OFF_E   = 32'h2000_0000;   // 2^32/8   = 45°
    localparam logic [31:0] OFF_Q   = 32'h4000_0000;   // 2^32/4   = 90°
    localparam logic [31:0] OFF_M1  = 32'hFFFF_FFFF;   // -1 LSB 相位（≈ -1/2^32 周期）
    localparam logic [31:0] TUN_ODD = 32'h1234_5678;   // 步长不是 1/256 的整数倍

    /* ★ awg_dds 的输出流水深度（R5-lite）：`sample_tick` 被采到之后**第几拍**
     *   在端口上看到这个样本。1 = 加流水之前；3 = 现在（段1 相位 / 段2 查表+插值 /
     *   段3 amp 标定）。改 board/awg_dds.sv 的段数时**必须**同步改这里。 */
    localparam int          PIPE_LAT = 3;

    /* ------------------------------ 时钟 / 复位 ------------------------------ */
    logic clk = 1'b0;
    always #5 clk = ~clk;               // 10 ns 周期（拍数才是判据）
    logic rst;

    /* ------------------------------ DUT 端口 ------------------------------ */
    logic        en;
    logic [ 1:0] shape;
    logic [ 3:0] div;
    logic [ 7:0] amp, offset, duty;
    logic [31:0] tuning;
    logic [31:0] phase_off;             // ★ W5A 的被测端口
    logic        sample_tick;
    logic [ 7:0] code;
    logic        valid;

    awg_dds dut (
        .clk         (clk),
        .rst         (rst),
        .en          (en),
        .shape       (shape),
        .div         (div),
        .amp         (amp),
        .offset      (offset),
        .duty        (duty),
        .tuning      (tuning),
        .phase_off   (phase_off),
        .sample_tick (sample_tick),
        .code        (code),
        .valid       (valid)
    );

    /* -------------------------------------------------------------------------
     * 写死的基线：`sine_u(p)` 全 256 点（amp=128 / offset=128 ⇒ code 逐字节等于它）
     *   来源是 `awg_dds.sv` 的 64 点 `sine_q` + 四分之一镜像（128 ± q），
     *   但**这里抄的是数值，不复用 RTL 的任何函数** —— 否则"逐位相同"就成了
     *   "自己等于自己"。p = 相位格 0..255。
     *   ★ 初值放在最前面的那个 initial 里（无延时、时间 0 就跑完），主流程最早也要
     *     等到第一个 posedge 才用表，顺序上是安全的。
     *   ★★ 维护代价（知道就好）：以后若**故意**改 `sine_q`（换表/换幅度标定），
     *     这里必须同步改，否则 1a/1b/1c 会红。这正是它比"拿 DUT 自己当基线"可信的
     *     原因 —— 基线是**独立数据**，不是"自己等于自己"。
     * ---------------------------------------------------------------------- */
    logic [7:0] BASE [0:255];

    initial begin
        BASE[0]=8'd128; BASE[1]=8'd131; BASE[2]=8'd134; BASE[3]=8'd137; BASE[4]=8'd140; BASE[5]=8'd144; BASE[6]=8'd147; BASE[7]=8'd150;
        BASE[8]=8'd153; BASE[9]=8'd156; BASE[10]=8'd159; BASE[11]=8'd162; BASE[12]=8'd165; BASE[13]=8'd168; BASE[14]=8'd171; BASE[15]=8'd174;
        BASE[16]=8'd177; BASE[17]=8'd179; BASE[18]=8'd182; BASE[19]=8'd185; BASE[20]=8'd188; BASE[21]=8'd191; BASE[22]=8'd193; BASE[23]=8'd196;
        BASE[24]=8'd199; BASE[25]=8'd201; BASE[26]=8'd204; BASE[27]=8'd206; BASE[28]=8'd209; BASE[29]=8'd211; BASE[30]=8'd213; BASE[31]=8'd216;
        BASE[32]=8'd218; BASE[33]=8'd220; BASE[34]=8'd222; BASE[35]=8'd224; BASE[36]=8'd226; BASE[37]=8'd228; BASE[38]=8'd230; BASE[39]=8'd232;
        BASE[40]=8'd234; BASE[41]=8'd235; BASE[42]=8'd237; BASE[43]=8'd239; BASE[44]=8'd240; BASE[45]=8'd241; BASE[46]=8'd243; BASE[47]=8'd244;
        BASE[48]=8'd245; BASE[49]=8'd246; BASE[50]=8'd248; BASE[51]=8'd249; BASE[52]=8'd250; BASE[53]=8'd250; BASE[54]=8'd251; BASE[55]=8'd252;
        BASE[56]=8'd253; BASE[57]=8'd253; BASE[58]=8'd254; BASE[59]=8'd254; BASE[60]=8'd254; BASE[61]=8'd255; BASE[62]=8'd255; BASE[63]=8'd255;
        BASE[64]=8'd255; BASE[65]=8'd255; BASE[66]=8'd255; BASE[67]=8'd254; BASE[68]=8'd254; BASE[69]=8'd254; BASE[70]=8'd253; BASE[71]=8'd253;
        BASE[72]=8'd252; BASE[73]=8'd251; BASE[74]=8'd250; BASE[75]=8'd250; BASE[76]=8'd249; BASE[77]=8'd248; BASE[78]=8'd246; BASE[79]=8'd245;
        BASE[80]=8'd244; BASE[81]=8'd243; BASE[82]=8'd241; BASE[83]=8'd240; BASE[84]=8'd239; BASE[85]=8'd237; BASE[86]=8'd235; BASE[87]=8'd234;
        BASE[88]=8'd232; BASE[89]=8'd230; BASE[90]=8'd228; BASE[91]=8'd226; BASE[92]=8'd224; BASE[93]=8'd222; BASE[94]=8'd220; BASE[95]=8'd218;
        BASE[96]=8'd216; BASE[97]=8'd213; BASE[98]=8'd211; BASE[99]=8'd209; BASE[100]=8'd206; BASE[101]=8'd204; BASE[102]=8'd201; BASE[103]=8'd199;
        BASE[104]=8'd196; BASE[105]=8'd193; BASE[106]=8'd191; BASE[107]=8'd188; BASE[108]=8'd185; BASE[109]=8'd182; BASE[110]=8'd179; BASE[111]=8'd177;
        BASE[112]=8'd174; BASE[113]=8'd171; BASE[114]=8'd168; BASE[115]=8'd165; BASE[116]=8'd162; BASE[117]=8'd159; BASE[118]=8'd156; BASE[119]=8'd153;
        BASE[120]=8'd150; BASE[121]=8'd147; BASE[122]=8'd144; BASE[123]=8'd140; BASE[124]=8'd137; BASE[125]=8'd134; BASE[126]=8'd131; BASE[127]=8'd128;
        BASE[128]=8'd128; BASE[129]=8'd125; BASE[130]=8'd122; BASE[131]=8'd119; BASE[132]=8'd116; BASE[133]=8'd112; BASE[134]=8'd109; BASE[135]=8'd106;
        BASE[136]=8'd103; BASE[137]=8'd100; BASE[138]=8'd97; BASE[139]=8'd94; BASE[140]=8'd91; BASE[141]=8'd88; BASE[142]=8'd85; BASE[143]=8'd82;
        BASE[144]=8'd79; BASE[145]=8'd77; BASE[146]=8'd74; BASE[147]=8'd71; BASE[148]=8'd68; BASE[149]=8'd65; BASE[150]=8'd63; BASE[151]=8'd60;
        BASE[152]=8'd57; BASE[153]=8'd55; BASE[154]=8'd52; BASE[155]=8'd50; BASE[156]=8'd47; BASE[157]=8'd45; BASE[158]=8'd43; BASE[159]=8'd40;
        BASE[160]=8'd38; BASE[161]=8'd36; BASE[162]=8'd34; BASE[163]=8'd32; BASE[164]=8'd30; BASE[165]=8'd28; BASE[166]=8'd26; BASE[167]=8'd24;
        BASE[168]=8'd22; BASE[169]=8'd21; BASE[170]=8'd19; BASE[171]=8'd17; BASE[172]=8'd16; BASE[173]=8'd15; BASE[174]=8'd13; BASE[175]=8'd12;
        BASE[176]=8'd11; BASE[177]=8'd10; BASE[178]=8'd8; BASE[179]=8'd7; BASE[180]=8'd6; BASE[181]=8'd6; BASE[182]=8'd5; BASE[183]=8'd4;
        BASE[184]=8'd3; BASE[185]=8'd3; BASE[186]=8'd2; BASE[187]=8'd2; BASE[188]=8'd2; BASE[189]=8'd1; BASE[190]=8'd1; BASE[191]=8'd1;
        BASE[192]=8'd1; BASE[193]=8'd1; BASE[194]=8'd1; BASE[195]=8'd2; BASE[196]=8'd2; BASE[197]=8'd2; BASE[198]=8'd3; BASE[199]=8'd3;
        BASE[200]=8'd4; BASE[201]=8'd5; BASE[202]=8'd6; BASE[203]=8'd6; BASE[204]=8'd7; BASE[205]=8'd8; BASE[206]=8'd10; BASE[207]=8'd11;
        BASE[208]=8'd12; BASE[209]=8'd13; BASE[210]=8'd15; BASE[211]=8'd16; BASE[212]=8'd17; BASE[213]=8'd19; BASE[214]=8'd21; BASE[215]=8'd22;
        BASE[216]=8'd24; BASE[217]=8'd26; BASE[218]=8'd28; BASE[219]=8'd30; BASE[220]=8'd32; BASE[221]=8'd34; BASE[222]=8'd36; BASE[223]=8'd38;
        BASE[224]=8'd40; BASE[225]=8'd43; BASE[226]=8'd45; BASE[227]=8'd47; BASE[228]=8'd50; BASE[229]=8'd52; BASE[230]=8'd55; BASE[231]=8'd57;
        BASE[232]=8'd60; BASE[233]=8'd63; BASE[234]=8'd65; BASE[235]=8'd68; BASE[236]=8'd71; BASE[237]=8'd74; BASE[238]=8'd77; BASE[239]=8'd79;
        BASE[240]=8'd82; BASE[241]=8'd85; BASE[242]=8'd88; BASE[243]=8'd91; BASE[244]=8'd94; BASE[245]=8'd97; BASE[246]=8'd100; BASE[247]=8'd103;
        BASE[248]=8'd106; BASE[249]=8'd109; BASE[250]=8'd112; BASE[251]=8'd116; BASE[252]=8'd119; BASE[253]=8'd122; BASE[254]=8'd125; BASE[255]=8'd128;
    end

    /* ------------------------------ 记账 ------------------------------ */
    integer pass_n;
    integer fail_n;
    logic   finished;                   // 主流程跑完（给总看门狗用）
    integer i, k, g, kk, s;
    integer nbad, nbad2, ncross, last_x, nfound, found, p0;
    integer pt, fi, nb_cont;            // W5A 第 6 条：亚格扫描
    bit     ok, ok_start, ok_end, have_last;

    logic [ 7:0] c, e8, prev, c0, clast;
    logic        v;
    logic [31:0] acc;                   // tb 自己的相位累加器（与 DUT 无关地对拍）
    logic [31:0] ph2;
    logic [31:0] off_t;
    logic [23:0] frac_t;                // 亚格相位（ph_out[23:0]）
    logic [ 7:0] oq   [0:255];          // 用例 2 抓到的 256 个输出（用来反推平移量）
    logic [ 7:0] vals [0:7];            // 用例 3 的 8 个相位步输出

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

    /* |a-b| <= tol（表量化误差 ±1 LSB 的判据；用 integer 算，避免 8 位减法回绕） */
    function automatic logic dleq(input integer a, input integer b, input integer tol);
        integer d;
        begin
            d = a - b;
            if (d < 0) d = -d;
            dleq = (d <= tol);
        end
    endfunction

    /* amp_scale 的**独立**期望值：clamp(off + ((r-128)*a) >>> 7, 0, 255)。
     * ★ 必须用 `>>>`：`>>` 是**逻辑**右移（负数也补 0），只有 `>>>` 对 signed
     *   operand 才是算术右移（= 向 -∞ 取整），与 RTL 的 `p_s >>> 7` 同义。 */
    function automatic logic [7:0] ref_amp(input integer r, input integer a, input integer off);
        integer s32;
        begin
            s32 = off + (((r - 128) * a) >>> 7);
            if      (s32 < 0)   ref_amp = 8'd0;
            else if (s32 > 255) ref_amp = 8'd255;
            else                ref_amp = s32[7:0];
        end
    endfunction

    /* -------------------------------------------------------------------------
     * W5A 参考插值 —— **与 RTL 同一公式，但数据来自本文件自己的 BASE[]**
     *   期望 = BASE[p] + ((BASE[p+1] - BASE[p]) · frac) >>> 24
     *   ★ 这里绝不复用 RTL 的 shape_raw / sine_u：BASE[] 是上面写死的数值抄本，
     *     RTL 的表或插值若被改动/改错，只有这份独立数据能发现（"自己等于自己"
     *     不构成证明）。
     *   ★ 乘积必须 64 位：|Δ| ≤ 255、frac < 2^24 ⇒ 255·2^24 = 4,278,190,080 >
     *     2^31-1，用 `integer`（32 位）会溢出翻号 —— RTL 里对应的是
     *     `logic signed [39:0] prod`，同一个坑。
     *   ★ `>>>` 是算术右移（= 向下取整）；负的 Δ 若用 `>>` 会截成 0 或错 1 码。
     * ---------------------------------------------------------------------- */
    function automatic int ref_lerp(input int q0, input int q1, input int frac);
        longint prod;
        begin
            prod = (longint'(q1) - longint'(q0)) * longint'(frac);
            ref_lerp = q0 + int'(prod >>> 24);
        end
    endfunction

    /* p / p+1 都按 256 取模：RTL 的 `p + 8'd1` 在 255 之后自然回绕到 0。 */
    function automatic int ref_interp(input int p, input int frac);
        begin
            ref_interp = ref_lerp(int'(BASE[p & 255]), int'(BASE[(p + 1) & 255]), frac);
        end
    endfunction

    task automatic do_reset;
        begin
            rst = 1'b1; sample_tick = 1'b0;
            repeat (3) @(posedge clk);
            rst = 1'b0;
            repeat (2) @(posedge clk);
        end
    endtask

    /* 一个采样节拍：negedge 拉高 → posedge 被 DUT 采到 → negedge 拉低 →
     * **再等 PIPE_LAT-1 拍**，到那时 `code`/`valid` 才是这一拍的样本（R5-lite 三级流水）。
     * 记法：tick 在周期 C 拉高，DUT 在 C 末尾的 posedge 采到，样本在周期 C+PIPE_LAT
     * 的 negedge 可读 ⇒ 拉低后还要再数 PIPE_LAT-1 个 negedge。旧值 PIPE_LAT=1 ⇒ 不等待。 */
    task automatic tick_get(output logic [7:0] c_o, output logic v_o);
        begin
            @(negedge clk); sample_tick = 1'b1;
            @(negedge clk); sample_tick = 1'b0;
            repeat (PIPE_LAT - 1) @(negedge clk);
            c_o = code; v_o = valid;
        end
    endtask

    /* 只走相位、不要样本 */
    task automatic tick_only;
        begin
            @(negedge clk); sample_tick = 1'b1;
            @(negedge clk); sample_tick = 1'b0;
        end
    endtask

    /* ------------------------------ 主流程 ------------------------------ */
    initial begin
        pass_n   = 0;
        fail_n   = 0;
        finished = 1'b0;

        rst         = 1'b1;
        sample_tick = 1'b0;
        en          = 1'b1;
        shape       = 2'd0;             // 正弦
        div         = 4'd0;             // 粗调不用（tuning ≠ 0 优先），保持与板级默认一致
        amp         = 8'd128;           // 单位增益 ⇒ code 逐字节 = raw = BASE[p]
        offset      = 8'd128;           // 中点 ⇒ 不削顶、不截底
        duty        = 8'd128;
        tuning      = INC_1;
        phase_off   = 32'd0;

        repeat (6) @(posedge clk);
        rst <= 1'b0;
        repeat (3) @(posedge clk);

        $display("=== tb_ets_phase: awg_dds 相位偏置（W5A / ETS 第一步） ===");

        /* ================= 1) phase_off=0：与写死的基线逐点相同 =================
         * 这条就是任务书那句"phase_off=0 时逐位等于现在"的证明：基线是**表**，
         * 不是 DUT 的另一个实例，所以 `ph_out = ph + 0` 若有一点点走样（比如被
         * 截成 8 位、或者加在了查表之后）都会立刻对不上。 */
        do_reset();
        tuning = INC_1; phase_off = 32'd0; amp = 8'd128; offset = 8'd128;
        acc = 32'd0; nbad = 0; ok = 1'b1;
        for (i = 0; i < 300; i = i + 1) begin
            tick_get(c, v);
            e8 = BASE[acc[31:24]];
            if ((c !== e8) || (v !== 1'b1)) begin
                ok = 1'b0; nbad = nbad + 1;
                if (nbad <= 3) $display("       [i=%0d] code=%0d，基线=%0d，valid=%0d", i, c, e8, v);
            end
            acc = acc + tuning;
        end
        check($sformatf("1a) off=0 / 整格步长(2^32/256)：300 点与写死的正弦表逐点相同（错 %0d 点）", nbad), ok);

        do_reset();
        tuning = TUN_ODD; phase_off = 32'd0;
        acc = 32'd0; nbad = 0; ok = 1'b1;
        for (i = 0; i < 320; i = i + 1) begin
            tick_get(c, v);
            /* W5A：步长不是整格 ⇒ frac = acc[23:0] ≠ 0，期望值走插值参考 */
            e8 = ref_interp(acc[31:24], acc[23:0]);
            if ((c !== e8) || (v !== 1'b1)) begin
                ok = 1'b0; nbad = nbad + 1;
                if (nbad <= 3) $display("       [i=%0d] code=%0d，插值基线=%0d，valid=%0d", i, c, e8, v);
            end
            acc = acc + tuning;
        end
        check($sformatf("1b) off=0 / 非整格步长(0x12345678)：320 点与插值参考逐点相同（错 %0d 点）", nbad), ok);

        /* amp/offset ≠ 单位增益：证明"改相位没有顺手改到输出公式" */
        do_reset();
        tuning = INC_1; phase_off = 32'd0; amp = 8'd200; offset = 8'd100;
        acc = 32'd0; nbad = 0; ok = 1'b1;
        for (i = 0; i < 300; i = i + 1) begin
            tick_get(c, v);
            e8 = ref_amp(BASE[acc[31:24]], 200, 100);
            if ((c !== e8) || (v !== 1'b1)) begin
                ok = 1'b0; nbad = nbad + 1;
                if (nbad <= 3) $display("       [i=%0d] code=%0d，期望=%0d", i, c, e8);
            end
            acc = acc + tuning;
        end
        check($sformatf("1c) off=0 / amp=200 offset=100：300 点 = 文档公式的期望值（错 %0d 点）", nbad), ok);
        amp = 8'd128; offset = 8'd128;

        /* ================= 2) phase_off=2^32/4（90°）⇒ 延迟 1/4 周期 =================
         * 96 个…… 不，是 64 个样本：周期 256 样本的 1/4。偏置 2^30 = 64 个相位格。 */
        do_reset();
        tuning = INC_1; phase_off = OFF_Q;
        nbad = 0; ok = 1'b1;
        for (i = 0; i < NPER; i = i + 1) begin
            tick_get(c, v);
            oq[i] = c;
            e8 = BASE[(i + NPER/4) % NPER];
            if ((!dleq(c, e8, 1)) || (v !== 1'b1)) begin
                ok = 1'b0; nbad = nbad + 1;
                if (nbad <= 3) $display("       [i=%0d] code=%0d，基线延迟 64 点后=%0d", i, c, e8);
            end
        end
        check($sformatf("2a) off=2^32/4：256 点 = 基线延迟 64 个样本（±1 LSB，错 %0d 点）", nbad), ok);

        /* 反推平移量：扫全部 256 个候选 s，看哪个让 oq[k] ≈ BASE[(k+s) % 256] 全成立。
         * 这一步才是"实测平移了多少个样本"的数字来源，而不是拿 64 去凑答案。 */
        nfound = 0; found = -1;
        for (s = 0; s < NPER; s = s + 1) begin
            ok = 1'b1;
            for (i = 0; i < NPER; i = i + 1)
                if (!dleq(oq[i], BASE[(i + s) % NPER], 1)) ok = 1'b0;
            if (ok) begin nfound = nfound + 1; found = s; end
        end
        check($sformatf("2b) 平移量唯一且 = 64（256 个候选里命中 %0d 个，s=%0d）", nfound, found),
              ((nfound == 1) && (found == NPER/4)));
        $display("[INFO] phase_off=2^32/4：实测平移 %0d 个样本（周期 %0d 样本 ⇒ 1/4 周期 = %0d 个）",
                 found, NPER, NPER/4);

        /* 2c) 运行中改 phase_off ⇒ 下一拍输出**立刻**跳到新相位（特性，不是 bug） */
        do_reset();
        tuning = INC_1; phase_off = 32'd0;
        for (i = 0; i < 10; i = i + 1) tick_only();   // ph 走到第 10 格
        phase_off = OFF_Q;                            // 90° 跳变
        tick_get(c, v);
        check($sformatf("2c) 运行中改 off=90°：下一拍立刻跳到 p=10+64（实测 code=%0d，应为 %0d）",
                        c, BASE[(10 + NPER/4) % NPER]),
              (c === BASE[(10 + NPER/4) % NPER]));
        phase_off = 32'd0;

        /* ================= 3) 8 个等间隔偏置 = 连续 1/8 周期的采样 =================
         * 同一时刻 ph（= p0 个相位格）下，k·2^32/8 的偏置各自把查表相位推 32 格
         * ⇒ 8 个输出 = 波形在 p0, p0+32, p0+64 … p0+224 处的值，正好是连续的
         * 1/8 周期采样。p0 取 0 与 37 两个值（后者证明不是 ph=0 的特例）。 */
        for (g = 0; g < 2; g = g + 1) begin
            p0 = (g == 0) ? 0 : 37;
            nbad = 0; ok = 1'b1;
            for (kk = 0; kk < 8; kk = kk + 1) begin
                do_reset();
                tuning = INC_1;
                for (i = 0; i < p0; i = i + 1) tick_only();  // ph 停在同一时刻
                phase_off = kk * OFF_E;
                tick_get(c, v);
                vals[kk] = c;
                e8 = BASE[(p0 + (NPER/8) * kk) % NPER];
                if ((c !== e8) || (v !== 1'b1)) begin
                    ok = 1'b0; nbad = nbad + 1;
                    $display("       [p0=%0d k=%0d] code=%0d，应为 %0d", p0, kk, c, e8);
                end
            end
            check($sformatf("3) ph=%0d：8 个相位步(k·2^32/8) = 连续 1/8 周期采样（错 %0d 个）", p0, nbad), ok);
            $display("[INFO] ph=%0d：8 步输出 = %0d %0d %0d %0d %0d %0d %0d %0d",
                     p0, vals[0], vals[1], vals[2], vals[3], vals[4], vals[5], vals[6], vals[7]);
        end
        phase_off = 32'd0;

        /* ================= 4) 改 phase_off 不改变累加器频率 =================
         * 两个独立判据：
         *   (a) 拍数与相位：每拍 `dut.ph` 必须等于 tb 自己的累加器（只加 inc），
         *       600 拍一个错都不许有 —— 偏置若渗进累加器，这里立刻红；
         *   (b) 波形周期：向上过零（prev<128 且 cur>=128）的间隔必须是 256 拍。 */
        for (g = 0; g < 3; g = g + 1) begin
            if      (g == 0) off_t = 32'd0;
            else if (g == 1) off_t = OFF_Q;
            else             off_t = OFF_E;
            do_reset();
            tuning = INC_1; phase_off = off_t;
            acc = 32'd0; nbad = 0; ncross = 0; last_x = -1; ok = 1'b1; prev = 8'd255;
            for (i = 0; i < 600; i = i + 1) begin
                tick_get(c, v);
                acc = acc + tuning;
                if (dut.ph !== acc) nbad = nbad + 1;         // (a) 累加器只加 inc
                if ((i > 0) && (prev < 8'd128) && (c >= 8'd128)) begin   // (b) 向上过零
                    if (last_x >= 0) begin
                        ncross = ncross + 1;
                        if ((i - last_x) !== NPER) ok = 1'b0;
                    end
                    last_x = i;
                end
                prev = c;
            end
            check($sformatf("4a) off=0x%08h：600 拍里 ph 增量恒为 inc（错 %0d 拍）", off_t, nbad),
                  (nbad == 0));
            check($sformatf("4b) off=0x%08h：向上过零间隔 = 256 拍（实测间隔数 %0d）", off_t, ncross),
                  (ok && (ncross == 1)));
        end

        /* ================= 5) phase_off=0xFFFF_FFFF（≈ -1 LSB 相位） =================
         * 借位按 32 位自然回绕：ph=0 时 ph_out=0xFFFF_FFFF ⇒ p=0xFF（表的最后一格），
         * 不是"越界读"、不是 X、不是把表索引钳成 0。 */
        do_reset();
        tuning = INC_1; phase_off = OFF_M1;
        acc = 32'd0; nbad = 0; nbad2 = 0; ok = 1'b1; c0 = 8'd0;
        for (i = 0; i < 300; i = i + 1) begin
            tick_get(c, v);
            /* 本拍的查表相位用**采样时刻**的 ph（= acc，尚未加这一拍的 inc） */
            ph2 = acc + OFF_M1;                        // 32 位自然回绕
            /* W5A：ph2 的低 24 位 = 0xFFFFFF ⇒ frac ≠ 0，期望值必须走插值。
             * （正弦表 p=255 与 p=0 都 = 128，所以这一条实际仍等于 128；但公式上
             *   是插值算出来的，不是假设，换成别的表也成立。） */
            e8 = ref_interp(ph2[31:24], ph2[23:0]);
            if (i == 0) c0 = c;
            if (c !== e8) begin
                ok = 1'b0; nbad = nbad + 1;
                if (nbad <= 3) $display("       [i=%0d] code=%0d，期望=%0d（ph_out=%08h）", i, c, e8, ph2);
            end
            if ($isunknown(c) || $isunknown(v) || (v !== 1'b1)) nbad2 = nbad2 + 1;
            acc = acc + tuning;
            if (dut.ph !== acc) nbad2 = nbad2 + 1;
        end
        check($sformatf("5a) off=0xFFFFFFFF：300 点 = 相位减 1 的插值期望值（逐位，错 %0d 点）", nbad), ok);
        check($sformatf("5b) off=0xFFFFFFFF：每拍 valid=1、code 无 X/Z、ph 增量不变（异常 %0d 次）", nbad2),
              (nbad2 == 0));
        check($sformatf("5c) off=0xFFFFFFFF：ph=0 那一拍取到表最后一格 p=0xFF（code=%0d，插值期望=%0d=回绕不是越界）",
                        c0, ref_interp(8'hFF, 24'hFF_FFFF)),
              (c0 === ref_interp(8'hFF, 24'hFF_FFFF)));

        /* ================= 6) 亚格相位（W5A 插值）：frac 真的改变输出 =================
         * 这一条是插值的核心。加插值前，`phase_off` 的低 24 位（亚格）**完全不改变
         * 输出码**（查表只看 ph_out[31:24]），所以 ETS 走 4 个 bin 才跳一格。现在输出
         * 必须在 BASE[p] 与 BASE[p+1] 之间随 frac 连续移动。
         * 做法：ph 停在 p0=37 格（tuning=INC_1 走 37 拍），phase_off 的整格部分补
         * (pt-p0) 格、低 24 位给 frac ⇒ 本拍查表相位正好是 pt·2^24 + frac。
         *   (a) 每个 frac 的输出必须**逐位**等于 tb 自己的插值参考 ref_interp；
         *   (b) frac 从 0 扫到 2^24-1，相邻输出差 ≤ 1 码（连续，不跳格）；
         *   (c) frac=0 等于 BASE[p]、frac 最大时距 BASE[p+1] ≤ 1 码（两个端点都对）。
         * pt 取 0（升 3 码/格）/ 140（降 3 码/格）/ 250（升 4 码/格）。 */
        nbad = 0; nb_cont = 0; ok = 1'b1; ok_start = 1'b1; ok_end = 1'b1;
        for (g = 0; g < 3; g = g + 1) begin
            pt = (g == 0) ? 0 : ((g == 1) ? 140 : 250);
            p0 = 37;
            have_last = 1'b0;
            for (fi = 0; fi <= 256; fi = fi + 1) begin
                /* fi=0..255 步长 2^16（0 … 0xFF0000）；fi=256 取最靠近下一格的
                 * 0xFFFFFF，把"几乎已经到 p+1"这个端点也钉住。 */
                frac_t = (fi == 256) ? 24'hFF_FFFF : (fi * 65536);
                do_reset();
                tuning = INC_1;
                for (i = 0; i < p0; i = i + 1) tick_only();
                phase_off = (((pt - p0) & 255) << 24) | {8'd0, frac_t};
                tick_get(c, v);
                e8 = ref_interp(pt, frac_t);
                if ((c !== e8) || (v !== 1'b1)) begin
                    ok = 1'b0; nbad = nbad + 1;
                    if (nbad <= 3)
                        $display("       [p=%0d frac=%06h] code=%0d，插值期望=%0d，valid=%0d",
                                 pt, frac_t, c, e8, v);
                end
                if (have_last && (((c > clast) ? (c - clast) : (clast - c)) > 1)) begin
                    nb_cont = nb_cont + 1;
                    if (nb_cont <= 3)
                        $display("       [p=%0d frac=%06h] 相邻码跳了 %0d（%0d → %0d）",
                                 pt, frac_t, ((c > clast) ? (c - clast) : (clast - c)), clast, c);
                end
                if (fi == 0) begin
                    if (c !== BASE[pt]) ok_start = 1'b0;
                end
                clast = c; have_last = 1'b1;
                if ((g == 0) && (fi == 128))
                    $display("[INFO] 亚格 p=0 frac=2^23：code=%0d（查表不插值会一直是 %0d）", c, BASE[0]);
            end
            if (!dleq(clast, BASE[(pt + 1) & 255], 1)) begin
                ok_end = 1'b0;
                $display("       [p=%0d] frac 最大时 code=%0d，p+1 的表项=%0d",
                         pt, clast, BASE[(pt + 1) & 255]);
            end
        end
        check($sformatf("6a) 亚格扫描：3 个 p × 257 个 frac 逐位等于插值参考（错 %0d 点）", nbad), ok);
        check($sformatf("6b) 亚格连续：相邻 frac 的输出差 ≤1 码（超差 %0d 次）", nb_cont), (nb_cont == 0));
        check($sformatf("6c) 亚格端点：frac=0 → BASE[p]，frac 最大 → BASE[p+1]±1（端点错 %0d 次）",
                        (ok_start ? 0 : 1) + (ok_end ? 0 : 1)),
              (ok_start && ok_end));

        /* 6d) 表尾回绕：锯齿 shape=3 的 p=255，`p+1` 必须回到 0（不是钳成 255）。
         *    q0=255、q1=0 ⇒ frac=0 → 255；frac=2^23 → 127；frac 最大 → 0。
         *    若 RTL 把 p+1 钳位/截断，后两点都会还是 255 ⇒ 立刻红。 */
        nbad = 0; ok = 1'b1; p0 = 37; shape = 2'd3;
        for (fi = 0; fi < 3; fi = fi + 1) begin
            if      (fi == 0) frac_t = 24'd0;
            else if (fi == 1) frac_t = 24'h80_0000;
            else              frac_t = 24'hFF_FFFF;
            do_reset();
            tuning = INC_1;
            for (i = 0; i < p0; i = i + 1) tick_only();
            phase_off = (((255 - p0) & 255) << 24) | {8'd0, frac_t};
            tick_get(c, v);
            e8 = ref_lerp(8'd255, 8'd0, frac_t);   // 锯齿 p=255 的 p+1 = 0（回绕）
            if ((c !== e8) || (v !== 1'b1)) begin
                ok = 1'b0; nbad = nbad + 1;
                $display("       [锯齿 p=255 frac=%06h] code=%0d，回绕期望=%0d", frac_t, c, e8);
            end
            $display("[INFO] 锯齿 p=255 回绕格：frac=%06h → code=%0d（期望 %0d）", frac_t, c, e8);
        end
        check($sformatf("6d) 锯齿 p=255：p+1 回绕到 0（frac=0/2^23/max 三点，错 %0d 点）", nbad), ok);
        shape = 2'd0;

        /* ------------------------------ 收尾 ------------------------------ */
        $display("-------------------------------------------------------------");
        $display("== RESULT: %0d pass / %0d fail ==", pass_n, fail_n);
        finished = 1'b1;
        $finish;
    end

    /* 总看门狗：主流程若被卡住（比如时钟/节拍接错），也要给出 RESULT 行，
     * 否则门禁只看到超时、看不到是哪条坏了。 */
    initial begin
        #10_000_000;
        if (!finished) begin
            $display("[FAIL] 总看门狗超时（10 ms 仿真时间）");
            $display("== RESULT: %0d pass / %0d fail ==", pass_n, fail_n + 1);
            $finish;
        end
    end

endmodule
