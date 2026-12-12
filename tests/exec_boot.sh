#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
build=$1
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
cp "$build/exec-fixture" "$files/big"
cp "$files/big" "$files/terminal"
printf '\001' | dd of="$files/terminal" bs=1 seek=8 conv=notrunc status=none
printf 'X\n' > "$files/input"
{ printf BMTEXT01; cat "$build/hello"; } > "$files/old"
cp "$files/big" "$files/bad"
printf '\002' | dd of="$files/bad" bs=1 seek=8 conv=notrunc status=none
head -c 8192 "$files/big" > "$files/short"
printf BMEXEC02 > "$files/version"
cp "$files/big" "$files/long"
printf x >> "$files/long"
tar --format=ustar -cf "$files/apps.tar" -C "$files" big terminal input old bad short version long

check() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

check_exec() {
    local job memory ok=$'Page boundary\r?\nProgram exited with status 0'
    expect_serial 'baremetal> '
    check 'cd /ram' $'\r?\n'
    check './old' 'Hello, world!'
    check './old &' 'requires the foreground terminal'
    check './long' 'up to 65536 bytes'
    for image in bad short version; do
        check "./$image > input" 'Invalid or unsupported BMEXEC header'
    done
    check 'cat input' $'\nX\r?\n'
    check 'mount disk0p1 /fat' 'FAT32 mounted'
    check 'mount disk0p2 /ext' 'Ext2 mounted read-write'
    check 'cp big /fat/app' 'Disk file saved'
    check 'cp big /ext/app' 'Ext2 file saved'
    printf 'mem\r' >&"$serial_write"
    expect_serial '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    memory=${BASH_REMATCH[0]}
    expect_serial 'baremetal> '
    check './big' "$ok"
    check './terminal' "$ok"
    check './terminal &' 'requires the foreground terminal'
    check 'cp /fat/app copy' $'\r?\n'
    check './copy fault' 'Program fault \(CPU exception vector\) 14'
    check './copy | wc -c' $'\n14\r?\nProgram exited with status 0'
    check '/ext/app > copy' 'Program exited with status 0'
    check 'cat copy' $'\nPage boundary\r?\n'
    check 'rm copy' $'\r?\n'
    printf '/fat/app &\r' >&"$serial_write"
    expect_serial 'Started job ([0-9]+) /fat/app'
    job=${BASH_REMATCH[1]}
    expect_serial 'baremetal> '
    check "fg $job" "$ok"
    check 'mem' "$memory"
}

check_oom() {
    expect_serial 'baremetal> '
    check '/ram/big > /ram/input' 'Not enough memory to run program'
    check '/ram/old | /ram/big' 'requires the foreground terminal'
    check 'cat /ram/input' $'\nX\r?\n'
    check 'mem' '7 managed, 0 used, 7 free'
}

truncate -s 40M "$files/fat"
mkfs.fat -F32 -s 1 "$files/fat" >/dev/null
truncate -s 4M "$files/ext"
mke2fs -q -F -t ext2 -b 1024 "$files/ext"
truncate -s 48M "$files/disk"
sgdisk -n 1:2048:+40M -n 2:0:+4M "$files/disk" >/dev/null
dd if="$files/fat" of="$files/disk" bs=1M seek=1 conv=sparse,notrunc status=none
dd if="$files/ext" of="$files/disk" bs=1M seek=41 conv=sparse,notrunc status=none
run_guest 'Versioned programs on RAM, FAT32 and ext2' 4 64M check_exec \
    -kernel "$build/baremetal-os.elf" -initrd "$files/apps.tar" \
    -drive "file=$files/disk,if=ide,format=raw"
run_guest 'Partial image allocation cleanup' 1 64M check_oom \
    -kernel "$build/smp-fixture-ram_fragmented.elf" -initrd "$files/apps.tar"
