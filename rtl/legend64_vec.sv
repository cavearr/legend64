// SPDX-License-Identifier: Apache-2.0
// legend64_vec: the vector extension (V 1.0: Zve64d with VLEN >= 128) for legend64, built for an
// FPGA: a sequenced unit beside the core's execute stage, as the floating-point unit is.
//
// The core holds a vector instruction in X from `start` until `done && accept`. The unit decodes
// it into registers in the start cycle, decides in the next whether it is legal, and then runs
// one of four engines:
//
//   configuration   vsetvli, vsetivli, vsetvl
//   element loop    most instructions: a pipeline R -> X1 -> X2 -> W that takes one element a
//                   cycle through a 64-bit datapath. R reads the operands of one element from
//                   the register file, X1 does the wide operation (add, shift, select, compare),
//                   X2 rounds and saturates, W writes. Multiply (3 cycles), divide (one bit a
//                   cycle), floating point (through the core's FPU, one element at a time),
//                   and loads and stores that are masked, strided, indexed or segmented hold
//                   the element in X1 until they finish.
//                   Add, subtract, the logic operations, minimum and maximum, merge and move,
//                   and the integer compares take the same pipeline a 64-bit word at a time
//                   instead: all the elements in the word at once, with the carries cut at
//                   the element boundaries (`wide`).
//   mask words      mask logic, vcpop, vfirst, vmsbf/vmsif/vmsof: 64 mask bits a cycle
//   byte stream     unit-stride loads (fault-only-first too) and stores without a mask, whole-
//                   register and mask loads and stores: one 64-bit bus word a cycle, realigned through a 15-byte buffer
//                   between the memory's word boundaries and the register file's
//
// The register file is 32 * VLEN/64 words of 64 bits in LUT RAM with byte write enables and
// three asynchronous read ports. Elements that are masked off or past vl are simply not
// written (the undisturbed policy, which is also a legal agnostic one). v0 is kept a second
// time in flip-flops, so that the mask bit of any element is at hand.
//
// Memory goes through the core's data port and translation: the unit presents a virtual
// address, the core answers with a grant, the read data, or a fault flag. A fault ends the
// instruction with vstart at the element that failed (or shortens vl, for fault-only-first).
// Accesses are made in 64-bit bus words whatever their alignment, so the unit raises no
// misaligned exceptions.
//
// Reserved encodings and register-group overlaps raise illegal instruction. Interrupts are
// taken only between instructions.

