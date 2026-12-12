#!/usr/bin/env bash
# No host disk or VM is used. Linux checks both filesystems after shutdown.
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
build=$(realpath "$1")
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
mkdir "$files/root"
head -c 131077 /dev/urandom > "$files/root/payload"
crc=$(gzip -n < "$files/root/payload" | tail -c8 | od -An -N4 -tx4 | tr -d ' ' | tr a-f A-F)
for disk in nvme sata; do
    truncate -s 20M "$files/$disk"
    sgdisk -n 1:2048:+16M "$files/$disk" >/dev/null
    truncate -s 16M "$files/$disk.ext"
    if [[ $disk == nvme ]]; then
        mke2fs -q -F -t ext2 -b 4096 -d "$files/root" "$files/$disk.ext"
    else
        mke2fs -q -F -t ext2 -b 1024 "$files/$disk.ext"
    fi
    dd if="$files/$disk.ext" of="$files/$disk" bs=1M seek=1 conv=notrunc,sparse status=none
done

check() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

check_copy() {
    expect_serial 'baremetal> '
    check 'disk list' $'disk2  NVMe\r?\n    disk2p1  Ext2\r?\ndisk3  AHCI\r?\n    disk3p1  Ext2'
    check 'disk info disk2' 'NVMe disk: QEMU NVMe Ctrl'
    check 'disk info disk3' 'AHCI disk: QEMU HARDDISK'
    for id in 2 3; do
        check "disk crc32 disk$id 40960" 'Disk LBA out of range'
        check "disk crc32 disk$id 18446744073709551615" 'Disk LBA out of range'
        check "mount disk${id}p1 /d$id" 'Ext2 mounted read-write'
    done
    check 'cp /d2/payload /d3/back' 'Ext2 file saved'
    check 'cp /d3/back /ram/via' $'\r?\n'
    check 'crc32 /ram/via' "$crc"
    check 'cp /ram/via /d2/back' 'Ext2 file saved'
    for id in 2 3; do
        check "umount /d$id" 'Ext2 unmounted'
        check "mount -o ro disk${id}p1 /d$id" 'Ext2 mounted read-only'
        check "crc32 /d$id/back" "$crc"
        check "echo x > /d$id/back" '[Rr]ead-only'
    done
}

# Use a non-default namespace and a later SATA port with a CD on port zero.
run_guest 'NVMe and SATA ext2 round trip' 2 128M check_copy \
    -machine q35 -kernel "$build/baremetal-os.elf" \
    -drive "file=$files/nvme,format=raw,if=none,id=n" \
    -device nvme,serial=TestNVMe,id=nv -device nvme-ns,drive=n,bus=nv,nsid=7 \
    -device ide-cd,bus=ide.0 -drive "file=$files/sata,format=raw,if=none,id=s" \
    -device ide-hd,drive=s,bus=ide.3

for disk in nvme sata; do
    dd if="$files/$disk" of="$files/$disk.ext" bs=1M skip=1 count=16 status=none
    e2fsck -fn "$files/$disk.ext" >/dev/null
    debugfs -R "dump /back $files/$disk.back" "$files/$disk.ext" >/dev/null
    cmp "$files/root/payload" "$files/$disk.back"
done

check_boot_disk() {
    expect_serial 'baremetal> '
    check 'disk info' "$label_prefix disk:"
    check "mount disk${id}p1 /boot" 'FAT32 mounted'
    check 'echo boot-ok > /boot/TEST.TXT' 'Disk file saved'
    check 'umount /boot' 'FAT32 unmounted'
    check "mount -o ro disk${id}p1 /boot" 'FAT32 mounted read-only'
    check 'cat /boot/TEST.TXT' $'\nboot-ok\r?\n'
}

if [[ ${2:-} == full ]]; then
    check_4kn() {
        expect_serial 'baremetal> '
        check 'disk info disk2' 'no supported 512-byte namespace'
        check 'disk list' 'No usable disks'
    }
    run_guest 'Reject an NVMe namespace with 4 KiB sectors' 1 128M check_4kn \
        -machine q35 -kernel "$build/baremetal-os.elf" \
        -drive "file=$files/nvme,format=raw,if=none,snapshot=on,id=n" \
        -device nvme,serial=TestNVMe,id=nv \
        -device nvme-ns,drive=n,bus=nv,logical_block_size=4096,physical_block_size=4096

    check_fault() {
        expect_serial 'baremetal> '
        check "disk crc32 disk$id 152" "$failure"
        check "disk crc32 disk$id 0" "$after"
    }
    cat > "$files/fault.ini" <<'INI'
[inject-error]
event = "read_aio"
sector = "152"
errno = "5"
once = "on"
immediately = "on"
INI
    for id in 2 3; do
        if [[ $id == 2 ]]; then
            device=nvme,drive=boot,serial=BootNVMe
            label_prefix=NVMe
            failure='NVMe command failed'
            after=$'\n[0-9A-F]{8}\r?\n'
        else
            device=ide-hd,drive=boot,bus=ide.0
            label_prefix=AHCI
            failure='AHCI command failed or timed out'
            after='Disk stopped'
        fi
        run_guest "$label_prefix read failure" 1 128M check_fault \
            -machine q35 -kernel "$build/baremetal-os.elf" \
            -drive "file=blkdebug:$files/fault.ini:$files/nvme,if=none,id=boot,format=raw,rerror=report" -device "$device"
        run_guest "UEFI boot and write over $label_prefix" 4 256M check_boot_disk \
            -machine q35 -bios "${OVMF_FIRMWARE:-/usr/share/ovmf/OVMF.fd}" \
            -drive "file=$build/baremetal-os-uefi.img,if=none,id=boot,format=raw,snapshot=on" -device "$device"
    done
fi
