#!/usr/bin/env python3
"""pairs.py < qemu log (-d in_asm,exec,nochain): how adjacent executed instructions depend on each other, and what
that allows a two-wide in-order issue. Reads translated blocks (IN:) and their executions (Trace) as a stream."""
import sys, re, collections

def decode(raw, n):
    """(class, int/fp dest or None, [sources as (reg, role)]); fp registers are 32..63; role: 'a' address, 'd' store data, 'x' other"""
    if n == 4:
        op = raw & 0x7f; rd = (raw >> 7) & 31; f3 = (raw >> 12) & 7; rs1 = (raw >> 15) & 31; rs2 = (raw >> 20) & 31; f7 = raw >> 25
        if op in (0x37, 0x17): return 'alu', rd, []
        if op == 0x6f: return 'jump', rd, []
        if op == 0x67: return 'jump', rd, [(rs1, 'x')]
        if op == 0x63: return 'branch', None, [(rs1, 'x'), (rs2, 'x')]
        if op == 0x03: return 'load', rd, [(rs1, 'a')]
        if op == 0x23: return 'store', None, [(rs1, 'a'), (rs2, 'd')]
        if op in (0x13, 0x1b): return 'alu', rd, [(rs1, 'x')]
        if op in (0x33, 0x3b):
            if f7 == 1: return ('mul' if f3 < 4 else 'div'), rd, [(rs1, 'x'), (rs2, 'x')]
            return 'alu', rd, [(rs1, 'x'), (rs2, 'x')]
        if op == 0x2f: return 'other', rd, [(rs1, 'a'), (rs2, 'd')]
        if op == 0x73: return 'other', rd, ([(rs1, 'x')] if 0 < f3 < 4 else [])
        if op == 0x07: return 'load', 32 + rd, [(rs1, 'a')]
        if op == 0x27: return 'store', None, [(rs1, 'a'), (32 + rs2, 'd')]
        if op in (0x43, 0x47, 0x4b, 0x4f): return 'fp', 32 + rd, [(32 + rs1, 'x'), (32 + rs2, 'x'), (32 + (raw >> 27), 'x')]
        if op == 0x53:
            fn = f7 & 0x7e
            int_rd = fn in (0x50, 0x60, 0x70); int_rs = fn in (0x68, 0x78)
            src = [((rs1 if int_rs else 32 + rs1), 'x')]
            if fn not in (0x2c, 0x60, 0x68, 0x70, 0x78, 0x20, 0x22): src.append((32 + rs2, 'x'))
            return 'fp', (rd if int_rd else 32 + rd), src
        return 'other', None, []
    q = raw & 3; f3 = (raw >> 13) & 7; r = (raw >> 7) & 31; r2 = (raw >> 2) & 31; rp = 8 + ((raw >> 7) & 7); r2p = 8 + ((raw >> 2) & 7)
    if q == 0:
        if f3 == 0: return 'alu', r2p, [(2, 'x')]
        if f3 == 1: return 'load', 32 + r2p, [(rp, 'a')]
        if f3 in (2, 3): return 'load', r2p, [(rp, 'a')]
        if f3 == 5: return 'store', None, [(rp, 'a'), (32 + r2p, 'd')]
        if f3 in (6, 7): return 'store', None, [(rp, 'a'), (r2p, 'd')]
        return 'other', None, []
    if q == 1:
        if f3 in (0, 1): return 'alu', r, [(r, 'x')]
        if f3 == 2: return 'alu', r, []
        if f3 == 3: return ('alu', 2, [(2, 'x')]) if r == 2 else ('alu', r, [])
        if f3 == 4:
            if ((raw >> 10) & 3) < 3: return 'alu', rp, [(rp, 'x')]
            return 'alu', rp, [(rp, 'x'), (r2p, 'x')]
        if f3 == 5: return 'jump', None, []
        return 'branch', None, [(rp, 'x')]
    if f3 == 0: return 'alu', r, [(r, 'x')]
    if f3 == 1: return 'load', 32 + r, [(2, 'a')]
    if f3 in (2, 3): return 'load', r, [(2, 'a')]
    if f3 == 4:
        if not (raw >> 12) & 1: return ('jump', None, [(r, 'x')]) if r2 == 0 else ('alu', r, [(r2, 'x')])
        if r2 == 0: return ('other', None, []) if r == 0 else ('jump', 1, [(r, 'x')])
        return 'alu', r, [(r, 'x'), (r2, 'x')]
    if f3 == 5: return 'store', None, [(2, 'a'), (32 + r2, 'd')]
    return 'store', None, [(2, 'a'), (r2, 'd')]

