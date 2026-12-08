`timescale 1ns/1ps
module tb_scope_uart;
 reg clk=0,pix=0,rst_n=0,rx=1;
 always #10 clk=~clk;
 always #12.5 pix=~pix;
 wire [6:0] addr,led;wire den,dwe;wire [15:0] di,pixels;
 wire hs,vs,de,tx;wire [31:0] status,commits,pc;
 reg [1:0] delay=0;reg [7:0] sample_index=0;reg [15:0] data=0;
 // Only UART bit timing is accelerated in simulation. CPU and 20kHz polling stay unchanged.
 defparam dut.u_soc.uart_tx_inst.BAUD=1000000;
 defparam dut.u_soc.uart_rx_con_inst.BAUD=1000000;
 recorder_core dut(.clk(clk),.pix_clk(pix),.rst_n(rst_n),.rst_pix(~rst_n),.demo_mode(1'b1),
  .uart_rx(rx),.uart_tx(tx),.led(led),.xadc_daddr(addr),.xadc_den(den),.xadc_dwe(dwe),
  .xadc_di(di),.xadc_do(data),.xadc_drdy(delay[1]),.hsync(hs),.vsync(vs),.de(de),
  .vdata(pixels),.diag_status(status),.commit_count(commits),.debug_pc(pc));
 always @(posedge clk) begin
  if(!rst_n)begin delay<=0;sample_index<=0;data<=0;end
  else begin delay<={delay[0],den};if(den)begin data<=sample_index[7]?16'hc000:16'h4000;sample_index<=sample_index+1;end end
 end
 integer fd,received=0;reg [7:0] byte_rx;string linebuf="";
 reg ready=0,pong=0,echo_ready=0,echo_seen=0,status_seen=0,finished=0;
 integer n,idx,value,count=0,mn=4095,mx=0,sum=0,seq,fs,mode;
 reg capture_requested=0;integer expected_samples[0:799];integer expected_count=0;
 always @(posedge clk) if(capture_requested && dut.adc_en && dut.u_xadc.do_rd)begin
  if(expected_count>=800)$fatal(1,"Unexpected extra sample pop");
  expected_samples[expected_count]=dut.adc_rd_data>>4;expected_count=expected_count+1;
 end
 integer fmin,fmax,fmean,cyc,ins,peak,ovf,ack;
 // Decode actual serialized TX bits, rather than assuming a MMIO write was sent.
 initial begin
  fd=$fopen("checks/uart_transcript.txt","w");
  wait(rst_n);
  forever begin
   @(negedge tx);#1500;
   for(integer b=0;b<8;b=b+1)begin byte_rx[b]=tx;#1000;end
   if(tx!==1'b1)$fatal(1,"Bad UART stop bit");
   $fwrite(fd,"%c",byte_rx);$fflush(fd);received=received+1;
   if(byte_rx==10)begin
    if(linebuf=="SCOPE_UART_V1 READY 115200 8N1")ready=1;
    if(linebuf=="PONG")pong=1;
    if(linebuf=="ECHO_READY (ESC exits)")echo_ready=1;
    if(linebuf=="UART_TEST")echo_seen=1;
    if(linebuf.substr(0,6)=="STATUS,")status_seen=1;
    if(linebuf.substr(0,5)=="BEGIN,")begin
     n=$sscanf(linebuf,"BEGIN,%d,%d,%d,%d",seq,idx,fs,mode);
     if(n!=4||idx!=800||fs!=20000||mode!=1)$fatal(1,"Bad BEGIN: %s",linebuf);
    end
    if(linebuf.substr(0,1)=="D,")begin
     n=$sscanf(linebuf,"D,%d,%d",idx,value);
     if(n!=2||idx!=count||count>=expected_count||value!=expected_samples[count]||(value!=1024&&value!=3072))$fatal(1,"Sample mismatch %s",linebuf);
     if(value<mn)mn=value;if(value>mx)mx=value;sum=sum+value;count=count+1;
    end
    if(linebuf.substr(0,3)=="END,")begin
     n=$sscanf(linebuf,"END,%d,%d,%d,%d,%d,%d,%d,%d",fmin,fmax,fmean,cyc,ins,peak,ovf,ack);
     if(n!=8||count!=800||fmin!=mn||fmax!=mx||fmean!=sum/800||ovf!=0||ack!=1||cyc<=0||ins<=0)$fatal(1,"Bad END %s",linebuf);
     finished=1;
    end
    linebuf="";
   end else if(byte_rx!=13)linebuf={linebuf,byte_rx};
  end
 end
 task send_byte(input [7:0] b);
  rx=0;#1000;for(integer k=0;k<8;k=k+1)begin rx=b[k];#1000;end rx=1;#1000;
 endtask
 initial begin
  #200;rst_n=1;wait(ready);#3000000;
  send_byte("p");wait(pong);#100000;send_byte("s");wait(status_seen);#3000000;
  send_byte("e");wait(echo_ready);#100000;
  send_byte("U");send_byte("A");send_byte("R");send_byte("T");send_byte("_");send_byte("T");send_byte("E");send_byte("S");send_byte("T");send_byte(13);send_byte(10);
  wait(echo_seen);send_byte(27);#1000000;capture_requested=1;send_byte("c");wait(finished);
  #100000;if(dut.adc_en!==0)$fatal(1,"Sampling must pause during UART transfer");
  $display("UART_DIAG_SYSTEM_PASS samples=%0d min=%0d max=%0d mean=%0d commits=%0d serialized_bytes=%0d",count,mn,mx,sum/800,commits,received);
  $fclose(fd);$finish;
 end
 initial begin #300000000;$fatal(1,"UART diagnostic timeout pc=%h count=%0d rx_bytes=%0d",pc,count,received);end
endmodule
