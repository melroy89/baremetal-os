#!/usr/bin/env bash
# Access the same VirtIO disk from a shell command, a network transfer and a
# user program. Firmware placement of both low and high BARs varies by machine.
set -euo pipefail
source tests/qemu_serial.sh
build=$(realpath "$1")
firmware=${OVMF_FIRMWARE:-/usr/share/ovmf/OVMF.fd}
size=$(wc -c < "$build/hello")

check() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

check_io() {
    expect_serial 'baremetal> '
    check 'net info' "Driver: $driver"
    check 'net static 10.0.2.15/24' 'IPv4: static'
    check 'disk list' 'disk1p1  FAT32'
    check 'mount disk1p1 /esp' 'FAT32 mounted'
    check 'tftp get 10.0.2.2 hello /esp/HELLO' "TFTP received $size bytes"
    check 'umount /esp' 'unmounted'
    check 'mount -o ro disk1p1 /esp' 'FAT32 mounted read-only'
    check 'wc -c /esp/HELLO' "$size /esp/HELLO"
    check '/esp/HELLO' 'Hello, world!'
}

probe() {
    local machine=$1 boot=$2 driver=$3 device=$3
    local -a options=()
    case "$boot" in
        direct) options=(-kernel "$build/baremetal-os.elf") ;;
        bios-iso) options=(-cdrom "$build/baremetal-os.iso" -boot order=d) ;;
        uefi-iso) options=(-bios "$firmware" -cdrom "$build/baremetal-os.iso" -boot order=d) ;;
        native) options=(-bios "$firmware") ;;
    esac
    if [[ $driver == virtio-net ]]; then device=virtio-net-pci,disable-legacy=on; fi
    run_guest "$machine $boot $driver + virtio-blk" 2 256M check_io \
        -machine "$machine" "${options[@]}" \
        -drive "file=$build/baremetal-os-uefi.img,format=raw,if=none,snapshot=on,id=vd" \
        -device virtio-blk-pci,drive=vd,disable-legacy=on \
        -netdev "user,id=n,restrict=on,tftp=$build" -device "$device,netdev=n"
}

if [[ ${2:-} == full ]]; then
    for chipset in pc q35; do
        for mode in direct bios-iso uefi-iso native; do
            for nic in virtio-net e1000; do probe "$chipset" "$mode" "$nic"; done
        done
    done
else
    probe q35 native virtio-net
    probe pc uefi-iso e1000
fi
