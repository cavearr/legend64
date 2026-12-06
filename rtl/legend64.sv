// SPDX-License-Identifier: Apache-2.0
// legend64: an RV64GC core (RV64IMAFDC + Zicsr + Zifencei) with machine, supervisor and user
// modes and Sv39 virtual memory, and optionally the vector extension (RVV: legend64_vec.sv).
//
// Pipeline:
//   F  issue an instruction address. The page being fetched from is held, translated, in a
//      register (fp_*): an address in that page goes out with no lookup in its way. An address
//      in another page spends one cycle in the instruction TLB, which loads the register.
//   D  the fetched word joins a small parcel buffer; one instruction (16 or 32 bits, possibly
//      straddling two words) is taken from it, expanded if compressed, and its successor is
//      predicted: direct jumps, two-bit counters for conditional branches, a return-address
//      stack. A predicted redirect issues the new fetch in the same cycle. D hands the
//      instruction to X through a second register (the skid) when X is not ready, so that
//      whether D takes an instruction depends on registers alone and never on X's progress.
//   X  read registers (one bypass from M), execute, resolve the prediction, take traps and
//      interrupts, translate and issue load/store requests. Everything that can trap or
//      redirect does so here: X is the single commit point. A redirect from X is fetched in
//      the cycle after it: nothing in X reaches the fetch address combinationally.
//   M  load data returns; the integer or floating-point register file is written
//
// Multiply (2 cycles), divide (66), atomics, sequenced floating-point operations and vector
// instructions hold the instruction in X. A hardware page-table walker refills the two 8-entry TLBs through the data
// port. Accessed/dirty bits are not written by hardware: a clear A bit, or a store through a
// clear D bit, raises a page fault. ASIDs are not implemented (satp.ASID reads zero), so every
// satp write and every sfence.vma flushes both TLBs.
//
// Bus protocol, both ports: a request is accepted in a cycle where req && gnt. Read data comes
// back with rvalid one or more cycles later; one read may be outstanding per port. Writes are
// complete once granted. The instruction port reads aligned 32-bit words. The data bus is 64
// bits wide with byte enables; data sits in its natural byte lanes.
//
// Not implemented: PMP, debug mode, performance counters beyond cycle/instret/time. Misaligned loads and stores raise the
// address-misaligned exceptions. wfi is a no-op.

