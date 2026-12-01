#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh

build=$1
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT

# Odd-sized records cross sector, cluster and ext2 indirect-block boundaries.
awk 'BEGIN { for (i=0; i<80; i++) printf "%04d %0193d\n", i, i }' > "$files/sample"
printf 'binary\000bytes\377\n' >> "$files/sample"
bytes=$(wc -c < "$files/sample")
marker='Pipe cancellation fixture ready.'
cp "$build/pipe-fixture" "$files/app"
cp "$build/hello" "$files/hello"
printf '%s\n' 'grep ">" /ram/input | wc -l > "from script"' > "$files/script"
tar --format=ustar -cf "$files/apps.tar" -C "$files" app hello sample script

truncate -s 96M "$files/fat"
mkfs.fat -F32 -s 2 "$files/fat" >/dev/null
mcopy -i "$files/fat" "$files/sample" ::sample
mkdir "$files/root"
cp "$files/sample" "$files/root/sample"
truncate -s 4M "$files/ext"
mke2fs -q -F -t ext2 -b 1024 -d "$files/root" "$files/ext"
truncate -s 104M "$files/disk"
sgdisk -n 1:2048:+96M -n 2:0:+4M "$files/disk" >/dev/null
pack() {
    dd if="$files/fat" of="$files/disk" bs=1M seek=1 conv=notrunc status=none
    dd if="$files/ext" of="$files/disk" bs=1M seek=97 conv=notrunc status=none
}
unpack() {
    dd if="$files/disk" of="$files/fat" bs=1M skip=1 count=96 status=none
    dd if="$files/disk" of="$files/ext" bs=1M skip=97 count=4 status=none
    fsck.fat -n "$files/fat" >/dev/null
    e2fsck -fn "$files/ext" >/dev/null
}

