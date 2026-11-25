// SPDX-License-Identifier: Apache-2.0
// Simulation of legend64_soc with a behavioural line memory in place of the DDR3 controller and
// a scripted Ethernet peer in place of the MAC. Prints what the monitor writes to the UART.
//
// After the monitor's prompt appears the peer sends an ARP request, then a UDP loader "write"
// packet, and checks the two frames the monitor transmits in reply. This exercises the whole
// packet path: MAC stream -> FIFO -> DMA through the cache's device port -> software -> back.
`timescale 1ns / 1ps
module tb #(
    parameter bit DUAL_ISSUE = 1'b0,  // -GDUAL_ISSUE=1: the dual-issue core
    parameter bit LATE_ALU   = 1'b1,
    parameter bit LINKED_MEM = 1'b1
);
  logic clk = 0, mac_clk = 0, rst = 1;
  always #10 clk = ~clk;        // 50 MHz
  always #4 mac_clk = ~mac_clk; // 125 MHz
  logic         mem_req, mem_we, mem_ack;
  logic [23:0]  mem_addr;
  logic [511:0] mem_wdata, mem_rdata;
  logic [7:0]   led, rx_tdata = 0, tx_tdata;
  logic         uart_tx, rx_tvalid = 0, rx_tlast = 0, tx_tvalid, tx_tlast, tx_tready = 1;
  longint cycles = 0, max_cycles = 400_000_000, reads = 0, writes = 0;
  bit self_test;

  legend64_soc #(.CLK_HZ(50_000_000), .BAUD(3_000_000), .BUILD_ID(32'h51a0_0002),
                .DUAL_ISSUE(DUAL_ISSUE), .LATE_ALU(LATE_ALU), .LINKED_MEM(LINKED_MEM), .BOOT_HEX("build/fpga/boot.hex"),
                .CACHE_LINES_LOG2(14), .MEM_SYNC(1'b1)) dut (
      .clk, .rst, .ddr_ready(1'b1), .ddr_soft(1'b0),
      .dcsr_req(), .dcsr_we(), .dcsr_addr(), .dcsr_wdata(), .dcsr_ack(1'b0), .dcsr_rdata(32'h0),
      .mem_req, .mem_we, .mem_addr, .mem_wdata, .mem_ack, .mem_rdata,
      .uart_tx, .uart_rx(1'b1), .led, .dip(8'h00), .btn(5'h0),
      .mac_clk, .mac_rst(rst), .mac_tx_clk(mac_clk), .mac_tx_rst(rst), .tx_pcs_frames(16'h0), .rx_tdata, .rx_tvalid, .rx_tlast, .rx_tuser(1'b0),
      .tx_tdata, .tx_tvalid, .tx_tlast, .tx_tready, .pcs_status(16'h0c03),
      .fl_addr(), .fl_dq_i(16'hffff), .fl_dq_o(), .fl_dq_t(), .fl_ce_n(), .fl_oe_n(), .fl_we_n(), .fl_adv_n(), .reconfig()
  );

  // ---------------------------------------------------------------- memory: the real adapter on the same clock, and a
  // model of the controller's native port (commands taken at random moments, carried out in order a few cycles later)
  logic [23:0] cmd_addr; logic cmd_valid, cmd_we, cmd_ready = 1, wdata_valid, wdata_ready = 0, rdata_valid = 0, rdata_ready;
  logic [511:0] wdata_data, rdata_data; logic [63:0] wdata_we;
  litedram_line_adapter #(.SYNC(1'b1)) u_adapter (.clk, .rst, .req(mem_req), .we(mem_we), .line(mem_addr), .wdata(mem_wdata),
      .ack(mem_ack), .rdata(mem_rdata),
      .csr_req(1'b0), .csr_we(1'b0), .csr_addr('0), .csr_wdata('0), .csr_ack(), .csr_rdata(),
      .cmd_addr, .cmd_valid, .cmd_we, .cmd_ready, .wdata_data, .wdata_we, .wdata_valid, .wdata_ready,
      .rdata_data, .rdata_valid, .rdata_ready,
      .wb_adr(), .wb_dat_w(), .wb_sel(), .wb_cyc(), .wb_stb(), .wb_we(), .wb_ack(1'b0), .wb_dat_r('0));
  logic [511:0] lines[int];
  typedef struct { logic w; logic [23:0] a; longint t; } cmd_t;
  cmd_t q[$];
  always @(negedge clk) cmd_ready <= ($urandom % 4) != 0;
  always @(posedge clk) begin
    cycles <= cycles + 1;
    rdata_valid <= 0; wdata_ready <= 0;
    if (cmd_valid && cmd_ready) q.push_back('{cmd_we, cmd_addr, cycles + 8 + ($urandom % 12)});
    if (q.size() != 0 && cycles >= q[0].t) begin
      if (q[0].w) begin
        if (!wdata_ready) wdata_ready <= 1;
        else if (wdata_valid) begin lines[int'(q[0].a)] = wdata_data; writes <= writes + 1; void'(q.pop_front()); end
        else wdata_ready <= 1;
      end else begin
        rdata_valid <= 1; rdata_data <= lines.exists(int'(q[0].a)) ? lines[int'(q[0].a)] : {16{32'hdeadbeef}};
        reads <= reads + 1; void'(q.pop_front());
      end
    end
    if (cycles > max_cycles) begin $display("\n@@ timeout"); $finish; end
  end

  // ---------------------------------------------------------------- console
  bit prompt = 0;
  always @(posedge clk) if (dut.u_uart.wr_thr) begin
    $write("%c", dut.u_uart.wdata);
    if (dut.u_uart.wdata == ">") prompt <= 1;
  end

  // ---------------------------------------------------------------- Ethernet peer
  byte unsigned frame[$], got[$];
  task automatic send_frame();
    for (int i = 0; i < frame.size(); i++) begin
      @(posedge mac_clk);
      rx_tdata <= frame[i]; rx_tvalid <= 1; rx_tlast <= i == frame.size() - 1;
    end
    @(posedge mac_clk);
    rx_tvalid <= 0; rx_tlast <= 0;
  endtask
  task automatic recv_frame();
    got = {};
    forever begin
      @(posedge mac_clk);
      if (tx_tvalid && tx_tready) begin
        got.push_back(tx_tdata);
        if (tx_tlast) break;
      end
    end
  endtask
  function automatic void push_hex(input string s);
    for (int i = 0; i + 1 < s.len(); i += 2) frame.push_back(8'(s.substr(i, i + 1).atohex()));
  endfunction

  int errors = 0;
  initial begin
    void'($value$plusargs("max_cycles=%d", max_cycles));
    repeat (20) @(posedge clk);
    rst <= 0;
    // the monitor announces itself with a gratuitous ARP
    recv_frame();
    $display("\n@@ tx frame 1: %0d bytes, ethertype %02x%02x (gratuitous ARP expected: 42 bytes, 0806)", got.size(), got[12], got[13]);
    if (got.size() != 42 || got[12] != 8'h08 || got[13] != 8'h06) errors++;
    wait (prompt);
    // ARP request: who has 192.168.1.51, tell 192.168.1.176 (02:11:22:33:44:55)
    frame = {};
    push_hex("ffffffffffff021122334455080600010800060400010211223344");
    push_hex("55c0a801b0000000000000c0a80133");
    while (frame.size() < 60) frame.push_back(0);
    fork recv_frame(); send_frame(); join
    $display("@@ tx frame 2: %0d bytes, dst %02x:%02x:..:%02x, arp op %0d, sender ip %0d.%0d.%0d.%0d (ARP reply expected)",
             got.size(), got[0], got[1], got[5], got[21], got[28], got[29], got[30], got[31]);
    if (got.size() != 42 || got[21] != 2 || got[5] != 8'h55 || got[31] != 51) errors++;
    // UDP loader: write 16 bytes to 0x8000_2000
    frame = {};
    push_hex("020000fab1e5021122334455080045000044000040004011");
    push_hex("0000c0a801b0c0a80133");                        // checksum (unchecked), src, dst
    push_hex("3039194000300000");                            // udp: 12345 -> 6464, length 48
    push_hex("46424c310100000007000000002000800000000010000000"); // FBL1, write, seq 7, addr, len 16
    push_hex("00112233445566778899aabbccddeeff");
    fork recv_frame(); send_frame(); join
    $display("@@ tx frame 3: %0d bytes, udp dst port %0d, magic %c%c%c%c, command %02x, seq %0d (loader ack expected: 66 bytes, 81)",
             got.size(), {got[36], got[37]}, got[42], got[43], got[44], got[45], got[46], got[50]);
    if (got.size() != 66 || got[46] != 8'h81 || got[50] != 7) errors++;
    repeat (2000) @(posedge clk);
    $display("@@ done: errors=%0d cycles=%0d line reads=%0d line writes=%0d", errors, cycles, reads, writes);
    $finish;
  end
endmodule
