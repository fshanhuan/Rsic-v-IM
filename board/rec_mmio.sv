// SPDX-License-Identifier: Apache-2.0
`timescale 1ns / 1ps

/* =============================================================================
 * rec_mmio.sv — 记录仪外设的 MMIO 块（SPEC v1 裁剪版，2026-11-28）
 * -----------------------------------------------------------------------------
 * 来源：2026-11-22 GitHub 快照，原样留档在 board/rec_mmio_11-22.sv（422 行）。
 *       11-28 的 40 KB / 50+ idx 版本已丢失，本文件按 SPEC v1 §2「保留原 idx
 *       编号、不重新编号」从 11-22 版裁剪而来：**号不动、语义不动、端口不动**，
 *       只删掉 v1 不做的外设（I2C / 探测 / 显示 / 测量 / 文本层 / 扫描器）。
 *
 * 保留（idx 与 11-22 逐一对应，行号见 docs/寄存器表_v1.md）：
 *   0x88 / idx34  DAC 码值        WO  {24'b0, dac[7:0]} → DAC0832 直通
 *   0x8C / idx35  ADC 队头        RO  {16'b0, adc[15:0]}（只窥视，不弹）
 *   0x90 / idx36  ADC 状态        RO  bit0 full bit1 ovf bit2 有数据
 *   0x94 / idx37  ADC 深度        RO  FIFO 里现成的样本数
 *   0x98 / idx38  ADC 控制        WO  bit0 en bit1 clr_ovf bit2 pop（无读回）
 *   0x9C / idx39  ADC 通道        WO  {ch1_en, ch1[6:0], ch0[6:0]}（无读回，H5）
 *   0xA0 / idx40  ADC 样本计数    RO  32 位，10.3 h 回绕
 *   0xA4 / idx41  ADC 最新值      RO  {16'b0, adc_last}
 *   0xAC / idx43  触发阈值        WO  16 位（无读回）
 *   0xB0 / idx44  触发控制        WO  bit0 en bit1 clear bit3:2 mode
 *   0xB4 / idx45  触发状态        RO  bit0 fired bit1 above
 *   0xB8 / idx46  触发计数        RO  32 位
 *   0xE8 / idx58  单次同步读对    RO  {8'b0, dac_byte_eff, adc_last[7:0]}
 *   0xD0 / idx52  SYS_ID    ※v1 新增  RO  32'h5343_4F50 魔术
 *   0xD4 / idx53  SYS_VER   ※v1 新增  RO  {fw_major, fw_minor, bit_build, xdc_ver}
 *
 * v1 已占号、但 RTL 本版未接（需在板级新增端口，见 docs/寄存器表_v1.md §5）：
 *   idx22 波形发生器 / idx51 REC_DDS / idx47 预触发深度 / idx48 采样率分频
 *   idx49 帧长 / idx50 全局控制 / idx60..63 IROM 写窗口
 *   警告：写这些 idx 在本文件里**没有任何效力**（读恒 0、写丢弃），
 *        固件/上位机必须先用 idx52 魔术判"寄存器窗口是否为本版"。
 *
 * 删除（11-22 有、v1 不做）：
 *   idx16..25 I2C（HDMI / 音频，含 i2c_mmio 例化）
 *   idx26..31 上电探测结果      idx32/33/42 显示列缓冲、bank、提交
 *   idx47..50 窗内 min/max/mean/cnt（测量单元）
 *   idx51 文本层字符写（0xCC）  idx52..57/59 DAC↔ADC 扫描器
 *   只被这些逻辑驱动的输出端口（h_ 、a_ 、col_ 、text_ 、disp_commit 、sweep_ 前缀）
 *   在本文件里全部钉 0；只被它们使用的输入用一条与门吃掉（_unused_v1）。
 * ============================================================================= */
`default_nettype none

