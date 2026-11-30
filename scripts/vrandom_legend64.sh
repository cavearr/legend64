#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Random vector programs on legend64 in lockstep with QEMU (scripts/gen_vrandom.py,
# scripts/lockstep_qemu.py): every register, vector registers included, after every instruction.
# usage: vrandom_legend64.sh [first seed=1] [seeds=24] [steps=400] [group ...]
cd "$(dirname "$0")/.."
first=${1:-1}; n=${2:-24}; steps=${3:-400}; shift 3 2>/dev/null
P=tools/root/usr/bin/riscv64-unknown-elf-
O=build/sw/rv64/vrandom
mkdir -p $O
one() {
  s=$1; shift; steps=$1; shift
  b=$O/v$s
  python3 scripts/gen_vrandom.py $s $steps "$@" > $b.S || { echo "FAIL gen $s"; return; }
  ${P}gcc -march=rv64gcv -mabi=lp64d -static -mcmodel=medany -nostdlib -nostartfiles -T sw/rv64/link.ld \
    -Wl,--no-warn-rwx-segments -o $b.elf $b.S 2> $b.err || { echo "FAIL build $s: $(head -3 $b.err)"; return; }
  ${P}objcopy -O binary $b.elf $b.bin && python3 sw/common/bin2hex.py $b.bin $b.hex 8
  ${P}nm $b.elf | awk '$3=="tohost"{print $1}' > $b.tohost
  python3 scripts/lockstep_qemu.py $b.elf 2>&1 | tail -1
}
export -f one; export P O
seq $first $((first + n - 1)) | xargs -P 12 -I{} bash -c "one {} $steps $*" > $O/result.$first
grep -v '^OK ' $O/result.$first | head -40
echo "$(grep -c '^OK ' $O/result.$first) of $n passed"
