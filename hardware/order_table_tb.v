`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "vectors/"
`endif

module order_table_tb;
    parameter S = 2;            // IVV and SPY
    parameter TB = 24;          // Bits for a price in ticks
    parameter SETS = 1024;      // sets, a power of two
    parameter WAYS = 8;         // orders per set
    parameter STALLS = 1;       // 1 adds stalls

    localparam SB = $clog2(S);          // Bits for number of stock indices
    localparam TIMEOUT = SETS + 1000;   // cycles with no progress; the table clears SETS first

    reg clk = 0;
    reg aresetn = 0;
    always #5 clk = ~clk; // 100 MHz


    // [B] Parsed record: testbench to order table
    // ============================================================================================
    reg rec_valid = 0;
    wire rec_ready;
    reg [2:0] rec_op = 0;
    reg [31:0] rec_seq = 0;
    reg [SB-1:0] rec_stock = 0;
    reg [63:0] rec_ref = 0;
    reg [63:0] rec_new_ref = 0;
    reg rec_side = 0;
    reg [31:0] rec_shares = 0;
    reg [TB-1:0] rec_tick = 0;
    reg rec_subtick = 0;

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
    wire err_overfill;

    order_table #(.S(S), .TB(TB), .SETS(SETS), .WAYS(WAYS)) dut (
        .clk(clk),
        .aresetn(aresetn),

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

        .err_overfill(err_overfill)
    );


    // ============================================================================================
    // VECTOR FILES
    reg [31:0] counts [0:4]; // SETS, WAYS, records, updates, hand-backs
    integer N_REC, N_UPD, N_HB;
    integer f_rec, f_upd, f_hb, scan;

    reg [247:0] rec_line;     // {op, seq, stock, side, subtick, ref, new_ref, shares, tick}
    reg [103:0] expected_upd; // the next line of table_updates.hex
    reg [175:0] expected_hb;  // the next line of table_handbacks.hex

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
    integer records_sent = 0;
    integer updates_seen = 0;
    integer handbacks_seen = 0;
    integer cycle = 0;
    integer first_cycle = 0;  // first and last cycle a record was taken
    integer last_cycle = 0;
    integer idle_cycles = 0;  // cycles since anything moved
    integer done_cycles = 0;  // cycles since everything was sent and seen
    reg record_taken = 0;     // the record was taken at the last rising edge

    initial begin
        $readmemh({`VEC_DIR, "table_counts.hex"}, counts);
        if (counts[0] !== SETS || counts[1] !== WAYS) begin
            $display("FAIL: no vectors for SETS %0d WAYS %0d in %s", SETS, WAYS, `VEC_DIR);
            $finish;
        end
        N_REC = counts[2];
        N_UPD = counts[3];
        N_HB = counts[4];
        f_rec = $fopen({`VEC_DIR, "table_records.hex"}, "r");
        f_upd = $fopen({`VEC_DIR, "table_updates.hex"}, "r");
        f_hb = $fopen({`VEC_DIR, "table_handbacks.hex"}, "r");

        @(negedge clk);
        @(negedge clk);
        @(negedge clk);
        @(negedge clk);
        aresetn = 1;

        while (done_cycles < 20 && idle_cycles < TIMEOUT) begin
            // artificial random stalls
            if (STALLS) begin
                upd_ready = (cycle % 5) >= 2;
                hb_ready = (cycle % 7) >= 3;
            end else begin
                upd_ready = 1;
                hb_ready = 1;
            end

            // the next record once the current one is taken
            if (!rec_valid || record_taken) begin
                if (records_sent < N_REC && (!STALLS || (cycle % 3) != 0)) begin
                    scan = $fscanf(f_rec, "%h\n", rec_line);
                    rec_op = rec_line[242:240];
                    rec_seq = rec_line[239:208];
                    rec_stock = rec_line[200+SB-1:200];
                    rec_side = rec_line[192];
                    rec_subtick = rec_line[184];
                    rec_ref = rec_line[183:120];
                    rec_new_ref = rec_line[119:56];
                    rec_shares = rec_line[55:24];
                    rec_tick = rec_line[TB-1:0];
                    rec_valid = 1;
                    records_sent = records_sent + 1;
                end else begin
                    rec_valid = 0;
                end
            end

            // transfer when valid and ready are both high
            @(posedge clk);
            cycle = cycle + 1;
            idle_cycles = idle_cycles + 1;

            record_taken = rec_valid && rec_ready;
            if (record_taken) begin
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

            if (records_sent == N_REC && !rec_valid && updates_seen == N_UPD &&
                handbacks_seen == N_HB)
                done_cycles = done_cycles + 1;
            @(negedge clk);
        end

        if (done_cycles < 20)
            $display("FAIL: stalled after %0d of %0d records, %0d of %0d updates, %0d of %0d hb",
                     records_sent, N_REC, updates_seen, N_UPD, handbacks_seen, N_HB);
        else
            $display("PASS: %0d records, %0d updates, %0d hand-backs, %0.2f cycles per record",
                     records_sent, updates_seen, handbacks_seen,
                     (last_cycle - first_cycle) * 1.0 / (records_sent - 1));
        $finish;
    end
endmodule
