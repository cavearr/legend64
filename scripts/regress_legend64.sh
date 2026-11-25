#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# The core's whole simulation regression against one build of the simulator, with the numbers
# kept: regress_legend64.sh <simulator> <output directory>
#   ISA suite (p, v, p with bus jitter), trace identity with and without jitter, lockstep against
#   QEMU on every ISA ELF, trap stress, and Dhrystone and CoreMark for cycles and instructions.
cd "$(dirname "$0")/.."
export LEGEND64_SIM=$(realpath "$1"); O=$2; mkdir -p "$O"
J=${JOBS:-8}
one() { r=$($LEGEND64_SIM +hex=$1 +tohost=$(cat ${1%.hex}.tohost) +quiet +max_cycles=5000000 "${@:2}" | grep '@@'); echo "$(basename $1 .hex) $r"; }
export -f one
ls build/sw/rv64/isa/*.hex | xargs -P $J -I{} bash -c "one {}" | sort > $O/isa.txt
ls build/sw/rv64/isa/*.hex | grep -v -- -v- | xargs -P $J -I{} bash -c "one {} +jitter" | sort > $O/isa_jitter.txt
echo "isa p:      $(grep -v -- -v- $O/isa.txt | grep -c 'code=0 ') pass, fail: $(grep -v -- -v- $O/isa.txt | grep -v 'code=0 ' | cut -d' ' -f1 | tr '\n' ' ')"
echo "isa v:      $(grep -- -v- $O/isa.txt | grep -c 'code=0 ') pass, fail: $(grep -- -v- $O/isa.txt | grep -v 'code=0 ' | cut -d' ' -f1 | tr '\n' ' ')"
echo "isa jitter: $(grep -c 'code=0 ' $O/isa_jitter.txt) pass, fail: $(grep -v 'code=0 ' $O/isa_jitter.txt | cut -d' ' -f1 | tr '\n' ' ')"
awk '{for(i=1;i<=NF;i++){if($i~/^cycles=/){split($i,a,"=");c+=a[2]} if($i~/^instret=/){split($i,b,"=");n+=b[2]}}} END{printf "isa totals: cycles=%d instret=%d ipc=%.4f\n",c,n,n/c}' $O/isa.txt
echo "jitter trace identity: $(JOBS=$J bash scripts/jitter_legend64.sh | tr '\n' ' ')"
ls build/sw/rv64/isa/*.elf | xargs -P $J -I{} bash -c 'echo "$(python3 scripts/lockstep_qemu.py {} 2>&1 | tail -1) [$(basename {} .elf)]"' | sort -t[ -k2 > $O/lockstep.txt
echo "lockstep:   $(grep -c '^OK' $O/lockstep.txt) OK, $(grep -vc '^OK' $O/lockstep.txt) not OK, steps=$(awk '/^OK/{split($3,a,"=");s+=a[2]} END{print s}' $O/lockstep.txt)"
grep -v '^OK' $O/lockstep.txt | head -20
echo "trapstress: $(bash scripts/trapstress_legend64.sh | tr '\n' ' ')"
for b in dhrystone coremark; do h=build/sw/rv64/$b.hex
  r=$($LEGEND64_SIM +hex=$h +tohost=$(cat ${h%.hex}.tohost) +max_cycles=200000000 | tee $O/$b.out | grep '@@'); echo "$b: $r"; done
