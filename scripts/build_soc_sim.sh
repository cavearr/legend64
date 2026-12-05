#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build a simulator of the SoC: build_soc_sim.sh <testbench.sv> <output name> [more Verilator options, e.g. -GDUAL_ISSUE=1]
# VERILATOR_ARGS in the environment is passed on as well (-GRVV=1: tb_linux.sv with the vector extension).
set -e
cd "$(dirname "$0")/.."
# a Verilator built from source under tools/ if there is one (5.032 as packaged faults on some builds)
V=verilator; [ -x tools/verilator/bin/verilator ] && V=tools/verilator/bin/verilator
W="-Wno-fatal -Wno-WIDTH -Wno-CASEINCOMPLETE -Wno-UNUSED -Wno-UNOPTFLAT -Wno-PINMISSING -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-TIMESCALEMOD -Wno-GENUNNAMED -Wno-INITIALDLY -Wno-VARHIDDEN -Wno-IMPORTSTAR -Wno-UNSIGNED -Wno-CMPCONST -Wno-MULTIDRIVEN -Wno-BLKANDNBLK -Wno-STMTDLY -Wno-INFINITELOOP -Wno-SELRANGE"
$V --binary --timing -O3 --x-assign 0 --x-initial 0 $W ${VERILATOR_ARGS:-} --top-module tb "${@:3}" -Mdir build/sim/$2_obj -o ../$2 $1 fpga/tb/mdio_phy_model.sv \
  fpga/rtl/legend64_soc.sv fpga/rtl/legend_cache.sv fpga/rtl/legend_ram.sv fpga/rtl/legend_uart16550.sv fpga/rtl/legend_plic.sv \
  fpga/rtl/legend_eth.sv fpga/rtl/legend_mdio.sv fpga/rtl/legend_flash.sv fpga/rtl/litedram_line_adapter.sv rtl/legend64.sv rtl/legend64_bm.sv rtl/legend64_rvc.sv rtl/legend64_fpu.sv rtl/legend64_vec.sv > build/sim/$2.log 2>&1 || { grep -A6 "%Error" build/sim/$2.log | head -40; exit 1; }
