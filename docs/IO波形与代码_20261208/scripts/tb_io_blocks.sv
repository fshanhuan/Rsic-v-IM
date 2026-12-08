`timescale 1ns/1ps
// Focused supplemental tests. No CPU here: direct RTL interface stimulus only.
module tb_io_blocks;
 reg clk=0,pix_clk=0,rst=1;
 always #10 clk=~clk;
 always #12.5 pix_clk=~pix_clk;
 reg [15:0] sample=0;reg sample_stb=0;
 wire [15:0] min_v,max_v,vpp,mean_v;wire [31:0] win_cnt;
 meas_unit u_meas(.clk(clk),.rst(rst),.sample(sample),.sample_stb(sample_stb),.clr(1'b0),
  .min_v(min_v),.max_v(max_v),.vpp(vpp),.mean_v(mean_v),.win_cnt(win_cnt));
 reg text_we=0;reg [5:0] text_addr=0;reg [4:0] text_data=0;
 wire hs,vs,de,frame_tick,rd_bank,wr_bank;wire [15:0] vdata;
 scope_display u_display(.pix_clk(pix_clk),.cpu_clk(clk),.rst_pix(rst),.rst_cpu(rst),
  .wr_en(1'b0),.wr_col(10'd0),.wr_min(10'd0),.wr_max(10'd0),
  .text_we(text_we),.text_addr(text_addr),.text_data(text_data),.commit(1'b0),.wr_bank(wr_bank),
  .hsync(hs),.vsync(vs),.de(de),.vdata(vdata),.frame_tick(frame_tick),.rd_bank(rd_bank));
 wire [4:0] text_cell0=u_display.text_mem[0];
 initial begin
  #200;@(negedge clk);rst=0;
  repeat(3)@(negedge clk);
  text_addr=0;text_data=1;text_we=1;@(negedge clk);text_we=0;
  repeat(20)@(negedge clk);
  if(text_cell0!==1)$fatal(1,"Text FIFO/CDC did not update text_mem[0]");
  for(integer k=0;k<1024;k=k+1)begin
   @(negedge clk);sample=(k%256)<128?16'h4000:16'hc000;sample_stb=1;
   @(negedge clk);sample_stb=0;repeat(2)@(negedge clk);
  end
  repeat(3)@(negedge clk);
  if(win_cnt!==1||min_v!==16'h4000||max_v!==16'hc000||vpp!==16'h8000||mean_v!==16'h8000)
    $fatal(1,"1024-sample result mismatch");
  $display("IO_BLOCKS_PASS text_cell0=%0d win_cnt=%0d min=%h max=%h mean=%h vpp=%h",text_cell0,win_cnt,min_v,max_v,mean_v,vpp);
  $finish;
 end
 initial begin #200000;$fatal(1,"Supplemental block test timeout");end
endmodule
