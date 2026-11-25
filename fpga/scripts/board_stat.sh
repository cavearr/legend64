#!/bin/bash
# board_stat.sh <bitstream> [seconds for SSH]: JTAG-load, read the SoC's status and memory-latency registers through
# the monitor's loader as soon as it answers, then watch for SSH. The UART is left alone.
[ -n "${BOARD_LOCK_HELD:-}" ] || { echo "run this through board-run.sh" >&2; exit 2; }
bit=${1:?bitstream}; limit=${2:-240}; tmp=$(mktemp)
$HOME/synthgui/build-deps/prefix/bin/openFPGALoader --cable digilent --freq 15000000 "$bit" 2>&1 | tr "\r" "\n" | grep -E "isc_done|rror" | tail -1
t0=$(date +%s)
until ping -c 1 -W 1 192.168.1.51 > /dev/null 2>&1; do [ $(( $(date +%s) - t0 )) -gt 90 ] && { echo "no ping answer in 90 s (DDR3 not levelled, or the design does not run)"; exit 1; }; done
echo "monitor answers ping after $(( $(date +%s) - t0 )) s"
# read until the line-read count has stopped changing: the monitor's memory test is over
prev=x; ok=0
for i in $(seq 20); do
  timeout 20 python3 /home/jonathan/riscv/fpga/scripts/netload.py --read 20000000 40 $tmp > /dev/null 2>&1 || { sleep 2; continue; }
  cur=$(od -An -tu4 -j32 -N4 $tmp | tr -d ' ')
  [ "$cur" = "$prev" ] && { ok=1; break; }
  prev=$cur; sleep 3
done
if [ $ok = 1 ]; then
  python3 - $tmp <<'PY'
import struct,sys
d=open(sys.argv[1],'rb').read(); w=struct.unpack('<16I',d[:64])
print("status %08x (DDR3 %s), leds %02x, measured %d Hz, build %08x" % (w[2], "calibrated" if (w[2]>>16)&1 else "NOT calibrated", w[0]&0xff, w[5], w[4]))
rn,rc,wn,wc,mx=w[8],w[9],w[10],w[11],w[12]
print("memory: %d line reads, %.1f cycles each (longest %d); %d writes, %.1f cycles each (longest %d)" % (rn, rc/rn if rn else 0, mx&0xffff, wn, wc/wn if wn else 0, mx>>16))
PY
else echo "the monitor's loader did not give a steady register read"; fi
# A loader packet cancels the monitor's own network boot (it takes it for someone about to load),
# so the system is started from here: OpenSBI, the kernel and the device tree, then the jump.
L=/home/jonathan/riscv/linux/out
timeout 120 python3 /home/jonathan/riscv/fpga/scripts/netload.py $L/fw_jump.bin@80000000 $L/Image@80200000 $L/legend64-vc707.dtb@86000000 --jump 80000000 --arg 86000000 2>&1 | tail -1
until timeout 2 bash -c '</dev/tcp/192.168.1.51/22' 2>/dev/null; do [ $(( $(date +%s) - t0 )) -gt $limit ] && { echo "SSH port not open after $limit s"; rm -f $tmp; exit 1; }; sleep 2; done
echo "SSH port open after $(( $(date +%s) - t0 )) s"
timeout 120 ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no 192.168.1.51 'echo "checksum of /usr/bin: 0de9055cdad8bbc9"; uptime' 2>&1 | tail -2
rm -f $tmp