module legend64_vec #(
    parameter int VLEN = 128          // a power of two, at least 128
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,        // a vector instruction is in the execute stage (level)
    input  logic        kill,         // the core takes a trap: drop the instruction
    input  logic        accept,       // the core takes the result this cycle
    input  logic [31:0] insn,
    input  logic [63:0] x1_i,         // x[rs1]
    input  logic [63:0] x2_i,         // x[rs2]
    input  logic [63:0] f1_i,         // f[rs1]
    input  logic        fs_on,
    input  logic [2:0]  frm,
    input  logic        vill,
    input  logic [7:0]  vtype,        // {vma, vta, vsew[2:0], vlmul[2:0]}
    input  logic [$clog2(VLEN):0]   vl,
    input  logic [$clog2(VLEN)-1:0] vstart,
    input  logic [1:0]  vxrm,

    output logic        busy,
    output logic        done,
    output logic        trap,         // take a trap for this instruction now
    output logic        trap_ill,     // 1: illegal instruction, 0: page fault at mem_addr
    output logic [$clog2(VLEN)-1:0] trap_vstart,
    output logic        x_wen,        // the result goes to x[rd]
    output logic        f_wen,        // the result goes to f[rd]
    output logic [63:0] xres,
    output logic        set_vl,
    output logic [$clog2(VLEN):0] new_vl,
    output logic        set_vtype,
    output logic        new_vill,
    output logic [7:0]  new_vtype,
    output logic        vxsat_set,
    output logic [4:0]  fflags_set,
    output logic        dirty,        // vector state was (or may have been) written

    output logic        mem_req,
    output logic        mem_we,
    output logic [63:0] mem_addr,     // virtual; the first byte of the access
    output logic [63:0] mem_wdata,    // in bus byte lanes
    output logic [7:0]  mem_be,
    input  logic        mem_gnt,
    input  logic        mem_rvalid,
    input  logic [63:0] mem_rdata,
    input  logic        mem_fault,    // the access presented in the last cycle cannot be made

    output logic        fp_start,
    output logic        fp_accept,
    output logic [31:0] fp_insn,      // the scalar instruction that does this element
    output logic [63:0] fp_a, fp_b, fp_c, fp_x,
    output logic [2:0]  fp_rm,
    input  logic        fp_done,
    input  logic [63:0] fp_result,
    input  logic [4:0]  fp_flags
);
  localparam int VLENB = VLEN / 8;
  localparam int LGB   = $clog2(VLENB);   // bytes in a register, as a power of two
  localparam int NW    = VLEN / 64;       // 64-bit words in a register
  localparam int LGW   = LGB - 3;
  localparam int VLW   = LGB + 3;         // element counts and byte positions are [VLW:0]
  localparam int RAW   = 5 + LGW;         // register file address: {register, word}

  // ------------------------------------------------------------------ small functions
  function automatic logic [63:0] ext(input logic [63:0] x, input logic [1:0] e, input logic s);
    unique case (e)
      2'd0:    return {{56{s & x[7]}}, x[7:0]};
      2'd1:    return {{48{s & x[15]}}, x[15:0]};
      2'd2:    return {{32{s & x[31]}}, x[31:0]};
      default: return x;
    endcase
  endfunction

  // n low bits set, n in 0..8
  function automatic logic [7:0] bmask8(input logic [3:0] n);
    logic [8:0] m;
    m = (9'd1 << n) - 9'd1;
    return m[7:0];
  endfunction

  function automatic logic [63:0] bytemask(input logic [3:0] n);
    logic [63:0] r;
    for (int b = 0; b < 8; b++) r[8*b+:8] = {8{4'(b) < n}};
    return r;
  endfunction

  // the byte enables of one element of 2^e bytes
  function automatic logic [7:0] ebe(input logic [1:0] e);
    unique case (e)
      2'd0:    return 8'h01;
      2'd1:    return 8'h03;
      2'd2:    return 8'h0f;
      default: return 8'hff;
    endcase
  endfunction

  // where element i of 2^e bytes of the register group starting at r lives: {register, word, byte}
  function automatic logic [RAW+2:0] eaddr(input logic [4:0] r, input logic [VLW:0] i, input logic [1:0] e);
    logic [VLW+3:0] off;
    off = {3'b0, i} << e;
    return {r + 5'(off[VLW-1:LGB]), off[LGB-1:0]};
  endfunction

  // bits [64w, 64w+64) of the mask with bits 0..n-1 set
  function automatic logic [63:0] lowword(input logic [VLW:0] n, input int w);
    logic [63:0] r;
    if (int'(n[VLW:6]) > w) r = '1;
    else if (int'(n[VLW:6]) == w) r = (64'd1 << n[5:0]) - 64'd1;
    else r = '0;
    return r;
  endfunction

  // single to double, exactly; a signalling NaN stays one
  function automatic logic [63:0] s2d(input logic [31:0] f);
    logic [22:0] m, mn;
    int          lz;
    m  = f[22:0];
    lz = 0;
    for (int i = 0; i <= 22; i++) if (m[i]) lz = 22 - i;
    mn = m << (lz + 1);
    if (f[30:23] == 8'hff) return {f[31], 11'h7ff, m, 29'b0};
    if (f[30:23] == 8'h00) return m == '0 ? {f[31], 63'b0} : {f[31], 11'(896 - lz), mn, 29'b0};
    return {f[31], 11'(int'(f[30:23]) + 896), m, 29'b0};
  endfunction

  // The tables of the reciprocal and reciprocal square-root estimates (vfrec7, vfrsqrt7), entry
  // 0 first.
  localparam logic [895:0] RSQRT7_TBL = {
      7'd52, 7'd51, 7'd50, 7'd48, 7'd47, 7'd46, 7'd44, 7'd43, 7'd42, 7'd41, 7'd40, 7'd39, 7'd38, 7'd36, 7'd35, 7'd34,
      7'd33, 7'd32, 7'd31, 7'd30, 7'd30, 7'd29, 7'd28, 7'd27, 7'd26, 7'd25, 7'd24, 7'd23, 7'd23, 7'd22, 7'd21, 7'd20,
      7'd19, 7'd19, 7'd18, 7'd17, 7'd16, 7'd16, 7'd15, 7'd14, 7'd14, 7'd13, 7'd12, 7'd12, 7'd11, 7'd10, 7'd10, 7'd9,
      7'd9, 7'd8, 7'd7, 7'd7, 7'd6, 7'd6, 7'd5, 7'd4, 7'd4, 7'd3, 7'd3, 7'd2, 7'd2, 7'd1, 7'd1, 7'd0,
      7'd127, 7'd125, 7'd123, 7'd121, 7'd119, 7'd118, 7'd116, 7'd114, 7'd113, 7'd111, 7'd109, 7'd108, 7'd106, 7'd105, 7'd103, 7'd102,
      7'd100, 7'd99, 7'd97, 7'd96, 7'd95, 7'd93, 7'd92, 7'd91, 7'd90, 7'd88, 7'd87, 7'd86, 7'd85, 7'd84, 7'd83, 7'd82,
      7'd80, 7'd79, 7'd78, 7'd77, 7'd76, 7'd75, 7'd74, 7'd73, 7'd72, 7'd71, 7'd70, 7'd70, 7'd69, 7'd68, 7'd67, 7'd66,
      7'd65, 7'd64, 7'd63, 7'd63, 7'd62, 7'd61, 7'd60, 7'd59, 7'd59, 7'd58, 7'd57, 7'd56, 7'd56, 7'd55, 7'd54, 7'd53
  };
  localparam logic [895:0] REC7_TBL = {
      7'd127, 7'd125, 7'd123, 7'd121, 7'd119, 7'd117, 7'd116, 7'd114, 7'd112, 7'd110, 7'd109, 7'd107, 7'd105, 7'd104, 7'd102, 7'd100,
      7'd99, 7'd97, 7'd96, 7'd94, 7'd93, 7'd91, 7'd90, 7'd88, 7'd87, 7'd85, 7'd84, 7'd83, 7'd81, 7'd80, 7'd79, 7'd77,
      7'd76, 7'd75, 7'd74, 7'd72, 7'd71, 7'd70, 7'd69, 7'd68, 7'd66, 7'd65, 7'd64, 7'd63, 7'd62, 7'd61, 7'd60, 7'd59,
      7'd58, 7'd57, 7'd56, 7'd55, 7'd54, 7'd53, 7'd52, 7'd51, 7'd50, 7'd49, 7'd48, 7'd47, 7'd46, 7'd45, 7'd44, 7'd43,
      7'd42, 7'd41, 7'd40, 7'd40, 7'd39, 7'd38, 7'd37, 7'd36, 7'd35, 7'd35, 7'd34, 7'd33, 7'd32, 7'd31, 7'd31, 7'd30,
      7'd29, 7'd28, 7'd28, 7'd27, 7'd26, 7'd25, 7'd25, 7'd24, 7'd23, 7'd23, 7'd22, 7'd21, 7'd21, 7'd20, 7'd19, 7'd19,
      7'd18, 7'd17, 7'd17, 7'd16, 7'd15, 7'd15, 7'd14, 7'd14, 7'd13, 7'd12, 7'd12, 7'd11, 7'd11, 7'd10, 7'd9, 7'd9,
      7'd8, 7'd8, 7'd7, 7'd7, 7'd6, 7'd5, 7'd5, 7'd4, 7'd4, 7'd3, 7'd3, 7'd2, 7'd2, 7'd1, 7'd1, 7'd0
  };

  // vfrec7 and vfrsqrt7 of a single (in v[31:0]) or a double: {flags, result}
  function automatic logic [68:0] fest(input logic [63:0] v, input logic dbl, input logic rsq, input logic [2:0] rm);
    logic        sign, is_zero, is_sub, is_inf, is_nan, snan, big;
    logic [10:0] exp, emax;
    logic [51:0] sig, sig_n, out_sig;
    logic [6:0]  idx, te;
    int          lz, bias, exp_n, out_exp;
    logic [4:0]  fl;
    logic [63:0] r;
    if (dbl) begin sign = v[63]; exp = v[62:52]; sig = v[51:0]; emax = 11'h7ff; bias = 1023; end
    else     begin sign = v[31]; exp = {3'b0, v[30:23]}; sig = {v[22:0], 29'b0}; emax = 11'h0ff; bias = 127; end
    is_zero = exp == '0 && sig == '0;
    is_sub  = exp == '0 && sig != '0;
    is_inf  = exp == emax && sig == '0;
    is_nan  = exp == emax && sig != '0;
    snan    = is_nan && !sig[51];
    lz = 0;
    for (int i = 0; i <= 51; i++) if (sig[i]) lz = 51 - i;
    exp_n = is_sub ? -lz : int'(exp);
    sig_n = is_sub ? sig << (lz + 1) : sig;
    fl = '0;
    r  = '0;
    out_sig = '0; out_exp = 0; idx = '0; te = '0; big = 1'b0;
    if (rsq) begin
      if (is_nan || (sign && !is_zero)) begin
        fl = {snan | !is_nan, 4'b0};
        r  = dbl ? 64'h7ff8_0000_0000_0000 : 64'h0000_0000_7fc0_0000;
      end else if (is_zero) begin
        fl = 5'b01000;
        r  = dbl ? {sign, 11'h7ff, 52'b0} : {32'b0, sign, 8'hff, 23'b0};
      end else if (is_inf) begin
        r = '0;
      end else begin
        idx     = {exp_n[0], sig_n[51:46]};
        te      = RSQRT7_TBL[7*(127 - int'(idx))+:7];
        out_sig = {te, 45'b0};
        out_exp = (3 * bias - 1 - exp_n) / 2;
        r = dbl ? {1'b0, 11'(out_exp), out_sig} : {32'b0, 1'b0, 8'(out_exp), out_sig[51:29]};
      end
    end else begin
      if (is_nan) begin
        fl = {snan, 4'b0};
        r  = dbl ? 64'h7ff8_0000_0000_0000 : 64'h0000_0000_7fc0_0000;
      end else if (is_inf) begin
        r = dbl ? {sign, 63'b0} : {32'b0, sign, 31'b0};
      end else if (is_zero) begin
        fl = 5'b01000;
        r  = dbl ? {sign, 11'h7ff, 52'b0} : {32'b0, sign, 8'hff, 23'b0};
      end else if (is_sub && lz > 1) begin
        // too small for its reciprocal to be finite
        fl  = 5'b00101;
        big = rm == 3'd1 || (rm == 3'd2 && !sign) || (rm == 3'd3 && sign);
        if (dbl) r = big ? {sign, 11'h7fe, {52{1'b1}}} : {sign, 11'h7ff, 52'b0};
        else     r = big ? {32'b0, sign, 8'hfe, {23{1'b1}}} : {32'b0, sign, 8'hff, 23'b0};
      end else begin
        idx     = sig_n[51:45];
        te      = REC7_TBL[7*(127 - int'(idx))+:7];
        out_sig = {te, 45'b0};
        out_exp = 2 * bias - 1 - exp_n;
        if (out_exp == 0 || out_exp == -1) begin
          out_sig = {1'b1, out_sig[51:1]};
          if (out_exp == -1) begin out_sig = {1'b0, out_sig[51:1]}; out_exp = 0; end
        end
        r = dbl ? {sign, 11'(out_exp), out_sig} : {32'b0, sign, 8'(out_exp), out_sig[51:29]};
      end
    end
    return {fl, r};
  endfunction

  // ------------------------------------------------------------------ the register file
  logic [RAW-1:0] ra_ad, rb_ad, rc_ad, w_ad;
  logic [63:0]    ra_d, rb_d, rc_d, w_d;
  logic [7:0]     w_be;
  for (genvar g = 0; g < 8; g++) begin : g_lane
    logic [7:0] mem[1 << RAW];
    always_ff @(posedge clk) if (w_be[g]) mem[w_ad] <= w_d[8*g+:8];
    assign ra_d[8*g+:8] = mem[ra_ad];
    assign rb_d[8*g+:8] = mem[rb_ad];
    assign rc_d[8*g+:8] = mem[rc_ad];
  end

  // v0 a second time, for the mask bits. It mirrors a memory, so like the memory it has no reset.
  logic [VLEN-1:0] v0q = '0;
  always_ff @(posedge clk) begin
    for (int w = 0; w < NW; w++)
      for (int b = 0; b < 8; b++)
        if (w_be[b] && w_ad == RAW'(w)) v0q[64*w+8*b+:8] <= w_d[8*b+:8];
  end

`ifndef SYNTHESIS
  // the whole register file as the testbench wants to see it
  logic [VLEN-1:0] vshadow[32];
  initial for (int i = 0; i < 32; i++) vshadow[i] = '0;
  always_ff @(posedge clk) begin
    for (int b = 0; b < 8; b++)
      if (w_be[b]) vshadow[w_ad[RAW-1:LGW]][64*int'(w_ad[LGW-1:0])+8*b+:8] <= w_d[8*b+:8];
  end
`endif

  // ------------------------------------------------------------------ decode
  typedef enum logic [1:0] {K_ELEM, K_CFG, K_MASKW, K_STREAM} cls_e;
  typedef enum logic [3:0] {P_ADD, P_LOGIC, P_MINMAX, P_SEL, P_SHL, P_SHR, P_MUL, P_DIV, P_FP, P_FSGN, P_FEST,
                            P_GATHER, P_MEM} pop_e;
  typedef enum logic [1:0] {D_VEC, D_MASK, D_X, D_NONE} dk_e;
  typedef enum logic [1:0] {B_VEC, B_SCAL, B_IDX, B_CNT} bsrc_e;
  typedef enum logic [2:0] {S_ZERO, S_ONE, S_V0, S_UP1, S_DN1} selm_e;
  typedef enum logic [1:0] {SAT_NONE, SAT_S, SAT_U} sat_e;
  typedef enum logic [1:0] {PRE_NONE, PRE_VD, PRE_VS2, PRE_VS1} pre_e;
  typedef enum logic [2:0] {MK_LOW, MK_HIGH, MK_MACC, MK_NMSAC, MK_MADD, MK_NMSUB, MK_SMUL} mk_e;
  typedef enum logic [2:0] {C_EQ, C_NE, C_LT, C_LE, C_GT, C_CARRY, C_BORROW, C_FP} cmp_e;
  typedef enum logic [2:0] {MW_LOGIC, MW_CPOP, MW_FIRST, MW_SBF, MW_SOF, MW_SIF} mw_e;

  typedef struct packed {
    cls_e       cls;
    pop_e       pop;
    dk_e        dk;
    bsrc_e      bsrc;
    selm_e      selm;
    sat_e       sat;
    pre_e       pre;
    mk_e        mk;
    cmp_e       cmp;
    mw_e        mw;
    logic [1:0] eA, eB, eD;        // element sizes of vs2, vs1 and the destination, log2 bytes
    logic       sA, sB;            // extend as signed
    logic       use_a;             // vs2 is a vector operand
    logic [1:0] aidx;              // vs2 is read at: 0 the index, 1 index - offset, 2 index + offset
    logic       slide1, slideup;
    logic       cin, masked, sub, swap, avg, rnd, max, rem;
    logic [1:0] lop;               // 1 and, 2 or, 3 xor
    logic       red, compress, iota;
    logic       wide;              // a word of elements at a time
    logic       sx_raw, uimm;
    logic       range0, range1, mvr;
    logic [1:0] nrlg;
    logic       vstart0, noalign, no_ova, no_ovb, raw;
    // floating point
    logic [4:0] f5;
    logic [2:0] ff3;
    logic [1:0] frs2, fmab, frmsel;
    logic       ffma, fdbl, fsw, fmc, fwa, fwb, finv, f16s, fbox, fest_rsq, fscal;
    logic       xw, fw, dirty;
    // memory
    logic       ld, st, ffirst, s_whole, s_mask;
    logic [1:0] mmode;             // 0 unit stride, 1 strided, 2 indexed
    logic [2:0] nf;
    logic [1:0] segsh;             // registers per field, log2
  } dec_t;

  logic [5:0] f6;
  logic [2:0] f3;
  logic       vm, fV, fX, fI, is_cfg, is_ld, is_st, opi, opm, opf;
  logic [4:0] vd, vs1, vs2;
  logic [1:0] vs;                  // SEW in bytes, log2
  int         lm;                  // LMUL, log2, -3..3
  assign f6  = insn[31:26];
  assign f3  = insn[14:12];
  assign vm  = insn[25];
  assign vd  = insn[11:7];
  assign vs1 = insn[19:15];
  assign vs2 = insn[24:20];
  assign vs  = vtype[4:3];
  assign lm  = vtype[2] ? int'(vtype[1:0]) - 4 : int'(vtype[1:0]);
  assign is_ld  = insn[6:0] == 7'b0000111;
  assign is_st  = insn[6:0] == 7'b0100111;
  assign is_cfg = insn[6:0] == 7'b1010111 && f3 == 3'b111;
  assign opi = f3 == 3'b000 || f3 == 3'b011 || f3 == 3'b100;
  assign opm = f3 == 3'b010 || f3 == 3'b110;
  assign opf = f3 == 3'b001 || f3 == 3'b101;
  assign fV  = f3 == 3'b000 || f3 == 3'b010 || f3 == 3'b001;
  assign fX  = f3 == 3'b100 || f3 == 3'b110 || f3 == 3'b101;
  assign fI  = f3 == 3'b011;

  function automatic logic al(input logic [4:0] r, input int lg);
    if (lg <= 0) return 1'b1;
    if (lg == 1) return !r[0];
    if (lg == 2) return r[1:0] == 2'b0;
    return r[2:0] == 3'b0;
  endfunction
  function automatic logic ovl(input logic [4:0] r1, input int lg1, input logic [4:0] r2, input int lg2);
    int s1, s2;
    s1 = lg1 > 0 ? (1 << lg1) : 1;
    s2 = lg2 > 0 ? (1 << lg2) : 1;
    return int'(r1) < int'(r2) + s2 && int'(r2) < int'(r1) + s1;
  endfunction
  // may the destination group overlap this source group?
  function automatic logic ovok(input logic [4:0] rd_, input int lgd, input int ed,
                                input logic [4:0] rs_, input int lgs, input int es, input logic never);
    int sd, ss;
    sd = lgd > 0 ? (1 << lgd) : 1;
    ss = lgs > 0 ? (1 << lgs) : 1;
    if (!ovl(rd_, lgd, rs_, lgs)) return 1'b1;
    if (never) return 1'b0;
    if (ed == es) return 1'b1;
    if (ed > es) return lgs >= 0 && int'(rs_) + ss == int'(rd_) + sd;   // the highest part of the destination
    return rd_ == rs_;                                                   // the lowest part of the source
  endfunction

  dec_t d, q;
  logic ill, ill_q;
  int   eA_i, eB_i, eD_i, lmA, lmB, lmD, fsz, segregs;
  logic fpok;
  logic [1:0] mew_w;
  always_comb begin
    d = '0;
    ill = 1'b0;
    d.bsrc   = fV ? B_VEC : B_SCAL;
    d.use_a  = 1'b1;
    d.masked = !vm;
    d.dirty  = 1'b1;
    eA_i = int'(vs); eB_i = int'(vs); eD_i = int'(vs);
    fpok = fs_on && vs >= 2'd2;
    fsz  = 0;
    mew_w = '0;
    if (is_cfg) begin
      d.cls = K_CFG; d.xw = 1'b1;
      if (insn[31:30] == 2'b10 && insn[29:25] != 5'b0) ill = 1'b1;
    end else if (is_ld || is_st) begin
      // ---------------------------------------------------------------- loads and stores
      unique case (f3)
        3'b000:  mew_w = 2'd0;
        3'b101:  mew_w = 2'd1;
        3'b110:  mew_w = 2'd2;
        default: mew_w = 2'd3;
      endcase
      d.pop = P_MEM; d.ld = is_ld; d.st = is_st;
      d.dk = is_ld ? D_VEC : D_NONE;
      d.dirty = is_ld;
      d.bsrc = B_SCAL; d.use_a = 1'b0;
      d.nf = insn[31:29];
      eD_i = int'(mew_w);
      if (insn[28]) ill = 1'b1;
      unique case (insn[27:26])
        2'b00: begin
          unique case (insn[24:20])
            5'b00000: if (vm && insn[31:29] == 3'b0) d.cls = K_STREAM;
            5'b01000: begin
              d.cls = K_STREAM; d.s_whole = 1'b1; d.raw = 1'b1; d.nf = '0;
              d.nrlg = insn[31:29] == 3'd0 ? 2'd0 : insn[31:29] == 3'd1 ? 2'd1 : insn[31:29] == 3'd3 ? 2'd2 : 2'd3;
              if (!vm || !(insn[31:29] == 3'd0 || insn[31:29] == 3'd1 || insn[31:29] == 3'd3 || insn[31:29] == 3'd7)) ill = 1'b1;
              if (is_st && f3 != 3'b000) ill = 1'b1;
              if (!al(vd, int'(d.nrlg))) ill = 1'b1;
            end
            5'b01011: begin
              d.cls = K_STREAM; d.s_mask = 1'b1; d.raw = 1'b1; d.nf = '0;
              eD_i = 0;
              if (!vm || f3 != 3'b000 || insn[31:29] != 3'b0 || vill) ill = 1'b1;
            end
            5'b10000: begin
              d.ffirst = 1'b1;
              if (vm && insn[31:29] == 3'b0) d.cls = K_STREAM;
              if (is_st) ill = 1'b1;
            end
            default: ill = 1'b1;
          endcase
        end
        2'b10: d.mmode = 2'd1;
        default: begin
          d.mmode = 2'd2; d.use_a = 1'b1;
          eA_i = int'(mew_w); eD_i = int'(vs);
        end
      endcase
    end else if (opi) begin
      // ---------------------------------------------------------------- integer, OPIVV/OPIVX/OPIVI
      unique case (f6)
        6'b000000: ;
        6'b000010: begin d.sub = 1'b1; if (fI) ill = 1'b1; end
        6'b000011: begin d.sub = 1'b1; d.swap = 1'b1; if (fV) ill = 1'b1; end
        6'b000100, 6'b000101, 6'b000110, 6'b000111: begin
          d.pop = P_MINMAX; d.sub = 1'b1; d.max = f6[1]; d.sA = f6[0]; d.sB = f6[0];
          if (fI) ill = 1'b1;
        end
        6'b001001, 6'b001010, 6'b001011: begin d.pop = P_LOGIC; d.lop = f6[1:0]; end
        6'b001100: begin d.pop = P_GATHER; d.sx_raw = 1'b1; d.uimm = 1'b1; d.no_ova = 1'b1; d.no_ovb = 1'b1; end
        6'b001110: begin
          if (fV) begin d.pop = P_GATHER; eB_i = 1; d.no_ova = 1'b1; d.no_ovb = 1'b1; end
          else begin d.pop = P_SEL; d.aidx = 2'd1; d.slideup = 1'b1; d.uimm = 1'b1; d.sx_raw = 1'b1; d.no_ova = 1'b1; end
        end
        6'b001111: begin d.pop = P_SEL; d.aidx = 2'd2; d.uimm = 1'b1; d.sx_raw = 1'b1; if (fV) ill = 1'b1; end
        6'b010000: begin d.cin = 1'b1; d.masked = 1'b0; if (vm) ill = 1'b1; end
        6'b010001: begin d.cin = !vm; d.masked = 1'b0; d.dk = D_MASK; d.cmp = C_CARRY; end
        6'b010010: begin d.sub = 1'b1; d.cin = 1'b1; d.masked = 1'b0; if (vm || fI) ill = 1'b1; end
        6'b010011: begin d.sub = 1'b1; d.cin = !vm; d.masked = 1'b0; d.dk = D_MASK; d.cmp = C_BORROW; if (fI) ill = 1'b1; end
        6'b010111: begin
          d.pop = P_SEL; d.masked = 1'b0;
          if (vm) begin d.selm = S_ONE; d.use_a = 1'b0; if (vs2 != 5'd0) ill = 1'b1; end
          else d.selm = S_V0;
        end
        6'b011000, 6'b011001, 6'b011010, 6'b011011, 6'b011100, 6'b011101, 6'b011110, 6'b011111: begin
          d.sub = 1'b1; d.dk = D_MASK; d.sA = 1'b1; d.sB = 1'b1;
          unique case (f6[2:0])
            3'b000: d.cmp = C_EQ;
            3'b001: d.cmp = C_NE;
            3'b010: begin d.cmp = C_LT; d.sA = 1'b0; d.sB = 1'b0; if (fI) ill = 1'b1; end
            3'b011: begin d.cmp = C_LT; if (fI) ill = 1'b1; end
            3'b100: begin d.cmp = C_LE; d.sA = 1'b0; d.sB = 1'b0; end
            3'b101: d.cmp = C_LE;
            3'b110: begin d.cmp = C_GT; d.sA = 1'b0; d.sB = 1'b0; if (fV) ill = 1'b1; end
            default: begin d.cmp = C_GT; if (fV) ill = 1'b1; end
          endcase
        end
        6'b100000: d.sat = SAT_U;
        6'b100001: begin d.sat = SAT_S; d.sA = 1'b1; d.sB = 1'b1; end
        6'b100010: begin d.sub = 1'b1; d.sat = SAT_U; if (fI) ill = 1'b1; end
        6'b100011: begin d.sub = 1'b1; d.sat = SAT_S; d.sA = 1'b1; d.sB = 1'b1; if (fI) ill = 1'b1; end
        6'b100101: begin d.pop = P_SHL; d.uimm = 1'b1; end
        6'b100111: begin
          if (fI) begin
            // vmv<n>r.v: whole registers, whatever vtype says
            d.pop = P_SEL; d.mvr = 1'b1; d.raw = 1'b1; d.masked = 1'b0; d.bsrc = B_SCAL;
            d.nrlg = vs1 == 5'd0 ? 2'd0 : vs1 == 5'd1 ? 2'd1 : vs1 == 5'd3 ? 2'd2 : 2'd3;
            if (!vm || !(vs1 == 5'd0 || vs1 == 5'd1 || vs1 == 5'd3 || vs1 == 5'd7)) ill = 1'b1;
            if (!al(vd, int'(d.nrlg)) || !al(vs2, int'(d.nrlg))) ill = 1'b1;
            if (vstart == '0) begin eA_i = 3; eD_i = 3; end
          end else begin
            d.pop = P_MUL; d.mk = MK_SMUL; d.sA = 1'b1; d.sB = 1'b1; d.rnd = 1'b1; d.sat = SAT_S;
          end
        end
        6'b101000: begin d.pop = P_SHR; d.uimm = 1'b1; end
        6'b101001: begin d.pop = P_SHR; d.uimm = 1'b1; d.sA = 1'b1; end
        6'b101010: begin d.pop = P_SHR; d.uimm = 1'b1; d.rnd = 1'b1; end
        6'b101011: begin d.pop = P_SHR; d.uimm = 1'b1; d.rnd = 1'b1; d.sA = 1'b1; end
        6'b101100: begin d.pop = P_SHR; d.uimm = 1'b1; eA_i = int'(vs) + 1; end
        6'b101101: begin d.pop = P_SHR; d.uimm = 1'b1; eA_i = int'(vs) + 1; d.sA = 1'b1; end
        6'b101110: begin d.pop = P_SHR; d.uimm = 1'b1; eA_i = int'(vs) + 1; d.rnd = 1'b1; d.sat = SAT_U; end
        6'b101111: begin d.pop = P_SHR; d.uimm = 1'b1; eA_i = int'(vs) + 1; d.rnd = 1'b1; d.sat = SAT_S; d.sA = 1'b1; end
        6'b110000, 6'b110001: begin
          d.red = 1'b1; d.vstart0 = 1'b1; eD_i = int'(vs) + 1; d.sA = f6[0]; d.sB = f6[0];
          if (!fV) ill = 1'b1;
        end
        default: ill = 1'b1;
      endcase
    end else if (opm) begin
      // ---------------------------------------------------------------- integer, OPMVV/OPMVX
      unique case (f6)
        6'b000000, 6'b000001, 6'b000010, 6'b000011, 6'b000100, 6'b000101, 6'b000110, 6'b000111: begin
          d.red = 1'b1; d.vstart0 = 1'b1;
          if (!fV) ill = 1'b1;
          if (f6[2]) begin d.pop = P_MINMAX; d.sub = 1'b1; d.max = f6[1]; d.sA = f6[0]; d.sB = f6[0]; end
          else if (f6[1:0] != 2'b00) begin d.pop = P_LOGIC; d.lop = f6[1:0]; end
        end
        6'b001000, 6'b001001, 6'b001010, 6'b001011: begin
          d.avg = 1'b1; d.rnd = 1'b1; d.sub = f6[1]; d.sA = f6[0]; d.sB = f6[0];
        end
        6'b001110: begin
          d.pop = P_SEL; d.aidx = 2'd1; d.slide1 = 1'b1; d.selm = S_UP1; d.no_ova = 1'b1;
          if (fV) ill = 1'b1;
        end
        6'b001111: begin
          d.pop = P_SEL; d.aidx = 2'd2; d.slide1 = 1'b1; d.selm = S_DN1;
          if (fV) ill = 1'b1;
        end
        6'b010000: begin
          if (fV) begin
            d.bsrc = B_SCAL; d.dirty = 1'b0; d.xw = 1'b1;
            unique case (vs1)
              5'b00000: begin
                d.pop = P_SEL; d.dk = D_X; d.sA = 1'b1; d.range0 = 1'b1; d.masked = 1'b0; d.noalign = 1'b1;
                if (!vm) ill = 1'b1;
              end
              5'b10000: begin d.cls = K_MASKW; d.mw = MW_CPOP; d.vstart0 = 1'b1; end
              5'b10001: begin d.cls = K_MASKW; d.mw = MW_FIRST; d.vstart0 = 1'b1; end
              default: ill = 1'b1;
            endcase
          end else begin
            d.pop = P_SEL; d.selm = S_ONE; d.range1 = 1'b1; d.use_a = 1'b0; d.noalign = 1'b1;
            if (vs2 != 5'd0 || !vm) ill = 1'b1;
          end
        end
        6'b010010: begin
          d.pop = P_SEL; d.bsrc = B_SCAL; d.sA = vs1[0];
          unique case (vs1[2:1])
            2'b01:   eA_i = int'(vs) - 3;
            2'b10:   eA_i = int'(vs) - 2;
            2'b11:   eA_i = int'(vs) - 1;
            default: ill = 1'b1;
          endcase
          if (!fV || vs1[4:3] != 2'b0) ill = 1'b1;
        end
        6'b010100: begin
          d.bsrc = B_SCAL;
          if (!fV) ill = 1'b1;
          unique case (vs1)
            5'b00001, 5'b00010, 5'b00011: begin
              d.cls = K_MASKW; d.mw = vs1[1:0] == 2'd1 ? MW_SBF : vs1[1:0] == 2'd2 ? MW_SOF : MW_SIF;
              d.vstart0 = 1'b1;
              if (vd == vs2 || (!vm && vd == 5'd0)) ill = 1'b1;
            end
            5'b10000: begin
              d.pop = P_SEL; d.pre = PRE_VS2; d.bsrc = B_CNT; d.selm = S_ONE; d.iota = 1'b1;
              d.vstart0 = 1'b1; d.use_a = 1'b0;
              if (ovl(vd, lm, vs2, 0)) ill = 1'b1;
            end
            5'b10001: begin
              d.pop = P_SEL; d.bsrc = B_IDX; d.selm = S_ONE; d.use_a = 1'b0;
              if (vs2 != 5'd0) ill = 1'b1;
            end
            default: ill = 1'b1;
          endcase
        end
        6'b010111: begin
          d.pop = P_SEL; d.pre = PRE_VS1; d.compress = 1'b1; d.vstart0 = 1'b1; d.bsrc = B_SCAL;
          d.no_ova = 1'b1; d.masked = 1'b0;
          if (!fV || !vm || ovl(vd, lm, vs1, 0) || ovl(vs2, lm, vs1, 0)) ill = 1'b1;
        end
        6'b011000, 6'b011001, 6'b011010, 6'b011011, 6'b011100, 6'b011101, 6'b011110, 6'b011111: begin
          d.cls = K_MASKW; d.mw = MW_LOGIC;
          if (!fV || !vm) ill = 1'b1;
        end
        6'b100000, 6'b100001, 6'b100010, 6'b100011: begin
          d.pop = P_DIV; d.rem = f6[1]; d.sA = f6[0]; d.sB = f6[0];
        end
        6'b100100: begin d.pop = P_MUL; d.mk = MK_HIGH; end
        6'b100101: begin d.pop = P_MUL; d.mk = MK_LOW; end
        6'b100110: begin d.pop = P_MUL; d.mk = MK_HIGH; d.sA = 1'b1; end
        6'b100111: begin d.pop = P_MUL; d.mk = MK_HIGH; d.sA = 1'b1; d.sB = 1'b1; end
        6'b101001: begin d.pop = P_MUL; d.mk = MK_MADD; end
        6'b101011: begin d.pop = P_MUL; d.mk = MK_NMSUB; end
        6'b101101: begin d.pop = P_MUL; d.mk = MK_MACC; end
        6'b101111: begin d.pop = P_MUL; d.mk = MK_NMSAC; end
        6'b110000, 6'b110001, 6'b110010, 6'b110011: begin
          eD_i = int'(vs) + 1; d.sub = f6[1]; d.sA = f6[0]; d.sB = f6[0];
        end
        6'b110100, 6'b110101, 6'b110110, 6'b110111: begin
          eA_i = int'(vs) + 1; eD_i = int'(vs) + 1; d.sub = f6[1]; d.sB = f6[0];
        end
        6'b111000: begin d.pop = P_MUL; d.mk = MK_LOW; eD_i = int'(vs) + 1; end
        6'b111010: begin d.pop = P_MUL; d.mk = MK_LOW; eD_i = int'(vs) + 1; d.sA = 1'b1; end
        6'b111011: begin d.pop = P_MUL; d.mk = MK_LOW; eD_i = int'(vs) + 1; d.sA = 1'b1; d.sB = 1'b1; end
        6'b111100: begin d.pop = P_MUL; d.mk = MK_MACC; eD_i = int'(vs) + 1; end
        6'b111101: begin d.pop = P_MUL; d.mk = MK_MACC; eD_i = int'(vs) + 1; d.sA = 1'b1; d.sB = 1'b1; end
        6'b111110: begin d.pop = P_MUL; d.mk = MK_MACC; eD_i = int'(vs) + 1; d.sA = 1'b1; if (fV) ill = 1'b1; end
        6'b111111: begin d.pop = P_MUL; d.mk = MK_MACC; eD_i = int'(vs) + 1; d.sB = 1'b1; end
        default: ill = 1'b1;
      endcase
    end else begin
      // ---------------------------------------------------------------- floating point, OPFVV/OPFVF
      d.pop   = P_FP;
      d.fdbl  = vs == 2'd3;
      d.fscal = f3 == 3'b101;
      unique case (f6)
        6'b000000: d.f5 = 5'b00000;
        6'b000010: d.f5 = 5'b00001;
        6'b000100: d.f5 = 5'b00101;
        6'b000110: begin d.f5 = 5'b00101; d.ff3 = 3'b001; end
        6'b000001, 6'b000011, 6'b000101, 6'b000111: begin
          d.red = 1'b1; d.vstart0 = 1'b1; d.fsw = 1'b1;
          if (f6[2]) begin d.f5 = 5'b00101; d.ff3 = {2'b0, f6[1]}; end
          if (!fV) ill = 1'b1;
        end
        6'b001000, 6'b001001, 6'b001010: begin d.pop = P_FSGN; d.ff3 = {1'b0, f6[1:0]}; end
        6'b001110: begin
          d.pop = P_SEL; d.aidx = 2'd1; d.slide1 = 1'b1; d.selm = S_UP1; d.no_ova = 1'b1;
          if (fV) ill = 1'b1;
        end
        6'b001111: begin
          d.pop = P_SEL; d.aidx = 2'd2; d.slide1 = 1'b1; d.selm = S_DN1;
          if (fV) ill = 1'b1;
        end
        6'b010000: begin
          d.pop = P_SEL;
          if (fV) begin
            d.dk = D_X; d.range0 = 1'b1; d.masked = 1'b0; d.noalign = 1'b1; d.bsrc = B_SCAL;
            d.dirty = 1'b0; d.fw = 1'b1; d.fbox = vs == 2'd2;
            if (vs1 != 5'd0 || !vm) ill = 1'b1;
          end else begin
            d.selm = S_ONE; d.range1 = 1'b1; d.use_a = 1'b0; d.noalign = 1'b1;
            if (vs2 != 5'd0 || !vm) ill = 1'b1;
          end
        end
        6'b010010: begin
          // conversions; fsz: the widths at which this one exists (bit n: SEW = 8 << n)
          d.bsrc = B_SCAL;
          fpok = fs_on;
          if (!fV) ill = 1'b1;
          unique case (vs1[4:3])
            2'b00: begin
              fsz = 4'b1100;
              if (vs1[1] && !vs1[2]) begin d.f5 = 5'b11010; d.frs2 = {1'b1, !vs1[0]}; d.sA = vs1[0]; end   // int to float
              else begin d.f5 = 5'b11000; d.frs2 = {vs == 2'd3, !vs1[0]}; d.frmsel = {1'b0, vs1[2]}; end  // float to int
              if (vs1[2] && !vs1[1]) ill = 1'b1;
            end
            2'b01: begin
              eD_i = int'(vs) + 1;
              if (vs1[2:0] == 3'b100) begin
                fsz = 4'b0100; d.f5 = 5'b01000; d.fdbl = 1'b1;                                             // float to float
              end else if (vs1[2:1] == 2'b01) begin
                fsz = 4'b0110; d.f5 = 5'b11010; d.frs2 = {1'b1, !vs1[0]}; d.sA = vs1[0]; d.fdbl = vs == 2'd2;
              end else if (vs1[1:0] != 2'b00 || !vs1[2]) begin
                fsz = 4'b0100; d.f5 = 5'b11000; d.frs2 = {1'b1, !vs1[0]}; d.frmsel = {1'b0, vs1[2]}; d.fdbl = 1'b0;
                if (vs1[2] != vs1[1]) ill = 1'b1;
              end else ill = 1'b1;
            end
            2'b10: begin
              eA_i = int'(vs) + 1;
              if (vs1[2:1] == 2'b10) begin
                fsz = 4'b0100; d.f5 = 5'b01000; d.frs2 = 2'b01; d.fdbl = 1'b0; d.frmsel = {vs1[0], 1'b0};
              end else if (vs1[2:1] == 2'b01) begin
                fsz = 4'b0100; d.f5 = 5'b11010; d.frs2 = {1'b1, !vs1[0]}; d.sA = vs1[0]; d.fdbl = 1'b0;
              end else begin
                fsz = 4'b0110; d.f5 = 5'b11000; d.frs2 = {1'b0, !vs1[0]}; d.frmsel = {1'b0, vs1[2]};
                d.fdbl = vs == 2'd2; d.f16s = vs == 2'd1;
              end
            end
            default: ill = 1'b1;
          endcase
          if (!fsz[vs]) ill = 1'b1;
        end
        6'b010011: begin
          d.bsrc = B_SCAL;
          if (!fV) ill = 1'b1;
          unique case (vs1)
            5'b00000: d.f5 = 5'b01011;
            5'b00100: begin d.pop = P_FEST; d.fest_rsq = 1'b1; end
            5'b00101: d.pop = P_FEST;
            5'b10000: begin d.f5 = 5'b11100; d.ff3 = 3'b001; end
            default: ill = 1'b1;
          endcase
        end
        6'b010111: begin
          d.pop = P_SEL; d.masked = 1'b0;
          if (vm) begin d.selm = S_ONE; d.use_a = 1'b0; if (vs2 != 5'd0) ill = 1'b1; end
          else d.selm = S_V0;
          if (fV) ill = 1'b1;
        end
        6'b011000: begin d.dk = D_MASK; d.cmp = C_FP; d.f5 = 5'b10100; d.ff3 = 3'b010; end
        6'b011001: begin d.dk = D_MASK; d.cmp = C_FP; d.f5 = 5'b10100; d.ff3 = 3'b000; end
        6'b011011: begin d.dk = D_MASK; d.cmp = C_FP; d.f5 = 5'b10100; d.ff3 = 3'b001; end
        6'b011100: begin d.dk = D_MASK; d.cmp = C_FP; d.f5 = 5'b10100; d.ff3 = 3'b010; d.finv = 1'b1; end
        6'b011101: begin d.dk = D_MASK; d.cmp = C_FP; d.f5 = 5'b10100; d.ff3 = 3'b001; d.fsw = 1'b1; if (fV) ill = 1'b1; end
        6'b011111: begin d.dk = D_MASK; d.cmp = C_FP; d.f5 = 5'b10100; d.ff3 = 3'b000; d.fsw = 1'b1; if (fV) ill = 1'b1; end
        6'b100000: d.f5 = 5'b00011;
        6'b100001: begin d.f5 = 5'b00011; d.fsw = 1'b1; if (fV) ill = 1'b1; end
        6'b100100: d.f5 = 5'b00010;
        6'b100111: begin d.f5 = 5'b00001; d.fsw = 1'b1; if (fV) ill = 1'b1; end
        6'b101000: begin d.ffma = 1'b1; d.fmc = 1'b1; d.fmab = 2'b00; end
        6'b101001: begin d.ffma = 1'b1; d.fmc = 1'b1; d.fmab = 2'b11; end
        6'b101010: begin d.ffma = 1'b1; d.fmc = 1'b1; d.fmab = 2'b01; end
        6'b101011: begin d.ffma = 1'b1; d.fmc = 1'b1; d.fmab = 2'b10; end
        6'b101100: begin d.ffma = 1'b1; d.fmab = 2'b00; end
        6'b101101: begin d.ffma = 1'b1; d.fmab = 2'b11; end
        6'b101110: begin d.ffma = 1'b1; d.fmab = 2'b01; end
        6'b101111: begin d.ffma = 1'b1; d.fmab = 2'b10; end
        6'b110000, 6'b110010: begin
          eD_i = int'(vs) + 1; d.fwa = 1'b1; d.fwb = 1'b1; d.fdbl = 1'b1; d.f5 = {4'b0, f6[1]};
          if (vs != 2'd2) ill = 1'b1;
        end
        6'b110100, 6'b110110: begin
          eA_i = int'(vs) + 1; eD_i = int'(vs) + 1; d.fwb = 1'b1; d.fdbl = 1'b1; d.f5 = {4'b0, f6[1]};
          if (vs != 2'd2) ill = 1'b1;
        end
        6'b110001, 6'b110011: begin
          d.red = 1'b1; d.vstart0 = 1'b1; d.fsw = 1'b1; eD_i = int'(vs) + 1; d.fwa = 1'b1; d.fdbl = 1'b1;
          if (!fV || vs != 2'd2) ill = 1'b1;
        end
        6'b111000: begin
          eD_i = int'(vs) + 1; d.fwa = 1'b1; d.fwb = 1'b1; d.fdbl = 1'b1; d.f5 = 5'b00010;
          if (vs != 2'd2) ill = 1'b1;
        end
        6'b111100, 6'b111101, 6'b111110, 6'b111111: begin
          eD_i = int'(vs) + 1; d.fwa = 1'b1; d.fwb = 1'b1; d.fdbl = 1'b1; d.ffma = 1'b1;
          d.fmab = f6[1:0] == 2'b00 ? 2'b00 : f6[1:0] == 2'b01 ? 2'b11 : f6[1:0] == 2'b10 ? 2'b01 : 2'b10;
          if (vs != 2'd2) ill = 1'b1;
        end
        default: ill = 1'b1;
      endcase
      if (!fpok) ill = 1'b1;
      if ((d.pop == P_FP || d.pop == P_FEST) && frm > 3'd4) ill = 1'b1;
    end

    // ------------------------------------------------------------------ what holds for all of them
    lmA = eA_i - int'(vs) + lm;
    lmB = eB_i - int'(vs) + lm;
    lmD = eD_i - int'(vs) + lm;
    if (eA_i < 0 || eA_i > 3 || eB_i < 0 || eB_i > 3 || eD_i < 0 || eD_i > 3) ill = 1'b1;
    d.eA = 2'(eA_i); d.eB = 2'(eB_i); d.eD = 2'(eD_i);
    d.segsh = lmD > 0 ? 2'(lmD) : 2'd0;
    segregs = (int'(d.nf) + 1) << d.segsh;   // the registers of all fields together
    if (d.dk == D_MASK) d.pre = PRE_VD;   // a mask result is merged into what the register held
    // what can be done on all the elements of a 64-bit word at once
    d.wide = d.cls == K_ELEM && !d.red && !d.compress && !d.iota && !d.range0 && !d.range1 && !d.mvr &&
             d.aidx == 2'd0 && eA_i == int'(vs) && eB_i == int'(vs) && eD_i == int'(vs) &&
             (d.bsrc == B_VEC || d.bsrc == B_SCAL) &&
             ((d.pop == P_ADD && !d.avg && d.sat == SAT_NONE && !d.cin &&
               (d.dk == D_VEC || (d.dk == D_MASK && d.cmp != C_CARRY && d.cmp != C_BORROW))) ||
              d.pop == P_LOGIC || d.pop == P_MINMAX ||
              (d.pop == P_SEL && (d.selm == S_ZERO || d.selm == S_ONE || d.selm == S_V0)));
    if (d.wide) begin d.eA = 2'd3; d.eB = 2'd3; d.eD = 2'd3; end
    if (!d.raw && !is_cfg) begin
      if (vill) ill = 1'b1;
      if (d.vstart0 && vstart != '0) ill = 1'b1;
      if (d.cls == K_ELEM || d.cls == K_STREAM) begin
        if ((d.dk == D_VEC && !d.red) || d.st) begin
          if (lmD < -3 || lmD > 3) ill = 1'b1;
          if (!d.noalign && !al(vd, lmD)) ill = 1'b1;
        end
        if (d.dk == D_VEC && !d.red && !vm && vd == 5'd0) ill = 1'b1;
        if (d.use_a) begin
          if (lmA < -3 || lmA > 3 || (!d.noalign && !al(vs2, lmA))) ill = 1'b1;
          if (d.dk == D_VEC && !d.red && !ovok(vd, lmD, eD_i, vs2, lmA, eA_i, d.no_ova)) ill = 1'b1;
          if (d.dk == D_MASK && vd != vs2 && ovl(vd, 0, vs2, lmA)) ill = 1'b1;
        end
        if (d.bsrc == B_VEC && !d.red) begin
          if (lmB < -3 || lmB > 3 || !al(vs1, lmB)) ill = 1'b1;
          if (d.dk == D_VEC && !ovok(vd, lmD, eD_i, vs1, lmB, eB_i, d.no_ovb)) ill = 1'b1;
          if (d.dk == D_MASK && vd != vs1 && ovl(vd, 0, vs1, lmB)) ill = 1'b1;
        end
        // A register may not be a source at two element widths. The mask is a source one bit
        // wide, so v0 cannot also be an operand of a masked instruction; and two operands of
        // different widths may not share a register.
        if (!vm && ((d.use_a && vs2 == 5'd0) || (d.bsrc == B_VEC && vs1 == 5'd0) || (d.st && vd == 5'd0))) ill = 1'b1;
        if (d.use_a && d.bsrc == B_VEC) begin
          if (d.red ? (eA_i != eD_i && ovl(vs2, lmA, vs1, 0)) : (eA_i != eB_i && ovl(vs2, lmA, vs1, lmB))) ill = 1'b1;
        end
        // multiply-add reads its destination: that is a source too, at the destination's width
        if (d.dk == D_VEC && ((d.pop == P_MUL && d.mk != MK_LOW && d.mk != MK_HIGH && d.mk != MK_SMUL) || (d.pop == P_FP && d.ffma))) begin
          if (d.use_a && eA_i != eD_i && ovl(vd, lmD, vs2, lmA)) ill = 1'b1;
          if (d.bsrc == B_VEC && eB_i != eD_i && ovl(vd, lmD, vs1, lmB)) ill = 1'b1;
        end
        if (d.st && d.use_a && eA_i != eD_i &&
            int'(vs2) < int'(vd) + segregs &&
            int'(vd) < int'(vs2) + (lmA > 0 ? (1 << lmA) : 1)) ill = 1'b1;
        if (d.pop == P_MEM) begin
          // every field's register group must exist, and a segment load may not load its indices
          if (segregs > 8) ill = 1'b1;
          if (int'(vd) + segregs > 32) ill = 1'b1;
          if (d.ld && d.mmode == 2'd2 && d.nf != 3'd0 &&
              int'(vd) < int'(vs2) + (lmA > 0 ? (1 << lmA) : 1) &&
              int'(vs2) < int'(vd) + segregs) ill = 1'b1;
        end
      end
    end
  end

  // ------------------------------------------------------------------ state
  typedef enum logic [3:0] {T_IDLE, T_DEC, T_PRE, T_RUN, T_POST, T_MW, T_SL, T_SS, T_DONE, T_TRAP} top_e;
  typedef enum logic [2:0] {M_IDLE, M_A1, M_W1, M_A2, M_W2, M_FIN} mst_e;
  top_e state;
  mst_e mst;

  // the instruction's fields, from a register of the unit's own once it has started
  logic [31:0] insn_q;
  logic [4:0]  qvd, qvs1, qvs2;
  logic        qvm;
  assign qvd  = insn_q[11:7];
  assign qvs1 = insn_q[19:15];
  assign qvs2 = insn_q[24:20];
  assign qvm  = insn_q[25];

  logic [63:0]     sx, sxe, x2q;        // the scalar operand as it came, and as an element
  logic [VLW:0]    r_idx, r_end, cnt, soff, vlmax;
  logic            soff_big, stop, ftrap, trim;
  logic [2:0]      r_fld;
  logic [63:0]     gaddr, sbase;
  logic [VLEN-1:0] mreg;                // a mask: a source read ahead, or a destination collected
  logic [LGW:0]    pw;
  logic [63:0]     acc;
  logic [63:0]     xres_q;
  logic [VLW:0]    nvl_q;
  logic            nvill_q, set_vl_q, set_vt_q, sat_acc, trap_ill_q;
  logic [7:0]      nvt_q;
  logic [4:0]      ff_acc;
  logic [VLW-1:0]  trap_vs;

  // X1 registers
  logic            v1, act1, cin1;
  logic [7:0]      sel1, be1;
  logic [63:0]     opa, opb, opc, adr1;
  logic [VLW:0]    idx1;
  logic [RAW-1:0]  wad1;
  logic [2:0]      wby1;
  logic [1:0]      xs;
  // X2 registers
  logic            v2, rb2, st2;
  logic [7:0]      be2, mb2, me2;
  logic [65:0]     t2;
  logic [RAW-1:0]  wad2;
  logic [2:0]      wby2;
  logic [VLW:0]    mbase2;
  // W registers
  logic            v3, m3_we;
  logic [7:0]      m3_bits, m3_en;
  logic [63:0]     w3_d;
  logic [7:0]      w3_be;
  logic [RAW-1:0]  w3_ad;
  logic [VLW:0]    m3_base;

  // multiply, divide
  logic signed [129:0] p1, p2;
  logic [63:0]     dv_quo, dv_rem, dv_den;
  logic [6:0]      dv_cnt;
  logic            dv_nq, dv_nr;
  // memory, element by element
  logic            req_q;
  logic [63:0]     m_addr, m_wd_q, ea_q, ldb;
  logic [7:0]      m_be_q;
  // memory, the byte stream
  logic [119:0]    cbuf;
  logic [3:0]      ccnt, pn;
  logic [2:0]      pskip;
  logic            rd_pend, s_fault;
  logic [VLW:0]    s_end, s_fpos, s_wpos;   // bytes: the end, fetched or read so far, written or stored so far
  // mask words
  logic            mv, found;
  logic [63:0]     wa, wb, wc, wact;
  logic [LGW:0]    mw_i, mw_w;
  logic [VLW:0]    mcount;

  // ------------------------------------------------------------------ configuration
  logic [63:0]  zt;
  int           c_lm, c_lgv;
  logic         c_ill, c_keep;
  logic [VLW:0] c_vlmax, c_vl;
  logic [63:0]  c_avl;
  always_comb begin
    zt = !insn_q[31] ? {53'b0, insn_q[30:20]} : insn_q[30] ? {54'b0, insn_q[29:20]} : x2q;
    c_lm   = zt[2] ? int'(zt[1:0]) - 4 : int'(zt[1:0]);
    // a fractional LMUL is taken as long as one element still fits (more than the specification asks for)
    c_lgv  = LGB + c_lm - int'(zt[4:3]);
    c_ill  = (|zt[63:8]) || zt[5] || zt[2:0] == 3'b100 || c_lgv < 0;
    c_vlmax = c_ill ? '0 : (VLW+1)'(1) << c_lgv;
    c_keep = !(insn_q[31] && insn_q[30]) && insn_q[19:15] == 5'd0 && insn_q[11:7] == 5'd0;
    if (insn_q[31] && insn_q[30]) c_avl = {59'b0, insn_q[19:15]};
    else if (insn_q[19:15] != 5'd0) c_avl = sx;
    else if (insn_q[11:7] != 5'd0) c_avl = '1;
    else c_avl = 64'(vl);
    // keeping vl is only for a change of vtype that keeps VLMAX
    if (c_keep && (vill || c_vlmax != vlmax)) c_ill = 1'b1;
    c_vl = c_ill ? '0 : (c_avl > 64'(c_vlmax)) ? c_vlmax : c_avl[VLW:0];
  end
  assign vlmax = (VLW+1)'(1) << (LGB + lm - int'(vs));

  // ------------------------------------------------------------------ the loop's bounds
  logic [VLW:0]   vl_eff, e_start;
  logic           e_empty;
  logic [VLW+3:0] nb_start, nb_end;     // wide: the bytes of the active elements
  logic [VLW+3:0] s_from, s_to;
  always_comb begin
    vl_eff = q.range0 ? (VLW+1)'(1) : q.range1 ? (VLW+1)'((VLW+1)'(vstart) < vl) : q.mvr ? (VLW+1)'((VLENB << q.nrlg) >> q.eD) : vl;
    e_start = (q.range0 || q.range1 || q.pop == P_MEM) ? '0 : (VLW+1)'(vstart);
    if (q.slideup && ((|sx[63:VLW+1]) || sx[VLW:0] > e_start)) e_start = (|sx[63:VLW+1]) ? vl_eff : sx[VLW:0];
    e_empty = e_start >= vl_eff || (!q.range0 && !q.range1 && (VLW+1)'(vstart) >= vl_eff);
    nb_start = (VLW+4)'(vstart) << vs;
    nb_end   = (VLW+4)'(vl) << vs;
    if (q.wide) begin
      // the loop runs over the 64-bit words that hold elements vstart .. vl-1
      e_start = (VLW+1)'(nb_start >> 3);
      vl_eff  = (VLW+1)'((nb_end + (VLW+4)'(7)) >> 3);
      e_empty = (VLW+1)'(vstart) >= vl;
    end
    // the byte stream: from the first byte of element vstart to the end
    s_from = (VLW+4)'(vstart) << q.eD;
    s_to   = q.s_whole ? (VLW+4)'(VLENB << q.nrlg) : q.s_mask ? (VLW+4)'((vl + (VLW+1)'(7)) >> 3) : (VLW+4)'(vl) << q.eD;
  end

  // ------------------------------------------------------------------ R: one element's operands
  logic            r_valid, adv, x1_done, mbit, msbit, act, opsel, a_oob, last_fld;
  logic [7:0]      lane_be, lane_sel, g8, be_r, sel_r;
  logic [VLW+3:0]  pb;
  logic [VLEN+7:0] v0sh;
  logic [VLW:0]    a_index, didx;
  logic [VLW+1:0]  a_sum;
  logic [RAW+2:0]  ra_full, rb_full, rc_full, g_full;
  logic [63:0]     a_raw, b_raw, c_raw;
  always_comb begin
    r_valid = r_idx < r_end && !stop;
    a_sum   = {1'b0, r_idx} + {1'b0, soff};
    a_oob   = 1'b0;
    unique case (q.aidx)
      2'd1:    a_index = r_idx - soff;
      2'd2:    begin a_index = a_sum[VLW:0]; a_oob = soff_big || a_sum >= {1'b0, vlmax}; end
      default: a_index = r_idx;
    endcase
    didx    = q.compress ? cnt : r_idx;
    ra_full = eaddr(qvs2, a_index, q.eA);
    rb_full = eaddr(qvs1, r_idx, q.eB);
    rc_full = eaddr(qvd + 5'(r_fld << q.segsh), didx, q.eD);
    mbit    = v0q[r_idx[VLW-1:0]];
    msbit   = mreg[r_idx[VLW-1:0]];
    act     = (!q.masked || mbit) && (!q.compress || msbit) && (q.pop != P_MEM || r_idx >= (VLW+1)'(vstart));
    unique case (q.selm)
      S_ONE:   opsel = 1'b1;
      S_V0:    opsel = mbit;
      S_UP1:   opsel = r_idx == '0;
      S_DN1:   opsel = r_idx + (VLW+1)'(1) == vl;
      default: opsel = 1'b0;
    endcase
    last_fld = r_fld == q.nf;
    // wide: which bytes of this word belong to active elements, and their mask bits
    pb   = {r_idx, 3'b000};
    v0sh = {8'b0, v0q} >> (pb >> vs);
    g8   = v0sh[7:0];
    for (int b = 0; b < 8; b++) begin
      lane_be[b]  = pb + (VLW+4)'(b) >= nb_start && pb + (VLW+4)'(b) < nb_end && (!q.masked || g8[b >> vs]);
      lane_sel[b] = q.selm == S_ONE || (q.selm == S_V0 && g8[b >> vs]);
    end
    if (q.wide) begin
      act   = |lane_be;
      be_r  = lane_be;
      sel_r = lane_sel;
    end else begin
      be_r  = 8'(ebe(q.eD) << rc_full[2:0]);
      sel_r = {8{opsel}};
    end
    a_raw = ra_d >> {ra_full[2:0], 3'b000};
    b_raw = rb_d >> {rb_full[2:0], 3'b000};
    c_raw = rc_d >> {rc_full[2:0], 3'b000};
  end

  // ------------------------------------------------------------------ X1: the wide operation
  logic [63:0]  bx, shl, lres, msum, madd, phigh, dv_res, fsgn_r, g_res, fp_res_adj, fA, fB, fC, ea1, mag_a, mag_b;
  logic [64:0]  x65, y65, pp, rr, ma, mb;
  logic [65:0]  s66, t1, psmul, t_mul;
  logic [128:0] shr;
  logic [5:0]   shamt;
  logic         eq, lt, rb1, st1, mres1, mrb, mst_, g_oob, sgn_a, sgn_b, ns, carry_w;
  logic [68:0]  fest_r;
  logic [4:0]   fp_fl_adj, ffl_q;
  logic [63:0]  fres_q;                // the FPU's answer, registered
  logic [64:0]  dv_sh;
  logic [65:0]  dv_sub;
  logic [3:0]   m_n, m_k1;
  logic         m_split;
  // a word of elements at once
  logic [63:0]  wH, wp, wq, wz, wsum, wt, wdiff, wbor, wlts, wltf, wres, wsel;
  logic [7:0]   hb, z8, ltb, eqb, cmpb, cmp8, en8;
  logic [2:0]   lanem;

  function automatic logic [63:0] fpfmt(input logic [63:0] v, input logic [1:0] e, input logic widen);
    return widen ? s2d(v[31:0]) : e == 2'd2 ? {32'hffff_ffff, v[31:0]} : v;
  endfunction

  always_comb begin
    bx  = q.red ? acc : opb;
    x65 = {q.sA & opa[63], opa};
    y65 = {q.sB & bx[63], bx};
    pp  = q.swap ? y65 : x65;
    rr  = q.swap ? x65 : y65;
    s66 = {pp[64], pp} + (q.sub ? ~{rr[64], rr} : {rr[64], rr}) + 66'(q.sub ? !cin1 : cin1);
    eq  = x65 == y65;
    lt  = s66[65];
    unique case (q.eD)
      2'd0:    carry_w = s66[8];
      2'd1:    carry_w = s66[16];
      2'd2:    carry_w = s66[32];
      default: carry_w = s66[64];
    endcase
    unique case (q.eA)
      2'd0:    shamt = {3'b0, bx[2:0]};
      2'd1:    shamt = {2'b0, bx[3:0]};
      2'd2:    shamt = {1'b0, bx[4:0]};
      default: shamt = bx[5:0];
    endcase
    shl = opa << shamt;
    shr = 129'($signed({x65, 64'b0}) >>> shamt);
    unique case (q.lop)
      2'd1:    lres = opa & bx;
      2'd2:    lres = opa | bx;
      default: lres = opa ^ bx;
    endcase

    // multiply: the product is two registers behind the operands
    ma = (q.mk == MK_MADD || q.mk == MK_NMSUB) ? {1'b0, opc} : x65;
    mb = y65;
    unique case (q.eD)
      2'd0:    begin phigh = p2[71:8];   psmul = p2[72:7];   mrb = p2[6];  mst_ = |p2[5:0]; end
      2'd1:    begin phigh = p2[79:16];  psmul = p2[80:15];  mrb = p2[14]; mst_ = |p2[13:0]; end
      2'd2:    begin phigh = p2[95:32];  psmul = p2[96:31];  mrb = p2[30]; mst_ = |p2[29:0]; end
      default: begin phigh = p2[127:64]; psmul = p2[128:63]; mrb = p2[62]; mst_ = |p2[61:0]; end
    endcase
    madd = (q.mk == MK_MACC || q.mk == MK_NMSAC) ? opc : opa;
    msum = (q.mk == MK_NMSAC || q.mk == MK_NMSUB) ? madd - p2[63:0] : madd + p2[63:0];
    unique case (q.mk)
      MK_LOW:  t_mul = p2[65:0];
      MK_HIGH: t_mul = {2'b0, phigh};
      MK_SMUL: t_mul = psmul;
      default: t_mul = {2'b0, msum};
    endcase

    // divide
    mag_a  = (q.sA && opa[63]) ? -opa : opa;
    mag_b  = (q.sB && opb[63]) ? -opb : opb;
    dv_sh  = {dv_rem, dv_quo[63]};
    dv_sub = {1'b0, dv_sh} - {2'b0, dv_den};
    dv_res = q.rem ? (dv_nr ? -dv_rem : dv_rem) : (dv_nq ? -dv_quo : dv_quo);

    // sign injection
    sgn_a  = vs == 2'd2 ? opa[31] : opa[63];
    sgn_b  = vs == 2'd2 ? bx[31] : bx[63];
    ns     = q.ff3[1] ? sgn_a ^ sgn_b : q.ff3[0] ? !sgn_b : sgn_b;
    fsgn_r = vs == 2'd2 ? {opa[63:32], ns, opa[30:0]} : {ns, opa[62:0]};

    fest_r = fest(opa, vs == 2'd3, q.fest_rsq, frm);

    // gather: the index is in X1, the element comes straight from the register file
    g_oob  = (|bx[63:VLW+1]) || bx[VLW:0] >= vlmax;
    g_full = eaddr(qvs2, bx[VLW:0], q.eA);
    g_res  = g_oob ? 64'b0 : ext(ra_d >> {g_full[2:0], 3'b000}, q.eA, 1'b0);

    // the FPU's answer: a conversion to 16 bits saturates here
    fp_res_adj = fres_q;
    fp_fl_adj  = ffl_q;
    if (q.f16s) begin
      if (q.frs2[0]) begin
        if (fres_q[31:16] != 16'b0) begin fp_res_adj = 64'hffff; fp_fl_adj = 5'b10000; end
      end else if ($signed(fres_q[31:0]) > 32'sd32767) begin
        fp_res_adj = 64'h7fff; fp_fl_adj = 5'b10000;
      end else if ($signed(fres_q[31:0]) < -32'sd32768) begin
        fp_res_adj = 64'h8000; fp_fl_adj = 5'b10000;
      end
    end

    t1 = s66; rb1 = 1'b0; st1 = 1'b0;
    unique case (q.pop)
      P_ADD:    if (q.avg) begin t1 = {s66[65], s66[65:1]}; rb1 = s66[0]; end
      P_LOGIC:  t1 = {2'b0, lres};
      P_MINMAX: t1 = {2'b0, (lt ^ q.max) ? opa : bx};
      P_SEL:    t1 = {2'b0, sel1[0] ? bx : opa};
      P_SHL:    t1 = {2'b0, shl};
      P_SHR:    begin t1 = {shr[128], shr[128:64]}; rb1 = shr[63]; st1 = |shr[62:0]; end
      P_MUL:    begin t1 = t_mul; rb1 = q.mk == MK_SMUL && mrb; st1 = q.mk == MK_SMUL && mst_; end
      P_DIV:    t1 = {2'b0, dv_res};
      P_FP:     t1 = {2'b0, fp_res_adj};
      P_FSGN:   t1 = {2'b0, fsgn_r};
      P_FEST:   t1 = {2'b0, fest_r[63:0]};
      P_GATHER: t1 = {2'b0, g_res};
      default:  t1 = {2'b0, ldb};
    endcase
    unique case (q.cmp)
      C_EQ:     mres1 = eq;
      C_NE:     mres1 = !eq;
      C_LT:     mres1 = lt;
      C_LE:     mres1 = lt || eq;
      C_GT:     mres1 = !(lt || eq);
      C_CARRY:  mres1 = carry_w;
      C_BORROW: mres1 = s66[65];
      default:  mres1 = fres_q[0] ^ q.finv;
    endcase

    // FPU operands
    fA = fpfmt(opa, q.eA, q.fwa);
    fB = fpfmt(bx, q.red ? q.eD : q.eB, q.fwb);
    fC = fpfmt(opc, q.eD, 1'b0);

    // memory: the element's address and how it sits in bus words
    ea1     = adr1 + (q.mmode == 2'd2 ? opa : 64'b0);
    m_n     = 4'd1 << q.eD;
    m_k1    = 4'd8 - {1'b0, ea_q[2:0]};
    m_split = {1'b0, ea_q[2:0]} + m_n > 4'd8;

    // ---- a word of elements at once: the carries are cut at the element boundaries by keeping
    // the top bit of every element out of the addition (wH marks those bits)
    unique case (vs)
      2'd0:    begin wH = 64'h8080_8080_8080_8080; lanem = 3'd0; end
      2'd1:    begin wH = 64'h8000_8000_8000_8000; lanem = 3'd1; end
      2'd2:    begin wH = 64'h8000_0000_8000_0000; lanem = 3'd3; end
      default: begin wH = 64'h8000_0000_0000_0000; lanem = 3'd7; end
    endcase
    wp    = q.swap ? bx : opa;
    wq    = q.swap ? opa : bx;
    wz    = (wp & ~wH) + (wq & ~wH);
    wsum  = wz ^ ((wp ^ wq) & wH);
    wt    = (wp | wH) - (wq & ~wH);                       // no borrow leaves an element
    wdiff = (wt & ~wH) | ((wp ^ wq ^ ~wt) & wH);
    wbor  = (~wp & wq) | (~(wp ^ wq) & ~wt);              // at the top bits: p < q, unsigned
    wlts  = ((wp ^ wq) & wp) | (~(wp ^ wq) & wbor);       // and signed
    wltf  = q.sA ? wlts : wbor;
    for (int b = 0; b < 8; b++) begin
      hb[b] = wltf[8*b+7];
      z8[b] = opa[8*b+:8] == bx[8*b+:8];
    end
    for (int b = 0; b < 8; b++) begin
      ltb[b] = hb[3'(b) | lanem];
      unique case (vs)
        2'd0:    eqb[b] = z8[b];
        2'd1:    eqb[b] = z8[b & 6] & z8[b | 1];
        2'd2:    eqb[b] = &z8[(b & 4)+:4];
        default: eqb[b] = &z8;
      endcase
    end
    unique case (q.cmp)
      C_EQ:    cmpb = eqb;
      C_NE:    cmpb = ~eqb;
      C_LT:    cmpb = ltb;
      C_LE:    cmpb = ltb | eqb;
      default: cmpb = ~(ltb | eqb);
    endcase
    for (int b = 0; b < 8; b++) begin
      wsel[8*b+:8] = (q.pop == P_MINMAX ? (ltb[b] ^ q.max) : !sel1[b]) ? opa[8*b+:8] : bx[8*b+:8];
      // one result bit and one enable for every element of the word
      cmp8[b] = (b << vs) < 8 && cmpb[3'(b << vs)];
      en8[b]  = (b << vs) < 8 && be1[3'(b << vs)];
    end
    unique case (q.pop)
      P_ADD:   wres = q.sub ? wdiff : wsum;
      P_LOGIC: wres = lres;
      default: wres = wsel;
    endcase
    if (q.wide) begin t1 = {2'b0, wres}; rb1 = 1'b0; st1 = 1'b0; end

    unique case (q.pop)
      P_MUL:   x1_done = xs == 2'd2;
      P_DIV:   x1_done = xs == 2'd1 && dv_cnt == '0;
      P_FP:    x1_done = xs == 2'd1;
      P_MEM:   x1_done = mst == M_FIN;
      default: x1_done = 1'b1;
    endcase
    if (!act1) x1_done = 1'b1;
    adv = state == T_RUN && (!v1 || x1_done);
  end

  assign fp_start  = state == T_RUN && v1 && act1 && q.pop == P_FP && xs == 2'd0;
  assign fp_accept = fp_start && fp_done;
  assign fp_a      = (q.ffma || q.fsw) ? fB : fA;
  assign fp_b      = q.ffma ? (q.fmc ? fC : fA) : q.fsw ? fA : fB;
  assign fp_c      = q.fmc ? fA : fC;
  assign fp_x      = opa;
  assign fp_rm     = q.frmsel == 2'd1 ? 3'd1 : q.frmsel == 2'd2 ? 3'd6 : frm;
  assign fp_insn   = q.ffma ? {5'b0, 1'b0, q.fdbl, 18'b0, 3'b100, q.fmab, 2'b11}
                            : {q.f5, 1'b0, q.fdbl, 3'b0, q.frs2, 5'b0, q.ff3, 5'b0, 7'b1010011};

  // ------------------------------------------------------------------ X2: round and saturate
  logic        r_inc, fit_s, fit_u, sat_now;
  logic [65:0] v66;
  logic [63:0] res2;
  always_comb begin
    unique case (vxrm)
      2'd0:    r_inc = rb2;
      2'd1:    r_inc = rb2 & (st2 | t2[0]);
      2'd2:    r_inc = 1'b0;
      default: r_inc = !t2[0] & (rb2 | st2);
    endcase
    v66 = t2 + 66'(q.rnd && r_inc);
    unique case (q.eD)
      2'd0:    begin fit_s = (&v66[65:7])  || !(|v66[65:7]);  fit_u = !(|v66[65:8]); end
      2'd1:    begin fit_s = (&v66[65:15]) || !(|v66[65:15]); fit_u = !(|v66[65:16]); end
      2'd2:    begin fit_s = (&v66[65:31]) || !(|v66[65:31]); fit_u = !(|v66[65:32]); end
      default: begin fit_s = (&v66[65:63]) || !(|v66[65:63]); fit_u = !(|v66[65:64]); end
    endcase
    res2    = v66[63:0];
    sat_now = 1'b0;
    if (q.sat == SAT_S && !fit_s) begin
      sat_now = 1'b1;
      unique case (q.eD)
        2'd0:    res2 = v66[65] ? 64'h80 : 64'h7f;
        2'd1:    res2 = v66[65] ? 64'h8000 : 64'h7fff;
        2'd2:    res2 = v66[65] ? 64'h8000_0000 : 64'h7fff_ffff;
        default: res2 = v66[65] ? 64'h8000_0000_0000_0000 : 64'h7fff_ffff_ffff_ffff;
      endcase
    end else if (q.sat == SAT_U && !fit_u) begin
      sat_now = 1'b1;
      res2 = v66[65] ? 64'b0 : '1;
    end
  end

  // ------------------------------------------------------------------ mask words
  logic [63:0] bodyw, mw_r, mw_src, mw_low, mw_below, mw_res;
  logic [6:0]  mw_pop;
  logic [5:0]  mw_ctz;
  always_comb begin
    bodyw = lowword(vl, int'(mw_i)) & ~lowword((VLW+1)'(vstart), int'(mw_i));
    unique case (insn_q[28:26])
      3'b000:  mw_r = wa & ~wb;
      3'b001:  mw_r = wa & wb;
      3'b010:  mw_r = wa | wb;
      3'b011:  mw_r = wa ^ wb;
      3'b100:  mw_r = wa | ~wb;
      3'b101:  mw_r = ~(wa & wb);
      3'b110:  mw_r = ~(wa | wb);
      default: mw_r = ~(wa ^ wb);
    endcase
    mw_src   = wa & wact;
    mw_low   = mw_src & (~mw_src + 64'd1);
    mw_below = mw_low - 64'd1;            // all ones when there is no bit
    mw_pop = '0;
    for (int i = 0; i < 64; i++) mw_pop = mw_pop + 7'(mw_src[i]);
    mw_ctz = '0;
    for (int i = 63; i >= 0; i--) if (mw_src[i]) mw_ctz = 6'(i);
    unique case (q.mw)
      MW_SBF:  mw_res = found ? 64'b0 : mw_below;
      MW_SIF:  mw_res = found ? 64'b0 : (mw_below | mw_low);
      MW_SOF:  mw_res = found ? 64'b0 : mw_low;
      default: mw_res = mw_r;
    endcase
  end

  // ------------------------------------------------------------------ the byte stream
  logic [3:0]   sl_n, sl_need, sl_k, sl_av, ss_fn, ss_k, st_rm, st_app;
  logic         sl_req, sl_app, sl_fin, sl_wr, ss_fill, ss_req;
  logic [63:0]  sl_appd, ss_fd, st_appd;
  logic [VLW:0] s_left_f, s_left_w;
  logic [119:0] cb_next;
  logic [3:0]   ccnt_next;
  function automatic logic [3:0] min8(input logic [3:0] a, input logic [VLW:0] b);
    return b < (VLW+1)'(a) ? b[3:0] : a;
  endfunction
  always_comb begin
    s_left_f = s_end - s_fpos;
    s_left_w = s_end - s_wpos;
    // load: fetch bus words, write register words
    sl_n    = min8(4'd8 - {1'b0, m_addr[2:0]}, s_left_f);
    sl_req  = req_q && (!rd_pend || mem_rvalid) && !mem_fault;
    sl_app  = rd_pend && mem_rvalid;
    sl_appd = (mem_rdata >> {pskip, 3'b000}) & bytemask(pn);
    sl_need = 4'd8 - {1'b0, s_wpos[2:0]};
    sl_fin  = !req_q && !rd_pend;
    sl_av   = min8(ccnt, s_left_w);       // bytes at hand that are still to be written
    sl_wr   = sl_av != 4'd0 && (sl_av >= sl_need || sl_fin);
    sl_k    = sl_av >= sl_need ? sl_need : sl_av;
    // store: read register words, send bus words
    ss_k    = min8(4'd8 - {1'b0, m_addr[2:0]}, s_left_w);
    ss_req  = s_wpos < s_end && ccnt >= ss_k && !mem_fault;
    ss_fill = s_fpos < s_end && ccnt - ((ss_req && mem_gnt) ? ss_k : 4'd0) <= 4'd7;   // room for a word once this one has left
    ss_fn   = min8(4'd8 - {1'b0, s_fpos[2:0]}, s_left_f);
    ss_fd   = (ra_d >> {s_fpos[2:0], 3'b000}) & bytemask(ss_fn);
    // the buffer: bytes leave at the bottom and arrive at the top in the same cycle
    if (state == T_SL) begin
      st_rm = sl_wr ? sl_k : 4'd0; st_app = sl_app ? pn : 4'd0; st_appd = sl_appd;
    end else begin
      st_rm = (ss_req && mem_gnt) ? ss_k : 4'd0; st_app = ss_fill ? ss_fn : 4'd0; st_appd = ss_fd;
    end
    cb_next   = (cbuf >> {st_rm, 3'b000}) | (st_app == 4'd0 ? 120'b0 : 120'(st_appd) << {ccnt - st_rm, 3'b000});
    ccnt_next = ccnt - st_rm + st_app;
  end

  // ------------------------------------------------------------------ ports of the register file
  always_comb begin
    ra_ad = ra_full[RAW+2:3];
    rb_ad = rb_full[RAW+2:3];
    rc_ad = rc_full[RAW+2:3];
    if (q.pop == P_GATHER) ra_ad = g_full[RAW+2:3];
    if (state == T_PRE) begin
      ra_ad = {qvs2, pw[LGW-1:0]}; rb_ad = {qvs1, pw[LGW-1:0]}; rc_ad = {qvd, pw[LGW-1:0]};
    end
    if (state == T_MW) begin
      ra_ad = {qvs2, mw_i[LGW-1:0]}; rb_ad = {qvs1, mw_i[LGW-1:0]}; rc_ad = {qvd, mw_i[LGW-1:0]};
    end
    if (state == T_SS) ra_ad = {qvd + 5'(s_fpos[VLW-1:LGB]), s_fpos[LGB-1:3]};

    w_be = v3 ? w3_be : 8'h00;
    w_ad = w3_ad;
    w_d  = w3_d;
    if (state == T_POST) begin
      if (q.red) begin
        w_be = ebe(q.eD); w_ad = {qvd, {LGW{1'b0}}}; w_d = acc;
      end else begin
        w_be = 8'hff; w_ad = {qvd, pw[LGW-1:0]}; w_d = mreg[64*int'(pw[LGW-1:0])+:64];
      end
    end
    if (state == T_MW) begin
      w_be = (mv && q.mw != MW_CPOP && q.mw != MW_FIRST) ? 8'hff : 8'h00;
      w_ad = {qvd, mw_w[LGW-1:0]};
      w_d  = (wc & ~wact) | (mw_res & wact);
    end
    if (state == T_SL) begin
      w_be = sl_wr ? 8'(bmask8(sl_k) << s_wpos[2:0]) : 8'h00;
      w_ad = {qvd + 5'(s_wpos[VLW-1:LGB]), s_wpos[LGB-1:3]};
      w_d  = cbuf[63:0] << {s_wpos[2:0], 3'b000};
    end
  end

  // ------------------------------------------------------------------ outputs
  assign busy        = state != T_IDLE;
  assign done        = state == T_DONE;
  assign trap        = state == T_TRAP;
  assign trap_ill    = trap_ill_q;
  assign trap_vstart = trap_vs;
  assign x_wen       = q.xw;
  assign f_wen       = q.fw;
  assign xres        = xres_q;
  assign set_vl      = set_vl_q;
  assign new_vl      = nvl_q;
  assign set_vtype   = set_vt_q;
  assign new_vill    = nvill_q;
  assign new_vtype   = nvt_q;
  assign vxsat_set   = sat_acc;
  assign fflags_set  = ff_acc;
  assign dirty       = q.dirty;

  assign mem_req   = state == T_SS ? ss_req : state == T_SL ? sl_req : req_q;
  assign mem_we    = q.st;
  assign mem_addr  = m_addr;
  assign mem_wdata = state == T_SS ? cbuf[63:0] << {m_addr[2:0], 3'b000} : m_wd_q;
  assign mem_be    = state == T_SS ? 8'(bmask8(ss_k) << m_addr[2:0]) : m_be_q;

  // The product registers, in a block of their own with a synchronous reset, so that they can be
  // the registers of an FPGA's multiplier blocks.
  always_ff @(posedge clk) begin
    if (!rst_n) begin p1 <= '0; p2 <= '0; end
    else begin p1 <= $signed(ma) * $signed(mb); p2 <= p1; end
  end

  // ------------------------------------------------------------------ sequential
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= T_IDLE; mst <= M_IDLE; q <= '0; ill_q <= 1'b0; insn_q <= '0;
      sx <= '0; sxe <= '0; x2q <= '0;
      r_idx <= '0; r_end <= '0; cnt <= '0; soff <= '0; soff_big <= 1'b0; stop <= 1'b0; ftrap <= 1'b0; trim <= 1'b0;
      r_fld <= '0; gaddr <= '0; sbase <= '0; mreg <= '0; pw <= '0; acc <= '0;
      xres_q <= '0; nvl_q <= '0; nvill_q <= 1'b0; set_vl_q <= 1'b0; set_vt_q <= 1'b0; sat_acc <= 1'b0;
      trap_ill_q <= 1'b0; nvt_q <= '0; ff_acc <= '0; trap_vs <= '0;
      v1 <= 1'b0; act1 <= 1'b0; sel1 <= '0; be1 <= '0; cin1 <= 1'b0; opa <= '0; opb <= '0; opc <= '0; adr1 <= '0;
      idx1 <= '0; wad1 <= '0; wby1 <= '0; xs <= '0;
      v2 <= 1'b0; rb2 <= 1'b0; st2 <= 1'b0; t2 <= '0; wad2 <= '0; wby2 <= '0; be2 <= '0; mb2 <= '0; me2 <= '0; mbase2 <= '0;
      v3 <= 1'b0; m3_we <= 1'b0; m3_bits <= '0; m3_en <= '0; w3_d <= '0; w3_be <= '0; w3_ad <= '0; m3_base <= '0;
      fres_q <= '0; ffl_q <= '0;
      dv_quo <= '0; dv_rem <= '0; dv_den <= '0; dv_cnt <= '0; dv_nq <= 1'b0; dv_nr <= 1'b0;
      req_q <= 1'b0; m_addr <= '0; m_wd_q <= '0; ea_q <= '0; ldb <= '0; m_be_q <= '0;
      cbuf <= '0; ccnt <= '0; pn <= '0; pskip <= '0; rd_pend <= 1'b0; s_fault <= 1'b0;
      s_end <= '0; s_fpos <= '0; s_wpos <= '0;
      mv <= 1'b0; found <= 1'b0; wa <= '0; wb <= '0; wc <= '0; wact <= '0; mw_i <= '0; mw_w <= '0; mcount <= '0;
    end else begin
      // ---- X2 and W run freely behind X1
      v2 <= state == T_RUN && v1 && x1_done && act1 && !q.red && (q.dk == D_VEC || q.dk == D_MASK);
      t2 <= t1; rb2 <= rb1; st2 <= st1; wad2 <= wad1; wby2 <= wby1; be2 <= be1;
      // the bits of a mask result: one of element idx1, or one for every element of word idx1
      mb2    <= q.wide ? cmp8 : {7'b0, mres1};
      me2    <= q.wide ? en8 : 8'h01;
      mbase2 <= q.wide ? (VLW+1)'({idx1, 3'b000} >> vs) : idx1;
      v3     <= v2 && q.dk == D_VEC;
      m3_we  <= v2 && q.dk == D_MASK;
      m3_bits <= mb2;
      m3_en  <= me2;
      w3_d   <= res2 << {wby2, 3'b000};
      w3_be  <= be2;
      w3_ad  <= wad2;
      m3_base <= mbase2;
      if (v2 && sat_now) sat_acc <= 1'b1;
      if (m3_we) mreg <= (mreg & ~(VLEN'(m3_en) << m3_base)) | ((VLEN'(m3_bits) << m3_base) & (VLEN'(m3_en) << m3_base));

      unique case (state)
        T_IDLE: if (start) begin
          q     <= d;
          ill_q <= ill;
          insn_q <= insn;
          x2q   <= x2_i;
          if (d.fscal) sx <= vs == 2'd2 ? ((&f1_i[63:32]) ? {32'b0, f1_i[31:0]} : 64'h0000_0000_7fc0_0000) : f1_i;
          else if (fI && !is_ld && !is_st && !is_cfg) sx <= d.uimm ? {59'b0, vs1} : {{59{vs1[4]}}, vs1};
          else sx <= x1_i;
          state <= T_DEC;
        end

        T_DEC: begin
          if (q.wide) begin
            unique case (vs)
              2'd0:    sxe <= {8{sx[7:0]}};
              2'd1:    sxe <= {4{sx[15:0]}};
              2'd2:    sxe <= {2{sx[31:0]}};
              default: sxe <= sx;
            endcase
          end else sxe <= q.sx_raw ? sx : ext(sx, q.eB, q.sB);
          cnt <= '0; stop <= 1'b0; ftrap <= 1'b0; trim <= 1'b0; r_fld <= '0; pw <= '0; xs <= '0;
          v1 <= 1'b0; mst <= M_IDLE; req_q <= 1'b0; rd_pend <= 1'b0; ccnt <= '0; s_fault <= 1'b0;
          sat_acc <= 1'b0; ff_acc <= '0; found <= 1'b0; mcount <= '0; mv <= 1'b0; mw_i <= '0;
          set_vl_q <= 1'b0; set_vt_q <= 1'b0; trap_ill_q <= 1'b0;
          gaddr <= sx; sbase <= sx;
          soff <= q.slide1 ? (VLW+1)'(1) : sx[VLW:0];
          soff_big <= !q.slide1 && (|sx[63:VLW+1]);
          r_idx <= e_start; r_end <= vl_eff;
          xres_q <= '0;
          if (ill_q) begin
            trap_ill_q <= 1'b1;
            state <= T_TRAP;
          end else begin
            unique case (q.cls)
              K_CFG: begin
                xres_q <= 64'(c_vl); nvl_q <= c_vl; set_vl_q <= 1'b1; set_vt_q <= 1'b1;
                nvill_q <= c_ill; nvt_q <= c_ill ? 8'b0 : zt[7:0];
                state <= T_DONE;
              end
              K_MASKW: state <= T_MW;
              K_STREAM: begin
                m_addr <= sx + 64'(s_from);
                s_fpos <= s_from[VLW:0]; s_wpos <= s_from[VLW:0]; s_end <= s_to[VLW:0];
                cbuf <= '0;
                if (s_from >= s_to) state <= T_DONE;
                else if (q.ld) begin req_q <= 1'b1; state <= T_SL; end
                else state <= T_SS;
              end
              default: state <= e_empty ? T_DONE : (q.pre != PRE_NONE || q.red) ? T_PRE : T_RUN;
            endcase
          end
        end

        // read a mask ahead (a source, or the destination that a compare fills in), or the
        // first element of vs1 that a reduction starts from
        T_PRE: begin
          if (q.red) begin
            acc   <= ext(rb_d, q.eD, q.sA);
            state <= T_RUN;
          end else begin
            for (int w = 0; w < NW; w++)
              if (int'(pw) == w) mreg[64*w+:64] <= q.pre == PRE_VD ? rc_d : q.pre == PRE_VS2 ? ra_d : rb_d;
            pw <= pw + 1'b1;
            if (int'(pw) == NW - 1) begin pw <= '0; state <= T_RUN; end
          end
        end

        T_RUN: begin
          if (adv) begin
            // the element in X1 is finished
            if (v1 && act1) begin
              if (q.red) acc <= q.pop == P_FP ? fp_res_adj : t1[63:0];
              if (q.dk == D_X) xres_q <= q.fbox ? {32'hffff_ffff, opa[31:0]} : opa;
              if (q.pop == P_FP) ff_acc <= ff_acc | fp_fl_adj;
              if (q.pop == P_FEST) ff_acc <= ff_acc | fest_r[68:64];
            end
            xs  <= '0;
            mst <= M_IDLE;
            // the next one enters
            v1 <= r_valid;
            if (r_valid) begin
              act1 <= act; idx1 <= r_idx; sel1 <= sel_r; be1 <= be_r; cin1 <= q.cin & mbit;
              opa  <= a_oob ? 64'b0 : ext(a_raw, q.eA, q.sA);
              unique case (q.bsrc)
                B_VEC:   opb <= ext(b_raw, q.eB, q.sB);
                B_SCAL:  opb <= sxe;
                B_IDX:   opb <= 64'(r_idx);
                default: opb <= 64'(cnt);
              endcase
              opc  <= ext(c_raw, q.eD, 1'b0);
              wad1 <= rc_full[RAW+2:3]; wby1 <= rc_full[2:0];
              adr1 <= gaddr;
              if ((q.compress && act) || (q.iota && act && msbit)) cnt <= cnt + 1'b1;
              if (last_fld) begin
                r_fld <= '0; r_idx <= r_idx + 1'b1;
                if (q.mmode == 2'd1) begin sbase <= sbase + x2q; gaddr <= sbase + x2q; end
                else if (q.mmode == 2'd2) gaddr <= sx;
                else gaddr <= gaddr + (64'd1 << q.eD);
              end else begin
                r_fld <= r_fld + 1'b1;
                gaddr <= gaddr + (64'd1 << q.eD);
              end
            end
          end else begin
            // an element that takes more than a cycle
            unique case (q.pop)
              P_MUL: xs <= xs + 1'b1;
              P_FP: if (fp_done) begin
                // the FPU's answer ends in a register here, and is used in the next cycle
                fres_q <= fp_result; ffl_q <= fp_flags;
                xs <= 2'd1;
              end
              P_DIV: begin
                if (xs == 2'd0) begin
                  xs <= 2'd1;
                  dv_rem <= '0;
                  dv_den <= mag_b;
                  unique case (q.eD)
                    2'd0:    begin dv_quo <= {mag_a[7:0], 56'b0};  dv_cnt <= 7'd8; end
                    2'd1:    begin dv_quo <= {mag_a[15:0], 48'b0}; dv_cnt <= 7'd16; end
                    2'd2:    begin dv_quo <= {mag_a[31:0], 32'b0}; dv_cnt <= 7'd32; end
                    default: begin dv_quo <= mag_a;                dv_cnt <= 7'd64; end
                  endcase
                  dv_nq <= q.sA && (opa[63] ^ opb[63]) && opb != '0;
                  dv_nr <= q.sA && opa[63];
                end else if (dv_cnt != '0) begin
                  dv_cnt <= dv_cnt - 7'd1;
                  if (!dv_sub[65]) begin dv_rem <= dv_sub[63:0]; dv_quo <= {dv_quo[62:0], 1'b1}; end
                  else             begin dv_rem <= dv_sh[63:0];  dv_quo <= {dv_quo[62:0], 1'b0}; end
                end
              end
              P_MEM: begin
                unique case (mst)
                  M_IDLE: begin
                    ea_q   <= ea1;
                    m_addr <= ea1;
                    m_be_q <= 8'(ebe(q.eD) << ea1[2:0]);
                    m_wd_q <= opc << {ea1[2:0], 3'b000};
                    req_q  <= 1'b1;
                    mst    <= M_A1;
                  end
                  M_A1, M_A2: begin
                    if (mem_fault) begin
                      // the element cannot be reached: trap with vstart here, or (fault-only-
                      // first, past the first element) end the vector here
                      req_q <= 1'b0; mst <= M_IDLE; v1 <= 1'b0; stop <= 1'b1;
                      if (q.ffirst && idx1 != '0) begin trim <= 1'b1; set_vl_q <= 1'b1; nvl_q <= idx1; end
                      else begin ftrap <= 1'b1; trap_vs <= idx1[VLW-1:0]; end
                    end else if (mem_gnt) begin
                      if (q.st) begin
                        if (mst == M_A1 && m_split) begin
                          m_addr <= {ea_q[63:3] + 61'd1, 3'b000};
                          m_be_q <= ebe(q.eD) >> m_k1;
                          m_wd_q <= opc >> {m_k1, 3'b000};
                          mst    <= M_A2;
                        end else begin
                          req_q <= 1'b0; mst <= M_FIN;
                        end
                      end else begin
                        req_q <= 1'b0;
                        mst   <= mst == M_A1 ? M_W1 : M_W2;
                      end
                    end
                  end
                  M_W1: if (mem_rvalid) begin
                    ldb <= mem_rdata >> {ea_q[2:0], 3'b000};
                    if (m_split) begin
                      m_addr <= {ea_q[63:3] + 61'd1, 3'b000};
                      req_q  <= 1'b1;
                      mst    <= M_A2;
                    end else mst <= M_FIN;
                  end
                  M_W2: if (mem_rvalid) begin
                    ldb <= ldb | (mem_rdata << {m_k1, 3'b000});
                    mst <= M_FIN;
                  end
                  default: ;
                endcase
              end
              default: ;
            endcase
          end
          // the loop is over when nothing is left to issue and the pipeline is empty
          if (!r_valid && !v1 && !v2 && !v3 && !m3_we) begin
            if (ftrap) state <= T_TRAP;
            else if (q.red || q.dk == D_MASK) state <= T_POST;
            else state <= T_DONE;
          end
        end

        // write what was collected: a reduction's result, or a mask
        T_POST: begin
          if (q.red) state <= T_DONE;
          else begin
            pw <= pw + 1'b1;
            if (int'(pw) == NW - 1) state <= T_DONE;
          end
        end

        T_MW: begin
          // first stage: a word of each operand
          mv <= int'(mw_i) < NW;
          if (int'(mw_i) < NW) begin
            wa <= ra_d; wb <= rb_d; wc <= rc_d;
            wact <= bodyw & (qvm ? '1 : v0q[64*int'(mw_i[LGW-1:0])+:64]);
            mw_w <= mw_i;
            mw_i <= mw_i + 1'b1;
          end
          // second stage: the result
          if (mv) begin
            mcount <= mcount + (VLW+1)'(mw_pop);
            if (!found && mw_src != '0) begin
              found  <= 1'b1;
              xres_q <= {{(64-VLW){1'b0}}, mw_w[LGW-1:0], mw_ctz};
            end
            if (int'(mw_w) == NW - 1) begin
              if (q.mw == MW_CPOP) xres_q <= 64'(mcount + (VLW+1)'(mw_pop));
              else if (q.mw == MW_FIRST && !found && mw_src == '0) xres_q <= '1;
              state <= T_DONE;
            end
          end
        end

        T_SL: begin
          cbuf <= cb_next; ccnt <= ccnt_next;
          if (sl_wr) s_wpos <= s_wpos + (VLW+1)'(sl_k);
          if (sl_app) rd_pend <= 1'b0;
          if (sl_req && mem_gnt) begin
            rd_pend <= 1'b1; pn <= sl_n; pskip <= m_addr[2:0];
            s_fpos  <= s_fpos + (VLW+1)'(sl_n);
            m_addr  <= {m_addr[63:3] + 61'd1, 3'b000};
            if (s_left_f == (VLW+1)'(sl_n)) req_q <= 1'b0;
          end
          if (req_q && mem_fault) begin
            req_q <= 1'b0; s_fault <= 1'b1;
            // fault-only-first: only whole elements of what was read are kept
            if (q.ffirst) s_end <= (s_fpos >> q.eD) << q.eD;
          end
          if (!req_q && !rd_pend && sl_av == 4'd0) begin
            trap_vs <= VLW'(s_wpos >> q.eD);
            state   <= s_fault ? T_TRAP : T_DONE;
            // fault-only-first, past the first element: the vector ends where the memory does
            if (s_fault && q.ffirst && (s_wpos >> q.eD) != '0) begin
              set_vl_q <= 1'b1; nvl_q <= (VLW+1)'(s_wpos >> q.eD);
              state    <= T_DONE;
            end
          end
        end

        T_SS: begin
          cbuf <= cb_next; ccnt <= ccnt_next;
          if (ss_fill) s_fpos <= s_fpos + (VLW+1)'(ss_fn);
          if (ss_req && mem_gnt) begin
            s_wpos <= s_wpos + (VLW+1)'(ss_k);
            m_addr <= m_addr + 64'(ss_k);
          end
          if (mem_fault) begin
            trap_vs <= VLW'(s_wpos >> q.eD);
            state   <= T_TRAP;
          end else if (s_wpos == s_end) state <= T_DONE;
        end

        T_DONE: if (accept) state <= T_IDLE;
        T_TRAP: ;
        default: state <= T_IDLE;
      endcase

      if (kill) begin
        state <= T_IDLE; v1 <= 1'b0; req_q <= 1'b0;
      end
    end
  end
endmodule
