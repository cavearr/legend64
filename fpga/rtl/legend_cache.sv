// SPDX-License-Identifier: Apache-2.0
// legend_cache: one direct-mapped cache in front of the DDR3 memory, shared by the instruction
// and data ports of legend64 so that code written through the data port is what gets fetched.
//
// Lines are 64 bytes, which is exactly one burst of the memory controller (512 bits), so a
// miss is one read and an eviction of a modified line is one write. Each core port has its
// own port on the block RAMs; a hit answers in the cycle after the request, which is the
// timing legend64's bus expects. A store takes one extra cycle. While a miss is handled both
// ports wait.
//
// A third, "device" port lets a DMA master (the Ethernet MAC) read and write memory through
// the same cache, so what the device and the CPU see is always coherent and packet data the
// device has just written is already in the cache when the CPU reads it. It shares the data
// port's block-RAM port; when both ask in the same cycle they alternate. Which of the two is
// granted depends on registers and on the device's request, never on the core's request, which
// arrives late in the cycle: the core's grant must not wait for it.
//
// Memory side: a two-phase request/acknowledge handshake carrying a whole line, for a memory
// in another clock domain. Each request is a change of level of mem_req and each answer a
// change of level of mem_ack, so a transaction crosses the domains once each way and the next
// can follow at once (the four-phase form before it crossed twice each way). mem_addr, mem_we
// and mem_wdata are steady from the change of mem_req until the answer; mem_rdata is steady
// from the answer to a read until the answer to the next read. A write may be answered before
// it has reached the memory (the adapter keeps the line and writes it behind the read that
// follows), which is what makes replacing a modified line cost little more than a read.
//
// stat_*: how many reads and writes of the memory there have been and how many clock cycles
// they waited in all (request to answer, both crossings included), and the longest of each.
module legend_cache #(
    parameter int LINES_LOG2 = 10,   // 1024 lines = 64 KiB
    parameter int ADDR_BITS  = 30,   // 1 GiB
    parameter bit MEM_SYNC   = 1'b0, // the memory side is on this clock: mem_ack needs no synchroniser
    // The instruction port answers with 64 bits starting at the address, which is a 16-bit
    // boundary, instead of the aligned 32-bit word: a window for a core that takes two
    // instructions a cycle. The window stops at the end of the line: the places past it are zero.
    parameter bit I_WIDE     = 1'b0,
    // The data port takes a second, linked access with the first (d2_*): a load or store in
    // the same line, at byte d2_off of it, later in program order. Both read the line as it was
    // (a second 64-bit select from the line the RAM gives); then the first's bytes are written,
    // and the second's over them (a second byte lane into the line). d_rvalid answers if either
    // is a read. Only the core's port has it; the device port is unchanged.
    parameter bit D_LINK     = 1'b0
) (
    input  logic        clk,
    input  logic        rst,

    input  logic        i_req,
    input  logic [ADDR_BITS-1:0] i_addr,
    output logic        i_gnt,
    output logic        i_rvalid,
    output logic [63:0] i_rdata,   // the low 32 bits unless I_WIDE

    input  logic        d_req,
    input  logic        d_we,
    input  logic [ADDR_BITS-1:0] d_addr,
    input  logic [63:0] d_wdata,
    input  logic [7:0]  d_be,
    output logic        d_gnt,
    output logic        d_rvalid,
    output logic [63:0] d_rdata,
    input  logic        d2_req,     // only with d_req; taken whenever d_gnt (if D_LINK)
    input  logic        d2_we,
    input  logic [5:0]  d2_off,
    input  logic [63:0] d2_wdata,
    input  logic [7:0]  d2_be,
    output logic [63:0] d2_rdata,

    input  logic        e_req,
    input  logic        e_we,
    input  logic [ADDR_BITS-1:0] e_addr,
    input  logic [63:0] e_wdata,
    input  logic [7:0]  e_be,
    output logic        e_gnt,
    output logic        e_rvalid,
    output logic [63:0] e_rdata,

    output logic        mem_req,
    output logic        mem_we,
    output logic [ADDR_BITS-7:0] mem_addr,   // line number
    output logic [511:0] mem_wdata,
    input  logic        mem_ack,             // asynchronous
    input  logic [511:0] mem_rdata,

    output logic [31:0] stat_rd_count,
    output logic [31:0] stat_rd_cycles,
    output logic [31:0] stat_wr_count,
    output logic [31:0] stat_wr_cycles,
    output logic [15:0] stat_rd_max,
    output logic [15:0] stat_wr_max
);
  localparam int IW = LINES_LOG2;
  localparam int TW = ADDR_BITS - 6 - IW;

  typedef enum logic [3:0] {S_RUN, S_VREAD, S_VLATCH, S_WB, S_RD, S_FILL, S_REPLAY} state_e;
  state_e state;

  logic                 i_pend, d_pend, d_pwe, d_psrc, prefer_e, slot_free, take_e;
  logic [ADDR_BITS-1:0] s_addr;
  logic [ADDR_BITS-1:0] i_pa, d_pa, fill_addr;
  logic [63:0]          d_pwd;
  logic [7:0]           d_pbe;
  logic                 d2_pend, d2_pwe, d_anywr;
  logic [5:0]           d2_poff;
  logic [63:0]          d2_pwd;
  logic [7:0]           d2_pbe;
  assign d_anywr = d_pwe || (d2_pend && d2_pwe);

  logic [IW-1:0]  a_idx, b_idx;
  logic [63:0]    b_we;
  logic [511:0]   a_line, b_line, b_wline, v_line;
  logic [1:0]     t_we;
  logic [15:0]    a_tag, b_tag, t_wd, v_tag;   // {valid, modified, tag}

  legend_tdp_be #(.AW(IW), .NB(64)) u_data (
      .clk, .a_addr(a_idx), .a_q(a_line), .b_addr(b_idx), .b_we(b_we), .b_d(b_wline), .b_q(b_line));
  legend_tdp_be #(.AW(IW), .NB(2)) u_tag (
      .clk, .a_addr(a_idx), .a_q(a_tag), .b_addr(b_idx), .b_we(t_we), .b_d(t_wd), .b_q(b_tag));

  function automatic logic [IW-1:0] idx(input logic [ADDR_BITS-1:0] a); return a[6+:IW]; endfunction
  function automatic logic [TW-1:0] tag(input logic [ADDR_BITS-1:0] a); return a[ADDR_BITS-1:6+IW]; endfunction

  logic i_hit, d_hit, i_miss, d_miss, d_wr_hit;
  assign i_hit    = i_pend && a_tag[15] && a_tag[TW-1:0] == tag(i_pa);
  assign d_hit    = d_pend && b_tag[15] && b_tag[TW-1:0] == tag(d_pa);
  assign i_miss   = i_pend && !i_hit;
  assign d_miss   = d_pend && !d_hit;
  assign d_wr_hit = state == S_RUN && d_hit && d_anywr;

  assign i_gnt    = state == S_RUN && (!i_pend || i_hit);
  // the data-side slot is shared by the core's data port and the device port
  assign slot_free = state == S_RUN && (!d_pend || (d_hit && !d_anywr));
  assign take_e    = e_req && prefer_e;
  assign d_gnt     = slot_free && !take_e;
  assign e_gnt     = slot_free && take_e;
  assign s_addr    = take_e ? e_addr : d_addr;
  assign i_rvalid  = state == S_RUN && i_hit;
  assign d_rvalid  = state == S_RUN && d_hit && (!d_pwe || (d2_pend && !d2_pwe)) && !d_psrc;
  assign e_rvalid  = state == S_RUN && d_hit && !d_pwe && d_psrc;
  assign e_rdata   = d_rdata;
  assign i_rdata  = I_WIDE ? 64'(a_line >> {i_pa[5:1], 4'b0}) : {32'b0, a_line[{i_pa[5:2], 5'b0}+:32]};
  assign d_rdata  = b_line[{d_pa[5:3], 6'b0}+:64];
  assign d2_rdata = D_LINK ? b_line[{d2_poff[5:3], 6'b0}+:64] : 64'h0;

  // memory handshake. The synchroniser and the request level are not reset: the other side
  // knows the level it last saw, and a reset of this side alone must not look like a request.
  logic ack_s1 = 1'b0, ack_s2 = 1'b0, ack_s3 = 1'b0, ack_ev;
  initial mem_req = 1'b0;
  always_ff @(posedge clk) begin
    ack_s1 <= mem_ack;
    ack_s2 <= ack_s1;
    ack_s3 <= MEM_SYNC ? mem_ack : ack_s2;
  end
  assign ack_ev    = (MEM_SYNC ? mem_ack : ack_s2) != ack_s3;
  assign mem_we    = state == S_WB;
  assign mem_addr  = mem_we ? {v_tag[TW-1:0], idx(fill_addr)} : fill_addr[ADDR_BITS-1:6];
  // The line to be written back is caught from the write port's read in S_VLATCH. Its 512 flip-flops
  // lie beside block RAMs all over the device, so their enable is a register of its own that the
  // tools may copy (one state bit reaching all of them was the longest net of the system).
  (* max_fanout = 32 *) logic v_cap = 1'b0;
  always_ff @(posedge clk) begin
    v_cap <= state == S_VREAD;
    if (v_cap) v_line <= b_line;
  end
  assign mem_wdata = v_line;

  // block RAM port control
  always_comb begin
    a_idx   = i_addr[6+:IW];
    b_idx   = s_addr[6+:IW];
    b_we    = '0;
    b_wline = {8{d_pwd}};
    t_we    = '0;
    t_wd    = {2'b11, 14'(tag(d_pa))};
    unique case (state)
      S_RUN: begin
        if (!i_gnt) a_idx = idx(i_pa);
        if (d_wr_hit) begin
          b_idx = idx(d_pa);
          b_we  = d_pwe ? 64'(d_pbe) << {d_pa[5:3], 3'b0} : 64'h0;
          // the linked store's bytes, over the first's where both write the same ones
          if (d2_pend && d2_pwe) begin
            b_we = b_we | (64'(d2_pbe) << {d2_poff[5:3], 3'b0});
            for (int b = 0; b < 8; b++)
              if (d2_pbe[b]) b_wline[{d2_poff[5:3], 3'(b), 3'b0}+:8] = d2_pwd[8*b+:8];
          end
          t_we  = 2'b11;
        end else if (!slot_free) b_idx = idx(d_pa);
      end
      S_FILL: begin
        b_idx   = idx(fill_addr);
        b_we    = '1;
        b_wline = mem_rdata;
        t_we    = 2'b11;
        t_wd    = {2'b10, 14'(tag(fill_addr))};
      end
      S_REPLAY: begin
        a_idx = idx(i_pa);
        b_idx = idx(d_pa);
      end
      default: begin
        a_idx = idx(i_pa);
        b_idx = idx(fill_addr);
      end
    endcase
  end

  always_ff @(posedge clk) begin
    if (rst) begin
      state  <= S_RUN;
      i_pend <= 1'b0;
      d_pend <= 1'b0;
      prefer_e <= 1'b1;
      // the pending requests' details and the line being replaced: loaded before they are used
      i_pa <= '0; d_pa <= '0; d_psrc <= 1'b0; d_pwe <= 1'b0; d_pwd <= '0; d_pbe <= '0;
      d2_pend <= 1'b0; d2_pwe <= 1'b0; d2_poff <= '0; d2_pwd <= '0; d2_pbe <= '0;
      fill_addr <= '0; v_tag <= '0;
    end else begin
      unique case (state)
        S_RUN: begin
          if (i_hit) i_pend <= 1'b0;
          if (d_hit) d_pend <= 1'b0;
          if (i_req && i_gnt) begin i_pend <= 1'b1; i_pa <= i_addr; end
          if (slot_free && (d_req || e_req)) begin
            d_pend <= 1'b1; d_psrc <= take_e; d_pa <= s_addr;
            d_pwe <= take_e ? e_we : d_we; d_pwd <= take_e ? e_wdata : d_wdata; d_pbe <= take_e ? e_be : d_be;
            d2_pend <= D_LINK && !take_e && d_req && d2_req;
            d2_pwe <= d2_we; d2_poff <= d2_off; d2_pwd <= d2_wdata; d2_pbe <= d2_be;
          end
          // the device goes first unless it has just been served while the core waited
          if (slot_free) prefer_e <= !(take_e && d_req);
          if (d_miss)      begin fill_addr <= d_pa; state <= S_VREAD; end
          else if (i_miss) begin fill_addr <= i_pa; state <= S_VREAD; end
        end
        // read the line about to be replaced through the write port, after any store has landed
        S_VREAD:  state <= S_VLATCH;
        S_VLATCH: begin
          v_tag  <= b_tag;
          state  <= (b_tag[15] && b_tag[14]) ? S_WB : S_RD;
          mem_req <= !mem_req;
        end
        S_WB:      if (ack_ev) begin state <= S_RD; mem_req <= !mem_req; end
        S_RD:      if (ack_ev) state <= S_FILL;
        S_FILL:    state <= S_REPLAY;
        S_REPLAY:  state <= S_RUN;
        default:   state <= S_RUN;
      endcase
    end
  end

  // how long the memory takes
  logic [15:0] wait_cycles;
  always_ff @(posedge clk) begin
    if (rst) begin
      stat_rd_count <= '0; stat_rd_cycles <= '0; stat_wr_count <= '0; stat_wr_cycles <= '0;
      stat_rd_max <= '0; stat_wr_max <= '0; wait_cycles <= '0;
    end else if (state == S_WB || state == S_RD) begin
      if (ack_ev) begin
        wait_cycles <= '0;
        if (state == S_RD) begin
          stat_rd_count <= stat_rd_count + 32'd1; stat_rd_cycles <= stat_rd_cycles + 32'(wait_cycles) + 32'd1;
          if (wait_cycles + 16'd1 > stat_rd_max) stat_rd_max <= wait_cycles + 16'd1;
        end else begin
          stat_wr_count <= stat_wr_count + 32'd1; stat_wr_cycles <= stat_wr_cycles + 32'(wait_cycles) + 32'd1;
          if (wait_cycles + 16'd1 > stat_wr_max) stat_wr_max <= wait_cycles + 16'd1;
        end
      end else if (wait_cycles != 16'hfffe) wait_cycles <= wait_cycles + 16'd1;
    end else wait_cycles <= '0;
  end
endmodule
