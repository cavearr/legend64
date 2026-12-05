// SPDX-License-Identifier: Apache-2.0
// Testbench for legend64: 16 MB of RAM at 0x8000_0000, console at 0x1000_0000, HTIF-style
// tohost at 0x8000_1000 (as laid out by the riscv-tests linker script), and a CLINT-style
// timer (msip 0x0200_0000, mtimecmp 0x0200_4000, mtime 0x0200_bff8).
//
// +jitter randomises grant and read latency on both ports to exercise the bus handshakes.
// +ilat=<n> / +dlat=<n> add n cycles to every instruction / load answer (0..2): what a register
// in the memory's answer path would cost in cycles.
`timescale 1ns / 1ps

module tb #(
    parameter bit DUAL_ISSUE = 1'b0,
    parameter bit LATE_ALU   = 1'b1,
    parameter bit LINKED_MEM = 1'b1,
    parameter bit BITMANIP   = 1'b0,
    parameter bit BM_FAST    = 1'b0
);
  logic clk = 0, rst_n = 0;
  always #5 clk = ~clk;

  logic        imem_req, imem_gnt, imem_rvalid = 0, dmem_req, dmem_we, dmem_gnt, dmem_rvalid = 0;
  logic [63:0] imem_addr, dmem_addr, dmem_wdata, dmem_rdata;
  logic [63:0] imem_rdata;
  logic        imem_short;
  logic        dmem2_req, dmem2_we, dmem2_gnt, dmem2_ram, d2_ok = 1;
  logic [5:0]  dmem2_off;
  logic [63:0] dmem2_wdata, dmem2_rdata, d2_addr, d_rd1, d_rd2;
  logic [7:0]  dmem2_be;
  logic [7:0]  dmem_be;
  logic        tr_valid, tr_wen, tr_fwen, tr2_valid, tr2_wen;
  logic [63:0] tr_pc, tr_wdata, tr2_pc, tr2_wdata;
  logic [31:0] tr_insn, tr2_insn;
  logic [4:0]  tr_rd, tr2_rd;
  logic        tr_trap, tr_trap_late, trap_pending = 0, trap_dump = 0;
  logic [63:0] tr_cause, tr_epc, tr_tval, pend_cause, pend_epc, pend_tval;
  logic        msip = 0;
  logic [63:0] mtime = 0, mtimecmp = '1;
  // an external interrupt for the supervisor, raised a chosen number of cycles after a write to
  // 0x0200_0008 and lowered by the next write (zero: lowered and left so)
  logic        sext = 0;
  logic [31:0] sext_cnt = 0;

  legend64 #(.DUAL_ISSUE(DUAL_ISSUE), .LATE_ALU(LATE_ALU), .LINKED_MEM(LINKED_MEM), .BITMANIP(BITMANIP), .BM_FAST(BM_FAST)) uut (
      .clk, .rst_n,
      .imem_req, .imem_addr, .imem_gnt, .imem_rvalid, .imem_rdata, .imem_short,
      .dmem_req, .dmem_we, .dmem_addr, .dmem_wdata, .dmem_be, .dmem_gnt, .dmem_rvalid, .dmem_rdata,
      .dmem2_req, .dmem2_we, .dmem2_off, .dmem2_wdata, .dmem2_be, .dmem2_ram, .dmem2_gnt, .dmem2_rdata,
      .irq_m_ext(1'b0), .irq_m_timer(mtime >= mtimecmp), .irq_m_soft(msip), .irq_s_ext(sext), .time_i(mtime),
      .tr_valid, .tr_pc, .tr_insn, .tr_wen, .tr_fwen, .tr_rd, .tr_wdata,
      .tr2_valid, .tr2_pc, .tr2_insn, .tr2_wen, .tr2_rd, .tr2_wdata,
      .tr_trap, .tr_trap_late, .tr_cause, .tr_epc, .tr_tval
  );

  localparam int AW = 21;  // 64-bit words
  logic [63:0] memory[1 << AW];
  longint cycles = 0, retired = 0, pairs = 0, links = 0, max_cycles = 500_000_000;
  bit jitter, quiet, ishort, nolink, vdebug;
  int ilat = 0, dlat = 0;
  int trace_fd = 0;
  string hex, trace_file;
  logic [63:0] tohost_addr = 64'h8000_1000;

  function automatic logic in_ram(input logic [63:0] addr);
    return addr[63:AW+3] == (64'h8000_0000 >> (AW + 3));
  endfunction
  // What an instruction fetch returns. Single issue: the aligned 32-bit word. Dual issue: the
  // parcels from the address to the end of the 64-byte line (with +ishort: of the 8-byte word),
  // four at most; the places past that hold noise, which the core must not use.
  function automatic logic [63:0] rd_insn(input logic [63:0] addr);
    logic [63:0] r, w, a;
    if (!DUAL_ISSUE) return {32'b0, addr[2] ? 32'(rd_word(addr) >> 32) : 32'(rd_word(addr))};
    r = {$urandom, $urandom};
    for (int i = 0; i < 4; i++) begin
      a = {addr[63:1], 1'b0} + 64'(2 * i);
      if (ishort ? a[63:3] == addr[63:3] : a[63:6] == addr[63:6]) begin
        w = rd_word(a);
        r[16*i+:16] = w[16*a[2:1]+:16];
      end
    end
    return r;
  endfunction
  assign imem_short = ishort;
  function automatic logic [63:0] rd_word(input logic [63:0] addr);
    if (in_ram(addr)) return memory[addr[AW+2:3]];
    if (addr[63:3] == 61'h0200_bff8 >> 3) return mtime;
    if (addr[63:3] == 61'h0200_4000 >> 3) return mtimecmp;
    if (addr[63:3] == 61'h0200_0000 >> 3) return {63'b0, msip};
    return '0;
  endfunction

  task automatic finish_sim(input logic [63:0] code, input string why);
    if (DUAL_ISSUE) $display("\n@@ %s code=%0d cycles=%0d instret=%0d pairs=%0d linked=%0d", why, code, cycles, retired, pairs, links);
    else            $display("\n@@ %s code=%0d cycles=%0d instret=%0d", why, code, cycles, retired);
    if (trace_fd != 0) $fclose(trace_fd);
    $finish;
  endtask

  task automatic wr_word(input logic [63:0] addr, input logic [63:0] data, input logic [7:0] be);
    logic [63:0] nv;
    if (addr[63:3] == tohost_addr[63:3]) begin
      // riscv-tests writes tohost as two 32-bit halves; the low half carries (code << 1) | 1
      if (be[0] && data[0]) finish_sim(data >> 1, "exit");
    end else if (addr[63:3] == 61'h1000_0000 >> 3) begin
      if (!quiet && be[0]) $write("%c", data[7:0]);
    end else if (addr[63:3] == 61'h0200_4000 >> 3) begin
      mtimecmp <= data;
    end else if (addr[63:3] == 61'h0200_0008 >> 3) begin
      sext <= 1'b0; sext_cnt <= data[31:0];
    end else if (addr[63:3] == 61'h0200_0000 >> 3) begin
      if (be[0]) msip <= data[0];
    end else if (in_ram(addr)) begin
      nv = memory[addr[AW+2:3]];
      for (int b = 0; b < 8; b++) if (be[b]) nv[8*b+:8] = data[8*b+:8];
      memory[addr[AW+2:3]] = nv;
    end
  endtask

  initial begin
    if (!$value$plusargs("hex=%s", hex)) $fatal(1, "need +hex=<file>");
    $readmemh(hex, memory);
    jitter = $test$plusargs("jitter");
    ishort = $test$plusargs("ishort");
    nolink = $test$plusargs("nolink");
    void'($value$plusargs("ilat=%d", ilat));
    void'($value$plusargs("dlat=%d", dlat));
    quiet  = $test$plusargs("quiet");
    vdebug = $test$plusargs("vdebug");
    void'($value$plusargs("max_cycles=%d", max_cycles));
    void'($value$plusargs("tohost=%h", tohost_addr));
    if ($value$plusargs("trace=%s", trace_file)) trace_fd = $fopen(trace_file, "w");
    repeat (10) @(posedge clk);
    rst_n <= 1;
  end

  // The vector state, written to the trace whenever it has changed: after the instruction that
  // retired, or after a trap (a vector load or store that stops at a page fault has written the
  // elements before it).
  localparam int VLEN = 128;
  logic [VLEN-1:0] vprev[32];
  logic [95:0]     cprev = '1;
  initial for (int i = 0; i < 32; i++) vprev[i] = '0;
  task automatic dump_vec();
    logic [95:0] c;
    for (int i = 0; i < 32; i++) if (uut.g_vec.u_vec.vshadow[i] != vprev[i]) begin
      $fwrite(trace_fd, "V %0d %032x\n", i, uut.g_vec.u_vec.vshadow[i]);
      vprev[i] = uut.g_vec.u_vec.vshadow[i];
    end
    c = {31'b0, uut.vill, 7'b0, uut.vxsat, 8'(uut.vtype), 16'(uut.vl), 16'(uut.vstart), 14'b0, uut.vxrm};
    if (c != cprev) begin
      // vl, vtype, vstart, vxsat, vxrm
      $fwrite(trace_fd, "C %x %x%014x %x %x %x\n", uut.vl, {uut.vill, 7'b0}, 56'(uut.vtype), uut.vstart, uut.vxsat, uut.vxrm);
      cprev = c;
    end
  endtask

  // bus models
  logic        i_gnt_q = 1, d_gnt_q = 1, i_pend = 0, d_pend = 0;
  logic [1:0]  i_cnt, d_cnt;
  logic [63:0] i_addr, d_addr;
  assign imem_gnt = i_gnt_q;
  assign dmem_gnt = d_gnt_q;
  // The linked second access is taken for the RAM only, never for a device; with +nolink never,
  // and with +jitter only some of the time.
  assign dmem2_gnt = d_gnt_q && d2_ok && !nolink && in_ram(dmem_addr);
  always @(posedge clk) if (dmem2_req && dmem2_ram != in_ram(dmem_addr)) begin
    $display("DMEM2_RAM MISMATCH addr=%h ram=%b", dmem_addr, dmem2_ram); $stop;
  end
  assign d2_addr   = {dmem_addr[63:6], dmem2_off};

  always @(posedge clk) begin
    int d;
    if (rst_n) cycles <= cycles + 1;
    mtime <= mtime + 1;
    if (sext_cnt != 0) begin sext_cnt <= sext_cnt - 1; if (sext_cnt == 1) sext <= 1'b1; end
    i_gnt_q <= jitter ? ($urandom_range(0, 3) != 0) : 1'b1;
    d_gnt_q <= jitter ? ($urandom_range(0, 3) != 0) : 1'b1;
    d2_ok   <= jitter ? ($urandom_range(0, 3) != 0) : 1'b1;

    imem_rvalid <= 0;
    if (i_pend) begin
      if (i_cnt == 0) begin
        imem_rvalid <= 1; i_pend <= 0;
        imem_rdata <= rd_insn(i_addr);
      end else i_cnt <= i_cnt - 1;
    end
    if (rst_n && imem_req && imem_gnt) begin
      d = jitter ? $urandom_range(0, 2) : ilat;
      if (d == 0) begin
        imem_rvalid <= 1;
        imem_rdata <= rd_insn(imem_addr);
      end else begin
        i_pend <= 1; i_cnt <= 2'(d - 1); i_addr <= imem_addr;
      end
    end

    dmem_rvalid <= 0;
    if (d_pend) begin
      if (d_cnt == 0) begin
        dmem_rvalid <= 1; d_pend <= 0; dmem_rdata <= d_rd1; dmem2_rdata <= d_rd2;
      end else d_cnt <= d_cnt - 1;
    end
    if (rst_n && dmem_req && dmem_gnt) begin
      automatic logic two = dmem2_req && dmem2_gnt;
      automatic logic [63:0] r1, r2;
      // both reads see the memory as it was; then the first's write, then the second's
      r1 = rd_word(dmem_addr);
      r2 = two ? rd_word(d2_addr) : {$urandom, $urandom};
      if (dmem_we) wr_word(dmem_addr, dmem_wdata, dmem_be);
      if (two && dmem2_we) wr_word(d2_addr, dmem2_wdata, dmem2_be);
      if (two) links <= links + 1;
      if (!dmem_we || (two && !dmem2_we)) begin
        d = jitter ? $urandom_range(0, 2) : dlat;
        if (dmem_we) r1 = {$urandom, $urandom};
        if (d == 0) begin
          dmem_rvalid <= 1; dmem_rdata <= r1; dmem2_rdata <= r2;
        end else begin
          d_pend <= 1; d_cnt <= 2'(d - 1); d_rd1 <= r1; d_rd2 <= r2;
        end
      end
    end

    trap_dump <= 0;
    if (trap_dump && trace_fd != 0) dump_vec();
    if (tr_valid) begin
      retired <= retired + 1;
      if (trace_fd != 0) begin
        if (tr_wen)       $fwrite(trace_fd, "%016x %08x x%0d %016x\n", tr_pc, tr_insn, tr_rd, tr_wdata);
        else if (tr_fwen) $fwrite(trace_fd, "%016x %08x f%0d %016x\n", tr_pc, tr_insn, tr_rd, tr_wdata);
        else              $fwrite(trace_fd, "%016x %08x\n", tr_pc, tr_insn);
        if (tr2_valid) begin
          if (tr2_wen) $fwrite(trace_fd, "%016x %08x x%0d %016x\n", tr2_pc, tr2_insn, tr2_rd, tr2_wdata);
          else         $fwrite(trace_fd, "%016x %08x\n", tr2_pc, tr2_insn);
        end
        // a trap waiting behind this instruction (a load: it changes no vector state) has
        // already done what it does to the vector state, which is written out after its line
        if (trap_pending) $fwrite(trace_fd, "T %016x %016x %016x\n", pend_epc, pend_cause, pend_tval);
        dump_vec();
      end
      if (tr2_valid) begin retired <= retired + 2; pairs <= pairs + 1; end
      trap_pending <= 0;
    end
    // a trap is reported after any older instruction that has not retired yet
    if (tr_trap) begin
      if (tr_trap_late) begin trap_pending <= 1; pend_cause <= tr_cause; pend_epc <= tr_epc; pend_tval <= tr_tval; end
      else if (trace_fd != 0) begin
        $fwrite(trace_fd, "T %016x %016x %016x\n", tr_epc, tr_cause, tr_tval);
        trap_dump <= 1;   // vstart changes with the trap: written out in the next cycle
      end
    end
    if (vdebug && uut.g_vec.u_vec.w_be != 0) $display("%0d vw ad=%h be=%h d=%h st=%0d", cycles, uut.g_vec.u_vec.w_ad, uut.g_vec.u_vec.w_be, uut.g_vec.u_vec.w_d, uut.g_vec.u_vec.state);
    if (vdebug && uut.v_start && !uut.v_busy) $display("%0d vstart pc=%h insn=%h vl=%0d vtype=%h vstart=%0d", cycles, uut.ir_pc, uut.ir, uut.vl, uut.vtype, uut.vstart);
    if (cycles > max_cycles) finish_sim(64'hffff_fffe, "timeout");
  end

  // +stats: where the cycles go. Every cycle is counted once: by what X completed, and if it
  // completed one instruction with a second waiting, or none, by the first reason found.
  bit stats;
  longint st[24];
  initial stats = $test$plusargs("stats");
  always @(posedge clk) if (stats && rst_n) begin
    if (uut.x_done && uut.b_go)        st[0]++;
    else if (uut.x_done) begin
      if (!uut.jr_valid)               st[1]++;
      else if (!uut.a_kind)            st[2]++;
      else if (!uut.b_kind)            st[3]++;
      else if (uut.b_dep && !(uut.b_latable && !uut.op_load)) st[4]++;
      else if (uut.a_mem && uut.b_mem) st[5]++;
      else if (uut.op_jalr && uut.b_mem) st[6]++;
      else if (uut.op_branch && uut.b_branch) st[7]++;
      else if (uut.x_redirect)         st[8]++;
      else if (uut.b_hazard)           st[9]++;
      else if (uut.b_mis)              st[10]++;
      else if (uut.a_late)             st[2]++;
      else                             st[11]++;
    end
    else if (uut.x_trap)               st[12]++;
    else if (uut.ir_valid && uut.x_hold) st[19]++;
    else if (uut.ir_valid && (uut.m2_lw || uut.m_lw) && !(uut.m_lda && (uut.m_rd == uut.rs1 || uut.m_rd == uut.rs2)) && uut.x_hazard) st[20]++;
    else if (!uut.ir_valid)            st[13]++;
    else if (uut.x_hazard)             st[14]++;
    else if (uut.x_state != 0)         st[15]++;
    else                               st[16]++;
    if (uut.x_redirect)                st[17]++;
    if (uut.d_redirect && !uut.x_redirect) st[18]++;
    if (uut.l_mis)                     st[21]++;
    if (uut.x_done && uut.b_go && uut.b_late) st[22]++;
    if (uut.x_done && uut.a_late)     st[23]++;
  end
  final if (stats) begin
    $display("@@ stats: pair %0d | single: no second %0d, first late and second cannot go %0d, second not pairable %0d, dependent %0d, two memory %0d, memory behind jalr %0d, two branches %0d, first redirects %0d, second waits for a load %0d, second mispredicted %0d, other %0d",
             st[0], st[1], st[2], st[3], st[4], st[5], st[6], st[7], st[8], st[9], st[10], st[11]);
    $display("@@ stats: none: trap %0d, X empty %0d, waits for a load %0d, waits for the late ALU %0d, held behind a late branch %0d, multi-cycle %0d, other %0d | redirects from X %0d, from D %0d, late %0d | late: second %0d, first %0d",
             st[12], st[13], st[14], st[20], st[19], st[15], st[16], st[17], st[18], st[21], st[22], st[23]);
  end
endmodule
