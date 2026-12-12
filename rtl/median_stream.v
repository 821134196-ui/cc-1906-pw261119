// -----------------------------------------------------------------------------
// median_stream.v
//
// Streaming 1-D median filter for 8-bit greyscale pixel rows.
//
//   Input framing : s_sof marks the first pixel of a row, s_eol the last one.
//                   Both are accepted together with their pixel beat, so
//                   sof & eol is legal for a one-pixel row.
//   Output framing: exactly one result per accepted input pixel, m_sof on the
//                   first result of a row and m_eol on the last one.
//   Window        : 3 taps  (x[k-1], x[k], x[k+1]) or
//                   5 taps  (x[k-2] .. x[k+2]), selected by cfg_win5.
//   Edges         : cfg_pad_zero = 0 replicates the first/last pixel of the row,
//                   cfg_pad_zero = 1 pads with zero.  Rows shorter than the
//                   window are padded the same way, so the result length always
//                   equals the input length.
//   Configuration : cfg_win5 and cfg_pad_zero are sampled on the sof beat of a
//                   row and held for that whole row (including its tail flush).
//                   A change while a row is in flight therefore cannot affect
//                   it; it takes effect on the next sof.
//   Backpressure  : results are pushed into a small fall-through FIFO and the
//                   input handshake is throttled when it fills.  m_ready may be
//                   low for any number of cycles, in the middle of a row or at
//                   a row boundary; the tap pipeline only advances on accepted
//                   beats, so the window never slips and no pixel of the
//                   previous row can leak into the next one.
//
// Implementation
//   A five-deep shift register holds the current taps; one median is computed
//   per accepted beat and enqueued.  Because x[k+2] is needed for result k, the
//   first result is enqueued on the third accepted beat, and the last two
//   results of a row are produced from a short tail flush with the right-hand
//   padding value after eol has been accepted.  The two outer shift slots are
//   pre-loaded with the left-hand padding value on the first beat, which makes
//   the same datapath cover both short rows and edge padding.
//
//   Both a 3-tap and a 5-tap median are evaluated in parallel from the same
//   taps and the row's latched configuration selects the result.  The 5-input
//   median is a 9-comparator sorting network (checked against the zero-one
//   principle over all 32 binary inputs); the 3-input median is the usual
//   3-comparator network.
// -----------------------------------------------------------------------------

`default_nettype none
`timescale 1ns / 1ps

