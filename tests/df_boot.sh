#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
build=$1
block_size=${2:-1024}
kib_per_block=$((block_size/1024))
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT

truncate -s 64M "$files/fat"
mkfs.fat -F32 -s 1 "$files/fat" >/dev/null
u32() { od -An -tu4 -N4 -j "$2" "$1"; }
reserved=$(od -An -tu2 -N2 -j14 "$files/fat")
fat_sectors=$(u32 "$files/fat" 36)
clusters=$(( $(u32 "$files/fat" 32) - reserved - 2 * fat_sectors ))
# Only the root cluster is occupied. Reserve another in the second FAT alone
# and leave a plausible but false free count in the primary FSInfo sector.
printf '\377\377\377\017' | dd of="$files/fat" bs=1 seek=$(((reserved + fat_sectors)*512 + 400)) conv=notrunc status=none
printf '\001\000\000\000' | dd of="$files/fat" bs=1 seek=$((512 + 488)) conv=notrunc status=none
truncate -s 16M "$files/ext"
mke2fs -q -F -t ext2 -b "$block_size" -g 1024 -O none,filetype,sparse_super,resize_inode "$files/ext"
# e2fsprogs lists actual group metadata locations. Count the blocks named
# in those ranges independently of the kernel's sparse-super calculation.
ext_total=$(dumpe2fs "$files/ext" 2>/dev/null | awk '
    /^Block count:/ {total=$3}
    /^First block:/ {meta=$3}
    /superblock at/ {meta++; split($NF,a,"-"); meta+=a[2]-a[1]+1}
    /Reserved GDT blocks at/ {split($NF,a,"-"); meta+=a[2]-a[1]+1}
    /Block bitmap at|Inode bitmap at/ {meta++}
    /Inode table at/ {split($4,a,"-"); meta+=a[2]-a[1]+1}
    END {print total-meta}')
ext_free=$(u32 "$files/ext" 1036)
ext_reserve=$(u32 "$files/ext" 1032)
truncate -s 84M "$files/disk"
sgdisk -n 1:2048:+64M -n 2:0:+16M "$files/disk" >/dev/null
dd if="$files/fat" of="$files/disk" bs=1M seek=1 conv=sparse,notrunc status=none
dd if="$files/ext" of="$files/disk" bs=1M seek=65 conv=sparse,notrunc status=none

check() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}
fat_row() {
    local used=$1
    printf '/fat +FAT32 +%d +%d +%d +%d%%' "$(((clusters+1)/2))" "$(((used+1)/2))" \
        "$(((clusters-used+1)/2))" "$(((100*used+clusters-1)/clusters))"
}
ext_row() {
    local used=$((ext_total-ext_free+$1)) avail=$((ext_free-ext_reserve-$1))
    printf '/ext +ext2 +%d +%d +%d +%d%%' "$((ext_total*kib_per_block))" "$((used*kib_per_block))" "$((avail*kib_per_block))" "$(((100*used+used+avail-1)/(used+avail)))"
}
readonly_checks() {
    expect_serial 'baremetal> '
    check df 'No disk filesystems mounted'
    check 'df /' 'virtual root'
    check 'df /ram' 'shares kernel memory'
    check 'df /ram/missing' 'File not found'
    check 'mount -o ro disk0p1 /fat' 'FAT32 mounted read-only'
    check 'mount -o ro disk0p2 /ext' 'Ext2 mounted read-only'
    printf 'df\r' >&"$serial_write"
    expect_serial "$(fat_row 2)"
    expect_serial "$(ext_row 0)"
    expect_serial 'baremetal> '
    check 'df -h /fat' '/fat +FAT32 +[0-9]+\.[0-9]MiB +1\.0KiB'
    printf 'df -h -- /ex\t\r' >&"$serial_write"
    expect_serial '/ext +ext2 +[0-9]+\.[0-9]MiB'
    expect_serial 'baremetal> '
    check 'df /ext/missing' 'Ext2 entry not found'
}
writable_checks() {
    expect_serial 'baremetal> '
    check 'mount disk0p2 /ext' 'Ext2 mounted read-write'
    check 'cd /ext' 'cd /ext'
    check 'df .' "$(ext_row 0)"
    check 'echo data > /ram/source' 'echo data'
    check 'cp /ram/source "-test file"' 'Ext2 file saved'
    check 'df -- "-test file"' "$(ext_row 1)"
    check 'rm "-test file"' 'Ext2 entry removed'
    check 'df .' "$(ext_row 0)"
    check 'cd /' 'cd /'
    check 'umount /ext' 'Ext2 unmounted'
    check 'mount disk0p2 /ext' 'Ext2 mounted read-write'
    check 'df /ext' "$(ext_row 0)"
    check 'mount disk0p1 /fat' 'FAT32 mounted'
    printf 'df /fat\r' >&"$serial_write"
    expect_serial 'Use%'
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted'
    expect_serial 'baremetal> '
    check 'echo data > /fat/test' 'Disk file saved'
    check 'df /fat/test' "$(fat_row 3)"
    check 'ln -s /fat/test /ext/Link' 'Ext2 file saved'
    check 'df /ext/Link' "$(fat_row 3)"
}
error_checks() {
    expect_serial 'baremetal> '
    check 'mount -o ro disk0p1 /fat' 'FAT32 mounted read-only'
    check 'mount -o ro disk0p2 /ext' 'Ext2 mounted read-only'
    printf 'df\r' >&"$serial_write"
    expect_serial '/fat +FAT32 +ATA device error'
    expect_serial "$(ext_row 0)"
    expect_serial 'baremetal> '
}
disk=(-kernel "$build/baremetal-os.elf" -drive "file=$files/disk,if=ide,format=raw")
before=$(sha256sum "$files/disk")
run_guest 'Read-only disk usage' 1 64M readonly_checks "${disk[@]}"
printf '[inject-error]\nevent = "read_aio"\nerrno = "5"\nsector = "%d"\n' \
    "$((2048 + reserved + 5))" > "$files/fault"
run_guest 'Disk usage continues after a failed FAT read' 1 64M error_checks \
    -kernel "$build/baremetal-os.elf" -drive "file=blkdebug:$files/fault:$files/disk,if=ide,format=raw,rerror=report"
[[ $(sha256sum "$files/disk") == "$before" ]]
run_guest 'Live disk usage and cancellation' 1 64M writable_checks "${disk[@]}"
