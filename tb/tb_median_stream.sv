`timescale 1ns / 1ps

// -----------------------------------------------------------------------------
// tb_median_stream.sv
//
// Self-checking testbench for median_stream.
//
//   Reference model
//     Input pixels are collected per row.  When a row's eol beat is accepted,
//     the row is filtered with the configuration latched at its sof and the
//     complete expected row is appended to a row queue together with its
//     length.  The DUT streams results before eol arrives, so the checker
//     collects output beats into a row buffer and, on m_eol, compares the whole
//     completed row with the next expected row.  This checks, per row:
//       - the number of results equals the number of input pixels,
//       - every median value is correct for the active width and padding,
//       - m_sof / m_eol framing is present exactly where expected,
//       - rows do not interleave (no tail pixel of one row in the next).
//
//   Stimulus
//     * every row length 1..10 in all four configurations;
//     * random line-by-line configuration switches;
//     * short rows (1..4) immediately followed by long rows;
//     * random multi-cycle backpressure, including at row boundaries;
//     * configuration changes in the middle of a row (must be ignored);
//     * moving-impulse patterns and long rows for waveform inspection.
//
//   All stimulus is applied on falling edges and sampled on rising edges, so
//   there are no sampling races.
// -----------------------------------------------------------------------------

module tb_median_stream;

    localparam integer PIX_W = 8;
    localparam integer MAXL  = 64;
    localparam integer QMAX  = 20000;   // max queued values (rows are short)

    reg clk = 1'b0;
    reg rst_n = 1'b0;

    reg              cfg_win5 = 1'b0;
    reg              cfg_pad_zero = 1'b0;

    reg  [PIX_W-1:0] s_data = '0;
    reg              s_valid = 1'b0;
    reg              s_sof = 1'b0;
    reg              s_eol = 1'b0;
    wire             s_ready;

    wire [PIX_W-1:0] m_data;
    wire             m_valid;
    wire             m_sof;
    wire             m_eol;
    reg              m_ready = 1'b0;

    reg debug = 1'b0;

    // PIX_W defaults to 8 in the DUT, so no parameter override is needed and
    // the same instantiation elaborates against both the RTL and the gate
    // netlist produced by Yosys.
    median_stream dut (
        .clk(clk), .rst_n(rst_n),
        .cfg_win5(cfg_win5), .cfg_pad_zero(cfg_pad_zero),
        .s_data(s_data), .s_valid(s_valid), .s_sof(s_sof), .s_eol(s_eol),
        .s_ready(s_ready),
        .m_data(m_data), .m_valid(m_valid), .m_sof(m_sof), .m_eol(m_eol),
        .m_ready(m_ready)
    );

    always #5 clk = ~clk;

    // -------------------------------------------------------------------------
    // Expected rows
    // -------------------------------------------------------------------------
    reg [PIX_W-1:0] exp_val   [0:QMAX-1];
    integer         exp_start [0:QMAX-1];
    integer         exp_len   [0:QMAX-1];
    integer         exp_rows  = 0;
    integer         exp_wp    = 0;
    integer         exp_cmp   = 0;   // rows compared so far

    reg [PIX_W-1:0] cap_row [0:MAXL-1];
    integer cap_len = 0;
    reg     cap_win5 = 1'b0, cap_padz = 1'b0;

    integer errors  = 0;
    integer checks  = 0;
    integer rows_in = 0;

    function automatic integer imin(input integer a, input integer b);
        imin = (a < b) ? a : b;
    endfunction

    function automatic integer imax(input integer a, input integer b);
        imax = (a > b) ? a : b;
    endfunction

    // Median of the window centred on k of a row of `len` pixels.
    function automatic [PIX_W-1:0] model_pix;
        input integer k;
        input integer len;
        input         win5;
        input         padz;
        integer n, t, idx, i, j;
        reg [PIX_W-1:0] tmp;
        reg [PIX_W-1:0] v [0:4];
        begin
            n = win5 ? 5 : 3;
            for (t = 0; t < n; t = t + 1) begin
                idx = win5 ? (k - 2 + t) : (k - 1 + t);
                if (idx < 0 || idx > len-1) begin
                    v[t] = padz ? {PIX_W{1'b0}}
                                : cap_row[imax(0, imin(len-1, idx))];
                end else begin
                    v[t] = cap_row[idx];
                end
            end
            for (i = 0; i < n; i = i + 1)
                for (j = 0; j < n-1-i; j = j + 1)
                    if (v[j] > v[j+1]) begin
                        tmp = v[j]; v[j] = v[j+1]; v[j+1] = tmp;
                    end
            model_pix = v[n/2];
        end
    endfunction

    task automatic model_enqueue_row;
        integer k;
        begin
            if (cap_len == 0) begin
                $display("FAIL @%0t: captured empty row", $time);
                errors = errors + 1;
            end
            if (exp_rows >= QMAX) begin
                $display("FATAL: expected-row queue overflow");
                $finish;
            end
            exp_start[exp_rows] = exp_wp;
            exp_len[exp_rows]   = cap_len;
            for (k = 0; k < cap_len; k = k + 1) begin
                exp_val[exp_wp] = model_pix(k, cap_len, cap_win5, cap_padz);
                exp_wp = exp_wp + 1;
            end
            if (debug) $display("[dbg %0t] row_in len=%0d win5=%0b padz=%0b",
                                $time, cap_len, cap_win5, cap_padz);
            rows_in = rows_in + 1;
            exp_rows = exp_rows + 1;
            cap_len = 0;
        end
    endtask

    // Input capture + protocol sanity.
    always @(posedge clk) begin
        if (rst_n && s_valid) begin
            if (s_ready === 1'b1) begin
                if (s_sof && cap_len != 0) begin
                    $display("FAIL @%0t: sof while previous row still active",
                             $time);
                    errors = errors + 1;
                end
                if (!s_sof && cap_len == 0) begin
                    $display("FAIL @%0t: first beat of a row lacks sof", $time);
                    errors = errors + 1;
                end
                if (s_sof) begin
                    cap_len  = 0;
                    cap_win5 = cfg_win5;
                    cap_padz = cfg_pad_zero;
                end
                if (cap_len >= MAXL) begin
                    $display("FATAL: input row longer than bench buffer");
                    $finish;
                end
                cap_row[cap_len] = s_data;
                cap_len = cap_len + 1;
                if (s_eol) model_enqueue_row();
            end
        end
    end

    // -------------------------------------------------------------------------
    // Output row checker
    // -------------------------------------------------------------------------
    reg [PIX_W-1:0] act_row [0:MAXL-1];
    integer act_len = 0;
    reg     act_open = 1'b0;

    integer k, base;
    reg     row_ok;

    always @(posedge clk) begin
        if (rst_n && m_valid && m_ready) begin
            checks = checks + 1;

            // framing checks
            if (m_sof && act_open) begin
                $display("FAIL @%0t: m_sof before previous output row closed",
                         $time);
                errors = errors + 1;
            end
            if (m_sof) begin
                act_len  = 0;
                act_open = 1'b1;
            end
            if (!act_open) begin
                $display("FAIL @%0t: output beat outside a row", $time);
                errors = errors + 1;
                act_open = 1'b1;   // recover
            end
            if (act_len >= MAXL) begin
                $display("FATAL: output row longer than bench buffer");
                $finish;
            end
            act_row[act_len] = m_data;
            act_len = act_len + 1;

            if (debug)
                $display("[dbg %0t] out %0d sof=%0b eol=%0b (row pos %0d)",
                         $time, m_data, m_sof, m_eol, act_len-1);

            if (m_eol) begin
                row_ok = 1'b1;
                if (exp_cmp >= exp_rows) begin
                    $display("FAIL @%0t: output row %0d but only %0d expected",
                             $time, exp_cmp, exp_rows);
                    errors = errors + 1;
                end else begin
                    if (act_len != exp_len[exp_cmp]) begin
                        $display("FAIL @%0t: row %0d length %0d, expected %0d",
                                 $time, exp_cmp, act_len, exp_len[exp_cmp]);
                        errors = errors + 1;
                    end
                    base = exp_start[exp_cmp];
                    for (k = 0; k < ((act_len < exp_len[exp_cmp]) ? act_len
                                                                  : exp_len[exp_cmp]);
                         k = k + 1) begin
                        if (act_row[k] !== exp_val[base + k]) begin
                            $display("FAIL @%0t: row %0d pixel %0d = %0d, expected %0d",
                                     $time, exp_cmp, k, act_row[k],
                                     exp_val[base + k]);
                            errors = errors + 1;
                            row_ok = 1'b0;
                        end
                    end
                    exp_cmp = exp_cmp + 1;
                end
                act_len  = 0;
                act_open = 1'b0;
                if (debug && row_ok)
                    $display("[dbg %0t] row_out #%0d len=%0d ok",
                             $time, exp_cmp-1, act_len);
            end
        end
    end

    // -------------------------------------------------------------------------
    // Stimulus helpers (driven on falling edges)
    // -------------------------------------------------------------------------
    integer seed = 32'h00C0FFEE;

    task automatic send_beat(input [PIX_W-1:0] d, input bit sof, input bit eol);
        begin
            @(negedge clk);
            s_data  = d;
            s_sof   = sof;
            s_eol   = eol;
            s_valid = 1'b1;
            @(posedge clk);
            while (s_ready !== 1'b1) @(posedge clk);
            @(negedge clk);
            s_valid = 1'b0;
            s_sof   = 1'b0;
            s_eol   = 1'b0;
        end
    endtask

    task automatic send_row(input integer len, input integer max_gap);
        integer i;
        begin
            for (i = 0; i < len; i = i + 1) begin
                send_beat($urandom(seed), (i == 0), (i == len-1));
                if (max_gap > 0 && i != len-1)
                    repeat ($urandom(seed) % (max_gap+1)) @(negedge clk);
            end
        end
    endtask

    reg ready_rand_en = 1'b0;
    reg ready_manual  = 1'b0;      // m_ready driven by the test body
    always @(posedge clk) begin
        if (!rst_n) m_ready <= 1'b0;
        else if (ready_manual) ;     // test body owns m_ready
        else if (ready_rand_en) m_ready <= (($urandom(seed) % 5) != 0);
        else m_ready <= 1'b1;
    end

    task automatic drain;
        integer guard;
        begin
            ready_rand_en = 1'b0;
            guard = 0;
            while ((exp_cmp < exp_rows || m_valid === 1'b1 || act_open === 1'b1)
                   && guard < 100000) begin
                @(posedge clk);
                guard = guard + 1;
            end
            if (exp_cmp != exp_rows) begin
                $display("FAIL: drain timeout (%0d/%0d rows compared)",
                         exp_cmp, exp_rows);
                errors = errors + 1;
            end
            repeat (2) @(posedge clk);
        end
    endtask

    task automatic set_cfg(input bit w5, input bit pz);
        begin
            @(negedge clk);
            cfg_win5     = w5;
            cfg_pad_zero = pz;
        end
    endtask

    // -------------------------------------------------------------------------
    // Test sequence
    // -------------------------------------------------------------------------
    integer len, i, cfgv;

    initial begin
`ifdef GATE_SIM
        $dumpfile("build/tb_gate.vcd");
