#!/usr/bin/env bash
set -euo pipefail

source tests/qemu_serial.sh

build=$(realpath "$1")
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT

monitor() {
    printf '%s\n' "$1" | socat -t 0.1 - "UNIX-CONNECT:$files/monitor" >/dev/null
}

save_physical() {
    local address=$1 bytes=$2 target=$3
    rm -f -- "$target"
    monitor "pmemsave $address $bytes \"$target\""
    [[ -f $target && $(stat -c '%s' "$target") == "$bytes" ]]
}

check_cache_mapping() {
    local mbi pd base pitch height first end i chunk directory edge index entry flags
    local -a directories pages
    read -r mbi pd < <(nm "$build/baremetal-os.elf64" | awk '
        $3 == "g_mb_info" { mbi = $1 }
        $3 == "pd_tables" { pd = $1 }
        END { print mbi, pd }')
    save_physical "$((16#$mbi))" 4 "$files/mbi-pointer"
    read -r mbi < <(od -An -tu4 "$files/mbi-pointer")
    save_physical "$((mbi + 88))" 20 "$files/framebuffer-mode"
    read -r base < <(od -An -N8 -tu8 "$files/framebuffer-mode")
    read -r pitch height < <(od -An -j8 -tu4 "$files/framebuffer-mode" |
        awk '{ print $1, $3 }')
    first=$((base & -4096))
    end=$(((base + pitch * height + 4095) & -4096))
    (( first < end && end <= 0x100000000 ))
    save_physical "$((16#$pd))" 16384 "$files/directories"
    mapfile -t directories < <(od -An -v -w8 -tu8 "$files/directories")
    for ((chunk = first & -0x200000; chunk < end; chunk += 0x200000)); do
        directory=${directories[chunk >> 21]}
        if (( directory & 0x80 )); then
            (( first <= chunk && chunk + 0x200000 <= end ))
            (( (directory & 0x1018) == 0x18 ))
            continue
        fi
        edge=$((directory & -4096))
        save_physical "$edge" 4096 "$files/edge"
        mapfile -t pages < <(od -An -v -w8 -tu8 "$files/edge")
        for ((index = 0; index < 512; ++index)); do
            i=$((chunk + index * 4096))
            entry=${pages[index]}
            (( (entry & -4096) == i && (entry & 1) ))
            flags=0
            if (( (i >= first && i < end) || i >= 0xfe000000 )); then
                flags=0x18
            fi
            (( (entry & 0x98) == flags ))
        done
    done
    printf 'Verified UC framebuffer at %#x (%u KiB mapped)\n' "$base" "$(((end - first) / 1024))"
}

capture() {
    local expected=$1 name=$2 actual attempt
    rm -f -- "$files/$name.ppm"
    for attempt in {1..10}; do
        monitor "screendump $files/$name.ppm"
        if [[ -s $files/$name.ppm ]] && actual=$("$build/framebuffer-cursor" "$files/$name.ppm"); then
            if [[ $actual == "$expected" ]]; then
                return
            fi
        fi
        sleep 0.1
    done
    printf 'Expected cursor %q in %s, found %q\n' "$expected" "$name" "${actual:-}" >&2
    return 1
}

check_graphics() {
    expect_serial 'baremetal> '
    check_cache_mapping
    capture '2,11' boot
    printf 'echo ac' >&"$serial_write"
    expect_serial 'echo ac'
    capture '2,18' draft
    monitor 'sendkey left'
    expect_serial $'\033\\[u'
    capture '2,17' moved
    monitor 'sendkey b'
    expect_serial 'echo ab'
    monitor 'sendkey ret'
    expect_serial $'\nabc\r?\n'
    expect_serial 'baremetal> '

    local count
    for count in {01..15}; do
        printf 'echo item%s\r' "$count" >&"$serial_write"
        expect_serial $'\nitem'"$count"$'\r?\n'
        expect_serial 'baremetal> '
    done
    capture '24,11' live
    monitor 'sendkey pgup'
    capture '' history
    if cmp -s "$files/live.ppm" "$files/history.ppm"; then
        printf 'Scrollback did not change the viewport\n' >&2
        return 1
    fi
    monitor 'sendkey pgdn'
    capture '24,11' resumed
    cmp "$files/live.ppm" "$files/resumed.ppm"

    printf 'clear\r' >&"$serial_write"
    expect_serial $'\033\\[2J'
    expect_serial 'baremetal> '
    capture '0,11' clear

    printf '/ram/mandelbrot\r' >&"$serial_write"
    expect_serial $'\033\\[23A\r'
    capture '24,0' frame-first
    expect_serial $'\033\\[23A\r'
    expect_serial $'\033\\[23A\r'
    capture '24,0' frame-later
    if cmp -s "$files/frame-first.ppm" "$files/frame-later.ppm"; then
        printf 'Mandelbrot did not redraw the framebuffer\n' >&2
        return 1
    fi
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
    capture '24,11' interrupted
}

if [[ -n ${2:-} ]]; then
    image_args=(-snapshot -drive "format=raw,file=$(realpath "$2")")
else
    image_args=(-cdrom "$build/framebuffer-test.iso")
fi
for machine in pc q35; do
    run_guest "$machine OVMF framebuffer" 1 128M check_graphics \
        -machine "$machine" -bios /usr/share/ovmf/OVMF.fd -vga std \
        "${image_args[@]}" -monitor "unix:$files/monitor,server=on,wait=off"
done
