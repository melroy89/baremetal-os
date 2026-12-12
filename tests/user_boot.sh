#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh
source tests/ipv4_cases.sh

build=$1
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT

for fixture in status fault kernel code stack bad_sp spin long_write; do
    cp "$build/user-fixture-$fixture" "$files/$fixture"
done
cp "$build/user-fixture-argv" "$files/argv-check"
touch "$files/empty"
truncate -s 4097 "$files/oversize"
tar -xf "$build/hello.tar" -C "$files" hello
cp "$files/hello" "$files/two words"
tar --format=ustar -cf "$files/programs.tar" -C "$files" \
    hello status fault kernel code stack bad_sp spin long_write argv-check empty oversize 'two words'

check_command() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

start_spinner() {
    printf '/ram/spin\r' >&"$serial_write"
    expect_serial $'Spinning\r?\n'
}

interrupt_spinner() {
    # Input typed during the program should survive the interruption.
    printf 'pwd\r\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial $'\r?\n/ram\r?\nbaremetal> '
}

check_write_cancellation() {
    printf '/ram/long_write\r' >&"$serial_write"
    expect_serial $'Long write:\r?\nx'
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.|Long write complete'
    if [[ ${BASH_REMATCH[0]} != 'Interrupted.' ]]; then
        printf 'The console write completed after Ctrl+C\n' >&2
        return 1
    fi
    expect_serial 'baremetal> |Program exited'
    [[ ${BASH_REMATCH[0]} == 'baremetal> ' ]]
}

check_user() {
    local memory_before
    local hello_output=$'Hello, world!\r?\nProgram exited with status 0'
    expect_serial 'baremetal> '
    printf 'mem\r' >&"$serial_write"
    expect_serial '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    memory_before=${BASH_REMATCH[0]}
    expect_serial 'baremetal> '

    check_command '/ram/hello' "$hello_output"
    check_command $'/ram/he\t' "$hello_output"
    check_command $'/ra\the\t' "$hello_output"
    check_command '/ram/missing' 'File not found\.'
    check_command '  "/ram/two words"  ' "$hello_output"
    check_command '/ram/argv-check ""' 'Program exited with status 2'
    check_command '"/ram/argv-check" "" next ""' 'Program exited with status 4'
    check_command 'cp "" /ram/new' 'Usage: cp SOURCE DEST'
    check_command '/help' 'Show console commands'
    check_command $'/he\t' 'Show console commands'
    check_command '/help extra' 'Unknown command\.'
    check_command 'run /ram/hello' 'Unknown command\.'
    check_command '/ram/empty' 'Program must be between 1 and 4096 bytes in flat format'
    check_command '/ram/oversize' 'Program must be between 1 and 4096 bytes in flat format'
    check_command '/ram/status' $'PL3\r?\nProgram exited with status 42'
    check_command '/ram/fault' 'Program fault \(CPU exception vector\) 6'
    check_command '/ram/kernel' 'Program fault \(CPU exception vector\) 14'
    check_command '/ram/code' 'Program fault \(CPU exception vector\) 14'
    check_command '/ram/stack' 'Program fault \(CPU exception vector\) 14'
    check_command '/ram/bad_sp' 'Program fault: invalid stack pointer\.'
    check_command 'cd /ram' $'\r?\n'
    check_command 'pwd' $'\r?\n/ram\r?\n'
    check_command '/ram/hello' "$hello_output"
    check_command './hello' "$hello_output"
    check_command $'./he\t' "$hello_output"
    check_command '../ram/hello' "$hello_output"
    check_command 'hello' "$hello_output"
    start_spinner
    interrupt_spinner
    check_write_cancellation
    check_command 'mem' "$memory_before"
}

check_user_network() {
    local peer wire_in wire_out frame
    expect_serial 'baremetal> '
    check_command 'net off' 'IPv4: off'
    start_wire
    check_command 'net static 192.0.2.10/24' 'IPv4: static'
    check_command 'cd /ram' $'\r?\n'
    start_spinner

    arp_packet 0001 "$peer_ip" "$guest_ip" "$peer_mac" ffffffffffff
    wire_receive 'an ARP reply while the foreground app is spinning'
    [[ ${frame:0:28} == "$peer_mac${guest_mac}0806" &&
       ${frame:40:44} == "0002$guest_mac$guest_ip$peer_mac$peer_ip" ]]
    icmp_packet 08 "$peer_ip" 12345678a1b2c3
    wire_receive 'an ICMP echo reply while the foreground app is spinning'
    assert_icmp_frame "$frame" "$guest_ip" "$peer_ip" 00
    interrupt_spinner

    kill "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
}

boot_args=(-kernel "$build/baremetal-os.elf" -initrd "$files/programs.tar")
run_guest user-programs 1 64M check_user "${boot_args[@]}"

mkfifo "$files/to-guest" "$files/from-guest"
for nic in e1000 virtio-net-pci,disable-legacy=on; do
    run_guest "$nic during a foreground program" 1 64M check_user_network "${boot_args[@]}" \
        -machine pc -device "$nic,netdev=wire,addr=0x7,mac=52:54:00:12:34:56" \
        -netdev "stream,id=wire,server=on,addr.type=unix,addr.path=$files/wire"
done