`else
        $dumpfile("build/tb_median_stream.vcd");
`endif
        // Only the handshake, pixel and row-state signals are dumped: keeps the
        // waveform readable and lets tools/wave_audit.py recompute row lengths
        // and medians straight from the pins.
        $dumpvars(0, tb_median_stream.clk);
        $dumpvars(0, tb_median_stream.rst_n);
        $dumpvars(0, tb_median_stream.cfg_win5);
        $dumpvars(0, tb_median_stream.cfg_pad_zero);
        $dumpvars(0, tb_median_stream.s_data);
        $dumpvars(0, tb_median_stream.s_valid);
        $dumpvars(0, tb_median_stream.s_sof);
        $dumpvars(0, tb_median_stream.s_eol);
        $dumpvars(0, tb_median_stream.s_ready);
        $dumpvars(0, tb_median_stream.m_data);
        $dumpvars(0, tb_median_stream.m_valid);
        $dumpvars(0, tb_median_stream.m_sof);
        $dumpvars(0, tb_median_stream.m_eol);
        $dumpvars(0, tb_median_stream.m_ready);
`ifdef WAVE_INTERNAL
        // Internal state is only present in the RTL build.
        $dumpvars(0, tb_median_stream.dut.state);
        $dumpvars(0, tb_median_stream.dut.win5_l);
        $dumpvars(0, tb_median_stream.dut.padz_l);
        $dumpvars(0, tb_median_stream.dut.beat_cnt);
        $dumpvars(0, tb_median_stream.dut.emit_cnt);
        $dumpvars(0, tb_median_stream.dut.fifo_cnt);
`endif

        rst_n = 1'b0;
        repeat (6) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;
        repeat (2) @(posedge clk);

        // ---- 1) every length 1..10 in every configuration ----------------
        $display("== test 1: lengths 1..10 x 4 configs, gapped input");
        for (cfgv = 0; cfgv < 4; cfgv = cfgv + 1) begin
            set_cfg(cfgv[1], cfgv[0]);
            for (len = 1; len <= 10; len = len + 1) begin
                send_row(len, 3);
                drain();
            end
        end

        // ---- 2) configuration switches line by line -----------------------
        $display("== test 2: line-by-line configuration switches");
        for (i = 0; i < 20; i = i + 1) begin
            cfgv = $urandom(seed);
            set_cfg(cfgv[1], cfgv[0]);
            send_row(1 + ($urandom(seed) % 20), 2);
            drain();
        end

        // ---- 3) short rows tight against long rows ------------------------
        $display("== test 3: short rows immediately followed by long rows");
        set_cfg(1, 0);
        send_row(1, 0);  send_row(40, 0);
        set_cfg(0, 1);
        send_row(2, 0);  send_row(33, 0);
        set_cfg(1, 1);
        send_row(3, 0);  send_row(17, 0);
        set_cfg(0, 0);
        send_row(4, 0);  send_row(24, 0);
        set_cfg(1, 0);
        send_row(1, 0);  send_row(1, 0);  send_row(5, 0);  send_row(1, 0);
        drain();

        // ---- 4) backpressure stress ---------------------------------------
        $display("== test 4: random multi-cycle backpressure");
        seed = 32'h1234_5678;
        ready_rand_en = 1'b1;
        for (i = 0; i < 60; i = i + 1) begin
            cfgv = $urandom(seed);
            set_cfg(cfgv[1], cfgv[0]);
            send_row(1 + ($urandom(seed) % 24), 2);
        end
        drain();
        ready_rand_en = 1'b0;

        // ---- 5) configuration changed mid-row must be ignored -------------
        $display("== test 5: mid-row configuration changes are ignored");
        fork
            begin : row_sender
                set_cfg(0, 0);
                send_row(12, 2);
            end
            begin : cfg_stomper
                repeat (8) @(negedge clk);
                cfg_win5     = 1'b1;
                cfg_pad_zero = 1'b1;
                repeat (10) @(negedge clk);
                cfg_win5     = 1'b0;
                cfg_pad_zero = 1'b1;
            end
        join
        drain();
        set_cfg(1, 1);
        send_row(10, 0);
        drain();

        // ---- 6) moving-impulse patterns -----------------------------------
        $display("== test 6: moving impulse");
        begin : impulse
            integer p;
            cfgv = 3;                   // 5-tap, zero padding
            set_cfg(1, 1);
            for (i = 0; i < 8; i = i + 1) begin
                for (p = 0; p < 9; p = p + 1)
                    send_beat((p == i) ? 8'hFF : 8'h00, (p == 0), (p == 8));
                drain();
            end
        end

        // ---- 7) long rows for waveform inspection -------------------------
        $display("== test 7: long rows, one per configuration");
        for (cfgv = 0; cfgv < 4; cfgv = cfgv + 1) begin
            set_cfg(cfgv[1], cfgv[0]);
            send_row(48, 1);
            drain();
        end

        // ---- 8) deterministic long stalls ---------------------------------
        $display("== test 8: long ready stalls at row boundaries and mid-row");
        set_cfg(1, 0);
        ready_rand_en = 1'b0;
        ready_manual  = 1'b1;
        m_ready = 1'b0;
        fork
            begin : stall_row
                send_row(1, 0);
                send_row(12, 0);
                send_row(3, 0);
                send_row(25, 0);
            end
            begin : stall_ctl
                repeat (3) @(negedge clk);   m_ready = 1'b1;
                repeat (1) @(negedge clk);   m_ready = 1'b0;
                repeat (40) @(negedge clk);  m_ready = 1'b1;   // long hold
                repeat (5) @(negedge clk);   m_ready = 1'b0;
                repeat (2) @(negedge clk);   m_ready = 1'b1;
                repeat (17) @(negedge clk);  m_ready = 1'b0;
                repeat (1) @(negedge clk);   m_ready = 1'b1;
            end
        join
        ready_manual = 1'b0;
        drain();

        // ---- 9) configuration changed right after eol ---------------------
        // cfg is allowed to move any time between the last valid beat of a row
        // and the next sof, so the new value must apply to the next row even
        // though the current row's results are still being drained.
        $display("== test 9: configuration changed after eol applies to next row");
        set_cfg(0, 0);
        send_row(7, 0);                       // row A, config 3-tap/replicate
        @(negedge clk);
        set_cfg(1, 1);                        // before A's results are drained
        send_row(9, 0);                       // row B, config 5-tap/zero
        @(negedge clk);
        set_cfg(0, 1);
        send_row(4, 0);                       // row C, config 3-tap/zero
        drain();

        // ---- 10) random seeds ---------------------------------------------
        $display("== test 10: randomized seeds");
        for (i = 0; i < 5; i = i + 1) begin
            seed = 32'hA5A5_0000 + i;
            ready_rand_en = 1'b1;
            for (cfgv = 0; cfgv < 8; cfgv = cfgv + 1) begin
                set_cfg($urandom(seed) & 1, $urandom(seed) & 1);
                send_row(1 + ($urandom(seed) % MAXL), 2);
            end
            drain();
        end
        ready_rand_en = 1'b0;

        repeat (4) @(posedge clk);
        if (errors == 0 && exp_cmp == exp_rows) begin
            $display("PASS: %0d output checks, %0d rows", checks, rows_in);
        end else begin
            $display("FAIL: %0d errors, %0d checks, %0d rows (%0d compared)",
                     errors, checks, rows_in, exp_cmp);
        end
        $finish;
    end

    initial begin
        #10_000_000;
        $display("FAIL: timeout");
        $finish;
    end

endmodule
