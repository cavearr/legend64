#!/bin/bash
# JTAG-load a bitstream and watch the boot from the network only: the UART is left to the
# user's terminal (two readers on one port corrupt both). The monitor boots by TFTP by itself.
# usage (under board-run.sh): board_quiet.sh <bitstream> [seconds to wait for SSH, default 300]
set -u
[ -n "${BOARD_LOCK_HELD:-}" ] || { echo "run this through board-run.sh" >&2; exit 2; }
bit=${1:?bitstream}; limit=${2:-300}
$HOME/synthgui/build-deps/prefix/bin/openFPGALoader --cable digilent --freq 15000000 "$bit" 2>&1 | tr "\r" "\n" | grep -E "isc_done|rror" | tail -2
t0=$(date +%s)
until ping -c 1 -W 1 192.168.1.51 > /dev/null 2>&1; do [ $(( $(date +%s) - t0 )) -gt 60 ] && { echo "no ping answer in 60 s"; exit 1; }; done
echo "monitor answers ping after $(( $(date +%s) - t0 )) s"
until timeout 2 bash -c '</dev/tcp/192.168.1.51/22' 2>/dev/null; do [ $(( $(date +%s) - t0 )) -gt $limit ] && { echo "SSH port not open after $limit s"; exit 1; }; sleep 2; done
echo "SSH port open after $(( $(date +%s) - t0 )) s"
ping -c 3 -W 1 192.168.1.51 | tail -2
