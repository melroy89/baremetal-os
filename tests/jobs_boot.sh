#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh

build=$1
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
for app in hello hexdump mandelbrot; do
    cp "$build/$app" "$files/$app"
done
for variant in overlap fault; do
    cp "$build/worker-fixture-$variant" "$files/$variant"
done
tar --format=ustar -cf "$files/jobs.tar" -C "$files" hello hexdump mandelbrot overlap fault

check_command() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}


check_jobs() {
    local start before memory used attempt
    expect_serial 'baremetal> '
    check_command mem '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    before=$(printf '%s' "$transcript" | sed -n '/4 KiB pages:/{s/\r//g;p;}')

    check_command '/ram/mandelbrot --once &' 'Started job 1 /ram/mandelbrot'
    start=${#transcript}
    check_command 'fg 1' 'Program exited with status 0'
    printf '%s' "${transcript:start}" | tr -d '\r' |
        awk 'length($0) == 72 && /^[ .:=+*#%@-]+$/' > "$files/once"
    [[ $(wc -l < "$files/once") == 23 ]]
    printf '%s  %s\n' 010fadcf4091ae811d7e7852aa9038edcb2a18b1c0f12d61f7683d6dd2f281be \
        "$files/once" | sha256sum --check --status

    check_command '/ram/mandelbrot &' 'Started job 2 /ram/mandelbrot'
    check_command '/ram/hello &' 'Started job 3 /ram/hello'
    start=${#transcript}
    check_command 'fg 3' 'Program exited with status 0'
    [[ ${transcript:start} == *'Hello, world!'* ]]

    check_command '/ram/hexdump -n 16 /ram/hello' '0000000000000000'
    check_command '/ram/hexdump -s 1 -n 16 /ram/hello &' 'Started job 5 /ram/hexdump'
    start=${#transcript}
    check_command 'fg 5' 'Program exited with status 0'
    [[ ${transcript:start} == *'0000000000000001'* ]]

    for ((attempt = 0; attempt < 25; attempt++)); do
        printf 'jobs\r' >&"$serial_write"
        expect_serial 'Running job 2 /ram/mandelbrot \| CPUs used: ([0-9]+)'
        used=${BASH_REMATCH[1]}
        expect_serial 'baremetal> '
        if (( cpus == 1 || used > 1 )); then break; fi
        sleep 0.03
    done
    (( cpus == 1 || used > 1 ))

    printf 'fg 2\r' >&"$serial_write"
    expect_serial '[@#%]{3}'
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '

    check_command "/ram/overlap $cpus" 'Program exited with status 0'
    if (( cpus == 4 )); then
        check_command '/ram/fault 4' 'Program exited with status 0'
    fi
    check_command mem '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    memory=$(printf '%s' "$transcript" | sed -n '/4 KiB pages:/{s/\r//g;p;}' | tail -1)
    [[ $memory == "$before" ]]
}

for cores in 1 2 4; do
    run_guest 'Normal kernel jobs, Mandelbrot workers and BSP file requests' "$cores" 64M check_jobs \
        -kernel "$build/baremetal-os.elf" -initrd "$files/jobs.tar"
done
