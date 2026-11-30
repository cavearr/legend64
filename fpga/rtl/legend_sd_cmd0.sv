// SPDX-License-Identifier: Apache-2.0
// legend_sd_cmd0: the SD card's data lines held high through the first command after the host's initialisation
// (CMD0), for a slot behind an auto-direction level shifter (the VC707's). A card that sees DAT3 low at CMD0
// goes to SPI mode and answers nothing on the command line afterwards; the host releases the data lines after
// its initialisation clocks, and behind the shifter nothing then says they stay high. (The SD controller of
// vivado-risc-v, which works in this slot, drives them through CMD0 too.) hold: the top level drives all four
// data lines high. It is set by the initialisation (the only time the host drives the command line high and
// all the data lines high together) and ends with the first command after it; no card drives a data line
// before it has answered a command.
module legend_sd_cmd0 (
    input  wire       clk,
    input  wire       rst,
    input  wire       cmd_o,
    input  wire       cmd_oe,
    input  wire [3:0] dat_o,
    input  wire       dat_oe,
    output reg        hold
);
  reg  sent;
  wire init = cmd_oe && cmd_o && dat_oe && dat_o == 4'hf;
  always @(posedge clk) begin
    if (rst) begin hold <= 1'b0; sent <= 1'b0; end
    else if (init) begin hold <= 1'b1; sent <= 1'b0; end
    else if (hold) begin
      if (cmd_oe) sent <= 1'b1;
      else if (sent) hold <= 1'b0;
    end
  end
endmodule
