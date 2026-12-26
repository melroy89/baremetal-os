#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh
source tests/ipv4_cases.sh

console_check() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

check_no_nic() {
    expect_serial 'baremetal> '
    [[ $transcript != *'NIC unavailable'* && $transcript != *'IPv4: DHCP'* ]]
    console_check 'net info' 'QEMU e1000 NIC unavailable\.'
}

check_boot_dhcp() {
    local attempt
    expect_serial 'baremetal> '
    console_check 'net info' "Driver: $driver"
    for attempt in {1..15}; do
        printf 'net info\r' >&"$serial_write"
        expect_serial 'IPv4: DHCP'
        expect_serial 'baremetal> '
        if [[ $transcript == *'Address: 10.0.2.15/24'* ]]; then
            console_check 'ping 10.0.2.2' 'Reply from 10\.0\.2\.2'
            return
        fi
        sleep 0.5
    done
    printf 'Boot DHCP did not obtain a lease\n' >&2
    return 1
}

check_fallback() {
    expect_serial 'baremetal> '
    console_check 'net info' 'Driver: e1000'
}

check_network() {
    local peer wire_in wire_out frame
    expect_serial 'baremetal> '
    console_check 'net off' 'IPv4: off'
    start_wire
    local address=$'MAC: 52:54:00:12:34:56\r?\nLink: up'
    if [[ $nic_model != usb-net ]]; then
        address=$'PCI: 00:07\\.0\r?\n'"$address"
    fi
    console_check 'net info' "$address"

    console_check 'net recv' 'Ethernet receive timed out\.'
    console_check 'echo Test > /ram/payload' 'echo Test > /ram/payload'
    console_check 'net send 52:54:00:AB:CD 88B5 /ram/payload' 'Usage: net info'
    for frame in {1..9}; do
        cat "$files/inbound" >&"$wire_in"
        console_check 'net recv' \
            $'Frame: 60 bytes\r?\nDestination: 52:54:00:12:34:56\r?\nSource: 52:54:00:AB:CD:EF\r?\nEtherType: 88B5\r?\n'
        console_check 'net send 52:54:00:AB:CD:EF 88B5 /ram/payload' 'Sent 60 bytes\.'
        timeout 5 dd bs=64 count=1 iflag=fullblock of="$files/captured" status=none <&"$wire_out"
        cmp "$files/expected" "$files/captured"
    done
    cat "$files/inbound-max" >&"$wire_in"
    console_check 'net recv' 'Frame: 1514 bytes'
    console_check 'net send 52:54:00:AB:CD:EF 88B5 /ram/maximum.bin' 'Sent 1514 bytes'
    timeout 5 dd bs=1518 count=1 iflag=fullblock of="$files/captured" status=none <&"$wire_out"
    cmp "$files/expected-max" "$files/captured"
    check_ipv4
    kill "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
}

check_irq() {
    local peer wire_in wire_out frame query_port query_id query_name
    expect_serial 'baremetal> '
    console_check 'net off' 'IPv4: off'
    start_wire
    console_check 'net static 192.0.2.10/24' 'IPv4: static'
    if [[ $fixture == net-irq ]]; then
        console_check 'net info' 'RX wakeup: PCI interrupt'
    else
        console_check 'net info' 'RX wakeup: polling'
    fi

    # An empty ARP cache forces ping to wait for two separate RX interrupts.
    printf 'ping 192.0.2.1\r' >&"$serial_write"
    wire_receive 'the initial ping ARP request'
    [[ ${frame:24:4} == 0806 && ${frame:40:4} == 0001 && ${frame:76:8} == "$peer_ip" ]]
    sleep 0.1
    arp_packet 0002 "$peer_ip" "$guest_ip" "$peer_mac" "$guest_mac"
    # A timer tick may have queued an ARP retry in polling mode.
    while :; do
        wire_receive 'an ICMP echo request or an ARP retry after the ARP reply'
        [[ ${frame:24:4} == 0800 ]] && break
        [[ ${frame:24:4} == 0806 && ${frame:40:4} == 0001 && ${frame:76:8} == "$peer_ip" ]]
    done
    assert_icmp_frame "$frame" "$guest_ip" "$peer_ip" 08
    sleep 0.1
    icmp_packet 00 "$peer_ip" "${frame:76:8}"
    expect_serial 'Reply from 192\.0\.2\.1'
    expect_serial 'baremetal> '

    # A CNAME-only reply requires a second DNS query while the console waits.
    console_check 'net dns 192.0.2.1' 'DNS configured\.'
    printf 'net resolve alias.test\r' >&"$serial_write"
    dns_query_fields
    [[ $query_name == 05616c69617304746573740000010001 ]]
    sleep 0.1
    dns_reply 8180 "$query_name" 0001 c00c0005000100000000000d06746172676574047465737400
    dns_query_fields
    [[ $query_name == 0674617267657404746573740000010001 ]]
    sleep 0.1
    dns_reply 8180 "$query_name" 0001 c00c00010001000000000004c00002fe
    expect_serial $'\r?\n192\\.0\\.2\\.254\r?\n'
    expect_serial 'baremetal> '

    for _ in 1 2 3; do
        sleep 0.1
        icmp_packet 08 "$peer_ip" 12345678a1b2c3
        wire_receive
        assert_icmp_frame "$frame" "$guest_ip" "$peer_ip" 00
    done
    kill "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
}

