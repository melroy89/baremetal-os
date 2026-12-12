#!/usr/bin/env bash
# A private Ethernet stream exercises sequencing independently of QEMU's TCP proxy.
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
source tests/ipv4_cases.sh
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
mkfifo "$files/to-guest" "$files/from-guest"

hex() { od -An -v -tx1 | tr -d ' \n'; }
command_reply() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

# Expose the next guest segment, ignoring Ethernet padding.
segment() {
    wire_receive 'TCP segment'
    [[ ${frame:46:2} == 06 && ${frame:52:16} == "$guest_ip$peer_ip" ]]
    local len=$((16#${frame:32:4} - 20)) size bytes offset
    printf -v size '%04x' "$len"
    bytes=${frame:68:len*2}
    [[ $(checksum_hex "$guest_ip$peer_ip"0006"$size$bytes") == 0000 ]]
    source=${bytes:0:4}
    [[ ${bytes:4:4} == 1f90 ]]
    seq=$((16#${bytes:8:8}))
    ack=$((16#${bytes:16:8}))
    flags=$((16#${bytes:26:2}))
    offset=$((16#${bytes:24:1} * 4))
    (( offset >= 20 && offset <= len ))
    data=${bytes:offset*2}
}

# Send a peer segment with the supplied sequence, acknowledgement and flags.
send_segment() {
    local seq=$1 ack=$2 flags=$3 data=$4 window=$5 options=$6 header len checksum
    printf -v header '1f90%s%08x%08x%x0%02x%04x00000000%s' "$port" \
        "$((seq & 0xffffffff))" "$((ack & 0xffffffff))" "$((5 + ${#options} / 8))" "$flags" "$window" "$options"
    printf -v len '%04x' "$(((${#header} + ${#data}) / 2))"
    checksum=$(checksum_hex "$peer_ip$guest_ip"0006"$len$header$data")
    if [[ $corrupt == yes ]]; then printf -v checksum '%04x' "$((16#$checksum ^ 1))"; fi
    ip_packet 06 "$peer_ip" "$guest_ip" "${header:0:32}$checksum${header:36}$data"
}

open_request() {
    printf 'http get http://192.0.2.1:8080/ /ram/tcp\r' >&"$serial_write"
    segment
    [[ $source != "$port" && $flags == 2 ]]
    port=$source
    next=$(((seq + 1) & 0xffffffff))
    send_segment 100 "$next" 18 '' 8192 ''
    segment
    ((seq == next && ack == 101 && (flags & 16)))
    [[ $data == 47455420* ]]
    next=$(((seq + ${#data} / 2) & 0xffffffff))
}

check_tcp() {
    local peer wire_in wire_out frame port source seq ack flags data isn next query_name query_port query_id
    local expected request='' saved corrupt=no first tail fin acked
    expect_serial 'baremetal> '
    command_reply 'net off' 'IPv4: off'
    start_wire
    command_reply 'net static 192.0.2.10/24' 'IPv4: static'
    command_reply 'net dns 192.0.2.1' 'DNS configured'
    printf 'http get http://file.test:8080/hello /ram/tcp\r' >&"$serial_write"
    wire_receive 'ARP for DNS'
    [[ ${frame:24:4} == 0806 && ${frame:76:8} == "$peer_ip" ]]
    arp_packet 0002 "$peer_ip" "$guest_ip" "$peer_mac" "$guest_mac"
    dns_query_fields
    [[ $query_name == 0466696c6504746573740000010001 ]]
    dns_reply 8180 "$query_name" 0001 c00c00010001000000000004c0000201
    segment
    port=$source
    isn=$seq
    next=$(((isn + 1) & 0xffffffff))
    ((flags == 2 && ack == 0))
    [[ ${frame:108:8} == 020405b4 ]]
    # Lose the first SYN. A damaged SYN-ACK cannot complete the handshake.
    corrupt=yes
    send_segment 0xfffffff0 "$next" 18 '' 16 02040020
    corrupt=no
    segment
    [[ $source == "$port" && $seq == "$isn" && $flags == 2 ]]
    send_segment 0xfffffff0 "$next" 18 '' 0 02040020
    segment
    ((flags == 16 && ack == 0xfffffff1))
    [[ -z $data ]]
    send_segment 0xfffffff1 "$next" 16 '' 16 ''
    expected=$(printf 'GET /hello HTTP/1.1\r\nHost: file.test:8080\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n' | hex)
    while (( ${#request} < ${#expected} )); do
        segment
        ((seq == next && ack == 0xfffffff1 && (flags & 16)))
        [[ -n $data ]]
        ((${#data} <= 64))               # Peer MSS is 32 bytes.
        if [[ -z $request ]]; then
            ((${#data} == 32))           # Initial 16-byte peer window.
            saved=$data
            segment                     # Drop the ACK for the first write.
            [[ $data == "$saved" && $seq == "$next" ]]
        fi
        request+=$data
        next=$(((next + ${#data} / 2) & 0xffffffff))
        send_segment 0xfffffff1 "$next" 16 '' 8192 ''
    done
    [[ $request == "$expected" ]]

    # Send the tail (including FIN) before the missing chunk header. A conflicting
    # duplicate cannot replace its first copy. The sequence number wraps at 32 bits.
    first=$(printf 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r' | hex)
    tail=$(printf '\n5\r\nhello\r\n0\r\n\r\n' | hex)
    fin=$(((0xfffffff1 + (${#first} + ${#tail}) / 2) & 0xffffffff))
    send_segment "$((0xfffffff1 + ${#first} / 2))" "$next" 17 "$tail" 8192 ''
    segment
    ((flags == 16 && ack == 0xfffffff1))
    send_segment "$((0xfffffff1 + ${#first} / 2))" "$next" 16 "${tail/68656c6c6f/77726f6e67}" 8192 ''
    segment
    ((flags == 16 && ack == 0xfffffff1))
    send_segment 0xfffffff1 "$next" 16 "$first" 8192 ''
    segment
    ((ack == fin + 1))
    if ((!(flags & 1))); then segment; fi
    ((flags == 17 && seq == next && ack == fin + 1))
    acked=$(((next + 1) & 0xffffffff))
    send_segment "$((fin + 1))" "$acked" 16 '' 8192 ''
    expect_serial 'HTTP received 5 bytes'
    expect_serial 'baremetal> '
    command_reply 'cat /ram/tcp' $'\nhello\r?\n'
    send_segment "$fin" "$acked" 17 '' 8192 ''
    segment
    ((flags == 16 && seq == acked && ack == fin + 1))

    # A reset after a full staged sector must leave the old file untouched.
    open_request
    first=$(printf 'HTTP/1.1 200 OK\r\nContent-Length: 2048\r\n\r\n%01024d' 0 | hex)
    send_segment 101 "$next" 16 "$first" 8192 ''
    segment
    ((ack == 101 + ${#first} / 2))
    send_segment "$ack" "$next" 20 '' 8192 ''
    expect_serial 'TCP connection reset'
    expect_serial 'baremetal> '
    command_reply 'cat /ram/tcp' $'\nhello\r?\n'

    # A length-delimited reply is complete when the peer ACKs our FIN.
    # Its own FIN can arrive after the shell returns.
    open_request
    first=$(printf 'HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nworld' | hex)
    fin=$((101 + ${#first} / 2))
    send_segment 101 "$((next + 1))" 16 "$first" 8192 ''
    segment
    ((ack == 101))                     # ACK for unsent bytes.
    send_segment 101 "$next" 16 "$first" 8192 ''
    segment
    if ((!(flags & 1))); then segment; fi
    ((flags == 17 && seq == next && ack == fin))
    acked=$(((next + 1) & 0xffffffff))
    send_segment "$fin" "$acked" 16 '' 8192 ''
    expect_serial 'HTTP received 5 bytes'
    expect_serial 'baremetal> '
    send_segment "$fin" "$acked" 17 '' 8192 ''
    segment
    ((flags == 16 && seq == acked && ack == fin + 1))

    printf 'http get http://192.0.2.1:8080/ /ram/tcp\r' >&"$serial_write"
    segment
    [[ $source != "$port" && $flags == 2 ]]
    port=$source
    send_segment 0 "$((seq + 1))" 20 '' 8192 ''
    expect_serial 'TCP connection refused'
    expect_serial 'baremetal> '
    command_reply 'cat /ram/tcp' $'\nworld\r?\n'
    kill "$peer" 2>/dev/null || true
    wait "$peer" 2>/dev/null || true
}

run_guest 'TCP loss, wrapped ordering, zero window and reset' 2 64M check_tcp \
    -machine pc -cpu max -kernel "$1/baremetal-os.elf" \
    -device virtio-net-pci,disable-legacy=on,netdev=wire,addr=0x7,mac=52:54:00:12:34:56 \
    -netdev "stream,id=wire,server=on,addr.type=unix,addr.path=$files/wire"
