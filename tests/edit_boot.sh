#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh

edit_smoke() {
    expect_serial 'baremetal> '
    printf '/ram/edit /ram/note\r' >&"$serial_write"
    expect_serial '\^U Paste'

    # Search for a multibyte character, then delete, undo and save.
    printf 'first\rcafé!\006é\r\033[3~' >&"$serial_write"
    expect_serial 'caf!'
    printf '\033u' >&"$serial_write"
    expect_serial 'café!'
    printf '\017\r' >&"$serial_write"
    expect_serial 'Saved'
    printf '\030' >&"$serial_write"
    expect_serial 'baremetal> '

    printf 'cat /ram/note\r' >&"$serial_write"
    expect_serial $'\nfirst\r?\ncafé!\r?\nbaremetal> '
}

run_guest 'editor smoke' 1 32M edit_smoke -kernel "$1/baremetal-os.elf" -initrd "$1/edit.tar"
