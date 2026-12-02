#!/usr/bin/env bash
set -euo pipefail
source tests/qemu_serial.sh
check_commands() {
    expect_serial 'baremetal> '
    for test_command in clock turbo 'turbo on' 'turbo off' 'turbo invalid'; do
        printf '%s\r' "$test_command" >&"$serial_write"
        case "$test_command" in
            clock|turbo) expect_serial 'TSC: [0-9]+ MHz; effective: (n/a|[0-9]+ MHz); policy:' ;;
            'turbo invalid') expect_serial 'Usage: turbo \[on\|off\]' ;;
            *) expect_serial '(CPU performance control unavailable|Performance policy requested|Performance policy enabled|Turbo disabled)' ;;
        esac
        expect_serial 'baremetal> '
    done
    printf 'cpu ping\r' >&"$serial_write"
    expect_serial 'Secondary CPUs replied: 3/3'
    expect_serial 'baremetal> '
}
run_guest 'CPU power command fallback' 4 64M check_commands -kernel "$1"
check_multicore() {
    expect_serial 'Performance policy enabled on all online cores'
    expect_serial 'baremetal> '
    for test_command in 'turbo off' 'turbo on' 'turbo off'; do
        printf '%s\r' "$test_command" >&"$serial_write"
        case "$test_command" in
            *off) expect_serial 'Turbo disabled on all online cores' ;;
            *on) expect_serial 'Performance policy enabled on all online cores' ;;
        esac
        expect_serial 'baremetal> '
    done
    printf 'clock\r' >&"$serial_write"
    expect_serial 'effective: n/a; policy: turbo off requested'
    expect_serial 'baremetal> '
}
run_guest 'CPU power policy IPIs and zero counters' 4 64M check_multicore -kernel "$2"
