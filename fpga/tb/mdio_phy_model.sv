// SPDX-License-Identifier: Apache-2.0
// mdio_phy_model: the management side of an Ethernet PHY (clause 22) for simulation: 32 registers at one
// address, read and written by frames on MDC/MDIO. It checks what a master must keep to -- at least 32 ones
// before a start, MDIO steady round MDC's rising edge -- and counts what it does not like (errors).
// Registers 2 and 3 are the identifier (ID); register 1 is read-only; a write to register 0 with bit 15 set
// (reset) clears itself. The line is split (the testbench resolves it): mdio_oe says the PHY drives.
`timescale 1ns / 1ps
module mdio_phy_model #(
    parameter logic [4:0]  ADDR = 5'd7,
    parameter logic [31:0] ID   = 32'h0141_0cc2,      // Marvell 88E1111
    parameter real         TOD  = 100.0               // output delay from MDC rising, ns (300 at most)
) (
    input  wire  mdc,
    input  wire  mdio_i,
    output logic mdio_o,
    output logic mdio_oe
);
  logic [15:0] regs [32];
  int n_reads = 0, n_writes = 0, n_other = 0, errors = 0;
  int ones = 0, bitn = -1;
  logic [13:0] hdr;
  logic [15:0] sh;
  logic        mine, rd;
  initial begin
    mdio_o = 1; mdio_oe = 0;
    for (int i = 0; i < 32; i++) regs[i] = 16'h0;
    regs[0] = 16'h1140; regs[1] = 16'h796d; regs[2] = ID[31:16]; regs[3] = ID[15:0]; regs[17] = 16'hac08;
  end
  realtime t_change = 0;
  always @(mdio_i) t_change = $realtime;
  always @(posedge mdc) begin
    if ($realtime - t_change < 10.0 && bitn >= 0 && !(rd && bitn >= 14)) begin errors++; $display("@@ mdio_phy_model: MDIO changed %0t before MDC rose", $realtime - t_change); end
    if (bitn < 0) begin                       // idle: count ones, look for the start
      if (mdio_i) ones++;
      else begin
        if (ones < 32) begin errors++; $display("@@ mdio_phy_model: a start after %0d ones", ones); end
        ones = 0; bitn = 1; hdr = '0;
      end
    end else if (bitn < 14) begin             // start (2), operation (2), PHY (5), register (5)
      hdr = {hdr[12:0], mdio_i}; bitn++;
      if (bitn == 14) begin
        mine = hdr[9:5] == ADDR; rd = hdr[11:10] == 2'b10;
        if (hdr[12] != 1'b1 || (hdr[11:10] != 2'b10 && hdr[11:10] != 2'b01)) begin errors++; $display("@@ mdio_phy_model: bad start or operation %b", hdr); end
        if (!mine) n_other++;
        if (mine && rd) begin sh = regs[hdr[4:0]]; mdio_oe <= #(TOD) 1'b0; end
      end
    end else if (bitn < 16) begin             // turnaround
      if (mine && rd && bitn == 14) begin mdio_o <= #(TOD) 1'b0; mdio_oe <= #(TOD) 1'b1; end
      if (mine && rd && bitn == 15) begin mdio_o <= #(TOD) sh[15]; sh = {sh[14:0], 1'b1}; end
      if (!rd && bitn == 14 && mdio_i != 1'b1) errors++;
      if (!rd && bitn == 15 && mdio_i != 1'b0) errors++;
      bitn++;
    end else begin                            // data
      if (rd) begin
        if (mine) begin
          if (bitn < 31) begin mdio_o <= #(TOD) sh[15]; sh = {sh[14:0], 1'b1}; end
          else mdio_oe <= #(TOD) 1'b0;
        end
      end else sh = {sh[14:0], mdio_i};
      bitn++;
      if (bitn == 32) begin
        if (mine && rd) n_reads++;
        if (mine && !rd) begin
          n_writes++;
          if (hdr[4:0] == 5'd0) regs[0] = sh & 16'h7fff;
          else if (hdr[4:0] != 5'd1 && hdr[4:0] != 5'd2 && hdr[4:0] != 5'd3) regs[hdr[4:0]] = sh;
        end
        bitn = -1; ones = 0;
      end
    end
  end
endmodule
