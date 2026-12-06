#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the legend64 simulator: build/sim/legend64
set -e
cd "$(dirname "$0")/.."
mkdir -p build/sim
# a Verilator built from source under tools/ if there is one
V=verilator; [ -x tools/verilator/bin/verilator ] && V=tools/verilator/bin/verilator
# DUAL=1 builds the dual-issue core as build/sim/legend64_d1; with NAME=x G="-GLATE_ALU=0 ..." as build/sim/legend64_x
N=${SNAME:-legend64}; G=${G:-}; [ "${DUAL:-0}" != 0 ] && { N=legend64_${NAME:-d$DUAL}; G="-GDUAL_ISSUE=$DUAL $G"; }
W="-Wno-fatal -Wno-WIDTH -Wno-CASEINCOMPLETE -Wno-UNUSED -Wno-UNOPTFLAT -Wno-PINMISSING -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-TIMESCALEMOD -Wno-GENUNNAMED -Wno-INITIALDLY -Wno-VARHIDDEN -Wno-IMPORTSTAR -Wno-UNSIGNED -Wno-CMPCONST"
$V --binary -O3 --x-assign 0 --x-initial 0 $W --top-module tb $G -Mdir build/sim/${N}_obj -o ../$N tb/tb_legend64.sv rtl/legend64.sv rtl/legend64_bm.sv rtl/legend64_rvc.sv rtl/legend64_fpu.sv rtl/legend64_vec.sv > build/sim/$N.log 2>&1 || { grep -A6 "%Error" build/sim/$N.log | head -60; exit 1; }
