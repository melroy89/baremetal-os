#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh
build=$1
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT

counter() {
    local symbol address
    symbol=$(nm "$image.elf64" | awk -v name="$1" '$3 == name { print $1 }')
    address=$((16#$symbol))
    printf '%s\n' '{"execute":"qmp_capabilities"}' \
        "{\"execute\":\"pmemsave\",\"arguments\":{\"val\":$address,\"size\":8,\"filename\":\"$files/$1\"}}" |
        socat -t 1 - "UNIX-CONNECT:$files/qmp" > "$files/qmp-reply"
    od -An -N8 -t u8 "$files/$1"
}

check_command() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

check_disk() {
    local waits interrupts inflight skipped before used
    expect_serial 'baremetal> '
    check_command 'mount -o ro disk1p1 /data' 'Ext2 mounted read-only'
    read_used_pages
    before=$used
    check_command '/ram/mandelbrot &' 'Started job 1 /ram/mandelbrot'
    check_command '/ram/hexdump -n 24 /data/needle' 'Program exited with status 0'
    [[ $transcript == *'|virtio completio|'* ]]
    check_command '/ram/io-cancel-program' 'Program exited with status 0'
    inflight=$(counter scheduler_io_cancellations)
    skipped=$(counter jobs_cancelled_copybacks)
    (( inflight > 0 && skipped > 0 ))
    waits=$(counter virtio_blk_irq_waits)
    interrupts=$(counter virtio_blk_irq_completions)
    printf 'Virtio-blk waits %s, used-ring IRQs %s\n' "$waits" "$interrupts"
    (( waits > 0 ))
    if (( missed )); then
        (( interrupts == 0 ))
    else
        (( interrupts > 0 ))
    fi
    check_command 'kill 1' 'kill 1'
    check_command 'fg 1' 'Interrupted\.'
    read_used_pages
    (( used == before ))
}

check_fast() {
    expect_serial 'baremetal> '
    check_command 'disk crc32 disk1 0' 'B2AA7578'
    local early waits
    early=$(counter virtio_blk_early_completions)
    waits=$(counter virtio_blk_irq_waits)
    (( early > 0 && waits == 0 ))
}

read_used_pages() {
    printf 'mem\r' >&"$serial_write"
    expect_serial '4 KiB pages: [0-9]+ managed, ([0-9]+) used, [0-9]+ free'
    used=${BASH_REMATCH[1]}
    expect_serial 'baremetal> '
}

check_timeout() {
    local before used
    expect_serial 'baremetal> '
    read_used_pages
    before=$used
    check_command 'disk crc32 disk1 0' 'Virtio block completion was lost or invalid. Disk stopped.'
    check_command 'disk info disk1' 'No usable modern virtio-blk disk'
    read_used_pages
    (( used - before == held_pages ))
}

if [[ ${2:-} == throttled ]]; then
    mkdir "$files/root"
    printf 'virtio completion probe\n' > "$files/root/needle"
    truncate -s 16M "$files/volume"
    mke2fs -q -F -t ext2 -b 4096 -d "$files/root" "$files/volume"
    truncate -s 20M "$files/disk"
    sgdisk -n 1:2048:+16M "$files/disk" >/dev/null
    dd if="$files/volume" of="$files/disk" bs=1M seek=1 conv=notrunc,sparse status=none
    tar --format=ustar -cf "$files/apps.tar" -C "$build" mandelbrot hexdump io-cancel-program

    for missed in 0 1; do
        image="$build/baremetal-os"
        if (( missed )); then
            image="$build/virtio-blk-drop-irq"
        fi
        # Leave time for the AP to cancel a read after the BSP submits it.
        run_guest "Throttled virtio-blk, missed IRQ $missed" 2 64M check_disk \
            -kernel "$image.elf" -initrd "$files/apps.tar" \
            -drive "if=none,id=vd,format=raw,file=$files/disk,throttling.iops-total=12" \
            -device virtio-blk-pci,drive=vd,disable-legacy=on \
            -qmp "unix:$files/qmp,server=on,wait=off"
    done
    exit
fi

null_disk=(-blockdev driver=null-co,node-name=vd -device virtio-blk-pci,drive=vd,disable-legacy=on)
image="$build/virtio-blk-early"
run_guest 'Virtio-blk completion before sleeping' 1 64M check_fast \
    -kernel "$image.elf" "${null_disk[@]}" -qmp "unix:$files/qmp,server=on,wait=off"

held_pages=0
run_guest 'Virtio-blk timeout with successful reset' 1 64M check_timeout \
    -kernel "$build/virtio-blk-timeout.elf" "${null_disk[@]}"
held_pages=3
run_guest 'Virtio-blk timeout retains DMA after failed reset' 1 64M check_timeout \
    -kernel "$build/virtio-blk-reset-fail.elf" "${null_disk[@]}"
