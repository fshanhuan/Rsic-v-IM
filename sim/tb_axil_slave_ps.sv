`timescale 1ns / 1ps

/* =============================================================================
 * sim/tb_axil_slave_ps.sv -- offline proof that board/axil_slave.sv answers
 *                            *PS-style* AXI4-Lite timing, not just the friendly
 *                            same-cycle BFM used before.
 * -----------------------------------------------------------------------------
 * Why this TB exists
 *   On the board, PS accesses to 0x4001_xxxx never returned.  The RTL comment
 *   dated 2026-11-11 says the original bridge only accepted a write when
 *   AWVALID and WVALID were high in the SAME cycle, while a real Zynq
 *   M_AXI_GP0 (behind axi_protocol_converter) completes AW first and drives W
 *   one or more cycles later.  Before blaming clocks/reset/IP packaging/PS we
 *   must show, offline, which timing the RTL in this tree actually handles.
 *
 * What is covered (clock period = 20 ns, all DUT stimulus is driven with
 * non-blocking assignments at the falling edge, every handshake is sampled at
 * the rising edge, so no BFM/clock races):
 *   T1  write, AW and W in the same cycle                     -> OKAY
 *   T2  write, AW handshake finishes, W arrives gap cycles later (PS case) -> OKAY
 *   T3  read, only AR is issued and R is not accepted at once -> rvalid inside
 *       GNT_TMO cycles, legal rresp, rvalid held until rready
 *   T4  write then read back-to-back, AR already pending while B is outstanding
 *       -> both complete (checks the "!w_got" term of s_axil_arready, i.e. that
 *       a stale w_got cannot starve the read)
 *   T5  simple-bus slave never asserts m_gnt -> bvalid/SLVERR at GNT_TMO, the
 *       bridge releases the host and still works afterwards
 *
 * The simple-bus slave model is a small byte-enabled RAM that grants
 * combinationally (m_gnt = m_req & gnt_en) and returns read data one cycle
 * after the grant, matching the request/grant contract in the RTL header.
 *
 * Run:
 *   iverilog -g2012 -o /tmp/tb_axil_slave_ps.vvp sim/tb_axil_slave_ps.sv board/axil_slave.sv
 *   vvp /tmp/tb_axil_slave_ps.vvp
 *
 * Exit status is non-zero ($fatal) when any case fails.
 * ============================================================================= */
module tb_axil_slave_ps;

    localparam int CLK_T   = 20;   // 20 ns period
    localparam int GNT_TMO = 64;   // must match the DUT parameter below

    // ---------------- clock / reset ----------------
    logic aclk    = 1'b0;
    logic aresetn = 1'b0;
    always #(CLK_T/2) aclk = ~aclk;

    // ---------------- AXI4-Lite master side ----------------
    logic [31:0] awaddr  = 32'h0;
    logic [2:0]  awprot  = 3'b000;
    logic        awvalid = 1'b0;
    logic        awready;

    logic [31:0] wdata   = 32'h0;
    logic [3:0]  wstrb   = 4'h0;
    logic        wvalid  = 1'b0;
    logic        wready;

    logic [1:0]  bresp;
    logic        bvalid;
    logic        bready  = 1'b0;

    logic [31:0] araddr  = 32'h0;
    logic [2:0]  arprot  = 3'b000;
    logic        arvalid = 1'b0;
    logic        arready;

    logic [31:0] rdata;
    logic [1:0]  rresp;
    logic        rvalid;
    logic        rready  = 1'b0;

    // ---------------- simple-bus side ----------------
    logic [31:0] m_addr, m_wdata, m_rdata;
    logic        m_req, m_we, m_gnt, m_rvalid;
    logic [3:0]  m_wstrb;

    axil_slave #(.GNT_TMO(GNT_TMO)) u_dut (
        .aclk           (aclk),
        .aresetn        (aresetn),

        .s_axil_awaddr  (awaddr),
        .s_axil_awprot  (awprot),
        .s_axil_awvalid (awvalid),
        .s_axil_awready (awready),

        .s_axil_wdata   (wdata),
        .s_axil_wstrb   (wstrb),
        .s_axil_wvalid  (wvalid),
        .s_axil_wready  (wready),

        .s_axil_bresp   (bresp),
        .s_axil_bvalid  (bvalid),
        .s_axil_bready  (bready),

        .s_axil_araddr  (araddr),
        .s_axil_arprot  (arprot),
        .s_axil_arvalid (arvalid),
        .s_axil_arready (arready),

        .s_axil_rdata   (rdata),
        .s_axil_rresp   (rresp),
        .s_axil_rvalid  (rvalid),
        .s_axil_rready  (rready),

        .m_addr         (m_addr),
        .m_req          (m_req),
        .m_we           (m_we),
        .m_wdata        (m_wdata),
        .m_wstrb        (m_wstrb),
        .m_gnt          (m_gnt),
        .m_rvalid       (m_rvalid),
        .m_rdata        (m_rdata)
    );

    /* ---------- simple-bus slave: byte-enabled RAM, grant under TB control ---------- */
    logic [31:0] sb_mem [0:63];       // 256 bytes, indexed by m_addr[7:2]
    logic        gnt_en  = 1'b1;      // TB pulls low to emulate "never granted"
    logic        sb_rv   = 1'b0;
    logic [31:0] sb_rd   = 32'h0;

    assign m_gnt    = m_req & gnt_en;
    assign m_rvalid = sb_rv;
    assign m_rdata  = sb_rd;

    integer mi;
    initial begin
        for (mi = 0; mi < 64; mi = mi + 1) sb_mem[mi] = 32'h0;
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            sb_rv <= 1'b0;
            sb_rd <= 32'h0;
        end else begin
            sb_rv <= 1'b0;                       // one-cycle read return
            if (m_req && m_gnt) begin
                if (m_we) begin
                    if (m_wstrb[0]) sb_mem[m_addr[7:2]][7:0]   <= m_wdata[7:0];
                    if (m_wstrb[1]) sb_mem[m_addr[7:2]][15:8]  <= m_wdata[15:8];
                    if (m_wstrb[2]) sb_mem[m_addr[7:2]][23:16] <= m_wdata[23:16];
                    if (m_wstrb[3]) sb_mem[m_addr[7:2]][31:24] <= m_wdata[31:24];
                end else begin
                    sb_rd <= sb_mem[m_addr[7:2]];
                    sb_rv <= 1'b1;
                end
            end
        end
    end

    // ---------------- bookkeeping ----------------
    integer cyc = 0;
    always @(posedge aclk) if (aresetn) cyc <= cyc + 1;

    integer npass = 0, nfail = 0;
    integer cyc_aw = 0, cyc_w = 0;

    // captured from the simple-bus request phase
    logic        cap_req   = 1'b0;
    logic        cap_we    = 1'b0;
    logic [31:0] cap_addr  = 32'h0;
    logic [31:0] cap_wdata = 32'h0;
    logic [3:0]  cap_wstrb = 4'h0;

    task automatic chk(input string name, input bit cond);
        begin
            if (cond) begin
                npass = npass + 1;
                $display("  [PASS] %0s", name);
            end else begin
                nfail = nfail + 1;
                $display("  [FAIL] %0s", name);
            end
        end
    endtask

    task automatic show_resp(input string tag, input [1:0] r);
        begin
            if (r === 2'b00)      $display("      %0s = OKAY   (2'b00)", tag);
            else if (r === 2'b10) $display("      %0s = SLVERR (2'b10)", tag);
            else                  $display("      %0s = 2'b%0b (illegal/x)", tag, r);
        end
    endtask

    // Full internal snapshot; used at the exact cycle a wait gives up.
    task automatic dump_state(input string tag);
        begin
            $display("      [SNAP %0s] st=%0d aw_got=%0b w_got=%0b | m_req=%0b m_we=%0b m_gnt=%0b m_addr=%08h m_wdata=%08h m_wstrb=%0h",
                     tag, u_dut.st, u_dut.aw_got, u_dut.w_got,
                     m_req, m_we, m_gnt, m_addr, m_wdata, m_wstrb);
            $display("      [SNAP %0s] awready=%0b wready=%0b arready=%0b | bvalid=%0b bresp=2'b%0b bready=%0b | rvalid=%0b rresp=2'b%0b rready=%0b | tmo_cnt=%0d",
                     tag, awready, wready, arready,
                     bvalid, bresp, bready, rvalid, rresp, rready, u_dut.tmo_cnt);
            $display("      [SNAP %0s] awaddr_r=%08h wdata_q=%08h wstrb_q=%0h araddr_r=%08h | bresp_r=2'b%0b rresp_r=2'b%0b",
                     tag, u_dut.awaddr_r, u_dut.wdata_q, u_dut.wstrb_q,
                     u_dut.araddr_r, u_dut.bresp_r, u_dut.rresp_r);
        end
    endtask

    // Put the AXI side quiet between cases.
    task automatic bus_idle;
        begin
            @(negedge aclk);
            awvalid <= 1'b0;
            wvalid  <= 1'b0;
            bready  <= 1'b0;
            arvalid <= 1'b0;
            rready  <= 1'b0;
            repeat (2) @(posedge aclk);
        end
    endtask

    /* ---------- shared tail: wait for m_req, snapshot it, wait for bvalid ---------- */
    task automatic wait_req_and_b(output bit ok, output [1:0] resp_o, output integer lat);
        integer n;
        begin
            ok     = 1'b0;
            resp_o = 2'b00;
            lat    = -1;

            n = 0;
            @(posedge aclk); n = 1;
            while (!m_req && (n < 24)) begin @(posedge aclk); n = n + 1; end

            if (!m_req) begin
                $display("      ERROR: m_req never asserted within 24 cycles after write data was accepted");
                dump_state("no-m_req");
                @(negedge aclk);
                bready <= 1'b0;
            end else begin
                cap_req   = 1'b1;
                cap_we    = m_we;
                cap_addr  = m_addr;
                cap_wdata = m_wdata;
                cap_wstrb = m_wstrb;

                n = 0;
                @(posedge aclk); n = 1;
                while (!bvalid && (n < 260)) begin @(posedge aclk); n = n + 1; end

                if (!bvalid) begin
                    $display("      ERROR: bvalid never asserted within 260 cycles");
                    dump_state("no-bvalid");
                    @(negedge aclk);
                    bready <= 1'b0;
                end else begin
                    resp_o = bresp;
                    lat    = n;
                    @(negedge aclk);
                    bready <= 1'b0;
                    ok     = 1'b1;
                end
            end
        end
    endtask

    /* ---------- T1: AW and W in the same cycle ---------- */
    task automatic bfm_write_pair(input [31:0] a, input [31:0] d, input [3:0] be,
                                  output bit ok, output [1:0] resp_o, output integer lat);
        integer n;
        begin
            ok     = 1'b0;
            resp_o = 2'b00;
            lat    = -1;
            cap_req = 1'b0;

            @(negedge aclk);
            awaddr  <= a;
            awprot  <= 3'b000;
            awvalid <= 1'b1;
            wdata   <= d;
            wstrb   <= be;
            wvalid  <= 1'b1;

            @(posedge aclk);
            n = 1;
            while (!(awready && wready) && (n < 16)) begin @(posedge aclk); n = n + 1; end

            if (!(awready && wready)) begin
                $display("      ERROR: AW/W not accepted within 16 cycles (awready=%0b wready=%0b)", awready, wready);
                dump_state("aww-timeout");
                @(negedge aclk);
                awvalid <= 1'b0;
                wvalid  <= 1'b0;
            end else begin
                @(negedge aclk);
                awvalid <= 1'b0;
                wvalid  <= 1'b0;
                bready  <= 1'b1;
                wait_req_and_b(ok, resp_o, lat);
            end
        end
    endtask

    /* ---------- T2: AW handshakes, W arrives `gap` cycles later (PS / protocol converter) ---------- */
    task automatic bfm_write_split(input [31:0] a, input [31:0] d, input [3:0] be,
                                   input integer gap,
                                   output bit ok, output [1:0] resp_o,
                                   output integer lat, output integer sep);
        integer n, g;
        begin
            ok     = 1'b0;
            resp_o = 2'b00;
            lat    = -1;
            sep    = -1;
            cap_req = 1'b0;

            @(negedge aclk);
            awaddr  <= a;
            awprot  <= 3'b000;
            awvalid <= 1'b1;

            @(posedge aclk);
            n = 1;
            while (!awready && (n < 16)) begin @(posedge aclk); n = n + 1; end

            if (!awready) begin
                $display("      ERROR: AW not accepted within 16 cycles (awready=%0b, aw_got=%0b)",
                         awready, u_dut.aw_got);
                dump_state("aw-timeout");
                @(negedge aclk);
                awvalid <= 1'b0;
            end else begin
                cyc_aw = cyc;
                @(negedge aclk);
                awvalid <= 1'b0;

                for (g = 0; g < gap; g = g + 1) @(posedge aclk);

                @(negedge aclk);
                wdata  <= d;
                wstrb  <= be;
                wvalid <= 1'b1;

                @(posedge aclk);
                n = 1;
                while (!wready && (n < 16)) begin @(posedge aclk); n = n + 1; end

                if (!wready) begin
                    /* This is exactly the 11-22 board failure: AW was accepted,
                     * the host then thinks AW is done and sends W, but the slave
                     * keeps waiting for both at the same instant. */
                    $display("      ERROR: W not accepted %0d cycles after AW completed (the documented 11-22 bug)",
                             gap);
                    dump_state("w-timeout");
                    @(negedge aclk);
                    wvalid <= 1'b0;
                end else begin
                    cyc_w = cyc;
                    sep   = cyc_w - cyc_aw;
                    @(negedge aclk);
                    wvalid <= 1'b0;
                    bready <= 1'b1;
                    wait_req_and_b(ok, resp_o, lat);
                end
            end
        end
    endtask

    /* ---------- T3: read; R is not accepted for `hold` cycles ---------- */
    task automatic bfm_read(input [31:0] a, input integer hold,
                            output bit ok, output [31:0] d_o, output [1:0] resp_o,
                            output integer lat);
        integer n, h;
        begin
            ok     = 1'b0;
            d_o    = 32'h0;
            resp_o = 2'b00;
            lat    = -1;

            @(negedge aclk);
            araddr  <= a;
            arprot  <= 3'b000;
            arvalid <= 1'b1;
            rready  <= 1'b0;

            @(posedge aclk);
            n = 1;
            while (!arready && (n < 16)) begin @(posedge aclk); n = n + 1; end

            if (!arready) begin
                $display("      ERROR: AR not accepted within 16 cycles (arready=%0b)", arready);
                dump_state("ar-timeout");
                @(negedge aclk);
                arvalid <= 1'b0;
            end else begin
                @(negedge aclk);
                arvalid <= 1'b0;

                n = 0;
                @(posedge aclk); n = 1;
                while (!rvalid && (n < 200)) begin @(posedge aclk); n = n + 1; end

                if (!rvalid) begin
                    $display("      ERROR: rvalid not asserted within 200 cycles");
                    dump_state("no-rvalid");
                end else begin
                    lat    = n;
                    d_o    = rdata;
                    resp_o = rresp;
                    ok     = 1'b1;

                    for (h = 0; h < hold; h = h + 1) begin
                        @(posedge aclk);
                        if (!rvalid) begin
                            ok = 1'b0;
                            $display("      ERROR: rvalid dropped before rready (hold cycle %0d)", h);
                            dump_state("rvalid-drop");
                        end
                    end

                    @(negedge aclk);
                    rready <= 1'b1;
                    @(posedge aclk);
                    @(negedge aclk);
                    rready <= 1'b0;
                end
            end
        end
    endtask

    // per-case results
    bit          t1_ok, t2_ok, t3_ok, t4_ok, t5_ok;
    bit          w_ok, r_ok, t4_awok, t4_bok, t4_arok, t4_rok;
    logic [1:0]  w_resp, r_resp, t4_bresp, t4_rresp;
    logic [31:0] r_data, t4_rdata;
    integer      w_lat, r_lat, t2_sep, t4_blat, t4_arlat, t4_rlat;
    integer      n4;

    integer      i;
    initial begin
        $display("================================================================");
        $display(" tb_axil_slave_ps : PS-style AXI4-Lite timing vs board/axil_slave.sv");
        $display(" clk = %0d ns, GNT_TMO = %0d cycles", CLK_T, GNT_TMO);
        $display("================================================================");

        @(negedge aclk);
        aresetn <= 1'b1;
        repeat (4) @(posedge aclk);
        $display(" reset released at t=%0t", $time);

        /* ======================= T1 ======================= */
        $display("-- T1: write, AW and W in the same cycle --");
        bfm_write_pair(32'h4001_0040, 32'hDEAD_BEEF, 4'hF, w_ok, w_resp, w_lat);
        if (w_ok) begin
            $display("      m_req=1 seen, m_we=%0b m_addr=%08h m_wdata=%08h m_wstrb=%0h, bvalid after %0d cycle(s)",
                     cap_we, cap_addr, cap_wdata, cap_wstrb, w_lat);
            show_resp("T1 bresp", w_resp);
        end else begin
            dump_state("T1");
        end
        t1_ok = w_ok && (w_resp === 2'b00) && cap_req && cap_we &&
                (cap_addr === 32'h4001_0040) && (cap_wdata === 32'hDEAD_BEEF) &&
                (cap_wstrb === 4'hF);
        if (!t1_ok && w_ok) begin
            $display("      ERROR: request/response payload mismatch: we=%0b addr=%08h data=%08h strb=%0h resp=2'b%0b",
                     cap_we, cap_addr, cap_wdata, cap_wstrb, w_resp);
        end
        chk("T1 write: AW+W same cycle -> bvalid with OKAY", t1_ok);
        bus_idle();

        /* ======================= T2 ======================= */
        $display("-- T2: write, AW completes first, W arrives 5 cycles later (real PS behaviour) --");
        bfm_write_split(32'h4001_0044, 32'h1234_5678, 4'b1010, 5, w_ok, w_resp, w_lat, t2_sep);
        if (w_ok) begin
            $display("      AW->W handshake separation = %0d cycles, m_we=%0b m_addr=%08h m_wdata=%08h m_wstrb=%0h, bvalid after %0d cycle(s)",
                     t2_sep, cap_we, cap_addr, cap_wdata, cap_wstrb, w_lat);
            show_resp("T2 bresp", w_resp);
        end else begin
            dump_state("T2");
        end
        t2_ok = w_ok && (w_resp === 2'b00) && (t2_sep > 1) && cap_req && cap_we &&
                (cap_addr === 32'h4001_0044) && (cap_wdata === 32'h1234_5678) &&
                (cap_wstrb === 4'b1010);
        if (!t2_ok && w_ok) begin
            $display("      ERROR: split-channel write payload mismatch: sep=%0d we=%0b addr=%08h data=%08h strb=%0h resp=2'b%0b",
                     t2_sep, cap_we, cap_addr, cap_wdata, cap_wstrb, w_resp);
        end
        chk("T2 write: AW accepted one cycle, W accepted later -> OKAY", t2_ok);
        bus_idle();

        /* ======================= T3 ======================= */
        $display("-- T3: read, only AR is issued; R is not accepted for 8 cycles --");
        bfm_read(32'h4001_004C, 8, r_ok, r_data, r_resp, r_lat);
        if (r_ok) begin
            $display("      rvalid after %0d cycle(s) (limit %0d), rdata=%08h, rresp legal=%0b, held 8 cycles with rready=0",
                     r_lat, GNT_TMO, r_data, (r_resp === 2'b00) || (r_resp === 2'b10));
            show_resp("T3 rresp", r_resp);
        end else begin
            dump_state("T3");
        end
        t3_ok = r_ok && (r_lat <= GNT_TMO) && ((r_resp === 2'b00) || (r_resp === 2'b10)) &&
                (r_data === 32'h0);
        chk("T3 read: rvalid within GNT_TMO, legal rresp, held until rready", t3_ok);
        bus_idle();

        /* ======================= T4 ======================= */
        $display("-- T4: write then read back-to-back, AR pending while B is outstanding --");
        @(negedge aclk);
        awaddr  <= 32'h4001_0048;
        awprot  <= 3'b000;
        awvalid <= 1'b1;
        wdata   <= 32'hCAFE_0048;
        wstrb   <= 4'hF;
        wvalid  <= 1'b1;
        @(posedge aclk);
        t4_awok = (awready && wready);
        @(negedge aclk);
        awvalid <= 1'b0;
        wvalid  <= 1'b0;
        bready  <= 1'b1;
        araddr  <= 32'h4001_0048;
        arprot  <= 3'b000;
        arvalid <= 1'b1;

        wait_req_and_b(t4_bok, t4_bresp, t4_blat);
        $display("      write leg: bvalid after %0d cycle(s)", t4_blat);
        show_resp("T4 bresp", t4_bresp);

        n4 = 0;
        @(posedge aclk); n4 = 1;
        while (!arready && (n4 < 20)) begin @(posedge aclk); n4 = n4 + 1; end
        t4_arok = arready;
        t4_arlat = n4;
        if (!arready) begin
            $display("      ERROR: arready did not return after the write (read starved by stale w_got?)");
            dump_state("T4/arready");
            t4_rok = 1'b0;
            t4_rlat = -1;
            t4_rdata = 32'h0;
            t4_rresp = 2'b11;
        end else begin
            $display("      read leg: AR accepted %0d cycle(s) after the write response", n4);
            @(negedge aclk);
            arvalid <= 1'b0;
            n4 = 0;
            @(posedge aclk); n4 = 1;
            while (!rvalid && (n4 < 200)) begin @(posedge aclk); n4 = n4 + 1; end
            t4_rok   = rvalid;
            t4_rlat  = n4;
            t4_rdata = rdata;
            t4_rresp = rresp;
            if (rvalid) begin
                $display("      read leg: rvalid after %0d cycle(s), rdata=%08h", n4, rdata);
                show_resp("T4 rresp", rresp);
            end else begin
                dump_state("T4/no-rvalid");
            end
            @(negedge aclk);
            rready <= 1'b1;
            @(posedge aclk);
            @(negedge aclk);
            rready <= 1'b0;
        end

        t4_ok = t4_awok && t4_bok && (t4_bresp === 2'b00) && t4_arok && t4_rok &&
                (t4_rresp === 2'b00) && (t4_rdata === 32'hCAFE_0048);
        if (!t4_ok) dump_state("T4/final");
        chk("T4 write->read: both complete, no w_got starvation", t4_ok);
        bus_idle();

        /* ======================= T5 ======================= */
        $display("-- T5: write whose m_gnt is never asserted (slave dead) -> SLVERR at GNT_TMO --");
        @(negedge aclk);
        gnt_en <= 1'b0;
        @(negedge aclk);
        bfm_write_pair(32'h4001_0050, 32'h55AA_55AA, 4'hF, w_ok, w_resp, w_lat);
        if (w_ok) begin
            $display("      bvalid after %0d cycle(s) (expect %0d), bresp=2'b%0b",
                     w_lat, GNT_TMO, w_resp);
            show_resp("T5 bresp", w_resp);
        end else begin
            dump_state("T5");
        end
        t5_ok = w_ok && (w_resp === 2'b10) && (w_lat >= (GNT_TMO - 1)) && (w_lat <= (GNT_TMO + 2));

        repeat (2) @(posedge aclk);
        if (u_dut.st !== 3'd0) begin
            t5_ok = 1'b0;
            $display("      ERROR: bridge did not return to S_IDLE after the timeout response");
            dump_state("T5/after");
        end

        // and it must still work once grants come back (no permanent lockup)
        @(negedge aclk);
        gnt_en <= 1'b1;
        @(negedge aclk);
        bfm_write_pair(32'h4001_0054, 32'h0BAD_F00D, 4'hF, w_ok, w_resp, w_lat);
        bfm_read(32'h4001_0054, 0, r_ok, r_data, r_resp, r_lat);
        $display("      recovery: write bresp=2'b%0b, read rdata=%08h rresp=2'b%0b after %0d cycle(s)",
                 w_resp, r_data, r_resp, r_lat);
        if (!(w_ok && (w_resp === 2'b00) && r_ok && (r_resp === 2'b00) && (r_data === 32'h0BAD_F00D))) begin
            t5_ok = 1'b0;
            dump_state("T5/recovery");
        end
        chk("T5 write timeout: SLVERR at GNT_TMO, host released, bridge recovers", t5_ok);

        /* ======================= summary ======================= */
        $display("----------------------------------------------------------------");
        $display("== RESULT: %0d pass / %0d fail ==", npass, nfail);
        if (nfail != 0) begin
            $display("== FAIL: axil_slave does NOT survive PS AXI-Lite timing ==");
            $fatal;
        end else begin
            $display("== PASS: axil_slave survives PS AXI-Lite timing ==");
            $finish;
        end
    end

    // absolute watchdog: a hung handshake must never leave vvp running forever
    initial begin
        #2000000;
        $display("== WATCHDOG: simulation exceeded 2 ms ==");
        $display("== RESULT: %0d pass / %0d fail ==", npass, nfail);
        $fatal;
    end

    // keep unused warning-free (mirrors the DUT's own unused handling)
    wire _unused_tb = &{1'b0, awprot, arprot};

endmodule
