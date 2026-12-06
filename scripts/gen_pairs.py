#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Random straight-line code for the dual-issue core: gen_pairs.py <seed> [items] > test.S

Few registers, so that neighbouring instructions depend on each other as often as not; loads and
stores of every size through two base registers into two 64-byte-aligned areas, so that
neighbouring accesses fall in the same cache line or not; short forward branches and jumps over
one to three instructions, and small counted loops; multiplies and the odd divide. The assembler
compresses what it can, which mixes 16- and 32-bit instructions at every alignment. The program
checks nothing itself: it is run in lockstep with QEMU (scripts/pairs_legend64.sh), which compares
every register write.
"""
import os, random, sys
rng = random.Random(int(sys.argv[1]))
n_items = int(sys.argv[2]) if len(sys.argv) > 2 else 3000
W = ["a0", "a1", "a2", "a3", "a4", "a5", "t0", "t1", "t2", "t3"]   # working registers
BASES = ["s0", "s1"]
label = 0
def reg(): return rng.choice(W)
def src(): return rng.choice(W + ["zero"]) if rng.random() < 0.05 else reg()
# ZB=1 in the environment: the bit-manipulation instructions too (Zba, Zbb, Zbs, Zbc, Zicond), a third of the ALU operations
ZB = bool(os.environ.get("ZB"))
def zb():
    k = rng.random()
    if k < 0.6:
        op = rng.choice(["sh1add", "sh2add", "sh3add", "add.uw", "sh1add.uw", "sh2add.uw", "sh3add.uw", "andn", "orn", "xnor",
                         "min", "minu", "max", "maxu", "rol", "ror", "rolw", "rorw", "bset", "bclr", "binv", "bext",
                         "clmul", "clmulh", "clmulr", "czero.eqz", "czero.nez"])
        return f"{op} {reg()}, {src()}, {src()}"
    if k < 0.8:
        op = rng.choice(["clz", "ctz", "cpop", "clzw", "ctzw", "cpopw", "sext.b", "sext.h", "zext.h", "orc.b", "rev8"])
        return f"{op} {reg()}, {src()}"
    if k < 0.9:
        op = rng.choice(["rori", "bseti", "bclri", "binvi", "bexti", "slli.uw", "roriw"])
        return f"{op} {reg()}, {src()}, {rng.randint(0, 31 if op == 'roriw' else 63)}"
    return zk()
# the scalar cryptography (Zbkb, Zbkx, Zknd, Zkne, Zknh) and Zcb's own forms (C8: the registers a compressed form can name)
C8 = ["a0", "a1", "a2", "a3", "a4", "a5"]
def zk():
    k = rng.random()
    if k < 0.3:
        op = rng.choice(["pack", "packh", "packw", "xperm4", "xperm8", "aes64es", "aes64esm", "aes64ds", "aes64dsm", "aes64ks2"])
        return f"{op} {reg()}, {src()}, {src()}"
    if k < 0.6:
        op = rng.choice(["brev8", "aes64im", "sha256sig0", "sha256sig1", "sha256sum0", "sha256sum1",
                         "sha512sig0", "sha512sig1", "sha512sum0", "sha512sum1"])
        return f"{op} {reg()}, {src()}"
    if k < 0.7: return f"aes64ks1i {reg()}, {src()}, {rng.randint(0, 10)}"
    if k < 0.85: return f"{rng.choice(['c.zext.b', 'c.sext.b', 'c.zext.h', 'c.sext.h', 'c.zext.w', 'c.not'])} {rng.choice(C8)}"
    if k < 0.9: return f"c.mul {rng.choice(C8)}, {rng.choice(C8)}"
    op = rng.choice(["c.lbu", "c.lhu", "c.lh", "c.sb", "c.sh"])
    return f"{op} {rng.choice(C8)}, {rng.choice([0, 2] if op in ('c.lhu', 'c.lh', 'c.sh') else [0, 1, 2, 3])}({rng.choice(BASES)})"
def alu():
    if ZB and rng.random() < 0.33: return zb()
    k = rng.random()
    if k < 0.45:
        op = rng.choice(["add", "sub", "xor", "or", "and", "sll", "srl", "sra", "slt", "sltu", "addw", "subw", "sllw", "srlw", "sraw"])
        return f"{op} {reg()}, {src()}, {src()}"
    if k < 0.85:
        op = rng.choice(["addi", "xori", "ori", "andi", "slti", "sltiu", "addiw"])
        return f"{op} {reg()}, {src()}, {rng.randint(-2048, 2047) if rng.random() < 0.5 else rng.randint(-16, 15)}"
    if k < 0.95:
        op = rng.choice(["slli", "srli", "srai", "slliw", "srliw", "sraiw"])
        return f"{op} {reg()}, {src()}, {rng.randint(0, 31 if op.endswith('w') else 63)}"
    if k < 0.98:
        return f"lui {reg()}, {rng.randint(0, 0xfffff)}"
    return f"mv {reg()}, {src()}"
def mem():
    size = rng.choice([1, 2, 4, 8, 8, 8, 4])
    off = rng.randrange(0, 256 if rng.random() < 0.7 else 64, size)
    base = rng.choice(BASES)
    if rng.random() < 0.55:
        op = {1: ["lb", "lbu"], 2: ["lh", "lhu"], 4: ["lw", "lwu"], 8: ["ld"]}[size]
        return f"{rng.choice(op)} {reg()}, {off}({base})"
    return f"{ {1: 'sb', 2: 'sh', 4: 'sw', 8: 'sd'}[size] } {src()}, {off}({base})"
def simple():
    k = rng.random()
    if k < 0.60: return alu()
    if k < 0.95: return mem()
    if k < 0.99: return f"{rng.choice(['mul', 'mulw', 'mulh', 'mulhu', 'mulhsu'])} {reg()}, {src()}, {src()}"
    return f"{rng.choice(['div', 'remu', 'divw', 'rem'])} {reg()}, {src()}, {src()}"
out = []
def emit(s): out.append("        " + s)
def item(depth=0):
    global label
    k = rng.random()
    if k < 0.78 or depth > 1:
        emit(simple())
    elif k < 0.93:
        label += 1; l = label
        emit(f"{rng.choice(['beq', 'bne', 'blt', 'bge', 'bltu', 'bgeu'])} {src()}, {src()}, L{l}")
        for _ in range(rng.randint(1, 3)): item(depth + 1)
        out.append(f"L{l}:")
    elif k < 0.96:
        label += 1; l = label
        emit(f"j L{l}")
        for _ in range(rng.randint(1, 2)): emit(simple())
        out.append(f"L{l}:")
    else:
        label += 1; l = label
        emit(f"li t6, {rng.randint(2, 9)}")
        out.append(f"L{l}:")
        for _ in range(rng.randint(1, 6)): item(depth + 2)
        emit("addi t6, t6, -1")
        emit(f"bnez t6, L{l}")
print("""        .section .text.init
        .globl _start
_start: la   t0, trap
        csrw mtvec, t0
        la   s0, area
        addi s1, s0, 256""")
for r in W: print(f"        li   {r}, {rng.choice([rng.getrandbits(64), rng.getrandbits(8), rng.getrandbits(64) | (1 << 63), 0, 1])}")
for _ in range(n_items): item()
print("\n".join(out))
print("""        li   a0, 1
exit:   la   t0, tohost
        sd   a0, 0(t0)
1:      j    1b
        .align 2
trap:   li   a0, 3                      # no trap is expected
        j    exit
        .section .tohost, "aw"
        .globl tohost
        .type  tohost, @object
        .size  tohost, 8
tohost: .dword 0
        .globl fromhost
        .type  fromhost, @object
        .size  fromhost, 8
fromhost: .dword 0
        .data
        .balign 64
area:""")
for _ in range(64): print(f"        .dword {rng.getrandbits(64)}")
