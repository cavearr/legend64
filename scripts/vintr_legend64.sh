#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Vector programs under timer interrupts: the same random program (scripts/gen_vrandom.py) is run
# without interrupts and with one every 30 to 157 cycles, and the two traces of the program
# proper (every register written, vector registers included) must be the same.
# usage: vintr_legend64.sh [first seed=1] [seeds=24] [steps=300] [group ...]
cd "$(dirname "$0")/.."
first=${1:-1}; n=${2:-24}; steps=${3:-300}; shift 3 2>/dev/null
P=tools/root/usr/bin/riscv64-unknown-elf-
O=build/sw/rv64/vintr
mkdir -p $O
one() {
  s=$1; shift; steps=$1; shift
  for v in a b; do
    b=$O/v$s$v
    python3 scripts/gen_vrandom.py $s $steps "$@" $([ $v = b ] && echo irq) > $b.S || { echo "FAIL gen $s"; return; }
    ${P}gcc -march=rv64gcv -mabi=lp64d -static -mcmodel=medany -nostdlib -nostartfiles -T sw/rv64/link.ld \
      -Wl,--no-warn-rwx-segments -o $b.elf $b.S 2> $b.err || { echo "FAIL build $s: $(head -3 $b.err)"; return; }
    ${P}objcopy -O binary $b.elf $b.bin && python3 sw/common/bin2hex.py $b.bin $b.hex 8
    r=$(${LEGEND64_SIM:-./build/sim/legend64} +hex=$b.hex +tohost=$(${P}nm $b.elf | awk '$3=="tohost"{print $1}') +quiet +max_cycles=20000000 +trace=$b.tr $LOCKSTEP_SIM_ARGS | grep '@@')
    case "$r" in *"exit code=0 "*) ;; *) echo "FAIL v$s$v: $r"; return;; esac
  done
  lo=$(${P}nm $O/v${s}a.elf | awk '$3=="main"{print $1}'); hi=$(${P}nm $O/v${s}a.elf | awk '$3=="mtrap"{print $1}')
  python3 - $O/v${s}a.tr $O/v${s}b.tr $lo $hi <<'PY'
import sys
lo, hi = int(sys.argv[3], 16), int(sys.argv[4], 16)
def events(path):
    ev, keep, irqs = [], False, 0
    for line in open(path):
        f = line.split()
        if f[0] == "T":
            keep = False
            irqs += int(f[2], 16) >> 63
        elif f[0] in "VC":
            if keep: ev.append(line)
        else:
            keep = lo <= int(f[0], 16) < hi
            if keep: ev.append(line)
    return ev, irqs
a, _ = events(sys.argv[1]); b, irqs = events(sys.argv[2])
# the simulation stops at the store to tohost: whether the line of the instruction before it is
# still written depends on the bus timing
n = min(len(a), len(b))
if abs(len(a) - len(b)) <= 2 and a[:n] == b[:n] and irqs > 0: print(f"OK {n} lines, {irqs} interrupts")
else:
    i = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y), min(len(a), len(b)))
    print(f"FAIL {sys.argv[2]}: {irqs} interrupts, differs at line {i}: {a[i].strip() if i < len(a) else '-'} | {b[i].strip() if i < len(b) else '-'}")
PY
}
export -f one; export P O
seq $first $((first + n - 1)) | xargs -P 12 -I{} bash -c "one {} $steps $*" > $O/result.$first
grep -v '^OK ' $O/result.$first | head -40
echo "$(grep -c '^OK ' $O/result.$first) of $n passed"
