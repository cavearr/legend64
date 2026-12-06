#!/usr/bin/env python3
# mkpre.py <match.py output> <netlist.json> <out>: the list for -o preplaced= as the 2026-11-24 exercise settled it
# (c100_v3.preplaced): only cells in SLICE, RAMB36 and DSP48 sites (I/O, clock buffers, MMCM/PLL, transceiver stay with
# nextpnr's packer and the XDC), each CARRY4 also under the name nextpnr's packer gives the CARRY4 it rebuilds from that
# cell; and only where Vivado's bel is of the kind the netlist cell needs (Vivado's opt_design turns some MUXF7 into LUTs
# under the same name).
import sys,re,json,collections
j=json.load(open(sys.argv[2])); cells=max(j["modules"].values(),key=lambda m:len(m["cells"]))["cells"]
def ok(t,b):
    if t.startswith("LUT") or t.startswith("RAM") and not t.startswith("RAMB"): return b.endswith("LUT")
    if t in("FDRE","FDCE","FDSE","FDPE"): return b.endswith("FF")
    if t=="MUXF7": return b in("F7AMUX","F7BMUX")
    if t=="MUXF8": return b=="F8MUX"
    if t=="CARRY4": return b=="CARRY4"
    if t.startswith("RAMB"): return b.startswith("RAMB")
    if t.startswith("DSP"): return b.startswith("DSP")
    return False
n=0; bad=collections.Counter(); kept=collections.Counter()
with open(sys.argv[3],"w") as o:
    for l in open(sys.argv[1]):
        c,b=l.rstrip("\n").split("\t")
        if not re.match(r"(SLICE|RAMB36|DSP48)_X",b): bad["site "+b.split("_X")[0]]+=1; continue
        t=cells[c if c in cells else c.rsplit("/",1)[0]]["type"]
        if not ok(t,b.split("/")[1]): bad[t+" on "+re.sub("^[A-D]","",b.split("/")[1])]+=1; continue
        o.write(l); n+=1; kept[t]+=1
        if b.endswith("/CARRY4"): o.write(f"{c}$split$muxcy0$PACKED_CARRY4$\t{b}\n")
print(n,"cells kept",kept.most_common()); print("dropped",bad.most_common())
print("netlist cells",len(cells),collections.Counter(c["type"] for c in cells.values()).most_common(12))