tbs = {}; cur = None
insn_re = re.compile(r'^0x([0-9a-f]+):\s+([0-9a-f]{4,8})\s')
trace_re = re.compile(r'^Trace \d+: \S+ \[[0-9a-f]+/([0-9a-f]+)/')
N = 0; dep = collections.Counter(); cls = collections.Counter()
prev = None          # (pc, len, class, dest)
# issue models: cycles spent; each walks the same stream with a one-instruction look-behind
cyc = {'pair, no dependence': 0, 'pair, late ALU': 0, 'pair, late ALU, two memory ops': 0}
held = {k: None for k in cyc}     # the first instruction of a pair still waiting for a partner
MEM = ('load', 'store'); ALONE = ('other', 'div')
def can_pair(a, b, model):
    if b[0] != a[0] + a[1] or a[2] == 'jump' or a[2] in ALONE or b[2] in ALONE: return False
    if model != 'pair, late ALU, two memory ops' and a[2] in MEM and b[2] in MEM: return False
    d = a[3]
    if d is None or d == 0: return True
    roles = [role for reg, role in b[4] if reg == d]
    if not roles: return True
    if model == 'pair, no dependence': return False
    # late ALU: the second runs a stage later, after a simple result or a load's data exists; an address is needed early
    if a[2] not in ('alu', 'load'): return False
    if b[2] in ('alu', 'branch'): return True
    return b[2] == 'store' and roles == ['d']
limit = int(sys.argv[1]) if len(sys.argv) > 1 else 0
for line in sys.stdin:
    c = line[0]
    if c == '0':
        m = insn_re.match(line)
        if m and cur is not None:
            raw = int(m.group(2), 16); n = len(m.group(2)) // 2
            cur.append((int(m.group(1), 16), n) + decode(raw, n))
    elif c == 'I' and line.startswith('IN:'):
        cur = []; pending = cur
    elif c == 'T':
        m = trace_re.match(line)
        if not m: continue
        if cur is not None and cur:
            tbs[cur[0][0]] = cur
        cur = None
        tb = tbs.get(int(m.group(1), 16))
        if tb is None: prev = None; continue
        for ins in tb:
            N += 1; cls[ins[2]] += 1
            if prev is not None:
                d = prev[3]
                if d is not None and d != 0:
                    roles = [role for reg, role in ins[4] if reg == d]
                    if roles:
                        dep[(prev[2], ins[2] + ('' if ins[2] not in MEM else ' address' if 'a' in roles else ' data'))] += 1
            for k in cyc:
                h = held[k]
                if h is None: held[k] = ins
                elif can_pair(h, ins, k): cyc[k] += 1; held[k] = None
                else: cyc[k] += 1; held[k] = ins
            prev = ins
        if limit and N >= limit: break
    elif c == '-' or c == '\n':
        pass
tot = sum(dep.values())
print(f"{N:,} instructions executed; classes: " + ", ".join(f"{k} {100*v/N:.1f}%" for k, v in cls.most_common()))
print(f"adjacent pairs whose second reads the first's result: {100*tot/max(N-1,1):.1f}%")
for (a, b), v in dep.most_common(12): print(f"   {100*v/max(N-1,1):5.1f}%  {a:6} -> {b}")
for k, v in cyc.items():
    v += 1 if held[k] is not None else 0
    print(f"{k:32}: {N/v:.3f} instructions per issue cycle ({100*(N-v)/v:.0f}% of cycles issue two)" if v else k)