module rec_mmio (
    input  wire         clk,
    input  wire         rst,

    /* ---- 通用扩展口（来自 board_top.sv 的 EXT_MMIO）---- */
    input  wire         we,
    input  wire  [5:0]  idx,
    input  wire  [31:0] wdata,
    output logic [31:0] rdata,

    /* ---- HDMI 那一路 I2C 引脚（v1 已裁剪，输出钉 0）---- */
    output logic        h_scl_oe,
    output logic        h_sda_oe,
    input  wire         h_sda_rd,

    /* ---- 音频那一路 I2C 引脚（v1 已裁剪，输出钉 0）---- */
    output logic        a_scl_oe,
    output logic        a_sda_oe,
    input  wire         a_sda_rd,

    /* ---- 上电自动探测的结果（外部 i2c_probe 给；v1 不用）---- */
    input  wire  [15:0] f_h,   input wire  [6:0] addr_h,
    input  wire  [ 7:0] id00_h, idf5_h, idf6_h,
    input  wire         pd_h,  input wire  h_busy,
    input  wire  [15:0] f_a,   input wire  [6:0] addr_a,
    input  wire  [ 7:0] id00_a, idf5_a, idf6_a,
    input  wire         pd_a,  input wire  a_busy,
    input  wire  [ 7:0] health,

    /* ---- S3 显示子系统：列缓冲写口（v1 已裁剪，输出钉 0）---- */
    output logic        col_wr,
    output logic [ 9:0] col_col,
    output logic [ 9:0] col_min,
    output logic [ 9:0] col_max,
    input  wire         col_wr_bank,
    output logic        disp_commit,   // 单拍：CPU 提交一帧（v1 删除，钉 0）

    /* ---- S6 文本层：单个字符单元写口（v1 已裁剪，输出钉 0）---- */
    output logic        text_we,
    output logic [ 5:0] text_addr,
    output logic [ 4:0] text_data,

    /* ---- S2：DAC0832 直通输出 ---- */
    output logic        dac_wr,
    output logic [ 7:0] dac_data,

    /* ---- S2：XADC 采样器控制/读出 ---- */
    output logic        adc_en,        // bit0：启动轮询
    output logic        adc_clr_ovf,   // 写 1 清溢出（单拍）
    output logic        adc_rd_en,     // 写 1 弹出一个样本（单拍）
    output logic [ 6:0] adc_ch0,
    output logic [ 6:0] adc_ch1,
    output logic        adc_ch1_en,
    input  wire  [15:0] adc_rd_data,   // FIFO 队头（只窥视，不弹）
    input  wire  [15:0] adc_last,      // 最新一次转换结果（不受 FIFO 满影响）
    input  wire  [10:0] adc_level,
    input  wire         adc_full,
    input  wire         adc_ovf,
    input  wire  [31:0] adc_cnt,

    /* ---- S4：触发单元配置与结果 ---- */
    output logic [15:0] trig_th,
    output logic [ 1:0] trig_mode,
    output logic        trig_en,
    output logic        trig_clear,     // 单拍
    input  wire         trig_fired,
    input  wire         trig_above,
    input  wire  [31:0] trig_cnt,

    /* ---- S6：窗内测量结果（v1 已裁剪，输入不用）---- */
    input  wire  [15:0] meas_min,
    input  wire  [15:0] meas_max,
    input  wire  [15:0] meas_mean,
    input  wire  [31:0] meas_cnt,

    /* ---- S2b：DAC↔ADC 传输曲线扫描器（v1 已裁剪，输出钉 0）----
     * start/abort 按"电平"输出，扫描器内部取上升沿 —— 这样 MMIO 只写一次 1
     * 就能触发一轮，不需要软件再写 0 复位（VIO 那一路同样是电平）。
     * ★ 两路都是电平，在 board_top_rec 里相或；所以任何一路保持高电平时，
     *   另一路的"上升沿"就传不进去了。正常用法是软件那路只在启动瞬间写 1。 */
    output logic        sweep_start,
    output logic        sweep_abort,
    output logic        sweep_play,
    output logic [ 7:0] sweep_ptr,
    output logic [15:0] sweep_settle,
    output logic [ 3:0] sweep_avg,
    input  wire         sweep_busy,
    input  wire         sweep_done,
    input  wire  [ 8:0] sweep_ndone,
    input  wire  [ 7:0] sweep_cur_code,
    input  wire  [15:0] sweep_rd_avg,
    input  wire         sweep_rd_ok,
    /* dac_byte = 真正送到 DAC 引脚的那个字节（可能是扫描/三角波/MMIO 三者之一）
     * ★ H6：PS 变体里 board_top_ps_rec 把它硬接 8'hFF，不可作为 DAC 回读判据 */
    input  wire  [ 7:0] dac_byte_eff
);

    /* ---------------------- v1 版本 / 魔术（只读常量，不占端口） ----------------------
     * 三件套必须能配对读出，所以打包进一个 32 位字（idx53），魔术单独一个（idx52）：
     *   idx52 = 32'h5343_4F50 (= ASCII "SCOP")，与 sw/ps/scope_v1.h 的 SCOPE_RTL_MAGIC 同值
     *   idx53 = {fw_major, fw_minor, bit_build, xdc_ver} = 0x00_01_00_01
     *           → fw=0.1（patch 在 v1 恒 0，由软件补零显示成 0.1.0）、bit=b0、xdc=v1
     * 这两个 idx 在 11-22 里是扫描控制/扫描状态（已删），见 docs/寄存器表_v1.md §5。
     * ------------------------------------------------------------------------------ */
    localparam logic [7:0]  V1_FW_MAJOR  = 8'd0;
    localparam logic [7:0]  V1_FW_MINOR  = 8'd1;
    localparam logic [7:0]  V1_BIT_BUILD = 8'd0;              // SPEC: bit=b0
    localparam logic [7:0]  V1_XDC_VER   = 8'd1;              // SPEC: xdc=v1
    localparam logic [31:0] V1_MAGIC     = 32'h5343_4F50;
    localparam logic [31:0] V1_VER_WORD  = {V1_FW_MAJOR, V1_FW_MINOR, V1_BIT_BUILD, V1_XDC_VER};

    /* ------------------------------ S2：DAC / XADC ------------------------------
     * ★ 读 ADC_DATA 只是"窥视队头"，不会弹出 —— 和其它只读寄存器一致。
     *   真正的弹出是写 ADC_CTL 的 bit2，和 UART 的 RXDATA/RXPOP 是同一套用法：
     *   读操作在本设计里没有读选通信号（扩展口只有 ext_we），所以"读即弹"
     *   根本没法实现，改成显式 POP 位反而更清楚。
     * ---------------------------------------------------------------------- */
    logic        adc_en_r, adc_ch1_en_r, adc_clr_ovf_r, adc_rd_en_r;
    logic [6:0]  adc_ch0_r, adc_ch1_r;
    logic [7:0]  dac_data_r;

    always_ff @(posedge clk) begin
        if (rst) begin
            dac_wr        <= 1'b0;
            dac_data_r    <= 8'hFF;   // =满量程 3.98V（非反相，见 dac0832.sv）；必须经分压接 XADC
            adc_en_r      <= 1'b1;   // 默认自由采样：这样不打软件也能从 JTAG 看到样本
            adc_clr_ovf_r <= 1'b0;
            adc_rd_en_r   <= 1'b0;
            /* 默认通道：AD11 = VAUX11 = DRP 0x1B（7 系列 XADC：VAUXn 地址 = 7'h10 + n）。
             * ch1 默认关掉 —— AD6(V13/W13) 在 bank 35 上是 1.8 V 专用，3.3 V 板子上
             * 用不了（place 会报 BIVC-1），所以自环只用 AD11 一个通道。 */
            adc_ch0_r     <= 7'h1B;
            adc_ch1_r     <= 7'h16;
            adc_ch1_en_r  <= 1'b0;
        end else begin
            /* 单拍请求，默认全清 */
            dac_wr        <= 1'b0;
            adc_clr_ovf_r <= 1'b0;
            adc_rd_en_r   <= 1'b0;

            if (we) begin
                case (idx)
                    6'd34: begin
                        dac_data_r <= wdata[7:0];
                        dac_wr     <= 1'b1;
                    end
                    6'd38: begin
                        /* ★ 2026-11-17 上板实测抓到的真 bug（症状：上电 5 s 后采样永久停住）
                         *   ADC_CTL 的 bit2 是**单拍弹出选通**，不是配置位。原来这一句写成
                         *       adc_en_r <= wdata[0];
                         *   于是软件想"弹出 1 个样本"就写 4 → bit0=0 → 顺手把采样器关了。
                         *   板上表现：adc_cnt 停在 1024（= FIFO 深度，引导窗口里灌满就再没增加）、
                         *   adc_level 恒 0、meas_cnt 不再增长，而 CPU 其实一直在正常跑。
                         *   这就是"看起来软件在跑、其实一个样本都没进来"的经典陷阱。
                         *   规则：**只有不含 bit2 的写才改 en**；弹出永远不动 en。
                         * ★ SPEC H3 是硬约束，固件**不许写 0x2**：0x2 只有 bit1(clr_ovf)+bit0=0，
                         *   而 bit2=0 时 en 会被写成 wdata[0]=0 —— **0x2 真的会关掉 ADC**。
                         *   （2026-11-28 tb_rec_mmio_v1 实测复现：写 0x2 后 adc_en=0。）
                         *   正确写法：清溢出且保持采样 = 0x3（en=1 + clr_ovf=1）；
                         *             弹出 = 0x4（bit2=1，不动 en）或 0x5（en=1 + 弹出）。
                         *   11-28 的块门控 |(blk<<3) 在 v1 不存在：bit3 及以上本文件全忽略。 */
                        if (!wdata[2]) adc_en_r  <= wdata[0];
                        adc_clr_ovf_r <= wdata[1];
                        adc_rd_en_r   <= wdata[2];   // 单拍选通，下一拍自动清（见上面默认赋值）
                    end
                    6'd39: begin
                        adc_ch1_en_r <= wdata[15];
                        adc_ch1_r    <= wdata[14:8];
                        adc_ch0_r    <= wdata[6:0];
                    end
                    default: ;
                endcase
            end
        end
    end

    assign dac_data     = dac_data_r;
    assign adc_en       = adc_en_r;
    assign adc_clr_ovf  = adc_clr_ovf_r;
    assign adc_rd_en    = adc_rd_en_r;
    assign adc_ch0      = adc_ch0_r;
    assign adc_ch1      = adc_ch1_r;
    assign adc_ch1_en   = adc_ch1_en_r;

    /* ------------------------------ S4 触发寄存器 ------------------------------
     * 只有 th/mode/en/clear 四个位域；没有"触发窗宽/迟滞"（11-22 就没有）。
     * ---------------------------------------------------------------------- */
    always_ff @(posedge clk) begin
        if (rst) begin
            trig_th    <= 16'h0800;     // 默认阈值 = 半量程（12 位 0x800 附近）
            trig_mode  <= 2'd0;         // 上升沿
            trig_en    <= 1'b0;
            trig_clear <= 1'b0;
        end else begin
            trig_clear <= 1'b0;
            if (we) begin
                case (idx)
                    6'd43: trig_th <= wdata[15:0];
                    6'd44: begin
                        trig_en    <= wdata[0];
                        trig_mode  <= wdata[3:2];
                        if (wdata[1]) trig_clear <= 1'b1;
                    end
                    default: ;
                endcase
            end
        end
    end

    /* --------------------- v1 裁剪：被删外设的输出全部钉 0 ---------------------
     * 端口为了"与 11-22 逐位一致"而保留（板级顶层不用改），但 v1 不再驱动：
     *   I2C         h_scl_oe h_sda_oe a_scl_oe a_sda_oe      （开漏 oe，钉 0 = 不驱动总线）
     *   显示        col_wr col_col col_min col_max disp_commit
     *   文本层      text_we text_addr text_data
     *   扫描器      sweep_start sweep_abort sweep_play sweep_ptr sweep_settle sweep_avg
     * 若将来恢复某个功能，删掉对应的 assign 并把 case 加回来即可。
     * ---------------------------------------------------------------------- */
    assign h_scl_oe     = 1'b0;
    assign h_sda_oe     = 1'b0;
    assign a_scl_oe     = 1'b0;
    assign a_sda_oe     = 1'b0;

    assign col_wr       = 1'b0;
    assign col_col      = 10'd0;
    assign col_min      = 10'd0;
    assign col_max      = 10'd0;
    assign disp_commit  = 1'b0;

    assign text_we      = 1'b0;
    assign text_addr    = 6'd0;
    assign text_data    = 5'd0;

    assign sweep_start  = 1'b0;
    assign sweep_abort  = 1'b0;
    assign sweep_play   = 1'b0;
    assign sweep_ptr    = 8'd0;
    assign sweep_settle = 16'd0;
    assign sweep_avg    = 4'd0;

    /* 只被删掉的逻辑用过的输入：用一条恒 0 的与门"吃掉"，免综合报 unused
     * （与 board_top_ps_rec.sv 里 _unused_drp 的写法一致，且不进网表逻辑） */
    logic _unused_v1;
    assign _unused_v1 = &{1'b0,
                          h_sda_rd, a_sda_rd,
                          f_h, addr_h, id00_h, idf5_h, idf6_h, pd_h, h_busy,
                          f_a, addr_a, id00_a, idf5_a, idf6_a, pd_a, a_busy,
                          health, col_wr_bank,
                          meas_min, meas_max, meas_mean, meas_cnt,
                          sweep_busy, sweep_done, sweep_ndone, sweep_cur_code,
                          sweep_rd_avg, sweep_rd_ok};

    /* idx58 的 ADC 侧只有低 8 位（老版本 write 的是整个 16 位 adc_last，但
     * {8'b0, 8 位 DAC, 16 位 ADC} 共 32 位刚好塞满，11-22 里被静默截断）。
     * ★ 这里显式取低 8 位，并在文件外先算好 —— 避免把常量位选写进 always_comb
     *   （iverilog 对 always_* 里的常量位选只发 sorry、行为与其他仿真器不一致）。 */
    logic [7:0] adc_last_b;
    assign adc_last_b = adc_last[7:0];

    /* ------------------------------ 读数据选择 ------------------------------
     * ★ 本设计**没有读选通**（扩展口只有 ext_we），所以"读即弹"无法实现；
     *   所有 RO 寄存器都是纯窥视，弹出走 idx38 bit2。读未实现的 idx 恒 0。
     * ---------------------------------------------------------------------- */
    logic [31:0] rd_adc;
    always_comb begin
        rd_adc = 32'b0;
        case (idx)
            6'd35: rd_adc = {16'b0, adc_rd_data};
            6'd36: rd_adc = {29'b0, (adc_level != 11'd0), adc_ovf, adc_full};
            6'd37: rd_adc = {21'b0, adc_level};
            6'd40: rd_adc = adc_cnt;
            6'd41: rd_adc = {16'b0, adc_last};
            6'd45: rd_adc = {30'b0, trig_above, trig_fired};
            6'd46: rd_adc = trig_cnt;
            6'd58: rd_adc = {8'b0, dac_byte_eff, adc_last_b};
            default: rd_adc = 32'b0;
        endcase
    end

    /* v1 新增：魔术 + 版本三件套（纯常量，没有任何副作用） */
    logic [31:0] rd_sys;
    always_comb begin
        rd_sys = 32'b0;
        case (idx)
            6'd52: rd_sys = V1_MAGIC;
            6'd53: rd_sys = V1_VER_WORD;
            default: rd_sys = 32'b0;
        endcase
    end

    assign rdata = rd_adc | rd_sys;

endmodule

`default_nettype wire
