`timescale 1ns/1ps
module tb_scope_system;
  reg clk=0,pix=0,rst_n=0;
  always #10 clk=~clk;
  always #12.5 pix=~pix;
  wire [6:0] daddr;wire den,dwe;wire [15:0] di;
  reg [1:0] delay=0;reg [7:0] index=0;reg [15:0] data=0;
  wire [6:0] led;wire hs,vs,de;wire [15:0] pixels;
  wire [31:0] status,commits,pc;
  integer samples=0,pops=0,columns=0,complete_columns=0;
  integer expected_col=0;
  reg [31:0] last_commits=0;
  reg mute=0,corrupt=0;
  initial begin
    if($test$plusargs("mute"))mute=1;
    if($test$plusargs("corrupt"))corrupt=1;
    #200;rst_n=1;
  end
  always @(posedge clk) begin
    if(!rst_n)begin delay<=0;index<=0;data<=0;end
    else begin
      delay<={delay[0],den & ~mute};
      if(den)begin
        data<=corrupt?16'h9000:(index[7]?16'hc000:16'h4000);
        index<=index+1;
      end
    end
  end
  recorder_core dut(.clk(clk),.pix_clk(pix),.rst_n(rst_n),.rst_pix(~rst_n),.demo_mode(1'b1),
    .uart_rx(1'b1),.uart_tx(),.led(led),.xadc_daddr(daddr),.xadc_den(den),.xadc_dwe(dwe),
    .xadc_di(di),.xadc_do(data),.xadc_drdy(delay[1]),
    .hsync(hs),.vsync(vs),.de(de),.vdata(pixels),.diag_status(status),.commit_count(commits),.debug_pc(pc));
  always @(negedge clk) if(rst_n)begin
    if(dut.u_xadc.do_wr)samples=samples+1;
    if(dut.u_xadc.do_rd)pops=pops+1;
    if(dut.col_wr)begin
      if(dut.col_col !== expected_col || dut.col_min>599 || dut.col_max>599 || dut.col_min>dut.col_max)
        $fatal(1,"Invalid column/address/range: col=%d expected=%d",dut.col_col,expected_col);
      columns=columns+1;expected_col=expected_col+1;
    end
    if(dut.disp_commit)begin
      if(expected_col!=800)$fatal(1,"Commit requires exactly 800 columns, got %0d",expected_col);
      complete_columns=complete_columns+800;expected_col=0;
      $display("FRAME_COMMIT count=%d samples=%d pops=%d fifo=%d pc=%h",commits,samples,pops,dut.adc_level,pc);
    end
    if(led[6])begin
      if(corrupt && led[2:0]==2)begin $display("NEGATIVE_CORRUPT_SAMPLE_DETECTED");$finish;end
      if(mute && led[2:0]==1)begin $display("NEGATIVE_NO_ADC_DETECTED");$finish;end
      $fatal(1,"Software reported failure led=%h pc=%h",led,pc);
    end
  end
  initial begin
    wait(rst_n);
    wait((led[4:0]==5'h1f) && commits>=2);
    @(negedge clk);
    if(mute||corrupt)$fatal(1,"Faulty source incorrectly passed");
    if(dut.adc_ovf)$fatal(1,"FIFO overflow");
    // At a negative edge the scoreboard includes that cycle's pending operations;
    // compare the actual committed counters independently instead.
    if(dut.adc_cnt < pops || (dut.adc_cnt-pops)>1024)$fatal(1,"FIFO conservation failed");
    if(dut.meas_min!==16'h4000 || dut.meas_max!==16'hc000 || dut.meas_mean!==16'h8000)
      $fatal(1,"Wrong statistics min=%h max=%h mean=%h",dut.meas_min,dut.meas_max,dut.meas_mean);
    if(dut.trig_count==0)$fatal(1,"Trigger did not fire");
    $display("STATS min=%h max=%h mean=%h trigger=%d",dut.meas_min,dut.meas_max,dut.meas_mean,dut.trig_count);
    $display("VIDEO clk=%d lines=%d active=%d hslow=%d vslow=%d",dut.m_frame_clk,dut.m_frame_lines,dut.m_de_pix,dut.m_hs_low,dut.m_vs_low);
    $display("SCOPE_SYSTEM_PASS led=%h committed_columns=%d popped_samples=%d",led,complete_columns,pops);
    $finish;
  end
  initial begin
    #180000000;
    $fatal(1,"System timeout led=%h pc=%h commits=%d",led,pc,commits);
  end
endmodule
