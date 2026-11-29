`timescale 1ns / 1ps

/* =============================================================================
 * awg_dds.sv — 波形发生器（DDS），v2 的 DAC 信号源
 * -----------------------------------------------------------------------------
 * 为什么需要它：v1 的 DAC 只能由软件逐字节写 `idx34`（`DAC n` 命令）——
 *   "写一个码值 → 改一次电平"。要判 #11（每帧完整三角波）/ #12（四帧内容不同）/
 *   #13（`F2000/F1000≈2`）/ #14–15（BODE 扫频）/ #21（`PROD 2` 帧里有真实数据），
 *   DAC 必须能**自己按采样节拍输出周期波形**，否则"波形里有多少个周期"取决于
 *   软件的写循环抖动，根本不可判。这就是本模块存在的唯一理由。
 *
 * ★ 时钟/节拍：`sample_tick` 接 `xadc_sampler.sample_stb`（**每次 XADC 转换一拍**，
 *   即 fclk/312 = 115,740.4 Sa/s）。DDS 相位**每来一个 sample_tick 推进一步**，
 *   所以 DAC 输出与 ADC 的采样节拍同源 —— 这是"帧内波形可复现"的前提。
 *   ★ 注意 `RATE_DIV`（idx48）>1 时，进 FIFO 的样本是每 R 个转换取一个，而 DAC 仍按
 *     每个转换更新 ⇒ 记录下来的波形"每周期样本数"会 ×R。判据 #11/#13 都要求 R=1，
 *     这一点写在 docs 的判据里，本模块不做补偿（补偿要么改 ADC 节拍、要么让 DAC
 *     的分辨率随 R 变差，两者都比"要求 R=1"更糟）。
 *
 * ★ 频率（**两条路，`tuning != 0` 优先**）：
 *   1) 细调（`tuning = idx51 REC_DDS != 0`，固件 1 kHz/2 kHz 走这条）：
 *          f_out = tuning × fs / 2^32            （fs = 115,740.4 Hz）
 *      `tuning` 就是**每个 sample_tick 的 32 位相位增量**，标准 DDS 关系。
 *   2) 粗调（`tuning == 0`，只用 `idx22.div`）：
 *          inc   = 2^32 / (2 × div)   （div = 1..15，写 0 当 1；整数除法向下取整）
 *          f_out = fs / (2 × div)     ⇒ 与 `docs/寄存器表_v1.md` 表 B 的
 *                                        `fout = fs/(2*div)` **逐字一致**
 *      且"一个周期 = 2×div 个样本"，所以 FRAME_NS=1024 / div=2 正好 256 个周期
 *      （判据 #11 的 `periods=256`）。
 *
 *   ★★ 与任务书里"advances once per sample tick / div"的**差异（必须知道）**：
 *      若相位真按 fs/div 推进、同时 inc 又按 2^32/(2*div) 算，合成频率是
 *      fs/(2·div²)，与 `寄存器表`/SPEC §3 的 `fout = fs/(2*div)` 差一个 div 因子，
 *      #11 的 256 周期也凑不出来。所以这里的实现是：
 *        · 相位**每个 sample_tick 推进一步**（不除 div）；
 *        · div 只进"粗调增量"（2^32/(2div)）。
 *      两种写法在 div=1 时完全等价；div>1 时本实现才与契约的 fout 公式对齐。
 *      细调（tuning≠0）时 div **完全不参与**，`f_out = tuning×fs/2^32` —— 这样固件
 *      只要写 idx51 就能拿到精确频率，不会被 idx22.div 的残留值带偏。
 *
 * ★ 波形（取相位高 8 位 `p = phase[31:24]`，一个周期 256 个"相位格"）：
 *      shape=0 正弦：256 点表，值域 1..255、中心 128（四分之一表 + 镜像，见 sine_u）
 *      shape=1 三角：p<128 → 2p；否则 510-2p（0→0，128→254，255→0）
 *      shape=2 方波：p < duty → 255，否则 0（高电平占 duty/256 个周期；duty=0 全低）
 *      shape=3 锯齿：p（0→0，255→255）
 *   `raw` 都是"无符号 0..255、中心 128"的中间量，下面统一做幅度/偏置。
 *
 *   ★ 三角波为什么是 510 而不是 511（2026-11-29 core_e1 改）：
 *     用 511-2p 的话 p=255 落到 **1**、一个周期里只有 p=0 那一格是 0，
 *     峰/谷不对称，判据 #11（"每帧是完整三角波"）在随机相位下可能抓到 min=1
 *     而不是 0。510-2p 让 p=0 与 p=255 **都是 0**、p=127/128 都是 254 ——
 *     一个完全对称的三角（峰 254，比满量程低 1 个码；amp≥129 时削到 255）。
 *     代价：峰永远到不了 255，这是 256 格均匀三角的固有限制，别当 bug 改回去。
 *
 *   ★★ 退化（Nyquist 边界，**不是 bug**）：div=1 的粗调给出 inc = 2^31，
 *     也就是**每个样本相位走 180°**，p 只在 {0,128} 之间跳。对锯齿/方波是
 *     fs/2 的方波（Nyquist 频率，合法）；但正弦表在 p=0 和 p=128 处**都等于 128**
 *     ⇒ 正弦 + div=1 看起来是**直流 128**。这是采样定理的边界，不是查表错。
 *     固件侧已经把 `hz >= fs/2` 直接拒（AWG 命令），这里只留注释防止后人"修"。
 *     div≥2 时 p 至少有 4 个相位格，正弦正常。
 *
 * ★ 输出公式（**逐字**，`>>>` 是算术右移 = 向下取整，不是向零截断）：
 *      code = clamp( offset + ((raw - 128) * amp) >>> 7 , 0 , 255 )
 *    · `raw-128` 是 9 位有符号（-128..127）；`amp` 8 位无符号；
 *      乘积 18 位有符号；`>>>7` 即除以 128。
 *    · ⇒ `amp=128` 是**单位增益**（波形原样），`amp=255` 约 2 倍（峰值被 0/255 削平，
 *      所以"amp=255 + offset=128"能同时摸到 0 和 255 附近）；`amp=0` 输出恒 = offset。
 *    · `offset=128` 正好把中点放在量程中央。
 *
 * ★ 与 `idx34`（软件 DAC）的**优先级**（H4，写在头里就是契约）：
 *      `AWG_CFG.en`（idx22 bit2）**赢过** idx34；
 *      `REC_DDS != 0`（idx51）**也**表示 DDS 拥有 DAC（H4 的原文：非 0 ⇒ 硬件接管）。
 *    本模块内部据此定义"运行使能"：
 *        run = en | (tuning != 0)        ⇒ 见下面 §1 末尾的 `wire run`
 *    板级（board_top_ps_rec §3a）用**同一个式子**选源：
 *        dac_src_awg = awg_en | (dds_tuning != 0)
 *    ⇒ 想交还给软件 DAC（`DAC n` 的行为与 v1 逐字节一致）：写 `idx22` 的 en=0
 *      **且** 写 `idx51 = 0`（两条都要；只清一条另一条还会让 DDS 拥有 DAC）。
 *      `run=0` 时本模块 `valid` 恒 0、相位冻结 ⇒ "DDS 输出被忽略"不靠 mux 的运气，
 *      而是 `valid` 一起关掉了。
 *
 * ★ 复位：相位/输出码全 0（`code=0`），`en` 由寄存器决定（复位 = 0 ⇒ 上电不抢 DAC）。
 * ============================================================================= */
module awg_dds (
    input  logic        clk,
    input  logic        rst,

    /* ---- AWG_CFG（idx22，写侧位域见 rec_mmio）---- */
    input  logic        en,          // [2]   1 = DDS 拥有 DAC
    input  logic [1:0]  shape,       // [1:0] 0 正弦 / 1 三角 / 2 方波 / 3 锯齿
    input  logic [3:0]  div,         // [7:4] 1..15（0 当 1），只影响粗调频率
    input  logic [7:0]  amp,         // [15:8]  幅度，128 = 1.0x
    input  logic [7:0]  offset,      // [23:16] 直流偏置（码值）
    input  logic [7:0]  duty,        // [31:24] 方波占空比 = duty/256

    /* ---- REC_DDS（idx51）---- */
    input  logic [31:0] tuning,      // 每个 sample_tick 的相位增量；0 ⇒ 用粗调

    /* ---- 采样节拍（xadc_sampler.sample_stb）---- */
    input  logic        sample_tick,

    output logic [7:0]  code,        // 送给 DAC 的码值（已含 amp/offset）
    output logic        valid        // 码值更新的一拍（= 给 DAC 的 wr）
);

    /* -------------------------------------------------------------------------
     * 1) 相位增量：tuning 优先，否则按 2^32/(2*div) 的常量表
     *    ★ 表是 16 个常量，不是运行时除法：`2^32/(2*div)` 用变量除法会推一个大除法器，
     *      而 div 只有 1..15 这 15 种取值，查表就够，且综合结果可预测。
     * ---------------------------------------------------------------------- */
    logic [3:0]  div_n;
    logic [31:0] inc_c;
    logic [31:0] inc;

    assign div_n = (div == 4'd0) ? 4'd1 : div;

    always_comb begin
        case (div_n)
            4'd1:    inc_c = 32'h8000_0000;   // 2^32/2   = 2^31   → f = fs/2      （周期 2 样本）
            4'd2:    inc_c = 32'h4000_0000;   // 2^32/4            → f = fs/4      （周期 4 = 256 周期/1024 帧）
            4'd3:    inc_c = 32'h2AAA_AAAA;   // 2^32/6  = 715827882
            4'd4:    inc_c = 32'h2000_0000;   // 2^32/8
            4'd5:    inc_c = 32'h1999_9999;   // 2^32/10 = 429496729
            4'd6:    inc_c = 32'h1555_5555;   // 2^32/12 = 357913941
            4'd7:    inc_c = 32'h1249_2492;   // 2^32/14 = 306783378
            4'd8:    inc_c = 32'h1000_0000;   // 2^32/16
            4'd9:    inc_c = 32'h0E38_E38E;   // 2^32/18 = 238609294
            4'd10:   inc_c = 32'h0CCC_CCCC;   // 2^32/20 = 214748364
            4'd11:   inc_c = 32'h0BA2_E8BA;   // 2^32/22 = 195225786
            4'd12:   inc_c = 32'h0AAA_AAAA;   // 2^32/24 = 178956970
            4'd13:   inc_c = 32'h09D8_9D89;   // 2^32/26 = 165191049
            4'd14:   inc_c = 32'h0924_9249;   // 2^32/28 = 153391689
            4'd15:   inc_c = 32'h0888_8888;   // 2^32/30 = 143165576
            default: inc_c = 32'h8000_0000;   // div_n 只有 1..15，这里不可达
        endcase
    end

    assign inc = (tuning != 32'd0) ? tuning : inc_c;

    /* ★ H4 的落点：`REC_DDS != 0` **也**等于"DDS 接管 DAC"，所以内部运行使能是
     *   run = en | (tuning != 0)
     *   板级的 mux 用**同一个式子**选源（board_top_ps_rec §3a）。两边必须一致，否则
     *   会出现"mux 选了 DDS、DDS 却不推进"的僵局（固件只写了 idx51、没写 idx22.en）。
     *   反过来 en=0 且 tuning=0 时 run=0 ⇒ 相位冻结、valid 恒 0 ⇒ 软件 DAC 完全接管。 */
    wire run = en | (tuning != 32'd0);

    /* -------------------------------------------------------------------------
     * 2) 正弦表：四分之一（64 点）+ 镜像 ⇒ 256 点全表
     *    sine_q[i] = round(127·sin(2π·i/256))，i=0..63 ⇒ 0..127（单季度值）
     *    全表 sine_u[p] = 128 ± sine_q[·]，值域 1..255、中心 128、p=0 时为 128。
     *    用 64 点而不是 256 点：既省 LUT，又保证四个象限**严格对称**（不会因为
     *    四舍五入在象限边界上出现 1 个码的台阶）。
     * ---------------------------------------------------------------------- */
    function automatic logic [7:0] sine_q(input logic [5:0] i);
        case (i)
            6'd0:  sine_q = 8'd0;    6'd1:  sine_q = 8'd3;    6'd2:  sine_q = 8'd6;    6'd3:  sine_q = 8'd9;
            6'd4:  sine_q = 8'd12;   6'd5:  sine_q = 8'd16;   6'd6:  sine_q = 8'd19;   6'd7:  sine_q = 8'd22;
            6'd8:  sine_q = 8'd25;   6'd9:  sine_q = 8'd28;   6'd10: sine_q = 8'd31;   6'd11: sine_q = 8'd34;
            6'd12: sine_q = 8'd37;   6'd13: sine_q = 8'd40;   6'd14: sine_q = 8'd43;   6'd15: sine_q = 8'd46;
            6'd16: sine_q = 8'd49;   6'd17: sine_q = 8'd51;   6'd18: sine_q = 8'd54;   6'd19: sine_q = 8'd57;
            6'd20: sine_q = 8'd60;   6'd21: sine_q = 8'd63;   6'd22: sine_q = 8'd65;   6'd23: sine_q = 8'd68;
            6'd24: sine_q = 8'd71;   6'd25: sine_q = 8'd73;   6'd26: sine_q = 8'd76;   6'd27: sine_q = 8'd78;
            6'd28: sine_q = 8'd81;   6'd29: sine_q = 8'd83;   6'd30: sine_q = 8'd85;   6'd31: sine_q = 8'd88;
            6'd32: sine_q = 8'd90;   6'd33: sine_q = 8'd92;   6'd34: sine_q = 8'd94;   6'd35: sine_q = 8'd96;
            6'd36: sine_q = 8'd98;   6'd37: sine_q = 8'd100;  6'd38: sine_q = 8'd102;  6'd39: sine_q = 8'd104;
            6'd40: sine_q = 8'd106;  6'd41: sine_q = 8'd107;  6'd42: sine_q = 8'd109;  6'd43: sine_q = 8'd111;
            6'd44: sine_q = 8'd112;  6'd45: sine_q = 8'd113;  6'd46: sine_q = 8'd115;  6'd47: sine_q = 8'd116;
            6'd48: sine_q = 8'd117;  6'd49: sine_q = 8'd118;  6'd50: sine_q = 8'd120;  6'd51: sine_q = 8'd121;
            6'd52: sine_q = 8'd122;  6'd53: sine_q = 8'd122;  6'd54: sine_q = 8'd123;  6'd55: sine_q = 8'd124;
            6'd56: sine_q = 8'd125;  6'd57: sine_q = 8'd125;  6'd58: sine_q = 8'd126;  6'd59: sine_q = 8'd126;
            6'd60: sine_q = 8'd126;  6'd61: sine_q = 8'd127;  6'd62: sine_q = 8'd127;  6'd63: sine_q = 8'd127;
            default: sine_q = 8'd0;
        endcase
    endfunction

    function automatic logic [7:0] sine_u(input logic [7:0] p);
        logic [5:0] k;
        logic [7:0] q;
        begin
            /* p[7:6] 选象限；p[5:0] 是象限内偏移（0..63） */
            if (!p[6]) k = p[5:0];                  // 象限 0/2：正向数
            else       k = 6'd63 - p[5:0];          // 象限 1/3：反向数（镜像）
            q = sine_q(k);
            if (!p[7]) sine_u = 8'd128 + q;         // 上半周（p<128）
            else       sine_u = 8'd128 - q;         // 下半周（p>=128）
        end
    endfunction

    /* -------------------------------------------------------------------------
     * 3) 四种形状 → raw（无符号 0..255，中心 128）
     * ---------------------------------------------------------------------- */
    function automatic logic [7:0] shape_raw(input logic [1:0]  sh,
                                             input logic [7:0]  p,
                                             input logic [7:0]  dty);
        logic [8:0] t9;
        begin
            case (sh)
                2'd0: shape_raw = sine_u(p);
                2'd1: begin
                    /* 0→0，64→128，128→254，192→126，255→0：升 2 码/格、降 2 码/格。
                     * ★ 用 510 不是 511：见文件头"三角波为什么是 510" —— 511 会让
                     *   p=255 落到 1，峰/谷不对称，判据 #11 可能抓不到 0。 */
                    if (p < 8'd128) t9 = {1'b0, p} << 1;          // 0 .. 254
                    else            t9 = 9'd510 - ({1'b0, p} << 1); // 254 .. 0
                    shape_raw = t9[7:0];
                end
                2'd2: shape_raw = (p < dty) ? 8'd255 : 8'd0;
                default: shape_raw = p;                          // 锯齿
            endcase
        end
    endfunction

    /* -------------------------------------------------------------------------
     * 4) 幅度/偏置：code = clamp(offset + ((raw-128)*amp) >>> 7, 0, 255)
     * ---------------------------------------------------------------------- */
    function automatic logic [7:0] amp_scale(input logic [7:0] r,
                                             input logic [7:0] a,
                                             input logic [7:0] off);
        logic signed [ 8:0] r_s;
        logic signed [17:0] p_s;
        logic signed [17:0] s_s;
        begin
            r_s = $signed({1'b0, r}) - 9'sd128;     // -128 .. 127
            p_s = r_s * $signed({1'b0, a});         // -32640 .. 32385
            s_s = $signed({1'b0, off}) + (p_s >>> 7);
            if      (s_s < 18'sd0)   amp_scale = 8'd0;
            else if (s_s > 18'sd255) amp_scale = 8'd255;
            else                     amp_scale = s_s[7:0];
        end
    endfunction

    /* -------------------------------------------------------------------------
     * 5) 相位累加 + 输出寄存器
     *    ★ code 与 valid 同拍更新：valid=1 的那一拍，code 就是"本拍相位"对应的码值
     *      （相位在拍的**末尾**才前进），所以第一个 valid 的码值 = f(相位 0) =
     *      波形的起点，而不是 f(inc)。这样仿真里抓到序列就是标准的
     *      f(0), f(inc), f(2·inc)… 便于逐值比对。
     * ---------------------------------------------------------------------- */
    logic [31:0] ph;
    logic [ 7:0] raw;

    assign raw = shape_raw(shape, ph[31:24], duty);

    always_ff @(posedge clk) begin
        if (rst) begin
            ph    <= 32'd0;
            code  <= 8'd0;
            valid <= 1'b0;
        end else begin
            valid <= 1'b0;
            if (run && sample_tick) begin
                code  <= amp_scale(raw, amp, offset);
                ph    <= ph + inc;
                valid <= 1'b1;
            end
        end
    end

endmodule
