#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Random code for the dual-issue core (scripts/gen_pairs.py), each program run in lockstep with
# QEMU. usage: pairs_legend64.sh [seeds=20] [first seed=1]
# Environment: LEGEND64_SIM (the simulator), LEGEND64_ARGS (e.g. "+jitter"), JOBS.
cd "$(dirname "$0")/.."
P=tools/root/usr/bin/riscv64-unknown-elf-
# ZB=1: with the bit-manipulation instructions (gen_pairs.py, QEMU and the assembler told so)
O=build/sw/rv64/pairs${ZB:+zb}; mkdir -p $O; M=rv64gc${ZB:+_zba_zbb_zbc_zbs_zicond_zcb_zbkb_zbkx_zknd_zkne_zknh}
one() { s=$1; b=$O/p$s
  if [ ! -f $b.hex ]; then
    python3 scripts/gen_pairs.py $s > $b.S &&
    ${P}gcc -march=$M -mabi=lp64d -static -mcmodel=medany -nostdlib -nostartfiles -T sw/rv64/link.ld -Wl,--no-warn-rwx-segments -o $b.elf $b.S &&
    ${P}objcopy -O binary $b.elf $b.bin && python3 sw/common/bin2hex.py $b.bin $b.hex.tmp 8 &&
    ${P}nm $b.elf | awk '$3=="tohost"{print $1}' > $b.tohost && mv $b.hex.tmp $b.hex || { echo "BUILD FAILED p$s"; return; }
  fi
  python3 scripts/lockstep_qemu.py $b.elf 2>&1 | tail -1 | sed 's/steps=.*//'; }
export -f one; export P O M
seq ${2:-1} $(( ${2:-1} + ${1:-20} - 1 )) | xargs -P ${JOBS:-8} -I{} bash -c 'one {}' | sed 's/ p[0-9]* *$//' | sort | uniq -c