module median_stream #(
    parameter integer PIX_W = 8
) (
    input  wire             clk,
    input  wire             rst_n,

    // Run-time configuration, sampled at sof.
    input  wire             cfg_win5,      // 1 = 5-tap, 0 = 3-tap
    input  wire             cfg_pad_zero,  // 1 = zero padding, 0 = replicate

    // Pixel input
    input  wire [PIX_W-1:0] s_data,
    input  wire             s_valid,
    input  wire             s_sof,
    input  wire             s_eol,
    output wire             s_ready,

    // Pixel output
    output wire [PIX_W-1:0] m_data,
    output wire             m_valid,
    output wire             m_sof,
    output wire             m_eol,
    input  wire             m_ready
);

    // -------------------------------------------------------------------------
    // Median cells
    // -------------------------------------------------------------------------
    // Compare-and-swap lanes i and j of a packed 5-lane vector, ascending.
    function automatic [5*PIX_W-1:0] cas5;
        input [5*PIX_W-1:0] d;
        input integer       i;
        input integer       j;
        reg   [5*PIX_W-1:0] v;
        begin
            v = d;
            if (v[i*PIX_W +: PIX_W] > v[j*PIX_W +: PIX_W]) begin
                v[i*PIX_W +: PIX_W] = d[j*PIX_W +: PIX_W];
                v[j*PIX_W +: PIX_W] = d[i*PIX_W +: PIX_W];
            end
            cas5 = v;
        end
    endfunction

    // 5-input median: lane 2 of a 9-comparator sorting network.
    function automatic [PIX_W-1:0] median5;
        input [PIX_W-1:0] i0;
        input [PIX_W-1:0] i1;
        input [PIX_W-1:0] i2;
        input [PIX_W-1:0] i3;
        input [PIX_W-1:0] i4;
        reg   [5*PIX_W-1:0] v;
        begin
            v = {i4, i3, i2, i1, i0};
            v = cas5(v, 0, 1);
            v = cas5(v, 3, 4);
            v = cas5(v, 2, 4);
            v = cas5(v, 2, 3);
            v = cas5(v, 1, 4);
            v = cas5(v, 0, 3);
            v = cas5(v, 0, 2);
            v = cas5(v, 1, 3);
            v = cas5(v, 1, 2);
            median5 = v[2*PIX_W +: PIX_W];
        end
    endfunction

    // 3-input median, 3 comparators.
    function automatic [PIX_W-1:0] median3;
        input [PIX_W-1:0] a;
        input [PIX_W-1:0] b;
        input [PIX_W-1:0] c;
        reg   [PIX_W-1:0] lo_ab, hi_ab, hi_lo_c;
        begin
            lo_ab   = (a < b) ? a : b;
            hi_ab   = (a < b) ? b : a;
            hi_lo_c = (lo_ab > c) ? lo_ab : c;
            median3 = (hi_ab < hi_lo_c) ? hi_ab : hi_lo_c;
        end
    endfunction

    localparam [PIX_W-1:0] ZERO = {PIX_W{1'b0}};

    // -------------------------------------------------------------------------
    // Output FIFO: depth 4, first-word fall-through, per-entry framing flags.
    // -------------------------------------------------------------------------
    localparam integer FD = 4;
    localparam integer FW = 2;                 // FIFO pointer width
    localparam [FW:0]  FD_FULL = FD[FW:0];

    reg [PIX_W-1:0] fifo_d [0:FD-1];
    reg [1:0]       fifo_f [0:FD-1];           // {eol, sof}
    reg [FW-1:0]    fifo_wp, fifo_rp;
    reg [FW:0]      fifo_cnt;

    wire fifo_full    = (fifo_cnt == FD_FULL);
    wire fifo_push_ok = ~fifo_full;
    wire fifo_pop     = (fifo_cnt != {FW+1{1'b0}}) && m_ready;

    assign m_data  = fifo_d[fifo_rp];
    assign m_valid = (fifo_cnt != {FW+1{1'b0}});
    assign m_sof   = fifo_f[fifo_rp][0];
    assign m_eol   = fifo_f[fifo_rp][1];

    // -------------------------------------------------------------------------
    // Tap pipeline and row bookkeeping
    // -------------------------------------------------------------------------
    reg [PIX_W-1:0] x0, x1, x2, x3;            // x0 = newest tap

    reg [1:0]  state;
    localparam [1:0] S_IDLE   = 2'd0;
    localparam [1:0] S_STREAM = 2'd1;
    localparam [1:0] S_FLUSH  = 2'd2;

    reg [15:0] beat_cnt;       // accepted pixels of the current row
    reg [15:0] emit_cnt;       // results pushed for the current row
    reg [1:0]  flush_idx;      // tail result 0 or 1
    reg        win5_l;         // configuration latched at sof
    reg        padz_l;

    // -------------------------------------------------------------------------
    // Result generation
    // -------------------------------------------------------------------------
    wire [PIX_W-1:0] pad_hi = padz_l ? ZERO : x0;   // last pixel of the row

    // Result for output k = beat_cnt-2 while streaming (tap set after the shift
    // implied by the incoming pixel).
    wire [PIX_W-1:0] med5_stream = median5(x3, x2, x1, x0, s_data);
    wire [PIX_W-1:0] med3_stream = median3(x2, x1, x0);

    // Tail result k = L-2 (first flush) and k = L-1 (second flush).
    wire [PIX_W-1:0] med5_flush_a = median5(x3, x2, x1, x0, pad_hi);
    wire [PIX_W-1:0] med3_flush_a = median3(x2, x1, x0);
    wire [PIX_W-1:0] med5_flush_b = median5(x2, x1, x0, pad_hi, pad_hi);
    wire [PIX_W-1:0] med3_flush_b = median3(x1, x0, pad_hi);

    wire [PIX_W-1:0] flush_pix =
        (flush_idx == 2'd0) ? (win5_l ? med5_flush_a : med3_flush_a)
                            : (win5_l ? med5_flush_b : med3_flush_b);

    wire [PIX_W-1:0] push_data =
        (state == S_FLUSH) ? flush_pix : (win5_l ? med5_stream : med3_stream);

    wire push_sof = (emit_cnt == 16'd0);   // first result of the row
    wire push_eol = (state == S_FLUSH) && (flush_idx == 2'd1);

    // -------------------------------------------------------------------------
    // Handshake control
    // -------------------------------------------------------------------------
    assign s_ready = (state != S_FLUSH) && fifo_push_ok;

    wire s_accept    = s_valid && s_ready;
    wire reg_push    = (state == S_STREAM) && s_accept && (beat_cnt >= 16'd2);
    wire flush_push  = (state == S_FLUSH)  && fifo_push_ok;
    wire push_fire   = reg_push || flush_push;

    // -------------------------------------------------------------------------
    // Sequential logic
    // -------------------------------------------------------------------------
    always @(posedge clk) begin
        if (!rst_n) begin
            state     <= S_IDLE;
            beat_cnt  <= 16'd0;
            emit_cnt  <= 16'd0;
            flush_idx <= 2'd0;
            win5_l    <= 1'b0;
            padz_l    <= 1'b0;
            x0 <= ZERO; x1 <= ZERO; x2 <= ZERO; x3 <= ZERO;
            fifo_wp   <= {FW{1'b0}};
            fifo_rp   <= {FW{1'b0}};
            fifo_cnt  <= {FW+1{1'b0}};
        end else begin
            // ---------------- FIFO ----------------
            if (push_fire) begin
                fifo_d[fifo_wp] <= push_data;
                fifo_f[fifo_wp] <= {push_eol, push_sof};
                fifo_wp <= fifo_wp + {{(FW-1){1'b0}}, 1'b1};
            end
            if (fifo_pop) begin
                fifo_rp <= fifo_rp + {{(FW-1){1'b0}}, 1'b1};
            end
            case ({push_fire, fifo_pop})
                2'b10:   fifo_cnt <= fifo_cnt + {{FW{1'b0}}, 1'b1};
                2'b01:   fifo_cnt <= fifo_cnt - {{FW{1'b0}}, 1'b1};
                default: fifo_cnt <= fifo_cnt;
            endcase

            // ---------------- result counter ----------------
            if ((state == S_IDLE) && s_accept) begin
                emit_cnt <= 16'd0;                 // new row, no push this beat
            end else if (push_fire) begin
                emit_cnt <= emit_cnt + 16'd1;
            end

            // ---------------- row engine ----------------
            case (state)
                S_IDLE: begin
                    if (s_accept) begin
                        win5_l   <= cfg_win5;
                        padz_l   <= cfg_pad_zero;
                        beat_cnt <= 16'd1;
                        x0 <= s_data;
                        x1 <= cfg_pad_zero ? ZERO : s_data;
                        x2 <= cfg_pad_zero ? ZERO : s_data;
                        x3 <= cfg_pad_zero ? ZERO : s_data;
                        if (s_eol) begin
                            flush_idx <= 2'd1;     // one-pixel row: tail is k=0
                            state     <= S_FLUSH;
                        end else begin
                            state <= S_STREAM;
                        end
                    end
                end

                S_STREAM: begin
                    if (s_accept) begin
                        x0 <= s_data;
                        x1 <= x0;
                        x2 <= x1;
                        x3 <= x2;
                        beat_cnt <= beat_cnt + 16'd1;
                        if (s_eol) begin
                            flush_idx <= 2'd0;     // tail results k=L-2, k=L-1
                            state     <= S_FLUSH;
                        end
                    end
                end

                S_FLUSH: begin
                    if (flush_push) begin
                        if (flush_idx == 2'd1) begin
                            state <= S_IDLE;
                        end else begin
                            flush_idx <= 2'd1;
                        end
                    end
                end

                default: state <= S_IDLE;
            endcase
        end
    end

endmodule

`default_nettype wire
