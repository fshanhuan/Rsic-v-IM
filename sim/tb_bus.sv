`timescale 1ns / 1ps

/* =============================================================================
 * tb_bus.sv — A1 总线化的板级冒烟测试（不需要 C 工具链）
 * -----------------------------------------------------------------------------
 * 载入 sim/bus_smoke.hex（由 sim/gen_bus_smoke.py 生成），检查四件事：
 *
 *   ① DRAM 写/读        → u_board.g_dram_single.dram_inst.mem_ram[0x4000] == 0xCAFE_0123
 *   ② 代码窗口读指令字   → 程序自己比较（读不到就跳 fail）
 *   ③ 代码窗口写         → u_board.irom_inst.mem[0x100] == 0xBEEF_0456
 *   ④ MMIO              → led == 7'h2A、UART 收到 "OK"
 *
 * ★ 为什么第 ② 条必须由程序自己比：读 mux 的回选是**纯译码**（hit_*），
 *   数据在请求的下一拍才有效 —— 如果用 sel_*（含 ren）门控，读回会变成 0。
 *   这个错误只有"真的读一次再比"才能抓出来。
 * ★ 为什么第 ③ 条直接查 BRAM 数组：DCache 是写直达，写回后缓存里也有这份数据，
 *   用 `lw` 读回来会命中缓存，**测不出总线写通路**。直接看数组才是真判据。
 * ★ 层次路径：sync_mem 的数组在**模块作用域**（mem_rom / mem_ram）；sync_mem_dp
 *   （IROM）的数组叫 `mem`，实例 irom_inst 已提到 generate 外（双核协同时改的）。
 *
 * 判据输出：[BUS-SMOKE] PASS / FAIL（regress 脚本靠这行判断）
 * ============================================================================= */
module tb_bus;

    /* ------------------------------ 时钟/复位 ------------------------------ */
    logic clk = 1'b0;
    logic rst_n = 1'b0;
    always #10 clk = ~clk;              // 20 ns 周期 = 50 MHz

    initial begin
        rst_n = 1'b0;
        #200;
        rst_n = 1'b1;
    end

    /* ------------------------------ DUT ----------------------------------- */
    logic       uart_tx;
    logic [6:0] led;

    /* ★★ 2026-12-07（K.2 收尸）：这里原来只接了 5 个端口 —— 台子停留在 v1 骨架
     * （git 2d2cc35 导入后再没动过），而 board_top 在 commit 2c306f1
     * （"rtl: the soft core was held in reset, and now it publishes"，2026-11-29，
     * 新增 board/rv_bridge.sv）多了 5 个**输入**（cpu_hold / irom_win_{we,addr,
     * wdata,rd}）+ 1 个输出（irom_win_rdata）；另外 EXT_MMIO 的 ext_rdata 也一直
     * 悬空（EXT_MMIO=0 时无害）。
     *
     * 为什么这是"4 项全红"的唯一根因（实测，不是推断）：
     *   悬空的输入在 iverilog 里是 z，而 board_top.sv:616
     *       cpu_rst_eff = cpu_rst | boot_busy | ps_hold | cpu_hold
     *   ⇒ cpu_rst_eff = 0|0|0|z = **x**：CPU 的复位语义（保持/同步释放）失效，
     *      一条指令都不退休 —— 探针实测 pc 恒 0、irom_en=x、irom_data=0，
     *      mcycle 照数 300088 拍却什么都没跑。于是 led / dram / imem / uart
     *      四条判据一起红（4 failed, 0 passed）。
     *   RTL 没病：board_top_ps_rec.sv 把 cpu_hold 接在 rv_bridge 上，
     *   tb_rv_dispatch_prog / tb_rv_deep_prog / tb_rv_zip_prog 都显式驱动了它。
     *   本台子只是"没有软核桥、也没有 PS"的一个纯 SoC 场景，所以正确的建模是
     *   **把窗口和 AXI 主机钉成 0**（等价于 board/rv_bridge.sv 的 hold_r 复位值 0，
     *   见 rv_bridge.sv:148），而不是让它们悬空。
     *
     * ★ 依据：board_top.sv:200-205（irom_win_* 端口契约）、board_top.sv:616
     *   （cpu_rst_eff 的定义点）、board_top.sv:86-90（PS_HOLD_INIT=0 就是"上电
     *   就该跑"的口径，记录仪板同一个用法）。IROM_BOOT=0（默认）时引导器整支不
     *   存在，所以本台子不需要发 'G' 帧，复位释放即开始取指。 */
    board_top #(
        .IROM_INIT    ("sim/bus_smoke.hex"),
        /* AXIL_EN=0（默认）时 ps_hold 被钉成 0（board_top.sv:888），这个参数在本台子
         * 里其实被常量折叠掉；显式写成 0 只是把"没有 PS 来放行"这件事写在脸上，
         * 与 tb_rv_dispatch_prog / tb_rv_zip_prog 的用法一致。 */
        .PS_HOLD_INIT (1'b0)
    ) u_board (
        .sys_clk   (clk),
        .btn_rst_n (rst_n),
        .uart_rx   (1'b1),              // 本测试不需要串口输
        .uart_tx   (uart_tx),
        .led       (led),
        .irq_ps    (),
        /* ---- 没有 AXI 主机（AXIL_EN=0 时这些口本来也被忽略）---- */
        .axil_aclk     (clk),
        .axil_aresetn  (rst_n),
        .s_axil_awaddr (32'b0), .s_axil_awprot (3'b0), .s_axil_awvalid (1'b0),
        .s_axil_wdata  (32'b0), .s_axil_wstrb  (4'b0), .s_axil_wvalid  (1'b0),
        .s_axil_bready (1'b0),
        .s_axil_araddr (32'b0), .s_axil_arprot (3'b0), .s_axil_arvalid (1'b0),
        .s_axil_rready (1'b0),
        /* ---- 记录仪 MMIO 扩展口：本台子不用（EXT_MMIO=0）---- */
        .ext_we    (), .ext_idx (), .ext_wdata (),
        .ext_rdata (32'b0),
        /* ---- ★ 软核桥窗口：按"没有 rv_bridge"建模（hold=0，窗口全关）----
         * 悬空会让 cpu_hold=z 把 CPU 按死在复位里（见上面的根因说明）。 */
        .cpu_hold        (1'b0),
        .irom_win_we     (1'b0),
        .irom_win_addr   (32'b0),
        .irom_win_wdata  (32'b0),
        .irom_win_rd     (1'b0),
        .irom_win_rdata  ()
    );

    /* --------------------------- UART 接收模型 -----------------------------
     * 115200 @ 50 MHz 434.03 位。起始位下降沿同步，半位后开始采样     * ------------------------------------------------------------------- */
    localparam integer BIT = 434;

    integer  st = 0;
    integer  cnt = 0;
    integer  nbit = 0;
    logic [7:0] sh = 8'h00;
    logic [7:0] rx_byte = 8'h00;
    logic       rx_valid = 1'b0;

    always @(posedge clk) begin
        rx_valid <= 1'b0;
        if (!rst_n) begin
            st <= 0; cnt <= 0; nbit <= 0;
        end else begin
            case (st)
                0: if (!uart_tx) begin st <= 1; cnt <= 0; nbit <= 0; end
                1: if (cnt == (BIT / 2 - 1)) begin st <= 2; cnt <= 0; end
                   else                       cnt <= cnt + 1;
                2: if (cnt == (BIT - 1)) begin
                       cnt <= 0;
                       sh[nbit] <= uart_tx;
                       if (nbit == 7) st <= 3;
                       else           nbit <= nbit + 1;
                   end else cnt <= cnt + 1;
                3: begin
                       rx_byte  <= sh;
                       rx_valid <= 1'b1;
                       st <= 4;                 // 先等停止位，再重新武
    cnt <= 0;
                   end
                // 停止位等待：采样bit7 时线还停在数据位上，如果直接st=0
    //   会把这个"残留的数据位"当成下一帧的起始位，解出 0xFF / 0x2D 这类
                //   假字节（实测踩过）。这里要求线连续高半个位才认为可以重新找起始位
    4: begin
                       if (!uart_tx)      cnt <= 0;
                       else if (cnt == (BIT / 2)) begin st <= 0; cnt <= 0; end
                       else               cnt <= cnt + 1;
                   end
                default: st <= 0;
            endcase
        end
    end

    /* ------------------------------ 收字-------------------------------- */
    logic [7:0] got [0:7];
    integer nrecv = 0;

    always @(posedge clk) begin
        if (rx_valid && nrecv < 8) begin
            got[nrecv] <= rx_byte;
            nrecv      <= nrecv + 1;
            $display("[BUS-SMOKE] uart byte %0d = 0x%02x", nrecv, rx_byte);
        end
    end

    /* ------------------------------ 拍计-------------------------------- */
    integer cycles = 0;
    always @(posedge clk) cycles <= cycles + 1;

    /* --------------------------- 调试：总线事件 ---------------------------- */
    logic        we_dram_d = 1'b0;
    logic        re_code_d = 1'b0;
    logic [14:0] wa_d = 15'd0;
    logic [15:0] ca_d = 16'd0;

    always @(posedge clk) begin
        we_dram_d <= u_board.bus_we_dram;
        re_code_d <= u_board.bus_re_code;
        wa_d      <= u_board.perip_addr[16:2];
        ca_d      <= u_board.perip_addr[17:2];
    end

    always @(posedge clk) begin
        if (rst_n && u_board.bus_we_dram)
            $display("[DBG] we_dram t=%0t addr=%h wd=%h mask=%b", $time,
                     u_board.perip_addr, u_board.perip_wdata, u_board.perip_mask);
        if (rst_n && u_board.bus_we_code)
            $display("[DBG] we_code t=%0t addr=%h wd=%h", $time,
                     u_board.perip_addr, u_board.perip_wdata);
        if (rst_n && u_board.bus_we_mmio)
            $display("[DBG] we_mmio t=%0t addr=%h wd=%h", $time,
                     u_board.perip_addr, u_board.perip_wdata);
        if (we_dram_d)
            $display("[DBG] after-write g_dram_single.dram_inst.mem_ram[%0h]=%h", wa_d,
                     u_board.g_dram_single.dram_inst.mem_ram[wa_d]);
        if (re_code_d)
            $display("[DBG] after-read  perip_rdata=%h (code word %0h)",
                     u_board.perip_rdata, ca_d);
        // 20 万拍打一PC，用来区循环次数对但每圈很慢" vs "循环跑爆
        if ((cycles % 200_000) == 0 && cycles != 0)
            $display("[DBG] t=%0t pc=%h", $time, u_board.debug_wb_pc);
    end

    /* ------------------------------ 判据 ---------------------------------- */
    integer nfail = 0;
    integer npass = 0;
    logic [31:0] dram_w, imem_w;

    task automatic chk(input bit cond, input string name);
        begin
            if (cond) begin npass = npass + 1; $display("[BUS-SMOKE]   [PASS] %0s", name); end
            else      begin nfail = nfail + 1; $display("[BUS-SMOKE]   [FAIL] %0s", name); end
        end
    endtask

    initial begin
        // 等程序跑完：收到 2 个字符，或最6 ms（远大于 2 个字符的 174 us
    wait ((nrecv >= 2) || (cycles > 300_000));
        #2000;                          // 让最后一个写落地

        dram_w = u_board.g_dram_single.dram_inst.mem_ram[32'h4000];           // 0x1_0000 / 4
        imem_w = u_board.irom_inst.mem[32'h100];     // 0x400 / 4

        $display("[BUS-SMOKE] led=0x%02x  dram[0x1000]=0x%08x  imem[0x100]=0x%08x  nrecv=%0d",
                 led, dram_w, imem_w, nrecv);
        $display("[BUS-SMOKE] cycles=%0d  mcycle=%0d  t=%0t  pc=%h",
                 cycles, u_board.debug_mcycle, $time, u_board.debug_wb_pc);

        chk(led == 7'h2A,                                          "LED write via we_mmio (0x2A)");
        chk(dram_w == 32'hCAFE_0123,                               "DRAM write+read via bus (0xCAFE_0123)");
        chk(imem_w == 32'hBEEF_0456,                               "code-window write via we_code (0xBEEF_0456)");
        chk((nrecv == 2) && (got[0] == 8'h4F) && (got[1] == 8'h4B), "UART TXDATA writes -> OK");

        if (nfail == 0) $display("[BUS-SMOKE] PASS  (%0d/%0d)", npass, npass + nfail);
        else            $display("[BUS-SMOKE] FAIL  (%0d failed, %0d passed)", nfail, npass);
        // _diag/regress.ps1 Run-Vvp 用的标准判据标签
        $display("[BUS-SMOKE-SELFCHECK] status=%s", (nfail == 0) ? "PASS" : "FAIL");
        $finish;
    end

endmodule
