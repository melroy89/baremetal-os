#!/usr/bin/env bash
set -euo pipefail

source tests/qemu_serial.sh

build=$(realpath "$1")
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT

# Wait for QEMU to acknowledge each operation before inspecting its output.
# A fixed socket timeout can expire before QEMU finishes writing a dump.
monitor() (
    local request=$1 qmp_read qmp_write qmp_pid message remaining deadline
    coproc QMP { exec socat -d0 - "UNIX-CONNECT:$files/monitor"; }
    qmp_pid=$!
    trap 'kill "$qmp_pid" 2>/dev/null || true; wait "$qmp_pid" 2>/dev/null || true' EXIT
    exec {qmp_read}<&"${QMP[0]}" {qmp_write}>&"${QMP[1]}"
    printf '%s\n' '{"execute":"qmp_capabilities"}' "$request" >&"$qmp_write"
    deadline=$((SECONDS + 10))
    while (( (remaining = deadline - SECONDS) > 0 )) &&
        IFS= read -r -t "$remaining" -u "$qmp_read" message; do
        if [[ $message =~ \"error\"[[:space:]]*: ]]; then
            printf 'QMP request failed: %s\n%s\n' "$request" "$message" >&2
            return 1
        fi
        if [[ $message =~ \"id\"[[:space:]]*:[[:space:]]*\"framebuffer\" &&
              $message =~ \"return\"[[:space:]]*: ]]; then
            return 0
        fi
    done
    printf 'QMP did not acknowledge: %s\n' "$request" >&2
    return 1
)

send_key() {
    monitor "{\"execute\":\"send-key\",\"arguments\":{\"keys\":[{\"type\":\"qcode\",\"data\":\"$1\"}]},\"id\":\"framebuffer\"}"
}

save_physical() {
    local address=$1 bytes=$2 target=$3
    rm -f -- "$target"
    monitor "{\"execute\":\"pmemsave\",\"arguments\":{\"val\":$address,\"size\":$bytes,\"filename\":\"$target\"},\"id\":\"framebuffer\"}"
    if [[ ! -f $target || $(stat -c '%s' "$target") != "$bytes" ]]; then
        printf 'Expected %s-byte physical memory dump at %#x in %s\n' "$bytes" "$address" "$target" >&2
        return 1
    fi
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
    if ! (( first < end && end <= 0x100000000 )); then
        printf 'Invalid framebuffer range: %#x to %#x\n' "$first" "$end" >&2
        return 1
    fi
    save_physical "$((16#$pd))" 16384 "$files/directories"
    mapfile -t directories < <(od -An -v -w8 -tu8 "$files/directories")
    for ((chunk = first & -0x200000; chunk < end; chunk += 0x200000)); do
        directory=${directories[chunk >> 21]}
        if (( directory & 0x80 )); then
            if ! (( first <= chunk && chunk + 0x200000 <= end &&
                    (directory & 0x1018) == 0x18 )); then
                printf 'Unexpected framebuffer large-page mapping at %#x: %#x\n' "$chunk" "$directory" >&2
                return 1
            fi
            continue
        fi
        edge=$((directory & -4096))
        save_physical "$edge" 4096 "$files/edge"
        mapfile -t pages < <(od -An -v -w8 -tu8 "$files/edge")
        for ((index = 0; index < 512; ++index)); do
            i=$((chunk + index * 4096))
            entry=${pages[index]}
            flags=0
            if (( (i >= first && i < end) || i >= 0xfe000000 )); then
                flags=0x18
            fi
            if ! (( (entry & -4096) == i && (entry & 1) && (entry & 0x98) == flags )); then
                printf 'Unexpected framebuffer page mapping at %#x: %#x (expected cache flags %#x)\n' "$i" "$entry" "$flags" >&2
                return 1
            fi
        done
    done
    printf 'Verified UC framebuffer at %#x (%u KiB mapped)\n' "$base" "$(((end - first) / 1024))"
}

capture() {
    local expected=$1 name=$2 actual attempt
    rm -f -- "$files/$name.ppm"
    for attempt in {1..10}; do
        monitor "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"$files/$name.ppm\"},\"id\":\"framebuffer\"}"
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
    send_key left
    expect_serial $'\033\\[u'
    capture '2,17' moved
    send_key b
    expect_serial 'echo ab'
    send_key ret
    expect_serial $'\nabc\r?\n'
    expect_serial 'baremetal> '

    local count
    for count in {01..15}; do
        printf 'echo item%s\r' "$count" >&"$serial_write"
        expect_serial $'\nitem'"$count"$'\r?\n'
        expect_serial 'baremetal> '
    done
    capture '24,11' live
    send_key pgup
    capture '' history
    if cmp -s "$files/live.ppm" "$files/history.ppm"; then
        printf 'Scrollback did not change the viewport\n' >&2
        return 1
    fi
    send_key pgdn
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
        "${image_args[@]}" -qmp "unix:$files/monitor,server=on,wait=off"
done