# Compare just the response, so neither the echoed command nor any stray
# application bytes can satisfy an expected status or file-content check.
check() {
    local cmd=$1 expected=$2 start actual
    printf '%s\r' "$cmd" >&"$serial_write"
    expect_serial $'\r?\n'
    start=${#transcript}
    expect_serial 'baremetal> '
    actual=${transcript:start}
    actual=${actual//$'\r'/}
    actual=${actual%'baremetal> '}
    if [[ -n $expected ]]; then expected+=$'\n'; fi
    if [[ $actual != "$expected" ]]; then
        printf '%s\nExpected %q\nReceived %q\n' "$cmd" "$expected" "$actual" >&2
        return 1
    fi
}
ok='Program exited with status 0'
mount_rw() {
    expect_serial 'baremetal> '
    check 'mount disk0p1 /fat' 'FAT32 mounted.'
    check 'mount disk0p2 /ext' 'Ext2 mounted read-write.'
}
run_writes() {
    local syntax='Usage: PROGRAM [ARGS] [| PROGRAM [ARGS]] [> FILE]' cmd vol
    # Exercise the first redirected native app before the scheduler is active.
    expect_serial 'baremetal> '
    check '/ram/hello>/ram/result' "$ok"
    check 'cat /ram/result' 'Hello, world!'
    check 'cd /ram' ''
    check 'echo "left > right" > input' ''
    check 'source script' "$ok"
    check 'cat from script' '1'
    check 'grep ">" input>"a > b"' "$ok"
    check 'cat a > b' 'left > right'
    check 'grep absent input>"a > b"' 'Program exited with status 1'
    check 'wc -c "a > b"' $'0 a > b\n'"$ok"
    check 'grep missing /ram/nonexistent > error' 'Program exited with status 2'
    check 'cat error' 'grep: input error'
    check 'grep left input > input' 'Program exited with status 1'
    check 'wc -c input' $'0 input\n'"$ok"
    for cmd in 'wc >>result' 'wc >' 'wc > result > other' 'wc > result | wc' \
        'wc > result &' 'wc & > result' 'wc > result extra' 'wc > ""' 'wc > "unfinished'; do
        check "$cmd" "$syntax"
    done
    check 'cat result' 'Hello, world!'
    check 'echo ok > "quoted > target"' ''
    check 'cat quoted > target' 'ok'
    check 'wc>result' 'Program exited with status 1'
    check 'cat result' ''
    check 'grep "" sample | grep "" >/ram/full' 'Text is too long for a RAM file.'
    check 'wc -c full' $'3980 full\n'"$ok"
    check './app fault-after-write > result' 'Program fault (CPU exception vector) 6'
    check 'cat result' "$marker"
    check 'mount disk0p1 /fat' 'FAT32 mounted.'
    check 'mount disk0p2 /ext' 'Ext2 mounted read-write.'
    # Interleave a background reader with reads and writes by the foreground app.
    printf './app guest &\r' >&"$serial_write"
    expect_serial 'Started job ([0-9]+) '
    local job=${BASH_REMATCH[1]}
    expect_serial 'baremetal> '
    for vol in fat ext; do
        check "grep \"\" /$vol/sample > /$vol/out" "$ok"
        check "wc -c /$vol/out" "$bytes /$vol/out"$'\n'"$ok"
        check "/ram/hello | wc -c > /$vol/count" "$ok"
        check "cat /$vol/count" '14'
        check "grep absent /$vol/sample > /$vol/empty" 'Program exited with status 1'
    done
    check "fg $job" "$ok"
    check 'cp /ram/hello /fat/hello' 'Disk file saved.'
    check '/fat/hello > /fat/hello' "$ok"
    check 'cat /fat/hello' 'Hello, world!'

    # Observe the published prefix on the actual disk before sending Ctrl+C.
    printf './app ww | grep ready > /fat/cancel\r' >&"$serial_write"
    local deadline=$((SECONDS + 15))
    until [[ $(mtype -i "$files/disk@@1048576" ::cancel 2>/dev/null || true) == "$marker" ]]; do
        (( SECONDS < deadline )) || return 1
        sleep 0.02
    done
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
    check 'cat /fat/cancel' "$marker"
    check '/ram/hello > /fat/after' "$ok"
}

reboot_readonly() {
    local vol kind
    expect_serial 'baremetal> '
    check 'mount -o ro disk0p1 /fat' 'FAT32 mounted read-only.'
    check 'mount -o ro disk0p2 /ext' 'Ext2 mounted read-only.'
    for vol in fat ext; do
        kind=FAT32
        if [[ $vol == ext ]]; then kind=Ext2; fi
        check "wc -c /$vol/out" "$bytes /$vol/out"$'\n'"$ok"
        check "wc -c /$vol/empty" "0 /$vol/empty"$'\n'"$ok"
        check "wc /$vol/out > /$vol/count" "$kind is read-only."
        check "wc /$vol/out | wc > /$vol/count" "$kind is read-only."
        check "cat /$vol/count" '14'
    done
    check 'cat /fat/cancel' "$marker"
}
space_failure() {
    mount_rw
    check 'grep "" /ram/sample > /fat/partial' 'FAT32 volume is full.'
    check 'grep "" /ram/sample | grep "" > /ext/partial' 'Ext2 has no free inode or data blocks.'
    check 'wc -c /fat/partial' "2048 /fat/partial"$'\n'"$ok"
    check 'wc -c /ext/partial' "2048 /ext/partial"$'\n'"$ok"
    check '/ram/hello > /ram/after' "$ok"
}
write_error() {
    expect_serial 'baremetal> '
    check 'mount disk0p1 /fat' 'FAT32 mounted.'
    check 'grep "" /ram/sample | grep "" > /fat/probe' 'ATA device error.'
    check 'wc -c /fat/probe' "512 /fat/probe"$'\n'"$ok"
    check '/ram/hello > /ram/after' "$ok"
}

disk=(-kernel "$build/baremetal-os.elf" -drive "file=$files/disk,if=ide,format=raw")
# Fail the second data sector. The first is durable before the error.
head -c 1024 "$files/sample" > "$files/probe"
mcopy -i "$files/fat" "$files/probe" ::probe
cluster=$(mshowfat -i "$files/fat" ::probe | sed -nE 's/.*<([0-9]+)>.*/\1/p')
[[ $cluster =~ ^[0-9]+$ ]]
reserved=$(od -An -tu2 -N2 -j14 "$files/fat")
fat_sectors=$(od -An -tu4 -N4 -j36 "$files/fat")
fault_sector=$((2048 + reserved + 2 * fat_sectors + (cluster - 2) * 2 + 1))
printf '[inject-error]\nevent = "write_aio"\nerrno = "5"\nsector = "%d"\n' "$fault_sector" > "$files/fault"
pack
run_guest 'Redirected disk write error' 2 64M write_error -kernel "$build/baremetal-os.elf" \
    -initrd "$files/apps.tar" -drive "file=blkdebug:$files/fault:$files/disk,if=ide,format=raw,werror=report"
head -c 512 "$files/sample" > "$files/prefix"
mcopy -i "$files/disk@@1048576" ::probe "$files/failed-prefix"
cmp "$files/prefix" "$files/failed-prefix"

pack
run_guest 'Foreground output redirection' 2 64M run_writes "${disk[@]}" -initrd "$files/apps.tar"
run_guest 'Redirected files after reboot' 1 64M reboot_readonly "${disk[@]}"
unpack
mcopy -i "$files/fat" ::out "$files/fat-out"
cmp "$files/sample" "$files/fat-out"
debugfs -R 'cat /out' "$files/ext" 2>/dev/null | cmp "$files/sample" -

# Leave exactly two KiB free on each volume. The third KiB must fail
# without losing the previous bytes or leaving a pipe peer behind.
fat_free=$(mdir -i "$files/fat" :: | awk '/bytes free/ {gsub(/[^0-9]/, ""); print}')
truncate -s "$((fat_free - 2048))" "$files/fill"
mcopy -i "$files/fat" "$files/fill" ::fill
ext_free=$(dumpe2fs -h "$files/ext" 2>/dev/null | awk '/^Free blocks:/ {print $3}')
debugfs -w -f - "$files/ext" > /dev/null 2>&1 <<EOF
write /dev/null /fill
fallocate /fill 0 $((ext_free-1))
sif /fill size $((ext_free*1024))
punch /fill 0 1
EOF
pack
run_guest 'Partial output on full disks' 2 64M space_failure "${disk[@]}" -initrd "$files/apps.tar"
unpack
head -c 2048 "$files/sample" > "$files/prefix"
mcopy -i "$files/fat" ::partial "$files/fat-prefix"
cmp "$files/prefix" "$files/fat-prefix"
debugfs -R 'cat /partial' "$files/ext" 2>/dev/null | cmp "$files/prefix" -
