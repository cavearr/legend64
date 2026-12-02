#!/usr/bin/env python3
"""eploc_fit.py <nextpnr arcs.txt> <vivado ep_loc tsv> [period]: nextpnr's and Vivado's time to every setup endpoint of
the same placed and routed design, matched by where the endpoint is (site, bel, pin), by endpoint class."""
import csv, sys, re, collections
arcs, tsv = sys.argv[1], sys.argv[2]; per = float(sys.argv[3]) if len(sys.argv) > 3 else 10.0
npd = {}
for l in open(arcs):
    f = l.rstrip('\n').split('\t')
    if len(f) < 7 or f[6] == '': continue
    k = (f[4], f[3]); v = per - float(f[6])
    if k not in npd or v > npd[k]: npd[k] = v
def ports(ref, pin):
    m = re.match(r'(\w+?)\[(\d+)\]$', pin); base, idx = (m.group(1), m.group(2)) if m else (pin, None)
    if ref.startswith('FD'): return [{'D': 'D', 'CE': 'CE'}.get(base, 'SR')]
    if ref.startswith('RAMD') or ref.startswith('RAMS'):
        if base == 'WE': return ['WE']
        if base == 'I': return ['DI1', 'DI2']
        m2 = re.match(r'WADR(\d)$', base)
        if m2: return ['WA%d' % (int(m2.group(1)) + 1)]
        m2 = re.match(r'RADR(\d)$', base)
        if m2: return ['A%d' % (int(m2.group(1)) + 1)]
    if ref.startswith('RAMB'):
        if idx is not None: return [base + 'L' + idx, base + 'U' + idx, base + idx]
        return [base, base + 'L', base + 'U']
    if ref.startswith('DSP'): return [base + (idx or '')]
    return [pin]
rows = []; miss = collections.Counter(); tot = 0
for r in csv.DictReader(open(tsv), delimiter='\t'):
    tot += 1
    bel = r['bel'].split('.')[-1]; site = r['site']
    v = None
    for p in ports(r['reftype'], r['pin']):
        x = npd.get((site + '/' + bel, p))
        if x is not None and (v is None or x > v): v = x
    cls = r['reftype'] + ' ' + re.sub(r'\[\d+\]$', '', re.sub(r'\d$', '', r['pin']))
    if v is None: miss[cls] += 1; continue
    viv = float(r['requirement']) - float(r['slack'])
    rows.append((v, viv, float(r['datapath']), cls, r))
print(f"endpoints matched by placement: {len(rows)} of {tot}" + (f"; unmatched: {dict(miss.most_common(6))}" if miss else ""))
def stat(sel):
    s = sum(a[0] * a[1] for a in sel) / sum(a[1] * a[1] for a in sel)
    rat = sorted(a[0] / a[1] for a in sel)
    return s, rat[len(rat) // 10], rat[len(rat) // 2], rat[len(rat) * 9 // 10]
print("class                         n      fit   10%   50%   90%   (nextpnr / Vivado slow, whole path to the endpoint; paths over 6 ns)")
by = collections.defaultdict(list)
for a in rows:
    if a[1] > 6: by[a[3]].append(a); by['all'].append(a)
for k, sel in sorted(by.items(), key=lambda kv: -len(kv[1])):
    if len(sel) >= 30: print(f"{k:28} {len(sel):6d}  {stat(sel)[0]:.3f}  {stat(sel)[1]:.2f}  {stat(sel)[2]:.2f}  {stat(sel)[3]:.2f}")
print("worst in Vivado, with nextpnr's figure for the same endpoint:")
for a in sorted(rows, key=lambda a: -a[1])[:6]:
    r = a[4]; print(f"  Vivado {a[1]:6.2f} (data {a[2]:.2f}, skew {r['skew']}, uncertainty {r['uncertainty']})  nextpnr {a[0]:6.2f}  ratio {a[0]/a[1]:.2f}  {a[3]}  {r['endpoint'][:48]}")
print("worst in nextpnr, with Vivado's:")
for a in sorted(rows, key=lambda a: -a[0])[:4]:
    print(f"  nextpnr {a[0]:6.2f}  Vivado {a[1]:6.2f}  ratio {a[0]/a[1]:.2f}  {a[3]}  {a[4]['endpoint'][:48]}")
