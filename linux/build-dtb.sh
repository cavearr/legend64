#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Compile the board device trees into out/.  No root needed.
#   out/legend64-vc707.dtb            NFS root (the default bootargs in the .dts)
#   out/legend64-vc707-initramfs.dtb  boots out/initramfs.cpio.gz preloaded at INITRD_ADDR
# Overrides (environment):
#   TIMEBASE_HZ=12500000 ./build-dtb.sh      CPU/mtime clock, default 50000000
#   BOOTARGS_NFS="..." / BOOTARGS_INITRAMFS="..."   replace a command line
#   INITRD_ADDR=0x88000000                   where the boot monitor puts the initramfs
#   SD=1                                     with the SD card slot (/dev/mmcblk0): only for a bitstream that has it
#   SD=lowrisc                               the same with lowRISC's SD host (the lowrisc-chip VC707 system)
#   SD=lowrisc-sdhci                         the same slot through the SD Host Controller standard's registers (bitstream 00003020 on)
#   VIDEO=lowrisc                            lowRISC's text display on HDMI (the lowrisc-chip VC707 system)
#   VIDEO=lowrisc-fb                         its graphics instead: a 1024 x 768 frame buffer of 256 colours
#   PHY=1                                    the Ethernet PHY on the MAC's MDIO (a bitstream that has it)
#   SD_HZ=12500000                           with SD=1: the card's fastest clock, default 25000000
#   RVV=1                                    the core has the vector extension ("v" in the ISA strings)
#   ZB=1                                     the core has BITMANIP (Zba, Zbb, Zbs, Zbc, Zicond, Zcb, Zbk*, Zkn*)
# The initramfs variant records the exact initramfs size, so rerun this after
# build-initramfs.sh.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
T=${TOOLS_ROOT:-/home/jonathan/riscv/tools/root}
DTC="env LD_LIBRARY_PATH=$T/usr/lib/x86_64-linux-gnu $T/usr/bin/dtc"
CPP="cpp -nostdinc -undef -x assembler-with-cpp -P"
TIMEBASE_HZ=${TIMEBASE_HZ:-50000000}
INITRD_ADDR=${INITRD_ADDR:-0x88000000}
BOOTARGS_INITRAMFS=${BOOTARGS_INITRAMFS:-console=ttyS0,115200 earlycon rdinit=/init}
dts=$here/dts/legend64-vc707.dts
if [ "${SD:-0}" = 1 ]; then CPP="$CPP -DLEGEND_SD"; elif [ "${SD:-0}" = lowrisc ]; then CPP="$CPP -DLOWRISC_SD"; elif [ "${SD:-0}" = lowrisc-sdhci ]; then CPP="$CPP -DLOWRISC_SD -DLOWRISC_SDHCI"; fi
[ "${PHY:-0}" = 1 ] && CPP="$CPP -DLEGEND_PHY"
[ "${ZB:-0}" = 1 ] && CPP="$CPP -DZB"
[ "${VIDEO:-0}" = lowrisc ] && CPP="$CPP -DLOWRISC_VIDEO"
[ "${VIDEO:-0}" = lowrisc-fb ] && CPP="$CPP -DLOWRISC_FB"
[ "${SD:-0}" != 0 ] && [ -n "${SD_HZ:-}" ] && CPP="$CPP -DLEGEND_SD_HZ=$SD_HZ"
mkdir -p "$here/out"

nfs_args=(-DTIMEBASE_HZ="$TIMEBASE_HZ")
[ -n "${RVV:-}" ] && nfs_args+=(-DRVV)
[ -n "${BOOTARGS_NFS:-}" ] && nfs_args+=(-DBOOTARGS="\"$BOOTARGS_NFS\"")
$CPP "${nfs_args[@]}" "$dts" | $DTC -I dts -O dtb -o "$here/out/legend64-vc707.dtb" -

rd=$here/out/initramfs.cpio.gz
if [ -f "$rd" ]; then
    size=$(stat -c %s "$rd")
    end=$(printf '0x%x' $((INITRD_ADDR + size)))
    $CPP ${RVV:+-DRVV} -DTIMEBASE_HZ="$TIMEBASE_HZ" -DBOOTARGS="\"$BOOTARGS_INITRAMFS\"" \
         -DINITRD_START="$INITRD_ADDR" -DINITRD_END="$end" "$dts" \
        | $DTC -I dts -O dtb -o "$here/out/legend64-vc707-initramfs.dtb" -
    echo "initramfs variant: initrd $INITRD_ADDR..$end ($size bytes)"
else
    echo "out/initramfs.cpio.gz missing: initramfs DTB variant not built" >&2
fi
cp "$here"/out/legend64-vc707*.dtb "$here/dts/"
ls -l "$here"/out/*.dtb
