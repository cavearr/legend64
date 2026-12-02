// SPDX-License-Identifier: Apache-2.0
// legend64_fpu: IEEE 754 single and double precision unit for the F and D extensions.
//
// Multi-cycle: the core holds the instruction steady from `start` until `done && accept`. The
// operands are captured as they come in the start cycle, and every later step works from
// registers, one wide operation to a cycle:
//
//   IDLE   capture the operands
//   UNP    unpack them; the combinational operations below finish here
//   PREP   FMA: the mantissa product, and how far the addend is to be shifted
//          divide, square root, conversions: set up; float to integer: the shift
//   ADD    FMA: the sum or the difference (both differences side by side, one carry chain deep)
//   DIV / SQRT   one bit a cycle
//        -> an exact unsigned integer INT with a binary scale: value = INT * 2^base
//   ALIGN  FMA: the addend shifted into place
//   F2I    float to integer: round and saturate what PREP shifted
//   NORM   find the leading one
//   NORM2  shift it to the top, keep 64 bits plus sticky
//   ROUND  the shift that makes a result below the smallest normal number denormal
//   ROUND2 round to the target format, detect overflow/underflow, pack, into a register
//   DONE   the result, until the core takes it
//
// fadd, fsub and fmul run through the fused multiply-add datapath (a*1+c, a*b+0), so there is
// one adder and one rounding path to get right. Compares, sign injection, min/max, classify,
// moves and the special cases (NaN, infinity, zero) are combinational on the captured operands
// and finish in the cycle after the start.

