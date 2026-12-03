#!/usr/bin/env bash
set -euo pipefail
source tests/qemu_serial.sh
check_highmem() {
    expect_serial 'High RAM and MSR recovery passed\.'
    expect_serial 'baremetal> '
    printf 'echo 123456789 > /ram/high\rcat /ram/high\rcrc32 /ram/high\rwc /ram/high\rcp /ram/high /ram/copy\rcat /ram/copy\rrm /ram/copy\rrm /ram/high\rcpu ping\r' >&"$serial_write"
    expect_serial $'\n123456789\r?\n'
    expect_serial $'\nE0117757\r?\n'
    expect_serial $'\n1 1 10 /ram/high\r?\n'
    expect_serial $'\n123456789\r?\n'
    expect_serial 'Secondary CPUs replied: 3/3'
    expect_serial 'baremetal> '
}
for test_ram in 5G 16G 18G; do
    # Touch only the pages under test; do not reserve the entire guest's RAM
    # against host commit limits on smaller CI runners.
    run_guest "High physical RAM and MSR faults ($test_ram)" 4 "$test_ram" check_highmem \
        -object "memory-backend-ram,id=highram,size=$test_ram,reserve=off" \
        -machine memory-backend=highram -kernel "$1"
done
