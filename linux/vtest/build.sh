#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build what the simulated SoC needs to run vtest under a kernel with CONFIG_RISCV_ISA_V:
#   $OUT/initramfs.cpio.gz   /init = vtest, and an empty /dev
#   $OUT/legend64-rvv.dtb    the board's device tree with "v", pointing at that initramfs
# (the kernel itself: linux/kernel/legend64_defconfig plus CONFIG_RISCV_ISA_V=y and
# CONFIG_RISCV_ISA_V_DEFAULT_ENABLE=y, built into another directory)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); R=$(cd "$here/../.." && pwd)
OUT=${OUT:-$R/build/linux-rvv}
export PATH=$R/linux/tools/root/usr/bin:$PATH
export LD_LIBRARY_PATH=$R/linux/tools/root/usr/lib/x86_64-linux-gnu
mkdir -p "$OUT"
riscv64-linux-gnu-gcc -march=rv64gc -mabi=lp64d -O2 -static -nostdlib -nostartfiles -ffreestanding -fno-pic -no-pie \
  -fno-tree-loop-distribute-patterns -fno-stack-protector -Wa,-march=rv64gcv -Wl,-e,_start -o "$OUT/vtest" \
  "$here/vregs.S" "$here/vtest.c" "$R/sw/vbench/kernels.S"
python3 - "$OUT/vtest" "$OUT/initramfs.cpio" <<'PY'
import sys
def ent(name, mode, data=b""):
    h = "070701" + "".join("%08x" % v for v in (1, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name) + 1, 0))
    b = h.encode() + name.encode() + b"\0"
    b += b"\0" * (-len(b) % 4) + data
    return b + b"\0" * (-len(b) % 4)
out = ent("dev", 0o040755) + ent("init", 0o100755, open(sys.argv[1], "rb").read()) + ent("TRAILER!!!", 0)
open(sys.argv[2], "wb").write(out + b"\0" * (-len(out) % 512))
PY
gzip -9nf "$OUT/initramfs.cpio"
size=$(stat -c %s "$OUT/initramfs.cpio.gz")
T=$R/tools/root
cpp -nostdinc -undef -x assembler-with-cpp -P -DRVV -DTIMEBASE_HZ=${TIMEBASE_HZ:-50000000} \
    -DBOOTARGS="\"console=ttyS0,115200 earlycon rdinit=/init\"" -DINITRD_START=0x88000000 \
    -DINITRD_END=$(printf '0x%x' $((0x88000000 + size))) "$R/linux/dts/legend64-vc707.dts" \
  | env LD_LIBRARY_PATH=$T/usr/lib/x86_64-linux-gnu $T/usr/bin/dtc -I dts -O dtb -o "$OUT/legend64-rvv.dtb" -
ls -l "$OUT/vtest" "$OUT/initramfs.cpio.gz" "$OUT/legend64-rvv.dtb"
