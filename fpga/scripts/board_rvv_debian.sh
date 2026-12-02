#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Boot Debian (NFS root) on the shared VC707 with the vector extension: JTAG-load a bitstream
# built with RVV, send OpenSBI, the kernel with CONFIG_RISCV_ISA_V (build/linux-rvv) and a device
# tree with "v" (made here, beside that kernel) through the monitor's UDP loader, wait for SSH,
# then show what the system says about vectors and run linux/vtest there.
# The UART is left to the user's terminal (two readers on one port corrupt both); a loader packet
# cancels the monitor's own boot from the TFTP server, whose files are not touched.
# Must run under the board lock:
#   ~/synthgui-work/mapper-bisect/board-run.sh rv64g "<purpose>" -- fpga/scripts/board_rvv_debian.sh <bitstream> [seconds for SSH]
# JTAG load only; the BPI flash is never written.
set -u
[ -n "${BOARD_LOCK_HELD:-}" ] || { echo "run this through board-run.sh" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../.." && pwd)
bit=${1:?bitstream}; limit=${2:-420}
V=$root/build/linux-rvv; T=$root/tools/root
dtb=$V/legend64-vc707-rvv.dtb
cpp -nostdinc -undef -x assembler-with-cpp -P -DRVV -DTIMEBASE_HZ=${TIMEBASE_HZ:-50000000} "$root/linux/dts/legend64-vc707.dts" \
  | env LD_LIBRARY_PATH=$T/usr/lib/x86_64-linux-gnu $T/usr/bin/dtc -I dts -O dtb -o "$dtb" - || exit 1
$HOME/synthgui/build-deps/prefix/bin/openFPGALoader --cable digilent --freq 15000000 "$bit" 2>&1 | tr "\r" "\n" | grep -E "isc_done|rror" | tail -1
t0=$(date +%s)
until ping -c 1 -W 1 192.168.1.51 > /dev/null 2>&1; do [ $(( $(date +%s) - t0 )) -gt 90 ] && { echo "no ping answer in 90 s"; exit 1; }; done
echo "monitor answers ping after $(( $(date +%s) - t0 )) s"
ok=0
for i in $(seq 10); do
  timeout 180 python3 "$here/netload.py" $root/linux/out/fw_jump.bin@80000000 $V/kernel/arch/riscv/boot/Image@80200000 \
      $dtb@86000000 --jump 80000000 --arg 86000000 2>&1 | tail -4 | tee /dev/stderr | grep -q "jump to" && { ok=1; break; }
  sleep 1
done
[ $ok = 1 ] || { echo "the loader did not take the images"; exit 1; }
until timeout 2 bash -c '</dev/tcp/192.168.1.51/22' 2>/dev/null; do [ $(( $(date +%s) - t0 )) -gt $limit ] && { echo "SSH port not open after $limit s"; exit 1; }; sleep 2; done
echo "SSH port open after $(( $(date +%s) - t0 )) s"
S="ssh -o BatchMode=yes -o ConnectTimeout=20 -o StrictHostKeyChecking=no 192.168.1.51"
timeout 120 $S 'uname -a; cat /etc/debian_version; grep -m3 -E "^isa|^hart isa|^mmu" /proc/cpuinfo; dmesg | grep -i -E "ISA extensions|ELF cap|vector"; uptime' 2>&1
timeout 60 scp -o BatchMode=yes -o StrictHostKeyChecking=no "$V/vtest" 192.168.1.51:/tmp/vtest 2>&1 | tail -1
timeout 300 $S 'timeout 90 /tmp/vtest; rm -f /tmp/vtest' 2>&1
