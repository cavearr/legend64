#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Run ISA tests on legend64. usage: isa_legend64.sh [-v] [extra plusargs, e.g. +jitter]
#   default: the machine-level "p" environment images; -v: the virtual-memory "v" environment images
cd "$(dirname "$0")/.."
pat='build/sw/rv64/isa/*.hex'; skip='-v-'
if [ "${1:-}" = "-v" ]; then pat='build/sw/rv64/isa/*-v-*.hex'; skip='@none@'; shift; fi
export SIM=${LEGEND64_SIM:-./build/sim/legend64}   # LEGEND64_SIM: another build of the simulator (e.g. dual issue)
run() { r=$($SIM +hex=$1 +tohost=$(cat ${1%.hex}.tohost) +quiet +max_cycles=5000000 "${@:2}" | grep '@@'); case "$r" in *"exit code=0 "*) echo PASS;; *) echo "FAIL $(basename $1 .hex): $r";; esac; }
export -f run
ls $pat | grep -v -- "$skip" | xargs -P 12 -I{} bash -c "run {} $*" | sort | uniq -c
