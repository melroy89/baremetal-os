#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh

build=$1
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT
tar -xf "$build/mandelbrot.tar" -C "$files"
for fixture in overlap fault spin; do
    cp "$build/worker-fixture-$fixture" "$files/$fixture"
done
tar --format=ustar -cf "$files/apps.tar" -C "$files" mandelbrot overlap fault spin

frame_rows() {
    tr -d '\r' | awk 'length($0) == 72 && /^[ .:=+*#%@-]+$/'
}

check_command() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

read_memory() {
    printf 'mem\r' >&"$serial_write"
    expect_serial '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    memory=${BASH_REMATCH[0]}
    expect_serial 'baremetal> '
}

check_once() {
    local start=${#transcript}
    check_command '/ram/mandelbrot --once' 'Program exited with status 0'
    printf '%s' "${transcript:start}" | frame_rows > "$files/once"
    [[ $(wc -l < "$files/once") == 23 ]]
    # The original 72×23 image, with a newline after every row.
    printf '%s  %s\n' 010fadcf4091ae811d7e7852aa9038edcb2a18b1c0f12d61f7683d6dd2f281be \
        "$files/once" | sha256sum --check --status
}

save_physical() {
    printf '%s\n' '{"execute":"qmp_capabilities"}' \
        "{\"execute\":\"pmemsave\",\"arguments\":{\"val\":$1,\"size\":$2,\"filename\":\"$3\"}}" |
        socat -t 1 - "UNIX-CONNECT:$files/qmp" > "$files/qmp-reply"
    [[ -s $3 ]]
}

check_vga() {
    local cell symbol
    symbol=$(nm "$build/baremetal-os.elf64" | awk '$3 == "vga_start_cell" { print $1 }')
    save_physical "$((16#$symbol))" 4 "$files/vga-start"
    read -r cell < <(od -An -N4 -t u4 "$files/vga-start")
    save_physical "$((0xB8000 + 2 * cell))" 4000 "$files/vga-text"
    od -An -v -t u1 "$files/vga-text" | awk '{
        for (i = 1; i <= NF; i++)
            if (offset++ % 2 == 0) {
                printf "%c", $i
                if (++cells % 80 == 0) print ""
            }
    }' > "$files/vga-lines"
    awk 'NR <= 23 { print substr($0, 1, 72) }' "$files/vga-lines" > "$files/vga-frame"
    cmp "$files/last-frame" "$files/vga-frame"
    sed -n '24p' "$files/vga-lines" | grep -Eq '^Interrupted\. *$'
    sed -n '25p' "$files/vga-lines" | grep -q '^baremetal> '
}

read_frame() {
    local pattern=$'^[ .:=+*#%@-]{72}\r$'
    local row index
    frame=
    for ((index = 0; index < 23; index++)); do
        IFS= read -r -t 5 -u "$serial_read" row
        transcript+="$row"$'\n'
        [[ $row =~ $pattern ]]
        frame+="$row"$'\n'
    done
}

check_animation() {
    local start=${#transcript} frame previous index
    printf '/ram/mandelbrot\r' >&"$serial_write"
    expect_serial $'/ram/mandelbrot\r\n'
    read_frame
    for ((index = 0; index < 2; index++)); do
        previous=$frame
        expect_serial $'\033\\[23A\r'
        read_frame
        [[ $frame != "$previous" ]]
    done
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
    printf '%s' "${transcript:start}" | sed $'s/\033\\[23A\r//g' |
        frame_rows | tail -23 > "$files/last-frame"
    check_vga
}

interrupt_workers() {
    printf '/ram/spin %s\r' "$cpus" >&"$serial_write"
    expect_serial 'Workers are rendering\.'
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
}

check_stop_retry() {
    local memory before
    expect_serial 'baremetal> '
    read_memory
    before=$memory
    interrupt_workers
    read_memory
    if [[ $memory != "$before" ]]; then
        printf 'Worker pages remained pinned after stop retry: before %s, after %s\n' "$before" "$memory" >&2
        return 1
    fi
    check_command "/ram/overlap $cpus" 'Program exited with status 0'
}

check_programs() {
    local memory before
    expect_serial 'baremetal> '
    read_memory
    before=$memory
    check_command "/ram/overlap $cpus" 'Program exited with status 0'
    check_once
    if (( cpus == 4 )); then
        check_command '/ram/fault 4' 'Program exited with status 0'
        interrupt_workers
        read_memory
        [[ $memory == "$before" ]]
        check_animation
        check_command '/ram/overlap 4' 'Program exited with status 0'
        check_once
    fi
    read_memory
    [[ $memory == "$before" ]]
}

boot=(-kernel "$build/baremetal-os.elf" -initrd "$files/apps.tar")
run_guest 'Mandelbrot and worker fallback' 1 64M check_programs "${boot[@]}"
run_guest 'Mandelbrot and one secondary worker' 2 64M check_programs "${boot[@]}"
run_guest 'Mandelbrot animation and worker recovery' 4 64M check_programs "${boot[@]}" \
    -qmp "unix:$files/qmp,server=on,wait=off"
run_guest 'Rejected worker stop IPI is retried' 2 64M check_stop_retry \
    -kernel "$build/smp-fixture-stop_retry.elf" -initrd "$files/apps.tar"
