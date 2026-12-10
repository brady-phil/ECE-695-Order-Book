`timescale 1ns / 1ps

module order_book_accel #( 
    parameter S = 2, // tracked stocks
    parameter W = 1024, // levels per stock and side
    parameter TB = 24, // bits for a price in ticks
    parameter QD = 16, // depth of each input FIFO and the record FIFO
    parameter SB = $clog2(S)
) (
    input wire clk,
    input wire aresetn,

    // AXI4 Lite slave
    input wire [6:0] s_axi_awaddr,
    input wire s_axi_awvalid,
    output wire s_axi_awready,
    input wire [31:0] s_axi_wdata,
    input wire [3:0] s_axi_wstrb,
    input wire s_axi_wvalid,
    output wire s_axi_wready,
    output wire [1:0] s_axi_bresp,
    output reg s_axi_bvalid,
    input wire s_axi_bready,
    input wire [6:0] s_axi_araddr,
    input wire s_axi_arvalid,
    output wire s_axi_arready,
    output reg [31:0] s_axi_rdata,
    output wire [1:0] s_axi_rresp,
    output reg s_axi_rvalid,
    input wire s_axi_rready,

    // AXI4 Stream in
    input wire [31:0] s_axis_tdata,
    input wire s_axis_tlast,
    input wire s_axis_tvalid,
    output wire s_axis_tready,

    // AXI4 Stream out
    output wire [31:0] m_axis_tdata,
    output wire m_axis_tlast,
    output wire m_axis_tvalid,
    input wire m_axis_tready,

    // to parser
    output wire msg_valid,
    input wire msg_ready,
    output wire [31:0] msg_data,
    output wire msg_last,
    output reg map_we,
    output reg [SB-1:0] map_index,
    output reg [15:0] map_locate,
    output reg map_en,
    output wire core_aresetn,

    // from order table (level updates)
    input wire tbl_upd_valid,
    output wire tbl_upd_ready,
    input wire [31:0] tbl_upd_seq,
    input wire [SB-1:0] tbl_upd_stock,
    input wire tbl_upd_side,
    input wire [TB-1:0] tbl_upd_tick,
    input wire [31:0] tbl_upd_delta,

    // from order table (order handbacks and evictions) 
    input wire hb_valid,
    output wire hb_ready,
    input wire [3:0] hb_type,
    input wire [3:0] hb_flags,
    input wire [31:0] hb_seq,
    input wire [SB-1:0] hb_stock,
    input wire hb_side,
    input wire [TB-1:0] hb_tick,
    input wire [31:0] hb_shares,
    input wire [63:0] hb_ref
);

    localparam [6:0] A_CTRL = 7'h00;
    localparam [6:0] A_STATUS = 7'h04;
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
    localparam [6:0] A_UPD_SEQ = 7'h40;
    localparam [6:0] A_UPD_KEY = 7'h44;
    localparam [6:0] A_UPD_DELTA = 7'h48;
    
    localparam [3:0] T_BEST = 4'd1;
    localparam [3:0] T_HANDBACK = 4'd2;
    localparam [3:0] T_EVICT = 4'd4; 


    // control register
    reg [31:0] ctrl;
    reg soft_rst;
    wire enable = ctrl[0];
    wire direct = ctrl[3];
    wire stream = ctrl[4];
    wire rst_n = aresetn && !soft_rst; // resets everything but CTRL
    assign core_aresetn = rst_n;


    // AXI4 Lite write channel (get the address and the data, then write)
    reg aw_have, w_have; 
    reg [6:0] aw_addr;
    reg [31:0] w_data;
    wire msg_full, upd_full;
    wire wr_push_msg = (aw_addr == A_MSG_DATA) || (aw_addr == A_MSG_LAST);
    wire wr_push_upd = (aw_addr == A_UPD_DELTA);
    wire wr_blocked = (wr_push_msg && msg_full) || (wr_push_upd && upd_full);
    wire wr_do = aw_have && w_have && !s_axi_bvalid && !wr_blocked;

    assign s_axi_awready = !aw_have && !s_axi_bvalid;
    assign s_axi_wready = !w_have && !s_axi_bvalid;
    assign s_axi_bresp = 2'b00; 


    // input FIFO for message words (AXI4 to parser)
    wire lite_msg_push = wr_do && wr_push_msg && !stream; 
    wire axis_msg_push = s_axis_tvalid && stream && !direct && !msg_full;
    wire msg_push = lite_msg_push || axis_msg_push; 
    wire [32:0] msg_in = stream ? {s_axis_tlast, s_axis_tdata} : {aw_addr == A_MSG_LAST, w_data};
    wire msg_out_valid;
    wire [32:0] msg_out; 

    order_book_fifo #(.WIDTH(33), .DEPTH(QD)) u_msg_fifo ( .clk(clk), .rst_n(rst_n), .push(msg_push), .din(msg_in),
                                                           .full(msg_full), .pop(msg_valid && msg_ready), 
                                                           .dout(msg_out), .valid(msg_out_valid), .count());

    assign msg_valid = msg_out_valid && enable; 
    assign {msg_last, msg_data} = msg_out;


    // input FIFO for direct level updates 
    wire win_upd_ready; 
    localparam UW = 32 + SB + 1 + TB + 32;
    reg [31:0] upd_seq_r, upd_key_r;
    reg [1:0] axis_word; // position in the 3 word stream packet of a direct level update (0 seq, 1 key, 2 delta) 
    wire lite_upd_push = wr_do && wr_push_upd && !stream;
    wire axis_upd_take = s_axis_tvalid && stream && direct && !(axis_word == 2'd2 && upd_full);
    wire axis_upd_push = axis_upd_take && axis_word == 2'd2;
    wire upd_push = lite_upd_push || axis_upd_push;
    wire [31:0] upd_delta_in = stream ? s_axis_tdata : w_data;
    wire [UW-1:0] upd_in = {upd_seq_r, upd_key_r[24 +: SB], upd_key_r[31], upd_key_r[TB-1:0], upd_delta_in};
    wire upd_out_valid;
    wire [UW-1:0] upd_out; 

    order_book_fifo #(.WIDTH(UW), .DEPTH(QD)) u_upd_fifo (.clk(clk), .rst_n(rst_n), .push(upd_push), .din(upd_in), .full(upd_full),
                                                          .pop(direct && enable && upd_out_valid && win_upd_ready), .dout(upd_out),
                                                          .valid(upd_out_valid), .count());

    assign s_axis_tready = stream && (direct ? !((axis_word == 2'd2) && upd_full) : !msg_full); 


    // window input (via direct updates or the order table)
    wire win_upd_valid = direct ? (enable && upd_out_valid) : tbl_upd_valid;
    wire [31:0] win_upd_seq, win_upd_delta;
    wire [SB-1:0] win_upd_stock;
    wire win_upd_side;
    wire [TB-1:0] win_upd_tick;
    assign {win_upd_seq, win_upd_stock, win_upd_side, win_upd_tick, win_upd_delta} = 
            direct ? upd_out : {tbl_upd_seq, tbl_upd_stock, tbl_upd_side, tbl_upd_tick, tbl_upd_delta};
    assign tbl_upd_ready = !direct && win_upd_ready; 


    // price level window
    reg cfg_base_we; 
    reg [SB-1:0] base_addr; 
    reg [TB-1:0] cfg_base_tick; 
    wire win_valid, win_side, err_negative, win_idle;
    wire win_ready;
    wire [3:0] win_type, win_flags;
    wire [TB-1:0] win_tick;
    wire [SB-1:0] win_stock;
    wire [31:0] win_data, win_seq; 

    price_window #(.S(S), .W(W), .TB(TB)) u_window (.clk(clk), .aresetn(rst_n), .upd_valid(win_upd_valid), .upd_ready(win_upd_ready),
                                                    .upd_seq(win_upd_seq), .upd_stock(win_upd_stock), .upd_side(win_upd_side),
                                                    .upd_tick(win_upd_tick), .upd_delta(win_upd_delta), .win_valid(win_valid),
                                                    .win_ready(win_ready), .win_type(win_type), .win_flags(win_flags),
                                                    .win_tick(win_tick), .win_stock(win_stock), .win_side(win_side), .win_data(win_data),
                                                    .win_seq(win_seq), .cfg_base_we(cfg_base_we), .cfg_base_stock(base_addr),
                                                    .cfg_base_tick(cfg_base_tick), .err_negative(err_negative), .idle(win_idle));


    // output merge
    wire rec_full;
    wire take_win = win_valid && !rec_full;
    wire take_hb = hb_valid && !rec_full && win_idle && !win_upd_valid;
    assign win_ready = take_win;
    assign hb_ready = take_hb; 

    wire [23:0] win_tick24 = win_tick;
    wire [23:0] hb_tick24 = hb_tick;
    wire [7:0] win_stock8 = win_stock;
    wire [7:0] hb_stock8 = hb_stock;
    wire hb_evict = (hb_type == T_EVICT); 
    wire [127:0] rec_win = {win_type, win_flags, win_tick24, win_stock8, 23'd0, win_side, win_data, win_seq};
    wire [127:0] rec_hb = {hb_type, hb_flags, hb_tick24, hb_stock8, hb_evict ? hb_ref[54:32] : 23'd0, hb_side,
                           hb_shares, hb_evict ? hb_ref[31:0] : hb_seq};
    wire rec_out_valid;
    wire [127:0] rec_out;
    wire [$clog2(QD):0] rec_count;
    reg [1:0] out_word; // the next word of the head record to send

    wire lite_pop_word, axis_pop_word;
    wire pop_word = lite_pop_word || axis_pop_word; 
    wire rec_pop = pop_word && out_word == 2'd3;

    order_book_fifo #(.WIDTH(128), .DEPTH(QD)) u_rec_fifo (
        .clk(clk), .rst_n(rst_n),
        .push(take_win || take_hb), .din(take_win ? rec_win : rec_hb), .full(rec_full),
        .pop(rec_pop), .dout(rec_out), .valid(rec_out_valid), .count(rec_count));

    wire [31:0] out_data = rec_out[127 - 32 * out_word -: 32]; 

    assign m_axis_tvalid = stream && rec_out_valid;
    assign m_axis_tdata = out_data;
    assign m_axis_tlast = (out_word == 2'd3); 
    assign axis_pop_word = m_axis_tvalid && m_axis_tready;


    // AXI4 lite read channel
    wire rd_do = s_axi_arvalid && s_axi_arready;
    assign s_axi_arready = !s_axi_rvalid;
    assign s_axi_rresp = 2'b00;
    assign lite_pop_word = rd_do && s_axi_araddr == A_OUT_DATA && !stream && rec_out_valid;


    // counters
    reg [31:0] cnt_msgs, cnt_updates, cnt_events, cnt_handback;
    wire [31:0] status = {28'd0, 1'b0, err_negative, rec_out_valid, msg_full || upd_full};


    always @(posedge clk) begin
        if (!aresetn) begin
            ctrl <= 32'd0;
            soft_rst <= 1'b0;
            aw_have <= 1'b0;
            w_have <= 1'b0;
            s_axi_bvalid <= 1'b0;
            s_axi_rvalid <= 1'b0;
        end else begin 
            soft_rst <= 1'b0;

            // write channel
            if (s_axi_awvalid && s_axi_awready) begin
                aw_have <= 1'b1;
                aw_addr <= s_axi_awaddr;
            end
            if (s_axi_wvalid && s_axi_wready) begin
                w_have <= 1'b1;
                w_data <= s_axi_wdata;
            end
            if (wr_do) begin
                aw_have <= 1'b0;
                w_have <= 1'b0; 
                s_axi_bvalid <= 1'b1;
                if (aw_addr == A_CTRL) begin
                    ctrl <= {w_data[31:3], 2'b00, w_data[0]}; // bit 1 self clears, bit 2 is reserved
                    soft_rst <= w_data[1];
                end
            end
            if (s_axi_bvalid && s_axi_bready)
                s_axi_bvalid <= 1'b0;

            // read channel
            if (rd_do) begin
                s_axi_rvalid <= 1'b1; 
                case (s_axi_araddr)
                    A_CTRL: s_axi_rdata <= ctrl;
                    A_STATUS: s_axi_rdata <= status;
                    A_OUT_STATUS: s_axi_rdata <= rec_count;
                    A_OUT_DATA: s_axi_rdata <= (rec_out_valid && !stream) ? out_data : 32'd0;
                    A_CNT_MSGS: s_axi_rdata <= cnt_msgs;
                    A_CNT_UPDATES: s_axi_rdata <= cnt_updates;
                    A_CNT_EVENTS: s_axi_rdata <= cnt_events;
                    A_CNT_HANDBACK: s_axi_rdata <= cnt_handback;
                    default: s_axi_rdata <= 32'd0;
                endcase 
            end
            if (s_axi_rvalid && s_axi_rready)
                s_axi_rvalid <= 1'b0;
        end
    end


    always @(posedge clk) begin
        if (!rst_n) begin
            cfg_base_we <= 1'b0;
            base_addr <= 0;
            cfg_base_tick <= 0;
            map_we <= 1'b0;
            map_index <= 0;
            map_locate <= 16'd0;
            map_en <= 1'b0;
            upd_seq_r <= 32'd0;
            upd_key_r <= 32'd0;
            axis_word <= 2'd0;
            out_word <= 2'd0;
            cnt_msgs <= 32'd0;
            cnt_updates <= 32'd0;
            cnt_events <= 32'd0;
            cnt_handback <= 32'd0;
        end else begin
            cfg_base_we <= 1'b0; 
            map_we <= 1'b0;
            if (wr_do) begin
                case (aw_addr)
                    A_BASE_ADDR: base_addr <= w_data[SB-1:0];
                    A_BASE_TICK: begin
                        cfg_base_we <= 1'b1;
                        cfg_base_tick <= w_data[TB-1:0];
                    end
                    A_MAP_ADDR: begin
                        map_index <= w_data[16 +: SB];
                        map_locate <= w_data[15:0];
                    end
                    A_MAP_CTRL: begin
                        map_we <= 1'b1;
                        map_en <= w_data[0];
                    end
                    A_UPD_SEQ: upd_seq_r <= w_data;
                    A_UPD_KEY: upd_key_r <= w_data;
                    default: ;
                endcase
            end

            // stream packets of direct updates (seq, key, delta) 
            if (axis_upd_take) begin
                if (axis_word == 2'd0) 
                    upd_seq_r <= s_axis_tdata;
                if (axis_word == 2'd1) 
                    upd_key_r <= s_axis_tdata;
                axis_word <= (axis_word == 2'd2) ? 2'd0 : axis_word + 2'd1;
            end

            if (pop_word)
                out_word <= out_word + 2'd1; 
            if (msg_valid && msg_ready && msg_last) 
                cnt_msgs <= cnt_msgs + 1;
            if (win_upd_valid && win_upd_ready) 
                cnt_updates <= cnt_updates + 1;
            if (take_win && win_type == T_BEST)
                cnt_events <= cnt_events + 1;
            if (take_hb || (take_win && win_type == T_HANDBACK))
                cnt_handback <= cnt_handback + 1; 
        end
    end

endmodule


// FIFO
module order_book_fifo #(
    parameter WIDTH = 32, 
    parameter DEPTH = 16,
    parameter AB = $clog2(DEPTH)
) (
    input wire clk,
    input wire rst_n,
    input wire push,
    input wire [WIDTH-1:0] din,
    output wire full,
    input wire pop,
    output wire [WIDTH-1:0] dout,
    output wire valid,
    output reg [AB:0] count
);
    reg [WIDTH-1:0] mem [0:DEPTH-1];
    reg [AB-1:0] rd, wr;
    wire do_push = push && !full;
    wire do_pop = pop && valid; 

    assign full = (count == DEPTH);
    assign valid = (count != 0);
    assign dout = mem[rd];

    always @(posedge clk) begin 
        if (!rst_n) begin
            rd <= 0;
            wr <= 0;
            count <= 0;
        end else begin
            if (do_push) begin
                mem[wr] <= din; 
                wr <= wr + 1'b1;
            end
            if (do_pop)
                rd <= rd + 1'b1;
            count <= count + do_push - do_pop;
        end
    end 
endmodule
