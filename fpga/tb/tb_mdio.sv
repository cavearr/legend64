// SPDX-License-Identifier: Apache-2.0
// Simulation of legend_mdio against two PHY models on one line (addresses 7 and 3; the line is the master's
// while it drives, else a PHY's, else pulled up): every register of each read and compared, registers written
// and read back, an address where no PHY is, and the PHYs' own checks of the frames (ones before the start,
// MDIO steady at MDC's rising edge), with no moment in which two drive the line.
`timescale 1ns / 1ps
module tb;
  logic clk = 0, rst = 1;
  always #5 clk = ~clk;
  logic        go = 0, write = 0, busy, ta_ok, mdc, m_o, m_oe;
  logic [4:0]  phy, reg_no;
  logic [15:0] wdata, rdata;
  wire         p7_o, p7_oe, p3_o, p3_oe;
  wire         line = m_oe ? m_o : p7_oe ? p7_o : p3_oe ? p3_o : 1'b1;
  legend_mdio #(.DIV(4)) dut (.clk, .rst, .go, .write, .phy, .reg_no, .wdata, .busy, .rdata, .ta_ok, .mdc,
                              .mdio_o(m_o), .mdio_oe(m_oe), .mdio_i(line));
  mdio_phy_model #(.ADDR(5'd7), .TOD(25.0)) p7 (.mdc, .mdio_i(line), .mdio_o(p7_o), .mdio_oe(p7_oe));
  mdio_phy_model #(.ADDR(5'd3), .ID(32'h0022_1622), .TOD(5.0)) p3 (.mdc, .mdio_i(line), .mdio_o(p3_o), .mdio_oe(p3_oe));
  int errors = 0, both = 0;
  always @(posedge clk) if ((m_oe && (p7_oe || p3_oe)) || (p7_oe && p3_oe)) both++;
  task automatic frame(input logic w, input logic [4:0] a, input logic [4:0] r, input logic [15:0] d);
    @(posedge clk); go <= 1; write <= w; phy <= a; reg_no <= r; wdata <= d;
    @(posedge clk); go <= 0;
    @(posedge clk); while (busy) @(posedge clk);
  endtask
  task automatic expect_rd(input logic [4:0] a, input logic [4:0] r, input logic [15:0] want, input logic want_ta);
    frame(0, a, r, 16'h0);
    if (rdata !== want || ta_ok !== want_ta) begin errors++; $display("@@ read phy %0d reg %0d: %04x ta %b, expected %04x ta %b", a, r, rdata, ta_ok, want, want_ta); end
  endtask
  initial begin
    repeat (5) @(posedge clk); rst <= 0;
    for (int r = 0; r < 32; r++) begin expect_rd(5'd7, 5'(r), p7.regs[r], 1'b1); expect_rd(5'd3, 5'(r), p3.regs[r], 1'b1); end
    expect_rd(5'd12, 5'd2, 16'hffff, 1'b0);                 // nobody there
    for (int r = 4; r < 32; r++) begin frame(1, 5'd7, 5'(r), 16'(16'ha5c3 ^ (r * 16'h1111))); frame(1, 5'd3, 5'(r), 16'(16'h3c5a + r)); end
    for (int r = 4; r < 32; r++) begin expect_rd(5'd7, 5'(r), 16'(16'ha5c3 ^ (r * 16'h1111)), 1'b1); expect_rd(5'd3, 5'(r), 16'(16'h3c5a + r), 1'b1); end
    frame(1, 5'd7, 5'd0, 16'h9140); expect_rd(5'd7, 5'd0, 16'h1140, 1'b1);      // reset clears itself
    frame(1, 5'd7, 5'd2, 16'h0000); expect_rd(5'd7, 5'd2, 16'h0141, 1'b1);      // the identifier is read-only
    expect_rd(5'd3, 5'd3, 16'h1622, 1'b1);
    $display("@@ mdio: %s (%0d wrong reads; PHY 7: %0d reads, %0d writes, %0d frames for others, %0d errors; PHY 3: %0d reads, %0d writes, %0d errors; two driving for %0d clocks)",
             (errors == 0 && p7.errors == 0 && p3.errors == 0 && both == 0 && p7.n_reads == 62 && p7.n_writes == 30 && p3.n_writes == 28) ? "PASS" : "FAIL",
             errors, p7.n_reads, p7.n_writes, p7.n_other, p7.errors, p3.n_reads, p3.n_writes, p3.errors, both);
    $finish;
  end
  initial begin #50_000_000; $display("@@ mdio: timeout"); $finish; end
endmodule
