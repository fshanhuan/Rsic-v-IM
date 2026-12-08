`timescale 1ns/1ps
// Shared scope datapath used unchanged by simulation and the physical board top.
module recorder_core #(
    parameter IROM_INIT="project_src/boot_rec.hex",
    parameter DRAM_INIT="project_src/boot_rec_dram.hex",
    parameter POLL_HZ=20000
)(
    input wire clk, pix_clk, rst_n, rst_pix, demo_mode,
    input wire uart_rx, output wire uart_tx, output wire [6:0] led,
    output wire [6:0] xadc_daddr,
    output wire xadc_den,xadc_dwe,
    output wire [15:0] xadc_di,
    input wire [15:0] xadc_do, input wire xadc_drdy,
    output wire hsync,vsync,de,output wire [15:0] vdata,
    output wire [31:0] diag_status,output reg [31:0] commit_count,
    output wire [31:0] debug_pc
);
    wire rst=~rst_n;
    wire trig_fired,trig_above;
    wire [31:0] trig_count;
    wire [31:0] rec_rdata;
    /* ---------------- DUT 互连 ---------------- */
    logic        ext_we;
    logic [5:0]  ext_idx;
    logic [31:0] ext_wdata, ext_rdata;
    logic [31:0] d_wb_pc;
    logic        d_have_inst;
    logic [31:0] d_wb_value;
    
    

    logic        h_scl_oe, h_sda_oe, a_scl_oe, a_sda_oe;
    logic        col_wr, col_wr_bank, disp_commit;
    logic [9:0]  col_col, col_min, col_max;
    logic        text_we;
    logic [5:0]  text_addr;
    logic [4:0]  text_data;
    logic        dac_wr;
    logic [7:0]  dac_data;
    logic        adc_en, adc_clr_ovf, adc_rd_en;
    logic [6:0]  adc_ch0, adc_ch1;
    logic        adc_ch1_en;
    logic [15:0] adc_rd_data, adc_last;
    logic [10:0] adc_level;
    logic        adc_full, adc_ovf;
    logic [31:0] adc_cnt;
    logic [15:0] trig_th;
    logic [1:0]  trig_mode;
    logic        trig_en, trig_clear;
    logic [15:0] meas_min, meas_max, meas_mean, meas_vpp;   // 真 meas_unit 的输出（自动量程要用）
    logic [31:0] meas_cnt;
    
    
    
    logic adc_stb;

    /* ---------------- 真 SoC（带固化镜像） ---------------- */
    board_top #(
        .IROM_WORDS (16384),
        .DRAM_WORDS (32768),
        .IROM_INIT  (IROM_INIT),
        .DRAM_INIT  (DRAM_INIT),
        .IROM_BOOT  (0),
        .AXIL_EN    (0),
        .EXT_MMIO   (1),
        .RESET_INPUT_SYNC (1)
    ) u_soc (
        .sys_clk               (clk),
        .btn_rst_n             (rst_n),
        .debug_wb_have_inst    (d_have_inst),
        .debug_wb_pc           (d_wb_pc),
        .debug_wb_ena          (),
        .debug_wb_reg          (),
        .debug_wb_value        (d_wb_value),
        .debug_icache_hit_cnt  (),
        .debug_icache_miss_cnt (),
        .debug_dcache_hit_cnt  (),
        .debug_dcache_miss_cnt (),
        .debug_mcause          (),
        .debug_mepc            (),
        .debug_mtval           (),
        .debug_trap_take       (),
        .debug_dnpc_flag       (),
        .debug_ready           (),
        .debug_ifu_pc          (),
        .debug_status          (),
        .debug_mcycle          (),
        .uart_rx               (uart_rx),
        .uart_tx               (uart_tx),
        .led                   (led),
        .debug_boot_busy       (),
        .debug_boot_ok         (),
        .debug_boot_err        (),
        .irq_ps                (),
        .axil_aclk             (clk),
        .axil_aresetn          (rst_n),
        .s_axil_awaddr         (32'd0), .s_axil_awprot (3'd0), .s_axil_awvalid (1'b0),
        .s_axil_awready        (), .s_axil_wdata (32'd0), .s_axil_wstrb (4'd0),
        .s_axil_wvalid         (1'b0), .s_axil_wready (), .s_axil_bresp (),
        .s_axil_bvalid         (), .s_axil_bready (1'b0), .s_axil_araddr (32'd0),
        .s_axil_arprot         (3'd0), .s_axil_arvalid (1'b0), .s_axil_arready (),
        .s_axil_rdata          (), .s_axil_rresp (), .s_axil_rvalid (),
        .s_axil_rready         (1'b0),
        .ext_we                (ext_we),
        .ext_idx               (ext_idx),
        .ext_wdata             (ext_wdata),
        .ext_rdata             (ext_rdata)
    );

    /* ---------------- 真 MMIO ---------------- */
    rec_mmio u_rec (
        .clk (clk), .rst (rst),
        .we (ext_we), .idx (ext_idx), .wdata (ext_wdata), .rdata (rec_rdata),
        .h_scl_oe (h_scl_oe), .h_sda_oe (h_sda_oe), .h_sda_rd (1'b1),
        .a_scl_oe (a_scl_oe), .a_sda_oe (a_sda_oe), .a_sda_rd (1'b1),
        .f_h (16'd0), .addr_h (7'd0), .id00_h (8'd0), .idf5_h (8'd0), .idf6_h (8'd0),
        .pd_h (1'b0), .h_busy (1'b0),
        .f_a (16'd0), .addr_a (7'd0), .id00_a (8'd0), .idf5_a (8'd0), .idf6_a (8'd0),
        .pd_a (1'b0), .a_busy (1'b0),
        .health (8'h55),
        .col_wr (col_wr), .col_col (col_col), .col_min (col_min), .col_max (col_max),
        .col_wr_bank (col_wr_bank), .disp_commit (disp_commit),
        .text_we (text_we), .text_addr (text_addr), .text_data (text_data),
        .dac_wr (dac_wr), .dac_data (dac_data),
        .adc_en (adc_en), .adc_clr_ovf (adc_clr_ovf), .adc_rd_en (adc_rd_en),
        .adc_ch0 (adc_ch0), .adc_ch1 (adc_ch1), .adc_ch1_en (adc_ch1_en),
        .adc_rd_data (adc_rd_data), .adc_last (adc_last),
        .adc_level (adc_level), .adc_full (adc_full), .adc_ovf (adc_ovf),
        .adc_cnt (adc_cnt),
        .trig_th (trig_th), .trig_mode (trig_mode), .trig_en (trig_en),
        .trig_clear (trig_clear),
        .trig_fired (trig_fired), .trig_above (trig_above), .trig_cnt (trig_count),
        .meas_min (meas_min), .meas_max (meas_max), .meas_mean (meas_mean), .meas_cnt (meas_cnt),
        // S2b 扫描器：本台子不测它（有专门的 tb_adc_sweep），输入钉 0 避免 X 扩散
        .sweep_start (), .sweep_abort (),
        .sweep_ptr (), .sweep_settle (), .sweep_avg (),
        .sweep_busy (1'b0), .sweep_done (1'b0), .sweep_ndone (9'd0),
        .sweep_cur_code (8'd0), .sweep_rd_avg (16'd0), .sweep_rd_ok (1'b0),
        .dac_byte_eff (dac_data)
    );

    /* ---------------- 真采样器 + 假 DRP ---------------- */
    xadc_sampler #(
        .CLK_HZ (50_000_000), .POLL_HZ (POLL_HZ), .FIFO_AW (10)
    ) u_xadc (
        .clk (clk), .rst (rst),
        .en (adc_en), .ch0 (adc_ch0), .ch1 (adc_ch1), .ch1_en (adc_ch1_en),
        .daddr (xadc_daddr), .den (xadc_den), .dwe (xadc_dwe), .di (xadc_di),
        .do_ (xadc_do), .drdy (xadc_drdy),
        .rd_en (adc_rd_en), .clr_ovf (adc_clr_ovf),
        .rd_data (adc_rd_data), .level (adc_level), .full (adc_full),
        .overflow (adc_ovf), .sample_cnt (adc_cnt),
        .last_data (adc_last), .sample_stb (adc_stb)
    );


    // last_data is registered in the sampler on cap_now: delay the strobe too.
    reg sample_valid;
    always @(posedge clk) if(rst) sample_valid<=0; else sample_valid<=adc_stb;
    meas_unit u_meas(.clk(clk),.rst(rst),.sample(adc_last),.sample_stb(sample_valid),
       .clr(1'b0),.min_v(meas_min),.max_v(meas_max),.vpp(meas_vpp),
       .mean_v(meas_mean),.win_cnt(meas_cnt));
    trigger_unit u_trigger(.clk(clk),.rst(rst),.sample(adc_last),.sample_valid(sample_valid),
       .threshold(trig_th),.mode(trig_mode),.enable(trig_en),.clear(trig_clear),
       .trig(),.fired(trig_fired),.trig_cnt(trig_count),.last_sample(),.above(trig_above));
    wire frame_tick,rd_bank;
    scope_display u_display(.cpu_clk(clk),.pix_clk(pix_clk),.rst_cpu(rst),.rst_pix(rst_pix),
       .wr_en(col_wr),.wr_col(col_col),.wr_min(col_min),.wr_max(col_max),
       .text_we(text_we),.text_addr(text_addr),.text_data(text_data),
       .commit(disp_commit),.wr_bank(col_wr_bank),.hsync(hsync),.vsync(vsync),.de(de),
       .vdata(vdata),.frame_tick(frame_tick),.rd_bank(rd_bank));
    wire [31:0] m_frame_clk,m_de_pix,m_hs_low,m_vs_low,m_frame_cnt;
    wire [15:0] m_frame_lines;
    hdmi_meas u_video_check(.pix_clk(pix_clk),.rst_pix(rst_pix),.hsync(hsync),.vsync(vsync),.de(de),
       .frame_clk(m_frame_clk),.frame_lines(m_frame_lines),.de_pix(m_de_pix),
       .hs_low(m_hs_low),.vs_low(m_vs_low),.frame_cnt(m_frame_cnt));
    wire video_good_pix=(m_frame_cnt>=2 && m_frame_clk==663168 && m_frame_lines==628 &&
                         m_de_pix==480000 && m_hs_low==80384 && m_vs_low==4224);
    // Cross only a single-bit verdict; never asynchronously sample multi-bit counters.
    // Count actual rendered pixel values; retain/check the renderer without a screen.
    reg [19:0] white_count,bg_count,grid_count;
    reg content_good_pix;
    always @(posedge pix_clk) begin
      if(rst_pix) begin white_count<=0;bg_count<=0;grid_count<=0;content_good_pix<=0;end
      else if(frame_tick) begin
        content_good_pix<=(white_count==800 && bg_count!=0 && grid_count!=0);
        white_count<=0;bg_count<=0;grid_count<=0;
      end else if(de) begin
        if(vdata[15:8]==235)white_count<=white_count+1;
        if(vdata[15:8]==16)bg_count<=bg_count+1;
        if(vdata[15:8]==70)grid_count<=grid_count+1;
      end
    end
    (* ASYNC_REG="TRUE" *) reg video_s1,video_s2,content_s1,content_s2;
    always @(posedge clk) begin
        if(rst) begin video_s1<=0;video_s2<=0;content_s1<=0;content_s2<=0;commit_count<=0;end
        else begin
            video_s1<=video_good_pix;video_s2<=video_s1;
            content_s1<=content_good_pix;content_s2<=content_s1;
            if(disp_commit) commit_count<=commit_count+1;
        end
    end
    assign diag_status={28'b0,content_s2,adc_ovf,video_s2,demo_mode};
    assign ext_rdata=(ext_idx==60)?diag_status:(ext_idx==61)?commit_count:rec_rdata;
    assign debug_pc=d_wb_pc;
endmodule
