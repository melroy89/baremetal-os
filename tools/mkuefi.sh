#!/usr/bin/env bash
# Build a removable-media GPT/ESP image using native host tools, without mounts.
set -euo pipefail
image=$1 kernel=$2 loader=$3 archive=${4:-}
stage=$(mktemp "${image}.XXXXXX")
trap 'rm -f "$stage"' EXIT
truncate -s 144M "$stage"
sgdisk --clear --new=1:2048:+128M --typecode=1:ef00 --change-name=1:'EFI System' "$stage" >/dev/null
esp="${stage}@@1048576"
mformat -i "$esp" -F -T 262144 -v BAREMETAL ::
mmd -i "$esp" ::/EFI ::/EFI/BOOT ::/BOOT
mcopy -i "$esp" "$loader" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$esp" "$kernel" ::/BOOT/KERNEL.ELF
if [[ -n $archive ]]; then
    mcopy -i "$esp" "$archive" ::/BOOT/RAMFS.TAR
fi
mv "$stage" "$image"