suite=${2:-all}
case $suite in
    all|e1000|e1000e|virtio|rtl8139|usb-net|dhcp-e1000|dhcp-virtio|irq) ;;
    *) printf 'Unknown network test suite: %s\n' "$suite" >&2; exit 2 ;;
esac

files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
build_dir="${1:-build}"
kernel="$build_dir/baremetal-os.elf"
mkfifo "$files/to-guest" "$files/from-guest"
# QEMU stream packets have a four-byte big-endian length before Ethernet.
printf '\000\000\000\074\122\124\000\022\064\126\122\124\000\253\315\357\210\265%046d' 0 > "$files/inbound"

run_adapter() {
    local nic_model=$1 check=$2 adapter driver location=addr=0x7
    local -a controller=()
    case $nic_model in
        e1000|e1000e) adapter=$nic_model driver=$nic_model ;;
        rtl8139) adapter=rtl8139 driver=RTL8139 ;;
        usb-net)
            adapter=usb-net driver='USB CDC-ECM' location=bus=x.0
            controller=(-device qemu-xhci,id=x -device usb-kbd,bus=x.0) ;;
        virtio) adapter=virtio-net-pci,disable-legacy=on driver=virtio-net ;;
    esac
    local -a stream=(
        -machine pc "${controller[@]}" -device "$adapter,netdev=wire,$location,mac=52:54:00:12:34:56"
        -netdev "stream,id=wire,server=on,addr.type=unix,addr.path=$files/wire"
    )
    if [[ $check == check_dhcp ]]; then
        run_guest "$driver DHCP renewal, rebinding, expiry, and conflict" 1 64M check_dhcp -cpu max \
            -kernel "$build_dir/network-fixture.elf" "${stream[@]}"
    elif [[ $check == check_irq ]]; then
        run_guest "$driver $fixture RX wakeup" 1 64M check_irq -cpu max \
            -kernel "$build_dir/$fixture.elf" "${stream[@]}"
    else
        run_guest "$driver Ethernet, IPv4, ARP, ICMP and DNS" 1 128M check_network -cpu max -kernel "$kernel" \
            -initrd "$files/network.tar" "${stream[@]}"
    fi
}

if [[ $suite == irq ]]; then
    fixture=net-irq run_adapter e1000 check_irq
    fixture=net-irq run_adapter e1000e check_irq
    fixture=net-irq run_adapter virtio check_irq
    fixture=net-poll run_adapter e1000 check_irq
    fixture=net-poll run_adapter e1000e check_irq
    exit
fi

if [[ $suite == dhcp-* ]]; then
    run_adapter "${suite#dhcp-}" check_dhcp
    exit
fi

printf '\000\000\000\074\122\124\000\253\315\357\122\124\000\022\064\126\210\265Test\n' > "$files/expected"
dd if=/dev/zero bs=41 count=1 status=none >> "$files/expected"
{
    printf 'bulk-start\n'
    for ((row = 0; row < 4096; row++)); do
        printf '%064d\n' "$row"
    done
    printf 'bulk-end\n'
} > "$files/bulk.txt"
printf 'XY' > "$files/checksum.bin"
printf 'Z' | dd of="$files/checksum.bin" bs=1 seek=67108864 conv=notrunc status=none
ram_range_crc=$(tail -c +2 "$files/checksum.bin" |
    gzip -n | tail -c 8 | od -An -N4 -t x4 | tr -d ' \n' | tr 'a-f' 'A-F')
ram_file_crc=$(gzip -n < "$files/checksum.bin" |
    tail -c 8 | od -An -N4 -t x4 | tr -d ' \n' | tr 'a-f' 'A-F')
printf "%01500d" 42 > "$files/maximum.bin"
tar --format=ustar -C "$files" -cf "$files/network.tar" bulk.txt checksum.bin maximum.bin
printf "\\000\\000\\005\\352\\122\\124\\000\\022\\064\\126\\122\\124\\000\\253\\315\\357\\210\\265" > "$files/inbound-max"
printf "\\000\\000\\005\\352\\122\\124\\000\\253\\315\\357\\122\\124\\000\\022\\064\\126\\210\\265" > "$files/expected-max"
cat "$files/maximum.bin" >> "$files/inbound-max"
cat "$files/maximum.bin" >> "$files/expected-max"

