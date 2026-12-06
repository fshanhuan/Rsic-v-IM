`timescale 1ns/1ps
// Same bus contract as board/sync_mem.sv; explicit byte enables infer Xilinx BRAM.
module sync_mem #(
    parameter WORDS=4096,
    parameter READ_ONLY=0,
    parameter INIT_FILE=""
)(
    input logic clk, reset,
    input logic [31:0] addr,
    input logic ren,
    output logic [31:0] rdata,
    input logic wen,
    input logic [31:0] wdata,
    input logic [1:0] mask
);
    localparam ADDR_BITS=$clog2(WORDS);
    localparam INIT_WORDS=(WORDS<4096)?WORDS:4096;
    (* rom_style="block" *) logic [31:0] mem_rom [0:WORDS-1];
    (* ram_style="block" *) logic [31:0] mem_ram [0:WORDS-1];
    wire [ADDR_BITS-1:0] word_addr=addr[ADDR_BITS+1:2];
    logic [3:0] byte_we;
    logic [31:0] aligned_wdata;
    always_comb begin
        case(mask)
            2'b00: begin
                byte_we=4'b0001 << addr[1:0];
                aligned_wdata={4{wdata[7:0]}};
            end
            2'b01: begin
                byte_we=addr[1]?4'b1100:4'b0011;
                aligned_wdata={2{wdata[15:0]}};
            end
            default: begin byte_we=4'b1111; aligned_wdata=wdata; end
        endcase
    end
    generate
        if(READ_ONLY) begin:g_rom
            integer i;
            initial begin
                for(i=0;i<INIT_WORDS;i=i+1) mem_rom[i]=0;
                if(INIT_FILE!="") $readmemh(INIT_FILE,mem_rom);
            end
            always_ff @(posedge clk)
                if(reset) rdata<=0;
                else if(ren) rdata<=mem_rom[word_addr];
        end else begin:g_ram
            integer i;
            initial begin
                for(i=0;i<INIT_WORDS;i=i+1) mem_ram[i]=0;
                if(INIT_FILE!="") $readmemh(INIT_FILE,mem_ram);
            end
            // Read-first on a same-address read/write; disabled reads hold data.
            // Reset clears the output only and suppresses writes that cycle.
            always_ff @(posedge clk) begin
                if(reset) rdata<=0;
                else if(ren) rdata<=mem_ram[word_addr];
            end
            for(genvar lane=0;lane<4;lane=lane+1) begin:g_byte
                always_ff @(posedge clk)
                    if(!reset && wen && byte_we[lane])
                        mem_ram[word_addr][lane*8+:8]<=aligned_wdata[lane*8+:8];
            end
        end
    endgenerate
endmodule
