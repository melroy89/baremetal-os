#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
build=$1
files=$(mktemp -d)
peer=
cleanup() {
    if [[ -n $peer ]]; then
        kill "$peer" 2>/dev/null || true
        wait "$peer" 2>/dev/null || true
    fi
    find "$files" -depth -delete
}
trap cleanup EXIT
head -c 32773 /dev/urandom > "$files/payload"
crc=$(gzip -n < "$files/payload" | tail -c8 | od -An -N4 -tx4 | tr -d ' ' | tr a-f A-F)
mkfifo "$files/events"
"$build/http-peer" "$files/payload" >"$files/events" &
peer=$!
exec {events}<"$files/events"
read -r -t 5 port <&"$events"
server="http://10.0.2.2:$port"

check() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

network() {
    expect_serial 'baremetal> '
    check 'net static 10.0.2.15/24 10.0.2.2' 'IPv4: static'
}

check_http() {
    local path
    network
    check 'http get https://example.test/ /ram/f' 'HTTPS requires TLS'
    check 'http get http://10.0.2.2:65536 /ram/f' 'Invalid HTTP URL'
    check "http get $server/data?x=1 /ram/f" 'HTTP received 32773 bytes'
    check 'crc32 /ram/f' "$crc"
    check "http get $server/chunks /ram/f" 'HTTP received 32773 bytes'
    check 'crc32 /ram/f' "$crc"
    check "http get $server/missing /ram/f" 'HTTP status 404'
    check "http get $server/conflict /ram/f" 'Malformed HTTP response'
    check "http get $server/short /ram/f" 'Incomplete HTTP response'
    check 'crc32 /ram/f' "$crc"
    check "http get $server/empty /ram/f" 'HTTP received 0 bytes'
    check 'wc -c /ram/f' '0 /ram/f'
    check "http get $server \"/ram/a file\"" 'HTTP received 32773 bytes'
    check 'crc32 "/ram/a file"' "$crc"
    check 'mount disk0p1 /fat' 'FAT32 mounted'
    check 'mount disk0p2 /ext' 'Ext2 mounted read-write'
    for path in /fat/data /ext/data; do
        check "http get $server/chunks $path" 'HTTP received 32773 bytes'
        check "http get $server/short $path" 'Incomplete HTTP response'
        check "crc32 $path" "$crc"
    done
    check "http get $server/aligned /ext/tail" 'HTTP received 1536 bytes'
    check 'umount /fat' 'FAT32 unmounted'
    check 'umount /ext' 'Ext2 unmounted'
}

check_errors() {
    local event
    network
    check 'echo original > /ram/keep' $'\r?\n'
    check "http get $server/invalid /ram/keep" 'Malformed HTTP response'
    check "http get $server/cut /ram/keep" 'Incomplete HTTP response'
    check "http get $server/too-large /ram/keep" 'exceeds the destination size limit'
    check "http get $server/encoding /ram/keep" 'Unsupported HTTP encoding'
    check "http get $server/long /ram/keep" 'Malformed HTTP response'
    printf 'http get %s/cancel /ram/keep\r' "$server" >&"$serial_write"
    read -r -t 8 event <&"$events"
    [[ $event == /cancel ]]
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
    check "http get $server/stall /ram/keep" 'TCP transfer timed out'
    read -r -t 2 event <&"$events"
    [[ $event == /stall ]]
    check 'cat /ram/keep' $'\noriginal\r?\n'
    check "http get $server/chunks /ram/keep" 'HTTP received 32773 bytes'
    check 'crc32 /ram/keep' "$crc"
}

check_low() {
    network
    check 'echo original > /ram/keep' $'\r?\n'
    check "http get $server/data?x=1 /ram/keep" 'No free pages for a RAM file'
    check 'cat /ram/keep' $'\noriginal\r?\n'
    check 'mem' '7 managed, 7 used, 0 free'
}

check_flush() {
    network
    check 'mount disk0p2 /ext' 'Ext2 mounted read-write'
    check "http get $server/aligned /ext/data" 'Test: ext2 I/O error'
    check 'crc32 /ext/data' "$crc"
    check "http get $server/empty /ext/data" 'Ext2 writes are blocked'
    check 'umount /ext' 'Ext2 unmounted dirty'
}

truncate -s 40M "$files/fat"
mkfs.fat -F32 -s 1 "$files/fat" >/dev/null
truncate -s 8M "$files/ext"
mke2fs -q -F -t ext2 -b 4096 "$files/ext"
truncate -s 52M "$files/disk"
sgdisk -n 1:2048:+40M -n 2:0:+8M "$files/disk" >/dev/null
dd if="$files/fat" of="$files/disk" bs=1M seek=1 conv=sparse,notrunc status=none
dd if="$files/ext" of="$files/disk" bs=1M seek=41 conv=sparse,notrunc status=none
case ${HTTP_TEST_ADAPTER:-virtio} in
    virtio) adapter=virtio-net-pci,disable-legacy=on ;;
    e1000|e1000e) adapter=$HTTP_TEST_ADAPTER ;;
    *) printf 'Unsupported HTTP test adapter: %s\n' "$HTTP_TEST_ADAPTER" >&2; exit 2 ;;
esac
run_guest "HTTP to RAM, FAT32 and ext2 on $adapter" 2 64M check_http -kernel "$build/baremetal-os.elf" \
    -drive "file=$files/disk,if=ide,format=raw" -netdev user,id=n -device "$adapter,netdev=n"
dd if="$files/disk" of="$files/fat" bs=1M skip=1 count=40 status=none
dd if="$files/disk" of="$files/ext" bs=1M skip=41 count=8 status=none
fsck.fat -n "$files/fat" >/dev/null
e2fsck -fn "$files/ext" >/dev/null
mtype -i "$files/fat" ::data | cmp - "$files/payload"
debugfs -R 'cat /data' "$files/ext" | cmp - "$files/payload"
head -c 1536 "$files/payload" > "$files/expected"
debugfs -R 'cat /tail' "$files/ext" | cmp - "$files/expected"
if [[ ${2:-} == full ]]; then
    run_guest 'HTTP rollback on ext2 flush failure' 2 64M check_flush \
        -kernel "$build/ext2-fixture-STREAM_FLUSH.elf" -drive "file=$files/disk,if=ide,format=raw,snapshot=on" \
        -netdev user,id=n -device virtio-net-pci,netdev=n,disable-legacy=on
    run_guest 'HTTP rollback under memory pressure' 1 64M check_low \
        -kernel "$build/smp-fixture-tftp_low_memory.elf" -netdev user,id=n -device e1000,netdev=n
    run_guest 'HTTP framing, timeout and cancellation' 1 64M check_errors \
        -kernel "$build/baremetal-os.elf" -netdev user,id=n -device e1000,netdev=n
fi
