`timescale 1ns / 1ps
// Headless RISC-V scope validation. No LCD/HDMI connector is driven in this build.
// The ARM PS supplies the SD boot platform, not the RISC-V instruction stream.
module board_top_rec (
    inout wire [14:0] DDR_addr,
    inout wire [2:0] DDR_ba,
    inout wire DDR_cas_n,
    inout wire DDR_ck_n,
    inout wire DDR_ck_p,
    inout wire DDR_cke,
    inout wire DDR_cs_n,
    inout wire [3:0] DDR_dm,
    inout wire [31:0] DDR_dq,
    inout wire [3:0] DDR_dqs_n,
    inout wire [3:0] DDR_dqs_p,
    inout wire DDR_odt,
    inout wire DDR_ras_n,
    inout wire DDR_reset_n,
    inout wire DDR_we_n,
    inout wire FIXED_IO_ddr_vrn,
    inout wire FIXED_IO_ddr_vrp,
    inout wire [53:0] FIXED_IO_mio,
    inout wire FIXED_IO_ps_clk,
    inout wire FIXED_IO_ps_porb,
    inout wire FIXED_IO_ps_srstb,
    input wire sys_clk,
    input wire btn_rst_n,
    input wire analog_p, analog_n,
    input wire sw_external,
    input wire uart_rx,
    output wire uart_tx,
    output wire [7:0] led
);
    ps_init_wrapper u_ps (
        .DDR_addr(DDR_addr), .DDR_ba(DDR_ba), .DDR_cas_n(DDR_cas_n),
        .DDR_ck_n(DDR_ck_n), .DDR_ck_p(DDR_ck_p), .DDR_cke(DDR_cke),
        .DDR_cs_n(DDR_cs_n), .DDR_dm(DDR_dm), .DDR_dq(DDR_dq),
        .DDR_dqs_n(DDR_dqs_n), .DDR_dqs_p(DDR_dqs_p), .DDR_odt(DDR_odt),
        .DDR_ras_n(DDR_ras_n), .DDR_reset_n(DDR_reset_n), .DDR_we_n(DDR_we_n),
        .FIXED_IO_ddr_vrn(FIXED_IO_ddr_vrn),
        .FIXED_IO_ddr_vrp(FIXED_IO_ddr_vrp), .FIXED_IO_mio(FIXED_IO_mio),
        .FIXED_IO_ps_clk(FIXED_IO_ps_clk), .FIXED_IO_ps_porb(FIXED_IO_ps_porb),
        .FIXED_IO_ps_srstb(FIXED_IO_ps_srstb)
    );


    wire clk50,clk40,clk50_raw,clk40_raw,fb,fb_buf,locked;
    wire rst_cpu,rst_pix;
    MMCME2_BASE #(.CLKIN1_PERIOD(10.0),.CLKFBOUT_MULT_F(10.0),
      .DIVCLK_DIVIDE(1),.CLKOUT0_DIVIDE_F(20.0),.CLKOUT1_DIVIDE(25)) u_mmcm
     (.CLKIN1(sys_clk),.CLKFBIN(fb_buf),.CLKFBOUT(fb),.CLKOUT0(clk50_raw),
      .CLKOUT1(clk40_raw),.LOCKED(locked),.RST(~btn_rst_n),.PWRDWN(1'b0));
    BUFG u_fb(.I(fb),.O(fb_buf));
    BUFG u_c50(.I(clk50_raw),.O(clk50));
    BUFG u_c40(.I(clk40_raw),.O(clk40));
    // Synchronous resets downstream, including the BRAM control pins.
    (* ASYNC_REG="TRUE" *) reg [2:0] reset50=0,reset40=0;
    always @(posedge clk50) reset50<={reset50[1:0],btn_rst_n & locked};
    always @(posedge clk40) reset40<={reset40[1:0],btn_rst_n & locked};
    assign rst_cpu=~reset50[2];assign rst_pix=~reset40[2];
    (* ASYNC_REG="TRUE" *) reg sw_s1=0,sw_s2=0;
    reg external_mode=0;
    always @(posedge clk50) begin
       sw_s1<=sw_external;sw_s2<=sw_s1;
       if(rst_cpu) external_mode<=sw_s2;
    end
    wire [6:0] daddr; wire den,dwe;wire [15:0] di,adc_do;
    wire adc_drdy;
    wire [15:0] vauxp={4'b0,analog_p,11'b0};
    wire [15:0] vauxn={4'b0,analog_n,11'b0};
    XADC #(.INIT_40(16'h0000),.INIT_41(16'h2EF0),.INIT_42(16'h0400),
      .INIT_48(16'h0000),.INIT_49(16'h0800),.INIT_4A(16'h0000),.INIT_4B(16'h0000),
      .INIT_4C(16'h0000),.INIT_4D(16'h0000),.INIT_4E(16'h0000),.INIT_4F(16'h0000)) u_adc
     (.DCLK(clk50),.RESET(rst_cpu),.DADDR(daddr),.DEN(den & external_mode),
      .DWE(1'b0),.DI(16'b0),.DO(adc_do),.DRDY(adc_drdy),
      .VAUXP(vauxp),.VAUXN(vauxn),.VP(1'b0),.VN(1'b0),.CONVST(1'b0),.CONVSTCLK(1'b0));
    // Internal digital DRP model: 0.25/0.75 full-scale, 256 samples per cycle.
    reg [1:0] demo_delay=0;reg [7:0] demo_index=0;reg [15:0] demo_data=0;
    always @(posedge clk50) begin
      if(rst_cpu) begin demo_delay<=0;demo_index<=0;demo_data<=0;end
      else begin
        demo_delay<={demo_delay[0],den & ~external_mode};
        if(den & ~external_mode) begin
          demo_data<=demo_index[7]?16'hC000:16'h4000;
          demo_index<=demo_index+1;
        end
      end
    end
    wire [6:0] software_led; wire hs,vs,de;wire [15:0] pixels;
    wire [31:0] status,commits,pc;
    recorder_core #(.IROM_INIT("@IROM@"),.DRAM_INIT("@DRAM@")) u_scope
      (.clk(clk50),.pix_clk(clk40),.rst_n(~rst_cpu),.rst_pix(rst_pix),.demo_mode(~external_mode),
       .uart_rx(uart_rx),.uart_tx(uart_tx),.led(software_led),
       .xadc_daddr(daddr),.xadc_den(den),.xadc_dwe(dwe),.xadc_di(di),
       .xadc_do(external_mode?adc_do:demo_data),.xadc_drdy(external_mode?adc_drdy:demo_delay[1]),
       .hsync(hs),.vsync(vs),.de(de),.vdata(pixels),.diag_status(status),.commit_count(commits),.debug_pc(pc));
    reg [24:0] clock_counter=0;
    always @(posedge clk50) if(rst_cpu) clock_counter<=0;else clock_counter<=clock_counter+1;
    assign led={software_led,clock_counter[24]};
endmodule
