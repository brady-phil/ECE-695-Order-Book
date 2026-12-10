`timescale 1ns / 1ps

// Front half of the order-book accelerator: the ITCH parser feeding the order table.
// ITCH messages [A] in; level updates [C] to the price-level window and hand-backs to the
// output merge out. The parsed records [B] stay inside.
module order_front #(
    parameter S = 2,            // Number of tracked stocks (IVV and SPY)
    parameter SB = $clog2(S),   // Bits for a stock index, $clog2(S)

    // Bits for a price in ticks (one tick = $0.01, so up to $167,772.15)
    parameter TB = 24,

    parameter SETS = 1024, // order table sets, a power of two
    parameter WAYS = 8     // orders per set
) (
    input wire clk,
    input wire aresetn,

    // [A] Message input: MicroBlaze to parser
    // ============================================================================================
    input wire msg_valid,
    output wire msg_ready,
    input wire [31:0] msg_data,     // four message bytes, the lowest-addressed in [7:0]
    input wire msg_last,            // high on the last word of a message

    // Stock map writes, from the MAP_ADDR and MAP_CTRL registers
    // ============================================================================================
    input wire map_write,           // one-cycle pulse on a MAP_CTRL write
    input wire [SB-1:0] map_index,  // MAP_ADDR: stock index
    input wire [15:0] map_locate,   // MAP_ADDR: ITCH stock locate
    input wire map_enable,          // MAP_CTRL bit 0

    // [C] Level update: order table to price-level window
    // ============================================================================================
    output wire upd_valid,
    input wire upd_ready,
    output wire [31:0] upd_seq,
    output wire [SB-1:0] upd_stock,
    output wire upd_side,           // 0 bid, 1 ask
    output wire [TB-1:0] upd_tick,
    output wire [31:0] upd_delta,   // signed

    // Hand-back: order table to output merge
    // ============================================================================================
    output wire hb_valid,
    input wire hb_ready,
    output wire [3:0] hb_type,      // 3 order hand-back, 4 eviction
    output wire [3:0] hb_flags,     // bit 0 replace_new
    output wire [31:0] hb_seq,
    output wire [SB-1:0] hb_stock,
    output wire hb_side,
    output wire [TB-1:0] hb_tick,
    output wire [31:0] hb_shares,
    output wire [63:0] hb_ref,

    // Status
    // ============================================================================================
    output wire [31:0] msg_count,   // messages accepted, for CNT_MSGS
    output wire err_overfill        // an execute or cancel removed more shares than the order had
);

    // [B] Parsed record: parser to order table
    wire rec_valid, rec_ready;
    wire [2:0] rec_op;
    wire [31:0] rec_seq, rec_shares;
    wire [SB-1:0] rec_stock;
    wire [63:0] rec_ref, rec_new_ref;
    wire rec_side, rec_subtick;
    wire [TB-1:0] rec_tick;

    itch_parser #(.S(S), .SB(SB), .TB(TB)) u_parser (
        .clk(clk), .aresetn(aresetn),
        .msg_valid(msg_valid), .msg_ready(msg_ready), .msg_data(msg_data), .msg_last(msg_last),
        .map_write(map_write), .map_index(map_index), .map_locate(map_locate),
        .map_enable(map_enable),
        .rec_valid(rec_valid), .rec_ready(rec_ready), .rec_op(rec_op), .rec_seq(rec_seq),
        .rec_stock(rec_stock), .rec_ref(rec_ref), .rec_new_ref(rec_new_ref), .rec_side(rec_side),
        .rec_shares(rec_shares), .rec_tick(rec_tick), .rec_subtick(rec_subtick),
        .msg_count(msg_count));

    order_table #(.S(S), .SB(SB), .TB(TB), .SETS(SETS), .WAYS(WAYS)) u_table (
        .clk(clk), .aresetn(aresetn),
        .rec_valid(rec_valid), .rec_ready(rec_ready), .rec_op(rec_op), .rec_seq(rec_seq),
        .rec_stock(rec_stock), .rec_ref(rec_ref), .rec_new_ref(rec_new_ref), .rec_side(rec_side),
        .rec_shares(rec_shares), .rec_tick(rec_tick), .rec_subtick(rec_subtick),
        .upd_valid(upd_valid), .upd_ready(upd_ready), .upd_seq(upd_seq), .upd_stock(upd_stock),
        .upd_side(upd_side), .upd_tick(upd_tick), .upd_delta(upd_delta),
        .hb_valid(hb_valid), .hb_ready(hb_ready), .hb_type(hb_type), .hb_flags(hb_flags),
        .hb_seq(hb_seq), .hb_stock(hb_stock), .hb_side(hb_side), .hb_tick(hb_tick),
        .hb_shares(hb_shares), .hb_ref(hb_ref),
        .err_overfill(err_overfill));

endmodule
