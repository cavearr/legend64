// SPDX-License-Identifier: Apache-2.0
// Simulation of the VC707's SD card slot: legend64_soc and legend_sd joined as legend64_vc707.sv joins them
// (the register port at 0x4000_f000 beside the memory controller's, PLIC source 4, the DMA on the SoC's
// device port), a behavioural line memory in place of the DDR3 controller, the card model of the Sonata's
// testbench (sd_model.sv) on the card's lines, each line the host's while it drives, else the card's, else
// pulled up. The monitor is build/fpga/boot_sdsim.hex (make -C fpga/sw $PWD/build/fpga/boot_sdsim.hex).
//
// After the prompt 'c' is typed (registers, interrupt, initialisation, the SCR on one data line, block 0 on
// four, by DMA: its checksum is compared with the card's), then 'C' (blocks 100 and 200..203 written from
// memory and read back, compared here with what the card now holds); there must be no CRC error or unknown
// command at the card.   +nosd: the slot is empty, and 'c' must say so and send the card nothing.
//   +sdimg=<file> the card's contents (else block b is filled with sd_fill(b, i), block 0 ending 55 aa);
//   +sdout=<file> writes them out at the end; +sdlog: the card model's log.
`timescale 1ns / 1ps
module tb #(
    parameter bit DUAL_ISSUE = 1'b0,  // -GDUAL_ISSUE=1: the dual-issue core
    parameter bit LATE_ALU   = 1'b1,
    parameter bit LINKED_MEM = 1'b1,
    parameter int unsigned SD_BLOCKS = 32768,
    parameter bit          SD_CMD23  = 1'b1     // the card says it has CMD23 (0: multiple-block transfers end with CMD12)
);
  localparam real BIT = 1e9 / 3_000_000;
  logic clk = 0, mac_clk = 0, rst = 1;
  always #10 clk = ~clk;        // 50 MHz
  always #4 mac_clk = ~mac_clk; // 125 MHz
  logic         mem_req, mem_we, mem_ack = 0;
  logic [23:0]  mem_addr;
  logic [511:0] mem_wdata, mem_rdata;
  logic [7:0]   led;
  logic         uart_tx, uart_rx = 1;
  longint cycles = 0, max_cycles = 400_000_000, reads = 0, writes = 0;

  // ---------------------------------------------------------------- the system, as in legend64_vc707.sv
  wire         soc_dcsr_req, dcsr_we;
  wire [13:0]  dcsr_addr;
  wire [31:0]  dcsr_wdata;
  wire [7:0]   dcsr_be;
  wire [63:0]  dcsr_wdata64, sd_q, sd_x_wdata, sd_x_rdata;
  wire         sd_ack, sd_irq, sd_x_req, sd_x_we, sd_x_gnt, sd_x_rvalid;
  wire [29:0]  sd_x_addr;
  wire [7:0]   sd_x_be;
  wire         sd_sel   = dcsr_addr[13:10] == 4'b1111;
  wire         dcsr_req = soc_dcsr_req && !sd_sel;
  wire         dcsr_ack = dcsr_req;              // (no memory controller registers here)
  wire         s_clk, s_cmd_o, s_cmd_oe, s_dat_oe, c_cmd_o, c_cmd_oe;
  wire [3:0]   s_dat_o, c_dat_o, c_dat_oe, s_dat;
  wire         s_cmd = s_cmd_oe ? s_cmd_o : c_cmd_oe ? c_cmd_o : 1'b1;
  wire         s_hold;       // the data lines held high through CMD0, as the top level does
  for (genvar gi = 0; gi < 4; gi++) begin : g_sdat
    assign s_dat[gi] = s_dat_oe ? s_dat_o[gi] : s_hold ? 1'b1 : c_dat_oe[gi] ? c_dat_o[gi] : 1'b1;
  end
  legend_sd_cmd0 u_cmd0 (.clk, .rst, .cmd_o(s_cmd_o), .cmd_oe(s_cmd_oe), .dat_o(s_dat_o), .dat_oe(s_dat_oe), .hold(s_hold));
  int          hold_both = 0, holds = 0;   // clocks in which the hold and the card both drove a data line; times held
  always @(posedge clk) begin if (s_hold && c_dat_oe != 0) hold_both++; if (s_hold && !$past(s_hold)) holds++; end
  bit          s_cd_n = 0;

  legend_sd u_sd (
      .clk, .rst,
      .req(soc_dcsr_req && sd_sel), .we(dcsr_we), .addr(dcsr_addr[9:1]), .be(dcsr_be), .wdata(dcsr_wdata64),
      .ack(sd_ack), .rdata(sd_q), .irq(sd_irq),
      .x_req(sd_x_req), .x_we(sd_x_we), .x_addr(sd_x_addr), .x_wdata(sd_x_wdata), .x_be(sd_x_be),
      .x_gnt(sd_x_gnt), .x_rvalid(sd_x_rvalid), .x_rdata(sd_x_rdata),
      .sd_clk(s_clk), .sd_cmd_o(s_cmd_o), .sd_cmd_oe(s_cmd_oe), .sd_cmd_i(s_cmd),
      .sd_dat_o(s_dat_o), .sd_dat_oe(s_dat_oe), .sd_dat_i(s_dat), .sd_cd_n(s_cd_n));

  legend64_soc #(.CLK_HZ(50_000_000), .BAUD(3_000_000), .BUILD_ID(32'h51a0_0005),
                .DUAL_ISSUE(DUAL_ISSUE), .LATE_ALU(LATE_ALU), .LINKED_MEM(LINKED_MEM), .BOOT_HEX("build/fpga/boot_sdsim.hex")) dut (
      .clk, .rst, .ddr_ready(1'b1), .ddr_soft(1'b0), .clk_meas_hz(32'd0),
      .dcsr_req(soc_dcsr_req), .dcsr_we, .dcsr_addr, .dcsr_wdata,
      .dcsr_ack(dcsr_ack || sd_ack), .dcsr_rdata(sd_sel ? sd_q[31:0] : 32'h0),
      .dcsr_be, .dcsr_wdata64, .dcsr_wide(sd_sel), .dcsr_rdata_hi(sd_q[63:32]),
      .ext_irq(1'b0), .ext_irq2(sd_irq),
      .x_req(sd_x_req), .x_we(sd_x_we), .x_addr(sd_x_addr), .x_wdata(sd_x_wdata), .x_be(sd_x_be),
      .x_gnt(sd_x_gnt), .x_rvalid(sd_x_rvalid), .x_rdata(sd_x_rdata),
      .mem_req, .mem_we, .mem_addr, .mem_wdata, .mem_ack, .mem_rdata,
      .uart_tx, .uart_rx, .led, .dip(8'h00), .btn(5'h0),
      .mac_clk, .mac_rst(rst), .mac_tx_clk(mac_clk), .mac_tx_rst(rst), .tx_pcs_frames(16'h0),
      .rx_tdata(8'h00), .rx_tvalid(1'b0), .rx_tlast(1'b0), .rx_tuser(1'b0),
      .tx_tdata(), .tx_tvalid(), .tx_tlast(), .tx_tready(1'b1), .pcs_status(16'h0c03),
      .fl_addr(), .fl_dq_i(16'hffff), .fl_dq_o(), .fl_dq_t(), .fl_ce_n(), .fl_oe_n(), .fl_we_n(), .fl_adv_n(), .reconfig()
  );

  // ---------------------------------------------------------------- memory
  logic [511:0] lines[int];
  int delay = 0;
  logic mem_req_seen = 0;
  always @(posedge clk) begin
    cycles <= cycles + 1;
    if (mem_req != mem_req_seen) begin   // two-phase: a change of mem_req is a request
      delay <= delay + 1;
      if (delay == 6) begin
        if (mem_we) begin lines[int'(mem_addr)] = mem_wdata; writes <= writes + 1; end
        else begin mem_rdata <= lines.exists(int'(mem_addr)) ? lines[int'(mem_addr)] : {16{32'hdeadbeef}}; reads <= reads + 1; end
        mem_ack <= !mem_ack; mem_req_seen <= mem_req;   // ...and a change of mem_ack the answer
      end
    end else begin
      delay <= 0;
    end
    if (cycles > max_cycles) begin $display("\n@@ timeout"); $finish; end
  end

  // ---------------------------------------------------------------- the SD card
  bit        sd_nocard = 0, sd_rep_ok = 0, sd_wr_ok = 0, sd_sum_seen = 0;
  int        e_mem = 0, sd_both = 0;              // clocks in which host and card both drove a line
  always @(posedge s_clk) if ((s_cmd_oe && c_cmd_oe) || (s_dat_oe && c_dat_oe != 0)) sd_both++;
  sd_model #(.BLOCKS(SD_BLOCKS), .CMD23(SD_CMD23)) sd (.clk(s_clk), .cmd_i(s_cmd), .cmd_o(c_cmd_o), .cmd_oe(c_cmd_oe),
                                                      .dat_i(s_dat), .dat_o(c_dat_o), .dat_oe(c_dat_oe));
  function automatic logic [7:0] sd_fill(input int b, input int i); return 8'((i * 5 + b * 29 + 1) ^ (i >> 2)); endfunction
  function automatic logic [7:0] sd_pat(input int b, input int i); return 8'((i * 7 + b * 13 + 5) ^ (i >> 3)); endfunction
  string sdfile;
  initial begin
    s_cd_n = $test$plusargs("nosd");
    #1;
    if ($value$plusargs("sdimg=%s", sdfile)) $display("@@ sd: %0d bytes of %s", sd.load(sdfile), sdfile);
    else begin
      for (int b = 0; b < 1024; b++) for (int i = 0; i < 512; i++) sd.mem[b * 512 + i] = sd_fill(b, i);
      sd.mem[510] = 8'h55; sd.mem[511] = 8'haa;
    end
  end
  function automatic logic [31:0] sd_sum0();
    logic [31:0] x = 0;
    for (int i = 0; i < 512; i++) x = x * 31 + 32'(sd.mem[i]);
    return x;
  endfunction

  // ---------------------------------------------------------------- console
  int    prompts = 0;
  string line = "";
  always @(posedge clk) if (dut.u_uart.wr_thr) $write("%c", dut.u_uart.wdata);
  always @(posedge clk) if (dut.u_uart.wr_thr && dut.u_uart.wdata != 8'h0d) begin
    automatic logic [7:0] ch = dut.u_uart.wdata;
    if (ch == 8'h0a) line = ""; else line = {line, string'(ch)};
    if (line == "  SD host registers: OK, interrupt OK, a card is in the slot") sd_rep_ok = 1;
    if (line == $sformatf("  SD block 0: checksum %08x, signature 55aa", sd_sum0())) sd_sum_seen = 1;
    if (line == "  SD write test: OK") sd_wr_ok = 1;
    if (line == "  SD host registers: OK, interrupt OK, no card in the slot") sd_nocard = 1;
    if (line == "> ") prompts++;
  end
  task automatic send(input logic [7:0] c);
    uart_rx = 0; #(BIT);
    for (int i = 0; i < 8; i++) begin uart_rx = c[i]; #(BIT); end
    uart_rx = 1; #(BIT);
  endtask

  initial begin
    void'($value$plusargs("max_cycles=%d", max_cycles));
    repeat (20) @(posedge clk);
    rst <= 0;
    wait (prompts == 1);
    #(20 * BIT) send("c");
    wait (prompts == 2);
    if (s_cd_n) begin        // (+nosd: the monitor is to say so and leave the lines alone)
      $display("\n@@ sdtest (no card): %s (%0d commands reached the slot)", (sd_nocard && sd.n_cmd == 0 && !sd.rx_on) ? "PASS" : "FAIL", sd.n_cmd);
      $finish;
    end else begin
    $display("\n@@ sd: after 'c': %0d commands, %0d blocks read (%0d data blocks on four lines, %0d on one), %0d written",
             sd.n_cmd, sd.n_rd_blocks, sd.n_wide_rd, sd.n_narrow_rd, sd.n_wr_blocks);
    sd_rep_ok = sd_rep_ok && sd_sum_seen && sd.n_wr_blocks == 0 && sd.n_wr_cmds == 0 && sd.n_narrow_rd == 1 && sd.n_wide_rd == 1;
    sd_sum_seen = 0;
    #(20 * BIT) send("C");
    wait (prompts == 3);
    for (int i = 0; i < 512; i++) if (sd.mem[100 * 512 + i] !== sd_pat(100, i)) e_mem++;
    for (int b = 200; b < 204; b++) for (int i = 0; i < 512; i++) if (sd.mem[b * 512 + i] !== sd_pat(b, i)) e_mem++;
    for (int b = 99; b < 205; b += (b == 99 ? 2 : b == 101 ? 98 : b == 199 ? 5 : 1))     // the neighbours: 99, 101, 199, 204
      for (int i = 0; i < 512; i++) if (sd.mem[b * 512 + i] !== sd_fill(b, i)) e_mem++;
    $display("\n@@ sdtest: %s (report %s, write test %s, %0d bytes of the card differ from what was written; card: %0d commands, %0d with a bad CRC, %0d unknown, %0d out of range, %0d data blocks with a bad CRC, %0d blocks read, %0d written, %0d CMD12; lines driven by both for %0d clocks; cache coherence checked by the monitor)",
             (sd_rep_ok && sd_wr_ok && sd_sum_seen && e_mem == 0 && sd.n_cmd_crc == 0 && sd.n_unknown == 0 && sd.n_range == 0 && sd.n_dat_crc == 0
              && sd.n_wr_blocks == 5 && sd_both == 0) ? "PASS" : "FAIL",
             sd_rep_ok ? "OK" : "FAILED", sd_wr_ok ? "OK" : "FAILED", e_mem, sd.n_cmd, sd.n_cmd_crc, sd.n_unknown, sd.n_range, sd.n_dat_crc,
             sd.n_rd_blocks, sd.n_wr_blocks, sd.n_stop, sd_both);
    if ($value$plusargs("sdout=%s", sdfile)) sd.save(sdfile);
    $display("@@ data lines held through CMD0 %0d times, with the card driving for %0d clocks%s", holds, hold_both, (holds == 0 || hold_both != 0) ? ": FAIL" : "");
    $display("@@ done: cycles=%0d line reads=%0d line writes=%0d", cycles, reads, writes);
    $finish;
    end
  end
endmodule
