#!/usr/bin/env bash
set -euo pipefail
source tests/qemu_serial.sh
build=$(realpath "$1")
files=$(mktemp -d)
trap 'rm -rf "$files"' EXIT
snapshot_row() {
    rm -f "$files/row"
    printf '%s\n' '{"execute":"qmp_capabilities"}' \
        "{\"execute\":\"pmemsave\",\"arguments\":{\"val\":$1,\"size\":160,\"filename\":\"$files/row\"},\"id\":\"row\"}" |
        socat -t 2 - "UNIX-CONNECT:$files/monitor" > "$files/reply"
    grep -Eq '"id"[[:space:]]*:[[:space:]]*"row"' "$files/reply"
    ! grep -q '"error"' "$files/reply"
    [[ $(wc -c < "$files/row") == 160 ]]
}
check_row() {
    local row=$1 expected=$2 actual
    local ring
    ring=$(nm "$build/baremetal-os.elf64" | awk '$3 == "vga_ring" {print $1}')
    snapshot_row "$((16#$ring + row * 160))"
    actual=$(od -An -v -tu1 "$files/row" | LC_ALL=C awk '{for(i=1;i<=NF;i++){if(n++%2==0)printf "%c",$i}}')
    if [[ $actual != "$expected" ]]; then
        printf 'Row %s expected %q, got %q\n' "$row" "$expected" "$actual" >&2
        return 1
    fi
}
check_wrapping() {
    local prefix longword line
    printf -v prefix '%070d' 0
    prefix=${prefix//0/A}
    printf -v longword '%095d' 0
    longword=${longword//0/Z}
    expect_serial 'baremetal> '
    for mode in on off; do
        printf 'wrap %s\rclear\r' "$mode" >&"$serial_write"
        expect_serial 'Display wrapping: '
        expect_serial $'\033\\[2J'
        expect_serial 'baremetal> '
        line="$prefix abcdefghijklmno"
        printf 'echo %s\r' "$line" >&"$serial_write"
        expect_serial "$line"$'\r?\n'
        expect_serial 'baremetal> '
        if [[ $mode == on ]]; then
            check_row 1 "$(printf '%-80s' "$prefix ")"
            check_row 2 "$(printf '%-80s' abcdefghijklmno)"
        else
            check_row 1 "$prefix abcdefghi"
            check_row 2 "$(printf '%-80s' jklmno)"
        fi
    done
    printf 'wrap on\rclear\r' >&"$serial_write"
    expect_serial $'\033\\[2J'
    expect_serial 'baremetal> '
    printf 'echo %s\r' "$longword" >&"$serial_write"
    expect_serial "$longword"$'\r?\n'
    expect_serial 'baremetal> '
    check_row 1 "${longword:0:80}"
    check_row 2 "$(printf '%-80s' "${longword:80}")"
    printf 'clear\recho glyph-éëç€-done\r' >&"$serial_write"
    expect_serial $'\nglyph-éëç€-done\r?\n'
    expect_serial 'baremetal> '
    check_row 1 "$(printf '%-80s' $'glyph-\x82\x89\x87?-done')"
    printf 'wrap invalid\r' >&"$serial_write"
    expect_serial 'Usage: wrap \[on\|off\]'
    expect_serial 'baremetal> '
}
run_guest 'Word wrapping and raw long words' 1 64M check_wrapping \
    -kernel "$build/baremetal-os.elf" -qmp "unix:$files/monitor,server=on,wait=off"
