#!/usr/bin/env bash
set -euo pipefail
source tests/qemu_serial.sh
build=$(realpath "$1")
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT

key() {
    printf 'sendkey %s 25\n' "$1" | socat -t 0.05 - "UNIX-CONNECT:$files/monitor" >/dev/null
}

check_keyboard() {
    local scancode
    expect_serial 'baremetal> '
    for scancode in e c h o spc shift-u shift-s shift-b x left delete ret; do
        key "$scancode"
    done
    expect_serial $'\nUSB\r?\n'
    expect_serial 'baremetal> '
    key up
    key ret
    expect_serial $'\nUSB\r?\n'
    expect_serial 'baremetal> '
}

usb=(-machine pc,i8042=off -device qemu-xhci -device usb-kbd
     -monitor "unix:$files/monitor,server=on,wait=off")
if [[ ${3:-} == hub ]]; then
    usb=(-machine pc,i8042=off -device qemu-xhci,id=x -device usb-hub,bus=x.0,port=1
         -device usb-kbd,bus=x.0,port=1.2 -monitor "unix:$files/monitor,server=on,wait=off")
fi
run_guest 'USB keyboard without PS/2 (BIOS)' 1 128M check_keyboard \
    "${usb[@]}" -kernel "$build/baremetal-os.elf"
if [[ ${2:-} == uefi ]]; then
    firmware=${OVMF_FIRMWARE:-/usr/share/ovmf/OVMF.fd}
    run_guest 'USB keyboard without PS/2 (native UEFI)' 1 128M check_keyboard \
        "${usb[@]}" -bios "$firmware" -snapshot \
        -drive "format=raw,file=$build/baremetal-os-uefi.img"
fi
