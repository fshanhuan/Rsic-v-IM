`timescale 1ns / 1ps

/* =============================================================================
 * wifi_top.sv — EES-331 WiFi 透传 + 正弦波形（PL-only，已跑通）
 * -----------------------------------------------------------------------------
 * 数据链：FPGA -> UART(57600 8N1) -> WIFI232-A(AB17) -> WiFi(TCP Server :8899) -> PC
 *
 * 正确配置：发送脚 AB17、波特 57600（实测锁定，见 README）。
 *
 * 载荷（v2 波形）：每行 "S" + 4 位十六进制（16-bit 正弦样本）+ CR LF = 7 字节。
 *   正弦由 DDS（8-bit 相位累加 + 256 点 16-bit 正弦表）生成，无符号中心 0x8000。
 *   PC 端 relay.py 解析样本，网页用 canvas 画滚动波形。
 * ============================================================================= */
module wifi_top (
    input  logic        sys_clk,      // M19, 100 MHz
    input  logic        btn_rst_n,    // L18, 低有效

    output logic        wf_tx,        // AB17 -> 模块 RX（FPGA 发送）
    output logic        wf_reset,     // U19，低有效，置高 = 让模块运行
    input  logic        wf_rx,        // AA17 <- 模块 TX（本版未用，仅约束）

    output logic [6:0]  led,
    output logic        debug_dead
);

    assign wf_reset = 1'b1;   // 模块不复位

    // ---- 复位同步 ----
    logic [1:0] rs;
    always_ff @(posedge sys_clk) rs <= {rs[0], ~btn_rst_n};
    wire rst = rs[1];

    // ---- DDS：8-bit 相位累加 + 正弦表 ----
    localparam logic [7:0] PHASE_INC = 8'd3;   // 每样本步进，约 5 Hz
    logic [7:0]  phase;
    logic [15:0] sample;

    always_ff @(posedge sys_clk) begin
        if (rst) phase <= 8'd0;
        else if (line_go) phase <= phase + PHASE_INC;
    end

    sine_lut u_sine (.addr(phase), .dout(sample));

    // ---- 每 1 ms 发一个样本（实际速率由 57600 波特节流到 ~450/秒）----
    localparam int LINE_GAP = 100_000;   // 1 ms @ 100 MHz
    logic [19:0] gap_cnt;
    logic        line_go;
    always_ff @(posedge sys_clk) begin
        if (rst) begin
            gap_cnt <= 20'd0;
            line_go <= 1'b0;
        end else begin
            line_go <= 1'b0;
            if (gap_cnt == LINE_GAP) begin
                gap_cnt <= 20'd0;
                line_go <= 1'b1;
            end else begin
                gap_cnt <= gap_cnt + 20'd1;
            end
        end
    end

    // ---- 行内容：{ 'S', hex(sample[15:12..3:0]), CR, LF } = 7 字节 ----
    localparam [7:0] CR = 8'h0D, LF = 8'h0A;
    logic [2:0]  pos;

    function automatic logic [7:0] hex_asc(input logic [3:0] n);
        hex_asc = (n < 4'hA) ? (8'h30 + {4'b0, n}) : (8'h37 + {4'b0, n});
    endfunction

    logic [7:0] byte_out;
    always_comb begin
        case (pos)
            3'd0: byte_out = "S";
            3'd1: byte_out = hex_asc(sample[15:12]);
            3'd2: byte_out = hex_asc(sample[11:8]);
            3'd3: byte_out = hex_asc(sample[7:4]);
            3'd4: byte_out = hex_asc(sample[3:0]);
            3'd5: byte_out = CR;
            3'd6: byte_out = LF;
            default: byte_out = LF;
        endcase
    end

    // ---- 发送 FSM ----
    logic        tx_send;
    logic [7:0]  tx_data;
    logic        tx_busy;

    typedef enum logic [1:0] {W_IDLE, W_BYTE, W_WAIT} wstate_t;
    wstate_t wst;

    always_ff @(posedge sys_clk) begin
        if (rst) begin
            wst     <= W_IDLE;
            pos     <= 3'd0;
            tx_send <= 1'b0;
            tx_data <= 8'd0;
        end else begin
            tx_send <= 1'b0;
            case (wst)
                W_IDLE: begin
                    if (line_go) begin pos <= 3'd0; wst <= W_BYTE; end
                end
                W_BYTE: begin
                    if (!tx_busy) begin
                        tx_data <= byte_out;
                        tx_send <= 1'b1;
                        wst     <= W_WAIT;
                    end
                end
                W_WAIT: begin
                    if (!tx_busy) begin
                        if (pos == 3'd6) begin
                            wst <= W_IDLE;
                        end else begin
                            pos <= pos + 3'd1;
                            wst <= W_BYTE;
                        end
                    end
                end
                default: wst <= W_IDLE;
            endcase
        end
    end

    uart_tx #(
        .CLK_FREQ (100_000_000),
        .BAUD     (57_600)
    ) u_uart_tx (
        .clk  (sys_clk),
        .rst  (rst),
        .data (tx_data),
        .send (tx_send),
        .tx   (wf_tx),
        .busy (tx_busy)
    );

    // ---- LED：bit0 = 样本发送闪烁，bit6 = 心跳 ----
    logic [25:0] hb;
    always_ff @(posedge sys_clk) if (rst) hb <= 26'd0; else hb <= hb + 26'd1;

    assign led        = {hb[25], 5'b0, line_go};
    assign debug_dead = 1'b0;

    // 未用输入约束占位
    logic unused_wf_rx;
    assign unused_wf_rx = wf_rx;

endmodule
