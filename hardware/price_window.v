`timescale 1ns / 1ps

module price_window #(
    parameter S = 8, // tracked stocks (2 or more)
    parameter W = 1024, // levels per stock and side
    parameter TB = 24, // bits for a price in ticks
    parameter FD = 8, // record FIFO depth
    
    parameter SB = $clog2(S),
    parameter WB = $clog2(W),
    parameter FB = $clog2(FD)
) (
    input  wire clk,
    input  wire aresetn,

    // [C] level update from the order table
    input wire upd_valid,
    output wire upd_ready,
    input wire [31:0] upd_seq,
    input wire [SB-1:0] upd_stock,
    input wire upd_side, // 0 bid, 1 ask
    input wire [TB-1:0] upd_tick,
    input wire [31:0] upd_delta, // signed

    // [D] record to the output merge
    output wire win_valid,
    input wire win_ready,
    output wire [3:0] win_type, // 1 best-price change, 2 window hand-back
    output wire [3:0] win_flags, // bit 0 price_changed, bit 1 side_empty
    output wire [TB-1:0] win_tick,
    output wire [SB-1:0] win_stock,
    output wire win_side,
    output wire [31:0] win_data, // type 1: size at best; type 2: delta
    output wire [31:0] win_seq,

    // [E] window base per stock
    input wire cfg_base_we,
    input wire [SB-1:0] cfg_base_stock,
    input wire [TB-1:0] cfg_base_tick,

    // status
    output reg err_negative,
    output wire idle
);

    localparam DEPTH = 2 * S * W;
    localparam AB = SB + 1 + WB; // memory address bits {stock, side, index}
    localparam RW = 4 + 4 + TB + SB + 1 + 32 + 32; // packed record width

    localparam [3:0] T_BEST = 4'd1, T_HANDBACK = 4'd2;
    localparam [3:0] F_PRICE = 4'b0001, F_EMPTY = 4'b0010;
    localparam [1:0] ST_CLEAR = 2'd0, ST_RUN = 2'd1, ST_SCAN = 2'd2;

    reg [1:0] state;


    // memory
    reg [31:0] lvl [0:DEPTH-1];
    wire we;
    wire [AB-1:0] waddr, raddr;
    wire [31:0] wdata;
    reg [31:0] rdata;

    always @(posedge clk) begin
        if (we) lvl[waddr] <= wdata;
        rdata <= lvl[raddr];
    end


    // per-stock state
    reg [TB-1:0] base [0:S-1];
    reg [WB-1:0] best_idx [0:2*S-1]; // indexed by {stock, side}
    reg best_ok [0:2*S-1];


    // record FIFO
    reg [RW-1:0] fifo [0:FD-1];
    reg [FB-1:0] f_rd, f_wr;
    reg [FB:0] f_count;
    wire f_full = (f_count == FD);
    wire f_pop = win_valid && win_ready;
    wire f_push;
    wire [RW-1:0] f_in;

    assign win_valid = (f_count != 0);
    assign {win_type, win_flags, win_tick, win_stock, win_side, win_data, win_seq} = fifo[f_rd];


    // stage A: forwarding and add
    reg a_valid, a_inwin, a_first;
    reg [31:0] a_seq, a_delta, a_held;
    reg [SB-1:0] a_stock;
    reg a_side;
    reg [TB-1:0] a_tick;
    reg [WB-1:0] a_idx;
    wire [AB-1:0] a_addr = {a_stock, a_side, a_idx};

    // stage B: decision, level write, and record
    reg b_valid, b_inwin, b_neg;
    reg [31:0] b_seq, b_delta, b_old, b_newv;
    reg [SB-1:0] b_stock;
    reg b_side;
    reg [TB-1:0] b_tick;
    reg [WB-1:0] b_idx;
    wire [SB:0] b_sk = {b_stock, b_side};
    wire [AB-1:0] b_addr = {b_stock, b_side, b_idx};

    // forwarding: stage B's pending write, then the level written last cycle, then the memory
    reg fwd_we;
    reg [AB-1:0] fwd_addr;
    reg [31:0] fwd_val;
    wire [31:0] a_old = !a_first ? a_held : (b_valid && b_inwin && b_addr == a_addr) ? b_newv :
                        (fwd_we && fwd_addr == a_addr) ? fwd_val : rdata;

    // new level total, clamped at zero
    wire signed [32:0] sum = $signed({1'b0, a_old}) + $signed({a_delta[31], a_delta});
    wire a_neg = sum[32];
    wire [31:0] a_newv = a_neg ? 32'd0 : sum[31:0];

    wire b_better = b_side ? (b_idx < best_idx[b_sk]) : (b_idx > best_idx[b_sk]);
    wire b_at_best = best_ok[b_sk] && (b_idx == best_idx[b_sk]);
    wire b_at_edge = b_side ? (b_idx == W - 1) : (b_idx == 0);
    wire b_nz = (b_newv != 0);

    wire adv = (state == ST_RUN) && !f_full;
    wire b_go = b_valid && adv;
    reg b_starts_scan;
    wire a_adv = adv && !b_starts_scan;


    // scan
    reg [SB-1:0] s_stock;
    reg s_side;
    reg [31:0] s_seq;
    reg [WB-1:0] s_rd_idx, s_chk_idx;
    reg s_chk_valid, s_rd_done;
    wire [SB:0] s_sk = {s_stock, s_side};
    wire s_chk_edge = s_side ? (s_chk_idx == W - 1) : (s_chk_idx == 0);
    wire s_rd_edge = s_side ? (s_rd_idx == W - 1) : (s_rd_idx == 0);

    // stage B decision outputs
    reg d_rec, d_set_best, d_clr_best;
    reg [3:0] d_type, d_flags;
    reg [TB-1:0] d_tick;
    reg [31:0] d_data;


    // input side
    wire [TB:0] rel = {1'b0, upd_tick} - {1'b0, base[upd_stock]};
    wire in_window = !rel[TB] && (rel < W); // base <= tick < base + W

    assign upd_ready = (state == ST_RUN) && (!a_valid || a_adv);
    assign idle = (state == ST_RUN) && !a_valid && !b_valid && (f_count == 0);

    // memory ports
    reg [AB-1:0] clr_addr;
    assign raddr = (state == ST_SCAN) ? {s_stock, s_side, s_rd_idx} : {upd_stock, upd_side, rel[WB-1:0]};
    assign we = (state == ST_CLEAR) || (b_go && b_inwin);
    assign waddr = (state == ST_CLEAR) ? clr_addr : b_addr;
    assign wdata = (state == ST_CLEAR) ? 32'd0 : b_newv;


    // scan result: the level checked this cycle is the next best, or the scan hit the edge
    wire scan_found = (state == ST_SCAN) && s_chk_valid && (rdata != 0);
    wire scan_empty = (state == ST_SCAN) && s_chk_valid && (rdata == 0) && s_chk_edge;

    // record pushed into the FIFO this cycle, from stage B or from the scan
    assign f_push = (b_go && d_rec) || scan_found || scan_empty;
    assign f_in = scan_found ? {T_BEST, F_PRICE, base[s_stock] + s_chk_idx, s_stock, s_side, rdata, s_seq} :
                  scan_empty ? {T_BEST, F_PRICE | F_EMPTY, base[s_stock] + s_chk_idx, s_stock, s_side, 32'd0, s_seq} :
                               {d_type, d_flags, d_tick, b_stock, b_side, d_data, b_seq};

    // stage B decision (what the stage B update does to the best price)
    always @(*) begin
        b_starts_scan = 1'b0;
        d_rec = 1'b0;
        d_set_best = 1'b0;
        d_clr_best = 1'b0;
        d_type = T_BEST;
        d_flags = 4'd0;
        d_tick = b_tick;
        d_data = b_newv;
        if (b_valid && !b_inwin) begin // outside the window
            d_rec = 1'b1;
            d_type = T_HANDBACK;
            d_data = b_delta;
        end else if (b_valid) begin
            if (b_nz && (!best_ok[b_sk] || b_better)) begin
                d_rec = 1'b1;
                d_set_best = 1'b1;
                d_flags = F_PRICE; // new best price
            end else if (b_at_best && b_nz) begin
                d_rec = (b_newv != b_old); // size at best changed
            end else if (b_at_best && b_at_edge) begin
                d_rec = 1'b1;
                d_clr_best = 1'b1; // emptied at the edge
                d_flags = F_PRICE | F_EMPTY;
                d_data = 32'd0;
            end else if (b_at_best) begin
                b_starts_scan = b_go; // emptied, find next best
            end
        end
    end


    integer i;
    always @(posedge clk) begin
        if (!aresetn) begin
            state <= ST_CLEAR;
            clr_addr <= 0;
            a_valid <= 1'b0;
            b_valid <= 1'b0;
            fwd_we <= 1'b0;
            f_rd <= 0;
            f_wr <= 0;
            f_count <= 0;
            err_negative <= 1'b0;

            for (i = 0; i < 2 * S; i = i + 1) 
                best_ok[i] <= 1'b0;
            for (i = 0; i < S; i = i + 1) 
                base[i] <= 0;
        end else begin
            if (cfg_base_we) 
                base[cfg_base_stock] <= cfg_base_tick;

            fwd_we <= we && state != ST_CLEAR;
            fwd_addr <= waddr;
            fwd_val <= wdata;

            case (state)
            ST_CLEAR: begin
                clr_addr <= clr_addr + 1'b1;
                if (clr_addr == DEPTH - 1) 
                    state <= ST_RUN;
            end

            ST_RUN: begin
                // stage B: apply the decision
                if (b_go) begin
                    if (b_inwin && b_neg) err_negative <= 1'b1;
                    if (d_set_best) begin
                        best_ok[b_sk] <= 1'b1;
                        best_idx[b_sk] <= b_idx;
                    end
                    if (d_clr_best) best_ok[b_sk] <= 1'b0;
                    if (b_starts_scan) begin
                        state <= ST_SCAN;
                        s_stock <= b_stock;
                        s_side <= b_side;
                        s_seq <= b_seq;
                        s_rd_idx <= b_side ? b_idx + 1'b1 : b_idx - 1'b1;
                        s_chk_valid <= 1'b0;
                        s_rd_done <= 1'b0;
                    end
                end

                // stage A to stage B
                if (a_adv) begin
                    b_valid <= a_valid;
                    b_inwin <= a_inwin;
                    b_neg <= a_neg;
                    b_seq <= a_seq;
                    b_delta <= a_delta;
                    b_old <= a_old;
                    b_newv <= a_newv;
                    b_stock <= a_stock;
                    b_side <= a_side;
                    b_tick <= a_tick;
                    b_idx <= a_idx;
                end else if (b_go) begin
                    b_valid <= 1'b0;
                end
            end

            ST_SCAN: begin
                // one read per cycle, the level read last cycle is checked now
                if (!s_rd_done) begin
                    s_chk_idx <= s_rd_idx;
                    s_chk_valid <= 1'b1;
                    if (s_rd_edge) 
                        s_rd_done <= 1'b1;
                    else 
                        s_rd_idx <= s_side ? s_rd_idx + 1'b1 : s_rd_idx - 1'b1;
                end
                // the FIFO had room when the scan started and nothing else pushes during it
                if (scan_found)
                    best_idx[s_sk] <= s_chk_idx;
                if (scan_empty)
                    best_ok[s_sk] <= 1'b0;
                if (scan_found || scan_empty)
                    state <= ST_RUN;
            end

            default: begin
                state <= ST_RUN;
            end
            endcase

            // stage A: hold the level value while it waits and accept the next update
            if (a_valid && !a_adv) begin
                a_held <= a_old;
                a_first <= 1'b0;
            end
            if (upd_valid && upd_ready) begin
                a_valid <= 1'b1;
                a_first <= 1'b1;
                a_inwin <= in_window;
                a_seq <= upd_seq;
                a_delta <= upd_delta;
                a_stock <= upd_stock;
                a_side <= upd_side;
                a_tick <= upd_tick;
                a_idx <= rel[WB-1:0];
            end else if (a_adv) begin
                a_valid <= 1'b0;
            end

            // record FIFO
            if (f_push) begin
                fifo[f_wr] <= f_in;
                f_wr <= f_wr + 1'b1;
            end
            if (f_pop) 
                f_rd <= f_rd + 1'b1;
            f_count <= f_count + f_push - f_pop;
        end
    end

endmodule