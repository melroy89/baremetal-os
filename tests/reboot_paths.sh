#!/usr/bin/env bash
set -euo pipefail
source tests/qemu_serial.sh
build=$(realpath "$1")
files=$(mktemp -d)
trap 'rm -rf "$files"' EXIT
check_reset() {
    expect_serial 'baremetal> '
    case "$reset_input" in
        command) printf 'reboot\r' >&"$serial_write" ;;
        control) printf '\022' >&"$serial_write" ;;
        keyboard) printf 'sendkey ctrl-r\n' | socat -t 0.1 - "UNIX-CONNECT:$files/monitor" >/dev/null ;;
        break)
            printf '%s\n' '{"execute":"qmp_capabilities"}' \
                '{"execute":"chardev-send-break","arguments":{"id":"serial0"}}' | \
                socat -t 0.2 - "UNIX-CONNECT:$files/qmp" > "$files/qmp-result"
            if grep -q '"error"' "$files/qmp-result"; then cat "$files/qmp-result" >&2; return 1; fi ;;
    esac
    expect_serial 'Rebooting\.\.\.'
}
for reset_input in command control keyboard break; do
    QEMU_TEST_EXTERNAL_SHUTDOWN=1 run_guest "Clean reboot via $reset_input" 4 64M check_reset \
        -kernel "$build/baremetal-os.elf" -no-reboot \
        -monitor "unix:$files/monitor,server=on,wait=off" \
        -qmp "unix:$files/qmp,server=on,wait=off"
done
reset_input=command
QEMU_TEST_EXTERNAL_SHUTDOWN=1 run_guest 'ACPI reset register without fallbacks' 1 64M check_reset \
    -machine q35 -kernel "$build/reboot-fadt.elf" -no-reboot
for reset_path in kbc triple; do
    QEMU_TEST_EXTERNAL_SHUTDOWN=1 run_guest "Hardware reset fallback: $reset_path" 1 64M check_reset \
        -kernel "$build/reboot-$reset_path.elf" -no-reboot
done
