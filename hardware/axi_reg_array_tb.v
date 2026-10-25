`timescale 1 ns / 1 ps

module axi_reg_array_tb;

  reg clk = 0, aresetn = 0;
  always #5 clk = ~clk;

  reg  [3:0]  awaddr = 0, araddr = 0;
  reg  [31:0] wdata = 0;
  reg         awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  wire        awready, wready, bvalid, arready, rvalid;
  wire [1:0]  bresp, rresp;
  wire [31:0] rdata;

  axi_reg_array dut (
    .S_AXI_ACLK(clk), .S_AXI_ARESETN(aresetn),
    .S_AXI_AWADDR(awaddr), .S_AXI_AWPROT(3'b0), .S_AXI_AWVALID(awvalid), .S_AXI_AWREADY(awready),
    .S_AXI_WDATA(wdata), .S_AXI_WSTRB(4'hF), .S_AXI_WVALID(wvalid), .S_AXI_WREADY(wready),
    .S_AXI_BRESP(bresp), .S_AXI_BVALID(bvalid), .S_AXI_BREADY(bready),
    .S_AXI_ARADDR(araddr), .S_AXI_ARPROT(3'b0), .S_AXI_ARVALID(arvalid), .S_AXI_ARREADY(arready),
    .S_AXI_RDATA(rdata), .S_AXI_RRESP(rresp), .S_AXI_RVALID(rvalid), .S_AXI_RREADY(rready)
  );

  task axi_write(input [3:0] addr, input [31:0] data);
    begin
      @(negedge clk); awaddr = addr; wdata = data; awvalid = 1; wvalid = 1; bready = 1;
      @(negedge clk); while (!(awready && wready)) @(negedge clk);
      @(negedge clk); awvalid = 0; wvalid = 0;
      while (!bvalid) @(negedge clk);
      @(negedge clk); bready = 0;
    end
  endtask

  task axi_read(input [3:0] addr, output [31:0] data);
    begin
      @(negedge clk); araddr = addr; arvalid = 1; rready = 1;
      @(negedge clk); while (!arready) @(negedge clk);
      @(negedge clk); arvalid = 0;
      while (!rvalid) @(negedge clk);
      data = rdata;
      @(negedge clk); rready = 0;
    end
  endtask

  reg [7:0]  payload [0:47];
  reg [31:0] result;
  integer    i, errors = 0;

  task check(input integer len, input [31:0] expected);
    begin
      axi_write(4'h0, 0);
      for (i = 0; i < len; i = i + 1) axi_write(4'h4, payload[i]);
      axi_read(4'h8, result);
      if (result === expected) $display("PASS  %0d bytes: 0x%08h", len, result);
      else begin $display("FAIL  %0d bytes: got 0x%08h, expected 0x%08h", len, result, expected); errors = errors + 1; end
    end
  endtask

  initial begin
    {payload[0],  payload[1],  payload[2],  payload[3],  payload[4],  payload[5],  payload[6],  payload[7]}  = 64'h0102030405060708;
    {payload[8],  payload[9],  payload[10], payload[11], payload[12], payload[13], payload[14], payload[15]} = 64'h1020304050607080;
    {payload[16], payload[17], payload[18], payload[19], payload[20], payload[21], payload[22], payload[23]} = 64'h00090A0B0C0D0E0F;
    {payload[24], payload[25], payload[26], payload[27], payload[28], payload[29], payload[30], payload[31]} = 64'h0090A0B0C0D0E0F0;
    {payload[32], payload[33], payload[34], payload[35], payload[36], payload[37], payload[38], payload[39]} = 64'h1223344556677889;
    {payload[40], payload[41], payload[42], payload[43], payload[44], payload[45], payload[46], payload[47]} = 64'h28473786317F4D86;

    repeat (5) @(negedge clk);
    aresetn = 1;

    check(48, 32'h01BCF7BE);   // frame 0 ICV from MAC_test.c
    check(0,  32'hB1F7404B);   // empty CRC
    check(48, 32'h01BCF7BE);   // repeat: start must reset the CRC

    if (errors == 0) $display("ALL TESTS PASSED");
    else             $display("%0d TEST(S) FAILED", errors);
    $finish;
  end

endmodule