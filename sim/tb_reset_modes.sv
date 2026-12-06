`timescale 1ns/1ps
module tb_reset_modes;
  reg clk=0,rst_n=0;
  always #5 clk=~clk;
  wire a,s;
  reset_sync legacy(clk,rst_n,a);
  reset_sync #(.ASYNC_ASSERT(0)) synchronous(clk,rst_n,s);
  initial begin
    repeat(3)@(negedge clk);
    if(a!==1 || s!==1)$fatal(1,"Reset must start asserted");
    rst_n=1;
    @(negedge clk);
    if(a!==1 || s!==1)$fatal(1,"Release requires two clock edges");
    @(negedge clk);
    if(a!==0 || s!==0)$fatal(1,"Release failed");
    #2;rst_n=0;#1;
    if(a!==1 || s!==0)$fatal(1,"Assertion modes not distinguished");
    @(negedge clk);
    if(s!==0)$fatal(1,"Synchronous reset asserted too early");
    @(negedge clk);
    if(s!==1)$fatal(1,"Synchronous reset failed");
    // Discard a reset pulse that never spans an active edge in sync mode.
    rst_n=1;repeat(3)@(negedge clk);
    #1;rst_n=0;#1;rst_n=1;#1;
    if(s!==0)$fatal(1,"Sync reset responded without a clock edge");
    repeat(3)@(negedge clk);
    if(s!==0 || a!==0)$fatal(1,"Recovery after short pulse failed");
    $display("RESET_MODES_PASS");$finish;
  end
endmodule
