#!/usr/bin/env python3
# match.py <opendcp.xml> <netlist.json> <out.preplaced>: Vivado's placement of each cell the netlist also has,
# as "<cell>\t<site>/<bel>" lines for nextpnr's -o preplaced=
import json,collections,re,sys
xml,net,out=sys.argv[1:4]
j=json.load(open(net)); m=max(j["modules"].values(),key=lambda m:len(m["cells"])); cells=m["cells"]
# the mapper's names for some registers: a one-bit register "<name>_0" (Vivado "<name>_reg"), and a slice of a
# wider one "<name>_<w>_b<offset in binary>__<w>__<i>" (Vivado "<name>_reg[<offset + i>]")
alias={}
for c in cells:
    mm=re.match(r"(.*)_\d+_b([01]+)__\d+__(\d+)$",c)
    if mm: alias.setdefault(f"{mm.group(1)}_reg[{int(mm.group(2),2)+int(mm.group(3))}]",c)
def cands(n):
    n=re.sub(r"_(rewire|comp)(_\d+)?$","",n)   # phys_opt changed the LUT's inputs; its place still stands
    p=n.split("/"); base=p[-1]
    yield n; yield base
    flat="_".join(p)
    yield flat
    f2=re.sub(r"_reg\[(\d+)\]$",r"_\1",flat); yield f2
    yield re.sub(r"_reg$","",flat)
    yield re.sub(r"_reg$","_0",flat)
    if flat in alias: yield alias[flat]
    yield re.sub(r"\[(\d+)\]$",r"_\1",flat)
    if len(p)>1 and p[-1] in("DP","SP"):
        yield p[-2]; yield "_".join(p[:-1])
hit=collections.Counter(); miss=collections.Counter(); ex=collections.defaultdict(list); site=None; done={}
rt=open(out.rsplit(".",1)[0]+".routethru","w")
# each LUT's pins as Vivado assigned them: "<cell>\t<site>/<bel>\t<logical>:<physical> ..." (for -o lut-pins)
lp=open(out.rsplit(".",1)[0]+".lutpins","w"); cur=None
xf=open(xml)
def rt_next(_): return next(xf)
with open(out,"w") as o:
    for ln in xf:
        t=ln.strip()
        if cur is not None:
            if t.startswith("<pin "):
                pa=dict(re.findall(r'(\w+)="([^"]*)"',t)); cur[1].append(f"{pa['log']}:{pa['bel']}"); continue
            if t.startswith("</cell>"):
                if cur[1]: lp.write(cur[0]+"\t"+" ".join(cur[1])+"\n")
                cur=None; continue
        if t.startswith("<siteinst "): site=re.search(r'site="([^"]*)"',t).group(1)
        elif t.startswith("<cell "):
            a=dict(re.findall(r'(\w+)="([^"]*)"',t))
            if "routethru" in a:
                # a flip-flop fed through a LUT (Vivado's route-through): "<cell>\t<pin>\t<site>/<bel>\t<lut pin>"
                if a["type"].startswith("FD") and a["bel"].endswith("LUT"):
                    pm=re.search(r'<pin bel="(A\d)" log="(\w+)"/>', rt_next(ln))
                    for c in cands(a["name"]):
                        if c in cells:
                            if pm: rt.write(f"{c}\t{pm.group(2)}\t{site}/{a['bel']}\t{pm.group(1)}\n")
                            break
                continue
            if a["type"].startswith("&lt;"): continue
            # a LUTRAM macro's halves (RAMD64E .../DP, .../SP): nextpnr's packer names them "<macro>/DP", "<macro>/SP"
            if a["type"].startswith("RAMD") and a["name"].rsplit("/",1)[-1] in ("DP","SP"):
                half=a["name"].rsplit("/",1)[-1]
                for c in cands(a["name"].rsplit("/",1)[0]):
                    if c in cells:
                        hit[a["type"]]+=1
                        if half=="SP" and c not in done:
                            # the macro itself at its SP LUT, for the packer's grouping by reference site; and the
                            # address LUT the packer makes of the first macro of a slice, which holds that SP
                            done[c]=1; o.write(f"{c}\t{site}/{a['bel']}\n{c}/ADDR\t{site}/{a['bel']}\n")
                        if c+"/"+half not in done:
                            done[c+"/"+half]=1; o.write(f"{c}/{half}\t{site}/{a['bel']}\n")
                        break
                else:
                    miss[a["type"]]+=1
                continue
            for c in cands(a["name"]):
                if c in cells:
                    hit[a["type"]]+=1
                    if c not in done:
                        done[c]=1; o.write(f"{c}\t{site}/{a['bel']}\n")
                    if re.fullmatch(r"LUT[1-6]",a["type"]) and a["bel"].endswith("LUT"):
                        cur=(f"{c}\t{site}/{a['bel']}",[])
                    break
            else:
                miss[a["type"]]+=1
                if len(ex[a["type"]])<3: ex[a["type"]].append(a["name"])
rt.close(); lp.close()
print("matched",sum(hit.values()),hit.most_common()); print("vivado-only",sum(miss.values()),miss.most_common())
left=collections.Counter(c["type"] for n,c in cells.items() if n not in done)
print("netlist cells without a Vivado place",sum(left.values()),left.most_common())
import random
random.seed(1)
for t,_ in left.most_common(8):
    pool=[n for n,c in cells.items() if n not in done and c["type"]==t]; print(t,random.sample(pool,min(4,len(pool))))
