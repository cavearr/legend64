#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Random vector programs for legend64, to be run in lockstep with QEMU.

usage: gen_vrandom.py <seed> <steps> [group ...] > test.S

Every step sets its own vtype and vl, sometimes a rounding mode or a vstart, and then runs one
vector instruction with operands that the specification allows. Nothing is checked by the
program itself: scripts/lockstep_qemu.py compares every register after every instruction.
Groups (default: all but fault and the fuzz groups): int fixed mul div mask perm fp fpconv mem cfg fault fuzz fuzzmem
"irq" is not a kind of step: it turns the timer interrupt on, at short and varying distances, in
an otherwise identical program (scripts/vintr_legend64.sh compares the two runs).
"fuzz" is any encoding of the vector arithmetic opcode at all, legal or not; "fuzzmem" the same
for unit-stride and strided loads and stores.
"fault" makes loads and stores through a second mapping of the data (data accesses are translated:
MPRV with the user's privilege, which is what mret leaves in MPP) whose second page comes and goes, so that they stop at
page faults in the middle and resume from vstart, or (fault-only-first) come back shorter.
"""
import random, struct, sys

seed, steps = int(sys.argv[1]), int(sys.argv[2])
groups = set(sys.argv[3:]) or {"int", "fixed", "mul", "div", "mask", "perm", "fp", "fpconv", "mem", "cfg"}
irq = "irq" in groups
groups.discard("irq")
if not groups: groups = {"int", "fixed", "mul", "div", "mask", "perm", "fp", "fpconv", "mem", "cfg"}
if "all" in groups: groups = {"int", "fixed", "mul", "div", "mask", "perm", "fp", "fpconv", "mem", "cfg", "fault"}
R = random.Random(seed)
VLEN = 128
out = []
emit = out.append

XPOOL = [5, 6, 7, 8, 9, 13, 14, 15, 16, 17, 28, 29]   # scalars; a0 base, a1 stride, a2 scratch, t5/t6 scratch
FPOOL = list(range(8))
LMULS = {-3: "mf8", -2: "mf4", -1: "mf2", 0: "m1", 1: "m2", 2: "m4", 3: "m8"}

def size(lg): return 1 << lg if lg > 0 else 1
def overlap(a, sa, b, sb): return a < b + sb and b < a + sa

V0 = [False]   # this step uses v0 as its mask (or carry, or selector): no operand may be v0 then

def pick(lg, avoid=(), no_v0=False):
    """a register group of 2^lg registers that touches none of the (register, size) pairs"""
    s = size(lg)
    for _ in range(200):
        r = R.randrange(0, 32, s)
        if (no_v0 or V0[0]) and r == 0: continue
        if any(overlap(r, s, a, sa) for a, sa in avoid): continue
        return r
    raise RuntimeError("no register")

def xval():
    k = R.random()
    if k < 0.2: return R.choice([0, 1, -1, 2, 7, 8, 15, 16, 31, 32, 63, 64, 127, 128, 255, 0x7fff, 0x8000, 0x7fffffff, 0x80000000, 0xffffffff, 1 << 63, (1 << 63) - 1])
    if k < 0.4: return R.randrange(-64, 64)
    return R.getrandbits(64)

def li(reg, v): emit(f"  li x{reg}, {v & 0xffffffffffffffff:#x}")

F32 = [0x00000000, 0x80000000, 0x3f800000, 0xbf800000, 0x7f800000, 0xff800000, 0x7fc00000, 0x7fa00000, 0x00000001,
       0x807fffff, 0x00800000, 0x7f7fffff, 0x3f000000, 0x40490fdb, 0x4f000000, 0xcf000000, 0x5f000000, 0x47000000,
       0xc7000100, 0x3effffff, 0x3f7fffff, 0x33800000, 0x00400000, 0x41200000]
F64 = [0x0000000000000000, 0x8000000000000000, 0x3ff0000000000000, 0xbff0000000000000, 0x7ff0000000000000,
       0xfff0000000000000, 0x7ff8000000000000, 0x7ff4000000000000, 0x0000000000000001, 0x800fffffffffffff,
       0x0010000000000000, 0x7fefffffffffffff, 0x3fe0000000000000, 0x400921fb54442d18, 0x41e0000000000000,
       0xc1e0000000000000, 0x43e0000000000000, 0x40e0000000000000, 0xc0e0002000000000, 0x3fdfffffffffffff,
       0x47efffffe0000000, 0x36a0000000000000, 0x3810000000000000, 0x4024000000000000]
def f32(): return R.choice(F32) if R.random() < 0.5 else R.getrandbits(32)
def f64(): return R.choice(F64) if R.random() < 0.5 else R.getrandbits(64)

def set_f(reg, sew):
    """a scalar float in f<reg>: a properly boxed single, a double, or (rarely) a single that is not boxed"""
    if sew == 32 and R.random() < 0.9: li(30, 0xffffffff00000000 | f32())
    elif sew == 32: li(30, R.getrandbits(64))
    else: li(30, f64())
    emit(f"  fmv.d.x f{reg}, x30")

class VT:
    """one choice of vtype and vl"""
    def __init__(self, sews=(8, 16, 32, 64), lmin=-3, lmax=3, small=False):
        while True:
            self.sew = R.choice(sews)
            self.lm = R.randint(lmin, lmax)
            if self.lm < 0 and self.sew > (64 >> -self.lm): continue
            break
        self.vlmax = (VLEN << 3 >> 3) * 2 ** self.lm / self.sew
        self.vlmax = int(self.vlmax)
        self.ta = R.choice(["ta", "tu"]); self.ma = R.choice(["ma", "mu"])
        k = R.random()
        self.avl = None if k < 0.45 else R.randint(0, self.vlmax + 2) if k < 0.9 else R.choice([0, 1, self.vlmax * 2])
        if small and R.random() < 0.6: self.avl = R.randint(1, min(self.vlmax, 4))
    def emit(self):
        t = f"e{self.sew}, {LMULS[self.lm]}, {self.ta}, {self.ma}"
        if self.avl is None: emit(f"  vsetvli x30, x0, {t}")
        elif self.avl < 32 and R.random() < 0.3: emit(f"  vsetivli x30, {self.avl}, {t}")
        else:
            li(30, self.avl); emit(f"  vsetvli x30, x30, {t}")
    def vl(self): return self.vlmax if self.avl is None else min(self.avl, self.vlmax)

def mask():
    V0[0] = R.random() < 0.35
    return ", v0.t" if V0[0] else ""
def r1(avoid=()): return pick(0, avoid)
def xs(): return f"x{R.choice(XPOOL)}"
def maybe_vstart(vt, p=0.06):
    # only below vl: with vstart at or past vl QEMU leaves vstart as it is, where the specification resets it
    if R.random() < p and vt.vl() > 0:
        li(30, R.randint(0, vt.vl() - 1)); emit("  csrw vstart, x30")
def maybe_env():
    k = R.random()
    if k < 0.05: emit(f"  csrwi vxrm, {R.randrange(4)}")
    elif k < 0.10: emit(f"  fsrmi {R.randrange(5)}")
    elif k < 0.13: emit(f"  csrr x{R.choice(XPOOL)}, vcsr"); emit("  csrwi vxsat, 0")
    elif k < 0.17: emit(f"  frflags x{R.choice(XPOOL)}")
    elif k < 0.30: li(R.choice(XPOOL), xval())

def fp_reload(reg, lg, sew):
    """fill a register group with floats of the given width"""
    emit(f"  la x10, fp{sew} + {R.randrange(0, 512, sew // 8)}")
    emit(f"  vsetvli x30, x0, e{sew}, {LMULS[max(lg, 0)]}, ta, ma")
    emit(f"  vle{sew}.v v{reg}, (x10)")

# ------------------------------------------------------------------ the kinds of step
def k_binary(names, forms, sews=(8, 16, 32, 64), signed_imm=True, small_x=False):
    vt = VT(sews)
    m = mask()
    nv0 = bool(m)
    vd = pick(vt.lm, no_v0=nv0); vs2 = pick(vt.lm); vs1 = pick(vt.lm)
    form = R.choice(forms)
    if small_x and form == "vx" and R.random() < 0.7: li(12, R.randint(0, vt.vlmax + 1))
    vt.emit(); maybe_vstart(vt)
    n = R.choice(names)
    if form == "vv": emit(f"  {n}.vv v{vd}, v{vs2}, v{vs1}{m}")
    elif form == "vx": emit(f"  {n}.vx v{vd}, v{vs2}, {'x12' if small_x else xs()}{m}")
    else: emit(f"  {n}.vi v{vd}, v{vs2}, {R.randint(-16, 15) if signed_imm else R.randint(0, 31)}{m}")

def k_int():
    k = R.randrange(10)
    if k == 0: k_binary(["vadd", "vand", "vor", "vxor"], ["vv", "vx", "vi"])
    elif k == 1: k_binary(["vsub", "vminu", "vmin", "vmaxu", "vmax"], ["vv", "vx"])
    elif k == 2: k_binary(["vrsub"], ["vx", "vi"])
    elif k == 3: k_binary(["vsll", "vsrl", "vsra"], ["vv", "vx", "vi"], signed_imm=False)
    elif k == 4:   # compares into a mask
        vt = VT(); m = mask()
        vs2 = pick(vt.lm); vs1 = pick(vt.lm)
        vd = R.choice([vs2, vs1, 0, pick(0, [(vs2, size(vt.lm)), (vs1, size(vt.lm))])])
        if vd == 0 and (overlap(0, 1, vs2, size(vt.lm)) or overlap(0, 1, vs1, size(vt.lm))): vd = vs2
        n, forms = R.choice([("vmseq", "vxi"), ("vmsne", "vxi"), ("vmsltu", "vx"), ("vmslt", "vx"), ("vmsleu", "vxi"),
                             ("vmsle", "vxi"), ("vmsgtu", "xi"), ("vmsgt", "xi")])
        f = R.choice(forms)
        if f != "v" and vd == vs1: vd = vs2
        vt.emit(); maybe_vstart(vt)
        emit(f"  {n}.v{f} v{vd}, v{vs2}, {'v%d' % vs1 if f == 'v' else xs() if f == 'x' else R.randint(-16, 15)}{m}")
    elif k == 5:   # add with carry
        V0[0] = True
        vt = VT(); vs2 = pick(vt.lm); vs1 = pick(vt.lm)
        n = R.choice(["vadc", "vsbc", "vmadc", "vmsbc"])
        f = R.choice("vx" if n in ("vsbc", "vmsbc") else "vxi")
        op = f"v{vs1}" if f == "v" else xs() if f == "x" else str(R.randint(-16, 15))
        vt.emit(); maybe_vstart(vt)
        if n in ("vadc", "vsbc"):
            emit(f"  {n}.v{f}m v{pick(vt.lm, no_v0=True)}, v{vs2}, {op}, v0")
        else:
            vd = R.choice([vs2, pick(0, [(vs2, size(vt.lm)), (vs1, size(vt.lm))])])
            if R.random() < 0.5: emit(f"  {n}.v{f}m v{vd}, v{vs2}, {op}, v0")
            else: emit(f"  {n}.v{f} v{vd}, v{vs2}, {op}")
    elif k == 6:   # merge and move
        V0[0] = R.random() < 0.5
        vt = VT(); vs2 = pick(vt.lm); vs1 = pick(vt.lm)
        f = R.choice("vxi")
        op = f"v{vs1}" if f == "v" else xs() if f == "x" else str(R.randint(-16, 15))
        vt.emit(); maybe_vstart(vt)
        if V0[0]: emit(f"  vmerge.v{f}m v{pick(vt.lm, no_v0=True)}, v{vs2}, {op}, v0")
        else: emit(f"  vmv.v.{f} v{pick(vt.lm)}, {op}")
    elif k == 7:   # widening add and subtract
        vt = VT((8, 16, 32), lmax=2); m = mask(); w = vt.lm + 1
        n = R.choice(["vwaddu", "vwadd", "vwsubu", "vwsub"])
        vd = pick(w, no_v0=bool(m))
        f = R.choice(["vv", "vx", "wv", "wx"])
        if f[0] == "w": vs2 = R.choice([vd, pick(w)])
        else: vs2 = pick(vt.lm, [(vd, size(w))])
        vs1 = pick(vt.lm, [(vd, size(w)), (vs2, size(w))])
        if vt.lm >= 0 and R.random() < 0.3 and not (f[0] == "w" and vs2 == vd):   # the allowed overlap: the top of the destination
            vs1 = vd + size(w) - size(vt.lm)
        vt.emit(); maybe_vstart(vt)
        emit(f"  {n}.{f} v{vd}, v{vs2}, {'v%d' % vs1 if f[1] == 'v' else xs()}{m}")
    elif k == 8:   # narrowing shifts
        vt = VT((8, 16, 32), lmax=2); m = mask(); w = vt.lm + 1
        vs2 = pick(w)
        vd = R.choice([vs2, pick(vt.lm, [(vs2, size(w))])])
        if m and vd == 0: vd = pick(vt.lm, [(vs2, size(w))], no_v0=True)
        vs1 = pick(vt.lm, [(vs2, size(w))])
        f = R.choice("vxi")
        vt.emit(); maybe_vstart(vt)
        emit(f"  {R.choice(['vnsrl', 'vnsra'])}.w{f} v{vd}, v{vs2}, {'v%d' % vs1 if f == 'v' else xs() if f == 'x' else R.randint(0, 31)}{m}")
    else:          # extension
        f = R.choice([2, 4, 8])
        vt = VT([s for s in (16, 32, 64) if s >= 8 * f], lmin={2: -2, 4: -1, 8: 0}[f]); m = mask()
        ls = vt.lm - {2: 1, 4: 2, 8: 3}[f]
        vd = pick(vt.lm, no_v0=bool(m))
        vs2 = pick(ls, [(vd, size(vt.lm))])
        if ls >= 0 and R.random() < 0.3: vs2 = vd + size(vt.lm) - size(ls)
        vt.emit(); maybe_vstart(vt)
        emit(f"  {R.choice(['vzext', 'vsext'])}.vf{f} v{vd}, v{vs2}{m}")

def k_fixed():
    k = R.randrange(4)
    if k == 0: k_binary(["vsaddu", "vsadd"], ["vv", "vx", "vi"])
    elif k == 1: k_binary(["vssubu", "vssub", "vaaddu", "vaadd", "vasubu", "vasub", "vsmul"], ["vv", "vx"])
    elif k == 2: k_binary(["vssrl", "vssra"], ["vv", "vx", "vi"], signed_imm=False)
    else:
        vt = VT((8, 16, 32), lmax=2); m = mask(); w = vt.lm + 1
        vs2 = pick(w)
        vd = R.choice([vs2, pick(vt.lm, [(vs2, size(w))])])
        if m and vd == 0: vd = pick(vt.lm, [(vs2, size(w))], no_v0=True)
        f = R.choice("vxi")
        vt.emit(); maybe_vstart(vt)
        emit(f"  {R.choice(['vnclipu', 'vnclip'])}.w{f} v{vd}, v{vs2}, {'v%d' % pick(vt.lm, [(vs2, size(w))]) if f == 'v' else xs() if f == 'x' else R.randint(0, 31)}{m}")

def k_mul():
    k = R.randrange(4)
    if k == 0: k_binary(["vmul", "vmulh", "vmulhu", "vmulhsu"], ["vv", "vx"])
    elif k == 1:
        vt = VT(); m = mask()
        vd = pick(vt.lm, no_v0=bool(m)); f = R.choice("vx")
        vt.emit(); maybe_vstart(vt)
        emit(f"  {R.choice(['vmacc', 'vnmsac', 'vmadd', 'vnmsub'])}.v{f} v{vd}, {'v%d' % pick(vt.lm) if f == 'v' else xs()}, v{pick(vt.lm)}{m}")
    else:
        vt = VT((8, 16, 32), lmax=2); m = mask(); w = vt.lm + 1
        vd = pick(w, no_v0=bool(m))
        vs2 = pick(vt.lm, [(vd, size(w))]); vs1 = pick(vt.lm, [(vd, size(w))])
        vt.emit(); maybe_vstart(vt)
        if k == 2:
            f = R.choice("vx")
            emit(f"  {R.choice(['vwmul', 'vwmulu', 'vwmulsu'])}.v{f} v{vd}, v{vs2}, {'v%d' % vs1 if f == 'v' else xs()}{m}")
        else:
            n = R.choice(["vwmaccu", "vwmacc", "vwmaccsu", "vwmaccus"])
            f = "x" if n == "vwmaccus" else R.choice("vx")
            emit(f"  {n}.v{f} v{vd}, {'v%d' % vs1 if f == 'v' else xs()}, v{vs2}{m}")

def k_div():
    k_binary(["vdiv", "vdivu", "vrem", "vremu"], ["vv", "vx"])

def k_red():
    wide = R.random() < 0.3
    vt = VT((8, 16, 32) if wide else (8, 16, 32, 64)); m = mask()
    vt.emit()
    n = R.choice(["vwredsumu", "vwredsum"]) if wide else R.choice(["vredsum", "vredand", "vredor", "vredxor", "vredminu", "vredmin", "vredmaxu", "vredmax"])
    vs2 = pick(vt.lm)
    emit(f"  {n}.vs v{R.randrange(32)}, v{vs2}, v{r1([(vs2, size(vt.lm))] if wide else [])}{m}")

def k_mask():
    k = R.randrange(6)
    vt = VT(); m = mask()
    if k == 0:
        vt.emit(); maybe_vstart(vt)
        n = R.choice(["vmand", "vmnand", "vmandn", "vmxor", "vmor", "vmnor", "vmorn", "vmxnor"])
        emit(f"  {n}.mm v{R.randrange(32)}, v{R.randrange(32)}, v{R.randrange(32)}")
    elif k == 1:
        vt.emit()
        emit(f"  {R.choice(['vcpop', 'vfirst'])}.m x{R.choice(XPOOL)}, v{R.randrange(32)}{m}")
    elif k == 2:
        vs2 = R.randrange(32)
        vd = pick(0, [(vs2, 1)], no_v0=bool(m))
        vt.emit()
        emit(f"  {R.choice(['vmsbf', 'vmsif', 'vmsof'])}.m v{vd}, v{vs2}{m}")
    elif k == 3:
        vd = pick(vt.lm, no_v0=bool(m)); vs2 = pick(0, [(vd, size(vt.lm))])
        vt.emit()
        emit(f"  viota.m v{vd}, v{vs2}{m}")
    elif k == 4:
        vt.emit(); maybe_vstart(vt)
        emit(f"  vid.v v{pick(vt.lm, no_v0=bool(m))}{m}")
    else: k_red()

def k_perm():
    k = R.randrange(9)
    if k == 0:
        vt = VT(); vt.emit()
        if R.random() < 0.5: emit(f"  vmv.x.s x{R.choice(XPOOL)}, v{R.randrange(32)}")
        else: maybe_vstart(vt); emit(f"  vmv.s.x v{R.randrange(32)}, {xs()}")
    elif k == 1:
        vt = VT(); m = mask()
        vd = pick(vt.lm, no_v0=bool(m)); vs2 = pick(vt.lm, [(vd, size(vt.lm))])
        f = R.choice("xi")
        if f == "x" and R.random() < 0.8: li(12, R.randint(0, vt.vlmax + 1))
        vt.emit(); maybe_vstart(vt)
        emit(f"  vslideup.v{f} v{vd}, v{vs2}, {'x12' if f == 'x' else R.randint(0, 31)}{m}")
    elif k == 2:
        vt = VT(); m = mask()
        vd = pick(vt.lm, no_v0=bool(m)); vs2 = pick(vt.lm)
        f = R.choice("xi")
        if f == "x" and R.random() < 0.8: li(12, R.randint(0, vt.vlmax + 1))
        vt.emit(); maybe_vstart(vt)
        emit(f"  vslidedown.v{f} v{vd}, v{vs2}, {'x12' if f == 'x' else R.randint(0, 31)}{m}")
    elif k == 3:
        vt = VT(); m = mask()
        vd = pick(vt.lm, no_v0=bool(m))
        vt.emit(); maybe_vstart(vt)
        if R.random() < 0.5: emit(f"  vslide1up.vx v{vd}, v{pick(vt.lm, [(vd, size(vt.lm))])}, {xs()}{m}")
        else: emit(f"  vslide1down.vx v{vd}, v{pick(vt.lm)}, {xs()}{m}")
    elif k == 4:
        vt = VT(); m = mask()
        vd = pick(vt.lm, no_v0=bool(m)); vs2 = pick(vt.lm, [(vd, size(vt.lm))])
        f = R.choice("vxi")
        vs1 = pick(vt.lm, [(vd, size(vt.lm))])
        if f == "v" and R.random() < 0.7:   # indices that are mostly in range
            li(12, vt.vlmax * 2 - 1)
            emit(f"  vsetvli x30, x0, e{vt.sew}, {LMULS[vt.lm]}, ta, ma"); emit(f"  vand.vx v{vs1}, v{vs1}, x12")
        if f == "x" and R.random() < 0.8: li(12, R.randint(0, vt.vlmax + 1))
        vt.emit(); maybe_vstart(vt)
        emit(f"  vrgather.v{f} v{vd}, v{vs2}, {'v%d' % vs1 if f == 'v' else 'x12' if f == 'x' else R.randint(0, 31)}{m}")
    elif k == 5:
        while True:
            vt = VT(); li_ = vt.lm + {8: 1, 16: 0, 32: -1, 64: -2}[vt.sew]
            if -3 <= li_ <= 3: break
        m = mask()
        vd = pick(vt.lm, no_v0=bool(m)); vs2 = pick(vt.lm, [(vd, size(vt.lm))])
        vs1 = pick(li_, [(vd, size(vt.lm))] + ([(vs2, size(vt.lm))] if vt.sew != 16 else []))
        if R.random() < 0.7:
            li(12, vt.vlmax * 2 - 1)
            emit(f"  vsetvli x30, x0, e16, {LMULS[li_]}, ta, ma"); emit(f"  vand.vx v{vs1}, v{vs1}, x12")
        vt.emit(); maybe_vstart(vt)
        emit(f"  vrgatherei16.vv v{vd}, v{vs2}, v{vs1}{m}")
    elif k == 6:
        vt = VT()
        V0[0] = False
        vd = pick(vt.lm); vs2 = pick(vt.lm, [(vd, size(vt.lm))]); vs1 = pick(0, [(vd, size(vt.lm)), (vs2, size(vt.lm))])
        vt.emit()
        emit(f"  vcompress.vm v{vd}, v{vs2}, v{vs1}")
    elif k == 7:
        n = R.choice([1, 2, 4, 8]); lg = {1: 0, 2: 1, 4: 2, 8: 3}[n]
        vt = VT(); vt.emit(); maybe_vstart(vt, 0.15)
        emit(f"  vmv{n}r.v v{pick(lg)}, v{pick(lg)}")
    else:
        vt = VT((32, 64)); m = mask()
        vd = pick(vt.lm, no_v0=bool(m)); fr = R.choice(FPOOL)
        set_f(fr, vt.sew)
        vt.emit(); maybe_vstart(vt)
        k2 = R.randrange(5)
        if k2 == 0: emit(f"  vfslide1up.vf v{vd}, v{pick(vt.lm, [(vd, size(vt.lm))])}, f{fr}{m}")
        elif k2 == 1: emit(f"  vfslide1down.vf v{vd}, v{pick(vt.lm)}, f{fr}{m}")
        elif k2 == 2: emit(f"  vfmv.f.s f{R.choice(FPOOL)}, v{R.randrange(32)}")
        elif k2 == 3: emit(f"  vfmv.s.f v{R.randrange(32)}, f{fr}")
        elif m: emit(f"  vfmerge.vfm v{vd}, v{pick(vt.lm)}, f{fr}, v0")
        else: emit(f"  vfmv.v.f v{vd}, f{fr}")

def k_fp():
    k = R.randrange(10)
    if k <= 4:
        vt = VT((32, 64), small=True); m = mask()
        vd = pick(vt.lm, no_v0=bool(m)); vs2 = pick(vt.lm); vs1 = pick(vt.lm); fr = R.choice(FPOOL)
        if R.random() < 0.6: fp_reload(vs2, vt.lm, vt.sew)
        if R.random() < 0.6: fp_reload(vs1, vt.lm, vt.sew)
        if R.random() < 0.4: fp_reload(vd, vt.lm, vt.sew)
        set_f(fr, vt.sew)
        vt.emit(); maybe_vstart(vt, 0.03)
        if k == 0:
            n, forms = R.choice([("vfadd", "vf"), ("vfsub", "vf"), ("vfmul", "vf"), ("vfdiv", "vf"), ("vfmin", "vf"), ("vfmax", "vf"),
                                 ("vfsgnj", "vf"), ("vfsgnjn", "vf"), ("vfsgnjx", "vf"), ("vfrsub", "f"), ("vfrdiv", "f")])
            f = R.choice(forms)
            emit(f"  {n}.v{f} v{vd}, v{vs2}, {'v%d' % vs1 if f == 'v' else 'f%d' % fr}{m}")
        elif k == 1:
            n = R.choice(["vfmacc", "vfnmacc", "vfmsac", "vfnmsac", "vfmadd", "vfnmadd", "vfmsub", "vfnmsub"])
            f = R.choice("vf")
            emit(f"  {n}.v{f} v{vd}, {'v%d' % vs1 if f == 'v' else 'f%d' % fr}, v{vs2}{m}")
        elif k == 2:
            emit(f"  {R.choice(['vfsqrt', 'vfrsqrt7', 'vfrec7', 'vfclass'])}.v v{vd}, v{vs2}{m}")
        elif k == 3:
            n, forms = R.choice([("vmfeq", "vf"), ("vmfne", "vf"), ("vmflt", "vf"), ("vmfle", "vf"), ("vmfgt", "f"), ("vmfge", "f")])
            f = R.choice(forms)
            md = R.choice([vs2, pick(0, [(vs2, size(vt.lm)), (vs1, size(vt.lm))])])
            emit(f"  {n}.v{f} v{md}, v{vs2}, {'v%d' % vs1 if f == 'v' else 'f%d' % fr}{m}")
        else:
            emit(f"  {R.choice(['vfredosum', 'vfredusum', 'vfredmin', 'vfredmax'])}.vs v{R.randrange(32)}, v{vs2}, v{r1()}{m}")
    elif k <= 7:   # widening
        vt = VT((32,), lmax=2, small=True); m = mask(); w = vt.lm + 1
        vd = pick(w, no_v0=bool(m)); fr = R.choice(FPOOL)
        vs2 = pick(vt.lm, [(vd, size(w))]); vs1 = pick(vt.lm, [(vd, size(w))])
        fp_reload(vs2, vt.lm, 32)
        if R.random() < 0.6: fp_reload(vs1, vt.lm, 32)
        if R.random() < 0.5: fp_reload(vd, w, 64)
        set_f(fr, 32)
        vt.emit()
        if k == 5:
            f = R.choice("vf")
            emit(f"  {R.choice(['vfwadd', 'vfwsub', 'vfwmul'])}.v{f} v{vd}, v{vs2}, {'v%d' % vs1 if f == 'v' else 'f%d' % fr}{m}")
        elif k == 6:
            f = R.choice("vf")
            emit(f"  {R.choice(['vfwadd', 'vfwsub'])}.w{f} v{vd}, v{vd}, {'v%d' % vs1 if f == 'v' else 'f%d' % fr}{m}")
        else:
            f = R.choice("vf")
            emit(f"  {R.choice(['vfwmacc', 'vfwnmacc', 'vfwmsac', 'vfwnmsac'])}.v{f} v{vd}, {'v%d' % vs1 if f == 'v' else 'f%d' % fr}, v{vs2}{m}")
    else:
        vt = VT((32,), small=True); m = mask()
        vs2 = pick(vt.lm); fp_reload(vs2, vt.lm, 32)
        vt.emit()
        emit(f"  {R.choice(['vfwredosum', 'vfwredusum'])}.vs v{R.randrange(32)}, v{vs2}, v{r1([(vs2, size(vt.lm))])}{m}")

def k_fpconv():
    k = R.randrange(3)
    if k == 0:
        vt = VT((32, 64), small=True); m = mask()
        vd = pick(vt.lm, no_v0=bool(m)); vs2 = pick(vt.lm)
        n = R.choice(["xu.f", "x.f", "f.xu", "f.x", "rtz.xu.f", "rtz.x.f"])
        if n.endswith(".f") and R.random() < 0.7: fp_reload(vs2, vt.lm, vt.sew)
        vt.emit(); emit(f"  vfcvt.{n}.v v{vd}, v{vs2}{m}")
    elif k == 1:
        n = R.choice(["xu.f", "x.f", "f.xu", "f.x", "f.f", "rtz.xu.f", "rtz.x.f"])
        vt = VT((16, 32) if n in ("f.xu", "f.x") else (32,), lmax=2, small=True); m = mask(); w = vt.lm + 1
        vd = pick(w, no_v0=bool(m)); vs2 = pick(vt.lm, [(vd, size(w))])
        if n[0] != "f" or n == "f.f": fp_reload(vs2, vt.lm, 32)
        vt.emit(); emit(f"  vfwcvt.{n}.v v{vd}, v{vs2}{m}")
    else:
        n = R.choice(["xu.f", "x.f", "f.xu", "f.x", "f.f", "rod.f.f", "rtz.xu.f", "rtz.x.f"])
        vt = VT((16, 32) if n.endswith("u.f") or n.endswith("x.f") else (32,), lmax=2, small=True); m = mask(); w = vt.lm + 1
        vs2 = pick(w)
        vd = R.choice([vs2, pick(vt.lm, [(vs2, size(w))])])
        if m and vd == 0: vd = pick(vt.lm, [(vs2, size(w))], no_v0=True)
        if n.endswith(".f"): fp_reload(vs2, w, 2 * vt.sew)
        vt.emit(); emit(f"  vfncvt.{n}.w v{vd}, v{vs2}{m}")

def base(kind, fault):
    """the base address: in the data, or (fault) at a distance from the page that comes and goes"""
    if not fault:
        emit(f"  la x10, vdata + {R.randrange(64, 3800) if kind == 'whole' else R.randrange(1100, 2900)}")
    else:
        d = {"whole": R.randint(0, 130), "unit": R.randint(0, 130), "up": R.randint(0, 600), "down": -R.randint(0, 600),
             "index": R.randint(0, 1023)}[kind]
        li(10, 0x40000000 + 4096 - d)

def k_fault():
    if R.random() < 0.6:   # take the second page away
        emit("  la x30, pt0"); emit("  sd x0, 8(x30)"); emit("  sfence.vma")
    k_mem(True)

def k_mem(fault=False):
    k = R.randrange(8)
    eew = R.choice([8, 16, 32, 64])
    if k == 0:     # whole registers and masks
        j = R.randrange(4)
        vt = VT(); vt.emit()
        base("whole", fault)
        n = R.choice([1, 2, 4, 8]); r = pick({1: 0, 2: 1, 4: 2, 8: 3}[n])
        # vstart counts elements of the instruction's own width; QEMU 10.2 asserts when it is past the end
        lim = [n * VLEN // eew, n * VLEN // 8, (vt.vl() + 7) // 8, (vt.vl() + 7) // 8][j]
        if R.random() < 0.15 and lim > 0:
            li(30, R.randrange(lim)); emit("  csrw vstart, x30")
        if j == 0: emit(f"  vl{n}re{eew}.v v{r}, (x10)")
        elif j == 1: emit(f"  vs{n}r.v v{r}, (x10)")
        elif j == 2: emit(f"  vlm.v v{R.randrange(32)}, (x10)")
        else: emit(f"  vsm.v v{R.randrange(32)}, (x10)")
        return
    indexed = k >= 6
    while True:
        vt = VT()
        le = vt.lm if indexed else vt.lm + {8: 0, 16: 1, 32: 2, 64: 3}[eew] - {8: 0, 16: 1, 32: 2, 64: 3}[vt.sew]
        li_ = vt.lm + {8: 0, 16: 1, 32: 2, 64: 3}[eew] - {8: 0, 16: 1, 32: 2, 64: 3}[vt.sew]
        if -3 <= le <= 3 and -3 <= li_ <= 3: break
    nf = 1 if R.random() < 0.6 else R.randint(2, 8 // size(le)) if 8 // size(le) >= 2 else 1
    # A fault-only-first segment load that is cut short: legend64 has then written the fields it
    # got of the element that failed (allowed), QEMU 10.2 has not, and with a mask QEMU does not
    # always cut it short at all. So where pages are missing these are loads without segments.
    m = mask()
    if fault and k == 3:
        # (nor with a mask: QEMU takes a page fault on element 0 even when the mask leaves it out)
        nf = 1; m = ""; V0[0] = False
    load = R.random() < 0.5
    seg = f"seg{nf}" if nf > 1 else ""
    for _ in range(100):
        vd = R.randrange(0, 32, size(le))
        if vd + nf * size(le) <= 32 and not (m and vd == 0): break
    if k <= 3:     # unit stride, fault-only-first
        base("unit", fault)
        vt.emit()
        # (a fault-only-first load cut short at its own vstart ends with vl = vstart, and there QEMU
        # leaves vstart as it is)
        if not (fault and k == 3): maybe_vstart(vt, 0.1)
        if load and k == 3: emit(f"  vl{seg}e{eew}ff.v v{vd}, (x10){m}"); emit(f"  csrr x{R.choice(XPOOL)}, vl")
        elif load: emit(f"  vl{seg}e{eew}.v v{vd}, (x10){m}")
        else: emit(f"  vs{seg}e{eew}.v v{vd}, (x10){m}")
    elif k <= 5:   # strided
        st = R.choice([0, 1, 2, 3, 4, 8, -1, -2, -4, -8, 5, -3, 16 if vt.vlmax <= 32 else 7])
        li(11, st); base("down" if st < 0 else "up", fault)
        vt.emit(); maybe_vstart(vt, 0.1)
        emit(f"  vl{'s' + seg if seg else 's'}e{eew}.v v{vd}, (x10), x11{m}" if load else f"  vs{'s' + seg if seg else 's'}e{eew}.v v{vd}, (x10), x11{m}")
    else:          # indexed: indices are cut down to stay in the data
        for _ in range(100):
            vi = R.randrange(0, 32, size(li_))
            if not overlap(vi, size(li_), vd, nf * size(le)) and not (m and vi == 0): break
        else: return
        base("index", fault)
        li(12, 0x3ff)
        emit(f"  vsetvli x30, x0, e{eew}, {LMULS[li_]}, ta, ma"); emit(f"  vand.vx v{vi}, v{vi}, x12")
        vt.emit(); maybe_vstart(vt, 0.1)
        o = R.choice("uo")
        emit(f"  {'vl' if load else 'vs'}{o}x{seg}ei{eew}.v v{vd}, (x10), v{vi}{m}")

def k_cfg():
    k = R.randrange(5)
    if k == 0:
        li(30, R.getrandbits(8) if R.random() < 0.8 else R.getrandbits(64)); li(12, R.randint(0, 300))
        emit(f"  vsetvl x{R.choice(XPOOL)}, x12, x30")
    elif k == 1:
        vt = VT(); vt.emit(); emit(f"  vsetvli x{R.choice(XPOOL)}, x0, e{vt.sew}, {LMULS[vt.lm]}, ta, ma")
    elif k == 2:   # keep vl: only a change of vtype that keeps VLMAX
        vt = VT(); vt.emit(); emit(f"  vsetvli x0, x0, e{vt.sew}, {LMULS[vt.lm]}, {R.choice(['ta', 'tu'])}, {R.choice(['ma', 'mu'])}")
    elif k == 3:
        emit(f"  csrr x{R.choice(XPOOL)}, {R.choice(['vl', 'vtype', 'vlenb', 'vstart', 'vxrm', 'vxsat', 'vcsr'])}")
    else:
        emit(f"  vsetivli x{R.choice(XPOOL)}, {R.randrange(32)}, e{R.choice([8, 16, 32, 64])}, {R.choice(list(LMULS.values()))}, ta, ma")

def k_fuzz():
    """any encoding of the vector arithmetic opcode, with any registers: both machines must agree on
    whether it is an instruction, and on what it does"""
    vt = VT(); vt.emit(); maybe_vstart(vt, 0.05)
    # Left out, because QEMU 10.2 runs them where legend64 (with the specification: a register is a
    # source at one width only, and the mask is a source one bit wide) traps: v0 as an operand of
    # a masked compare, carry or reduction, vcompress with its mask inside its source, and a
    # widening reduction whose scalar is inside its vector.
    while True:
        f3 = R.randrange(7); f6 = R.getrandbits(6); vm = R.choice([0, 1, 1]); a = R.randrange(32); b = R.randrange(32)
        if vm == 0 and (a == 0 or b == 0): continue
        if f3 == 2 and f6 == 0b010111: continue
        if (f3 == 0 and f6 in (0b110000, 0b110001)) or (f3 == 1 and f6 in (0b110001, 0b110011)): continue
        break
    w = (f6 << 26) | (vm << 25) | (a << 20) | (b << 15) | (f3 << 12) | (R.randrange(32) << 7) | 0x57
    if f3 in (1, 5) and R.random() < 0.5: fp_reload(R.randrange(0, 32, 8), 3, R.choice([32, 64])); vt.emit()
    emit(f"  .word {w:#010x}")

def k_fuzzmem():
    """any encoding of the unit-stride and strided loads and stores, on a good address"""
    vt = VT(); vt.emit()
    st = R.choice([0, 1, 2, 3, 4, 8, -1, -2, -4, -8])
    li(11, st)
    emit(f"  la x10, vdata + {R.randrange(1100, 2900)}")
    mop = R.choice([0, 0, 2])
    lumop = 11 if mop == 2 else R.choice([0, 0, 0, 8, 11, 16, R.randrange(32)])
    op = R.choice([0x07, 0x27]); vm = R.choice([0, 1, 1])
    # (a masked store of v0 itself is left out: QEMU 10.2 runs it, legend64 traps as above)
    r = R.randrange(1 if op == 0x27 and vm == 0 else 0, 32)
    w = (R.choice([0, 0, 0, 1, 2, 3, R.randrange(8)]) << 29) | ((R.random() < 0.03) << 28) | (mop << 26) | (vm << 25) | \
        (lumop << 20) | (10 << 15) | (R.choice([0, 5, 6, 7]) << 12) | (r << 7) | op
    emit(f"  .word {w:#010x}")

KINDS = {"int": k_int, "fixed": k_fixed, "mul": k_mul, "div": k_div, "mask": k_mask, "perm": k_perm, "fp": k_fp,
         "fpconv": k_fpconv, "mem": k_mem, "cfg": k_cfg, "fault": k_fault, "fuzz": k_fuzz, "fuzzmem": k_fuzzmem}
WEIGHT = {"int": 10, "fixed": 4, "mul": 4, "div": 1, "mask": 6, "perm": 9, "fp": 7, "fpconv": 3, "mem": 8, "cfg": 2, "fault": 8, "fuzz": 8, "fuzzmem": 4}

emit("""        .section .text.init
        .globl _start
_start: la   t0, mtrap
        csrw mtvec, t0
        li   t0, 0x6600              # FS and VS on
        csrs mstatus, t0
        # Sv39 for data only (MPRV with the user's privilege, which is what mret leaves in MPP): the RAM where it is, and the
        # two pages of data a second time at 0x4000_0000
        la   t0, pt2
        li   t1, (0x80000 << 10) | 0xdf
        sd   t1, 16(t0)
        la   t1, pt1
        srli t1, t1, 2
        ori  t1, t1, 1
        sd   t1, 8(t0)
        la   t2, pt0
        srli t2, t2, 2
        ori  t2, t2, 1
        la   t1, pt1
        sd   t2, 0(t1)
        la   t2, pt0
        la   t1, vdata
        srli t1, t1, 2
        ori  t1, t1, 0xd7
        sd   t1, 0(t2)
        li   t3, 0x400
        add  t1, t1, t3
        sd   t1, 8(t2)
        sd   t1, 16(t2)              # the second page's entry again: the trap handler restores it from here
        la   t0, pt2
        srli t0, t0, 12
        li   t1, 8 << 60
        or   t0, t0, t1
        csrw satp, t0
        # the timer interrupt, if this program is to have it
        la   t0, irqflag
        ld   t0, 0(t0)
        beqz t0, 1f
        li   t0, 0x02004000
        li   t1, 400
        sd   t1, 0(t0)
        li   t0, 0x80
        csrs mie, t0
        csrsi mstatus, 8
1:      li   t0, 1 << 17
        csrs mstatus, t0
main:        la   a0, vinit
        vsetvli t0, x0, e8, m8, ta, ma
        vle8.v v0, (a0)
        addi a0, a0, 128
        vle8.v v8, (a0)
        addi a0, a0, 128
        vle8.v v16, (a0)
        addi a0, a0, 128
        vle8.v v24, (a0)""")
for r in range(1, 32): li(r, 0)    # QEMU's reset code leaves values in a0..a2
for r in XPOOL: li(r, xval())
for r in FPOOL: set_f(r, R.choice([32, 64]))
names = [g for g in KINDS if g in groups]
for _ in range(steps):
    maybe_env()
    V0[0] = False
    n = len(out)
    try:
        KINDS[R.choices(names, [WEIGHT[g] for g in names])[0]]()
    except RuntimeError:
        del out[n:]
emit("""        # read the data back, so that what the stores did is compared too
        la   t0, vdata
        li   t1, 1024
        li   t2, 0
1:      ld   t3, 0(t0)
        add  t2, t2, t3
        addi t0, t0, 8
        addi t1, t1, -1
        bnez t1, 1b
        li   t0, 1
        la   t1, tohost
        sd   t0, 0(t1)
1:      j    1b

        # an illegal instruction is skipped (they are all four bytes long); a page fault puts the
        # second page back and the instruction is run again
        .align 2
mtrap:  csrrw x31, mscratch, x31
        csrr x31, mcause
        bltz x31, 4f
        addi x31, x31, -2
        bnez x31, 2f
        csrr x31, mepc
        addi x31, x31, 4
        csrw mepc, x31
        j    3f
2:      la   x31, trapsave
        sd   x30, 0(x31)
        la   x31, pt0
        ld   x30, 16(x31)
        sd   x30, 8(x31)
        sfence.vma
        la   x31, trapsave
        ld   x30, 0(x31)
3:      csrrw x31, mscratch, x31
        mret
        # the timer: again after 30 to 157 cycles
4:      la   x31, trapsave
        sd   x30, 0(x31)
        li   x31, 0x0200bff8
        ld   x30, 0(x31)
        andi x31, x30, 127
        add  x30, x30, x31
        addi x30, x30, 30
        li   x31, 0x02004000
        sd   x30, 0(x31)
        la   x31, trapsave
        ld   x30, 0(x31)
        j    3b

        .section .tohost, "aw", @progbits
        .align 6
        .globl tohost
tohost: .dword 0
        .size tohost, 8
        .align 6
        .globl fromhost
fromhost: .dword 0
        .size fromhost, 8

        .data
        .align 6""")
emit("vinit:")
for r in range(32):
    k = R.random()
    if k < 0.4: emit("  .byte " + ", ".join(str(R.getrandbits(8)) for _ in range(16)))
    elif k < 0.5: emit("  .byte " + ", ".join(str(R.choice([0, 0, 0, 1, 255, 128])) for _ in range(16)))
    elif k < 0.75: emit("  .word " + ", ".join(hex(f32()) for _ in range(4)))
    else: emit("  .dword " + ", ".join(hex(f64()) for _ in range(2)))
emit("fp32:")
for _ in range(40): emit("  .word " + ", ".join(hex(f32()) for _ in range(8)))
emit("fp64:")
for _ in range(40): emit("  .dword " + ", ".join(hex(f64()) for _ in range(4)))
emit("fp16:")   # integers for the conversions that read 16 or 8 bits
for _ in range(40): emit("  .half " + ", ".join(hex(R.getrandbits(16)) for _ in range(16)))
emit("trapsave: .dword 0")
emit(f"irqflag: .dword {int(irq)}")
emit("  .align 12")
emit("pt2: .fill 512, 8, 0")
emit("pt1: .fill 512, 8, 0")
emit("pt0: .fill 512, 8, 0")
# two pages; without "fault" everything stays in the first (QEMU 10.2 trips an assertion on some
# vector accesses that cross pages when nothing is translated)
emit("vdata:")
for _ in range(512): emit("  .dword " + ", ".join(hex(R.getrandbits(64)) for _ in range(2)))
print("\n".join(out))