check_virtio_retry() {
    local peer wire_in wire_out sender attempt
    expect_serial 'baremetal> '
    # The first net recv must trigger initialization.
    connect_wire 10
    (
        for attempt in {1..5}; do
            sleep 0.1
            cat "$files/inbound" >&"$wire_in"
        done
    ) &
    sender=$!
    console_check 'net recv' 'EtherType: 88B5'
    console_check 'net info' 'Driver: virtio-net'
    wait "$sender"
    kill "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
}

check_virtio_queue() {
    local peer wire_in wire_out frame number header
    expect_serial 'baremetal> '
    console_check 'net off' 'IPv4: off'
    start_wire
    cat "$files/inbound" >&"$wire_in"
    console_check 'net recv' 'EtherType: 88B5'
    console_check 'queue-test' 'Test: Virtio TX backpressure recovered\.'
    for number in {0..8}; do
        wire_receive
        [[ ${#frame} == 120 && ${frame:0:28} == 525400abcdef52540012345688b5 ]]
        printf -v header '%02x' "$number"
        [[ ${frame:28:2} == "$header" ]]
    done
    kill "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
}

run_e1000() {
    run_guest 'NIC absent' 1 64M check_no_nic -machine pc -kernel "$kernel"
    driver=e1000 run_guest 'automatic DHCP on e1000' 1 64M check_boot_dhcp \
        -machine pc -kernel "$kernel" -device e1000,netdev=wire -netdev user,id=wire
    run_adapter e1000 check_network
    run_guest 'DNS without RDRAND' 1 64M check_dns_no_feature -machine pc -cpu max,-rdrand -kernel "$kernel" \
        -device e1000,netdev=wire,addr=0x7,mac=52:54:00:12:34:56 \
        -netdev "stream,id=wire,server=on,addr.type=unix,addr.path=$files/wire"
    run_guest 'DNS entropy retry and port collision' 1 64M check_dns_fault \
        -machine pc -cpu max -kernel "$build_dir/dns-fault.elf" \
        -device e1000,netdev=wire,addr=0x7,mac=52:54:00:12:34:56 \
        -netdev "stream,id=wire,server=on,addr.type=unix,addr.path=$files/wire"
}

run_e1000e() {
    driver=e1000e run_guest 'automatic DHCP on e1000e' 1 64M check_boot_dhcp \
        -machine pc -kernel "$kernel" -device e1000e,netdev=wire -netdev user,id=wire
    run_adapter e1000e check_network
}

run_virtio() {
    run_adapter virtio check_network
    run_guest 'virtio initialization falls back to e1000' 1 64M check_fallback -machine pc -kernel "$kernel" \
        -device virtio-net-pci,disable-modern=on,netdev=legacy,addr=0x6 -netdev user,id=legacy \
        -device e1000,netdev=wire,addr=0x7 -netdev user,id=wire
    driver=virtio-net run_guest 'virtio gets a DHCP lease after skipping a legacy-only adapter' \
        1 64M check_boot_dhcp -machine pc -kernel "$kernel" \
        -device virtio-net-pci,disable-modern=on,netdev=legacy,addr=0x6 -netdev user,id=legacy \
        -device virtio-net-pci,disable-legacy=on,netdev=wire,addr=0x7 -netdev user,id=wire
    run_guest 'virtio first raw receive retries initialization with an odd ISR' 1 64M check_virtio_retry \
        -machine pc -kernel "$build_dir/virtio-retry.elf" \
        -device virtio-net-pci,disable-legacy=on,netdev=wire,addr=0x7,mac=52:54:00:12:34:56 \
        -netdev "stream,id=wire,server=on,addr.type=unix,addr.path=$files/wire"
    run_guest 'virtio TX backpressure, completion and reuse' 1 64M check_virtio_queue \
        -machine pc -kernel "$build_dir/virtio-queue.elf" \
        -device virtio-net-pci,disable-legacy=on,netdev=wire,addr=0x7,mac=52:54:00:12:34:56 \
        -netdev "stream,id=wire,server=on,addr.type=unix,addr.path=$files/wire"
}

case $suite in
    all)
        run_e1000
        run_e1000e
        run_virtio
        run_adapter e1000 check_dhcp
        run_adapter virtio check_dhcp
        ;;
    e1000) run_e1000 ;;
    e1000e) run_e1000e ;;
    rtl8139)
        driver=RTL8139 run_guest 'RTL8139 automatic DHCP' 1 64M check_boot_dhcp \
            -kernel "$kernel" -netdev user,id=lan -device rtl8139,netdev=lan
        run_adapter rtl8139 check_network ;;
    usb-net)
        driver='USB CDC-ECM' run_guest 'USB Ethernet automatic DHCP' 1 64M check_boot_dhcp \
            -kernel "$kernel" -netdev user,id=lan -device qemu-xhci,id=x -device usb-net,bus=x.0,netdev=lan
        run_adapter usb-net check_network ;;
    virtio) run_virtio ;;
esac
