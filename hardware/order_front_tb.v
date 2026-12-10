`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "vectors/"
`endif

module order_front_tb;
    parameter S = 2;            // IVV and SPY
    parameter TB = 24;          // Bits for a price in ticks
    parameter SETS = 1024;      // order table sets, a power of two
    parameter WAYS = 8;         // orders per set
    parameter STALLS = 1;       // 1 adds stalls

    localparam SB = $clog2(S);          // Bits for number of stock indices
    localparam TIMEOUT = SETS + 1000;   // cycles with no progress; the table clears SETS first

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

    // [C] Level update: order table to testbench
    // ============================================================================================
    wire upd_valid;
    reg upd_ready = 0;
    wire [31:0] upd_seq;
    wire [SB-1:0] upd_stock;
    wire upd_side;
    wire [TB-1:0] upd_tick;
    wire [31:0] upd_delta; // signed

    // hand-back: order table to testbench
    // ============================================================================================
    wire hb_valid;
    reg hb_ready = 0;
    wire [3:0] hb_type;
    wire [3:0] hb_flags;
    wire [31:0] hb_seq;
    wire [SB-1:0] hb_stock;
    wire hb_side;
    wire [TB-1:0] hb_tick;
    wire [31:0] hb_shares;
    wire [63:0] hb_ref;

    // status
    wire [31:0] msg_count;
    wire err_overfill;

    order_front #(.S(S), .TB(TB), .SETS(SETS), .WAYS(WAYS)) dut (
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

        .upd_valid(upd_valid),
        .upd_ready(upd_ready),
        .upd_seq(upd_seq),
        .upd_stock(upd_stock),
        .upd_side(upd_side),
        .upd_tick(upd_tick),
        .upd_delta(upd_delta),

        .hb_valid(hb_valid),
        .hb_ready(hb_ready),
        .hb_type(hb_type),
        .hb_flags(hb_flags),
        .hb_seq(hb_seq),
        .hb_stock(hb_stock),
        .hb_side(hb_side),
        .hb_tick(hb_tick),
        .hb_shares(hb_shares),
        .hb_ref(hb_ref),

        .msg_count(msg_count),
        .err_overfill(err_overfill)
    );


    // ============================================================================================
    // VECTOR FILES
    reg [31:0] counts [0:7]; // S, TB, SETS, WAYS, map writes, words, updates, hand-backs
    integer N_MAP, N_WORD, N_UPD, N_HB;
    integer f_map, f_word, f_upd, f_hb, scan, k;

    reg [31:0] map_line;      // {enable, index, locate}
    reg [35:0] word_line;     // {last, data}
    reg [103:0] expected_upd; // the next line of front_updates.hex
    reg [175:0] expected_hb;  // the next line of front_handbacks.hex

    // the outputs in the files' format, each field padded to whole bytes:
    // update {seq, stock, side, tick, delta}
    // hand-back {type, flags, seq, stock, side, tick, shares, ref}
    wire [7:0] upd_stock_byte = upd_stock;
    wire [23:0] upd_tick_24 = upd_tick;
    wire [103:0] got_upd = {upd_seq, upd_stock_byte, 7'd0, upd_side, upd_tick_24, upd_delta};

    wire [7:0] hb_stock_byte = hb_stock;
    wire [23:0] hb_tick_24 = hb_tick;
    wire [175:0] got_hb = {hb_type, hb_flags, hb_seq, hb_stock_byte, 7'd0, hb_side, hb_tick_24,
                           hb_shares, hb_ref};


    // ============================================================================================
    // MAIN
    integer words_sent = 0;
    integer msgs_sent = 0;
    integer updates_seen = 0;
    integer handbacks_seen = 0;
    integer cycle = 0;
    integer first_cycle = 0;  // first and last cycle a word was taken
    integer last_cycle = 0;
    integer idle_cycles = 0;  // cycles since anything moved
    integer done_cycles = 0;  // cycles since everything was sent and seen
    reg word_taken = 0;       // msg_data was taken at the last rising edge

    initial begin
        $readmemh({`VEC_DIR, "front_counts.hex"}, counts);
        if (counts[0] !== S || counts[1] !== TB || counts[2] !== SETS || counts[3] !== WAYS) begin
            $display("FAIL: no vectors for S %0d TB %0d SETS %0d WAYS %0d in %s",
                     S, TB, SETS, WAYS, `VEC_DIR);
            $finish;
        end
        N_MAP = counts[4];
        N_WORD = counts[5];
        N_UPD = counts[6];
        N_HB = counts[7];
        f_map = $fopen({`VEC_DIR, "front_map.hex"}, "r");
        f_word = $fopen({`VEC_DIR, "front_words.hex"}, "r");
        f_upd = $fopen({`VEC_DIR, "front_updates.hex"}, "r");
        f_hb = $fopen({`VEC_DIR, "front_handbacks.hex"}, "r");

        @(negedge clk);
        @(negedge clk);
        @(negedge clk);
        @(negedge clk);
        aresetn = 1;

        // stock map, one write per cycle, while the order table clears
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
            if (STALLS) begin
                upd_ready = (cycle % 5) >= 2;
                hb_ready = (cycle % 7) >= 3;
            end else begin
                upd_ready = 1;
                hb_ready = 1;
            end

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

            if (upd_valid && upd_ready) begin
                updates_seen = updates_seen + 1;
                if (updates_seen > N_UPD) begin
                    $display("FAIL: extra update %0d, %0d expected", updates_seen, N_UPD);
                    $finish;
                end
                scan = $fscanf(f_upd, "%h\n", expected_upd);
                if (got_upd !== expected_upd) begin
                    $display("FAIL at update %0d", updates_seen);
                    $display("  got      %h", got_upd);
                    $display("  expected %h", expected_upd);
                    $finish;
                end
                idle_cycles = 0;
            end

            if (hb_valid && hb_ready) begin
                handbacks_seen = handbacks_seen + 1;
                if (handbacks_seen > N_HB) begin
                    $display("FAIL: extra hand-back %0d, %0d expected", handbacks_seen, N_HB);
                    $finish;
                end
                scan = $fscanf(f_hb, "%h\n", expected_hb);
                if (got_hb !== expected_hb) begin
                    $display("FAIL at hand-back %0d", handbacks_seen);
                    $display("  got      %h", got_hb);
                    $display("  expected %h", expected_hb);
                    $finish;
                end
                idle_cycles = 0;
            end

            if (words_sent == N_WORD && !msg_valid && updates_seen == N_UPD &&
                handbacks_seen == N_HB)
                done_cycles = done_cycles + 1;
            @(negedge clk);
        end

        if (done_cycles < 20)
            $display("FAIL: stalled after %0d of %0d words, %0d of %0d updates, %0d of %0d hb",
                     words_sent, N_WORD, updates_seen, N_UPD, handbacks_seen, N_HB);
        else if (msg_count != msgs_sent)
            $display("FAIL: msg_count %0d, messages sent %0d", msg_count, msgs_sent);
        else
            $display("PASS: %0d messages, %0d updates, %0d hand-backs, %0.2f cycles per message",
                     msgs_sent, updates_seen, handbacks_seen,
                     (last_cycle - first_cycle) * 1.0 / msgs_sent);
        $finish;
    end
endmodule
