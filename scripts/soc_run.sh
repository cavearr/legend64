#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Run a bare program on the simulated SoC (fpga/tb/tb_linux.sv), through the cache, taking the
# arguments of the core's own simulator: soc_run.sh +hex=<x.hex> +tohost=<addr> [+trace=<file>] ...
# (<x.bin> beside the hex file is what is loaded, at 0x8000_0000). So that
#   LEGEND64_SIM=scripts/soc_run.sh scripts/lockstep_qemu.py <elf>      and
#   LEGEND64_SIM=scripts/soc_run.sh scripts/pairs_legend64.sh
# follow a program on the SoC. SOC_SIM: the simulator (default build/sim/linux_tb_d1).
cd "$(dirname "$0")/.."
args=()
for a in "$@"; do case "$a" in
  +hex=*) h=${a#+hex=}; args+=("+load0=${h%.hex}.bin@80000000");;
  +quiet) ;;
  *) args+=("$a");;
esac; done
${SOC_SIM:-build/sim/linux_tb_d1} "${args[@]}" 2>&1 | grep -a '@@ exit\|@@ stopped'
