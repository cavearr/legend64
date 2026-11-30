// SPDX-License-Identifier: Apache-2.0
// Cycles of a few kernels written with the vector extension against the same in plain C (-O2,
// rv64gc), on legend64's testbench. Every pair is checked to give the same result.
#include <stddef.h>
#include "plat.h"
void v_on(void);
void *v_memcpy(void *, const void *, size_t);
void *v_memset(void *, int, size_t);
size_t v_strlen(const char *);
void v_add32(int *, const int *, const int *, size_t);
void v_axpy32(int *, const int *, int, size_t);
int v_dot32(const int *, const int *, size_t);
void v_daxpy(double *, const double *, double, size_t);
void *memcpy(void *, const void *, size_t);

static void putch(char c) { PLAT_PUTC = c; }
static void puts_(const char *s) { while (*s) putch(*s++); }
static void putn(unsigned long v, int w) {
  char b[24]; int n = 0;
  do { b[n++] = '0' + v % 10; v /= 10; } while (v);
  while (w-- > n) putch(' ');
  while (n) putch(b[--n]);
}
// the scalar side, as a C library and a compiler at -O2 do it
static __attribute__((noinline)) void s_memcpy(unsigned long *d, const unsigned long *s, size_t n) { for (size_t i = 0; i < n / 8; i++) d[i] = s[i]; }
static __attribute__((noinline)) void s_memset(unsigned long *d, unsigned long c, size_t n) { for (size_t i = 0; i < n / 8; i++) d[i] = c; }
static __attribute__((noinline)) size_t s_strlen(const char *s) {
  const unsigned long *p = (const unsigned long *)s;   // word at a time (the string is aligned here)
  for (;; p++) { unsigned long v = *p; if ((v - 0x0101010101010101ul) & ~v & 0x8080808080808080ul) break; }
  const char *q = (const char *)p; while (*q) q++; return q - s;
}
static __attribute__((noinline)) void s_add32(int *c, const int *a, const int *b, size_t n) { for (size_t i = 0; i < n; i++) c[i] = a[i] + b[i]; }
static __attribute__((noinline)) void s_axpy32(int *y, const int *x, int a, size_t n) { for (size_t i = 0; i < n; i++) y[i] += a * x[i]; }
static __attribute__((noinline)) int s_dot32(const int *a, const int *b, size_t n) { int s = 0; for (size_t i = 0; i < n; i++) s += a[i] * b[i]; return s; }
static __attribute__((noinline)) void s_daxpy(double *y, const double *x, double a, size_t n) { for (size_t i = 0; i < n; i++) y[i] += a * x[i]; }

#define N 1024
static unsigned long A[N / 8 + 2], B[N / 8 + 2], C[N / 8 + 2], D[N / 8 + 2];
static double X[128], Y[128], Z[128];
static int bad;
static void row(const char *name, unsigned long cs, unsigned long cv, int same) {
  puts_(name); putn(cs, 8); putn(cv, 8); putn(cs * 100 / cv, 6); puts_(same ? "\n" : "  DIFFERENT\n");
  bad |= !same;
}
static int eq(const void *a, const void *b, size_t n) { const char *x = a, *y = b; while (n--) if (*x++ != *y++) return 0; return 1; }

int main(void) {
  unsigned long t0, t1, t2, seed = 12345;
  v_on();
  for (int i = 0; i < N / 8 + 2; i++) { seed = seed * 6364136223846793005ul + 1442695040888963407ul; A[i] = seed | 0x0101010101010101ul; B[i] = seed >> 7; }
  for (int i = 0; i < 128; i++) { X[i] = i * 0.37 - 5; Y[i] = Z[i] = 100.0 / (i + 1); }
  puts_("kernel          scalar  vector  speed %\n");
  t0 = plat_cycles(); s_memcpy(C, A, N); t1 = plat_cycles(); v_memcpy(D, A, N); t2 = plat_cycles();
  row("memcpy 1024   ", t1 - t0, t2 - t1, eq(C, D, N));
  t0 = plat_cycles(); s_memset(C, 0x5a5a5a5a5a5a5a5aul, N); t1 = plat_cycles(); v_memset(D, 0x5a, N); t2 = plat_cycles();
  row("memset 1024   ", t1 - t0, t2 - t1, eq(C, D, N));
  ((char *)A)[1000] = 0;
  t0 = plat_cycles(); size_t l1 = s_strlen((char *)A); t1 = plat_cycles(); size_t l2 = v_strlen((char *)A); t2 = plat_cycles();
  row("strlen 1000   ", t1 - t0, t2 - t1, l1 == l2 && l1 == 1000);
  t0 = plat_cycles(); s_add32((int *)C, (int *)A, (int *)B, 256); t1 = plat_cycles(); v_add32((int *)D, (int *)A, (int *)B, 256); t2 = plat_cycles();
  row("add32 256     ", t1 - t0, t2 - t1, eq(C, D, N));
  memcpy(C, B, N); memcpy(D, B, N);
  t0 = plat_cycles(); s_axpy32((int *)C, (int *)A, 77, 256); t1 = plat_cycles(); v_axpy32((int *)D, (int *)A, 77, 256); t2 = plat_cycles();
  row("axpy32 256    ", t1 - t0, t2 - t1, eq(C, D, N));
  t0 = plat_cycles(); int d1 = s_dot32((int *)A, (int *)B, 256); t1 = plat_cycles(); int d2 = v_dot32((int *)A, (int *)B, 256); t2 = plat_cycles();
  row("dot32 256     ", t1 - t0, t2 - t1, d1 == d2);
  t0 = plat_cycles(); s_daxpy(Y, X, 1.5, 128); t1 = plat_cycles(); v_daxpy(Z, X, 1.5, 128); t2 = plat_cycles();
  row("daxpy 128     ", t1 - t0, t2 - t1, eq(Y, Z, sizeof Y));
  return bad;
}
