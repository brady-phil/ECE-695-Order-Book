`timescale 1ns / 1ps

`ifndef VEC_DIR
`define VEC_DIR "vectors/"
`endif


module order_book_top_tb;
    parameter S = 2;
    parameter TB = 24;
    parameter SETS = 1024;
    parameter WAYS = 8;
    localparam MAX_WORDS = 1 << 20; 
    localparam MAX_RECS = 1 << 18;
    localparam SB = $clog2(S); 

    localparam [6:0] A_CTRL = 7'h00;
    localparam [6:0] A_MSG_DATA = 7'h08;
    localparam [6:0] A_MSG_LAST = 7'h0C;
    localparam [6:0] A_OUT_STATUS = 7'h10;
    localparam [6:0] A_OUT_DATA = 7'h14;
    localparam [6:0] A_MAP_ADDR = 7'h18;
    localparam [6:0] A_MAP_CTRL = 7'h1C;
    localparam [6:0] A_BASE_ADDR = 7'h20;
    localparam [6:0] A_BASE_TICK = 7'h24;
    localparam [6:0] A_CNT_MSGS = 7'h28;
    localparam [6:0] A_CNT_UPDATES = 7'h2C;
    localparam [6:0] A_CNT_EVENTS = 7'h30;
    localparam [6:0] A_CNT_HANDBACK = 7'h34;
    localparam [31:0] C_ENABLE = 1;
    localparam [31:0] C_RESET = 2; 
    localparam [31:0] C_STREAM = 16;

    reg clk = 0, aresetn = 0;
    always #5 clk = ~clk;

    // AXI4 Lite master
    reg [6:0] awaddr = 0, araddr = 0; 
    reg awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    reg [31:0] wdata = 0;
    wire awready, wready, bvalid, arready, rvalid;
    wire [1:0] bresp, rresp;
    wire [31:0] rdata;

    // AXI4 Stream
    reg [31:0] s_tdata = 0;
    reg s_tlast = 0, s_tvalid = 0, m_tready = 0;
    wire s_tready, m_tlast, m_tvalid;
    wire [31:0] m_tdata;

    order_book_top #(.S(S), .TB(TB), .SETS(SETS), .WAYS(WAYS)) dut (.clk(clk), .aresetn(aresetn), .s_axi_awaddr(awaddr),
                                                                    .s_axi_awvalid(awvalid), .s_axi_awready(awready), .s_axi_wdata(wdata),
                                                                    .s_axi_wstrb(4'hf), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
                                                                    .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
                                                                    .s_axi_araddr(araddr), .s_axi_arvalid(arvalid),
                                                                    .s_axi_arready(arready), .s_axi_rdata(rdata), .s_axi_rresp(rresp),
                                                                    .s_axi_rvalid(rvalid), .s_axi_rready(rready), .s_axis_tdata(s_tdata),
                                                                    .s_axis_tlast(s_tlast), .s_axis_tvalid(s_tvalid),
                                                                    .s_axis_tready(s_tready), .m_axis_tdata(m_tdata),
                                                                    .m_axis_tlast(m_tlast), .m_axis_tvalid(m_tvalid),
                                                                    .m_axis_tready(m_tready));

    // vectors
    reg [31:0] front_counts [0:7]; // S, TB, SETS, WAYS, map writes, words, updates, hand-backs
    reg [31:0] top_counts [0:1]; // W, records
    reg [23:0] bases [0:S-1];
    reg [31:0] map_writes [0:S-1]; // {enable[31:24], index[23:16], locate[15:0]}
    reg [32:0] words [0:MAX_WORDS-1]; // {last, data}
    reg [127:0] expected [0:MAX_RECS-1]; // words 0 to 3
    integer n_words, n_msgs, n_recs, n_upd;

    // checker state
    integer errors = 0, checked = 0;
    integer n_type [0:15];
    reg [31:0] got [0:3];

    // compare a received record with the expected one
    task check_record;
        reg [127:0] exp_rec;
        reg [31:0] exp_word [0:3];
        reg [3:0] rec_type;
        reg bad;
        integer idx;
        begin
            rec_type = got[0][31:28];
            n_type[rec_type] = n_type[rec_type] + 1;
            if (checked >= n_recs) begin
                errors = errors + 1;
                if (errors < 10)
                    $display("EXTRA record: %h %h %h %h", got[0], got[1], got[2], got[3]);
            end else begin
                exp_rec = expected[checked];
                for (idx = 0; idx < 4; idx = idx + 1)
                    exp_word[idx] = exp_rec[127 - 32 * idx -: 32];
                if (rec_type == 4'd1 && got[0][25]) // side is empty (the tick is not meaningful)
                    bad = (got[0][31:24] != exp_word[0][31:24]) || (got[1] != exp_word[1]) ||
                          (got[2] != exp_word[2]) || (got[3] != exp_word[3]);
                else if (rec_type == 4'd3) // order hand-back, so word 2 is unused
                    bad = (got[0] != exp_word[0]) || (got[1] != exp_word[1]) || (got[3] != exp_word[3]);
                else
                    bad = (got[0] != exp_word[0]) || (got[1] != exp_word[1]) ||
                          (got[2] != exp_word[2]) || (got[3] != exp_word[3]);
                if (bad) begin
                    errors = errors + 1;
                    if (errors < 10)
                        $display("MISMATCH record %0d: got %h %h %h %h expected %h %h %h %h", checked,
                                got[0], got[1], got[2], got[3], exp_word[0], exp_word[1], exp_word[2],
                                exp_word[3]);
                end
            end 
            checked = checked + 1;
        end
    endtask

    // AXI4 lite write, waiting for the address, then data and response handshakes 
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

    // soft reset, window bases, stock map, and then the mode
    task setup(input [31:0] mode);
        integer idx;
        begin
            axi_write(A_CTRL, C_RESET);
            for (idx = 0; idx < S; idx = idx + 1) begin
                axi_write(A_BASE_ADDR, idx);
                axi_write(A_BASE_TICK, bases[idx]);
                axi_write(A_MAP_ADDR, {8'd0, map_writes[idx][23:16], map_writes[idx][15:0]});
                axi_write(A_MAP_CTRL, map_writes[idx][31:24]);
            end
            for (idx = 0; idx < 16; idx = idx + 1) 
                n_type[idx] = 0;
            checked = 0;
            axi_write(A_CTRL, mode);
        end
    endtask

    // read and check every record waiting in the output FIFO
    task drain_lite;
        reg [31:0] cnt;
        integer rec_idx, word_idx;
        begin
            axi_read(A_OUT_STATUS, cnt);
            for (rec_idx = 0; rec_idx < cnt; rec_idx = rec_idx + 1) begin
                for (word_idx = 0; word_idx < 4; word_idx = word_idx + 1)
                    axi_read(A_OUT_DATA, got[word_idx]);
                check_record;
            end
        end
    endtask

    // compare the counters with the vectors 
    task check_counters(input [8*8-1:0] name);
        reg [31:0] value;
        begin
            axi_read(A_CNT_MSGS, value);
            if (value != n_msgs) begin
                errors = errors + 1;
                $display("%0s: CNT_MSGS %0d, expected %0d", name, value, n_msgs); 
            end
            axi_read(A_CNT_UPDATES, value);
            if (value != n_upd) begin
                errors = errors + 1;
                $display("%0s: CNT_UPDATES %0d, expected %0d", name, value, n_upd);
            end
            axi_read(A_CNT_EVENTS, value);
            if (value != n_type[1]) begin
                errors = errors + 1;
                $display("%0s: CNT_EVENTS %0d, expected %0d", name, value, n_type[1]);
            end
            axi_read(A_CNT_HANDBACK, value);
            if (value != n_type[2] + n_type[3] + n_type[4]) begin
                errors = errors + 1;
                $display("%0s: CNT_HANDBACK %0d, expected %0d", name, value,
                         n_type[2] + n_type[3] + n_type[4]);
            end
            if (checked != n_recs) begin
                errors = errors + 1;
                $display("%0s: %0d of %0d records arrived", name, checked, n_recs);
            end
        end
    endtask

    // stream driver
    reg stream_on = 0;
    integer s_idx = 0, m_word = 0;
    always @(negedge clk) begin
        m_tready = stream_on && (($random & 3) != 0);
        if (stream_on && s_idx < n_words && ($random & 7) != 0) begin
            {s_tlast, s_tdata} = words[s_idx];
            s_tvalid = 1;
        end else if (!(s_tvalid && !s_tready)) begin // hold a word until it is taken (handshake)
            s_tvalid = 0;
        end
    end

    // stream monitor
    always @(posedge clk) begin
        if (s_tvalid && s_tready)
            s_idx = s_idx + 1;
        if (m_tvalid && m_tready) begin
            got[m_word] = m_tdata; 
            if ((m_word == 3) != m_tlast) begin
                errors = errors + 1;
                $display("TLAST wrong on word %0d", m_word);
            end
            if (m_word == 3)
                check_record;
            m_word = (m_word == 3) ? 0 : m_word + 1;
        end
    end

    integer idx, step, cyc0, lite_cycles, stream_cycles;
    initial begin
        $readmemh({`VEC_DIR, "front_counts.hex"}, front_counts);
        $readmemh({`VEC_DIR, "top_counts.hex"}, top_counts);
        if (front_counts[0] != S || front_counts[1] != TB || front_counts[2] != SETS ||
            front_counts[3] != WAYS || top_counts[0] != 1024) begin
            $display("FAIL: vectors were made for S=%0d TB=%0d SETS=%0d WAYS=%0d W=%0d", front_counts[0],
                     front_counts[1], front_counts[2], front_counts[3], top_counts[0]);
            $finish;
        end
        n_words = front_counts[5];
        n_upd = front_counts[6];
        n_recs = top_counts[1];
        if (n_words > MAX_WORDS || n_recs > MAX_RECS) begin
            $display("FAIL: %0d words and %0d records, raise MAX_WORDS or MAX_RECS", n_words, n_recs);
            $finish;
        end
        $readmemh({`VEC_DIR, "top_bases.hex"}, bases);
        $readmemh({`VEC_DIR, "front_map.hex"}, map_writes);
        $readmemh({`VEC_DIR, "front_words.hex"}, words, 0, n_words - 1);
        if (n_recs > 0)
            $readmemh({`VEC_DIR, "top_expected.hex"}, expected, 0, n_recs - 1);
        n_msgs = 0;
        for (idx = 0; idx < n_words; idx = idx + 1)
            n_msgs = n_msgs + words[idx][32];
        repeat (4) @(negedge clk);
        aresetn = 1; 

        // 1. AXI4 Lite
        setup(C_ENABLE);
        cyc0 = $time / 10;
        for (idx = 0; idx < n_words; idx = idx + 1) begin
            if (idx == 0 || words[idx - 1][32])
                drain_lite;
            axi_write(words[idx][32] ? A_MSG_LAST : A_MSG_DATA, words[idx][31:0]);
        end
        step = 0;
        while (checked < n_recs && step < 200) begin
            drain_lite;
            step = step + 1;
        end
        lite_cycles = $time / 10 - cyc0;
        repeat (200) @(posedge clk); // let updates with no record finish 
        drain_lite;
        check_counters("Lite");
        $display("AXI4 Lite: %0d messages, %0d records (%0d best, %0d window hb, %0d order hb, %0d evict), %0d cycles per message (testbench master)",
                 n_msgs, checked, n_type[1], n_type[2], n_type[3], n_type[4], lite_cycles / n_msgs);

        // 2. AXI4 Stream 
        setup(C_ENABLE | C_STREAM);
        cyc0 = $time / 10;
        s_idx = 0;
        m_word = 0;
        stream_on = 1;
        step = 0;
        while ((s_idx < n_words || checked < n_recs) && step < 100 * n_words) begin
            @(posedge clk);
            step = step + 1;
        end
        stream_cycles = $time / 10 - cyc0;
        repeat (200) @(posedge clk); // let updates with no record finish 
        stream_on = 0;
        check_counters("Stream");
        $display("AXI4 Stream: %0d messages, %0d records, %0d.%0d cycles per message (input 7/8, output ready 3/4)",
                n_msgs, checked, stream_cycles / n_msgs, (stream_cycles * 10 / n_msgs) % 10);

        if (errors == 0)
            $display("PASS");
        else
            $display("FAIL: %0d errors", errors);
        $finish;
    end

    initial begin
        #(64'd20000000000);
        $display("TIMEOUT"); 
        $display("FAIL");
        $finish;
    end
endmodule