module legend64_tlb #(
    parameter int N = 8,
    parameter logic [25:0] RAM_PPN_HI = 26'h2   // ppn[43:18] of the main memory's gigabyte (ram)
) (
    input  logic        clk,
    input  logic        flush,
    input  logic [26:0] vpn,
    output logic        hit,
    output logic [43:0] ppn,       // already merged with the VPN for superpages
    output logic [4:0]  perm,      // {D, U, X, W, R}
    output logic        ram,       // the page is in main memory (decided when the entry was filled)
    // a second, independent lookup (the second instruction of a pair); tie vpn2 off if unused
    input  logic [26:0] vpn2,
    output logic        hit2,
    output logic [43:0] ppn2,
    output logic [4:0]  perm2,
    input  logic        fill,
    input  logic [26:0] fill_vpn,
    input  logic [43:0] fill_ppn,
    input  logic [1:0]  fill_level,
    input  logic [4:0]  fill_perm
);
  logic [N-1:0]       valid = '0;
  logic [26:0]        e_vpn  [N];
  logic [43:0]        e_ppn  [N];
  logic [1:0]         e_lvl  [N];
  logic [4:0]         e_perm [N];
  logic [$clog2(N)-1:0] next = '0;

  // Both lookups are flat: every entry is compared at once and the answers are OR-ed together, so
  // the depth does not grow with the number of entries. That needs at most one entry to match,
  // which the fill keeps true by dropping whatever the new entry's page already matches. What a
  // superpage takes from the virtual page number is a mask kept with the entry (e_low).
  logic [N-1:0]  m1, m2, e_ram;
  logic [17:0]   e_low [N];       // bits of the ppn that come from the entry (the rest from the vpn)
  // The entry is handed to the function (its valid bit, page number and level), not its index: a
  // function that reads the module's arrays at an index it is given is built by Vivado 2020.2 as if
  // the index were always 0 (2020.1 builds it as written, and so does every simulator). Every lookup
  // then compared entry 0 only, entries 1..N-1 were removed as unread, and the replacement pointer
  // still went round: one fill in N was kept. Nothing was wrong but the speed -- under 4 KiB pages a
  // page walk, or N of them, for nearly every access (Linux user space seven times slower).
  function automatic logic match(input logic ev, input logic [26:0] ep, input logic [1:0] el, input logic [26:0] v);
    return ev && ep[26:18] == v[26:18] &&
           (el == 2'd2 || ep[17:9] == v[17:9]) &&
           (el != 2'd0 || ep[8:0] == v[8:0]);
  endfunction
  always_comb begin
    logic [17:0] low1, low2, keep1, keep2;
    hit = 1'b0; ppn = '0; perm = '0; ram = 1'b0; low1 = '0; keep1 = '0;
    hit2 = 1'b0; ppn2 = '0; perm2 = '0; low2 = '0; keep2 = '0;
    for (int i = 0; i < N; i++) begin
      m1[i] = match(valid[i], e_vpn[i], e_lvl[i], vpn);
      m2[i] = match(valid[i], e_vpn[i], e_lvl[i], vpn2);
      hit   |= m1[i];
      perm  |= m1[i] ? e_perm[i] : '0;
      ram   |= m1[i] & e_ram[i];
      ppn[43:18] |= m1[i] ? e_ppn[i][43:18] : '0;
      low1  |= m1[i] ? (e_ppn[i][17:0] & e_low[i]) : '0;
      keep1 |= m1[i] ? e_low[i] : '0;
      hit2  |= m2[i];
      perm2 |= m2[i] ? e_perm[i] : '0;
      ppn2[43:18] |= m2[i] ? e_ppn[i][43:18] : '0;
      low2  |= m2[i] ? (e_ppn[i][17:0] & e_low[i]) : '0;
      keep2 |= m2[i] ? e_low[i] : '0;
    end
    ppn[17:0]  = low1 | (vpn[17:0]  & ~keep1);
    ppn2[17:0] = low2 | (vpn2[17:0] & ~keep2);
  end

  // flush is also the reset. It clears the valid bits and the replacement pointer only: what an
  // entry holds is read through its valid bit alone (match() is false without it, and every
  // output is an AND with a match), so the entries' contents need no clear. Clearing them put the
  // flush, which is decided late in the cycle, on the reset pin of every register here (1,288 of
  // them for two TLBs of eight entries).
  always_ff @(posedge clk) begin
    if (flush) begin
      valid <= '0;
      next  <= '0;
    end else if (fill) begin
      for (int i = 0; i < N; i++) if (match(valid[i], e_vpn[i], e_lvl[i], fill_vpn)) valid[i] <= 1'b0;
      valid[next]  <= 1'b1;
      next         <= next + 1'b1;
    end
  end
  // (a fill in the cycle of a flush is dropped, as before: its entry would be invalid anyway)
  always_ff @(posedge clk) begin
    if (fill && !flush) begin
      e_low[next]  <= {fill_level == 2'd2 ? 9'h000 : 9'h1ff, fill_level != 2'd0 ? 9'h000 : 9'h1ff};
      e_ram[next]  <= fill_ppn[43:18] == RAM_PPN_HI;
      e_vpn[next]  <= fill_vpn;
      e_ppn[next]  <= fill_ppn;
      e_lvl[next]  <= fill_level;
      e_perm[next] <= fill_perm;
    end
  end
endmodule

module legend64 #(
    parameter bit          MUL_INREG = 1'b1,   // multiplier operands registered: a multiply takes one more cycle
    parameter logic [63:0] RESET_PC = 64'h0000_0000_8000_0000,
    parameter int unsigned BHT_BITS = 9,
    parameter int          TLB_ENTRIES = 8,     // each of the two TLBs; a power of two
    // Two instructions per cycle (see "dual issue" below). 0: the single-issue core.
    parameter bit          DUAL_ISSUE = 1'b0,
    // With dual issue: a second instruction that reads what the first writes goes with it and
    // is executed one stage later (see "late ALU" below). 0: such pairs go one at a time.
    parameter bit          LATE_ALU   = 1'b1,
    // With dual issue: two loads or stores in the same 64-byte line go together through the one
    // data port (dmem2_*, see "linked access" below). 0: one memory access per pair.
    parameter bit          LINKED_MEM = 1'b1,
    parameter bit          RVV = 1'b1,          // the vector extension
    // Zba, Zbb, Zbs, Zbc, Zicond, Zcb and the scalar cryptography Zbkb, Zbkc, Zbkx, Zknd, Zkne, Zknh
    // (legend64_bm.sv; Zcb in legend64_rvc.sv). They are instructions of the first of a pair only: the
    // quick ones in one cycle beside the ALU, the counts and carry-less multiplies in a multiply's cycles.
    // On by default; 0 builds the core without them.
    parameter bit          BITMANIP = 1'b1,
    // With BITMANIP: 1 makes the quick ones from the operands as they come (one cycle, and their logic beside
    // the ALU's on the way to M: 0.9 ns more than the core has at 100 MHz). 0 makes them from the operand
    // registers too, in two cycles.
    parameter bit          BM_FAST = 1'b0,
    parameter int          VLEN = 128           // bits in a vector register: a power of two, at least 128
) (
    input  logic        clk,
    input  logic        rst_n,

    output logic        imem_req,
    output logic [63:0] imem_addr,
    input  logic        imem_gnt,
    input  logic        imem_rvalid,
    // Single issue: the aligned 32-bit word, in the low half. Dual issue: 64 bits starting at
    // imem_addr (a 16-bit boundary), of which the memory need only provide what lies before the
    // end of the 64-byte line - or, where it says imem_short for the address, before the end of
    // the 8-byte word.
    input  logic [63:0] imem_rdata,
    input  logic        imem_short,   // combinational, for imem_addr; dual issue only

    output logic        dmem_req,
    output logic        dmem_we,
    output logic [63:0] dmem_addr,
    output logic [63:0] dmem_wdata,
    output logic [7:0]  dmem_be,
    input  logic        dmem_gnt,
    input  logic        dmem_rvalid,
    input  logic [63:0] dmem_rdata,
    // Dual issue, linked access: a second load or store in the 64-byte line of dmem_addr, at
    // byte dmem2_off of it, requested with the first (dmem2_req only with dmem_req) and later
    // in program order: a memory that takes it (dmem2_gnt with dmem_gnt; it need not) reads for
    // both before it writes for either, and writes the second over the first. Read data comes
    // with the same dmem_rvalid, which there is if either is a read.
    output logic        dmem2_req,
    output logic        dmem2_we,
    output logic [5:0]  dmem2_off,
    output logic [63:0] dmem2_wdata,
    output logic [7:0]  dmem2_be,
    output logic        dmem2_ram,   // with dmem2_req: the first access is in main memory (0x8000_0000, 1 GiB)
    input  logic        dmem2_gnt,
    input  logic [63:0] dmem2_rdata,

    input  logic        irq_m_ext,
    input  logic        irq_m_timer,
    input  logic        irq_m_soft,
    input  logic        irq_s_ext,
    input  logic [63:0] time_i,       // platform timer (mtime), readable as the time CSR

    // one pulse per retired instruction, in program order
    output logic        tr_valid,
    output logic [63:0] tr_pc,
    output logic [31:0] tr_insn,   // as fetched: 16 significant bits for a compressed instruction
    output logic        tr_wen,    // integer register written
    output logic        tr_fwen,   // floating-point register written
    output logic [4:0]  tr_rd,
    output logic [63:0] tr_wdata,
    // dual issue: a second instruction retired in the same cycle, after the first in program order
    output logic        tr2_valid,
    output logic [63:0] tr2_pc,
    output logic [31:0] tr2_insn,
    output logic        tr2_wen,
    output logic [4:0]  tr2_rd,
    output logic [63:0] tr2_wdata,
    // one pulse per trap taken (exception or interrupt)
    output logic        tr_trap,
    output logic        tr_trap_late,   // an older instruction is still to be reported: this trap follows it
    output logic [63:0] tr_cause,
    output logic [63:0] tr_epc,
    output logic [63:0] tr_tval
);
  localparam logic [1:0] PRV_U = 2'b00, PRV_S = 2'b01, PRV_M = 2'b11;

  // ------------------------------------------------------------------ state
  logic [63:0] f_pc;                 // next parcel to fetch
  logic        f_halt;               // a fetch fault is queued; wait for the redirect
  logic        pend_fetch, pend_kill, pend_fault, pend_skip;
  logic        fp_valid;             // the fetch page: virtual page and what it translates to
  logic [51:0] fp_vpage, fp_ppage;
  localparam int NP = DUAL_ISSUE ? 8 : 4;
  logic [16*NP-1:0] buf_data;        // up to four 16-bit parcels (eight with dual issue)
  logic [NP-1:0]    buf_flt;
  logic [3:0]  buf_cnt;
  logic [2:0]  pend_n;               // dual issue: how many parcels the fetch under way brings
  logic [63:0] buf_pc;               // address of the first parcel in (or next to enter) the buffer

  logic        ir_valid, ir_c;
  logic [1:0]  ir_flt;               // 1: page fault on the first parcel, 2: on the second, 3: a compressed parcel that is no instruction
  logic [31:0] ir, ir_raw;
  logic [63:0] ir_pc, ir_pnpc;
  // the skid: one instruction waiting behind the one in X
  logic        s_valid, s_c;
  logic [1:0]  s_flt;
  logic [31:0] s_ir, s_raw;
  logic [63:0] s_pc, s_pnpc;
  // Dual issue. The instructions between D and X are a queue of up to four: ir (A, the older)
  // and jr (B) are in X, s_* and t_* wait behind them. D adds up to two a cycle while no more
  // than two are held; X takes A, or A and B together, and the rest move up.
  logic        ir_ptk;               // a conditional branch predicted taken
  logic        jr_valid, jr_c, jr_ptk, s_ptk, t_valid, t_c, t_ptk;
  logic [1:0]  jr_flt, t_flt;
  logic [31:0] jr, jr_raw, t_ir, t_raw;
  logic [63:0] jr_pc, jr_pnpc, t_pc, t_pnpc;

  typedef enum logic [2:0] {X_IDLE, X_MUL, X_DIV, X_AMO_WAIT, X_AMO_ST, X_MULA} xstate_e;
  xstate_e x_state;

  logic        m_valid, m_wen, m_fwen, m_load, m_box;
  logic [4:0]  m_rd;
  logic [63:0] m_val, m_pc;
  logic [31:0] m_insn;
  logic [2:0]  m_f3, m_off;

  // the second instruction of a pair in M. m_la, m_ldb: the first, the second is a load;
  // m2_sec: the second's data comes on the linked lane (dmem2_rdata), extracted by m2_f3, m2_off
  logic        m2_valid, m2_wen, m_la, m_ldb, m2_sec;
  logic [2:0]  m2_f3, m2_off;
  logic [4:0]  m2_rd;
  logic [63:0] m2_val, m2_pc;
  logic [31:0] m2_insn;
  // Late ALU: one of the two instructions in M (m_late: the first, m2_late: the second) is
  // still to be executed, there, from l_ir, l_a and l_b. m_lbr: it is a conditional branch,
  // predicted l_ptk; the other way leads to l_alt.
  logic        m_late, m2_late, m_lbr, l_ptk;
  logic [1:0]  l_ctr;
  logic [BHT_BITS-1:0] l_bidx;
  logic [31:0] l_ir;
  logic [63:0] l_a, l_b, l_alt, late_out;
  logic        l_taken, l_mis, x_hold, m2_kill;

  // Dual issue writes two registers a cycle. Each write port has its own memory (regs, regs_b)
  // and a register's value is the exclusive-or of the two: a port writes its data xor-ed with
  // what the other memory holds for that register. Reading is then two memory reads and an xor,
  // with no table of which memory is current in front of them (that table's 32-way multiplexer
  // stood at the head of nearly every long path of the core).
  logic [63:0] regs  [32];
  logic [63:0] regs_b[32];
  logic [63:0] fregs [32];

  // CSR state
  logic [1:0]  priv;
  logic        mstatus_sie, mstatus_mie, mstatus_spie, mstatus_mpie, mstatus_spp, mstatus_mprv,
               mstatus_sum, mstatus_mxr, mstatus_tvm, mstatus_tw, mstatus_tsr;
  logic [1:0]  mstatus_mpp, mstatus_fs;
  logic [63:0] mtvec, mscratch, mepc, mcause, mtval, mcycle, minstret;
  // The count of instructions is kept a cycle behind: what the last cycle retired (inst_d: -1 for
  // one dropped in M, to 2) waits in three flip-flops and is added in the next, so that "done" and
  // "the second goes", which come last in the cycle, do not start a 64-bit carry chain. minstret
  // is the count as software and the testbenches read it.
  logic [63:0]       minstret_r;
  logic signed [2:0] inst_d;
  assign minstret = minstret_r + {{61{inst_d[2]}}, inst_d};
  logic [63:0] stvec, sscratch, sepc, scause, stval;
  logic [15:0] medeleg;
  logic        mideleg_s, mideleg_t, mideleg_e;        // bits 1, 5, 9
  logic        mie_ssie, mie_msie, mie_stie, mie_mtie, mie_seie, mie_meie;
  logic        mip_ssip, mip_stip, mip_seip;
  logic [2:0]  mcounteren, scounteren;
  logic        satp_sv39;
  logic [43:0] satp_ppn;
  logic [4:0]  fflags;
  logic [2:0]  frm;
  // vector state
  localparam int VLW = $clog2(VLEN);
  logic [1:0]     mstatus_vs;
  logic           vill, vxsat;
  logic [7:0]     vtype;
  logic [VLW:0]   vl;
  logic [VLW-1:0] vstart;
  logic [1:0]     vxrm;
  logic        resv_valid;
  logic [63:0] resv_addr;

  // the vector unit
  logic           v_start, v_busy, v_done, v_trap, v_trap_ill, v_xwen, v_fwen, v_set_vl, v_set_vtype, v_new_vill,
                  v_vxsat, v_dirty, v_mem_req, v_mem_we, v_mem_gnt, v_fp_start, v_fp_accept;
  logic [VLW-1:0] v_trap_vstart;
  logic [VLW:0]   v_new_vl;
  logic [7:0]     v_new_vtype, v_mem_be;
  logic [4:0]     v_fflags;
  logic [63:0]    v_xres, v_mem_addr, v_mem_wdata, v_fp_a, v_fp_b, v_fp_c, v_fp_x;
  logic [31:0]    v_fp_insn;
  logic [2:0]     v_fp_rm;

  // ------------------------------------------------------------------ X: decode
  logic [6:0] opcode;
  logic [2:0] f3;
  logic [6:0] f7;
  logic [4:0] rd, rs1, rs2, rs3;
  assign opcode = ir[6:0];
  assign f3 = ir[14:12];
  assign f7 = ir[31:25];
  assign rd = ir[11:7];
  assign rs1 = ir[19:15];
  assign rs2 = ir[24:20];
  assign rs3 = ir[31:27];

  logic op_lui, op_auipc, op_jal, op_jalr, op_branch, op_load, op_store, op_opimm, op_opimm32, op_op,
        op_op32, op_miscmem, op_system, op_amo, op_loadfp, op_storefp, op_fma, op_fp;
  assign op_lui     = opcode == 7'b0110111;
  assign op_auipc   = opcode == 7'b0010111;
  assign op_jal     = opcode == 7'b1101111;
  assign op_jalr    = opcode == 7'b1100111;
  assign op_branch  = opcode == 7'b1100011;
  assign op_load    = opcode == 7'b0000011;
  assign op_store   = opcode == 7'b0100011;
  assign op_opimm   = opcode == 7'b0010011;
  assign op_opimm32 = opcode == 7'b0011011;
  assign op_op      = opcode == 7'b0110011;
  assign op_op32    = opcode == 7'b0111011;
  assign op_miscmem = opcode == 7'b0001111;
  assign op_system  = opcode == 7'b1110011;
  assign op_amo     = opcode == 7'b0101111;
  // the vector unit's loads and stores share these opcodes: the width field tells them apart
  logic vwidth, op_vec, v_ldst, is_v, vs_on;
  assign vwidth     = f3 == 3'b000 || (f3[2] && f3[1:0] != 2'b00);
  assign op_loadfp  = opcode == 7'b0000111 && !vwidth;
  assign op_storefp = opcode == 7'b0100111 && !vwidth;
  assign op_vec     = opcode == 7'b1010111;
  assign v_ldst     = (opcode == 7'b0000111 || opcode == 7'b0100111) && vwidth;
  assign is_v       = op_vec || v_ldst;
  assign vs_on      = RVV && mstatus_vs != 2'b00;
  assign op_fma     = opcode[6:4] == 3'b100 && opcode[1:0] == 2'b11;
  assign op_fp      = opcode == 7'b1010011;

  logic is_muldiv, is_mul, is_div, is_w, is_alu;
  assign is_muldiv = (op_op || op_op32) && f7 == 7'b0000001;
  assign is_mul    = is_muldiv && !f3[2];
  assign is_div    = is_muldiv && f3[2];
  assign is_w      = op_op32 || op_opimm32;
  // the bit-manipulation instructions (BITMANIP): is_bmf made in this cycle, is_bms in a multiply's cycles
  // from the operand registers bm_a and bm_b
  logic        is_bmf, is_bms, bm_fast, bm_slow;
  logic [63:0] bmf_out, bms_out, bm_a, bm_b;
  assign is_bmf    = BITMANIP && bm_fast;
  assign is_bms    = BITMANIP && bm_slow;
  assign is_alu    = ((op_op || op_op32) && !is_muldiv || op_opimm || op_opimm32) && !is_bmf && !is_bms;

  logic is_csr, is_ecall, is_ebreak, is_mret, is_sret, is_wfi, is_sfence, is_lr, is_sc, is_amo_rmw;
  assign is_csr     = op_system && f3[1:0] != 2'b00;
  assign is_ecall   = ir == 32'h0000_0073;
  assign is_ebreak  = ir == 32'h0010_0073;
  assign is_mret    = ir == 32'h3020_0073;
  assign is_sret    = ir == 32'h1020_0073;
  assign is_wfi     = ir == 32'h1050_0073;
  assign is_sfence  = op_system && f3 == 3'b000 && f7 == 7'b0001001 && rd == 5'd0;
  assign is_lr      = op_amo && ir[31:27] == 5'b00010;
  assign is_sc      = op_amo && ir[31:27] == 5'b00011;
  assign is_amo_rmw = op_amo && !is_lr && !is_sc;

  // floating-point classification
  logic fp_any, fp_dest_int, fp_use_frm, fp_seq_legal, fs_on, rm_ok, fp_legal;
  logic [2:0] rm_eff;
  assign fs_on  = mstatus_fs != 2'b00;
  assign rm_eff = f3 == 3'b111 ? frm : f3;
  assign rm_ok  = rm_eff <= 3'd4;
  assign fp_any = op_fma || op_fp;
  assign fp_dest_int = op_fp && (ir[31:27] == 5'b10100 || ir[31:27] == 5'b11000 || ir[31:27] == 5'b11100);
  always_comb begin
    fp_use_frm   = 1'b0;
    fp_seq_legal = 1'b0;
    if (op_fma) begin
      fp_use_frm = 1'b1; fp_seq_legal = !ir[26];
    end else if (op_fp && !ir[26]) begin
      unique case (ir[31:27])
        5'b00000, 5'b00001, 5'b00010, 5'b00011: begin fp_use_frm = 1'b1; fp_seq_legal = 1'b1; end
        5'b01011: begin fp_use_frm = 1'b1; fp_seq_legal = rs2 == 5'd0; end
        5'b00100: fp_seq_legal = f3 <= 3'd2;
        5'b00101: fp_seq_legal = f3 <= 3'd1;
        5'b01000: begin fp_use_frm = 1'b1; fp_seq_legal = rs2 == {4'b0, !ir[25]}; end
        5'b10100: fp_seq_legal = f3 <= 3'd2;
        5'b11000, 5'b11010: begin fp_use_frm = 1'b1; fp_seq_legal = rs2 <= 5'd3; end
        5'b11100: fp_seq_legal = rs2 == 5'd0 && f3 <= 3'd1;
        5'b11110: fp_seq_legal = rs2 == 5'd0 && f3 == 3'd0;
        default: ;
      endcase
    end
  end
  assign fp_legal = fp_seq_legal && fs_on && (!fp_use_frm || rm_ok);

  // ------------------------------------------------------------------ X: operands
  logic [63:0] rs1v, rs2v, fa, fb, fc;
  logic        m_fwd_x, m_fwd_f, x_hazard;
  logic        m2_fwd, m_lda, m_ldb_w, x_hazard_raw;
  logic [63:0] rf_a1, rf_a2, rf_b1, rf_b2;
  assign rf_a1 = DUAL_ISSUE ? regs_b[rs1] ^ regs[rs1] : regs[rs1];
  assign rf_a2 = DUAL_ISSUE ? regs_b[rs2] ^ regs[rs2] : regs[rs2];
  assign m_fwd_x = m_valid && m_wen && !m_la && !m_late;
  assign m_fwd_f = m_valid && m_fwen && !m_load;
  assign m2_fwd  = m2_valid && m2_wen && !m_ldb && !m2_late;
  assign rs1v = rs1 == 5'd0 ? 64'd0 : (m2_fwd && m2_rd == rs1) ? m2_val : (m_fwd_x && m_rd == rs1) ? m_val : rf_a1;
  assign rs2v = rs2 == 5'd0 ? 64'd0 : (m2_fwd && m2_rd == rs2) ? m2_val : (m_fwd_x && m_rd == rs2) ? m_val : rf_a2;
  assign fa = (m_fwd_f && m_rd == rs1) ? m_val : fregs[rs1];
  assign fb = (m_fwd_f && m_rd == rs2) ? m_val : fregs[rs2];
  assign fc = (m_fwd_f && m_rd == rs3) ? m_val : fregs[rs3];
  // a load still in M has no value to bypass: wait for it to reach the register file
  assign m_lda   = m_valid && m_la && (m_wen || m_fwen);
  assign m_ldb_w = m2_valid && m_ldb && m2_wen;
  // nor has an instruction that M's late ALU is executing
  logic a_use1, a_use2, a_use3, m_lw, m2_lw;
  assign a_use1 = !(op_lui || op_auipc || op_jal);
  assign a_use2 = op_op || op_op32 || op_branch || op_store || op_storefp || op_amo || op_fp || op_fma;
  assign a_use3 = op_fma;
  assign m_lw   = m_valid && m_late && m_wen;
  assign m2_lw  = m2_valid && m2_late && m2_wen;
  assign x_hazard_raw = (m_lda && (m_rd == rs1 || m_rd == rs2 || m_rd == rs3)) ||
                        (m_ldb_w && (m2_rd == rs1 || m2_rd == rs2 || m2_rd == rs3)) ||
                        (m_lw && ((a_use1 && m_rd == rs1) || (a_use2 && m_rd == rs2) || (a_use3 && m_rd == rs3))) ||
                        (m2_lw && ((a_use1 && m2_rd == rs1) || (a_use2 && m2_rd == rs2) || (a_use3 && m2_rd == rs3)));

  // ------------------------------------------------------------------ late ALU: who provides an operand
  // (dual issue) An integer register whose newest value is still being made in M: by a load
  // (the data arrives during this cycle) or by the late ALU. Such a value cannot be used in X
  // without putting two operations in one cycle, but it can be registered at the end of the
  // cycle. An ALU operation or a conditional branch that needs one therefore does not wait in
  // X: it goes on to M as a late instruction with its operands registered (l_a, l_b) and is
  // executed there, by the late ALU, one stage later. M holds at most one late instruction.
  // {a load's data on the linked lane, a load's data, the late ALU's result}
  function automatic logic [2:0] m_kind(input logic [4:0] r);
    if (m2_valid && m2_wen && m2_rd == r)    return {m_ldb && m2_sec, m_ldb && !m2_sec, m2_late};
    else if (m_valid && m_wen && m_rd == r)  return {1'b0, m_la, m_late};
    else                                     return 3'b000;
  endfunction
  logic [2:0] a_k1, a_k2;
  logic       a_latable, a_late;
  // Declared ahead of everything that reads them. Vivado takes an identifier used before its
  // declaration as a new implicit wire with no driver (warning Synth 8-6901), where Verilator
  // resolves the name: the second instruction's memory request, its store data and the late
  // branch's mispredict were then dead in hardware while simulation passed.
  logic        legal, m_done;
  logic        b_store, b_msel, b_req;
  logic [63:0] b_rs2v, b_ea, b_paddr;
  logic [7:0]  b_mask;
  assign a_k1 = a_use1 ? m_kind(rs1) : 3'b000;
  assign a_k2 = a_use2 ? m_kind(rs2) : 3'b000;
  assign a_latable = DUAL_ISSUE && LATE_ALU && ir_flt == 2'd0 && legal && (is_alu || op_branch);
  assign a_late    = a_latable && (|a_k1 || |a_k2);
  assign x_hazard  = !a_latable && x_hazard_raw;

  logic [63:0] imm_i, imm_s, imm_b, imm_u, imm_j;
  assign imm_i = {{52{ir[31]}}, ir[31:20]};
  assign imm_s = {{52{ir[31]}}, ir[31:25], ir[11:7]};
  assign imm_b = {{51{ir[31]}}, ir[31], ir[7], ir[30:25], ir[11:8], 1'b0};
  assign imm_u = {{32{ir[31]}}, ir[31:12], 12'b0};
  assign imm_j = {{43{ir[31]}}, ir[31], ir[19:12], ir[20], ir[30:21], 1'b0};

  // ------------------------------------------------------------------ X: integer ALU
  logic        alu_imm, alu_sub, alu_arith;
  logic [63:0] alu_b, alu_add, sh_in, sh_l, sh_r, alu_raw, alu_out;
  logic [5:0]  shamt;
  assign alu_imm   = op_opimm || op_opimm32;
  assign alu_b     = alu_imm ? imm_i : rs2v;
  assign alu_sub   = !alu_imm && ir[30];
  assign alu_arith = ir[30];
  assign alu_add   = alu_sub ? rs1v - rs2v : rs1v + alu_b;
  assign shamt     = is_w ? {1'b0, alu_b[4:0]} : alu_b[5:0];
  assign sh_in     = !is_w ? rs1v : alu_arith ? {{32{rs1v[31]}}, rs1v[31:0]} : {32'b0, rs1v[31:0]};
  assign sh_l      = rs1v << shamt;
  assign sh_r      = 64'($signed({alu_arith & sh_in[63], sh_in}) >>> shamt);
  always_comb begin
    unique case (f3)
      3'b000: alu_raw = alu_add;
      3'b001: alu_raw = sh_l;
      3'b010: alu_raw = {63'b0, $signed(rs1v) < $signed(alu_b)};
      3'b011: alu_raw = {63'b0, rs1v < alu_b};
      3'b100: alu_raw = rs1v ^ alu_b;
      3'b101: alu_raw = sh_r;
      3'b110: alu_raw = rs1v | alu_b;
      default: alu_raw = rs1v & alu_b;
    endcase
  end
  assign alu_out = is_w ? {{32{alu_raw[31]}}, alu_raw[31:0]} : alu_raw;
  generate if (BITMANIP) begin : g_bm
    legend64_bm u_bm (.ir, .a(BM_FAST ? rs1v : bm_a), .b(BM_FAST ? rs2v : bm_b), .fast(bm_fast), .fast_out(bmf_out),
                      .aq(bm_a), .bq(bm_b), .slow(bm_slow), .slow_out(bms_out));
  end else begin : g_nobm
    assign bm_fast = 1'b0; assign bm_slow = 1'b0; assign bmf_out = '0; assign bms_out = '0;
  end endgenerate

  // ------------------------------------------------------------------ X: control flow
  logic br_eq, br_lt, br_ltu, br_taken;
  assign br_eq  = rs1v == rs2v;
  assign br_lt  = $signed(rs1v) < $signed(rs2v);
  assign br_ltu = rs1v < rs2v;
  always_comb begin
    unique case (f3)
      3'b000: br_taken = br_eq;
      3'b001: br_taken = !br_eq;
      3'b100: br_taken = br_lt;
      3'b101: br_taken = !br_lt;
      3'b110: br_taken = br_ltu;
      default: br_taken = !br_ltu;
    endcase
  end
  logic [63:0] pc_next, pc_target, jalr_sum, x_npc;
  assign pc_next   = ir_pc + (ir_c ? 64'd2 : 64'd4);
  assign pc_target = ir_pc + (op_jal ? imm_j : imm_b);
  assign jalr_sum  = rs1v + imm_i;
  assign x_npc = op_jalr ? {jalr_sum[63:1], 1'b0} :
                 (op_jal || (op_branch && br_taken)) ? pc_target :
                 is_mret ? mepc : is_sret ? sepc : pc_next;

  // ------------------------------------------------------------------ X: memory access
  logic [63:0] ea, st_src, amo_data, amo_paddr;
  logic        ea_misaligned;
  assign ea = op_amo ? rs1v : rs1v + ((op_store || op_storefp) ? imm_s : imm_i);
  always_comb begin
    unique case (f3[1:0])
      2'b00: ea_misaligned = 1'b0;
      2'b01: ea_misaligned = ea[0];
      2'b10: ea_misaligned = |ea[1:0];
      default: ea_misaligned = |ea[2:0];
    endcase
  end

  logic [63:0] amo_a, amo_b, amo_new;
  always_comb begin
    amo_a = f3[0] ? amo_data : {{32{amo_data[31]}}, amo_data[31:0]};
    amo_b = f3[0] ? rs2v : {{32{rs2v[31]}}, rs2v[31:0]};
    unique case (ir[31:27])
      5'b00001: amo_new = amo_b;
      5'b00000: amo_new = amo_a + amo_b;
      5'b00100: amo_new = amo_a ^ amo_b;
      5'b01100: amo_new = amo_a & amo_b;
      5'b01000: amo_new = amo_a | amo_b;
      5'b10000: amo_new = $signed(amo_a) < $signed(amo_b) ? amo_a : amo_b;
      5'b10100: amo_new = $signed(amo_a) < $signed(amo_b) ? amo_b : amo_a;
      5'b11000: amo_new = (f3[0] ? amo_a < amo_b : amo_a[31:0] < amo_b[31:0]) ? amo_a : amo_b;
      default:  amo_new = (f3[0] ? amo_a < amo_b : amo_a[31:0] < amo_b[31:0]) ? amo_b : amo_a;
    endcase
  end
  assign st_src = op_storefp ? fb : (x_state == X_AMO_ST) ? amo_new : rs2v;

  logic [7:0] st_mask;
  always_comb begin
    unique case (f3[1:0])
      2'b00: st_mask = 8'h01;
      2'b01: st_mask = 8'h03;
      2'b10: st_mask = 8'h0f;
      default: st_mask = 8'hff;
    endcase
  end

  // ------------------------------------------------------------------ data address translation
  logic [1:0]  eff_priv;
  logic        d_xlate, d_noncanon, dtlb_hit, d_perm_ok, d_is_store, d_u_ok, d_ptw_fault, tlb_flush;
  logic [43:0] dtlb_ppn;
  logic [4:0]  dtlb_perm;
  logic [63:0] d_paddr;
  logic        ptw_fill_d, ptw_fill_i;
  logic [26:0] ptw_vpn;
  logic [43:0] ptw_fill_ppn;
  logic [1:0]  ptw_level;
  logic [4:0]  ptw_fill_perm;

  assign eff_priv   = (mstatus_mprv && priv == PRV_M) ? mstatus_mpp : priv;
  assign d_xlate    = satp_sv39 && eff_priv != PRV_M;
  assign d_noncanon = ea[63:39] != {25{ea[38]}};
  assign d_is_store = op_store || op_storefp || is_sc || is_amo_rmw;
  assign d_u_ok     = eff_priv == PRV_U ? dtlb_perm[3] : (!dtlb_perm[3] || mstatus_sum);
  assign d_perm_ok  = d_u_ok && ((v_busy ? v_mem_we : d_is_store) ? (dtlb_perm[1] && dtlb_perm[4])
                                            : (dtlb_perm[0] || (mstatus_mxr && dtlb_perm[2])));
  assign d_paddr    = d_xlate ? {8'b0, dtlb_ppn, ea[11:0]} : ea;
  // For the linked access: the first access is in main memory. Known without the address
  // itself -- from the TLB entry, or untranslated from the base register (a linked pair's offset
  // does not carry into the page number) -- so the grant of the second does not wait for it.
  logic dtlb_ram;
  assign dmem2_ram  = d_xlate ? dtlb_ram : rs1v[63:30] == 34'h2;

  // The data TLB is looked up with the page of the base register, while the adder runs. That is
  // the page of the address unless the offset carries into it (d_cross: the carry out of the low
  // twelve bits against the offset's sign). When it does, the instruction spends one more cycle
  // in X and the lookup is made with the address's own page, kept in ea_page (d_retry).
  logic        d_cross, d_retry, d_lk_ok;
  logic [26:0] ea_page, d_vpn;
  logic [12:0] ea_low;
  assign ea_low  = {1'b0, rs1v[11:0]} + {1'b0, (op_store || op_storefp) ? imm_s[11:0] : imm_i[11:0]};
  assign d_cross = !op_amo && (ea_low[12] ^ ir[31]);
  assign d_lk_ok = !d_cross || d_retry;
  assign d_vpn   = v_busy ? v_mem_addr[38:12] : d_retry ? ea_page : rs1v[38:12];
  // an access of the vector unit: its address comes from a register of the unit
  logic        v_noncanon, v_plain;
  logic [63:0] v_paddr;
  assign v_noncanon = v_mem_addr[63:39] != {25{v_mem_addr[38]}};
  assign v_paddr    = d_xlate ? {8'b0, dtlb_ppn, v_mem_addr[11:0]} : v_mem_addr;

  logic        b_tlb_hit;
  logic [43:0] b_tlb_ppn;
  logic [4:0]  b_tlb_perm;
  logic [26:0] b_vpn;
  legend64_tlb #(.N(TLB_ENTRIES)) u_dtlb (
      .clk, .flush(tlb_flush), .vpn(d_vpn), .hit(dtlb_hit), .ppn(dtlb_ppn), .perm(dtlb_perm), .ram(dtlb_ram),
      .vpn2(b_vpn), .hit2(b_tlb_hit), .ppn2(b_tlb_ppn), .perm2(b_tlb_perm),
      .fill(ptw_fill_d), .fill_vpn(ptw_vpn), .fill_ppn(ptw_fill_ppn), .fill_level(ptw_level), .fill_perm(ptw_fill_perm)
  );

  // ------------------------------------------------------------------ X: multiply / divide
  logic [127:0] mul_p;
  logic         mul_sa, mul_sb;
  logic signed [129:0] mul_full;
  assign mul_sa = rs1v[63] && (f3[1:0] == 2'b01 || f3[1:0] == 2'b10);
  assign mul_sb = rs2v[63] && f3[1:0] == 2'b01;
  // MUL_INREG: the operands are registered first (X_MULA) and the product is formed from the
  // registers in the next cycle, so the register read and the bypass are not in front of the
  // multiplier. A multiply then takes three cycles in X instead of two.
  logic signed [64:0] mul_a, mul_b;
  // (captured where the multiply starts, in the X state machine below)
  // Each product is an assignment of its own to a 130-bit signed variable, the form the two-cycle
  // multiplier always had. (The slow Linux boot once suspected of this multiplier was the TLB as
  // Vivado 2020.2 built it: see match() in legend64_tlb. The netlist of this multiplier, operand
  // registers inside the DSP blocks, gives the simulated results for random operands of every kind.)
  logic signed [129:0] mul_dir, mul_reg;
  assign mul_dir  = $signed({mul_sa, rs1v}) * $signed({mul_sb, rs2v});
  assign mul_reg  = mul_a * mul_b;
  assign mul_full = MUL_INREG ? mul_reg : mul_dir;

  logic [63:0] div_rem, div_quo, div_den, div_a, div_b, div_result;
  logic [6:0]  div_cnt;
  logic        div_neg_q, div_neg_r, div_signed;
  logic [64:0] div_shift;
  logic [65:0] div_sub;
  assign div_signed = !f3[0];
  assign div_a = !op_op32 ? rs1v : div_signed ? {{32{rs1v[31]}}, rs1v[31:0]} : {32'b0, rs1v[31:0]};
  assign div_b = !op_op32 ? rs2v : div_signed ? {{32{rs2v[31]}}, rs2v[31:0]} : {32'b0, rs2v[31:0]};
  assign div_shift = {div_rem, div_quo[63]};
  assign div_sub = {1'b0, div_shift} - {2'b0, div_den};
  assign div_result = f3[1] ? (div_neg_r ? -div_rem : div_rem) : (div_neg_q ? -div_quo : div_quo);

  // ------------------------------------------------------------------ X: CSRs
  logic [11:0] csr_addr;
  logic [63:0] csr_rdata, csr_wdata, csr_src, mstatus_r, sstatus_r, mip_r, mie_r, mideleg_r, satp_r;
  logic        csr_exists, csr_write, csr_legal;
  assign csr_addr  = ir[31:20];
  assign mstatus_r = {mstatus_fs == 2'b11 || mstatus_vs == 2'b11, 27'b0, 2'b10, 2'b10, 9'b0, mstatus_tsr, mstatus_tw, mstatus_tvm,
                      mstatus_mxr, mstatus_sum, mstatus_mprv, 2'b0, mstatus_fs, mstatus_mpp, mstatus_vs,
                      mstatus_spp, mstatus_mpie, 1'b0, mstatus_spie, 1'b0, mstatus_mie, 1'b0, mstatus_sie, 1'b0};
  assign sstatus_r = mstatus_r & 64'h8000_0003_000d_e722;
  assign mip_r     = {52'b0, irq_m_ext, 1'b0, mip_seip | irq_s_ext, 1'b0, irq_m_timer, 1'b0, mip_stip, 1'b0,
                      irq_m_soft, 1'b0, mip_ssip, 1'b0};
  assign mie_r     = {52'b0, mie_meie, 1'b0, mie_seie, 1'b0, mie_mtie, 1'b0, mie_stie, 1'b0, mie_msie, 1'b0, mie_ssie, 1'b0};
  assign mideleg_r = {54'b0, mideleg_e, 3'b0, mideleg_t, 3'b0, mideleg_s, 1'b0};
  assign satp_r    = {satp_sv39, 3'b0, 16'b0, satp_ppn};
  always_comb begin
    csr_exists = 1'b1;
    csr_rdata  = '0;
    unique case (csr_addr)
      12'h001: begin csr_rdata = {59'b0, fflags};      csr_exists = fs_on; end
      12'h002: begin csr_rdata = {61'b0, frm};         csr_exists = fs_on; end
      12'h003: begin csr_rdata = {56'b0, frm, fflags}; csr_exists = fs_on; end
      12'h008: begin csr_rdata = 64'(vstart);          csr_exists = vs_on; end
      12'h009: begin csr_rdata = {63'b0, vxsat};       csr_exists = vs_on; end
      12'h00a: begin csr_rdata = {62'b0, vxrm};        csr_exists = vs_on; end
      12'h00f: begin csr_rdata = {61'b0, vxrm, vxsat}; csr_exists = vs_on; end
      12'hc20: begin csr_rdata = 64'(vl);              csr_exists = vs_on; end
      12'hc21: begin csr_rdata = {vill, 55'b0, vtype}; csr_exists = vs_on; end
      12'hc22: begin csr_rdata = 64'(VLEN / 8);        csr_exists = vs_on; end
      12'h100: csr_rdata = sstatus_r;
      12'h104: csr_rdata = mie_r & mideleg_r;
      12'h105: csr_rdata = stvec;
      12'h106: csr_rdata = {61'b0, scounteren};
      12'h10a: csr_rdata = '0;                         // senvcfg
      12'h140: csr_rdata = sscratch;
      12'h141: csr_rdata = sepc;
      12'h142: csr_rdata = scause;
      12'h143: csr_rdata = stval;
      12'h144: csr_rdata = mip_r & mideleg_r;
      12'h180: begin csr_rdata = satp_r; csr_exists = !(priv == PRV_S && mstatus_tvm); end
      12'h300: csr_rdata = mstatus_r;
      12'h301: csr_rdata = RVV ? 64'h8000_0000_0034_112d : 64'h8000_0000_0014_112d;   // RV64 ACDFIMSU, V
      12'h302: csr_rdata = {48'b0, medeleg};
      12'h303: csr_rdata = mideleg_r;
      12'h304: csr_rdata = mie_r;
      12'h305: csr_rdata = mtvec;
      12'h306: csr_rdata = {61'b0, mcounteren};
      12'h30a: csr_rdata = '0;                         // menvcfg
      12'h320: csr_rdata = '0;                         // mcountinhibit
      12'h340: csr_rdata = mscratch;
      12'h341: csr_rdata = mepc;
      12'h342: csr_rdata = mcause;
      12'h343: csr_rdata = mtval;
      12'h344: csr_rdata = mip_r;
      12'hb00: csr_rdata = mcycle;
      12'hb02: csr_rdata = minstret;
      12'hc00: begin csr_rdata = mcycle;   csr_exists = priv == PRV_M || (mcounteren[0] && (priv == PRV_S || scounteren[0])); end
      12'hc01: begin csr_rdata = time_i;   csr_exists = priv == PRV_M || (mcounteren[1] && (priv == PRV_S || scounteren[1])); end
      12'hc02: begin csr_rdata = minstret; csr_exists = priv == PRV_M || (mcounteren[2] && (priv == PRV_S || scounteren[2])); end
      12'hf11, 12'hf12, 12'hf13, 12'hf14, 12'hf15: csr_rdata = '0;
      12'h7a0, 12'h7a1, 12'h7a2, 12'h7a3: csr_rdata = '0;   // no debug triggers: tdata1 type reads 0
      default: begin
        // hardware performance counters and their event selectors read as zero
        csr_exists = (csr_addr >= 12'hb03 && csr_addr <= 12'hb1f) || (csr_addr >= 12'h323 && csr_addr <= 12'h33f);
      end
    endcase
  end
  assign csr_src   = f3[2] ? {59'b0, rs1} : rs1v;
  assign csr_write = f3[1:0] == 2'b01 || rs1 != 5'd0;
  assign csr_wdata = f3[1:0] == 2'b01 ? csr_src : f3[1:0] == 2'b10 ? csr_rdata | csr_src : csr_rdata & ~csr_src;
  assign csr_legal = csr_exists && priv >= csr_addr[9:8] && !(csr_write && csr_addr[11:10] == 2'b11);

  // ------------------------------------------------------------------ X: legality

  always_comb begin
    legal = 1'b0;
    if (ir[1:0] == 2'b11) begin
      if (op_lui || op_auipc || op_jal) legal = 1'b1;
      if (op_jalr) legal = f3 == 3'b000;
      if (op_branch) legal = f3[2:1] != 2'b01;
      if (op_load) legal = f3 != 3'b111;
      if (op_store) legal = !f3[2];
      if (op_opimm) legal = f3 == 3'b001 ? ir[31:26] == 6'b0 : f3 == 3'b101 ? (ir[31:26] == 6'b0 || ir[31:26] == 6'b010000) : 1'b1;
      if (op_opimm32) legal = f3 == 3'b000 || (f3 == 3'b001 && f7 == 7'b0) || (f3 == 3'b101 && (f7 == 7'b0 || f7 == 7'b0100000));
      if (op_op) legal = f7 == 7'b0 || f7 == 7'b0000001 || (f7 == 7'b0100000 && (f3 == 3'b000 || f3 == 3'b101));
      if (op_op32) legal = (f7 == 7'b0 && (f3 == 3'b000 || f3 == 3'b001 || f3 == 3'b101)) ||
                           (f7 == 7'b0100000 && (f3 == 3'b000 || f3 == 3'b101)) ||
                           (f7 == 7'b0000001 && (f3 == 3'b000 || f3[2]));
      if (is_bmf || is_bms) legal = 1'b1;
      if (op_miscmem) legal = f3 == 3'b000 || f3 == 3'b001;
      if (op_system) begin
        if (is_csr)         legal = csr_legal;
        else if (is_mret)   legal = priv == PRV_M;
        else if (is_sret)   legal = priv == PRV_M || (priv == PRV_S && !mstatus_tsr);
        else if (is_wfi)    legal = priv == PRV_M || (priv == PRV_S && !mstatus_tw);
        else if (is_sfence) legal = priv == PRV_M || (priv == PRV_S && !mstatus_tvm);
        else                legal = is_ecall || is_ebreak;
      end
      if (op_amo) begin
        legal = f3[2:1] == 2'b01;
        unique case (ir[31:27])
          5'b00010: legal &= rs2 == 5'd0;
          5'b00011, 5'b00001, 5'b00000, 5'b00100, 5'b01100, 5'b01000, 5'b10000, 5'b10100, 5'b11000, 5'b11100: ;
          default: legal = 1'b0;
        endcase
      end
      if (op_loadfp || op_storefp) legal = fs_on && f3[2:1] == 2'b01;
      if (fp_any) legal = fp_legal;
      // the vector unit itself finds what is reserved, and answers with a trap
      if (is_v) legal = vs_on;
    end
  end

  // ------------------------------------------------------------------ FPU
  logic        fpu_start, fpu_busy, fpu_done, x_done;
  logic [63:0] fpu_result;
  logic [4:0]  fpu_flags;
  legend64_fpu u_fpu (
      .clk, .rst_n,
      .start(fpu_start || v_fp_start), .accept(v_busy ? v_fp_accept : x_done), .insn_i(v_busy ? v_fp_insn : ir),
      .a_in(v_busy ? v_fp_a : fa), .b_in(v_busy ? v_fp_b : fb), .c_in(v_busy ? v_fp_c : fc),
      .x_i(v_busy ? v_fp_x : rs1v), .rm_i(v_busy ? v_fp_rm : rm_eff),
      .busy(fpu_busy), .done(fpu_done), .result(fpu_result), .flags(fpu_flags)
  );

  // ------------------------------------------------------------------ vector unit
  logic x_trap_k;
  if (RVV) begin : g_vec
    legend64_vec #(.VLEN(VLEN)) u_vec (
        .clk, .rst_n,
        .start(v_start), .kill(x_trap_k), .accept(x_done), .insn(ir),
        .x1_i(rs1v), .x2_i(rs2v), .f1_i(fa), .fs_on, .frm,
        .vill, .vtype, .vl, .vstart, .vxrm,
        .busy(v_busy), .done(v_done), .trap(v_trap), .trap_ill(v_trap_ill), .trap_vstart(v_trap_vstart),
        .x_wen(v_xwen), .f_wen(v_fwen), .xres(v_xres),
        .set_vl(v_set_vl), .new_vl(v_new_vl), .set_vtype(v_set_vtype), .new_vill(v_new_vill), .new_vtype(v_new_vtype),
        .vxsat_set(v_vxsat), .fflags_set(v_fflags), .dirty(v_dirty),
        .mem_req(v_mem_req), .mem_we(v_mem_we), .mem_addr(v_mem_addr), .mem_wdata(v_mem_wdata), .mem_be(v_mem_be),
        .mem_gnt(v_mem_gnt), .mem_rvalid(dmem_rvalid), .mem_rdata(dmem_rdata), .mem_fault(d_ptw_fault),
        .fp_start(v_fp_start), .fp_accept(v_fp_accept), .fp_insn(v_fp_insn),
        .fp_a(v_fp_a), .fp_b(v_fp_b), .fp_c(v_fp_c), .fp_x(v_fp_x), .fp_rm(v_fp_rm),
        .fp_done(fpu_done), .fp_result(fpu_result), .fp_flags(fpu_flags)
    );
  end else begin : g_novec
    assign {v_busy, v_done, v_trap, v_trap_ill, v_xwen, v_fwen, v_set_vl, v_set_vtype, v_new_vill, v_vxsat, v_dirty,
            v_mem_req, v_mem_we, v_fp_start, v_fp_accept} = '0;
    assign v_trap_vstart = '0; assign v_new_vl = '0; assign v_new_vtype = '0; assign v_mem_be = '0; assign v_fflags = '0;
    assign v_xres = '0; assign v_mem_addr = '0; assign v_mem_wdata = '0;
    assign v_fp_a = '0; assign v_fp_b = '0; assign v_fp_c = '0; assign v_fp_x = '0; assign v_fp_insn = '0; assign v_fp_rm = '0;
  end

  // ------------------------------------------------------------------ X: interrupts and traps
  logic        x_exec, x_first, m_free, irq_take, x_exc, x_trap, x_redirect, trap_to_s;
  logic [63:0] irq_pend, irq_m, irq_s, trap_cause, trap_tval, trap_target;
  logic [3:0]  irq_code;
  assign m_free  = !m_valid || !m_load || dmem_rvalid;
  // While a late branch is in M, what is in X is younger than it and may be on the wrong path.
  // The late branch's comparison is made from registers (l_a, l_b) early in the cycle: if it
  // was mispredicted, X does nothing in this cycle, and the redirect that goes with it (l_mis)
  // empties X at the end of it.
  assign x_hold  = m_valid && m_lbr && (l_taken != l_ptk);
  assign m2_kill = m2_valid && m_late && m_lbr && (l_taken != l_ptk);
  assign x_exec  = ir_valid && !x_hazard && !x_hold;
  assign x_first = x_exec && x_state == X_IDLE && !fpu_busy && !v_busy;   // nothing started yet for this instruction

  assign irq_pend = mip_r & mie_r;
  assign irq_m    = irq_pend & ~mideleg_r;
  assign irq_s    = irq_pend & mideleg_r;
  logic irq_m_en, irq_s_en;
  assign irq_m_en = |irq_m && (priv != PRV_M || mstatus_mie);
  assign irq_s_en = |irq_s && (priv == PRV_U || (priv == PRV_S && mstatus_sie));
  assign irq_take = x_first && (irq_m_en || irq_s_en);
  always_comb begin
    logic [63:0] v;
    v = irq_m_en ? irq_m : irq_s;
    irq_code = v[11] ? 4'd11 : v[3] ? 4'd3 : v[7] ? 4'd7 : v[9] ? 4'd9 : v[1] ? 4'd1 : 4'd5;
  end

  logic x_mem_any, x_mem_use, exc_misaligned, exc_dpf, x_ok;
  assign x_mem_any = op_load || op_store || op_loadfp || op_storefp || op_amo;
  // a store-conditional without a reservation fails without touching memory
  assign x_mem_use = x_mem_any && !(is_sc && !resv_valid);
  assign x_ok      = ir_flt == 2'd0 && legal;
  assign exc_misaligned = x_ok && x_mem_any && ea_misaligned;
  // A data page fault is taken from a register: the cycle that finds one (a non-canonical
  // address, a permission the entry does not give, or a failed walk) sets d_ptw_fault, and the
  // instruction, still in X, traps in the next. So no trap waits for the data TLB.
  logic d_fault_now;
  logic x_macc;   // a scalar instruction is trying a data access
  assign x_macc = x_first && !irq_take && x_ok && x_mem_use && !ea_misaligned;
  assign d_fault_now = d_xlate && !d_ptw_fault &&
                       ((x_macc && (d_noncanon || (d_lk_ok && dtlb_hit && !d_perm_ok))) ||
                        (v_mem_req && (v_noncanon || (dtlb_hit && !d_perm_ok))));
  assign exc_dpf   = x_ok && x_mem_use && !ea_misaligned && d_xlate && d_ptw_fault;
  // the vector unit asks for its traps itself, from a register: an encoding it found reserved, or a
  // page fault in the middle of the instruction
  assign x_exc  = (x_first && !irq_take && (ir_flt != 2'd0 || !legal || is_ecall || is_ebreak || exc_misaligned || exc_dpf)) ||
                  (v_trap && x_exec);
  assign x_trap = irq_take || x_exc;
  logic [63:0] irq_tgt_s, irq_tgt_m;
  assign irq_tgt_s = {stvec[63:2], 2'b00} + (stvec[0] ? {58'b0, irq_code, 2'b00} : 64'd0);
  assign irq_tgt_m = {mtvec[63:2], 2'b00} + (mtvec[0] ? {58'b0, irq_code, 2'b00} : 64'd0);
  assign x_trap_k = x_trap;
  always_comb begin
    trap_tval = '0;
    if (irq_take) begin
      trap_cause = {1'b1, 59'b0, irq_code};
    end else if (ir_flt == 2'd1 || ir_flt == 2'd2) begin
      trap_cause = 64'd12; trap_tval = ir_flt == 2'd2 ? ir_pc + 64'd2 : ir_pc;
    end else if (!legal || ir_flt == 2'd3 || (v_trap && v_trap_ill)) begin
      trap_cause = 64'd2;  trap_tval = {32'b0, ir_raw};
    end else if (is_ecall) begin
      trap_cause = priv == PRV_M ? 64'd11 : priv == PRV_S ? 64'd9 : 64'd8;
    end else if (is_ebreak) begin
      trap_cause = 64'd3;  trap_tval = ir_pc;
    end else if (exc_misaligned) begin
      trap_cause = (d_is_store) ? 64'd6 : 64'd4;  trap_tval = ea;
    end else if (v_trap) begin
      trap_cause = v_mem_we ? 64'd15 : 64'd13; trap_tval = v_mem_addr;
    end else begin
      trap_cause = (d_is_store) ? 64'd15 : 64'd13; trap_tval = ea;
    end
    // delegation: interrupts by mideleg (only S-level interrupts can be pending there), exceptions by medeleg
    trap_to_s = priv != PRV_M && (irq_take ? !irq_m_en : medeleg[trap_cause[3:0]]);
    // The target is chosen among sums made from registers alone (the vector of an interrupt comes
    // from what is pending, not from the instruction): no adder stands after "is it a trap".
    if (irq_take)       trap_target = (priv != PRV_M && !irq_m_en) ? irq_tgt_s : irq_tgt_m;
    else if (trap_to_s) trap_target = {stvec[63:2], 2'b00};
    else                trap_target = {mtvec[63:2], 2'b00};
  end

  // ------------------------------------------------------------------ page-table walker
  // The entry read is registered (P_WAIT) and examined in the next cycle (P_CHK), so that the
  // memory's read data ends in a register and not in the TLBs. A walk that was under way when
  // the TLBs were flushed read the old tables: it runs to its end but fills nothing (ptw_stale).
  typedef enum logic [1:0] {P_IDLE, P_REQ, P_WAIT, P_CHK} pstate_e;
  pstate_e     ptw_state;
  logic        ptw_stale;
  logic [63:0] pte_q;
  logic        ptw_for_i, ptw_kill, ptw_busy, ptw_start_d, ptw_start_i, iptw_want;
  logic [43:0] ptw_a;
  logic [63:0] pte;
  logic        pte_bad, pte_leaf, pte_fault, iptw_fault;
  logic [26:0] iptw_fault_vpn, fetch_vpn;
  assign ptw_busy = ptw_state != P_IDLE;
  assign pte      = pte_q;
  assign pte_leaf = pte[1] || pte[3];
  assign pte_bad  = !pte[0] || (!pte[1] && pte[2]) || pte[63:54] != '0;
  always_comb begin
    pte_fault = pte_bad;
    if (!pte_bad && pte_leaf) begin
      // misaligned superpage, or accessed bit clear (hardware does not set it)
      if ((ptw_level == 2'd2 && pte[27:10] != '0) || (ptw_level == 2'd1 && pte[18:10] != '0) || !pte[6]) pte_fault = 1'b1;
    end else if (!pte_bad && ptw_level == 2'd0) pte_fault = 1'b1;
  end
  assign ptw_fill_ppn  = pte[53:10];
  assign ptw_fill_perm = {pte[7], pte[4], pte[3], pte[2], pte[1]};
  assign ptw_fill_d    = ptw_state == P_CHK && !ptw_stale && !pte_fault && pte_leaf && !ptw_for_i;
  assign ptw_fill_i    = ptw_state == P_CHK && !ptw_stale && !pte_fault && pte_leaf && ptw_for_i;

  // ------------------------------------------------------------------ X: sequencing
  logic x_rd_want, x_wr_want, x_rd_req, x_wr_req, sc_ok, x_plain, x_xlate_ok;
  assign x_xlate_ok = !d_xlate || (d_lk_ok && dtlb_hit && d_perm_ok && !d_noncanon);
  assign x_plain    = x_first && !x_trap && m_free && !ptw_busy && x_xlate_ok;
  // The reservation is kept and compared as a virtual address, so that the comparison does not
  // wait for the translation. Every trap and privilege return clears it, so the mapping cannot
  // change under it; the same memory through another virtual address fails, which is allowed.
  assign sc_ok      = resv_valid && resv_addr == rs1v;   // sc and lr have no offset: the address is the register (not the sum, whose carry chain this would add to every store's path)
  assign x_rd_want  = op_load || op_loadfp || is_lr || is_amo_rmw;
  assign x_wr_want  = op_store || op_storefp || (is_sc && sc_ok);
  assign v_plain    = v_mem_req && m_free && !ptw_busy && !d_ptw_fault &&
                      (!d_xlate || (dtlb_hit && d_perm_ok && !v_noncanon));
  assign v_mem_gnt  = v_plain && dmem_gnt;
  assign x_rd_req   = (x_plain && x_rd_want) || (v_plain && !v_mem_we);
  assign x_wr_req   = (x_plain && x_wr_want) || (x_state == X_AMO_ST && m_free && !ptw_busy) || (v_plain && v_mem_we);

  // a data access that misses the TLB starts a walk; the instruction then retries
  assign ptw_start_d = d_xlate && !dtlb_hit && !d_ptw_fault && m_free && !ptw_busy &&
                       ((x_macc && !d_noncanon && d_lk_ok) || (v_mem_req && !v_noncanon));
  // no walk for the fetch while the vector unit runs: a read of its own may be outstanding
  assign ptw_start_i = iptw_want && !ptw_start_d && !ptw_busy && m_free && x_state == X_IDLE && !v_busy &&
                       !(x_rd_req || x_wr_req || b_req);

  assign dmem_req   = ptw_state == P_REQ || x_rd_req || x_wr_req || b_req;
  assign dmem_we    = ptw_state != P_REQ && (x_wr_req || (b_req && b_store));
  assign dmem_addr  = ptw_state == P_REQ ? {8'b0, ptw_a, ptw_level == 2'd2 ? ptw_vpn[26:18] : ptw_level == 2'd1 ? ptw_vpn[17:9] : ptw_vpn[8:0], 3'b000}
                    : b_msel ? b_paddr
                    : x_state == X_AMO_ST ? amo_paddr : v_busy ? v_paddr : d_paddr;
  assign dmem_wdata = b_msel ? b_rs2v << {b_ea[2:0], 3'b000} : v_busy ? v_mem_wdata : st_src << {ea[2:0], 3'b000};
  assign dmem_be    = !dmem_we ? 8'h00 : b_msel ? b_mask << b_ea[2:0] : v_busy ? v_mem_be : st_mask << ea[2:0];

  logic x_single, x_refetch;
  assign x_single  = op_lui || op_auipc || op_jal || op_jalr || op_branch || is_alu || (BM_FAST && is_bmf) || op_miscmem || op_system;
  assign fpu_start = x_exec && x_state == X_IDLE && !x_trap && fp_any && x_ok;
  assign v_start   = x_exec && x_state == X_IDLE && !x_trap && is_v && x_ok && !fpu_busy;
  // x_done in two halves. Only an instruction that does not use the data port can redirect or
  // change how code is fetched, so the redirect is built from the half (x_done_nm) that does
  // not wait for the data port's grant.
  logic x_go, x_done_nm, x_done_m;
  assign x_go = x_exec && m_free && !x_trap;
  always_comb begin
    x_done_nm = 1'b0;
    x_done_m  = 1'b0;
    unique case (x_state)
      X_IDLE: begin
        if (fp_any) x_done_nm = fpu_start && fpu_done;
        else if (is_v) x_done_nm = v_done;
        else if (fpu_busy) ;
        else if (x_single) x_done_nm = 1'b1;
        else if (is_sc && !sc_ok) x_done_m = !resv_valid || (x_plain);   // fails: needs no bus cycle
        else if (x_rd_want && !is_amo_rmw) x_done_m = x_rd_req && dmem_gnt;
        else if (x_wr_want) x_done_m = x_wr_req && dmem_gnt;
      end
      X_MUL: x_done_nm = 1'b1;
      X_DIV: x_done_nm = div_cnt == 0;
      X_AMO_ST: x_done_m = x_wr_req && dmem_gnt;
      default: ;
    endcase
    x_done_nm = x_done_nm && x_go && !x_mem_any;
    x_done_m  = x_done_m  && x_go && x_mem_any;
    x_done    = x_done_nm || x_done_m;
  end
  // Refetch what follows whenever the instruction may have changed how code is fetched:
  // fence.i, sfence.vma, any CSR access, and the privilege returns. Plain fence (which
  // includes the pause hint) is a no-op.
  assign x_refetch  = (op_miscmem && f3[0]) || is_sfence || is_csr || is_mret || is_sret;
  // a late branch (a_late) resolves in M, not here
  // Mispredicted, without comparing addresses where the kind of instruction settles it: a branch
  // went the other way than predicted (its predicted address is its own target or the next
  // instruction, made in D from the same bits); only jalr has a computed target to compare. A
  // jal's prediction is its target, and nothing else changes the flow but the refetch cases.
  logic x_misp, x_redir_b;
  assign x_misp     = op_jalr ? x_npc != ir_pnpc : op_branch ? br_taken != ir_ptk : 1'b0;
  assign x_redirect = x_trap || (x_done_nm && !a_late && (x_misp || x_refetch));
  // for the second instruction of a pair (never behind a jalr: pair_static)
  assign x_redir_b  = x_trap || (x_done_nm && !a_late && ((op_branch && br_taken != ir_ptk) || x_refetch));
`ifndef SYNTHESIS
  // (A conditional branch to the instruction that follows it is predicted taken or not with the
  // same address; when the direction is wrong the redirect goes to that same address, which is
  // harmless and not reported.)
  always @(posedge clk) if (rst_n && x_done_nm && !a_late && !x_trap && !x_refetch && (x_npc != ir_pnpc) != x_misp &&
                            !(op_branch && x_misp && x_npc == ir_pnpc)) begin
    $display("REDIRECT MISMATCH pc=%h ir=%h npc=%h pnpc=%h ptk=%b", ir_pc, ir, x_npc, ir_pnpc, ir_ptk);
    $stop;
  end
`endif
  // The late branch in M resolves as it leaves. Mispredicted, it takes everything younger with
  // it: the fetch is redirected to l_alt, and X has been held in this cycle (x_hold).
  // (It is the youngest instruction in M: nothing is paired behind a late branch.)
  assign late_out = alu_fn(l_ir, l_a, l_b);
  assign l_taken  = br_fn(l_ir[14:12], l_a, l_b);
  assign l_mis    = m_done && m_lbr && (l_taken != l_ptk);
  // sfence.vma or a write to satp completes. Both are system instructions: single-cycle, no
  // memory access, not floating point, so for them x_done_nm is x_go in the idle state with the
  // FPU idle. Written out so, the flush does not wait for the FPU's done (which comes late from
  // its operand registers) through x_done_nm.
  logic x_flush_insn;
  assign x_flush_insn = is_sfence || (is_csr && csr_write && csr_addr == 12'h180);
  assign tlb_flush  = !rst_n || (x_go && x_state == X_IDLE && !fpu_busy && x_flush_insn);
`ifndef SYNTHESIS
  always @(posedge clk) if (rst_n && tlb_flush != (x_done_nm && x_flush_insn)) begin
    $display("TLB FLUSH MISMATCH pc=%h ir=%h", ir_pc, ir);
    $stop;
  end
`endif

  // ------------------------------------------------------------------ X: the second instruction of a pair
  // (dual issue) B, in jr, completes in the same cycle as A when the two are independent and B
  // is simple; otherwise A completes alone and B moves up into ir, where anything unusual about
  // it (a trap, a page-table walk, a mispredicted branch, a multi-cycle operation) happens as
  // for any single instruction. B never traps and never redirects from jr, so traps stay precise.
  //
  // A may be: lui, auipc, an ALU operation, a multiply, jal, jalr, a conditional branch, an
  // integer load or store. B may be: lui, auipc, an ALU operation, jal, a conditional branch, an
  // integer load or store. Not together: two memory accesses; two conditional branches (one
  // write to the history table); a memory access in B behind jalr in A (the data port's request
  // would wait for the comparison of A's target). B must not read what A writes (but see the
  // late ALU), its prediction must have been right, and its translation must be in the TLB.
  function automatic logic [63:0] alu_fn(input logic [31:0] i, input logic [63:0] a, input logic [63:0] r2);
    logic        imm, w, arith;
    logic [63:0] b, add, sh_in, sh_l, sh_r, raw;
    logic [5:0]  sa;
    imm   = i[6:0] == 7'b0010011 || i[6:0] == 7'b0011011;
    w     = i[6:0] == 7'b0111011 || i[6:0] == 7'b0011011;
    b     = imm ? {{52{i[31]}}, i[31:20]} : r2;
    arith = i[30];
    add   = (!imm && i[30]) ? a - r2 : a + b;
    sa    = w ? {1'b0, b[4:0]} : b[5:0];
    sh_in = !w ? a : arith ? {{32{a[31]}}, a[31:0]} : {32'b0, a[31:0]};
    sh_l  = a << sa;
    sh_r  = 64'($signed({arith & sh_in[63], sh_in}) >>> sa);
    unique case (i[14:12])
      3'b000: raw = add;
      3'b001: raw = sh_l;
      3'b010: raw = {63'b0, $signed(a) < $signed(b)};
      3'b011: raw = {63'b0, a < b};
      3'b100: raw = a ^ b;
      3'b101: raw = sh_r;
      3'b110: raw = a | b;
      default: raw = a & b;
    endcase
    return w ? {{32{raw[31]}}, raw[31:0]} : raw;
  endfunction
  function automatic logic br_fn(input logic [2:0] f, input logic [63:0] a, input logic [63:0] b);
    unique case (f)
      3'b000: return a == b;
      3'b001: return a != b;
      3'b100: return $signed(a) < $signed(b);
      3'b101: return !($signed(a) < $signed(b));
      3'b110: return a < b;
      default: return !(a < b);
    endcase
  endfunction

  logic [6:0] b_opc, b_f7;
  logic [2:0] b_f3;
  logic [4:0] b_rd, b_rs1, b_rs2;
  assign b_opc = jr[6:0];
  assign b_f3  = jr[14:12];
  assign b_f7  = jr[31:25];
  assign b_rd  = jr[11:7];
  assign b_rs1 = jr[19:15];
  assign b_rs2 = jr[24:20];
  logic b_lui, b_auipc, b_jal, b_branch, b_load, b_opimm, b_opimm32, b_op, b_op32;
  assign b_lui     = b_opc == 7'b0110111;
  assign b_auipc   = b_opc == 7'b0010111;
  assign b_jal     = b_opc == 7'b1101111;
  assign b_branch  = b_opc == 7'b1100011;
  assign b_load    = b_opc == 7'b0000011;
  assign b_store   = b_opc == 7'b0100011;
  assign b_opimm   = b_opc == 7'b0010011;
  assign b_opimm32 = b_opc == 7'b0011011;
  assign b_op      = b_opc == 7'b0110011;
  assign b_op32    = b_opc == 7'b0111011;
  // legal, and of a kind B may be (the same conditions as "legality" above for these opcodes,
  // without the multiplies and divides)
  logic b_kind;
  always_comb begin
    b_kind = 1'b0;
    if (jr[1:0] == 2'b11) begin
      if (b_lui || b_auipc || b_jal) b_kind = 1'b1;
      if (b_branch) b_kind = b_f3[2:1] != 2'b01;
      if (b_load) b_kind = b_f3 != 3'b111;
      if (b_store) b_kind = !b_f3[2];
      if (b_opimm) b_kind = b_f3 == 3'b001 ? jr[31:26] == 6'b0 : b_f3 == 3'b101 ? (jr[31:26] == 6'b0 || jr[31:26] == 6'b010000) : 1'b1;
      if (b_opimm32) b_kind = b_f3 == 3'b000 || (b_f3 == 3'b001 && b_f7 == 7'b0) || (b_f3 == 3'b101 && (b_f7 == 7'b0 || b_f7 == 7'b0100000));
      if (b_op) b_kind = b_f7 == 7'b0 || (b_f7 == 7'b0100000 && (b_f3 == 3'b000 || b_f3 == 3'b101));
      if (b_op32) b_kind = (b_f7 == 7'b0 && (b_f3 == 3'b000 || b_f3 == 3'b001 || b_f3 == 3'b101)) ||
                           (b_f7 == 7'b0100000 && (b_f3 == 3'b000 || b_f3 == 3'b101));
    end
  end
  logic b_mem, b_wen, b_use1, b_use2, a_kind, a_ctl, a_mem, b_dep, pair_static, b_link;
  assign b_mem  = b_load || b_store;
  assign b_wen  = b_rd != 5'd0 && !(b_branch || b_store);
  assign b_use1 = !(b_lui || b_auipc || b_jal);
  assign b_use2 = b_op || b_op32 || b_branch || b_store;
  assign a_kind = x_ok && (op_lui || op_auipc || op_jal || op_jalr || op_branch || op_load || op_store || is_alu || is_mul || is_bmf || is_bms);
  assign a_ctl  = op_jal || op_jalr || op_branch;
  assign a_mem  = op_load || op_store;
  // Late ALU. B reads what A writes (dep_a*), or a value still being made in M (b_k*): those
  // exist at the end of this cycle, not during it. If B is an ALU operation or a conditional
  // branch it goes to M all the same, as a late instruction, and is executed there a cycle
  // after A. A's value must exist by then: A is neither a load nor late itself. One late
  // instruction a pair. Behind a late branch in A, B may be anything but a memory access: it
  // sits in M beside the branch, and if the branch was mispredicted it is dropped there
  // (m2_kill) before it has written its register.
  // (declared here, before their first use: Vivado takes an identifier used before its declaration
  // as a new implicit wire, which left dep_a1 and dep_a2 at zero in hardware -- a dependent second
  // instruction then issued beside the first with the old value of its operand, and the board's
  // memory test failed on every word while simulation, which resolves the name, passed)
  logic        x_wen, x_fwen, x_is_load;
  logic       dep_a1, dep_a2, b_latable, b_late;
  logic [2:0] b_k1, b_k2;
  assign dep_a1 = x_wen && b_use1 && rd == b_rs1;
  assign dep_a2 = x_wen && b_use2 && rd == b_rs2;
  assign b_k1   = (b_use1 && !dep_a1) ? m_kind(b_rs1) : 3'b000;
  assign b_k2   = (b_use2 && !dep_a2) ? m_kind(b_rs2) : 3'b000;
  assign b_dep  = dep_a1 || dep_a2;
  assign b_latable = LATE_ALU && (b_opimm || b_opimm32 || b_op || b_op32 || b_branch);
  assign b_late = b_latable && (dep_a1 || dep_a2 || |b_k1 || |b_k2);
  assign pair_static = DUAL_ISSUE && jr_valid && jr_flt == 2'd0 && b_kind && a_kind && !op_jalr &&
                       !(a_mem && b_mem && !b_link) && !(op_jalr && b_mem) && !(op_branch && b_branch && !b_late) &&
                       (!b_dep || (b_latable && !op_load)) &&
                       !(a_late && (b_late || (op_branch && b_mem)));

  // operands: the same bypass as A's
  logic [63:0] b_rs1v, b_imm_i, b_imm_s, b_imm_u, b_val;
  logic        b_hazard, b_taken, b_mis;
  assign rf_b1  = !DUAL_ISSUE ? 64'd0 : regs_b[b_rs1] ^ regs[b_rs1];
  assign rf_b2  = !DUAL_ISSUE ? 64'd0 : regs_b[b_rs2] ^ regs[b_rs2];
  assign b_rs1v = b_rs1 == 5'd0 ? 64'd0 : (m2_fwd && m2_rd == b_rs1) ? m2_val : (m_fwd_x && m_rd == b_rs1) ? m_val : rf_b1;
  assign b_rs2v = b_rs2 == 5'd0 ? 64'd0 : (m2_fwd && m2_rd == b_rs2) ? m2_val : (m_fwd_x && m_rd == b_rs2) ? m_val : rf_b2;
  // an operand still being made in M: B must wait unless it can go late
  assign b_hazard = (|b_k1 || |b_k2) && !b_latable;
  assign b_imm_i = {{52{jr[31]}}, jr[31:20]};
  assign b_imm_s = {{52{jr[31]}}, jr[31:25], jr[11:7]};
  assign b_imm_u = {{32{jr[31]}}, jr[31:12], 12'b0};
  assign b_val   = b_lui ? b_imm_u : b_auipc ? jr_pc + b_imm_u : b_jal ? jr_pc + (jr_c ? 64'd2 : 64'd4)
                 : alu_fn(jr, b_rs1v, b_rs2v);
  // a branch in B was predicted taken or not (jr_ptk); if that was wrong it resolves from ir
  assign b_taken = br_fn(b_f3, b_rs1v, b_rs2v);
  assign b_mis   = b_branch && (b_taken != jr_ptk);
  // where a late branch goes if its prediction was wrong
  logic [63:0] b_alt;
  assign b_alt   = jr_ptk ? jr_pc + (jr_c ? 64'd2 : 64'd4)
                          : jr_pc + {{51{jr[31]}}, jr[31], jr[7], jr[30:25], jr[11:8], 1'b0};

  // B's memory access: its own address adder and its own lookup in the data TLB. No walk, no
  // retry for an offset that carries into the page number, no fault: any of those and B waits.
  logic        b_misal, b_cross, b_noncanon, b_u_ok, b_perm_ok, b_mem_ok, b_go;
  logic [12:0] b_ea_low;

  assign b_ea       = b_rs1v + (b_store ? b_imm_s : b_imm_i);
  assign b_ea_low   = {1'b0, b_rs1v[11:0]} + {1'b0, b_store ? b_imm_s[11:0] : b_imm_i[11:0]};
  assign b_cross    = b_ea_low[12] ^ jr[31];
  assign b_vpn      = b_rs1v[38:12];
  assign b_noncanon = b_ea[63:39] != {25{b_ea[38]}};
  assign b_u_ok     = eff_priv == PRV_U ? b_tlb_perm[3] : (!b_tlb_perm[3] || mstatus_sum);
  assign b_perm_ok  = b_u_ok && (b_store ? (b_tlb_perm[1] && b_tlb_perm[4])
                                         : (b_tlb_perm[0] || (mstatus_mxr && b_tlb_perm[2])));
  assign b_paddr    = d_xlate ? {8'b0, b_tlb_ppn, b_ea[11:0]} : b_ea;
  always_comb begin
    unique case (b_f3[1:0])
      2'b00: begin b_misal = 1'b0;         b_mask = 8'h01; end
      2'b01: begin b_misal = b_ea[0];      b_mask = 8'h03; end
      2'b10: begin b_misal = |b_ea[1:0];   b_mask = 8'h0f; end
      default: begin b_misal = |b_ea[2:0]; b_mask = 8'hff; end
    endcase
  end
  assign b_mem_ok = !b_misal && (!d_xlate || (!b_cross && b_tlb_hit && b_perm_ok && !b_noncanon));
  // The data port carries B's access when A has none. A then completes without the data port
  // (x_done_nm). If A is a conditional branch, B's request waits for A's comparison, against
  // the predicted direction and not the predicted address (a_brmis: one bit more than the
  // comparison itself); jal was predicted right in D; nothing else that A may be redirects.
  logic a_brmis;
  assign a_brmis = op_branch && (a_late || br_taken != ir_ptk);
  assign b_msel = DUAL_ISSUE && jr_valid && b_mem && !x_mem_any && !is_v;   // (the vector unit's accesses are A's)
  assign b_req  = pair_static && b_mem && !a_mem && !b_hazard && b_mem_ok && !ptw_busy && x_done_nm && !a_brmis;

  // Linked access: A and B are both integer loads or stores and B's bytes are in the 64-byte
  // line of A's. Then B's access goes out with A's (dmem2_*), and if the memory takes both, B
  // completes with A. "The same line" is decided without the two full addresses: the same
  // base register, neither offset carrying into the page number (so both are in the base's
  // page, and A's translation is B's), and the same bits 11:6 of the two twelve-bit sums. B is
  // still checked against its own TLB lookup, for its own kind of access. Supported: load+load,
  // load+store, store+store (B's bytes land over A's), and store+load unless both are in the
  // same eight bytes - a load that might read what the store beside it writes goes a cycle later.
  logic b2_req;
  assign b_link = LINKED_MEM && a_mem && b_mem && rs1 == b_rs1 && !d_cross && !b_cross &&
                  ea_low[11:6] == b_ea_low[11:6] && !(op_store && b_load && ea_low[5:3] == b_ea_low[5:3]);
  assign b2_req = pair_static && b_link && !b_hazard && b_mem_ok && (x_rd_req || x_wr_req);
  assign dmem2_req   = b2_req;
  assign dmem2_we    = b_store;
  assign dmem2_off   = b_ea[5:0];
  assign dmem2_wdata = b_rs2v << {b_ea[2:0], 3'b000};
  assign dmem2_be    = b_store ? b_mask << b_ea[2:0] : 8'h00;

  assign b_go   = pair_static && !b_hazard &&
                  (!b_mem ? ((b_late || !b_mis) && x_done && !x_redir_b)
                   : a_mem ? (b2_req && dmem_gnt && dmem2_gnt)
                           : (b_req && dmem_gnt));

  // value and destination handed to M
  logic [63:0] x_val;
  always_comb begin
    x_is_load = op_load || op_loadfp || is_lr;
    x_fwen = (op_loadfp || (fp_any && !fp_dest_int) || (is_v && v_fwen));
    x_wen  = rd != 5'd0 && !x_fwen && !(op_branch || op_store || op_storefp || op_miscmem ||
                                        (op_system && !is_csr) || (is_v && !v_xwen));
    if (x_state == X_MUL && is_bms) x_val = bms_out;
    else if (x_state == X_MUL && is_bmf) x_val = bmf_out;
    else if (x_state == X_MUL)     x_val = op_op32 ? {{32{mul_p[31]}}, mul_p[31:0]} : f3[1:0] == 2'b00 ? mul_p[63:0] : mul_p[127:64];
    else if (x_state == X_DIV)     x_val = op_op32 ? {{32{div_result[31]}}, div_result[31:0]} : div_result;
    else if (x_state == X_AMO_ST)  x_val = amo_a;
    else if (fp_any)               x_val = fpu_result;
    else if (is_v)                 x_val = v_xres;
    else if (is_sc)                x_val = {63'b0, !sc_ok};
    else if (is_csr)               x_val = csr_rdata;
    else if (op_lui)               x_val = imm_u;
    else if (op_auipc)             x_val = ir_pc + imm_u;
    else if (op_jal || op_jalr)    x_val = pc_next;
    else if (is_bmf)               x_val = bmf_out;
    else                           x_val = alu_out;
  end

  // ------------------------------------------------------------------ M: load data
  logic [63:0] ld_shift, ld_data, m_wdata, ld2_shift, ld2_data;
  // the linked lane's load data
  assign ld2_shift = dmem2_rdata >> {m2_off, 3'b000};
  always_comb begin
    unique case (m2_f3)
      3'b000: ld2_data = {{56{ld2_shift[7]}}, ld2_shift[7:0]};
      3'b001: ld2_data = {{48{ld2_shift[15]}}, ld2_shift[15:0]};
      3'b010: ld2_data = {{32{ld2_shift[31]}}, ld2_shift[31:0]};
      3'b100: ld2_data = {56'b0, ld2_shift[7:0]};
      3'b101: ld2_data = {48'b0, ld2_shift[15:0]};
      3'b110: ld2_data = {32'b0, ld2_shift[31:0]};
      default: ld2_data = ld2_shift;
    endcase
  end

  assign ld_shift = dmem_rdata >> {m_off, 3'b000};
  always_comb begin
    unique case (m_f3)
      3'b000: ld_data = {{56{ld_shift[7]}}, ld_shift[7:0]};
      3'b001: ld_data = {{48{ld_shift[15]}}, ld_shift[15:0]};
      3'b010: ld_data = m_box ? {32'hffff_ffff, ld_shift[31:0]} : {{32{ld_shift[31]}}, ld_shift[31:0]};
      3'b100: ld_data = {56'b0, ld_shift[7:0]};
      3'b101: ld_data = {48'b0, ld_shift[15:0]};
      3'b110: ld_data = {32'b0, ld_shift[31:0]};
      default: ld_data = ld_shift;
    endcase
  end
  logic [63:0] m2_wdata;
  logic        m_shadow;
  assign m_wdata  = m_la ? ld_data : m_late ? late_out : m_val;
  assign m2_wdata = m_ldb ? (m2_sec ? ld2_data : ld_data) : m2_late ? late_out : m2_val;
  assign m_done   = m_valid && m_free;
  // both of a pair write the same register: the second one's value is the register's
  assign m_shadow = m2_valid && m2_wen && m2_rd == m_rd;
  assign tr2_valid = m_done && m2_valid && !m2_kill;
  assign tr2_pc    = m2_pc;
  assign tr2_insn  = m2_insn;
  assign tr2_wen   = m2_wen;
  assign tr2_rd    = m2_rd;
  assign tr2_wdata = m2_wdata;

  assign tr_valid = m_done;
  assign tr_pc    = m_pc;
  assign tr_insn  = m_insn;
  assign tr_wen   = m_wen;
  assign tr_fwen  = m_fwen;
  assign tr_rd    = m_rd;
  assign tr_wdata = m_wdata;
  assign tr_trap  = x_trap;
  assign tr_trap_late = m_valid && !m_done;
  assign tr_cause = trap_cause;
  assign tr_epc   = ir_pc;
  assign tr_tval  = trap_tval;

  // ------------------------------------------------------------------ D: parcel buffer, extraction, prediction
  logic        arr_valid, ir_stays, e_c, e_have, e_take, e_rvc_ill, d_redirect;
  logic [31:0] arr_word, e_rvc_x, e_insn, e_raw;
  logic [16*NP-1:0] win_data;
  logic [NP-1:0]    win_flt;
  logic [3:0]  win_cnt;
  // dual issue: the second instruction in the window, and the queue to X
  typedef struct packed {
    logic [31:0] ir, raw;
    logic        c;
    logic [1:0]  flt;
    logic [63:0] pc, pnpc;
    logic        ptk;
  } ent_t;
  ent_t        e_a, e_b;
  ent_t [3:0]  q_nxt;
  logic [3:0]  q_nv;
  logic        e2_take, e_redir;
  logic [2:0]  d_sh;
  logic [63:0] pc_p2, pc_p4, pc_p6, pc_p8;
  logic [1:0]  e_len, e_flt;
  logic [63:0] e_seq, e_tgt, e_pnpc, e_imm_j, e_imm_b;
  logic        e_jal, e_jalr, e_br, e_link_rd, e_link_rs1, e_call, e_ret;
  logic [1:0]  bht [1 << BHT_BITS];
  logic [1:0]  e_ctr;
  logic [63:0] ras [4];

  assign ir_stays  = ir_valid && !x_done && !x_trap;
  // x_redirect is deliberately not a term here: it arrives late, and on a redirect the window
  // is discarded anyway (the buffer count is cleared, and what D took is dropped)
  assign arr_valid = pend_fetch && (pend_fault || imem_rvalid) && !pend_kill;
  assign arr_word  = pend_fault ? 32'h0 : imem_rdata[31:0];
  generate if (!DUAL_ISSUE) begin : g_win1
  always_comb begin
    win_data = buf_data;
    win_flt  = buf_flt;
    win_cnt  = buf_cnt;
    if (arr_valid) begin
      if (pend_skip) begin
        win_data[16*buf_cnt[1:0]+:16] = arr_word[31:16];
        win_flt[buf_cnt[1:0]]         = pend_fault;
        win_cnt = buf_cnt + 3'd1;
      end else begin
        // the fetch was issued only with room for two parcels, so buf_cnt <= 2 here
        win_data[16*buf_cnt[1:0]+:32] = arr_word;
        win_flt[buf_cnt[1:0]+:2]      = {2{pend_fault}};
        win_cnt = buf_cnt + 3'd2;
      end
    end
  end
  assign e2_take = 1'b0;
  assign d_sh    = '0;
  assign e_b     = '0;
  end else begin : g_win2
  logic [63:0] arr_wide;
  assign arr_wide = pend_fault ? 64'h0 : imem_rdata;
  always_comb begin
    win_data = buf_data;
    win_flt  = buf_flt;
    win_cnt  = buf_cnt;
    if (arr_valid) begin
      // The fetch was issued only with room for four parcels, so buf_cnt <= 4 here. All four
      // places are loaded; those past pend_n are not counted, and nothing uses them.
      unique case (buf_cnt[2:0])
        3'd0:    begin win_data[63:0]   = arr_wide; win_flt[3:0] = {4{pend_fault}}; end
        3'd1:    begin win_data[79:16]  = arr_wide; win_flt[4:1] = {4{pend_fault}}; end
        3'd2:    begin win_data[95:32]  = arr_wide; win_flt[5:2] = {4{pend_fault}}; end
        3'd3:    begin win_data[111:48] = arr_wide; win_flt[6:3] = {4{pend_fault}}; end
        default: begin win_data[127:64] = arr_wide; win_flt[7:4] = {4{pend_fault}}; end
      endcase
      win_cnt = buf_cnt + {1'b0, pend_n};
    end
  end
  // The second instruction, B, starts one or two parcels in. D takes it with A unless A is
  // predicted to go elsewhere or B itself would be (a jump, or a branch predicted taken): then
  // B is taken as an A in the next cycle, where the redirect is made. So the redirect, the
  // return-address stack and the address adder stay A's alone.
  logic [31:0] w2, e2_rvc_x;
  logic [1:0]  w2f, e2_ctr;
  logic        e2_rvc_ill, e2_c, e2_fault, e2_have, e2_jump, e2_br;
  logic [3:0]  e2_need;
  assign w2  = e_len == 2'd2 ? win_data[63:32] : win_data[47:16];
  assign w2f = e_len == 2'd2 ? win_flt[3:2] : win_flt[2:1];
  legend64_rvc #(.ZCB(BITMANIP)) u_rvc2 (.c(w2[15:0]), .x(e2_rvc_x), .illegal(e2_rvc_ill));
  assign e2_c     = w2[1:0] != 2'b11;
  assign e2_fault = w2f[0] || (!e2_c && w2f[1]);
  assign e2_need  = {2'b0, e_len} + (e2_c ? 4'd1 : 4'd2);
  assign e2_have  = win_cnt >= e2_need;
  // c.j, c.jr and c.jalr, or jal and jalr
  assign e2_jump  = e2_c ? ((w2[1:0] == 2'b01 && w2[15:13] == 3'b101) ||
                            (w2[1:0] == 2'b10 && w2[15:13] == 3'b100 && w2[6:2] == 5'd0 && w2[11:7] != 5'd0))
                         : (w2[6:0] == 7'b1101111 || w2[6:0] == 7'b1100111);
  assign e2_br    = e2_c ? (w2[1:0] == 2'b01 && w2[15:14] == 2'b11) : w2[6:0] == 7'b1100011;
  assign e2_ctr   = e_len == 2'd2 ? bht[pc_p4[BHT_BITS:1]] : bht[pc_p2[BHT_BITS:1]];
  assign e2_take  = e_take && e_flt == 2'd0 && !e_redir && e2_have && !e2_fault && !e2_jump && !(e2_br && e2_ctr[1]);
  assign d_sh     = !e_take ? 3'd0 : e2_take ? e2_need[2:0] : {1'b0, e_len};
  assign e_b = '{ir: e2_c ? e2_rvc_x : w2, raw: e2_c ? {16'h0, w2[15:0]} : w2, c: e2_c, flt: (e2_c && e2_rvc_ill) ? 2'd3 : 2'd0,
                 pc: e_len == 2'd2 ? pc_p4 : pc_p2,
                 pnpc: e2_need == 4'd2 ? pc_p4 : e2_need == 4'd3 ? pc_p6 : pc_p8, ptk: 1'b0};
  end endgenerate
  assign pc_p2 = buf_pc + 64'd2;
  assign pc_p4 = buf_pc + 64'd4;
  assign pc_p6 = buf_pc + 64'd6;
  assign pc_p8 = buf_pc + 64'd8;

  legend64_rvc #(.ZCB(BITMANIP)) u_rvc (.c(win_data[15:0]), .x(e_rvc_x), .illegal(e_rvc_ill));

  assign e_c    = win_data[1:0] != 2'b11;
  assign e_flt  = win_flt[0] ? 2'd1 : (!e_c && win_flt[1]) ? 2'd2 : 2'd0;
  assign e_len  = (win_flt[0] || e_c) ? 2'd1 : 2'd2;
  assign e_have = win_cnt >= {1'b0, e_len};
  // from registers and the window only: an instruction taken while X keeps its own goes to the
  // skid, and one taken in the cycle of a redirect from X is dropped there
  assign e_take = e_have && !s_valid;
  // A compressed parcel with no expansion is not turned into zeros here: that put the whole of
  // "is it illegal" between the cache and the instruction registers. It travels as fault code 3
  // beside the instruction, and X takes the illegal-instruction trap on the code, as it takes a
  // fetch fault -- nothing in X acts on an instruction whose code is not zero.
  logic [1:0] e_fltq;
  assign e_insn = e_c ? e_rvc_x : win_data[31:0];
  assign e_fltq = (e_flt == 2'd0 && e_c && e_rvc_ill) ? 2'd3 : e_flt;
  assign e_raw  = e_c ? {16'h0, win_data[15:0]} : win_data[31:0];

  // What the prediction needs is decoded from the parcels as fetched, beside the expansion of a
  // compressed instruction and not after it: the kind of jump, whether it links, and its offset.
  logic [15:0] pc16;
  logic [31:0] pc32;
  logic        c_j, c_b, c_jalr;
  assign pc16   = win_data[15:0];
  assign pc32   = win_data[31:0];
  assign c_j    = pc16[1:0] == 2'b01 && pc16[15:13] == 3'b101;
  assign c_b    = pc16[1:0] == 2'b01 && pc16[15:14] == 2'b11;
  assign c_jalr = pc16[1:0] == 2'b10 && pc16[15:13] == 3'b100 && pc16[6:2] == 5'd0 && pc16[11:7] != 5'd0;
  assign e_jal      = e_c ? c_j    : pc32[6:0] == 7'b1101111;
  assign e_jalr     = e_c ? c_jalr : pc32[6:0] == 7'b1100111;
  assign e_br       = e_c ? c_b    : pc32[6:0] == 7'b1100011;
  assign e_link_rd  = e_c ? (c_jalr && pc16[12]) : (pc32[11:7] == 5'd1 || pc32[11:7] == 5'd5);
  assign e_link_rs1 = e_c ? (pc16[11:7] == 5'd1 || pc16[11:7] == 5'd5) : (pc32[19:15] == 5'd1 || pc32[19:15] == 5'd5);
  assign e_call     = (e_jal || e_jalr) && e_link_rd;
  assign e_ret      = e_jalr && e_link_rs1 && !e_link_rd;
  assign e_imm_j    = e_c ? {{53{pc16[12]}}, pc16[8], pc16[10:9], pc16[6], pc16[7], pc16[2], pc16[11], pc16[5:3], 1'b0}
                          : {{43{pc32[31]}}, pc32[31], pc32[19:12], pc32[20], pc32[30:21], 1'b0};
  assign e_imm_b    = e_c ? {{56{pc16[12]}}, pc16[6:5], pc16[2], pc16[11:10], pc16[4:3], 1'b0}
                          : {{51{pc32[31]}}, pc32[31], pc32[7], pc32[30:25], pc32[11:8], 1'b0};
`ifndef SYNTHESIS
  // the same facts from the expanded instruction: the two must agree
  logic        k_jal, k_jalr, k_br, k_lrd, k_lrs1;
  logic [63:0] k_imm_j, k_imm_b;
  logic [31:0] e_insn_z;   // as the check below has always seen it
  assign e_insn_z = (e_c && e_rvc_ill) ? 32'h0 : e_insn;
  assign k_jal   = e_insn_z[6:0] == 7'b1101111;
  assign k_jalr  = e_insn_z[6:0] == 7'b1100111;
  assign k_br    = e_insn_z[6:0] == 7'b1100011;
  assign k_lrd   = e_insn_z[11:7] == 5'd1 || e_insn_z[11:7] == 5'd5;
  assign k_lrs1  = e_insn_z[19:15] == 5'd1 || e_insn_z[19:15] == 5'd5;
  assign k_imm_j = {{43{e_insn_z[31]}}, e_insn_z[31], e_insn_z[19:12], e_insn_z[20], e_insn_z[30:21], 1'b0};
  assign k_imm_b = {{51{e_insn_z[31]}}, e_insn_z[31], e_insn_z[7], e_insn_z[30:25], e_insn_z[11:8], 1'b0};
  always @(posedge clk) if (rst_n && e_have) begin
    if (k_jal != e_jal || k_jalr != e_jalr || k_br != e_br ||
        ((k_jal || k_jalr) && k_lrd) != e_call || (k_jalr && k_lrs1 && !k_lrd) != e_ret ||
        (k_jal && k_imm_j != e_imm_j) || (k_br && k_imm_b != e_imm_b)) begin
      $display("PREDECODE MISMATCH pc=%h raw=%h insn=%h", buf_pc, pc32, e_insn);
      $stop;
    end
  end
`endif
  assign e_seq      = buf_pc + (e_c ? 64'd2 : 64'd4);
  assign e_tgt      = buf_pc + (e_jal ? e_imm_j : e_imm_b);
  assign e_ctr      = bht[buf_pc[BHT_BITS:1]];
  assign e_pnpc     = e_flt != 2'd0 ? e_seq : e_jal ? e_tgt : (e_br && e_ctr[1]) ? e_tgt : e_ret ? ras[0] : e_seq;
  // by what was predicted, not by comparing the addresses: a jump to the next instruction
  // redirects to where the fetch was going anyway
  assign d_redirect = e_take && e_flt == 2'd0 && (e_jal || (e_br && e_ctr[1]) || e_ret);
  assign e_redir    = e_jal || (e_br && e_ctr[1]) || e_ret;
  assign e_a = '{ir: e_insn, raw: e_raw, c: e_c, flt: e_fltq, pc: buf_pc, pnpc: e_pnpc, ptk: e_flt == 2'd0 && e_br && e_ctr[1]};

  // dual issue: the queue [ir, jr, s, t] loses the 0, 1 or 2 instructions X completes from its
  // head and gains what D took (D takes only when no more than two are held, so there is room)
  ent_t [3:0] q_old;
  logic [2:0] q_n, q_k;
  assign q_old[0] = '{ir: ir,   raw: ir_raw, c: ir_c, flt: ir_flt, pc: ir_pc, pnpc: ir_pnpc, ptk: ir_ptk};
  assign q_old[1] = '{ir: jr,   raw: jr_raw, c: jr_c, flt: jr_flt, pc: jr_pc, pnpc: jr_pnpc, ptk: jr_ptk};
  assign q_old[2] = '{ir: s_ir, raw: s_raw,  c: s_c,  flt: s_flt,  pc: s_pc,  pnpc: s_pnpc,  ptk: s_ptk};
  assign q_old[3] = '{ir: t_ir, raw: t_raw,  c: t_c,  flt: t_flt,  pc: t_pc,  pnpc: t_pnpc,  ptk: t_ptk};
  assign q_n = {2'b0, ir_valid} + {2'b0, jr_valid} + {2'b0, s_valid} + {2'b0, t_valid};
  assign q_k = (!ir_valid || ir_stays) ? 3'd0 : b_go ? 3'd2 : 3'd1;
  // The three possible next states (0, 1 or 2 instructions leave) are each made from registers
  // and from what D offers; how many leave (q_k: done, and whether the second goes) arrives last
  // and only chooses among them.
  ent_t [2:0][3:0] q_alt;
  logic [2:0][3:0] q_altv;
  always_comb begin
    for (int k = 0; k < 3; k++) begin
      for (int i = 0; i < 4; i++) begin
        logic [2:0] j;
        j = 3'(i) + 3'(k);
        if (j < q_n)              begin q_altv[k][i] = 1'b1;    q_alt[k][i] = q_old[j[1:0]]; end
        else if (j == q_n)        begin q_altv[k][i] = e_take;  q_alt[k][i] = e_a; end
        else if (j == q_n + 3'd1) begin q_altv[k][i] = e2_take; q_alt[k][i] = e_b; end
        else                      begin q_altv[k][i] = 1'b0;    q_alt[k][i] = e_b; end
      end
    end
    q_nv  = q_k[1] ? q_altv[2] : q_k[0] ? q_altv[1] : q_altv[0];
    q_nxt = q_k[1] ? q_alt[2]  : q_k[0] ? q_alt[1]  : q_alt[0];
  end

  // ------------------------------------------------------------------ F: fetch address and translation
  logic        any_redirect, slot_free, want_fetch, i_xlate, i_noncanon, itlb_hit, i_perm_ok,
               i_fault_now, i_need_walk, fetch_issue, fault_issue, fp_match, fp_load;
  logic [3:0]  cnt_next;
  logic [2:0]  f_n;
  logic        fetch_room;
  logic [63:0] fetch_va, issue_va, fetch_pa;
  logic [43:0] itlb_ppn;
  logic [4:0]  itlb_perm;

  // A redirect from X waits one cycle: its target goes to f_pc and is fetched from there. So the
  // address issued (issue_va) comes from D and F alone, a fetch after a change of privilege or
  // translation state is translated with the new state, and X's late signals end in registers.
  assign any_redirect = x_redirect || l_mis || d_redirect;
  // A redirect from D waits a cycle too: the address issued is f_pc, a register, and the word
  // that has just arrived decides only what is loaded into registers.
  assign issue_va     = f_pc;
  // The address after a fetch, made from registers alone and kept apart: Vivado otherwise folds the choice
  // between it and a redirect's target (fetch_va, which comes late out of X) into the adder, and the whole
  // carry chain then follows the redirect.
  (* keep = "true" *) logic [63:0] f_pc_inc;
  assign f_pc_inc     = DUAL_ISSUE ? {issue_va[63:1], 1'b0} + {60'b0, f_n, 1'b0} : {issue_va[63:2], 2'b00} + 64'd4;
  assign fetch_va     = l_mis ? l_alt : x_redirect ? (x_trap ? trap_target : x_npc) : d_redirect ? e_pnpc : f_pc;
  assign cnt_next     = win_cnt - (e_take ? {1'b0, e_len} : 3'd0);
  assign slot_free    = !pend_fetch || pend_fault || imem_rvalid;
  // Dual issue: room for four parcels more, counted as if D took A alone. Whether B is taken
  // too comes late out of the window, and the fetch request must not wait for it; the cost is
  // an occasional cycle in which a fetch could have gone and did not.
  assign fetch_room   = DUAL_ISSUE ? cnt_next <= 4'd4 : cnt_next <= 4'd2;
  assign want_fetch   = slot_free && fetch_room && !f_halt && !any_redirect;
  // Dual issue: a fetch brings four parcels from its address, or as many as there are before
  // the end of the 64-byte line (of the eight-byte word, where the memory says imem_short).
  assign f_n          = (imem_short || issue_va[5:3] == 3'b111) ? 3'd4 - {1'b0, issue_va[2:1]} : 3'd4;

  assign fetch_vpn  = issue_va[38:12];
  assign i_xlate    = satp_sv39 && priv != PRV_M;
  assign i_noncanon = issue_va[63:39] != {25{issue_va[38]}};
  assign i_perm_ok  = itlb_perm[2] && (priv == PRV_U ? itlb_perm[3] : !itlb_perm[3]);
  assign i_fault_now = i_xlate && (i_noncanon || (itlb_hit && !i_perm_ok) || (iptw_fault && iptw_fault_vpn == fetch_vpn));
  assign i_need_walk = i_xlate && !i_noncanon && !itlb_hit && !(iptw_fault && iptw_fault_vpn == fetch_vpn);
  // The address that goes out is the registered page and the offset. Whether it may go out
  // (fp_match) and the lookup of another page end in registers, not in the memory's address.
  assign fp_match    = fp_valid && issue_va[63:12] == fp_vpage;
  assign fp_load     = want_fetch && !fp_match && !i_fault_now && !i_need_walk;
  assign fetch_pa    = {fp_ppage, issue_va[11:2], DUAL_ISSUE && issue_va[1], 1'b0};

  legend64_tlb #(.N(TLB_ENTRIES)) u_itlb (
      .clk, .flush(tlb_flush), .vpn(fetch_vpn), .hit(itlb_hit), .ppn(itlb_ppn), .perm(itlb_perm), .ram(),
      .vpn2(27'b0), .hit2(), .ppn2(), .perm2(),
      .fill(ptw_fill_i), .fill_vpn(ptw_vpn), .fill_ppn(ptw_fill_ppn), .fill_level(ptw_level), .fill_perm(ptw_fill_perm)
  );

  assign imem_req    = want_fetch && fp_match;
  assign imem_addr   = fetch_pa;
  assign fetch_issue = imem_req && imem_gnt;
  assign fault_issue = want_fetch && !fp_match && i_fault_now;
  assign iptw_want   = want_fetch && !fp_match && i_need_walk;

  // ------------------------------------------------------------------ sequential: memories
  logic [BHT_BITS-1:0] bht_idx;
  assign bht_idx = ir_pc[BHT_BITS:1];

  initial for (int i = 0; i < (1 << BHT_BITS); i++) bht[i] = 2'b01;

  // a two-bit saturating counter per entry
  logic [1:0] bht_cur, bht_next;
  assign bht_cur  = bht[bht_idx];
  assign bht_next = br_taken ? (bht_cur == 2'b11 ? 2'b11 : bht_cur + 2'd1)
                             : (bht_cur == 2'b00 ? 2'b00 : bht_cur - 2'd1);
  // dual issue: a branch in B trains its own entry; only one of a pair is a conditional branch
  logic [BHT_BITS-1:0] bht_idx_b, bht_widx;
  logic [1:0] bht_cur_b, bht_next_b;
  logic       bht_wsel_b;
  assign bht_idx_b  = jr_pc[BHT_BITS:1];
  assign bht_cur_b  = bht[bht_idx_b];
  assign bht_next_b = b_taken ? (bht_cur_b == 2'b11 ? 2'b11 : bht_cur_b + 2'd1)
                              : (bht_cur_b == 2'b00 ? 2'b00 : bht_cur_b - 2'd1);
  assign bht_wsel_b = DUAL_ISSUE && !op_branch;
  // a late branch trains its entry as it leaves M, from the counter it read in X; a branch
  // completing in X in that cycle goes untrained
  logic       bht_wsel_l, bht_we;
  logic [1:0] bht_wd;
  assign bht_wsel_l = m_valid && m_lbr;
  assign bht_widx   = bht_wsel_l ? l_bidx : bht_wsel_b ? bht_idx_b : bht_idx;
  assign bht_we     = bht_wsel_l ? m_done : bht_wsel_b ? (b_go && b_branch && !b_late) : (x_done && op_branch && !a_late);
  assign bht_wd     = bht_wsel_l ? (l_taken ? (l_ctr == 2'b11 ? 2'b11 : l_ctr + 2'd1) : (l_ctr == 2'b00 ? 2'b00 : l_ctr - 2'd1))
                    : bht_wsel_b ? bht_next_b : bht_next;

  // The register files and the branch history table are memories: written a word at a time, read
  // by address, and not reset (a RAM has no reset; software and the predictor's training give
  // them their contents).
  always_ff @(posedge clk) begin
    // (never both to one register in a cycle: m_shadow gives it to the second)
    if (m_done && m_wen && !m_shadow) regs[m_rd] <= DUAL_ISSUE ? m_wdata ^ regs_b[m_rd] : m_wdata;
    if (DUAL_ISSUE && m_done && m2_valid && m2_wen && !m2_kill) regs_b[m2_rd] <= m2_wdata ^ regs[m2_rd];
    if (m_done && m_fwen) fregs[m_rd] <= m_wdata;
    // one write, so that the table is a memory with one write port to every synthesis tool
    if (bht_we) bht[bht_widx] <= bht_wd;
  end
  // the return address stack is four registers
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ras[0] <= '0; ras[1] <= '0; ras[2] <= '0; ras[3] <= '0;
    end else if (e_take && e_flt == 2'd0) begin
      if (e_call) begin
        ras[0] <= e_seq; ras[1] <= ras[0]; ras[2] <= ras[1]; ras[3] <= ras[2];
      end else if (e_ret) begin
        ras[0] <= ras[1]; ras[1] <= ras[2]; ras[2] <= ras[3];
      end
    end
  end

  // The multiplier's product register, in a block of its own without a reset, so that it can be
  // the output register of an FPGA's multiplier block (which has no asynchronous reset). It is
  // read in X_MUL only, after it has been loaded, and the reset net to the multiplier blocks'
  // reset pins was itself a failing path.
  always_ff @(posedge clk) begin
    if (MUL_INREG ? x_state == X_MULA : (x_first && !x_trap && is_mul)) mul_p <= mul_full[127:0];
  end

  // ------------------------------------------------------------------ sequential: pipeline and CSRs
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      f_pc <= RESET_PC; buf_pc <= RESET_PC; buf_cnt <= '0; buf_flt <= '0; f_halt <= 1'b0;
      pend_fetch <= 1'b0; pend_kill <= 1'b0; pend_fault <= 1'b0; pend_skip <= 1'b0;
      ir_valid <= 1'b0; s_valid <= 1'b0;
      jr_valid <= 1'b0; t_valid <= 1'b0; pend_n <= '0;
      ir_ptk <= 1'b0; s_ptk <= 1'b0;
      jr <= '0; jr_raw <= '0; jr_c <= 1'b0; jr_flt <= '0; jr_pc <= '0; jr_pnpc <= '0; jr_ptk <= 1'b0;
      t_ir <= '0; t_raw <= '0; t_c <= 1'b0; t_flt <= '0; t_pc <= '0; t_pnpc <= '0; t_ptk <= 1'b0;
      m_la <= 1'b0; m2_sec <= 1'b0; m2_f3 <= '0; m2_off <= '0;
      m2_valid <= 1'b0; m2_wen <= 1'b0; m_ldb <= 1'b0; m2_rd <= '0; m2_val <= '0; m2_pc <= '0; m2_insn <= '0;
      m_late <= 1'b0; m2_late <= 1'b0; m_lbr <= 1'b0; l_ptk <= 1'b0; l_ctr <= '0; l_bidx <= '0; l_ir <= '0;
      l_a <= '0; l_b <= '0; l_alt <= '0;
      fp_valid <= 1'b0; fp_vpage <= '0; fp_ppage <= '0;
      d_retry <= 1'b0; ea_page <= '0;
      x_state <= X_IDLE;
      m_valid <= 1'b0; m_wen <= 1'b0; m_fwen <= 1'b0; m_load <= 1'b0;
      ptw_state <= P_IDLE; ptw_kill <= 1'b0; ptw_stale <= 1'b0; pte_q <= '0; ptw_for_i <= 1'b0; iptw_fault <= 1'b0; d_ptw_fault <= 1'b0;
      priv <= PRV_M;
      mstatus_sie <= 1'b0; mstatus_mie <= 1'b0; mstatus_spie <= 1'b0; mstatus_mpie <= 1'b0;
      mstatus_spp <= 1'b0; mstatus_mprv <= 1'b0; mstatus_sum <= 1'b0; mstatus_mxr <= 1'b0;
      mstatus_tvm <= 1'b0; mstatus_tw <= 1'b0; mstatus_tsr <= 1'b0;
      mstatus_mpp <= PRV_U; mstatus_fs <= 2'b00;
      mtvec <= '0; mscratch <= '0; mepc <= '0; mcause <= '0; mtval <= '0;
      stvec <= '0; sscratch <= '0; sepc <= '0; scause <= '0; stval <= '0;
      medeleg <= '0; mideleg_s <= 1'b0; mideleg_t <= 1'b0; mideleg_e <= 1'b0;
      mie_ssie <= 1'b0; mie_msie <= 1'b0; mie_stie <= 1'b0; mie_mtie <= 1'b0; mie_seie <= 1'b0; mie_meie <= 1'b0;
      mip_ssip <= 1'b0; mip_stip <= 1'b0; mip_seip <= 1'b0;
      mcycle <= '0; minstret_r <= '0; inst_d <= '0;
      mcounteren <= '0; scounteren <= '0; satp_sv39 <= 1'b0; satp_ppn <= '0;
      fflags <= '0; frm <= '0;
      mstatus_vs <= 2'b00; vill <= 1'b1; vxsat <= 1'b0; vtype <= '0; vl <= '0; vstart <= '0; vxrm <= '0;
      resv_valid <= 1'b0;
      // the data registers of the pipeline, the multiplier, the divider and the page-table
      // walker: nothing reads them before they are loaded, but none is left without a value
      buf_data <= '0;
      ir <= '0; ir_raw <= '0; ir_c <= 1'b0; ir_flt <= '0; ir_pc <= '0; ir_pnpc <= '0;
      s_ir <= '0; s_raw <= '0; s_c <= 1'b0; s_flt <= '0; s_pc <= '0; s_pnpc <= '0;
      m_rd <= '0; m_val <= '0; m_pc <= '0; m_insn <= '0; m_f3 <= '0; m_off <= '0; m_box <= 1'b0;
      amo_data <= '0; amo_paddr <= '0; resv_addr <= '0;
      div_rem <= '0; div_quo <= '0; div_den <= '0; div_cnt <= '0; div_neg_q <= 1'b0; div_neg_r <= 1'b0;
      ptw_vpn <= '0; ptw_level <= '0; ptw_a <= '0; iptw_fault_vpn <= '0;
    end else begin
      // ---- fetch
      if (fetch_issue || fault_issue) begin
        pend_fetch <= 1'b1; pend_kill <= 1'b0; pend_fault <= fault_issue;
        if (DUAL_ISSUE) begin
          pend_n <= f_n;
          f_pc   <= f_pc_inc;
        end else begin
          pend_skip <= issue_va[1];
          f_pc <= f_pc_inc;
        end
      end else begin
        if (pend_fault || imem_rvalid) begin pend_fetch <= 1'b0; pend_kill <= 1'b0; pend_fault <= 1'b0; end
        else if (any_redirect && pend_fetch) pend_kill <= 1'b1;
        f_pc <= fetch_va;
      end
      if (any_redirect) f_halt <= fault_issue;
      else if (fault_issue) f_halt <= 1'b1;
      if (any_redirect || fault_issue) iptw_fault <= 1'b0;

      // ---- fetch page: dropped whenever privilege or translation may have changed
      if (x_trap || (x_done_nm && x_refetch)) fp_valid <= 1'b0;
      else if (fp_load) begin
        fp_valid <= 1'b1;
        fp_vpage <= issue_va[63:12];
        fp_ppage <= i_xlate ? {8'b0, itlb_ppn} : issue_va[63:12];
      end

      // ---- parcel buffer
      if (any_redirect) begin
        buf_cnt <= '0; buf_flt <= '0;
        buf_pc  <= fetch_va;
      end else if (DUAL_ISSUE) begin
        buf_cnt  <= win_cnt - {1'b0, d_sh};
        buf_data <= win_data >> {d_sh, 4'b0};
        buf_flt  <= win_flt >> d_sh;
        if (e_take) buf_pc <= e2_take ? e_b.pnpc : e_len == 2'd2 ? pc_p4 : pc_p2;
      end else begin
        buf_cnt <= cnt_next;
        if (e_take) begin
          buf_data <= e_len == 2'd2 ? {32'b0, win_data[63:32]} : {16'b0, win_data[63:16]};
          buf_flt  <= e_len == 2'd2 ? {2'b0, win_flt[3:2]} : {1'b0, win_flt[3:1]};
          buf_pc   <= buf_pc + (e_len == 2'd2 ? 64'd4 : 64'd2);
        end else begin
          buf_data <= win_data;
          buf_flt  <= win_flt;
        end
      end

      // ---- instruction register
      if (x_redirect || l_mis) begin
        ir_valid <= 1'b0; s_valid <= 1'b0; jr_valid <= 1'b0; t_valid <= 1'b0;
      end else if (DUAL_ISSUE) begin
        {ir_valid, jr_valid, s_valid, t_valid} <= {q_nv[0], q_nv[1], q_nv[2], q_nv[3]};
        ir   <= q_nxt[0].ir; ir_raw <= q_nxt[0].raw; ir_c <= q_nxt[0].c; ir_flt <= q_nxt[0].flt;
        ir_pc <= q_nxt[0].pc; ir_pnpc <= q_nxt[0].pnpc; ir_ptk <= q_nxt[0].ptk;
        jr   <= q_nxt[1].ir; jr_raw <= q_nxt[1].raw; jr_c <= q_nxt[1].c; jr_flt <= q_nxt[1].flt;
        jr_pc <= q_nxt[1].pc; jr_pnpc <= q_nxt[1].pnpc; jr_ptk <= q_nxt[1].ptk;
        s_ir <= q_nxt[2].ir; s_raw <= q_nxt[2].raw; s_c <= q_nxt[2].c; s_flt <= q_nxt[2].flt;
        s_pc <= q_nxt[2].pc; s_pnpc <= q_nxt[2].pnpc; s_ptk <= q_nxt[2].ptk;
        t_ir <= q_nxt[3].ir; t_raw <= q_nxt[3].raw; t_c <= q_nxt[3].c; t_flt <= q_nxt[3].flt;
        t_pc <= q_nxt[3].pc; t_pnpc <= q_nxt[3].pnpc; t_ptk <= q_nxt[3].ptk;
      end else if (!ir_stays) begin
        if (s_valid) begin
          ir_valid <= 1'b1; s_valid <= 1'b0;
          ir <= s_ir; ir_raw <= s_raw; ir_c <= s_c; ir_flt <= s_flt;
          ir_pc <= s_pc; ir_pnpc <= s_pnpc; ir_ptk <= s_ptk;
        end else begin
          ir_valid <= e_take;
          ir <= e_insn; ir_raw <= e_raw; ir_c <= e_c; ir_flt <= e_fltq;
          ir_pc <= buf_pc; ir_pnpc <= e_pnpc; ir_ptk <= e_a.ptk;
        end
      end else if (e_take) begin
        s_valid <= 1'b1;
        s_ir <= e_insn; s_raw <= e_raw; s_c <= e_c; s_flt <= e_fltq;
        s_pc <= buf_pc; s_pnpc <= e_pnpc; s_ptk <= e_a.ptk;
      end

      // ---- page-table walker
      unique case (ptw_state)
        P_IDLE: if (ptw_start_d || ptw_start_i) begin
          ptw_state <= P_REQ;
          ptw_for_i <= !ptw_start_d;
          ptw_kill  <= 1'b0;
          ptw_stale <= 1'b0;
          ptw_vpn   <= !ptw_start_d ? fetch_vpn : v_busy ? v_mem_addr[38:12] : ea[38:12];
          ptw_level <= 2'd2;
          ptw_a     <= satp_ppn;
        end
        P_REQ: if (dmem_gnt) ptw_state <= P_WAIT;
        P_WAIT: if (dmem_rvalid) begin
          pte_q     <= dmem_rdata;
          ptw_state <= P_CHK;
        end
        P_CHK: begin
          if (pte_fault) begin
            ptw_state <= P_IDLE;
            if (!ptw_for_i) begin
              if (!ptw_kill) d_ptw_fault <= 1'b1;
            end
            else if (!ptw_kill && !any_redirect) begin iptw_fault <= 1'b1; iptw_fault_vpn <= ptw_vpn; end
          end else if (pte_leaf) begin
            ptw_state <= P_IDLE;
          end else begin
            ptw_state <= P_REQ;
            ptw_level <= ptw_level - 2'd1;
            ptw_a     <= pte[53:10];
          end
        end
        default: ptw_state <= P_IDLE;
      endcase
      if (any_redirect && ptw_busy && ptw_for_i) ptw_kill <= 1'b1;
      // A walk for data belongs to the instruction in X. If a trap takes that instruction away
      // (an interrupt: nothing else can while it waits for the walk), the walk's failure is not
      // the next instruction's: without this, it became a page fault of the first load or store
      // of the trap handler.
      if (x_trap && ptw_busy && !ptw_for_i) ptw_kill <= 1'b1;
      if (tlb_flush && ptw_busy) ptw_stale <= 1'b1;
      if (d_fault_now) d_ptw_fault <= 1'b1;
      if (x_done || x_trap) d_ptw_fault <= 1'b0;
      ea_page <= ea[38:12];
      d_retry <= x_exec && x_mem_any && d_xlate && d_cross && !(x_done || x_trap);

      // ---- M
      if (m_free) begin
        m_valid <= x_done;
        m_wen   <= x_done && x_wen;
        m_fwen  <= x_done && x_fwen;
        m_load  <= (x_done && x_state == X_IDLE && x_is_load) || (b_go && b_load);
        m_box   <= op_loadfp;
        m_rd    <= rd;
        m_val   <= x_val;
        m_f3    <= b_msel ? b_f3 : f3;
        m_off   <= b_msel ? b_ea[2:0] : ea[2:0];
        m_pc    <= ir_pc;
        m_insn  <= ir_raw;
        m2_valid <= b_go;
        m2_wen   <= b_go && b_wen;
        m_ldb    <= b_go && b_load;
        m_la     <= x_done && x_state == X_IDLE && x_is_load;
        m2_sec   <= a_mem;
        m2_f3    <= b_f3;
        m2_off   <= b_ea[2:0];
        m_late   <= x_done && a_late;
        m2_late  <= b_go && b_late;
        m_lbr    <= (x_done && a_late && op_branch) || (b_go && b_late && b_branch);
        // the late instruction's operands: what is being made in M as it leaves, A's result, or
        // what was read in X
        if (a_late) begin
          l_ir   <= ir;
          l_ptk  <= ir_ptk;
          l_ctr  <= bht_cur;
          l_bidx <= bht_idx;
          l_alt  <= ir_ptk ? pc_next : pc_target;
          l_a    <= a_k1[0] ? late_out : a_k1[2] ? ld2_data : a_k1[1] ? ld_data : rs1v;
          l_b    <= a_k2[0] ? late_out : a_k2[2] ? ld2_data : a_k2[1] ? ld_data : rs2v;
        end else begin
          l_ir   <= jr;
          l_ptk  <= jr_ptk;
          l_ctr  <= bht_cur_b;
          l_bidx <= bht_idx_b;
          l_alt  <= b_alt;
          l_a    <= dep_a1 ? x_val : b_k1[0] ? late_out : b_k1[2] ? ld2_data : b_k1[1] ? ld_data : b_rs1v;
          l_b    <= dep_a2 ? x_val : b_k2[0] ? late_out : b_k2[2] ? ld2_data : b_k2[1] ? ld_data : b_rs2v;
        end
        m2_rd    <= b_rd;
        m2_val   <= b_val;
        m2_pc    <= jr_pc;
        m2_insn  <= jr_raw;
      end

      // ---- X multi-cycle state
      unique case (x_state)
        X_IDLE: if (x_first && !x_trap) begin
          if (is_mul) begin
            x_state <= MUL_INREG ? X_MULA : X_MUL;      // the product is registered below
            mul_a   <= {mul_sa, rs1v};
            mul_b   <= {mul_sb, rs2v};
          end else if (is_bms || (is_bmf && !BM_FAST)) begin
            x_state <= is_bms ? X_MULA : X_MUL;         // the operands in registers, then the result from them
            bm_a    <= rs1v;
            bm_b    <= rs2v;
          end else if (is_div) begin
            x_state   <= X_DIV;
            div_cnt   <= 7'd64;
            div_rem   <= '0;
            div_quo   <= (div_signed && div_a[63]) ? -div_a : div_a;
            div_den   <= (div_signed && div_b[63]) ? -div_b : div_b;
            div_neg_q <= div_signed && (div_a[63] ^ div_b[63]) && div_b != '0;
            div_neg_r <= div_signed && div_a[63];
          end else if (is_amo_rmw && x_rd_req && dmem_gnt) begin
            x_state   <= X_AMO_WAIT;
            amo_paddr <= d_paddr;
          end
        end
        X_MULA: x_state <= X_MUL;
        X_MUL: if (x_done) x_state <= X_IDLE;
        X_DIV: begin
          if (div_cnt == 0) begin
            if (x_done) x_state <= X_IDLE;
          end else begin
            div_cnt <= div_cnt - 7'd1;
            if (!div_sub[65]) begin
              div_rem <= div_sub[63:0]; div_quo <= {div_quo[62:0], 1'b1};
            end else begin
              div_rem <= div_shift[63:0]; div_quo <= {div_quo[62:0], 1'b0};
            end
          end
        end
        X_AMO_WAIT: if (dmem_rvalid) begin
          amo_data <= dmem_rdata >> {ea[2:0], 3'b000};
          x_state  <= X_AMO_ST;
        end
        X_AMO_ST: if (x_done) x_state <= X_IDLE;
        default: x_state <= X_IDLE;
      endcase

      // ---- architectural updates at the commit point
      mcycle <= mcycle + 64'd1;
      minstret_r <= minstret;
      inst_d     <= (m_done && m2_kill) ? -3'sd1    // counted in X, dropped in M; X is held
                  : !x_done ? 3'sd0 : b_go ? 3'sd2 : 3'sd1;
      if (x_done) begin
        if (is_lr) begin resv_valid <= 1'b1; resv_addr <= rs1v; end
        if (is_sc) resv_valid <= 1'b0;
        if (op_loadfp) mstatus_fs <= 2'b11;
      end
      // What follows belongs to instructions that do not use the data port, so it is enabled by
      // the half of "done" that does not wait for the address translation and the grant.
      if (x_done_nm) begin
        if (fp_any) begin
          fflags <= fflags | fpu_flags;
          if (x_fwen || |fpu_flags) mstatus_fs <= 2'b11;
        end
        if (is_v) begin
          vstart <= '0;
          if (v_dirty) mstatus_vs <= 2'b11;
          if (v_set_vl) vl <= v_new_vl;
          if (v_set_vtype) begin vill <= v_new_vill; vtype <= v_new_vtype; end
          if (v_vxsat) vxsat <= 1'b1;
          fflags <= fflags | v_fflags;
          if (v_fwen || |v_fflags) mstatus_fs <= 2'b11;
        end
        if (is_mret) begin
          priv         <= mstatus_mpp;
          mstatus_mie  <= mstatus_mpie;
          mstatus_mpie <= 1'b1;
          mstatus_mpp  <= PRV_U;
          if (mstatus_mpp != PRV_M) mstatus_mprv <= 1'b0;
          resv_valid   <= 1'b0;
        end
        if (is_sret) begin
          priv         <= {1'b0, mstatus_spp};
          mstatus_sie  <= mstatus_spie;
          mstatus_spie <= 1'b1;
          mstatus_spp  <= 1'b0;
          mstatus_mprv <= 1'b0;
          resv_valid   <= 1'b0;
        end
        if (is_csr && csr_write) begin
          unique case (csr_addr)
            12'h001: begin fflags <= csr_wdata[4:0]; mstatus_fs <= 2'b11; end
            12'h002: begin frm <= csr_wdata[2:0]; mstatus_fs <= 2'b11; end
            12'h003: begin fflags <= csr_wdata[4:0]; frm <= csr_wdata[7:5]; mstatus_fs <= 2'b11; end
            12'h008: begin vstart <= csr_wdata[VLW-1:0]; mstatus_vs <= 2'b11; end
            12'h009: begin vxsat <= csr_wdata[0]; mstatus_vs <= 2'b11; end
            12'h00a: begin vxrm <= csr_wdata[1:0]; mstatus_vs <= 2'b11; end
            12'h00f: begin vxsat <= csr_wdata[0]; vxrm <= csr_wdata[2:1]; mstatus_vs <= 2'b11; end
            12'h100, 12'h300: begin
              mstatus_sie  <= csr_wdata[1];
              mstatus_spie <= csr_wdata[5];
              mstatus_spp  <= csr_wdata[8];
              mstatus_fs   <= csr_wdata[14:13];
              if (RVV) mstatus_vs <= csr_wdata[10:9];
              mstatus_sum  <= csr_wdata[18];
              mstatus_mxr  <= csr_wdata[19];
              if (csr_addr == 12'h300) begin
                mstatus_mie  <= csr_wdata[3];
                mstatus_mpie <= csr_wdata[7];
                if (csr_wdata[12:11] != 2'b10) mstatus_mpp <= csr_wdata[12:11];
                mstatus_mprv <= csr_wdata[17];
                mstatus_tvm  <= csr_wdata[20];
                mstatus_tw   <= csr_wdata[21];
                mstatus_tsr  <= csr_wdata[22];
              end
            end
            12'h104: begin
              if (mideleg_s) mie_ssie <= csr_wdata[1];
              if (mideleg_t) mie_stie <= csr_wdata[5];
              if (mideleg_e) mie_seie <= csr_wdata[9];
            end
            12'h105: stvec <= {csr_wdata[63:2], 1'b0, csr_wdata[0]};
            12'h106: scounteren <= csr_wdata[2:0];
            12'h140: sscratch <= csr_wdata;
            12'h141: sepc <= {csr_wdata[63:1], 1'b0};
            12'h142: scause <= csr_wdata;
            12'h143: stval <= csr_wdata;
            12'h144: if (mideleg_s) mip_ssip <= csr_wdata[1];
            12'h180: if (csr_wdata[63:60] == 4'd0 || csr_wdata[63:60] == 4'd8) begin
              satp_sv39 <= csr_wdata[63];
              satp_ppn  <= csr_wdata[43:0];
            end
            12'h302: medeleg <= csr_wdata[15:0] & 16'hb3ff;
            12'h303: begin mideleg_s <= csr_wdata[1]; mideleg_t <= csr_wdata[5]; mideleg_e <= csr_wdata[9]; end
            12'h304: begin
              mie_ssie <= csr_wdata[1]; mie_msie <= csr_wdata[3]; mie_stie <= csr_wdata[5];
              mie_mtie <= csr_wdata[7]; mie_seie <= csr_wdata[9]; mie_meie <= csr_wdata[11];
            end
            12'h305: mtvec <= {csr_wdata[63:2], 1'b0, csr_wdata[0]};
            12'h306: mcounteren <= csr_wdata[2:0];
            12'h340: mscratch <= csr_wdata;
            12'h341: mepc <= {csr_wdata[63:1], 1'b0};
            12'h342: mcause <= csr_wdata;
            12'h343: mtval <= csr_wdata;
            // SEIP reads as the software bit ORed with the interrupt controller's line, but a
            // set or clear must modify the software bit alone: otherwise setting another bit
            // of mip while the line is high would latch SEIP for ever
            12'h344: begin
              mip_ssip <= csr_wdata[1]; mip_stip <= csr_wdata[5];
              mip_seip <= f3[1:0] == 2'b01 ? csr_src[9] : f3[1:0] == 2'b10 ? mip_seip | csr_src[9] : mip_seip & ~csr_src[9];
            end
            12'hb00: mcycle <= csr_wdata;
            12'hb02: begin minstret_r <= csr_wdata; inst_d <= '0; end
            default: ;
          endcase
        end
      end
      if (x_trap) begin
        resv_valid <= 1'b0;
        // a vector load or store that stops at a page fault resumes from the element that failed
        if (v_trap && !v_trap_ill) begin vstart <= v_trap_vstart; mstatus_vs <= 2'b11; end
        if (trap_to_s) begin
          sepc         <= ir_pc;
          scause       <= trap_cause;
          stval        <= trap_tval;
          mstatus_spie <= mstatus_sie;
          mstatus_sie  <= 1'b0;
          mstatus_spp  <= priv[0];
          priv         <= PRV_S;
        end else begin
          mepc         <= ir_pc;
          mcause       <= trap_cause;
          mtval        <= trap_tval;
          mstatus_mpie <= mstatus_mie;
          mstatus_mie  <= 1'b0;
          mstatus_mpp  <= priv;
          priv         <= PRV_M;
        end
      end
    end
  end
endmodule
