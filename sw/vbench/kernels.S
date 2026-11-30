# SPDX-License-Identifier: Apache-2.0
# Vector kernels for vbench.c, written as a compiler or a C library writes them.
        .text
        .globl v_on, v_memcpy, v_memset, v_strlen, v_add32, v_axpy32, v_daxpy, v_dot32
v_on:   li   t0, 0x600
        csrs mstatus, t0
        ret
# void *v_memcpy(void *d, const void *s, size_t n)
v_memcpy:
        mv   a3, a0
1:      vsetvli t0, a2, e8, m8, ta, ma
        vle8.v v8, (a1)
        add  a1, a1, t0
        sub  a2, a2, t0
        vse8.v v8, (a3)
        add  a3, a3, t0
        bnez a2, 1b
        ret
# void *v_memset(void *d, int c, size_t n)
v_memset:
        mv   a3, a0
        vsetvli t0, a2, e8, m8, ta, ma
        vmv.v.x v8, a1
1:      vsetvli t0, a2, e8, m8, ta, ma
        vse8.v v8, (a3)
        add  a3, a3, t0
        sub  a2, a2, t0
        bnez a2, 1b
        ret
# size_t v_strlen(const char *s)
v_strlen:
        mv   a3, a0
1:      vsetvli a1, x0, e8, m8, ta, ma
        vle8ff.v v8, (a3)
        csrr a1, vl
        vmseq.vi v0, v8, 0
        vfirst.m a2, v0
        add  a3, a3, a1
        bltz a2, 1b
        add  a0, a0, a1
        add  a3, a3, a2
        sub  a0, a3, a0
        ret
# void v_add32(int *c, const int *a, const int *b, size_t n)
v_add32:
1:      vsetvli t0, a3, e32, m8, ta, ma
        vle32.v v8, (a1)
        vle32.v v16, (a2)
        vadd.vv v8, v8, v16
        vse32.v v8, (a0)
        slli t1, t0, 2
        add  a0, a0, t1
        add  a1, a1, t1
        add  a2, a2, t1
        sub  a3, a3, t0
        bnez a3, 1b
        ret
# void v_axpy32(int *y, const int *x, int a, size_t n)      y += a * x
v_axpy32:
1:      vsetvli t0, a3, e32, m8, ta, ma
        vle32.v v8, (a1)
        vle32.v v16, (a0)
        vmacc.vx v16, a2, v8
        vse32.v v16, (a0)
        slli t1, t0, 2
        add  a0, a0, t1
        add  a1, a1, t1
        sub  a3, a3, t0
        bnez a3, 1b
        ret
# int v_dot32(const int *a, const int *b, size_t n)
v_dot32:
        vsetvli t0, x0, e32, m8, ta, ma
        vmv.v.i v24, 0
1:      vsetvli t0, a2, e32, m8, tu, ma
        vle32.v v8, (a0)
        vle32.v v16, (a1)
        vmacc.vv v24, v8, v16
        slli t1, t0, 2
        add  a0, a0, t1
        add  a1, a1, t1
        sub  a2, a2, t0
        bnez a2, 1b
        vsetvli t0, x0, e32, m8, ta, ma
        vmv.s.x v0, x0
        vredsum.vs v0, v24, v0
        vmv.x.s a0, v0
        ret
# void v_daxpy(double *y, const double *x, double a, size_t n)
v_daxpy:
1:      vsetvli t0, a2, e64, m8, ta, ma
        vle64.v v8, (a1)
        vle64.v v16, (a0)
        vfmacc.vf v16, fa0, v8
        vse64.v v16, (a0)
        slli t1, t0, 3
        add  a0, a0, t1
        add  a1, a1, t1
        sub  a2, a2, t0
        bnez a2, 1b
        ret
