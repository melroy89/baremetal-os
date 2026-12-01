#!/usr/bin/env bash
set -euo pipefail

source tests/qemu_serial.sh

check_failed_reset() {
    expect_serial 'baremetal> '
    printf 'reboot\r' >&"$serial_write"
    expect_serial 'Rebooting\.\.\.'
    expect_serial 'Reboot failed\. Devices have already been shut down\.'
    expect_serial 'baremetal> '
}

run_guest 'Ignored reset with stuck PIT' 1 64M check_failed_reset -kernel "$1"
