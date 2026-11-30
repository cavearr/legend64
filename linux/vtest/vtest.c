// SPDX-License-Identifier: Apache-2.0
// vtest: the vector extension under Linux, as /init of a one-file initramfs (no C library).
//   1. vector kernels (sw/vbench/kernels.S) against plain C
//   2. vector loads and stores on memory that has never been touched: every page is a page
//      fault in the middle of an instruction, which the kernel resolves and the instruction
//      resumes from vstart
//   3. three processes that each keep a pattern in all 32 vector registers while the timer
//      moves the processor between them: the kernel saves and restores the vector state
// Prints "VTEST PASS" or "VTEST FAIL <n>".
typedef unsigned long u64;
typedef unsigned long size_t;
void *v_memcpy(void *, const void *, size_t);
void *v_memset(void *, int, size_t);
size_t v_strlen(const char *);
void v_add32(int *, const int *, const int *, size_t);
int v_dot32(const int *, const int *, size_t);
void v_fill(u64 seed);                 // v0..v31 = a pattern made from the seed
void v_dump(u64 *out);                 // the 32 registers to memory (64 words)
u64 v_vlenb(void);

static long sc(long n, long a, long b, long c, long d, long e, long f) {
  register long a7 __asm__("a7") = n, a0 __asm__("a0") = a, a1 __asm__("a1") = b, a2 __asm__("a2") = c,
                a3 __asm__("a3") = d, a4 __asm__("a4") = e, a5 __asm__("a5") = f;
  __asm__ volatile("ecall" : "+r"(a0) : "r"(a7), "r"(a1), "r"(a2), "r"(a3), "r"(a4), "r"(a5) : "memory");
  return a0;
}
static void put(const char *s) { size_t n = 0; while (s[n]) n++; sc(64, 1, (long)s, n, 0, 0, 0); }
static void putn(u64 v) { char b[24]; int n = 23; b[23] = 0; do { b[--n] = '0' + v % 10; v /= 10; } while (v); put(b + n); }
static int fails;
static void check(const char *what, int ok) { put(what); put(ok ? ": ok\n" : ": FAILED\n"); fails += !ok; }

static u64 expect(u64 seed, int word) { return seed * 0x9e3779b97f4a7c15ul + (u64)word * 0x0101010101010101ul; }

static int child(u64 id) {
  static u64 got[64];
  for (int it = 0; it < 4; it++) {
    u64 seed = id * 1000 + it;
    v_fill(seed);
    for (volatile u64 i = 0; i < 150000; i++) ;      // long enough for the timer to take the processor away
    v_dump(got);
    for (int w = 0; w < 64; w++) if (got[w] != expect(seed, w)) return 1 + it;
  }
  return 0;
}

void cmain(void) {
  sc(40, (long)"devtmpfs", (long)"/dev", (long)"devtmpfs", 0, 0, 0);          // mount
  long fd = sc(56, -100, (long)"/dev/console", 2, 0, 0, 0);                   // openat: becomes 0
  sc(23, fd, 0, 0, 0, 0, 0); sc(23, fd, 0, 0, 0, 0, 0);                       // dup: 1 and 2
  put("\nvtest: vlenb = "); putn(v_vlenb()); put("\n");

  // 1. kernels
  static unsigned char a[4096], b[4096];
  static int x[256], y[256], z[256];
  u64 s = 99;
  for (int i = 0; i < 4096; i++) { s = s * 6364136223846793005ul + 1442695040888963407ul; a[i] = (s >> 33) | 1; }
  v_memcpy(b + 3, a + 5, 1000);
  int ok = 1; for (int i = 0; i < 1000; i++) ok &= b[3 + i] == a[5 + i];
  check("vtest: memcpy", ok);
  a[2000] = 0;
  check("vtest: strlen", v_strlen((char *)a + 7) == 1993);
  int dot = 0;
  for (int i = 0; i < 256; i++) { x[i] = a[i] * 3 - 100; y[i] = a[i + 300] - 77; dot += x[i] * y[i]; }
  v_add32(z, x, y, 256);
  ok = 1; for (int i = 0; i < 256; i++) ok &= z[i] == x[i] + y[i];
  check("vtest: add32", ok);
  check("vtest: dot32", v_dot32(x, y, 256) == dot);

  // 2. fresh pages
  unsigned char *m = (unsigned char *)sc(222, 0, 1 << 16, 3, 0x22, -1, 0);    // mmap, anonymous
  v_memset(m + 100, 0x5a, 40000);                                             // stores fault page after page
  ok = m[99] == 0 && m[40100] == 0;
  for (int i = 0; i < 40000; i++) ok &= m[100 + i] == 0x5a;
  check("vtest: stores into fresh pages", ok);
  unsigned char *m2 = (unsigned char *)sc(222, 0, 1 << 16, 3, 0x22, -1, 0);
  v_memcpy(b, m2 + 4090, 1000);                                               // loads fault too (zero pages)
  ok = 1; for (int i = 0; i < 1000; i++) ok &= b[i] == 0;
  check("vtest: loads from fresh pages", ok);

  // 3. three processes
  long pid[3];
  for (int i = 0; i < 3; i++) {
    pid[i] = sc(220, 17, 0, 0, 0, 0, 0);                                      // clone(SIGCHLD): fork
    if (pid[i] == 0) sc(93, child(i + 1), 0, 0, 0, 0, 0);
  }
  for (int i = 0; i < 3; i++) {
    int st = -1;
    sc(260, pid[i], (long)&st, 0, 0, 0, 0);                                   // wait4
    check("vtest: vector registers across preemption", st == 0);
  }
  if (fails) { put("VTEST FAIL "); putn(fails); put("\n"); } else put("VTEST PASS\n");
  for (;;) sc(101, (long)&(u64[2]){3600, 0}, 0, 0, 0, 0, 0);                  // nanosleep: init must not exit
}
