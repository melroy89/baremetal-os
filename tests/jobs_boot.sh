#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh
source tests/ipv4_cases.sh

build=$1
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
cp "$build/job-hold-program" "$files/hold"

check_command() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

check_yield_timing() {
    expect_serial 'baremetal> '
    check_command '/ram/hold yield &' 'Started job 1 /ram/hold'
    check_command 'fg 1' 'Program exited with status 0'
}

if [[ ${2:-} == yield-timing ]]; then
    tar --format=ustar -cf "$files/jobs.tar" -C "$files" hold
    run_guest 'BSP yield timing' 1 64M check_yield_timing \
        -kernel "$build/baremetal-os.elf" -initrd "$files/jobs.tar"
    exit
fi

for app in hello hexdump mandelbrot; do
    cp "$build/$app" "$files/$app"
done
for variant in overlap fault; do
    cp "$build/worker-fixture-$variant" "$files/$variant"
done
truncate -s 4096 "$files/dump-data"
tar --format=ustar -cf "$files/jobs.tar" -C "$files" hello hexdump mandelbrot overlap fault hold dump-data

check_pit_network_off() {
    expect_serial 'baremetal> '
    check_command '/ram/hello &' 'Started job 1 /ram/hello'
    check_command 'fg 1' 'Program exited with status 0'
    check_command 'net off' 'IPv4: off'
    printf '/ram/hold\r' >&"$serial_write"
    expect_serial $'/ram/hold\r?\n'
    sleep 0.2
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
}

check_startup_retry() {
    local attempt used=0
    expect_serial 'baremetal> '
    check_command '/ram/overlap 4 &' 'Started job 1 /ram/overlap'
    for ((attempt = 0; attempt < 20; attempt++)); do
        printf 'jobs\r' >&"$serial_write"
        expect_serial '(Running|Done) job 1 /ram/overlap \| CPUs used: ([0-9]+)'
        used=${BASH_REMATCH[2]}
        expect_serial 'baremetal> '
        (( used > 1 )) && break
        sleep 0.01
    done
    (( used > 1 ))
    check_command 'fg 1' 'Program exited with status 0'
}

check_slot_reuse() {
    local id before after
    expect_serial 'baremetal> '
    check_command mem '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    before=$(printf '%s' "$transcript" | tr -d '\r' | sed -n '/4 KiB pages:/p')
    for ((id = 1; id <= 8; id++)); do
        check_command '/ram/hold &' "Started job $id /ram/hold"
    done
    check_command '/ram/hello &' 'Started job 9 /ram/hello'
    check_command 'fg 9' 'Program exited with status 0'
    for ((id = 1; id < 8; id++)); do
        check_command "kill $id" "kill $id"
        check_command "fg $id" 'Interrupted\.'
    done
    check_command mem '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    after=$(printf '%s' "$transcript" | tr -d '\r' | sed -n '/4 KiB pages:/p' | tail -1)
    [[ $before == "$after" ]]
}

capture_dump() {
    local command=$1 destination=$2 line rows=0
    printf '%s\r' "$command" >&"$serial_write"
    while IFS= read -r -t 30 -u "$serial_read" line; do
        transcript+="$line"$'\n'
        line=${line%$'\r'}
        case $line in
            'Program exited with status 0')
                (( rows == 256 )) || return 1
                expect_serial 'baremetal> '
                return
                ;;
            'Program exited with status '*) return 1 ;;
        esac
        if [[ $line =~ ^[0-9a-f]{16}[[:blank:]] ]]; then
            printf '%s\n' "$line"
            rows=$((rows + 1))
        fi
    done > "$destination"
    return 1
}

