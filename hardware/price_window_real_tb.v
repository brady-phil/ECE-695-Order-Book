`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "vectors/"
`endif

module price_window_real_tb;
    localparam S = 8, W = 1024, TB = 24;
    localparam SB = $clog2(S);

    reg clk = 0, aresetn = 0;
    always #5 clk = ~clk;

    reg upd_valid = 0;
    wire upd_ready;
    reg [31:0] upd_seq = 0, upd_delta = 0;
    reg [SB-1:0] upd_stock = 0;
    reg upd_side = 0;
    reg [TB-1:0] upd_tick = 0;
    wire win_valid, win_side;
    reg win_ready = 0;
    wire [3:0] win_type, win_flags;
    wire [TB-1:0] win_tick;
    wire [SB-1:0] win_stock;
    wire [31:0] win_data, win_seq;
    reg cfg_base_we = 0;
    reg [SB-1:0] cfg_base_stock = 0;
    reg [TB-1:0] cfg_base_tick = 0;
    wire err_negative;


    price_window #(.S(S), .W(W), .TB(TB)) dut (
        .clk(clk), .aresetn(aresetn),
        .upd_valid(upd_valid), .upd_ready(upd_ready), .upd_seq(upd_seq),
        .upd_stock(upd_stock), .upd_side(upd_side), .upd_tick(upd_tick), .upd_delta(upd_delta),
        .win_valid(win_valid), .win_ready(win_ready), .win_type(win_type), .win_flags(win_flags),
        .win_tick(win_tick), .win_stock(win_stock), .win_side(win_side), .win_data(win_data),
        .win_seq(win_seq),
        .cfg_base_we(cfg_base_we), .cfg_base_stock(cfg_base_stock), .cfg_base_tick(cfg_base_tick),
        .err_negative(err_negative));


    // vector files
    reg [TB-1:0] base [0:S-1];
    reg [31:0] counts [0:3]; // S, W, number of updates, number of records
    integer N_UPDATES = 0, N_EXP = 0, f_upd = 0, f_exp = 0, r;
    reg [103:0] u; // {seq, stock, side, tick, delta}
    reg [111:0] e; // {type, flags, tick, stock, side, data, seq}

    // next expected record: {type, flags, tick, stock, side, data, seq}
    reg [3:0] q_type, q_flags;
    reg [TB-1:0] q_tick;
    reg [SB-1:0] q_stock;
    reg q_side;
    reg [31:0] q_data, q_seq;

    integer errors = 0, records = 0, handbacks = 0, price_moves = 0, empties = 0;

    task next_expected;
        begin
            r = $fscanf(f_exp, "%h\n", e);
            q_type = e[111:108];
            q_flags = e[107:104];
            q_tick = e[103:80];
            q_stock = e[79:72];
            q_side = e[64];
            q_data = e[63:32];
            q_seq = e[31:0];
        end
    endtask


    // stimulus counters
    integer sent = 0, handled = 0, stall_cycles = 0, run_cycles = 0;
    reg ready_to_start = 0;

    always @(posedge clk) begin
        if (win_valid && win_ready) begin
            records = records + 1;
            if (records > N_EXP) begin
                errors = errors + 1;
                $display("EXTRA record seq %0d type %0d", win_seq, win_type);
            end else begin
                next_expected;
                if (win_type != q_type || win_flags != q_flags ||
                    win_data != q_data || win_seq != q_seq ||
                    win_stock != q_stock || win_side != q_side ||
                    (!(win_flags & 2) && win_tick != q_tick)) begin
                    errors = errors + 1;
                    if (errors < 10)
                        $display("MISMATCH: got seq %0d type %0d flags %b tick %0d data %0d; expected seq %0d type %0d flags %b tick %0d data %0d",
                                 win_seq, win_type, win_flags, win_tick, win_data, q_seq, q_type, q_flags,
                                 q_tick, q_data);
                end
            end
            if (win_type == 2)
                handbacks = handbacks + 1;
            if (win_flags & 1)
                price_moves = price_moves + 1;
            if (win_flags & 2)
                empties = empties + 1;
        end

        if (aresetn && sent < N_UPDATES) begin
            if (upd_valid)
                run_cycles = run_cycles + 1;
            if (upd_valid && !upd_ready)
                stall_cycles = stall_cycles + 1;
            if (upd_valid && upd_ready)
                sent = sent + 1;
        end
    end

    task next_update;
        begin
            r = $fscanf(f_upd, "%h\n", u);
            upd_seq = u[103:72];
            upd_stock = u[71:64];
            upd_side = u[56];
            upd_tick = u[55:32];
            upd_delta = u[31:0];
            upd_valid = 1;
        end
    endtask

    // updates are sent back to back, so every stall cycle comes from the window
    always @(negedge clk) begin
        win_ready = ($random & 3) != 0;
        if (sent != handled) begin
            handled = sent;
            if (sent < N_UPDATES)
                next_update;
            else
                upd_valid = 0;
        end else if (!upd_valid && ready_to_start && sent < N_UPDATES) begin
            next_update;
        end
    end

    integer k;
    initial begin
        $readmemh({`VEC_DIR, "window_counts.hex"}, counts);
        $readmemh({`VEC_DIR, "window_bases.hex"}, base);
        if (counts[0] != S || counts[1] != W) begin
            $display("FAIL: vectors were made for S=%0d W=%0d, testbench has S=%0d W=%0d", counts[0], counts[1], S, W);
            $finish;
        end
        N_UPDATES = counts[2];
        N_EXP = counts[3];
        f_upd = $fopen({`VEC_DIR, "window_updates.hex"}, "r");
        f_exp = $fopen({`VEC_DIR, "window_expected.hex"}, "r");
        if (f_upd == 0 || f_exp == 0) begin
            $display("FAIL: cannot open the vector files in %s", `VEC_DIR);
            $finish;
        end
        repeat (4) @(negedge clk);

        aresetn = 1;

        @(negedge clk);
        for (k = 0; k < S; k = k + 1) begin
            cfg_base_we = 1;
            cfg_base_stock = k;
            cfg_base_tick = base[k];
            @(negedge clk);
        end
        cfg_base_we = 0;
        wait (upd_ready); // memory clear done, so its cycles are not counted as stalls
        @(negedge clk);
        ready_to_start = 1;

        wait (sent == N_UPDATES);
        k = 0;
        while (records < N_EXP && k < 100 * W) begin // drain remaining records
            @(posedge clk);
            k = k + 1;
        end

        if (records < N_EXP) begin
            errors = errors + 1;
            $display("MISSING: %0d expected records never arrived", N_EXP - records);
        end
        $display("%0d updates, %0d records (%0d price moves, %0d side-empty, %0d hand-backs), err_negative=%0d",
                 N_UPDATES, records, price_moves, empties, handbacks, err_negative);
        $display("throughput: %0d updates in %0d offered cycles, %0d stall cycles", N_UPDATES, run_cycles, stall_cycles);
        if (errors == 0)
            $display("PASS");
        else
            $display("FAIL: %0d errors", errors);
        $fclose(f_upd);
        $fclose(f_exp);
        $finish;
    end

    initial begin
        #1;
        #(64'd400 * N_UPDATES + 64'd1000000);
        $display("TIMEOUT: %0d of %0d updates accepted", sent, N_UPDATES);
        $display("FAIL");
        $finish;
    end
endmodule