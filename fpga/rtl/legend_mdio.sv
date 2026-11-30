// SPDX-License-Identifier: Apache-2.0
// legend_mdio: the management interface of an Ethernet PHY (IEEE 802.3 clause 22: MDC and MDIO), one frame
// at a time: 32 ones, start 01, 10 for a read or 01 for a write, five bits of PHY address, five of register,
// the turnaround, sixteen bits of data, the highest bit first.
//   go (one cycle, when not busy) starts a frame of what the other inputs then are; busy until it is over;
//   a read's data is in rdata afterwards, and ta_ok says the PHY pulled the line low in the turnaround
//   (no PHY at the address: the line stays high and the data reads ffff).
// MDC is clk / (2 * DIV) and runs only during a frame. MDIO is changed on MDC's falling edge, a PHY takes
// it on the rising edge; a read's bits are taken just before the rising edge after the one that made the
// PHY send them. The pad's buffer is in the top level (mdio_o / mdio_oe / mdio_i): an explicit IOBUF there.
module legend_mdio #(
    parameter int DIV = 32          // half an MDC period in clocks: MDC is 2.5 MHz at most
) (
    input  logic        clk,
    input  logic        rst,
    input  logic        go,
    input  logic        write,
    input  logic [4:0]  phy,
    input  logic [4:0]  reg_no,
    input  logic [15:0] wdata,
    output logic        busy,
    output logic [15:0] rdata,
    output logic        ta_ok,
    output logic        mdc,
    output logic        mdio_o,
    output logic        mdio_oe,
    input  logic        mdio_i
);
  localparam int DW = $clog2(DIV);
  logic [DW-1:0] div;
  logic [6:0]    n;                  // the bit of the frame on the line, 0..63, then one more clock
  logic [31:0]   sh;                 // start, operation, addresses, turnaround, data
  logic          wr;
  (* ASYNC_REG = "TRUE" *) logic [1:0] in_s;
  always_ff @(posedge clk) begin
    in_s <= {in_s[0], mdio_i};
    if (rst) begin
      busy <= 1'b0; mdc <= 1'b0; mdio_o <= 1'b1; mdio_oe <= 1'b0; div <= '0; n <= '0; ta_ok <= 1'b0; rdata <= '0;
    end else if (!busy) begin
      mdc <= 1'b0; mdio_oe <= 1'b0; div <= '0; n <= '0;
      if (go) begin
        busy <= 1'b1; wr <= write; mdio_o <= 1'b1; mdio_oe <= 1'b1;        // the first of 32 ones
        sh <= {2'b01, write ? 2'b01 : 2'b10, phy, reg_no, 2'b10, write ? wdata : 16'hffff};
      end
    end else if (div != DW'(DIV - 1)) begin
      div <= div + 1'b1;
    end else begin
      div <= '0;
      mdc <= !mdc;
      if (!mdc) begin                 // rising: the PHY takes the bit; a read's bit is taken here
        if (!wr && n == 7'd47) ta_ok <= !in_s[1];                          // the turnaround's second bit
        if (!wr && n >= 7'd48 && n <= 7'd63) rdata <= {rdata[14:0], in_s[1]};
      end else begin                  // falling: the next bit
        n <= n + 1'b1;
        if (n == 7'd63) begin busy <= 1'b0; mdio_oe <= 1'b0; end
        else if (n < 7'd31) begin mdio_o <= 1'b1; end
        else begin
          mdio_o <= sh[31]; sh <= {sh[30:0], 1'b1};
          // a read: the line is the PHY's from the turnaround on
          if (!wr && n >= 7'd45) mdio_oe <= 1'b0;
        end
      end
    end
  end
endmodule
