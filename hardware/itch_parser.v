`timescale 1ns / 1ps

module itch_parser #(
    parameter S = 2,            // IVV and SPY
    parameter SB = $clog2(S),   // Bits for number of stock indices

    // Bits for a price in ticks (one tick = $0.01, so up to $167,772.15)
    parameter TB = 24
) (
    input wire clk,
    input wire aresetn,

    // [A] Message input: MicroBlaze to parser
    // ============================================================================================
    input wire msg_valid,
    output wire msg_ready,

    // Four message bytes, the lowest-addressed byte in [7:0]
    input wire [31:0] msg_data,

    // High on the last word of a message
    input wire msg_last,

    // Stock map writes, from the MAP_ADDR and MAP_CTRL registers
    // ============================================================================================
    input wire map_write,            // one-cycle pulse: write entry map_index
    input wire [SB-1:0] map_index,   // stock index
    input wire [15:0] map_locate,    // ITCH stock locate for that index
    input wire map_enable,           // 1 enables the entry, 0 disables it

    // [B] Parsed record: parser to order table
    // ============================================================================================
    output wire rec_valid,
    input wire rec_ready,

    // 0 add, 1 execute, 2 cancel, 3 delete, 4 replace
    output reg [2:0] rec_op,

    // Book message number: counts A, F, E, C, X, D, U for any stock, from 0
    output reg [31:0] rec_seq,

    // Stock index from the stock map
    output reg [SB-1:0] rec_stock,

    // Order reference (the original reference for a replace)
    output reg [63:0] rec_ref,

    // New order reference (replace only)
    output reg [63:0] rec_new_ref,

    // 0 buy (bid), 1 sell (ask). Add only.
    output reg rec_side,

    // Shares added, executed, cancelled, or the new size for a replace
    output reg [31:0] rec_shares,

    // Price in ticks, price / 100 (add and replace only)
    output wire [TB-1:0] rec_tick,

    // High if price is not a multiple of 100
    output wire rec_subtick,

    // status
    output reg [31:0] msg_count // messages accepted, for CNT_MSGS
);

    localparam MAX_WORDS = 10; // the longest message the parser decodes (A, F) is 40 bytes

    // Custom OPs
    localparam [2:0] OP_ADD     = 3'd0,
                     OP_EXEC    = 3'd1,
                     OP_CANCEL  = 3'd2,
                     OP_DELETE  = 3'd3,
                     OP_REPLACE = 3'd4;

    // price / 100 = (price * DIV100_MAGIC) >> 37
    localparam [31:0] DIV100_MAGIC = 32'h51EB851F;

    // FSM states
    localparam [2:0] RECEIVE  = 3'd0,
                     DECODE   = 3'd1,
                     MULTIPLY = 3'd2,
                     DIVIDE   = 3'd3,
                     SEND     = 3'd4;
    reg [2:0] curr_state, next_state;

    // message being received: byte i of the message is latched_msg_data[i]
    reg [7:0] latched_msg_data [0:4*MAX_WORDS-1];
    reg [3:0] word_count; // words received so far
    reg [31:0] book_count; // book messages (A, F, E, C, X, D, U) so far, mapped or not

    // stock map: entry s maps locate map_locates[s] to stock index s
    reg [S-1:0] map_valid;
    reg [15:0] map_locates [0:S-1];

    // price of the record, and price / 100
    reg [31:0] latched_price;
    reg [47:0] product_hi; // higher bits of price
    reg [47:0] product_lo; // lower bits of price
    reg [26:0] price_quotient;

    wire [63:0] price_product = {product_hi, 16'd0} + {16'd0, product_lo};


    // ============================================================================================
    // DECODING THE MESSAGE
    // ITCH fields are big-endian, so the first byte is the most significant.
    wire [7:0] msg_type = latched_msg_data[0];
    wire [15:0] locate = {latched_msg_data[1], latched_msg_data[2]};
    wire [63:0] order_ref = {latched_msg_data[11], latched_msg_data[12], latched_msg_data[13],
                             latched_msg_data[14], latched_msg_data[15], latched_msg_data[16],
                             latched_msg_data[17], latched_msg_data[18]};

    reg is_order_msg;
    reg [2:0] op;
    reg side;
    reg [31:0] shares, price;
    reg [63:0] new_ref;

    // From Nasdaq TotalView-ITCH 5.0 Spec
    // The system event message type is used to signal a market or data feed handler event.
    // Name            | Offset | Length  | Value
    // Message Type    | 0      | 1       | String
    // Stock Locate    | 1      | 2       | Integer
    // Tracking Number | 3      | 2       | Integer
    // Timestamp       | 5      | 6       | Integer
    // Event Code      | 11     | 8       | Alpha

    always @(*) begin
        is_order_msg = 1'b1;
        op = OP_ADD;
        side = 1'b0;
        shares = 0;
        price = 0;
        new_ref = 0;
        case (msg_type)
            "A", "F": begin // locate @1, order ref @11, side @19, shares @20, price @32
                op = OP_ADD;
                side = (latched_msg_data[19] == "S");
                shares = {latched_msg_data[20], latched_msg_data[21],
                          latched_msg_data[22], latched_msg_data[23]};
                price = {latched_msg_data[32], latched_msg_data[33],
                         latched_msg_data[34], latched_msg_data[35]};
            end
            "E", "C": begin // locate @1, order ref @11, executed shares @19
                op = OP_EXEC;
                shares = {latched_msg_data[19], latched_msg_data[20],
                          latched_msg_data[21], latched_msg_data[22]};
            end
            "X": begin // locate @1, order ref @11, cancelled shares @19
                op = OP_CANCEL;
                shares = {latched_msg_data[19], latched_msg_data[20],
                          latched_msg_data[21], latched_msg_data[22]};
            end
            "D": begin // locate @1, order ref @11
                op = OP_DELETE;
            end
            "U": begin // locate @1, original ref @11, new ref @19, shares @27, price @31
                op = OP_REPLACE;
                new_ref = {latched_msg_data[19], latched_msg_data[20], latched_msg_data[21],
                           latched_msg_data[22], latched_msg_data[23], latched_msg_data[24],
                           latched_msg_data[25], latched_msg_data[26]};
                shares = {latched_msg_data[27], latched_msg_data[28],
                          latched_msg_data[29], latched_msg_data[30]};
                price = {latched_msg_data[31], latched_msg_data[32],
                         latched_msg_data[33], latched_msg_data[34]};
            end
            default: begin // every other message type is dropped
                is_order_msg = 1'b0;
            end
        endcase
    end

    reg stock_found;
    reg [SB-1:0] stock;
    integer map_entry;

    // stock map lookup: the index whose enabled entry holds this locate
    always @(*) begin
        stock_found = 1'b0;
        stock = 0;
        for (map_entry = 0; map_entry < S; map_entry = map_entry + 1) begin
            if (map_valid[map_entry] && map_locates[map_entry] == locate) begin
                stock_found = 1'b1;
                stock = map_entry[SB-1:0];
            end
        end
    end

    // ============================================================================================
    // next-state logic
    always @(posedge clk) begin
        if (!aresetn)
            curr_state <= RECEIVE;
        else
            curr_state <= next_state;
    end

    always @(*) begin
        next_state = curr_state;
        case (curr_state)
            RECEIVE: if (msg_valid && msg_ready && msg_last) next_state = DECODE;
            DECODE: begin
                if (is_order_msg && stock_found)
                    next_state = MULTIPLY;
                else
                    next_state = RECEIVE;
            end
            MULTIPLY: next_state = DIVIDE;
            DIVIDE: next_state = SEND;
            SEND: if (rec_ready) next_state = RECEIVE;
            default: next_state = RECEIVE;
        endcase
    end


    // ============================================================================================
    // Latches

    integer byte_i;
    always @(posedge clk) begin
        if (!aresetn) begin
            for (byte_i = 0; byte_i < 4*MAX_WORDS; byte_i = byte_i + 1)
                latched_msg_data[byte_i] <= 0;
            word_count <= 0;
            msg_count <= 0;
            book_count <= 0;
            map_valid <= 0;
        end else begin
            // message buffer: store each word's four bytes, words past MAX_WORDS are dropped
            if (msg_valid && msg_ready && word_count < MAX_WORDS) begin
                latched_msg_data[{word_count, 2'd0}] <= msg_data[7:0];
                latched_msg_data[{word_count, 2'd1}] <= msg_data[15:8];
                latched_msg_data[{word_count, 2'd2}] <= msg_data[23:16];
                latched_msg_data[{word_count, 2'd3}] <= msg_data[31:24];
            end

            // stock map: written by software at start-up
            if (map_write) begin
                map_valid[map_index] <= map_enable;
                map_locates[map_index] <= map_locate;
            end

            // Latches at each state
            case (curr_state)
            RECEIVE: begin
                // count the words and the messages
                if (msg_valid && msg_ready) begin
                    if (msg_last) begin
                        word_count <= 0;
                        msg_count <= msg_count + 1;
                    end else if (word_count < MAX_WORDS) begin
                        word_count <= word_count + 1;
                    end
                end
            end

            DECODE: begin
                // number every book message, even one for a stock that isn't mapped
                if (is_order_msg) begin
                    rec_seq <= book_count;
                    book_count <= book_count + 1;
                end
                rec_op <= op;
                rec_stock <= stock;
                rec_ref <= order_ref;
                rec_new_ref <= new_ref;
                rec_side <= side;
                rec_shares <= shares;
                latched_price <= price;
            end

            MULTIPLY: begin
                product_hi <= latched_price[31:16] * DIV100_MAGIC;
                product_lo <= latched_price[15:0] * DIV100_MAGIC;
            end

            DIVIDE: begin
                price_quotient <= price_product[63:37]; // >> 37
            end

            default: begin
            end
            endcase
        end
    end

    // ============================================================================================
    // OUTPUTS
    assign msg_ready = (curr_state == RECEIVE);
    assign rec_valid = (curr_state == SEND);

    // price is a whole tick if quotient * 100 == price
    assign rec_tick = price_quotient[TB-1:0];
    assign rec_subtick = (price_quotient * 7'd100 != latched_price);
 
endmodule
