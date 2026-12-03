// vdemo: the vector extension from a Linux program on legend64. No C library: system calls by hand.
// Build (no C library, the vector kernels of kernels.S):
//   riscv64-linux-gnu-gcc -O2 -march=rv64gc -mabi=lp64d -ffreestanding -fno-builtin -fno-stack-protector -fno-tree-loop-distribute-patterns -c vdemo.c
//   riscv64-linux-gnu-gcc -march=rv64gcv -mabi=lp64d -static -nostdlib -o vdemo vdemo.o vdemo_start.S kernels.S
#include <stddef.h>
void v_add32(int *, const int *, const int *, size_t);
void v_axpy32(int *, const int *, int, size_t);
int v_dot32(const int *, const int *, size_t);
void v_daxpy(double *, const double *, double, size_t);
void *v_memcpy(void *, const void *, size_t);
long v_vl(long avl); long v_vlenb(void);
static long sc(long n, long a, long b, long c) {
  register long a7 __asm__("a7") = n, a0 __asm__("a0") = a, a1 __asm__("a1") = b, a2 __asm__("a2") = c;
  __asm__ volatile("ecall" : "+r"(a0) : "r"(a7), "r"(a1), "r"(a2) : "memory");
  return a0;
}
struct ts { long s, ns; };
static size_t slen(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
static void out(const char *s) { sc(64, 1, (long)s, slen(s)); }
static void outn(long v, int w) { char b[24]; int i = 23; b[i] = 0; int neg = v < 0; if (neg) v = -v; do b[--i] = '0' + v % 10; while (v /= 10); if (neg) b[--i] = '-'; while (23 - i < w) b[--i] = ' '; out(b + i); }
static long us(void) { struct ts t; sc(113, 1, (long)&t, 0); return t.s * 1000000 + t.ns / 1000; }
#define NI __attribute__((noipa))
static NI void s_add32(int *c, const int *a, const int *b, size_t n) { for (size_t i = 0; i < n; i++) c[i] = a[i] + b[i]; }
static NI void s_axpy32(int *y, const int *x, int a, size_t n) { for (size_t i = 0; i < n; i++) y[i] += a * x[i]; }
static NI int s_dot32(const int *a, const int *b, size_t n) { int s = 0; for (size_t i = 0; i < n; i++) s += a[i] * b[i]; return s; }
static NI void s_daxpy(double *y, const double *x, double a, size_t n) { for (size_t i = 0; i < n; i++) y[i] += a * x[i]; }
static NI void s_copy(unsigned long *d, const unsigned long *s, size_t n) { for (size_t i = 0; i < n / 8; i++) d[i] = s[i]; }
#define N 4096
#define R 200
static int A[N], B[N], C[N], D[N]; static double X[N], Y[N], Z[N];
static int bad;
static int eq(const void *a, const void *b, size_t n) { const char *x = a, *y = b; while (n--) if (*x++ != *y++) return 0; return 1; }
static void row(const char *name, long ts, long tv, int same) { out(name); outn(ts, 9); outn(tv, 9); outn(ts * 10 / tv / 10, 6); out("."); outn(ts * 10 / tv % 10, 0); out(same ? "\n" : "  DIFFERENT\n"); bad |= !same; }
void main_(void) {
  long t0, t1, t2;
  out("vector registers: "); outn(v_vlenb() * 8, 0); out(" bits; 32-bit elements a pass at LMUL 8: "); outn(v_vl(1000), 0); out("\n\n");
  static int a[8] = {1, 2, 3, 4, 5, 6, 7, 8}, b[8] = {10, 20, 30, 40, 50, 60, 70, 80}, c[8];
  v_add32(c, a, b, 8);
  out("a      ="); for (int i = 0; i < 8; i++) outn(a[i], 4); out("\nb      ="); for (int i = 0; i < 8; i++) outn(b[i], 4);
  out("\nvadd.vv ="); for (int i = 0; i < 8; i++) outn(c[i], 4);
  out("\ndot (vmacc.vv, vredsum.vs) = "); outn(v_dot32(a, b, 8), 0); out("  (should be 2040)\n\n");
  unsigned long seed = 12345;
  for (int i = 0; i < N; i++) { seed = seed * 6364136223846793005ul + 1442695040888963407ul; A[i] = seed >> 20; B[i] = seed >> 40; X[i] = i * 0.37 - 5; Y[i] = Z[i] = 100.0 / (i + 1); }
  out("4096 elements, 200 passes   scalar us vector us  speed x\n");
  t0 = us(); for (int r = 0; r < R; r++) s_add32(C, A, B, N); t1 = us(); for (int r = 0; r < R; r++) v_add32(D, A, B, N); t2 = us();
  row("add    int32      ", t1 - t0, t2 - t1, eq(C, D, sizeof C));
  for (int i = 0; i < N; i++) C[i] = D[i] = i;
  t0 = us(); for (int r = 0; r < R; r++) s_axpy32(C, A, 7, N); t1 = us(); for (int r = 0; r < R; r++) v_axpy32(D, A, 7, N); t2 = us();
  row("y+=a*x int32      ", t1 - t0, t2 - t1, eq(C, D, sizeof C));
  int d1 = 0, d2 = 0;
  t0 = us(); for (int r = 0; r < R; r++) d1 += s_dot32(A, B, N); t1 = us(); for (int r = 0; r < R; r++) d2 += v_dot32(A, B, N); t2 = us();
  row("dot    int32      ", t1 - t0, t2 - t1, d1 == d2);
  t0 = us(); for (int r = 0; r < R; r++) s_daxpy(Y, X, 1e-3, N); t1 = us(); for (int r = 0; r < R; r++) v_daxpy(Z, X, 1e-3, N); t2 = us();
  row("y+=a*x double     ", t1 - t0, t2 - t1, eq(Y, Z, sizeof Y));
  t0 = us(); for (int r = 0; r < R; r++) s_copy((void *)C, (void *)A, sizeof A); t1 = us(); for (int r = 0; r < R; r++) v_memcpy(D, A, sizeof A); t2 = us();
  row("copy   16 KiB     ", t1 - t0, t2 - t1, eq(C, D, sizeof C));
  out(bad ? "\nFAIL\n" : "\nall results the same: PASS\n");
  sc(93, bad, 0, 0);
}
