#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build the simulator of the VC707's SD card slot (fpga/tb/tb_sd.sv): build_sd_tb.sh <output name> [more
# Verilator options, e.g. -GDUAL_ISSUE=1]; then  build/sim/<name> [+nosd] [+sdlog]  from the repository's root.
# The monitor it runs: make -C fpga/sw OUT=$PWD/build/fpga $PWD/build/fpga/boot_sdsim.hex
set -e
cd "$(dirname "$0")/.."
V=verilator; [ -x tools/verilator/bin/verilator ] && V=tools/verilator/bin/verilator
# (in a git worktree, which has no tools/verilator: the main checkout's)
m=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd) && [ "$V" = verilator ] && [ -x "$m/tools/verilator/bin/verilator" ] && V=$m/tools/verilator/bin/verilator
[ -n "$VERILATOR" ] && V=$VERILATOR
name=$1; shift
mkdir -p build/sim
W="-Wno-fatal -Wno-lint -Wno-style -Wno-WIDTH -Wno-CASEINCOMPLETE -Wno-UNUSED -Wno-UNOPTFLAT -Wno-PINMISSING -Wno-DECLFILENAME -Wno-BLKSEQ -Wno-TIMESCALEMOD -Wno-GENUNNAMED -Wno-INITIALDLY -Wno-VARHIDDEN -Wno-IMPORTSTAR -Wno-UNSIGNED -Wno-CMPCONST -Wno-MULTIDRIVEN -Wno-BLKANDNBLK -Wno-STMTDLY -Wno-INFINITELOOP -Wno-SELRANGE"
$V --binary --timing -O3 --x-assign 0 --x-initial 0 -j 4 $W --top-module tb -Mdir build/sim/${name}_obj -o ../$name "$@" fpga/tb/tb_sd.sv \
  fpga/tb/sd_model.sv fpga/rtl/legend_sd.sv fpga/rtl/legend_sd_cmd0.sv fpga/litesdcard/litesdcard_core.v \
  fpga/rtl/legend64_soc.sv fpga/rtl/legend_cache.sv fpga/rtl/legend_ram.sv fpga/rtl/legend_uart16550.sv fpga/rtl/legend_plic.sv \
  fpga/rtl/legend_eth.sv fpga/rtl/legend_mdio.sv fpga/rtl/legend_flash.sv rtl/legend64.sv rtl/legend64_rvc.sv rtl/legend64_fpu.sv > build/sim/$name.log 2>&1 || { grep -A6 "%Error" build/sim/$name.log | head -40; exit 1; }
