#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Run linux/vtest on the shared VC707: JTAG-load a bitstream built with RVV, stop the monitor's
# network boot, send OpenSBI, the kernel with CONFIG_RISCV_ISA_V, a device tree with "v" and the
# vtest initramfs through the UDP loader, and print the console until the test has finished.
# Nothing on the TFTP server and nothing in linux/out is used except OpenSBI: the kernel and the
# initramfs are build/linux-rvv's, the device tree is made here beside them.
# Must run under the board lock:
#   ~/synthgui-work/mapper-bisect/board-run.sh rv64g "<purpose>" -- fpga/scripts/board_vtest.sh <bitstream>
# This reads the UART: not while a terminal program has /dev/ttyUSB0 open (two readers corrupt both).
# JTAG load only; the BPI flash is never written.
set -u
[ -n "${BOARD_LOCK_HELD:-}" ] || { echo "run this through board-run.sh" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd)
bit=${1:?bitstream}
V=$root/build/linux-rvv; T=$root/tools/root
rd=$V/initramfs.cpio.gz
dtb=$V/legend64-vc707-rvv-vtest.dtb
end=$(printf '0x%x' $((0x88000000 + $(stat -c %s "$rd"))))
cpp -nostdinc -undef -x assembler-with-cpp -P -DRVV -DTIMEBASE_HZ=${TIMEBASE_HZ:-50000000} \
    -DBOOTARGS='"console=ttyS0,115200 earlycon rdinit=/init"' -DINITRD_START=0x88000000 -DINITRD_END=$end \
    "$root/linux/dts/legend64-vc707.dts" \
  | env LD_LIBRARY_PATH=$T/usr/lib/x86_64-linux-gnu $T/usr/bin/dtc -I dts -O dtb -o "$dtb" - || exit 1
(python3 "$here/serial.py" chat 120 "any key" " " "> " "" 2>&1) &
cap=$!
sleep 0.5
$HOME/synthgui/build-deps/prefix/bin/openFPGALoader --cable digilent --freq 15000000 "$bit" 2>&1 | tr "\r" "\n" | grep -E "isc_done" | tail -1
wait $cap
echo; echo "--- network load"
ping -c 2 -W 1 192.168.1.51 > /dev/null
(sleep 1; python3 "$here/netload.py" $root/linux/out/fw_jump.bin@80000000 \
    $V/kernel/arch/riscv/boot/Image@80200000 $dtb@86000000 $rd@88000000 \
    --jump 80000000 --arg 86000000 1>&2) &
python3 "$here/serial.py" capture ${2:-120} --until "VTEST "
wait
