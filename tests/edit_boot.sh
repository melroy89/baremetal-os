#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
printf 'A document spanning three pages.\n%.0s' {1..300} > "$files/large"
crc=$({ printf x; cat "$files/large"; } | gzip -n | tail -c8 | od -An -N4 -tx4 | tr -d ' ' | tr a-f A-F)
tar --format=ustar -cf "$files/apps.tar" -C "$1" edit -C "$(realpath "$files")" large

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
    printf '/ram/edit /ram/large\r' >&"$serial_write"
    expect_serial '\^U Paste'
    printf 'x\017\r' >&"$serial_write"
    expect_serial 'Saved'
    printf '\030' >&"$serial_write"
    expect_serial 'baremetal> '
    printf 'crc32 /ram/large\r' >&"$serial_write"
    expect_serial "$crc"
    expect_serial 'baremetal> '
}

run_guest 'editor smoke' 1 32M edit_smoke -kernel "$1/baremetal-os.elf" -initrd "$files/apps.tar"
