// SPDX-License-Identifier: Apache-2.0
// legend64_bm: the bit-manipulation instructions of Zba, Zbb, Zbs and Zbc, Zicond, and the scalar cryptography
// of Zbkb, Zbkc, Zbkx, Zknd, Zkne and Zknh, for RV64.
//
// Two kinds. The quick ones (shifted adds, the logic with a complement, minimum and maximum, rotates, sign
// and zero extension, the single-bit operations, orc.b, rev8, brev8, the packs, czero) are made from the
// operands as the core's own ALU makes its results, in the cycle the instruction is in X: `fast` says the
// instruction is one, and `fast_out` is its result. The others (the counts, the carry-less multiplies, xperm,
// AES and SHA-2) are made from operands the core has put in registers, as it does for a multiply, and take
// the multiply's cycles: `slow`, and `slow_out` from aq and bq.
//
// The decode is of the 32-bit instruction alone and is complete: an encoding that is neither kind is not
// one of these extensions' (the core decides what it is, or that it is illegal).
module legend64_bm (
    input  logic [31:0] ir,
    input  logic [63:0] a,        // rs1
    input  logic [63:0] b,        // rs2
    output logic        fast,
    output logic [63:0] fast_out,
    input  logic [63:0] aq,       // rs1 and rs2 from registers
    input  logic [63:0] bq,
    output logic        slow,
    output logic [63:0] slow_out
);
  logic [6:0]  opc, f7;
  logic [2:0]  f3;
  logic [5:0]  top6, sh6;
  logic [4:0]  r2;
  logic        op, op32, opi, opi32;
  assign opc = ir[6:0];
  assign f3 = ir[14:12];
  assign f7 = ir[31:25];
  assign top6 = ir[31:26];
  assign sh6 = ir[25:20];
  assign r2 = ir[24:20];
  assign op    = opc == 7'b0110011;
  assign op32  = opc == 7'b0111011;
  assign opi   = opc == 7'b0010011;
  assign opi32 = opc == 7'b0011011;

  // ------------------------------------------------------------------ which instruction
  logic i_shadd, i_shadduw, i_adduw, i_zexth, i_slliuw, i_logn, i_minmax, i_rot, i_rotw, i_sext, i_bit, i_bext,
        i_orcb, i_rev8, i_czero, i_cnt, i_cntw, i_clmul;
  logic rot_imm, bit_imm;
  logic i_pack, i_packh, i_packw, i_brev8, i_xperm, i_aes, i_aesim, i_aesks1, i_aesks2, i_sha;
  assign i_pack    = op   && f7 == 7'b0000100 && f3 == 3'b100;
  assign i_packh   = op   && f7 == 7'b0000100 && f3 == 3'b111;
  assign i_packw   = op32 && f7 == 7'b0000100 && f3 == 3'b100;        // zext.h is this with rs2 = x0
  assign i_brev8   = opi  && f3 == 3'b101 && ir[31:20] == 12'h687;
  assign i_xperm   = op   && f7 == 7'b0010100 && (f3 == 3'b010 || f3 == 3'b100);                    // xperm4, xperm8
  // aes64es 0011001, aes64esm 0011011, aes64ds 0011101, aes64dsm 0011111: bit 27 the inverse, bit 26 the mix
  assign i_aes     = op   && f3 == 3'b000 && f7[6:3] == 4'b0011 && f7[0];
  assign i_aesks2  = op   && f3 == 3'b000 && f7 == 7'b0111111;
  assign i_aesim   = opi  && f3 == 3'b001 && ir[31:20] == 12'h300;
  assign i_aesks1  = opi  && f3 == 3'b001 && ir[31:24] == 8'h31 && ir[23:20] <= 4'ha;
  assign i_sha     = opi  && f3 == 3'b001 && ir[31:23] == 9'b000100000;                             // 0x100 .. 0x107
  assign i_shadd   = op   && f7 == 7'b0010000 && (f3 == 3'b010 || f3 == 3'b100 || f3 == 3'b110);
  assign i_shadduw = op32 && f7 == 7'b0010000 && (f3 == 3'b010 || f3 == 3'b100 || f3 == 3'b110);
  assign i_adduw   = op32 && f7 == 7'b0000100 && f3 == 3'b000;
  assign i_zexth   = 1'b0;   // (packw with rs2 = x0)
  assign i_slliuw  = opi32 && f3 == 3'b001 && top6 == 6'b000010;
  assign i_logn    = op   && f7 == 7'b0100000 && (f3 == 3'b111 || f3 == 3'b110 || f3 == 3'b100);   // andn, orn, xnor
  assign i_minmax  = op   && f7 == 7'b0000101 && f3[2];                                             // min, minu, max, maxu
  assign rot_imm   = (opi && f3 == 3'b101 && top6 == 6'b011000) || (opi32 && f3 == 3'b101 && f7 == 7'b0110000);
  assign i_rot     = (op   && f7 == 7'b0110000 && (f3 == 3'b001 || f3 == 3'b101)) || (opi && f3 == 3'b101 && top6 == 6'b011000);
  assign i_rotw    = (op32 && f7 == 7'b0110000 && (f3 == 3'b001 || f3 == 3'b101)) || (opi32 && f3 == 3'b101 && f7 == 7'b0110000);
  assign i_sext    = opi  && f3 == 3'b001 && f7 == 7'b0110000 && (r2 == 5'd4 || r2 == 5'd5);        // sext.b, sext.h
  // bset 001010, bclr 010010, binv 011010 (f3 001); bext 010010 (f3 101); the register forms have bit 25 clear
  assign bit_imm   = opi;
  assign i_bit     = ((op && !ir[25]) || opi) && f3 == 3'b001 && (top6 == 6'b001010 || top6 == 6'b010010 || top6 == 6'b011010);
  assign i_bext    = ((op && !ir[25]) || opi) && f3 == 3'b101 && top6 == 6'b010010;
  assign i_orcb    = opi  && f3 == 3'b101 && ir[31:20] == 12'h287;
  assign i_rev8    = opi  && f3 == 3'b101 && ir[31:20] == 12'h6b8;
  assign i_czero   = op   && f7 == 7'b0000111 && (f3 == 3'b101 || f3 == 3'b111);                    // czero.eqz, czero.nez
  assign i_cnt     = opi   && f3 == 3'b001 && f7 == 7'b0110000 && r2 <= 5'd2;                       // clz, ctz, cpop
  assign i_cntw    = opi32 && f3 == 3'b001 && f7 == 7'b0110000 && r2 <= 5'd2;
  assign i_clmul   = op   && f7 == 7'b0000101 && (f3 == 3'b001 || f3 == 3'b010 || f3 == 3'b011);    // clmul, clmulr, clmulh

  assign fast = i_shadd || i_shadduw || i_adduw || i_zexth || i_slliuw || i_logn || i_minmax || i_rot || i_rotw ||
                i_sext || i_bit || i_bext || i_orcb || i_rev8 || i_czero || i_pack || i_packh || i_packw || i_brev8;
  assign slow = i_cnt || i_cntw || i_clmul || i_xperm || i_aes || i_aesks2 || i_aesim || i_aesks1 || i_sha;

  // ------------------------------------------------------------------ the quick results
  logic [63:0] a_uw, sum, rot_q, bit_mask, mm, orcb, rev8, brev8;
  logic [31:0] rotw_q;
  logic [5:0]  rot_n, rot_r, bit_n;
  logic        lt;
  assign a_uw = {32'b0, a[31:0]};
  // sh1add, sh2add, sh3add and add.uw: rs1 (or its low word) shifted by 0 to 3, plus rs2
  assign sum  = (((i_shadduw || i_adduw) ? a_uw : a) << (i_adduw ? 2'd0 : f3[2:1])) + b;
  // a rotate to the right by rot_r: a rotate to the left by n is one to the right by the width less n
  assign rot_n = rot_imm ? sh6 : b[5:0];
  assign rot_r = f3 == 3'b101 ? rot_n : 6'd0 - rot_n;
  assign rot_q  = 64'({a, a} >> rot_r);
  assign rotw_q = 32'({a[31:0], a[31:0]} >> rot_r[4:0]);
  assign bit_n    = bit_imm ? sh6 : b[5:0];
  assign bit_mask = 64'd1 << bit_n;
  assign lt   = f3[0] ? a < b : $signed(a) < $signed(b);
  assign mm   = (lt ^ f3[1]) ? a : b;                      // min: the lesser; max: the other
  always_comb for (int i = 0; i < 8; i++) begin
    orcb[8*i+:8] = {8{|a[8*i+:8]}};
    rev8[8*i+:8] = a[8*(7-i)+:8];
    for (int j = 0; j < 8; j++) brev8[8*i+j] = a[8*i+7-j];
  end
  always_comb begin
    fast_out = sum;                                        // the shifted adds
    if (i_zexth)       fast_out = {48'b0, a[15:0]};
    else if (i_slliuw) fast_out = a_uw << sh6;
    else if (i_logn)   fast_out = f3 == 3'b111 ? a & ~b : f3 == 3'b110 ? a | ~b : ~(a ^ b);
    else if (i_minmax) fast_out = mm;
    else if (i_rot)    fast_out = rot_q;
    else if (i_rotw)   fast_out = {{32{rotw_q[31]}}, rotw_q};
    else if (i_sext)   fast_out = r2[0] ? {{48{a[15]}}, a[15:0]} : {{56{a[7]}}, a[7:0]};
    else if (i_bit)    fast_out = top6[4:3] == 2'b01 ? a | bit_mask : top6[4:3] == 2'b10 ? a & ~bit_mask : a ^ bit_mask;
    else if (i_bext)   fast_out = {63'b0, a[bit_n]};
    else if (i_orcb)   fast_out = orcb;
    else if (i_rev8)   fast_out = rev8;
    else if (i_pack)   fast_out = {b[31:0], a[31:0]};
    else if (i_packh)  fast_out = {48'b0, b[7:0], a[7:0]};
    else if (i_packw)  fast_out = {{32{b[15]}}, b[15:0], a[15:0]};
    else if (i_brev8)  fast_out = brev8;
    else if (i_czero)  fast_out = ((b == 64'd0) ^ f3[1]) ? 64'd0 : a;   // eqz: zero if rs2 is zero; nez: if it is not
  end

  // ------------------------------------------------------------------ the others, from registers
  // (declared before their use: Vivado takes a name used before its declaration as a new wire)
  logic [63:0]  xp4, xp8, aes_out, sha;
  logic [31:0]  ks1;
  logic [63:0]  cnt_in, cnt_rev;
  logic [6:0]   lead, pop;
  logic [127:0] clm;
  always_comb begin
    // the word forms count in the low 32 bits: put them at the top, with ones below for the zeros' count
    // to stop at (clz) -- or zeros above for ctz, which then stops at bit 32 by a one put there
    cnt_in = aq;
    if (slow && opi32) cnt_in = r2 == 5'd0 ? {aq[31:0], 32'hffff_ffff} : r2 == 5'd1 ? {32'h0000_0001, aq[31:0]} : {32'b0, aq[31:0]};
    // ctz is clz of the bits in the other order
    for (int i = 0; i < 64; i++) cnt_rev[i] = cnt_in[63 - i];
    lead = 7'd64;
    for (int i = 0; i < 64; i++) if ((r2 == 5'd1 ? cnt_rev[i] : cnt_in[i])) lead = 7'(63 - i);
    pop = 7'd0;                                     // (a loop: Vivado's $countones wants a constant)
    for (int i = 0; i < 64; i++) pop += 7'(cnt_in[i]);
    clm = '0;
    for (int i = 0; i < 64; i++) if (bq[i]) clm ^= {64'b0, aq} << i;
    if (i_clmul)       slow_out = f3 == 3'b001 ? clm[63:0] : f3 == 3'b011 ? clm[127:64] : clm[126:63];
    else if (i_xperm)  slow_out = f3 == 3'b010 ? xp4 : xp8;
    else if (i_aes || i_aesim) slow_out = aes_out;
    else if (i_aesks1) slow_out = {ks1, ks1};
    else if (i_aesks2) slow_out = {aq[63:32] ^ bq[31:0] ^ bq[63:32], aq[63:32] ^ bq[31:0]};
    else if (i_sha)    slow_out = sha;
    else               slow_out = {57'b0, r2 == 5'd2 ? pop : lead};
  end

  // ---- xperm4 and xperm8: each nibble (byte) of rs2 picks a nibble (byte) of rs1, or zero if there is none such
  always_comb begin
    for (int i = 0; i < 16; i++) xp4[4*i+:4] = aq[4*bq[4*i+:4]+:4];
    for (int i = 0; i < 8; i++)  xp8[8*i+:8] = bq[8*i+3+:5] == 5'd0 ? aq[8*bq[8*i+:3]+:8] : 8'h00;
  end

  // ---- AES: the S-box and its inverse as tables, the column mixes over GF(2^8)
  localparam logic [2047:0] SBOX  = 2048'h16bb54b00f2d99416842e6bf0d89a18cdf2855cee9871e9b948ed9691198f8e1_9e1dc186b95735610ef6034866b53e708a8bbd4b1f74dde8c6b4a61c2e2578ba_08ae7a65eaf4566ca94ed58d6d37c8e779e4959162acd3c25c2406490a3a32e0_db0b5ede14b8ee4688902a22dc4f816073195d643d7ea7c41744975fec130ccd_d2f3ff1021dab6bcf5389d928f40a351a89f3c507f02f94585334d43fbaaefd0_cf584c4a39becb6a5bb1fc20ed00d153842fe329b3d63b52a05a6e1b1a2c8309_75b227ebe28012079a059618c323c7041531d871f1e5a534ccf73f362693fdb7_c072a49cafa2d4adf04759fa7dc982ca76abd7fe2b670130c56f6bf27b777c63;
  localparam logic [2047:0] ISBOX = 2048'h7d0c2155631469e126d677ba7e042b17619953833cbbebc8b0f52aae4d3be0a0_ef9cc9939f7ae52d0d4ab519a97f51605fec8027591012b131c7078833a8dd1f_f45acd78fec0db9a2079d2c64b3e56fc1bbe18aa0e62b76f89c5291d711af147_6edf751ce837f9e28535ade72274ac9673e6b4f0cecff297eadc674f4111913a_6b8a130103bdafc1020f3fca8f1e2cd00645b3b80558e4f70ad3bc8c00abd890_849d8da75746155edab9edfd5048706c92b6655dcc5ca4d41698688664f6f872_25d18b6d49a25b76b224d92866a12e084ec3fa420b954cee3d23c2a632947b54_cbe9dec444438e3487ff2f9b8239e37cfbd7f3819ea340bf38a53630d56a0952;
  function automatic logic [7:0] xt(input logic [7:0] v);          // times x
    return {v[6:0], 1'b0} ^ (v[7] ? 8'h1b : 8'h00);
  endfunction
  function automatic logic [7:0] gf(input logic [7:0] v, input logic [3:0] k);
    logic [7:0] r, t;
    r = 8'h00; t = v;
    for (int i = 0; i < 4; i++) begin if (k[i]) r ^= t; t = xt(t); end
    return r;
  endfunction
  function automatic logic [31:0] mixf(input logic [31:0] c);
    return {gf(c[7:0], 4'h3) ^ c[15:8] ^ c[23:16] ^ gf(c[31:24], 4'h2),
            c[7:0] ^ c[15:8] ^ gf(c[23:16], 4'h2) ^ gf(c[31:24], 4'h3),
            c[7:0] ^ gf(c[15:8], 4'h2) ^ gf(c[23:16], 4'h3) ^ c[31:24],
            gf(c[7:0], 4'h2) ^ gf(c[15:8], 4'h3) ^ c[23:16] ^ c[31:24]};
  endfunction
  function automatic logic [31:0] mixi(input logic [31:0] c);
    return {gf(c[7:0], 4'hb) ^ gf(c[15:8], 4'hd) ^ gf(c[23:16], 4'h9) ^ gf(c[31:24], 4'he),
            gf(c[7:0], 4'hd) ^ gf(c[15:8], 4'h9) ^ gf(c[23:16], 4'he) ^ gf(c[31:24], 4'hb),
            gf(c[7:0], 4'h9) ^ gf(c[15:8], 4'he) ^ gf(c[23:16], 4'hb) ^ gf(c[31:24], 4'hd),
            gf(c[7:0], 4'he) ^ gf(c[15:8], 4'hb) ^ gf(c[23:16], 4'hd) ^ gf(c[31:24], 4'h9)};
  endfunction
  logic        aes_inv, aes_mix;
  logic [63:0] aes_sr, aes_sb, aes_mi;
  logic [31:0] ks_in, ks_sb;
  logic [7:0]  rcon;
  assign aes_inv = ir[27];
  assign aes_mix = ir[26];
  always_comb begin
    // the rows shifted: the low half of the state made of rs2 (above) and rs1
    aes_sr = aes_inv ? {bq[31:24], bq[55:48], aq[15:8], aq[39:32], aq[63:56], bq[23:16], bq[47:40], aq[7:0]}
                     : {aq[31:24], bq[55:48], bq[15:8], aq[39:32], bq[63:56], bq[23:16], aq[47:40], aq[7:0]};
    for (int i = 0; i < 8; i++) aes_sb[8*i+:8] = aes_inv ? ISBOX[8*aes_sr[8*i+:8]+:8] : SBOX[8*aes_sr[8*i+:8]+:8];
    // one column mix serves aes64esm, aes64dsm (of the substituted bytes) and aes64im (of rs1)
    aes_mi = i_aesim ? aq : aes_sb;
    if (i_aesim)      aes_out = {mixi(aes_mi[63:32]), mixi(aes_mi[31:0])};
    else if (aes_mix) aes_out = aes_inv ? {mixi(aes_mi[63:32]), mixi(aes_mi[31:0])} : {mixf(aes_mi[63:32]), mixf(aes_mi[31:0])};
    else              aes_out = aes_sb;
    // aes64ks1i: the high word of rs1, rotated by a byte unless the round is 10, substituted, with the round constant
    ks_in = ir[23:20] == 4'ha ? aq[63:32] : {aq[39:32], aq[63:40]};
    for (int i = 0; i < 4; i++) ks_sb[8*i+:8] = SBOX[8*ks_in[8*i+:8]+:8];
    unique case (ir[23:20])
      4'h0: rcon = 8'h01; 4'h1: rcon = 8'h02; 4'h2: rcon = 8'h04; 4'h3: rcon = 8'h08; 4'h4: rcon = 8'h10;
      4'h5: rcon = 8'h20; 4'h6: rcon = 8'h40; 4'h7: rcon = 8'h80; 4'h8: rcon = 8'h1b; 4'h9: rcon = 8'h36;
      default: rcon = 8'h00;
    endcase
    ks1 = ks_sb ^ {24'b0, rcon};
  end

  // ---- SHA-2: sums of rotates and shifts; the SHA-256 ones on the low word, sign-extended
  function automatic logic [31:0] r32(input logic [31:0] v, input int n); return (v >> n) | (v << (32 - n)); endfunction
  function automatic logic [63:0] r64(input logic [63:0] v, input int n); return (v >> n) | (v << (64 - n)); endfunction
  logic [31:0] s256, w;
  assign w = aq[31:0];
  always_comb begin
    unique case (ir[21:20])
      2'd0: s256 = r32(w, 2) ^ r32(w, 13) ^ r32(w, 22);     // sum0
      2'd1: s256 = r32(w, 6) ^ r32(w, 11) ^ r32(w, 25);     // sum1
      2'd2: s256 = r32(w, 7) ^ r32(w, 18) ^ (w >> 3);       // sig0
      default: s256 = r32(w, 17) ^ r32(w, 19) ^ (w >> 10);  // sig1
    endcase
    unique case (ir[22:20])
      3'd4: sha = r64(aq, 28) ^ r64(aq, 34) ^ r64(aq, 39);  // sha512sum0
      3'd5: sha = r64(aq, 14) ^ r64(aq, 18) ^ r64(aq, 41);  // sha512sum1
      3'd6: sha = r64(aq, 1) ^ r64(aq, 8) ^ (aq >> 7);      // sha512sig0
      3'd7: sha = r64(aq, 19) ^ r64(aq, 61) ^ (aq >> 6);    // sha512sig1
      default: sha = {{32{s256[31]}}, s256};
    endcase
  end
endmodule