check_output_backpressure() {
    expect_serial 'baremetal> '
    check_command '/ram/hexdump -n 4096 /ram/dump-data &' 'Started job 1 /ram/hexdump'
    sleep 0.5
    printf 'jobs\r' >&"$serial_write"
    expect_serial '(Running|Done) job 1 /ram/hexdump'
    [[ ${BASH_REMATCH[1]} == Running ]]
    expect_serial 'baremetal> '
    capture_dump 'fg 1' "$files/background-dump"
    capture_dump '/ram/hexdump -n 4096 /ram/dump-data' "$files/foreground-dump"
    cmp "$files/foreground-dump" "$files/background-dump"

    check_command '/ram/hexdump -n 4096 /ram/dump-data &' 'Started job 3 /ram/hexdump'
    sleep 0.5
    check_command 'kill 3' 'kill 3'
    check_command 'fg 3' 'Interrupted\.'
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
    check_command 'cd /ram' 'cd /ram'
    check_command '/ram/hexdump -s 1 -n 16 hello &' 'Started job 5 /ram/hexdump'
    check_command 'cd /' 'cd /'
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

check_network_jobs() {
    local attempt
    expect_serial 'baremetal> '
    check_command '/ram/mandelbrot &' 'Started job 1 /ram/mandelbrot'
    check_command 'net dhcp' 'IPv4: DHCP'
    for ((attempt = 0; attempt < 15; attempt++)); do
        check_command 'net info' 'IPv4: DHCP'
        [[ $transcript == *'Address: 10.0.2.15/24'* ]] && break
        sleep 0.5
    done
    [[ $transcript == *'Address: 10.0.2.15/24'* ]]
    check_command 'tftp get 10.0.2.2 payload /ram/payload' 'TFTP received [0-9]+ bytes'
    check_command 'cat /ram/payload' 'Scheduled network payload'
    check_command jobs 'Running job 1 /ram/mandelbrot'
    check_command 'kill 1' 'kill 1'
    check_command 'fg 1' 'Interrupted\.'
}

check_dns_jobs() {
    local peer wire_in wire_out frame query_id query_port query_name index
    expect_serial 'baremetal> '
    check_command 'net off' 'IPv4: off'
    start_wire
    check_command 'net static 192.0.2.10/24' 'IPv4: static'
    check_command 'net dns 192.0.2.1' 'DNS configured\.'
    check_command '/ram/mandelbrot &' 'Started job 1 /ram/mandelbrot'
    arp_packet 0001 "$peer_ip" "$guest_ip" "$peer_mac" ffffffffffff
    wire_receive 'ARP reply under load'
    [[ ${frame:40:4} == 0002 ]]
    printf 'net resolve active.test\r' >&"$serial_write"
    dns_query_fields
    [[ $query_name == 0661637469766504746573740000010001 ]]
    dns_reply 8180 "$query_name" 0001 c00c00010001000000000004c00002fe
    expect_serial $'\r?\n192\\.0\\.2\\.254\r?\n'
    expect_serial 'baremetal> '
    for ((index = 0; index < 16; index++)); do
        icmp_packet 08 "$peer_ip" 12345678
    done
    for ((index = 0; index < 16; index++)); do
        wire_receive 'ICMP reply under load'
        assert_icmp_frame "$frame" "$guest_ip" "$peer_ip" 00
    done
    check_command 'kill 1' 'kill 1'
    check_command 'fg 1' 'Interrupted\.'
    kill "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
}

run_guest 'Production PIT preemption with networking disabled' 2 64M check_pit_network_off \
    -kernel "$build/jobs-pit.elf" -initrd "$files/jobs.tar"
run_guest 'Rejected and dropped initial scheduler wakes' 4 64M check_startup_retry \
    -kernel "$build/jobs-startup-retry.elf" -initrd "$files/jobs.tar"
run_guest 'Job slot reuse after AP retirement' 2 64M check_slot_reuse \
    -kernel "$build/jobs-reuse.elf" -initrd "$files/jobs.tar"
run_guest 'Full background job output and cancellation' 2 64M check_output_backpressure \
    -kernel "$build/baremetal-os.elf" -initrd "$files/jobs.tar"

for cores in 1 2 4; do
    run_guest 'Normal kernel jobs, Mandelbrot workers and BSP file requests' "$cores" 64M check_jobs \
        -kernel "$build/baremetal-os.elf" -initrd "$files/jobs.tar"
done

printf 'Scheduled network payload\n' > "$files/payload"
mkfifo "$files/from-guest" "$files/to-guest"
for adapter in e1000 virtio-net-pci,disable-legacy=on; do
    run_guest "DHCP and TFTP under scheduler load on $adapter" 2 64M check_network_jobs \
        -kernel "$build/baremetal-os.elf" -initrd "$files/jobs.tar" \
        -netdev "user,id=wire,tftp=$files" -device "$adapter,netdev=wire"
    run_guest "DNS and RX bursts under scheduler load on $adapter" 2 64M check_dns_jobs \
        -cpu max -kernel "$build/baremetal-os.elf" -initrd "$files/jobs.tar" \
        -netdev "stream,id=wire,server=on,addr.type=unix,addr.path=$files/wire" \
        -device "$adapter,netdev=wire,mac=52:54:00:12:34:56"
done
