#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
files=$(mktemp -d)
trap 'rm -rf "$files"' EXIT

check_azerty() {
    expect_serial 'baremetal> '
    local key
    for key in e c h o spc q w a z 2 alt_r-0 alt_r-e bracket_left e shift-bracket_left i ret; do
        printf 'sendkey %s 25\n' "$key" | socat -t 0.08 - "UNIX-CONNECT:$files/monitor" >/dev/null
    done
    expect_serial $'\nazqwé@€êï\r?\n'
    expect_serial 'baremetal> '
}

for device in PS2 USB; do
    args=()
    if [[ $device == USB ]]; then
        args=(-machine pc,i8042=off -device qemu-xhci -device usb-kbd)
    fi
    run_guest "AZERTY $device" 1 64M check_azerty -kernel "$1/baremetal-os.elf" \
        "${args[@]}" -monitor "unix:$files/monitor,server=on,wait=off"
done
