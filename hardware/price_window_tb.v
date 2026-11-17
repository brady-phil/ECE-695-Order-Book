`timescale 1ns / 1ps

module price_window_tb;
    localparam S = 2, W = 16, TB = 24;
    localparam SB = $clog2(S);
    localparam N_UPDATES = 20000;
    localparam QD = 4096;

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


    // reference model
    reg [TB-1:0] base [0:S-1];
    reg [31:0] lvl [0:2*S*W-1]; // {stock, side, index}

    // queue of expected records: {type, flags, tick, stock, side, data, seq, check_tick}
    reg [3:0] q_type [0:QD-1];
    reg [3:0] q_flags [0:QD-1];
    reg [TB-1:0] q_tick [0:QD-1];
    reg [SB-1:0] q_stock [0:QD-1];
    reg q_side [0:QD-1];
    reg [31:0] q_data [0:QD-1];
    reg [31:0] q_seq [0:QD-1];
    integer q_wr = 0, q_rd = 0;

    integer errors = 0, records = 0, handbacks = 0, price_moves = 0, empties = 0;

    task push(input [3:0] t, input [3:0] f, input [TB-1:0] tk, input integer st, input integer sd, input [31:0] dt, input [31:0] sq);
        begin
            q_type[q_wr % QD] = t;
            q_flags[q_wr % QD] = f;
            q_tick[q_wr % QD] = tk;
            q_stock[q_wr % QD] = st;
            q_side[q_wr % QD] = sd;
            q_data[q_wr % QD] = dt;
            q_seq[q_wr % QD] = sq;
            q_wr = q_wr + 1;
        end
    endtask

    // best level of a side
    task best_of(input integer st, input integer sd, output reg found, output integer idx, output reg [31:0] size);
        integer k;
        begin
            found = 0;
            idx = 0;
            size = 0;
            for (k = 0; k < W; k = k + 1)
                if (lvl[(st * 2 + sd) * W + k] != 0)
                    if (!found || (sd ? k < idx : k > idx)) begin
                        found = 1;
                        idx = k;
                        size = lvl[(st * 2 + sd) * W + k];
                    end
        end
    endtask

    // apply one accepted update and queue the record the window should send
    task model(input integer st, input integer sd, input [TB-1:0] tick, input [31:0] delta, input [31:0] sq);
        reg f0, f1;
        integer i0, i1, rel, a;
        reg [31:0] s0, s1;
        reg [32:0] sum;
        begin
            rel = tick - base[st];
            if (rel < 0 || rel >= W) begin
                push(2, 0, tick, st, sd, delta, sq);
            end else begin
                best_of(st, sd, f0, i0, s0);
                a = (st * 2 + sd) * W + rel;
                sum = {1'b0, lvl[a]} + {delta[31], delta};
                lvl[a] = sum[32] ? 0 : sum[31:0];
                best_of(st, sd, f1, i1, s1);
                
                if (f1 != f0 || (f1 && i1 != i0))
                    push(1, f1 ? 4'b0001 : 4'b0011, base[st] + i1, st, sd, f1 ? s1 : 0, sq);
                else if (f1 && s1 != s0)
                    push(1, 0, base[st] + i1, st, sd, s1, sq);
            end
        end
    endtask


    // stimulus counters
    integer sent = 0, handled = 0, stall_cycles = 0, run_cycles = 0, gap;
    integer st, sd, rel, cur;
    reg [31:0] d;
    reg ready_to_start = 0;

    always @(posedge clk) begin
        if (win_valid && win_ready) begin
            records = records + 1;
            if (q_rd == q_wr) begin
                errors = errors + 1;
                $display("EXTRA record seq %0d type %0d", win_seq, win_type);
            end else begin
                if (win_type != q_type[q_rd % QD] || win_flags != q_flags[q_rd % QD] ||
                    win_data != q_data[q_rd % QD] || win_seq != q_seq[q_rd % QD] ||
                    win_stock != q_stock[q_rd % QD] || win_side != q_side[q_rd % QD] ||
                    (!(win_flags & 2) && win_tick != q_tick[q_rd % QD])) begin
                    errors = errors + 1;
                    if (errors < 10)
                        $display("MISMATCH: got seq %0d type %0d flags %b tick %0d data %0d; expected seq %0d type %0d flags %b tick %0d data %0d",
                                 win_seq, win_type, win_flags, win_tick, win_data, q_seq[q_rd % QD], q_type[q_rd % QD], q_flags[q_rd % QD],
                                 q_tick[q_rd % QD], q_data[q_rd % QD]);
                end
                q_rd = q_rd + 1;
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
            if (upd_valid && upd_ready) begin
                model(upd_stock, upd_side, upd_tick, upd_delta, upd_seq);
                sent = sent + 1;
            end
        end
    end

    task next_update;
        begin
            st = $unsigned($random) % S;
            sd = $unsigned($random) % 2;
            rel = ($unsigned($random) % (W + 6)) - 3; // a few ticks outside each edge
            cur = (rel >= 0 && rel < W) ? lvl[(st * 2 + sd) * W + rel] : 0;
            // phases: mostly adds, then mostly removals, so sides fill up and drain
            case (($unsigned($random) % 8) + ((sent / 1000) % 2 ? 3 : 0))
                0, 1, 2, 3: d = 1 + $unsigned($random) % 500; // add
                4, 5, 6: d = -cur; // empty the level
                7: d = cur > 1 ? -(1 + $unsigned($random) % (cur - 1)) : 1; // partial removal
                default: d = -cur; // empty the level
            endcase

            upd_stock = st;
            upd_side = sd;
            upd_tick = base[st] + rel;
            upd_delta = d;
            upd_valid = 1;
        end
    endtask

    always @(negedge clk) begin
        win_ready = ($random & 3) != 0;
        if (sent != handled) begin
            handled = sent;
            upd_seq = upd_seq + 1;
            gap = ($unsigned($random) % 4 == 0);
            
            if (!gap && sent < N_UPDATES)
                next_update;
            else
                upd_valid = 0;
        end else if (!upd_valid && ready_to_start && sent < N_UPDATES) begin
            next_update;
        end
    end

    integer k;
    initial begin
        for (k = 0; k < 2 * S * W; k = k + 1) 
            lvl[k] = 0;
        base[0] = 100;
        base[1] = 200;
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
        ready_to_start = 1;
        
        wait (sent == N_UPDATES);
        k = 0;
        while (q_rd != q_wr && k < 100 * W) begin // drain remaining records
            @(posedge clk);
            k = k + 1;
        end
        
        if (q_rd != q_wr) begin
            errors = errors + 1;
            $display("MISSING: %0d expected records never arrived", q_wr - q_rd);
        end
        $display("%0d updates, %0d records (%0d price moves, %0d side-empty, %0d hand-backs), err_negative=%0d",
                 N_UPDATES, records, price_moves, empties, handbacks, err_negative);
        $display("throughput: %0d updates in %0d offered cycles, %0d stall cycles", N_UPDATES, run_cycles, stall_cycles);
        if (errors == 0) 
            $display("PASS");
        else 
            $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #(N_UPDATES * 400);
        $display("TIMEOUT: %0d of %0d updates accepted", sent, N_UPDATES);
        $display("FAIL");
        $finish;
    end
endmodule