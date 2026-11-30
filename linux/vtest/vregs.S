# SPDX-License-Identifier: Apache-2.0
        .text
        .globl _start, v_fill, v_dump, v_vlenb
_start: .option push
        .option norelax
        la   gp, __global_pointer$
        .option pop
        andi sp, sp, -16
        call cmain
# void v_fill(u64 seed): word w of the 64 words of v0..v31 = seed * 0x9e3779b97f4a7c15 + w * 0x0101010101010101
v_fill: li   t0, 0x9e3779b97f4a7c15
        mul  a0, a0, t0
        li   t1, 0x0101010101010101
        slli t3, t1, 4              # 16 * 0x0101...: from one group of eight registers to the next
        vsetivli t2, 16, e64, m8, ta, ma
        vid.v v24
        vmul.vx v24, v24, t1        # w * 0x0101..., w = 0..15
        vadd.vx v0, v24, a0         # words 0..15
        add  a0, a0, t3
        vadd.vx v8, v24, a0         # 16..31
        add  a0, a0, t3
        vadd.vx v16, v24, a0        # 32..47
        add  a0, a0, t3
        vadd.vx v24, v24, a0        # 48..63
        ret
# void v_dump(u64 *out)
v_dump: vs8r.v v0, (a0)
        addi a0, a0, 128
        vs8r.v v8, (a0)
        addi a0, a0, 128
        vs8r.v v16, (a0)
        addi a0, a0, 128
        vs8r.v v24, (a0)
        ret
v_vlenb: csrr a0, vlenb
        ret
