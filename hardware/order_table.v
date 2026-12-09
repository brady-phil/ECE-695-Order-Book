`timescale 1ns / 1ps

module order_table #(
    parameter S = 2,            // Number of tracked stocks (IVV and SPY)
    parameter SB = $clog2(S),   // Bits for a stock index, $clog2(S)
    
    // Bits for a price in ticks (one tick = $0.01, so up to $167,772.15)
    parameter TB = 24,
    
    // parameter W = 8,            // Price levels per stock and side, in ticks
    // parameter WB = $clog2(S),   // Bits for a window index, $clog2(W)

    parameter SETS = 1024, // sets, a power of two
    parameter WAYS = 8     // orders per set
) (
    input wire clk,
    input wire aresetn,

    // [B] Parsed record: parser to order table
    // ============================================================================================
    input wire rec_valid,
    output wire rec_ready,

    // 0 add, 1 execute, 2 cancel, 3 delete, 4 replace
    input wire [2:0] rec_op,

    // Message sequence number
    input wire [31:0] rec_seq,

    // Stock index from the stock map
    input wire [SB-1:0] rec_stock,

    // Order reference (the original reference for a replace)
    input wire [63:0] rec_ref,

    // New order reference (replace only)
    input wire [63:0] rec_new_ref,

    // 0 buy (bid), 1 sell (ask). Add only.
    input wire rec_side,

    // Shares added, executed, cancelled, or the new size for a replace
    input wire [31:0] rec_shares,

    // Price in ticks, price / 100 (add and replace only)
    input wire [TB-1:0] rec_tick,

    // High if price is not a multiple of 100. Such orders (prices under $1) are handed back.
    input wire rec_subtick,

    // [C] Level update: order table to price-level window
    // ============================================================================================
    output wire upd_valid,
    input wire upd_ready,

    // Message sequence number
    output wire [31:0] upd_seq,

    // Stock index
    output reg [SB-1:0] upd_stock,

    // 0 bid, 1 ask
    output reg upd_side,

    // Price level, in ticks
    output reg [TB-1:0] upd_tick,

    // Change in shares at that level
    output reg [31:0] upd_delta, // signed

    // hand-back to the output merge
    output reg hb_valid,
    input wire hb_ready,
    output reg [3:0] hb_type, // 3 order hand-back, 4 eviction
    output reg [3:0] hb_flags, // bit 0 replace_new
    output reg [31:0] hb_seq,
    output reg [SB-1:0] hb_stock,
    output reg hb_side,
    output reg [TB-1:0] hb_tick,
    output reg [31:0] hb_shares,
    output reg [63:0] hb_ref,

    // status
    output reg err_overfill // an execute or cancel removed more shares than the order had
);

    localparam SET_BITS = $clog2(SETS);
    localparam TAG_BITS = 64 - SET_BITS; // the ref without its set bits
    localparam RANK_BITS = (WAYS > 1) ? $clog2(WAYS) : 1;

    // Each entry:
    // valid | ref_tag | stock | side | tick | shares
    localparam ENTRY_BITS = 1 + TAG_BITS + SB + 1 + TB + 32;
    localparam TICK_LSB = 32;
    localparam SIDE_BIT = 32 + TB;
    localparam STOCK_LSB = 33 + TB;
    localparam REF_LSB = 33 + TB + SB;
    localparam VALID_BIT = ENTRY_BITS - 1;

    // Custom OPs
    localparam [2:0] OP_ADD     = 3'd0,
                     OP_EXEC    = 3'd1,
                     OP_CANCEL  = 3'd2,
                     OP_DELETE  = 3'd3,
                     OP_REPLACE = 3'd4;

    // Handback output codes
    localparam [3:0] TYPE_ORDER_HANDBACK = 4'd3, TYPE_EVICTION = 4'd4;
    localparam [3:0] FLAG_REPLACE_NEW = 4'b0001;

    // FSM states
    localparam [2:0] CLEAR       = 3'd0,
                     IDLE        = 3'd1,
                     MATCH       = 3'd2,
                     WRITE       = 3'd3,
                     SEND_REMOVE = 3'd4,
                     SEND_ADD    = 3'd5,
                     SEND_HB     = 3'd6,
                     READ        = 3'd7;
    reg [2:0] curr_state, next_state;

    reg [SET_BITS-1:0] clear_set;

    // record being processed
    reg [2:0]    latched_op;
    reg [31:0]   latched_seq, latched_shares;
    reg [SB-1:0] latched_stock;
    reg          latched_side, latched_subtick;
    reg [TB-1:0] latched_tick;
    reg [63:0]   latched_new_ref;
    reg          placing_new_ref; // 1: placing the new order of a replace
    reg [63:0]   lookup_ref;      // reference being looked up
    reg [SB-1:0] removed_stock;   // stock and side of the order a replace removed
    reg          removed_side;


    // set index: the key's low SET_BITS bits.
    // The key is rec_ref in IDLE and the new reference of a replace in READ.
    wire [SET_BITS-1:0] read_set = (curr_state == IDLE) ? rec_ref[SET_BITS-1:0]
                                                        : latched_new_ref[SET_BITS-1:0];

    // memories: per way, a block RAM of entries and a small RAM of LRU ranks
    reg [WAYS-1:0] way_write_en;
    reg [SET_BITS-1:0] write_set;
    reg [ENTRY_BITS-1:0] write_entry;
    reg rank_write_en;
    reg [RANK_BITS-1:0] rank_write_data [0:WAYS-1];
    // the set read last cycle: each way's entry and rank
    reg [ENTRY_BITS-1:0] set_entries [0:WAYS-1];
    reg [RANK_BITS-1:0] set_ranks [0:WAYS-1];

    // match results, registered for the write stage
    reg match_found, match_has_free_way;
    reg [RANK_BITS-1:0] match_found_way, match_free_way, match_lru_way;
    // the order found, the least recently used order
    reg [ENTRY_BITS-1:0] found_entry, victim_entry;
    reg [RANK_BITS-1:0] match_ranks [0:WAYS-1];

    // match (MATCH): compare the set read with the reference, lowest way first
    reg found, has_free_way;
    reg [RANK_BITS-1:0] found_way, free_way, lru_way;
    integer match_way;

    // ============================================================================================
    // SETTING UP THE ORDER BOOK
    genvar way_index;
    generate
        for (way_index = 0; way_index < WAYS; way_index = way_index + 1) begin
            (* ram_style = "block" *) reg [ENTRY_BITS-1:0] entry_mem [0:SETS-1];
            reg [RANK_BITS-1:0] rank_mem [0:SETS-1];
            // this way's entry RAM: write one entry, read the set's entry the next cycle
            always @(posedge clk) begin
                if (way_write_en[way_index]) entry_mem[write_set] <= write_entry;
                set_entries[way_index] <= entry_mem[read_set];
            end
            // this way's LRU rank RAM: write its rank, read the set's rank the next cycle
            always @(posedge clk) begin
                if (rank_write_en) rank_mem[write_set] <= rank_write_data[way_index];
                set_ranks[way_index] <= rank_mem[read_set];
            end
        end
    endgenerate

    // ============================================================================================
    // Finidng the way that has the entry with LRU
    always @(*) begin
        found = 1'b0;
        has_free_way = 1'b0;
        found_way = 0;
        free_way = 0;
        lru_way = 0;
        for (match_way = WAYS - 1; match_way >= 0; match_way = match_way - 1) begin
            if (set_entries[match_way][VALID_BIT] &&
                set_entries[match_way][REF_LSB+TAG_BITS-1 : REF_LSB] == lookup_ref[63:SET_BITS])
            begin
                found = 1'b1;
                found_way = match_way;
            end
            if (!set_entries[match_way][VALID_BIT]) begin
                has_free_way = 1'b1;
                free_way = match_way;
            end
            if (set_ranks[match_way] == WAYS - 1)
                lru_way = match_way;
        end
    end

    // ============================================================================================
    // Deciding what to do with the table according to the record
    wire needs_lookup = !placing_new_ref && (latched_op == OP_EXEC   || latched_op == OP_CANCEL || 
                                             latched_op == OP_DELETE || latched_op == OP_REPLACE);
    wire reduces_shares = (latched_op == OP_EXEC || latched_op == OP_CANCEL);

    wire do_place = ((latched_op == OP_ADD) || placing_new_ref) && !latched_subtick;
    wire do_evict = do_place && !match_has_free_way;
    wire do_found = needs_lookup && match_found;

    // stock and side of the order placed
    wire [SB-1:0] new_stock = placing_new_ref ? removed_stock : latched_stock;
    wire new_side = placing_new_ref ? removed_side : latched_side;
    // same set, so same low bits
    wire [63:0] victim_ref = {victim_entry[REF_LSB + TAG_BITS - 1: REF_LSB],
                              lookup_ref[SET_BITS-1:0]};

    // LRU ranks 
    reg [RANK_BITS-1:0] write_way;
    reg [RANK_BITS-1:0] updated_ranks [0:WAYS-1];
    reg [RANK_BITS-1:0] write_way_old_rank, rank;
    integer rank_way;

    // new LRU ranks: write_way becomes most recent, the ways newer than it age by one
    always @(*) begin
        if (do_place) begin
            if (match_has_free_way) begin
                write_way = match_free_way;
            end else begin
                write_way = match_lru_way;
            end
        end else begin
            write_way = match_found_way;
        end

        write_way_old_rank = match_ranks[write_way];
        for (rank_way = 0; rank_way < WAYS; rank_way = rank_way + 1) begin
            rank = match_ranks[rank_way];
            if (rank_way == write_way)
                updated_ranks[rank_way] = {RANK_BITS{1'b0}};
            else if (rank < write_way_old_rank)
                updated_ranks[rank_way] = rank + 1'b1;
            else
                updated_ranks[rank_way] = rank;
        end
    end

    // table writes
    integer ranks_way;
    always @(*) begin
        way_write_en = 0;
        write_set = lookup_ref[SET_BITS-1:0];
        write_entry = 0; // an empty entry, for a removal
        rank_write_en = 1'b0;
        // ranks to write: in CLEAR way w starts with rank w, otherwise the updated ranks
        for (ranks_way = 0; ranks_way < WAYS; ranks_way = ranks_way + 1)
            rank_write_data[ranks_way] = (curr_state == CLEAR) ? ranks_way
                                                               : updated_ranks[ranks_way];
        if (curr_state == CLEAR) begin
            way_write_en = {WAYS{1'b1}};
            write_set = clear_set;
            rank_write_en = 1'b1;
        end else if (curr_state == WRITE && (do_place || do_found)) begin
            way_write_en[write_way] = 1'b1;
            rank_write_en = 1'b1;
            if (do_place)
                write_entry = {1'b1, lookup_ref[63:SET_BITS], new_stock, new_side,
                               latched_tick, latched_shares};
            else if (reduces_shares && (latched_shares < found_entry[31:0]))
                write_entry = {found_entry[ENTRY_BITS-1:32], found_entry[31:0] - latched_shares};
        end
    end


    wire send_removal = do_evict || do_found;   // -shares for the order evicted or found
    wire send_addition = do_place;              // +shares for the order placed
    wire send_handback = do_evict || !(do_place || do_found);
    
    wire found_and_replace = do_found && (latched_op == OP_REPLACE);

    wire [ENTRY_BITS-1:0] removal_entry = do_evict ? victim_entry : found_entry;

    // ============================================================================================
    // next-state logic
    always @(posedge clk) begin
        if (!aresetn)
            curr_state <= CLEAR;
        else
            curr_state <= next_state;
    end

    always @(*) begin
        next_state = curr_state;
        case (curr_state)
            CLEAR: if (clear_set == SETS - 1) next_state = IDLE;
            IDLE: if (rec_valid) next_state = MATCH;
            READ: next_state = MATCH;
            MATCH: next_state = WRITE;
            WRITE: begin 
                if (send_removal)
                    next_state = SEND_REMOVE;
                else if (send_addition)
                    next_state = SEND_ADD;
                else if (send_handback)
                    next_state = SEND_HB;
                else if (found_and_replace)
                    next_state = READ;
                else
                    next_state = IDLE;
            end
            SEND_REMOVE: begin
                if (upd_ready) begin 
                    if (send_addition)
                        next_state = SEND_ADD;
                    else if (send_handback)
                        next_state = SEND_HB;
                    else if (found_and_replace)
                        next_state = READ;
                    else
                        next_state = IDLE;
                end
            end
            SEND_ADD: begin 
                if (upd_ready) begin
                    if (send_handback) 
                        next_state = SEND_HB;
                    else if (found_and_replace)
                        next_state = READ;
                    else
                        next_state = IDLE;
                end
            end
            SEND_HB: begin 
                if (hb_ready) begin
                    if (found_and_replace)
                        next_state = READ;
                    else
                        next_state = IDLE;
                end
            end
        default: next_state = IDLE;
        endcase
    end

    // Latches
    integer copy_way;
    always @(posedge clk) begin
        if (!aresetn) begin
            clear_set    <= 0;
            err_overfill <= 1'b0;
        end else begin
            case (curr_state)
                CLEAR: begin
                    clear_set <= clear_set + 1'b1;
                end

                IDLE: begin
                    // the set is read this cycle
                    if (rec_valid) begin
                        latched_op      <= rec_op;
                        latched_seq     <= rec_seq;
                        latched_stock   <= rec_stock;
                        latched_side    <= rec_side;
                        latched_shares  <= rec_shares;
                        latched_tick    <= rec_tick;
                        latched_subtick <= rec_subtick;
                        latched_new_ref <= rec_new_ref;
                        placing_new_ref <= 1'b0;
                        lookup_ref      <= rec_ref;
                    end
                end

                READ: begin
                    // a replace removed its original order, now read the new order's set
                    placing_new_ref <= 1'b1;
                    lookup_ref      <= latched_new_ref;
                end

                MATCH: begin
                    match_found         <= found;
                    match_has_free_way  <= has_free_way;
                    match_found_way     <= found_way;
                    match_free_way      <= free_way;
                    match_lru_way       <= lru_way;
                    found_entry         <= set_entries[found_way];
                    victim_entry        <= set_entries[lru_way];
                    for (copy_way = 0; copy_way < WAYS; copy_way = copy_way + 1)
                        match_ranks[copy_way] <= set_ranks[copy_way];
                end

                WRITE: begin
                    // a replace's new order takes the stock and side of the order it replaces
                    if (do_found) begin
                        removed_stock <= found_entry[STOCK_LSB+SB-1 : STOCK_LSB];
                        removed_side  <= found_entry[SIDE_BIT];
                    end
                    if (do_found && reduces_shares && latched_shares > found_entry[31:0])
                        err_overfill <= 1'b1;
                end

                default: begin
                end
            endcase
        end
    end

    // ============================================================================================
    // OUTPUTS
    assign rec_ready = (curr_state == IDLE);
    assign upd_valid = (curr_state == SEND_REMOVE) || (curr_state == SEND_ADD);
    assign upd_seq   = latched_seq;

    // level update: the order removed in SEND_REMOVE, the order placed in SEND_ADD
    always @(*) begin
        if (curr_state == SEND_REMOVE) begin
            upd_stock = removal_entry[STOCK_LSB+SB-1 : STOCK_LSB];
            upd_side  = removal_entry[SIDE_BIT];
            upd_tick  = removal_entry[TICK_LSB+TB-1 : TICK_LSB];

            upd_delta = (reduces_shares) ? -latched_shares : -removal_entry[31:0];
        end else begin
            upd_stock = new_stock;
            upd_side  = new_side;
            upd_tick  = latched_tick;
            upd_delta = latched_shares;
        end
    end

    // hand-back: the evicted order (type 4), or the record the table couldn't apply (type 3)
    always @(*) begin
        hb_valid  = (curr_state == SEND_HB);
        hb_seq    = latched_seq;
        if (do_evict) begin
            hb_type   = TYPE_EVICTION;
            hb_flags  = 4'd0;
            hb_ref    = victim_ref;
            hb_stock  = victim_entry[STOCK_LSB+SB-1 : STOCK_LSB];
            hb_side   = victim_entry[SIDE_BIT];
            hb_tick   = victim_entry[TICK_LSB+TB-1 : TICK_LSB];
            hb_shares = victim_entry[31:0];
        end else begin
            hb_type   = TYPE_ORDER_HANDBACK;
            hb_flags  = placing_new_ref ? FLAG_REPLACE_NEW : 4'd0;
            hb_ref    = lookup_ref;
            hb_stock  = new_stock;
            hb_side   = new_side;
            hb_tick   = latched_tick;
            hb_shares = latched_shares;
        end
    end
endmodule