module legend64_fpu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,    // an FP operation is in the execute stage (level)
    input  logic        accept,   // the core takes the result this cycle
    input  logic [31:0] insn_i,
    input  logic [63:0] a_in,     // f[rs1]
    input  logic [63:0] b_in,     // f[rs2]
    input  logic [63:0] c_in,     // f[rs3]
    input  logic [63:0] x_i,      // x[rs1], for integer-to-float and fmv
    input  logic [2:0]  rm_i,     // resolved rounding mode; 6: round to odd (the vector unit's narrowing conversion)
    output logic        busy,     // a multi-cycle operation is in flight
    output logic        done,
    output logic [63:0] result,
    output logic [4:0]  flags     // {NV, DZ, OF, UF, NX}
);
  logic [63:0] a_raw, b_raw, c_raw, x_in;   // the operands, captured in the start cycle
  logic [31:0] insn;                        // and the instruction and rounding mode with them
  logic [2:0]  rm;
  localparam logic [2:0] RNE = 3'd0, RTZ = 3'd1, RDN = 3'd2, RUP = 3'd3, RMM = 3'd4, ROD = 3'd6;
  localparam logic [63:0] QNAN_D = 64'h7ff8_0000_0000_0000;
  localparam logic [63:0] QNAN_S = 64'hffff_ffff_7fc0_0000;

  typedef struct packed {
    logic               sign;
    logic signed [14:0] exp;   // unbiased exponent of the leading one
    logic [52:0]        mant;  // normalised, bit 52 set unless zero
    logic               zero, inf, nan, snan;
  } fp_t;

  function automatic fp_t unpack(input logic [63:0] raw, input logic dbl);
    fp_t         r;
    logic [31:0] r32;
    logic [10:0] e;
    logic [51:0] f;
    logic        ez, eo;
    logic [52:0] m;
    int          lz;
    r32 = (&raw[63:32]) ? raw[31:0] : 32'h7fc0_0000;  // singles must be NaN-boxed
    if (dbl) begin
      r.sign = raw[63]; e = raw[62:52]; f = raw[51:0]; ez = raw[62:52] == '0; eo = &raw[62:52];
    end else begin
      r.sign = r32[31]; e = {3'b0, r32[30:23]}; f = {r32[22:0], 29'b0}; ez = r32[30:23] == '0; eo = &r32[30:23];
    end
    r.zero = ez && f == '0;
    r.inf  = eo && f == '0;
    r.nan  = eo && f != '0;
    r.snan = r.nan && !f[51];
    if (ez) begin
      m = {1'b0, f};
      lz = 0;
      for (int i = 0; i <= 52; i++) if (m[i]) lz = 52 - i;   // the highest set bit wins
      r.mant = m << lz;
      r.exp  = 15'(1 - (dbl ? 1023 : 127) - lz);
    end else begin
      r.mant = {1'b1, f};
      r.exp  = 15'(int'(e) - (dbl ? 1023 : 127));
    end
    return r;
  endfunction

  // Round a normalised value (mant[63] is the leading one, weight 2^exp) to the target format.
  // The first half of rounding: a result below the smallest normal number is shifted right until
  // its exponent is the smallest one. Returns {sticky, the 64 bits kept}.
  function automatic logic [64:0] round_shift(input logic signed [14:0] exp, input logic [63:0] mant,
                                              input logic sticky, input logic dbl);
    int           emin, sh;
    logic [127:0] wide;
    emin = dbl ? -1022 : -126;
    sh = int'(exp) < emin ? emin - int'(exp) : 0;
    if (sh > 64) sh = 64;
    wide = {mant, 64'b0} >> sh;
    return {sticky | (|wide[63:0]), wide[127:64]};
  endfunction

  function automatic logic [68:0] round_pack(input logic sign, input logic signed [14:0] exp,
                                              input logic [63:0] mant, input logic sticky,
                                              input logic [63:0] md, input logic st_d,
                                              input logic dbl, input logic [2:0] rmode);
    int          emin, emax, bias, sh;
    logic        tiny_pre, rb, st, inc, rb_u, st_u, inc_u, carry_u, tiny, inexact, overflow, to_inf;
    logic [52:0] kept, kept_u;
    logic [10:0] biased;
    logic [62:0] mag_d;
    logic [30:0] mag_s;
    logic [63:0] res;
    logic [4:0]  fl;
    emin = dbl ? -1022 : -126;
    emax = dbl ? 1023 : 127;
    bias = dbl ? 1023 : 127;
    tiny_pre = int'(exp) < emin;
    sh = tiny_pre ? emin - int'(exp) : 0;
    if (sh > 64) sh = 64;
    if (dbl) begin
      kept = md[63:11]; rb = md[10]; st = (|md[9:0]) | st_d;
      kept_u = mant[63:11]; rb_u = mant[10]; st_u = (|mant[9:0]) | sticky;
    end else begin
      kept = {29'b0, md[63:40]}; rb = md[39]; st = (|md[38:0]) | st_d;
      kept_u = {29'b0, mant[63:40]}; rb_u = mant[39]; st_u = (|mant[38:0]) | sticky;
    end
    unique case (rmode)
      RNE: begin inc = rb & (st | kept[0]);   inc_u = rb_u & (st_u | kept_u[0]); end
      RTZ: begin inc = 1'b0;                  inc_u = 1'b0; end
      RDN: begin inc = sign & (rb | st);      inc_u = sign & (rb_u | st_u); end
      RUP: begin inc = !sign & (rb | st);     inc_u = !sign & (rb_u | st_u); end
      ROD: begin inc = 1'b0;                  inc_u = 1'b0; end
      default: begin inc = rb;                inc_u = rb_u; end
    endcase
    // round to odd: truncate, and an inexact result gets its last bit set
    if (rmode == ROD) kept[0] = kept[0] | rb | st;
    carry_u = inc_u && (dbl ? (&kept_u) : (&kept_u[23:0]));
    tiny    = tiny_pre && !(int'(exp) == emin - 1 && carry_u);
    inexact = rb | st;
    biased  = tiny_pre ? 11'd0 : 11'(int'(exp) + bias);
    // adding the increment to {exponent, fraction} lets a carry step the exponent naturally
    mag_d = {biased, kept[51:0]} + 63'(inc);
    mag_s = {biased[7:0], kept[22:0]} + 31'(inc);
    overflow = (int'(exp) > emax) || (dbl ? (&mag_d[62:52]) : (&mag_s[30:23]));
    to_inf = rmode == RNE || rmode == RMM || (rmode == RUP && !sign) || (rmode == RDN && sign);
    if (overflow) begin
      if (dbl) res = {sign, to_inf ? {11'h7ff, 52'b0} : {11'h7fe, {52{1'b1}}}};
      else     res = {32'hffff_ffff, sign, to_inf ? {8'hff, 23'b0} : {8'hfe, {23{1'b1}}}};
      fl = 5'b00101;
    end else begin
      res = dbl ? {sign, mag_d} : {32'hffff_ffff, sign, mag_s};
      fl  = {3'b000, tiny & inexact, inexact};
    end
    return {fl, res};
  endfunction

  // ------------------------------------------------------------------ decode
  logic        dbl;
  logic [4:0]  f5;
  logic [2:0]  f3;
  logic        op_fma_enc, op_fp;
  assign dbl = insn[25];
  assign f5  = insn[31:27];
  assign f3  = insn[14:12];
  assign op_fma_enc = insn[6:4] == 3'b100;        // fmadd, fmsub, fnmsub, fnmadd
  assign op_fp      = insn[6:0] == 7'b1010011;

  logic is_add, is_sub, is_mul, is_div, is_sqrt, is_sgnj, is_minmax, is_f2f, is_cmp, is_f2i, is_i2f,
        is_mvx_class, is_mvf, is_fma;
  assign is_add       = op_fp && f5 == 5'b00000;
  assign is_sub       = op_fp && f5 == 5'b00001;
  assign is_mul       = op_fp && f5 == 5'b00010;
  assign is_div       = op_fp && f5 == 5'b00011;
  assign is_sqrt      = op_fp && f5 == 5'b01011;
  assign is_sgnj      = op_fp && f5 == 5'b00100;
  assign is_minmax    = op_fp && f5 == 5'b00101;
  assign is_f2f       = op_fp && f5 == 5'b01000;
  assign is_cmp       = op_fp && f5 == 5'b10100;
  assign is_f2i       = op_fp && f5 == 5'b11000;
  assign is_i2f       = op_fp && f5 == 5'b11010;
  assign is_mvx_class = op_fp && f5 == 5'b11100;
  assign is_mvf       = op_fp && f5 == 5'b11110;
  assign is_fma       = op_fma_enc || is_add || is_sub || is_mul;

  // ------------------------------------------------------------------ operands
  fp_t A, B, C, Asrc;
  assign A    = unpack(a_raw, dbl);
  assign B    = unpack(b_raw, dbl);
  assign C    = unpack(c_raw, dbl);
  assign Asrc = unpack(a_raw, !dbl);   // fcvt.s.d / fcvt.d.s read the other format

  // FMA operand selection: result = (-1)^neg_p * (ma * mb) + (-1)^neg_c * mc
  // The captured operands, which everything sequenced works from
  fp_t         Aq, Bq, Cq, Asq;
  logic [63:0] x_q;

  fp_t  M1, M2, M3;
  logic p_sign, c_sign;
  always_comb begin
    M1 = Aq; M2 = Bq; M3 = Cq;
    if (is_add || is_sub) begin
      M2 = '0; M2.mant = 53'h10_0000_0000_0000;   // 1.0
      M3 = Bq;
    end
    p_sign = M1.sign ^ M2.sign ^ (op_fma_enc & insn[3]);          // fnmsub, fnmadd negate the product
    c_sign = M3.sign ^ (op_fma_enc ? insn[2] : is_sub);            // fmsub, fnmadd subtract c
    if (is_mul) begin
      M3 = '0; M3.zero = 1'b1;
      c_sign = p_sign;   // adding a like-signed zero leaves the product, including its zero sign
    end
  end
  logic p_zero;
  assign p_zero  = M1.zero | M2.zero;

  // The special cases are decided in the start cycle, from the operands as they arrive: the
  // same selection on A, B and C.
  fp_t  S1, S2, S3;
  logic sp_sign, sc_sign, p_inf, fma_nv, fma_nan, fma_inf;
  always_comb begin
    S1 = A; S2 = B; S3 = C;
    if (is_add || is_sub) begin
      S2 = '0; S2.mant = 53'h10_0000_0000_0000;
      S3 = B;
    end
    sp_sign = S1.sign ^ S2.sign ^ (op_fma_enc & insn[3]);
    sc_sign = S3.sign ^ (op_fma_enc ? insn[2] : is_sub);
    if (is_mul) begin
      S3 = '0; S3.zero = 1'b1;
      sc_sign = sp_sign;
    end
  end
  assign p_inf   = S1.inf | S2.inf;
  assign fma_nv  = S1.snan | S2.snan | S3.snan | (S1.inf & S2.zero) | (S1.zero & S2.inf) |
                   (p_inf & !S1.nan & !S2.nan & S3.inf & (sp_sign ^ sc_sign));
  assign fma_nan = S1.nan | S2.nan | S3.nan | fma_nv;
  assign fma_inf = p_inf | S3.inf;

  // ------------------------------------------------------------------ combinational results
  logic [63:0] comb_res;
  logic [4:0]  comb_fl;

  // compare helpers on raw encodings
  logic [63:0] a_cmp, b_cmp;
  logic        a_lt_b, a_eq_b;
  always_comb begin
    a_cmp = dbl ? a_raw : {32'b0, (&a_raw[63:32]) ? a_raw[31:0] : 32'h7fc0_0000};
    b_cmp = dbl ? b_raw : {32'b0, (&b_raw[63:32]) ? b_raw[31:0] : 32'h7fc0_0000};
    a_eq_b = (a_cmp == b_cmp) || (A.zero && B.zero);
    if (A.sign != B.sign) a_lt_b = A.sign && !(A.zero && B.zero);
    else if (!A.sign)     a_lt_b = a_cmp[62:0] < b_cmp[62:0];
    else                  a_lt_b = a_cmp[62:0] > b_cmp[62:0];
  end

  // float to integer, from the captured operand: the shift in S_PREP, into f2i_*_q; the
  // rounding and the saturation in S_F2I
  logic [63:0]  f2i_int_q;
  logic         f2i_rb_q, f2i_st_q;
  logic [127:0] f2i_wide;
  logic [63:0]  f2i_int;
  logic [64:0]  f2i_rnd;
  logic         f2i_rb, f2i_st, f2i_inc, f2i_unsigned, f2i_long, f2i_ovf;
  logic [63:0]  f2i_res;
  logic [4:0]   f2i_fl;
  logic         f2i_hi;
  logic [63:0]  f2i_v;
  int           f2i_sh;
  always_comb begin
    f2i_res = '0;
    f2i_fl  = '0;
    f2i_hi  = Aq.nan | !Aq.sign;   // NaN and positive overflow saturate high, negative low
    f2i_v   = '0;
    f2i_unsigned = insn[20];
    f2i_long     = insn[21];
    f2i_sh = 63 - int'(Aq.exp);
    if (f2i_sh > 127) f2i_sh = 127;
    if (f2i_sh < 0) f2i_sh = 0;
    f2i_wide = {Aq.mant, 11'b0, 64'b0} >> f2i_sh;
    f2i_int  = Aq.zero ? 64'b0 : f2i_wide[127:64];
    f2i_rb   = !Aq.zero & f2i_wide[63];
    f2i_st   = !Aq.zero & (|f2i_wide[62:0]);
    unique case (rm)
      RNE: f2i_inc = f2i_rb_q & (f2i_st_q | f2i_int_q[0]);
      RTZ: f2i_inc = 1'b0;
      RDN: f2i_inc = Aq.sign & (f2i_rb_q | f2i_st_q);
      RUP: f2i_inc = !Aq.sign & (f2i_rb_q | f2i_st_q);
      default: f2i_inc = f2i_rb_q;
    endcase
    f2i_rnd = {1'b0, f2i_int_q} + 65'(f2i_inc);
    // out of range for the destination type?
    f2i_ovf = Aq.nan | Aq.inf | (!Aq.zero && int'(Aq.exp) > 63);
    unique case ({f2i_long, f2i_unsigned})
      2'b00: f2i_ovf |= Aq.sign ? f2i_rnd > 65'h0_8000_0000 : f2i_rnd > 65'h0_7fff_ffff;
      2'b01: f2i_ovf |= Aq.sign ? f2i_rnd != 0 : f2i_rnd > 65'h0_ffff_ffff;
      2'b10: f2i_ovf |= Aq.sign ? f2i_rnd > 65'h0_8000_0000_0000_0000 : f2i_rnd > 65'h0_7fff_ffff_ffff_ffff;
      2'b11: f2i_ovf |= Aq.sign ? f2i_rnd != 0 : f2i_rnd[64];
    endcase
    if (f2i_ovf) begin
      unique case ({f2i_long, f2i_unsigned})
        2'b00: f2i_res = f2i_hi ? 64'h0000_0000_7fff_ffff : 64'hffff_ffff_8000_0000;
        2'b01: f2i_res = f2i_hi ? 64'hffff_ffff_ffff_ffff : 64'h0;
        2'b10: f2i_res = f2i_hi ? 64'h7fff_ffff_ffff_ffff : 64'h8000_0000_0000_0000;
        2'b11: f2i_res = f2i_hi ? 64'hffff_ffff_ffff_ffff : 64'h0;
      endcase
      f2i_fl = 5'b10000;
    end else begin
      f2i_v   = Aq.sign ? -f2i_rnd[63:0] : f2i_rnd[63:0];
      f2i_res = f2i_long ? f2i_v : {{32{f2i_v[31]}}, f2i_v[31:0]};
      f2i_fl  = {4'b0, f2i_rb_q | f2i_st_q};
    end
  end

  // classify
  logic [9:0] fclass;
  logic       a_sub;
  assign a_sub = dbl ? (a_raw[62:52] == '0 && !A.zero) : (a_cmp[30:23] == '0 && !A.zero);
  assign fclass = {A.nan & !A.snan, A.snan, !A.sign & A.inf, !A.sign & !A.inf & !A.nan & !A.zero & !a_sub,
                   !A.sign & a_sub, !A.sign & A.zero, A.sign & A.zero, A.sign & a_sub,
                   A.sign & !A.inf & !A.nan & !A.zero & !a_sub, A.sign & A.inf};

  logic comb_op;   // finishes in S_UNP
  // scratch values of the block below, given a value on every path so that none is a latch
  logic cb_s, cb_pick_a, cb_any_nan;
  always_comb begin
    comb_res = '0;
    comb_fl  = '0;
    comb_op  = 1'b1;
    cb_s = 1'b0; cb_pick_a = 1'b0; cb_any_nan = 1'b0;
    if (is_sgnj) begin
      cb_s = f3[1] ? A.sign ^ B.sign : f3[0] ? !B.sign : B.sign;
      comb_res = dbl ? {cb_s, a_raw[62:0]} : {32'hffff_ffff, cb_s, a_cmp[30:0]};
    end else if (is_minmax) begin
      comb_fl = {A.snan | B.snan, 4'b0};
      if (A.nan && B.nan) comb_res = dbl ? QNAN_D : QNAN_S;
      else begin
        if (A.nan) cb_pick_a = 1'b0;
        else if (B.nan) cb_pick_a = 1'b1;
        else cb_pick_a = f3[0] ? !a_lt_b && !(A.zero && B.zero && A.sign) : a_lt_b || (A.zero && B.zero && A.sign);
        comb_res = dbl ? (cb_pick_a ? a_raw : b_raw) : {32'hffff_ffff, cb_pick_a ? a_cmp[31:0] : b_cmp[31:0]};
      end
    end else if (is_cmp) begin
      cb_any_nan = A.nan | B.nan;
      unique case (f3[1:0])
        2'b10:   begin comb_res = 64'(!cb_any_nan && a_eq_b);             comb_fl = {A.snan | B.snan, 4'b0}; end
        2'b01:   begin comb_res = 64'(!cb_any_nan && a_lt_b);             comb_fl = {cb_any_nan, 4'b0}; end
        default: begin comb_res = 64'(!cb_any_nan && (a_lt_b || a_eq_b)); comb_fl = {cb_any_nan, 4'b0}; end
      endcase
    end else if (is_mvx_class) begin
      if (f3[0]) comb_res = {54'b0, fclass};
      else       comb_res = dbl ? a_raw : {{32{a_raw[31]}}, a_raw[31:0]};
    end else if (is_mvf) begin
      comb_res = dbl ? x_in : {32'hffff_ffff, x_in[31:0]};
    end else if (is_fma && (fma_nan || fma_inf)) begin
      comb_fl = {fma_nv, 4'b0};
      if (fma_nan) comb_res = dbl ? QNAN_D : QNAN_S;
      else begin
        cb_s = p_inf ? sp_sign : sc_sign;
        comb_res = dbl ? {cb_s, 11'h7ff, 52'b0} : {32'hffff_ffff, cb_s, 8'hff, 23'b0};
      end
    end else if (is_div && (A.nan || B.nan || A.inf || B.inf || A.zero || B.zero)) begin
      cb_s = A.sign ^ B.sign;
      if (A.nan || B.nan || (A.inf && B.inf) || (A.zero && B.zero)) begin
        comb_res = dbl ? QNAN_D : QNAN_S;
        comb_fl  = {A.snan | B.snan | (A.inf & B.inf) | (A.zero & B.zero), 4'b0};
      end else if (A.inf || B.zero) begin
        comb_res = dbl ? {cb_s, 11'h7ff, 52'b0} : {32'hffff_ffff, cb_s, 8'hff, 23'b0};
        comb_fl  = {1'b0, B.zero & !A.inf, 3'b0};
      end else begin
        comb_res = dbl ? {cb_s, 63'b0} : {32'hffff_ffff, cb_s, 31'b0};
      end
    end else if (is_sqrt && (A.nan || A.zero || A.inf || A.sign)) begin
      if (A.nan || (A.sign && !A.zero)) begin
        comb_res = dbl ? QNAN_D : QNAN_S;
        comb_fl  = {A.snan | !A.nan, 4'b0};
      end else begin
        comb_res = dbl ? a_raw : {32'hffff_ffff, a_cmp[31:0]};   // +-0 and +inf map to themselves
      end
    end else if (is_f2f && (Asrc.nan || Asrc.inf || Asrc.zero)) begin
      comb_fl = {Asrc.snan, 4'b0};
      if (Asrc.nan)      comb_res = dbl ? QNAN_D : QNAN_S;
      else if (Asrc.inf) comb_res = dbl ? {Asrc.sign, 11'h7ff, 52'b0} : {32'hffff_ffff, Asrc.sign, 8'hff, 23'b0};
      else               comb_res = dbl ? {Asrc.sign, 63'b0} : {32'hffff_ffff, Asrc.sign, 31'b0};
    end else if (is_i2f && (insn[21] ? x_in == '0 : x_in[31:0] == '0)) begin
      comb_res = dbl ? 64'b0 : {32'hffff_ffff, 32'b0};
    end else begin
      comb_op = 1'b0;
    end
  end

  // ------------------------------------------------------------------ sequenced datapath
  typedef enum logic [3:0] {S_IDLE, S_UNP, S_PREP, S_ALIGN, S_ADD, S_F2I, S_DIV, S_SQRT, S_NORM, S_NORM2, S_ROUND, S_ROUND2, S_DONE} state_e;
  state_e state;

  logic [105:0]       prod;
  logic [164:0]       int_q;    // exact magnitude
  logic signed [14:0] base_q;   // value = int_q * 2^base_q
  logic               sign_q, zsign_q;   // zsign_q: the sign of an exact zero
  logic [63:0]        res_q;    // the result, registered
  logic [4:0]         fl_q;
  logic [63:0]        n_mant;
  logic               n_sticky, n_zero;
  logic signed [14:0] n_exp;
  logic [6:0]         cnt;
  logic [57:0]        dv_q;
  logic [55:0]        dv_r;
  logic [111:0]       sq_n;
  logic [59:0]        sq_rem;
  logic [55:0]        sq_root;

  // FMA: the addend aligned to the product: the distance in S_PREP, beside the multiplication,
  // and the shift in S_ALIGN
  logic [7:0]         fma_dcl_q;
  logic signed [14:0] ep, fma_d;
  logic               fma_clamp;
  logic [7:0]         fma_dcl;
  logic [325:0]       c_sh;
  logic [163:0]       c_fr;
  always_comb begin
    ep        = M1.exp + M2.exp;
    fma_d     = ep - M3.exp + 15'sd56;
    fma_clamp = p_zero || (!M3.zero && fma_d < 0);
    fma_dcl   = fma_clamp ? 8'd0 : (fma_d > 15'sd163) ? 8'd163 : fma_d[7:0];
    c_sh      = {M3.zero ? 53'b0 : M3.mant, 110'b0, 163'b0} >> fma_dcl_q;
    c_fr      = {1'b0, c_sh[325:164], c_sh[163] | (|c_sh[162:0])};
  end
  logic [163:0]       c_fr_q;
  logic signed [14:0] fma_base_q;
  logic               p_sign_q, c_sign_q, p_zero_q;

  // FMA: the sum, or the difference (evaluated in S_ADD). Both differences are formed side by
  // side and the borrow of one picks between them, so the magnitude is one carry chain deep.
  logic [163:0]       p_fr;
  logic [164:0]       fma_sum, fma_pc, fma_cp, fma_mag;
  logic               fma_sub, fma_sign;
  always_comb begin
    p_fr    = {56'b0, p_zero_q ? 106'b0 : prod, 2'b0};
    fma_sub = p_sign_q ^ c_sign_q;
    fma_sum = {1'b0, p_fr} + {1'b0, c_fr_q};
    fma_pc  = {1'b0, p_fr} - {1'b0, c_fr_q};      // bit 164: the addend is the larger
    fma_cp  = {1'b0, c_fr_q} - {1'b0, p_fr};
    if (!fma_sub)         begin fma_mag = fma_sum; fma_sign = p_sign_q; end
    else if (fma_pc[164]) begin fma_mag = fma_cp;  fma_sign = c_sign_q; end
    else                  begin fma_mag = fma_pc;  fma_sign = p_sign_q; end
  end

  // integer to float magnitude (from the captured x)
  logic [63:0] i2f_val, i2f_mag;
  logic        i2f_neg;
  always_comb begin
    unique case (insn[21:20])
      2'b00:   i2f_val = {{32{x_q[31]}}, x_q[31:0]};
      2'b01:   i2f_val = {32'b0, x_q[31:0]};
      default: i2f_val = x_q;
    endcase
    i2f_neg = !insn[20] && i2f_val[63];
    i2f_mag = i2f_neg ? -i2f_val : i2f_val;
  end

  // normalise: the count of leading zeros in S_NORM, into nz_q; the shift in S_NORM2
  int           nz;
  logic [7:0]   nz_q;
  logic [164:0] n_shifted;
  always_comb begin
    nz = 165;
    for (int i = 0; i <= 164; i++) if (int_q[i]) nz = 164 - i;   // the highest set bit wins
    n_shifted = int_q << (nz_q == 8'd165 ? 8'd0 : nz_q);
  end

  // divide and square-root steps
  logic [56:0] dv_sub;
  logic [59:0] sq_t, sq_trial;
  assign dv_sub   = {1'b0, dv_r} - {4'b0, Bq.mant};
  assign sq_t     = {sq_rem[57:0], sq_n[111:110]};
  assign sq_trial = {2'b0, sq_root, 2'b01};

  assign busy = state != S_IDLE;

  logic [68:0] rp;
  logic [63:0] r_md;
  logic        r_std;
  assign rp = round_pack(sign_q, n_exp, n_mant, n_sticky, r_md, r_std, dbl, rm);

  always_comb begin
    done = 1'b0; result = '0; flags = '0;
    if (state == S_UNP && comb_op) begin
      done = 1'b1; result = comb_res; flags = comb_fl;
    end else if (state == S_DONE) begin
      done = 1'b1; result = res_q; flags = fl_q;
    end
  end

  // The mantissa product, in a block of its own without a reset, so that the register can
  // be the output register of an FPGA's multiplier block (which has no asynchronous reset).
  always_ff @(posedge clk) begin
    // (no reset: read only after S_PREP has loaded it; the reset need not reach those blocks)
    if (state == S_PREP && is_fma) prod <= M1.mant * M2.mant;
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state <= S_IDLE;
      a_raw <= '0; b_raw <= '0; c_raw <= '0; x_in <= '0; insn <= '0; rm <= '0;
      Aq <= '0; Bq <= '0; Cq <= '0; Asq <= '0; x_q <= '0;
      c_fr_q <= '0; fma_base_q <= '0; p_sign_q <= 1'b0; c_sign_q <= 1'b0; p_zero_q <= 1'b0;
      int_q <= '0; base_q <= '0; sign_q <= 1'b0; zsign_q <= 1'b0;
      n_mant <= '0; n_sticky <= 1'b0; n_zero <= 1'b0; n_exp <= '0;
      res_q <= '0; fl_q <= '0;
      nz_q <= '0; r_md <= '0; r_std <= 1'b0; f2i_int_q <= '0; f2i_rb_q <= 1'b0; f2i_st_q <= 1'b0; fma_dcl_q <= '0;
      cnt <= '0; dv_q <= '0; dv_r <= '0; sq_n <= '0; sq_rem <= '0; sq_root <= '0;
    end else begin
      unique case (state)
        S_IDLE: if (start) begin
          a_raw <= a_in; b_raw <= b_in; c_raw <= c_in; x_in <= x_i; insn <= insn_i; rm <= rm_i;
          state <= S_UNP;
        end
        S_UNP: begin
          if (comb_op) begin
            if (accept) state <= S_IDLE;
          end else begin
            Aq <= A; Bq <= B; Cq <= C; Asq <= Asrc; x_q <= x_in;
            state <= S_PREP;
          end
        end
        S_PREP: begin
          if (is_fma) begin        // the product is registered above
            fma_dcl_q  <= fma_dcl;
            fma_base_q <= fma_clamp ? M3.exp - 15'sd162 : ep - 15'sd106;
            p_sign_q   <= p_sign; c_sign_q <= c_sign; p_zero_q <= p_zero;
            state <= S_ALIGN;
          end else if (is_div) begin
            dv_r <= {3'b0, Aq.mant}; dv_q <= '0; cnt <= 7'd58;
            sign_q <= Aq.sign ^ Bq.sign;
            state <= S_DIV;
          end else if (is_sqrt) begin
            sq_n <= Aq.exp[0] ? {Aq.mant, 1'b0, 58'b0} : {1'b0, Aq.mant, 58'b0};
            sq_rem <= '0; sq_root <= '0; cnt <= 7'd56;
            sign_q <= 1'b0;
            state <= S_SQRT;
          end else if (is_i2f) begin
            int_q <= {101'b0, i2f_mag}; base_q <= '0; sign_q <= i2f_neg;
            state <= S_NORM;
          end else if (is_f2i) begin
            f2i_int_q <= f2i_int; f2i_rb_q <= f2i_rb; f2i_st_q <= f2i_st;
            state <= S_F2I;
          end else begin  // float to float
            int_q <= {112'b0, Asq.mant}; base_q <= Asq.exp - 15'sd52; sign_q <= Asq.sign;
            state <= S_NORM;
          end
        end
        S_ALIGN: begin
          c_fr_q <= c_fr;
          state  <= S_ADD;
        end
        S_F2I: begin
          res_q <= f2i_res; fl_q <= f2i_fl;
          state <= S_DONE;
        end
        S_ADD: begin
          int_q   <= fma_mag;
          base_q  <= fma_base_q;
          sign_q  <= fma_sign;
          zsign_q <= fma_sub ? rm == RDN : p_sign_q;
          state   <= S_NORM;
        end
        S_DIV: begin
          if (cnt == 0) begin
            int_q  <= {106'b0, dv_q, dv_r != '0};
            base_q <= Aq.exp - Bq.exp - 15'sd58;
            state  <= S_NORM;
          end else begin
            cnt <= cnt - 7'd1;
            if (!dv_sub[56]) begin dv_r <= {dv_sub[54:0], 1'b0}; dv_q <= {dv_q[56:0], 1'b1}; end
            else             begin dv_r <= {dv_r[54:0], 1'b0};   dv_q <= {dv_q[56:0], 1'b0}; end
          end
        end
        S_SQRT: begin
          if (cnt == 0) begin
            int_q  <= {108'b0, sq_root, sq_rem != '0};
            base_q <= $signed({Aq.exp[14], Aq.exp[14:1]}) - 15'sd56;   // floor(exp / 2) - 56
            state  <= S_NORM;
          end else begin
            cnt  <= cnt - 7'd1;
            sq_n <= {sq_n[109:0], 2'b0};
            if (sq_t >= sq_trial) begin sq_rem <= sq_t - sq_trial; sq_root <= {sq_root[54:0], 1'b1}; end
            else                  begin sq_rem <= sq_t;            sq_root <= {sq_root[54:0], 1'b0}; end
          end
        end
        S_NORM: begin
          nz_q  <= 8'(nz);
          state <= S_NORM2;
        end
        S_NORM2: begin
          n_zero   <= nz_q == 8'd165;
          n_mant   <= n_shifted[164:101];
          n_sticky <= |n_shifted[100:0];
          n_exp    <= base_q + 15'(164 - int'(nz_q));
          if (nz_q == 8'd165) sign_q <= zsign_q;   // an exact zero: only the FMA path gets here
          state    <= S_ROUND;
        end
        S_ROUND: begin
          {r_std, r_md} <= round_shift(n_exp, n_mant, n_sticky, dbl);
          state <= S_ROUND2;
        end
        S_ROUND2: begin
          if (n_zero) begin res_q <= dbl ? {sign_q, 63'b0} : {32'hffff_ffff, sign_q, 31'b0}; fl_q <= '0; end
          else        begin res_q <= rp[63:0]; fl_q <= rp[68:64]; end
          state <= S_DONE;
        end
        S_DONE: if (accept) state <= S_IDLE;
        default: state <= S_IDLE;
      endcase
    end
  end
endmodule
