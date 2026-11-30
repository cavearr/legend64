#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build and run the simulation of the PHY management interface (fpga/tb/tb_mdio.sv): legend_mdio against two PHY models.
set -e
cd "$(dirname "$0")/.."
V=verilator; [ -x tools/verilator/bin/verilator ] && V=tools/verilator/bin/verilator
m=$(cd "$(git rev-parse --git-common-dir 2>/dev/null)/.." 2>/dev/null && pwd) && [ "$V" = verilator ] && [ -x "$m/tools/verilator/bin/verilator" ] && V=$m/tools/verilator/bin/verilator
[ -n "$VERILATOR" ] && V=$VERILATOR
mkdir -p build/sim
$V --binary --timing -Wno-fatal -Wno-WIDTH -Wno-UNUSED -Wno-STMTDLY -Wno-TIMESCALEMOD -Wno-INITIALDLY -Wno-BLKSEQ -Wno-DECLFILENAME --top-module tb \
  -Mdir build/sim/mdio_obj -o ../mdio_tb fpga/tb/tb_mdio.sv fpga/tb/mdio_phy_model.sv fpga/rtl/legend_mdio.sv > build/sim/mdio_tb.log 2>&1 || { grep -A6 "%Error" build/sim/mdio_tb.log | head -30; exit 1; }
build/sim/mdio_tb | grep "@@"
