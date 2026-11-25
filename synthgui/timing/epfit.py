#!/usr/bin/env python3
# epfit.py <nextpnr arcs.txt with slack> <vivado ep dir> [period]: nextpnr's and Vivado's delay to the same endpoints
import csv,sys,re,collections,math
arcs,ep=sys.argv[1],sys.argv[2]; per=float(sys.argv[3]) if len(sys.argv)>3 else 10.0
np_={}
for l in open(arcs):
    f=l.rstrip('\n').split('\t')
    if len(f)<7 or f[6]=='': continue
    np_[(f[2],f[3])]=per-float(f[6])
def load(n):
    d={}
    for r in csv.DictReader(open(f'{ep}/{n}.tsv'),delimiter='\t'):
        c,p=r['endpoint'].rsplit('/',1); d[(c,p)]=r
    return d
S,F=load('setup_slow'),load('setup_fast')
rows=[]
pm={'D':'D','CE':'CE','R':'SR','S':'SR','CLR':'SR','PRE':'SR'}
for (c,p),r in S.items():
    k=(c,pm.get(p,p))
    if k in np_ and (c,p) in F:
        rows.append((np_[k], float(r['requirement'])-float(r['slack']), float(F[(c,p)]['requirement'])-float(F[(c,p)]['slack']), c+'/'+p, r))
print("endpoints in both:",len(rows),"of",len(S))
def fit(sel,i):
    s=sum(a[0]*a[i] for a in sel)/sum(a[i]*a[i] for a in sel)
    rat=sorted(a[0]/a[i] for a in sel if a[i]>0)
    return s,rat[len(rat)//10],rat[len(rat)//2],rat[len(rat)*9//10]
for lab,sel in (("all",rows),("nextpnr > 6 ns",[r for r in rows if r[0]>6]),("nextpnr > 10 ns",[r for r in rows if r[0]>10])):
    if len(sel)>20:
        print(f"{lab:18} n={len(sel):6d} | nextpnr/Vivado slow: fit {fit(sel,1)[0]:.3f}, 10/50/90% {fit(sel,1)[1]:.2f} {fit(sel,1)[2]:.2f} {fit(sel,1)[3]:.2f} | /fast: fit {fit(sel,2)[0]:.3f}, {fit(sel,2)[1]:.2f} {fit(sel,2)[2]:.2f} {fit(sel,2)[3]:.2f}")
w=max(rows,key=lambda r:r[1]); print("Vivado's worst: %s  Vivado slow %.2f fast %.2f, nextpnr %.2f (levels %s, logic %s, net %s)"%(w[3],w[1],w[2],w[0],w[4]['levels'],w[4]['logic'],w[4]['net']))
w=max(rows,key=lambda r:r[0]); print("nextpnr's worst: %s  nextpnr %.2f, Vivado slow %.2f fast %.2f (levels %s, logic %s, net %s)"%(w[3],w[0],w[1],w[2],w[4]['levels'],w[4]['logic'],w[4]['net']))
print("ten worst by ratio among nextpnr > 6 ns:")
for r in sorted([r for r in rows if r[0]>6],key=lambda r:r[0]/r[1])[:10]: print("  %.2f  np %.2f viv %.2f  lv %s  %s"%(r[0]/r[1],r[0],r[1],r[4]['levels'],r[3][:70]))
