`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "vectors/"
`endif

module itch_parser_tb;
    parameter S = 2;            // IVV and SPY
    parameter TB = 24;          // Bits for a price in ticks
    parameter STALLS = 1;       // 1 adds stalls

    localparam SB = $clog2(S);  // Bits for number of stock indices
    localparam TIMEOUT = 1000;  // cycles with no progress before giving up

    reg clk = 0;
    reg aresetn = 0;
    always #5 clk = ~clk; // 100 MHz


    // [A] Message input: testbench to parser
    // ============================================================================================
    reg msg_valid = 0;
    wire msg_ready;
    reg [31:0] msg_data = 0;
    reg msg_last = 0;

    // Stock map writes
    // ============================================================================================
    reg map_write = 0;
    reg [SB-1:0] map_index = 0;
    reg [15:0] map_locate = 0;
    reg map_enable = 0;

    // [B] Parsed record: parser to testbench
    // ============================================================================================
    wire rec_valid;
    reg rec_ready = 0;
    wire [2:0] rec_op;
    wire [31:0] rec_seq;
    wire [SB-1:0] rec_stock;
    wire [63:0] rec_ref;
    wire [63:0] rec_new_ref;
    wire rec_side;
    wire [31:0] rec_shares;
    wire [TB-1:0] rec_tick;
    wire rec_subtick;

    // status
    wire [31:0] msg_count;

    itch_parser #(.S(S), .TB(TB)) dut (
        .clk(clk),
        .aresetn(aresetn),

        .msg_valid(msg_valid),
        .msg_ready(msg_ready),
        .msg_data(msg_data),
        .msg_last(msg_last),

        .map_write(map_write),
        .map_index(map_index),
        .map_locate(map_locate),
        .map_enable(map_enable),

        .rec_valid(rec_valid),
        .rec_ready(rec_ready),
        .rec_op(rec_op),
        .rec_seq(rec_seq),
        .rec_stock(rec_stock),
        .rec_ref(rec_ref),
        .rec_new_ref(rec_new_ref),
        .rec_side(rec_side),
        .rec_shares(rec_shares),
        .rec_tick(rec_tick),
        .rec_subtick(rec_subtick),

        .msg_count(msg_count)
    );


    // ============================================================================================
    // VECTOR FILES
    reg [31:0] counts [0:4]; // S, TB, map writes, words, records
    integer N_MAP, N_WORD, N_REC;
    integer f_map, f_word, f_rec, scan, k;

    reg [31:0] map_line;  // {enable, index, locate}
    reg [35:0] word_line; // {last, data}
    reg [247:0] expected; // the next line of parser_records.hex

    // {op, seq, stock, side, subtick, ref, new_ref, shares, tick}
    wire [7:0] stock_byte = rec_stock;
    wire [23:0] tick_24 = rec_tick;
    wire [247:0] got = {5'd0, rec_op, rec_seq, stock_byte, 7'd0, rec_side, 7'd0, rec_subtick,
                        rec_ref, rec_new_ref, rec_shares, tick_24};


    // ============================================================================================
    // MAIN
    integer words_sent = 0;
    integer msgs_sent = 0;
    integer records_seen = 0;
    integer cycle = 0;
    integer first_cycle = 0;  // first and last cycle a word was taken
    integer last_cycle = 0;
    integer idle_cycles = 0;  // cycles since anything moved
    integer done_cycles = 0;  // cycles since everything was sent and seen
    reg word_taken = 0;       // msg_data was taken at the last rising edge

    initial begin
        $readmemh({`VEC_DIR, "parser_counts.hex"}, counts);
        if (counts[0] !== S || counts[1] !== TB) begin
            $display("FAIL: no vectors for S %0d TB %0d in %s", S, TB, `VEC_DIR);
            $finish;
        end
        N_MAP = counts[2];
        N_WORD = counts[3];
        N_REC = counts[4];
        f_map = $fopen({`VEC_DIR, "parser_map.hex"}, "r");
        f_word = $fopen({`VEC_DIR, "parser_words.hex"}, "r");
        f_rec = $fopen({`VEC_DIR, "parser_records.hex"}, "r");

        @(negedge clk);
        @(negedge clk);
        @(negedge clk);
        @(negedge clk);
        aresetn = 1;

        // stock map, one write per cycle
        for (k = 0; k < N_MAP; k = k + 1) begin
            scan = $fscanf(f_map, "%h\n", map_line);
            map_enable = map_line[24];
            map_index = map_line[16+SB-1:16];
            map_locate = map_line[15:0];
            map_write = 1;
            @(negedge clk);
        end
        map_write = 0;

        while (done_cycles < 20 && idle_cycles < TIMEOUT) begin
            // artificial random stalls
            if (STALLS)
                rec_ready = (cycle % 5) >= 2;
            else
                rec_ready = 1;

            // the next word once the current one is taken
            if (!msg_valid || word_taken) begin
                if (words_sent < N_WORD && (!STALLS || (cycle % 3) != 0)) begin
                    scan = $fscanf(f_word, "%h\n", word_line);
                    msg_data = word_line[31:0];
                    msg_last = word_line[32];
                    msg_valid = 1;
                    words_sent = words_sent + 1;
                    if (msg_last)
                        msgs_sent = msgs_sent + 1;
                end else begin
                    msg_valid = 0;
                end
            end

            // transfer when valid and ready are both high
            @(posedge clk);
            cycle = cycle + 1;
            idle_cycles = idle_cycles + 1;

            word_taken = msg_valid && msg_ready;
            if (word_taken) begin
                if (first_cycle == 0)
                    first_cycle = cycle;
                last_cycle = cycle;
                idle_cycles = 0;
            end

            if (rec_valid && rec_ready) begin
                records_seen = records_seen + 1;
                if (records_seen > N_REC) begin
                    $display("FAIL: extra record %0d, %0d expected", records_seen, N_REC);
                    $finish;
                end
                scan = $fscanf(f_rec, "%h\n", expected);
                if (got !== expected) begin
                    $display("FAIL at record %0d", records_seen);
                    $display("  got      %h", got);
                    $display("  expected %h", expected);
                    $finish;
                end
                idle_cycles = 0;
            end

            if (words_sent == N_WORD && !msg_valid && records_seen == N_REC)
                done_cycles = done_cycles + 1;
            @(negedge clk);
        end

        if (done_cycles < 20)
            $display("FAIL: stalled after %0d of %0d words, %0d of %0d records",
                     words_sent, N_WORD, records_seen, N_REC);
        else if (msg_count != msgs_sent)
            $display("FAIL: msg_count %0d, messages sent %0d", msg_count, msgs_sent);
        else
            $display("PASS: %0d messages, %0d records, %0.2f cycles per message",
                     msgs_sent, records_seen, (last_cycle - first_cycle) * 1.0 / msgs_sent);
        $finish;
    end
endmodule
