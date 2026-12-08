`timescale 1ns/1ps
module tb_scope_zero;
  reg clk=0,pix=0,rst_n=0;
  always #10 clk=~clk;
  always #12.5 pix=~pix;
  wire [6:0] daddr;wire den,dwe;wire [15:0] di;
  reg [1:0] delay=0;
  reg [15:0] data=0;
  wire [6:0] led;wire [31:0] pc;
  integer kind=0,expected=0,samples=0,pops=0,windows=0;
  reg demo=0;
  initial begin
    if($test$plusargs("kind1"))kind=1;
    if($test$plusargs("kind2"))kind=2;
    if($test$plusargs("kind3"))kind=3;
    if($test$plusargs("kind4"))kind=4;
    if($test$plusargs("kind5"))kind=5;
    if($test$plusargs("kind6"))kind=6;
    if($test$plusargs("kind7"))kind=7;
    case(kind)
      0:expected=0; // normal ground noise 0..7 codes
      1:expected=3; // DC offset mean failure
      2:expected=4; // rare large pulse, mean small
      3:expected=5; // peak acceptable but span too large
      4:expected=1; // missing conversion response
      5:begin expected=2;demo=1;end
      6:expected=0; // inclusive boundary: mean16 max64 span48
      7:expected=6; // testbench injects FIFO overflow status
    endcase
    #200;rst_n=1;
  end
  recorder_core dut(.clk(clk),.pix_clk(pix),.rst_n(rst_n),.rst_pix(~rst_n),.demo_mode(demo),
    .uart_rx(1'b1),.uart_tx(),.led(led),.xadc_daddr(daddr),.xadc_den(den),.xadc_dwe(dwe),
    .xadc_di(di),.xadc_do(data),.xadc_drdy(delay[1]),
    .hsync(),.vsync(),.de(),.vdata(),.diag_status(),.commit_count(),.debug_pc(pc));
  always @(posedge clk) begin
    if(!rst_n)begin delay<=0;samples<=0;data<=0;end
    else begin
      delay<={delay[0],den && kind!=4};
      if(den)begin
        samples<=samples+1;
        case(kind)
          0:data<=(samples&7)<<4;
          1:data<=32<<4;
          2:data<=((samples%256)==0)?(80<<4):0;
          3:data<=((samples%256)==0)?(60<<4):0;
          6:data<=((samples%256)==0)?(64<<4):(16<<4);
          default:data<=0;
        endcase
      end
    end
  end
  initial begin
    if(kind==7)begin end // kind is set by another initial block; use delayed check
    #1000;
    if(kind==7)begin
      wait(dut.adc_rd_en);@(negedge clk);force dut.adc_ovf=1'b1;
    end
  end
  reg started=0,previous_hb=0;
  always @(negedge clk) if(rst_n)begin
    if(dut.u_xadc.do_rd)pops=pops+1;
    if(led==7'h5f)started=1; // distinguish the boot image from a stale scope image
    if(started && led[6] && led!=7'h5f)begin
      if(expected==0 || led!==(7'h40|expected))
        $fatal(1,"Wrong failure kind=%0d led=%h expected=%0d pc=%h",kind,led,expected,pc);
      $display("ZERO_NEGATIVE_PASS kind=%0d error=%0d pops=%0d",kind,expected,pops);$finish;
    end
    if(started && led[4:0]==5'h0f && !led[6])windows=windows+1;
    if(started && led[4:0]==5'h1f && !led[6])begin
      if(expected!=0)$fatal(1,"Fault incorrectly passed kind=%0d",kind);
      if(pops<1280)$fatal(1,"Pass before warmup and 4 complete windows, pops=%0d",pops);
      $display("ZERO_GROUND_PASS kind=%0d pops=%0d samples=%0d led=%h",kind,pops,samples,led);$finish;
    end
  end
  initial begin #600000000;$fatal(1,"ZERO_TIMEOUT kind=%0d led=%h pc=%h",kind,led,pc);end
endmodule
