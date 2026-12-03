        .globl _start, v_vl, v_vlenb
_start: .option push
        .option norelax
        la gp, __global_pointer$
        .option pop
        andi sp, sp, -16
        call main_
v_vl:   vsetvli a0, a0, e32, m8, ta, ma
        ret
v_vlenb: csrr a0, vlenb
        ret
