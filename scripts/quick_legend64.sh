#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# A quick check while working on the core: build the single-issue and dual-issue simulators,
# compare the single-issue ISA results with a kept reference (build/reg/base/isa.txt, from
# regress_legend64.sh on the reference build), run the ISA suite, the pair tests and CoreMark on
# the dual-issue build. usage: quick_legend64.sh [more -G options for the dual build]
cd "$(dirname "$0")/.."
(bash scripts/build_legend64.sh & DUAL=1 G="$*" bash scripts/build_legend64.sh & wait) 2>&1 | head -30
one() { r=$($SIM +hex=$1 +tohost=$(cat ${1%.hex}.tohost) +quiet +max_cycles=5000000 "${@:2}" 2>&1 | grep "@@ exit\|@@ timeout" | sed "s/ pairs=.*//"); echo "$(basename $1 .hex) $r"; }
export -f one
mkdir -p build/reg/q
export SIM=./build/sim/legend64; ls build/sw/rv64/isa/*.hex | xargs -P 8 -I{} bash -c "one {}" | sort > build/reg/q/isa0.txt
cmp build/reg/q/isa0.txt build/reg/base/isa.txt && echo "single issue: identical to the reference"
export SIM=./build/sim/legend64_d1; ls build/sw/rv64/isa/*.hex | xargs -P 8 -I{} bash -c "one {}" 2>&1 | sort > build/reg/q/isa1.txt
echo "dual: $(grep -c 'code=0 ' build/reg/q/isa1.txt) pass; not: $(grep -v 'code=0 ' build/reg/q/isa1.txt | cut -d' ' -f1 | tr '\n' ' ')"
for t in pairtest pairfull; do h=build/sw/rv64/$t.hex; echo "$t: $($SIM +hex=$h +tohost=$(cat ${h%.hex}.tohost) +quiet +max_cycles=5000000 | grep '@@ exit')"; done
export LEGEND64_SIM=build/sim/legend64_d1
for a in "" "+jitter" "+ishort"; do echo "lockstep [$a]: $(LEGEND64_ARGS="$a" python3 scripts/lockstep_qemu.py build/sw/rv64/pairtest.elf) random: $(LEGEND64_ARGS="$a" scripts/pairs_legend64.sh ${SEEDS:-40} | tr -s '\n ' ' ' | cut -c1-300)"; done
h=build/sw/rv64/coremark.hex; $SIM +hex=$h +tohost=$(cat ${h%.hex}.tohost) +quiet +stats | grep @@
