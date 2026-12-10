`timescale 1ns / 1ps

// Order-book accelerator 
module order_book_top #(
    parameter S = 2, // tracked stocks
    parameter W = 1024, // window levels per stock and side
    parameter TB = 24, // bits for a price in ticks
    parameter QD = 16, // depth of the wrapper's FIFOs
    parameter SETS = 1024, // order table sets (power of two only)
    parameter WAYS = 8, // orders per set
    parameter SB = $clog2(S)
) (
    input wire clk,
    input wire aresetn,

    // AXI4 lite slave registers
    input wire [6:0] s_axi_awaddr,
    input wire s_axi_awvalid,
    output wire s_axi_awready,
    input wire [31:0] s_axi_wdata,
    input wire [3:0] s_axi_wstrb,
    input wire s_axi_wvalid,
    output wire s_axi_wready,
    output wire [1:0] s_axi_bresp,
    output wire s_axi_bvalid,
    input wire s_axi_bready,
    input wire [6:0] s_axi_araddr,
    input wire s_axi_arvalid,
    output wire s_axi_arready,
    output wire [31:0] s_axi_rdata,
    output wire [1:0] s_axi_rresp,
    output wire s_axi_rvalid,
    input wire s_axi_rready,

    // AXI4 Stream in (MicroBlaze M0_AXIS)
    input wire [31:0] s_axis_tdata,
    input wire s_axis_tlast,
    input wire s_axis_tvalid,
    output wire s_axis_tready,

    // AXI4 Stream out (MicroBlaze S0_AXIS)
    output wire [31:0] m_axis_tdata,
    output wire m_axis_tlast,
    output wire m_axis_tvalid,
    input wire m_axis_tready
);

    // wrapper to parser
    wire msg_valid, msg_ready, msg_last;
    wire [31:0] msg_data;
    wire map_we, map_en;
    wire [SB-1:0] map_index;
    wire [15:0] map_locate;
    wire core_aresetn; // soft reset from CTRL bit 1

    // order table to window
    wire upd_valid, upd_ready, upd_side;
    wire [31:0] upd_seq, upd_delta;
    wire [SB-1:0] upd_stock;
    wire [TB-1:0] upd_tick;

    // order table to output merge
    wire hb_valid, hb_ready, hb_side;
    wire [3:0] hb_type, hb_flags;
    wire [31:0] hb_seq, hb_shares;
    wire [SB-1:0] hb_stock;
    wire [TB-1:0] hb_tick;
    wire [63:0] hb_ref;

    order_book_accel #(.S(S), .W(W), .TB(TB), .QD(QD)) u_accel ( .clk(clk), .aresetn(aresetn), .s_axi_awaddr(s_axi_awaddr),
                                                                 .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
                                                                 .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb),
                                                                 .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
                                                                 .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid),
                                                                 .s_axi_bready(s_axi_bready), .s_axi_araddr(s_axi_araddr),
                                                                 .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
                                                                 .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp),
                                                                 .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
                                                                 .s_axis_tdata(s_axis_tdata), .s_axis_tlast(s_axis_tlast),
                                                                 .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
                                                                 .m_axis_tdata(m_axis_tdata), .m_axis_tlast(m_axis_tlast),
                                                                 .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(m_axis_tready),
                                                                 .msg_valid(msg_valid), .msg_ready(msg_ready), .msg_data(msg_data),
                                                                 .msg_last(msg_last), .map_we(map_we), .map_index(map_index),
                                                                 .map_locate(map_locate), .map_en(map_en), .core_aresetn(core_aresetn),
                                                                 .tbl_upd_valid(upd_valid), .tbl_upd_ready(upd_ready),
                                                                 .tbl_upd_seq(upd_seq), .tbl_upd_stock(upd_stock),
                                                                 .tbl_upd_side(upd_side), .tbl_upd_tick(upd_tick),
                                                                 .tbl_upd_delta(upd_delta), .hb_valid(hb_valid), .hb_ready(hb_ready),
                                                                 .hb_type(hb_type), .hb_flags(hb_flags), .hb_seq(hb_seq),
                                                                 .hb_stock(hb_stock), .hb_side(hb_side), .hb_tick(hb_tick),
                                                                 .hb_shares(hb_shares), .hb_ref(hb_ref));

    order_front #(.S(S), .SB(SB), .TB(TB), .SETS(SETS), .WAYS(WAYS)) u_front (.clk(clk), .aresetn(core_aresetn), .msg_valid(msg_valid),
                                                                              .msg_ready(msg_ready), .msg_data(msg_data),
                                                                              .msg_last(msg_last), .map_write(map_we),
                                                                              .map_index(map_index), .map_locate(map_locate),
                                                                              .map_enable(map_en), .upd_valid(upd_valid),
                                                                              .upd_ready(upd_ready), .upd_seq(upd_seq),
                                                                              .upd_stock(upd_stock), .upd_side(upd_side),
                                                                              .upd_tick(upd_tick), .upd_delta(upd_delta),
                                                                              .hb_valid(hb_valid), .hb_ready(hb_ready),
                                                                              .hb_type(hb_type), .hb_flags(hb_flags),
                                                                              .hb_seq(hb_seq), .hb_stock(hb_stock),
                                                                              .hb_side(hb_side), .hb_tick(hb_tick),
                                                                              .hb_shares(hb_shares), .hb_ref(hb_ref),
                                                                              .msg_count(), .err_overfill());

endmodule
