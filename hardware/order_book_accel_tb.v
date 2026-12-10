`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "vectors/"
`endif

module order_book_accel_tb;
    localparam S = 2, W = 1024, TB = 24, SB = 1;
    localparam [6:0] A_CTRL = 7'h00;
    localparam [6:0] A_STATUS = 7'h04;
    localparam [6:0] A_MSG_DATA = 7'h08;
    localparam [6:0] A_MSG_LAST = 7'h0C;
    localparam [6:0] A_OUT_STATUS = 7'h10;
    localparam [6:0] A_OUT_DATA = 7'h14;
    localparam [6:0] A_BASE_ADDR = 7'h20;
    localparam [6:0] A_BASE_TICK = 7'h24;
    localparam [6:0] A_CNT_MSGS = 7'h28;
    localparam [6:0] A_CNT_UPDATES = 7'h2C;
    localparam [6:0] A_CNT_EVENTS = 7'h30;
    localparam [6:0] A_CNT_HANDBACK = 7'h34;
    localparam [6:0] A_UPD_SEQ = 7'h40;
    localparam [6:0] A_UPD_KEY = 7'h44;
    localparam [6:0] A_UPD_DELTA = 7'h48;
    
    localparam [31:0] C_ENABLE = 1;
    localparam [31:0] C_RESET = 2;
    localparam [31:0] C_DIRECT = 8;
    localparam [31:0] C_STREAM = 16;

    reg clk = 0, aresetn = 0;
    always #5 clk = ~clk;

    // AXI4 lite master signals
    reg [6:0] awaddr = 0, araddr = 0;
    reg awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    reg [31:0] wdata = 0;
    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0] bresp, rresp;
    wire [31:0] rdata;

    // stream
    reg [31:0] s_tdata = 0;
    reg s_tlast = 0, s_tvalid = 0, m_tready = 0;
    wire s_tready, m_tlast, m_tvalid;
    wire [31:0] m_tdata;

    // ITCH parser and order table ports
    wire msg_valid, msg_last, map_we, map_en, core_aresetn, tbl_upd_ready, hb_ready;
    reg msg_ready = 0;
    wire [31:0] msg_data;
    wire [SB-1:0] map_index;
    wire [15:0] map_locate;
    reg hb_valid = 0, hb_side = 0;
    reg [3:0] hb_type = 0, hb_flags = 0;
    reg [31:0] hb_seq = 0, hb_shares = 0;
    reg [23:0] hb_tick = 0;
    reg [63:0] hb_ref = 0;
    reg tbl_valid = 0;
    reg [31:0] tbl_seq = 0, tbl_delta = 0;
    reg [23:0] tbl_tick = 0;

    order_book_accel #(.S(S), .W(W), .TB(TB)) dut (.clk(clk), .aresetn(aresetn), .s_axi_awaddr(awaddr), .s_axi_awvalid(awvalid),
                                                   .s_axi_awready(awready), .s_axi_wdata(wdata), .s_axi_wstrb(4'hf),
                                                   .s_axi_wvalid(wvalid), .s_axi_wready(wready), .s_axi_bresp(bresp),
                                                   .s_axi_bvalid(bvalid), .s_axi_bready(bready), .s_axi_araddr(araddr),
                                                   .s_axi_arvalid(arvalid), .s_axi_arready(arready), .s_axi_rdata(rdata),
                                                   .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
                                                   .s_axis_tdata(s_tdata), .s_axis_tlast(s_tlast), .s_axis_tvalid(s_tvalid),
                                                   .s_axis_tready(s_tready), .m_axis_tdata(m_tdata), .m_axis_tlast(m_tlast),
                                                   .m_axis_tvalid(m_tvalid), .m_axis_tready(m_tready), .msg_valid(msg_valid),
                                                   .msg_ready(msg_ready), .msg_data(msg_data), .msg_last(msg_last), .map_we(map_we),
                                                   .map_index(map_index), .map_locate(map_locate), .map_en(map_en),
                                                   .core_aresetn(core_aresetn), .tbl_upd_valid(tbl_valid), .tbl_upd_ready(tbl_upd_ready),
                                                   .tbl_upd_seq(tbl_seq), .tbl_upd_stock(1'b0), .tbl_upd_side(1'b0),
                                                   .tbl_upd_tick(tbl_tick), .tbl_upd_delta(tbl_delta), .hb_valid(hb_valid),
                                                   .hb_ready(hb_ready), .hb_type(hb_type), .hb_flags(hb_flags), .hb_seq(hb_seq),
                                                   .hb_stock(1'b1), .hb_side(hb_side), .hb_tick(hb_tick), .hb_shares(hb_shares),
                                                   .hb_ref(hb_ref));

    // vectors
    reg [23:0] bases [0:S-1];
    reg [31:0] counts [0:3];
    integer N_UPD, N_EXP, f_upd, f_exp, scanned;
    reg [103:0] upd_vec; // {seq, stock, side, tick, delta}
    reg [111:0] exp_vec; // {type, flags, tick, stock, side, data, seq}
    reg [31:0] ew [0:3];
    integer errors = 0, checked = 0, step, upd_idx, cyc0;

    // open the vector files
    task open_vectors;
        begin
            f_upd = $fopen({`VEC_DIR, "window_updates.hex"}, "r");
            f_exp = $fopen({`VEC_DIR, "window_expected.hex"}, "r");
            if (f_upd == 0 || f_exp == 0) begin
                $display("FAIL: cannot open the vector files in %s", `VEC_DIR);
                $finish;
            end
            checked = 0;
        end
    endtask

    // the next expected record
    task next_expected;
        begin
            scanned = $fscanf(f_exp, "%h\n", exp_vec);
            ew[0] = {exp_vec[111:108], exp_vec[107:104], exp_vec[103:80]};
            ew[1] = {exp_vec[79:72], 23'd0, exp_vec[64]};
            ew[2] = exp_vec[63:32];
            ew[3] = exp_vec[31:0];
        end
    endtask

    // compare a record word with the expected one
    task check_word(input integer wi, input [31:0] got);
        begin
            if (wi == 0) 
                next_expected;
            if (checked >= N_EXP) begin
                errors = errors + 1;
                if (errors < 10) 
                    $display("EXTRA word %0d: %h", wi, got);
            end else if (wi == 0 ? (got[31:24] != ew[0][31:24] || (!got[25] && got[23:0] != ew[0][23:0])) : (got != ew[wi])) begin
                errors = errors + 1;
                if (errors < 10)
                    $display("MISMATCH record %0d word %0d: got %h expected %h", checked, wi, got, ew[wi]); 
            end
            if (wi == 3) 
                checked = checked + 1;
        end
    endtask

    // AXI4 lite write: waiting for the address, data, and response handshakes 
    task axi_write(input [6:0] addr, input [31:0] value);
        reg aw_done, w_done;
        begin
            @(negedge clk);
            awaddr = addr;
            awvalid = 1;
            wdata = value; 
            wvalid = 1; 
            bready = 1;
            aw_done = 0; 
            w_done = 0;
            while (!(aw_done && w_done)) begin
                @(posedge clk);
                if (awvalid && awready)
                    aw_done = 1;
                if (wvalid && wready) 
                    w_done = 1;
                @(negedge clk);
                if (aw_done)
                    awvalid = 0;
                if (w_done)
                    wvalid = 0;
            end
            @(posedge clk);
            while (!bvalid) 
                @(posedge clk);
            @(negedge clk);
            bready = 0;
        end
    endtask

    // AXI4 Lite read
    task axi_read(input [6:0] addr, output [31:0] value);
        begin
            @(negedge clk);
            araddr = addr; 
            arvalid = 1;
            rready = 1;
            @(posedge clk);
            
            while (!arready) 
                @(posedge clk);
            
            @(negedge clk);
            arvalid = 0;
            @(posedge clk);
            
            while (!rvalid)
                @(posedge clk);
            
            value = rdata;
            @(negedge clk);
            rready = 0;
        end
    endtask

    // soft reset, window bases, control mode
    task setup(input [31:0] mode);
        integer idx;
        begin
            axi_write(A_CTRL, C_RESET);
            for (idx = 0; idx < S; idx = idx + 1) begin
                axi_write(A_BASE_ADDR, idx);
                axi_write(A_BASE_TICK, bases[idx]);
            end
            axi_write(A_CTRL, mode); 
        end
    endtask

    // read every record waiting in the output FIFO and check them
    task drain_lite;
        reg [31:0] cnt, value;
        integer idx, word_idx;
        begin 
            axi_read(A_OUT_STATUS, cnt);
            for (idx = 0; idx < cnt; idx = idx + 1)
                for (word_idx = 0; word_idx < 4; word_idx = word_idx + 1) begin
                    axi_read(A_OUT_DATA, value);
                    check_word(word_idx, value);
                end
        end
    endtask


    // send one hand back from the order table
    task send_hb(input [3:0] rec_type, input [3:0] rec_flags, input [31:0] rec_seq, input rec_side, input [23:0] rec_tick,
                 input [31:0] rec_shares, input [63:0] rec_ref);
        integer waited; 
        begin
            @(negedge clk);
            hb_type = rec_type;
            hb_flags = rec_flags;
            hb_seq = rec_seq; 
            hb_side = rec_side;
            hb_tick = rec_tick; 
            hb_shares = rec_shares; 
            hb_ref = rec_ref;
            hb_valid = 1;
            @(posedge clk);
            waited = 0;
            while (!hb_ready && waited < 1000) begin
                @(posedge clk);
                waited = waited + 1; 
            end
            @(negedge clk);
            hb_valid = 0;
            if (waited >= 1000) begin
                errors = errors + 1;
                $display("hand back seq %0d was never taken", rec_seq);
            end
        end
    endtask

    // wait for a record over AXI4 Lite and read its four words
    task read_record;
        reg [31:0] cnt;
        integer waited, idx;
        begin
            cnt = 0;
            waited = 0;
            while (cnt == 0 && waited < 100) begin
                axi_read(A_OUT_STATUS, cnt);
                waited = waited + 1;
            end 
            for (idx = 0; idx < 4; idx = idx + 1)
                axi_read(A_OUT_DATA, ew[idx]);
        end
    endtask

    // stream driver
    reg stream_on = 0;
    integer s_sent = 0, s_word = 0, s_loaded = -1;
    always @(negedge clk) begin
        m_tready = stream_on && (($random & 3) != 0);
        if (stream_on && s_sent < N_UPD) begin
            if (s_loaded != s_sent) begin
                scanned = $fscanf(f_upd, "%h\n", upd_vec);
                s_loaded = s_sent;
            end
            s_tdata = (s_word == 0) ? upd_vec[103:72] : 
                                    ((s_word == 1) ? {upd_vec[56], {(7 - SB){1'b0}}, upd_vec[64 +: SB], upd_vec[55:32]} : upd_vec[31:0]);
            s_tlast = (s_word == 2);
            s_tvalid = 1;
        end else begin
            s_tvalid = 0; 
        end
    end


    // stream monitor
    integer m_word = 0;
    always @(posedge clk) begin
        if (s_tvalid && s_tready) begin
            s_word = (s_word == 2) ? 0 : s_word + 1;
            if (s_word == 0)
                s_sent = s_sent + 1;
        end
        if (m_tvalid && m_tready) begin
            check_word(m_word, m_tdata);
            if ((m_word == 3) != m_tlast) begin
                errors = errors + 1;
                $display("TLAST wrong on word %0d", m_word);
            end
            m_word = (m_word == 3) ? 0 : m_word + 1;
        end
    end 


    // message path monitor 
    integer msgs_seen = 0;
    reg [31:0] msg_expect [0:4];
    reg msg_last_expect [0:4];
    always @(posedge clk) begin
        if (msg_valid && msg_ready) begin
            if (msg_data != msg_expect[msgs_seen] || msg_last != msg_last_expect[msgs_seen]) begin
                errors = errors + 1;
                $display("MSG word %0d: got %h last %b", msgs_seen, msg_data, msg_last);
            end
            msgs_seen = msgs_seen + 1;
        end
    end
    always @(negedge clk)  begin
        msg_ready = ($random & 1); 
    end


    reg [31:0] value; 
    integer lite_cycles, stream_cycles;
    initial begin
        $readmemh({`VEC_DIR, "window_counts.hex"}, counts);
        $readmemh({`VEC_DIR, "window_bases.hex"}, bases);
        if (counts[0] != S || counts[1] != W) begin
            $display("FAIL: vectors were made for S=%0d W=%0d", counts[0], counts[1]);
            $finish;
        end
        N_UPD = counts[2];
        N_EXP = counts[3];
        repeat (4) @(negedge clk);
        aresetn = 1;

        // 1. AXI4 lite direct level updates
        open_vectors;
        setup(C_ENABLE | C_DIRECT);
        cyc0 = $time / 10;
        for (upd_idx = 0; upd_idx < N_UPD; upd_idx = upd_idx + 1) begin
            scanned = $fscanf(f_upd, "%h\n", upd_vec);
            axi_write(A_UPD_SEQ, upd_vec[103:72]);
            axi_write(A_UPD_KEY, {upd_vec[56], {(7 - SB){1'b0}}, upd_vec[64 +: SB], upd_vec[55:32]});
            axi_write(A_UPD_DELTA, upd_vec[31:0]);
            if (upd_idx % 8 == 7)
                drain_lite;
        end
        for (step = 0; step < 50; step = step + 1)
            drain_lite;
        lite_cycles = $time / 10 - cyc0;
        if (checked != N_EXP) begin
            errors = errors + 1;
            $display("AXI4 Lite: %0d of %0d records arrived", checked, N_EXP);
        end
        axi_read(A_CNT_UPDATES, value);
        if (value != N_UPD) begin
            errors = errors + 1;
            $display("CNT_UPDATES %0d, expected %0d", value, N_UPD);
        end
        $display("AXI4 Lite: %0d updates, %0d records checked, %0d cycles (%0d.%0d per update, testbench master)",
                 N_UPD, checked, lite_cycles, lite_cycles / N_UPD, (lite_cycles * 10 / N_UPD) % 10);
        $fclose(f_upd);
        $fclose(f_exp);

        // 2. AXI4 Stream direct level updates
        open_vectors;
        setup(C_ENABLE | C_DIRECT | C_STREAM);
        cyc0 = $time / 10;
        stream_on = 1;
        wait (s_sent == N_UPD);
        step = 0;
        while (checked < N_EXP && step < 10 * W) begin
            @(posedge clk);
            step = step + 1;
        end
        stream_on = 0;
        stream_cycles = $time / 10 - cyc0;
        if (checked != N_EXP) begin
            errors = errors + 1;
            $display("AXI4 Stream: %0d of %0d records arrived", checked, N_EXP);
        end
        $display("AXI4 Stream: %0d updates, %0d records checked, %0d cycles (%0d.%0d per update, output ready 75%%)",
                 N_UPD, checked, stream_cycles, stream_cycles / N_UPD, (stream_cycles * 10 / N_UPD) % 10);
        $fclose(f_upd);
        $fclose(f_exp);

        // 3. send message words to the parser
        setup(C_ENABLE);
        msg_expect[0] = 32'h11223341; msg_last_expect[0] = 0;
        msg_expect[1] = 32'h55667788; msg_last_expect[1] = 1;
        msg_expect[2] = 32'h00000044; msg_last_expect[2] = 1;
        axi_write(A_MSG_DATA, msg_expect[0]);
        axi_write(A_MSG_LAST, msg_expect[1]);
        axi_write(A_MSG_LAST, msg_expect[2]);
        repeat (20) @(negedge clk);
        if (msgs_seen != 3) begin
            errors = errors + 1;
            $display("MSG: %0d of 3 words reached the parser port", msgs_seen);
        end
        axi_read(A_CNT_MSGS, value);
        if (value != 2) begin
            errors = errors + 1;
            $display("CNT_MSGS %0d, expected 2", value);
        end
        
        // 4. records in seq order
        @(negedge clk);
        tbl_seq = 32'd10; tbl_tick = bases[0] + 5; tbl_delta = 32'd100; tbl_valid = 1;
        @(posedge clk);
        while (!tbl_upd_ready) @(posedge clk);
        @(negedge clk);
        tbl_valid = 0;
        send_hb(4'd3, 4'd1, 32'd11, 1'b1, 24'd0, 32'd0, 64'd0);
        read_record;
        if (ew[0][31:28] != 4'd1 || ew[3] != 32'd10) begin
            errors = errors + 1;
            $display("ORDER: first record type %0d seq %0d, expected the window record (seq 10)", ew[0][31:28], ew[3]);
        end
        read_record;
        if (ew[0] != 32'h31000000 || ew[1] != 32'h01000001 || ew[3] != 32'd11) begin 
            errors = errors + 1;
            $display("type 3 record %h %h %h %h", ew[0], ew[1], ew[2], ew[3]);
        end

        // 5. an eviction 
        send_hb(4'd4, 4'd0, 32'd12, 1'b0, 24'd69123, 32'd250, 64'h0012_3456_89AB_CDEF);
        read_record;
        if (ew[0] != {4'd4, 4'd0, 24'd69123} || ew[1] != {8'd1, 23'h123456, 1'b0} ||
            ew[2] != 32'd250 || ew[3] != 32'h89ABCDEF) begin
            errors = errors + 1;
            $display("type 4 record %h %h %h %h", ew[0], ew[1], ew[2], ew[3]);
        end
        
        axi_read(A_CNT_HANDBACK, value);
        
        if (value != 2) begin
            errors = errors + 1;
            $display("CNT_HANDBACK %0d, expected 2", value);
        end

        if (errors == 0)
            $display("PASS");
        else
            $display("FAIL: %0d errors", errors);
        
        $finish;
    end

    initial begin
        #(64'd2000000000);
        $display("TIMEOUT");
        $display("FAIL");
        $finish; 
    end
endmodule
