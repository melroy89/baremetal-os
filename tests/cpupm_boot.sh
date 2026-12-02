#!/usr/bin/env bash
set -euo pipefail
source tests/qemu_serial.sh
check_commands() {
    expect_serial 'baremetal> '
    for test_command in clock turbo 'turbo on' 'turbo off' 'turbo invalid'; do
        printf '%s\r' "$test_command" >&"$serial_write"
        case "$test_command" in
            clock) expect_serial 'TSC: [0-9]+ MHz; effective: n/a' ;;
            'turbo invalid') expect_serial 'Usage: turbo \[on\|off\]' ;;
            *) expect_serial 'CPU boost control unavailable in a virtual machine; physical boost is host controlled.' ;;
        esac
        expect_serial 'baremetal> '
    done
    printf 'cpu ping\r' >&"$serial_write"
    expect_serial 'Secondary CPUs replied: 3/3'
    expect_serial 'baremetal> '
}
run_guest 'CPU boost VM fallback' 4 64M check_commands -cpu "${QEMU_TEST_CPU:-qemu64}" -kernel "$1"
check_multicore() {
    expect_serial 'Boost fixture: real WRMSR fault recovery passed.'
    expect_serial 'Boost fixture: firmware unchanged at boot.'
    expect_serial 'baremetal> '
    for test_command in 'turbo on' 'turbo off' 'turbo on' 'turbo off'; do
        printf '%s\r' "$test_command" >&"$serial_write"
        case "$test_command" in
            *off) expect_serial 'Boost disabled on all online cores.' ;;
            *on) expect_serial 'Boost permitted on all online cores.' ;;
        esac
        expect_serial 'Boost fixture: every online core and unrelated bits checked.'
        expect_serial 'baremetal> '
    done
    printf 'turbo\r' >&"$serial_write"
    expect_serial 'Boost permission on this core: disabled; requested: off; confirmed on all online cores at last request'
    expect_serial 'Boost fixture: every online core and unrelated bits checked.'
    expect_serial 'baremetal> '
    printf 'clock\r' >&"$serial_write"
    expect_serial 'effective: n/a'
    expect_serial 'Boost fixture: every online core and unrelated bits checked.'
    expect_serial 'baremetal> '
}
run_guest 'Intel boost IPIs and firmware preservation' 4 64M check_multicore -cpu "${QEMU_TEST_CPU:-qemu64}" -kernel "$2"
run_guest 'AMD boost IPIs and firmware preservation' 4 64M check_multicore -cpu "${QEMU_TEST_CPU:-qemu64}" -kernel "$3"
