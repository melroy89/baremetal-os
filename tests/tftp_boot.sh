#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh

build=$1
nic=$2
mode=${3:-normal}
files=$(mktemp -d)
peer=
cleanup() {
    if [[ -n $peer ]]; then
        kill "$peer" 2>/dev/null || true
        wait "$peer" 2>/dev/null || true
    fi
    rm -rf -- "$files"
}
trap cleanup EXIT

cp "$build/hello" "$files/hello"
cp "$files/hello" "$files/test data"
truncate -s 1024 "$files/test data"
cp "$files/test data" "$files/follow"
cp "$files/test data" "$files/limit"
truncate -s 3980 "$files/limit"
printf '\377' | dd of="$files/limit" bs=1 seek=3979 conv=notrunc status=none
cp "$files/limit" "$files/multipage"
truncate -s 16384 "$files/multipage"
printf 'x' >> "$files/multipage"
printf 'hello changed locally\n' > "$files/hello-edited"
printf 'follow changed locally\n' > "$files/follow-edited"
touch "$files/empty"
hello_size=$(wc -c < "$files/hello")

await_file() {
    local deadline=$((SECONDS + 8))
    until [[ -f $1 ]]; do
        if ! kill -0 "$peer" 2>/dev/null || (( SECONDS >= deadline )); then
            printf 'TFTP peer did not create %s\n' "$1" >&2
            return 1
        fi
        sleep 0.05
    done
}

"$build/tftp-peer" "$files" &
peer=$!
await_file "$files/port"
read -r port < "$files/port"
server=10.0.2.2:$port

check_command() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

cancel_download() {
    rm -f -- "$files/cancel.ready"
    printf 'tftp get %s cancel %s\r' "$server" "$1" >&"$serial_write"
    await_file "$files/cancel.ready"
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
}

check_limit_unchanged() {
    check_command "tftp put $server /ram/limit limit-back" 'TFTP sent 3980 bytes\.'
    cmp "$files/limit" "$files/limit-back"
}

check_tftp() {
    local hello=$'Hello, world!\r?\nProgram exited with status 0'
    expect_serial 'baremetal> '
    check_command 'net static 10.0.2.15/24 10.0.2.2' 'IPv4: static'
    check_command 'cat /ram/hello' 'No RAM filesystem loaded\.'
    check_command "tftp get $server hello /ram/hello" "TFTP received $hello_size bytes\."
    check_command '/ram/hello' "$hello"
    check_command 'cd /ram' $'\r?\n'
    check_command './hello' "$hello"
    check_command "tftp put $server /ram/hello hello-back" "TFTP sent $hello_size bytes\."
    cmp "$files/hello" "$files/hello-back"

    check_command "tftp get $server follow /ram/follow" 'TFTP received 1024 bytes\.'
    check_command 'echo hello changed locally > /ram/hello' $'\r?\n'
    check_command 'echo follow changed locally > /ram/follow' $'\r?\n'
    check_command "tftp put $server /ram/hello hello-edited-back" 'TFTP sent 22 bytes\.'
    cmp "$files/hello-edited" "$files/hello-edited-back"
    check_command "tftp put $server /ram/follow follow-edited-back" 'TFTP sent 23 bytes\.'
    cmp "$files/follow-edited" "$files/follow-edited-back"

    check_command 'tftp get 10.0.2.2 hello /ram/default-port' "TFTP received $hello_size bytes\."
    check_command '/ram/default-port' "$hello"

    check_command "tftp get $server limit /ram/limit" 'TFTP received 3980 bytes\.'
    check_limit_unchanged
    check_command "tftp get $server multipage /ram/other" 'TFTP received 16385 bytes\.'
    check_command "tftp put $server /ram/other multipage-back" 'TFTP sent 16385 bytes\.'
    cmp "$files/multipage" "$files/multipage-back"
    check_command "tftp get $server missing /ram/missing" 'TFTP server error: File not found\?'

    cancel_download /ram/limit
    check_limit_unchanged
    cancel_download /ram/partial
    check_command 'cat /ram/partial' 'File not found\.'
    check_command "tftp get $server timeout /ram/limit" 'TFTP transfer timed out\.'
    check_limit_unchanged
    check_command "tftp get $server timeout /ram/partial" 'TFTP transfer timed out\.'
    check_command 'cat /ram/partial' 'File not found\.'

    check_command "tftp get $server \"test data\" \"/ram/local file\"" 'TFTP received 1024 bytes\.'
    check_command "tftp put $server \"/ram/local file\" \"ram back\"" 'TFTP sent 1024 bytes\.'
    cmp "$files/test data" "$files/ram back"
    check_command "tftp get $server empty \"/ram/local file\"" 'TFTP received 0 bytes\.'
    check_command "tftp put $server \"/ram/local file\" \"ram back\"" 'TFTP sent 0 bytes\.'
    cmp "$files/empty" "$files/ram back"
    check_command "tftp get $server empty /ram/empty" 'TFTP received 0 bytes\.'
    check_command "tftp put $server /ram/empty empty-back" 'TFTP sent 0 bytes\.'
    cmp "$files/empty" "$files/empty-back"
    printf 'reboot\r' >&"$serial_write"
    expect_serial 'Bare Metal OS'
    expect_serial 'baremetal> '
    check_command 'cat /ram/hello' 'No RAM filesystem loaded\.'
}

check_low_memory() {
    expect_serial 'baremetal> '
    check_command 'net static 10.0.2.15/24 10.0.2.2' 'IPv4: static'
    check_command "tftp get $server empty /ram/first" 'TFTP received 0 bytes\.'
    check_command 'mem' '7 managed, 7 used, 0 free'
    check_command "tftp get $server no-space /ram/second" 'No free pages for a RAM file\.'
    await_file "$files/error-received"
    check_command 'cat /ram/second' 'File not found\.'
    check_command "tftp get $server \"test data\" /ram/first" 'TFTP received 1024 bytes\.'
    check_command "tftp put $server /ram/first ram-back" 'TFTP sent 1024 bytes\.'
    cmp "$files/test data" "$files/ram-back"
}

make_test_disk() {
    truncate -s 40M "$files/fat"
    mkfs.fat -F 32 -s 1 "$files/fat" >/dev/null
    truncate -s 8M "$files/ext"
    mke2fs -q -F -t ext2 -b 1024 -I 256 "$files/ext"
}

make_partitioned_disk() {
    local ext_size=${1:-8}
    truncate -s "$((44 + ext_size))M" "$files/disk"
    sgdisk -n 1:2048:+40M -n 2:86016:+"$ext_size"M "$files/disk" >/dev/null
    dd if="$files/fat" of="$files/disk" bs=1M seek=1 conv=sparse,notrunc status=none
    dd if="$files/ext" of="$files/disk" bs=1M seek=42 conv=sparse,notrunc status=none
}

check_disk_images() {
    local ext_size=${1:-8}
    dd if="$files/disk" of="$files/fat-check" bs=1M skip=1 count=40 conv=sparse status=none
    dd if="$files/disk" of="$files/ext-check" bs=1M skip=42 count="$ext_size" conv=sparse status=none
    fsck.fat -n "$files/fat-check"
    e2fsck -fn "$files/ext-check"
}

open_test_disks() {
    expect_serial 'baremetal> '
    check_command 'net static 10.0.2.15/24 10.0.2.2' 'IPv4: static'
    check_command 'mount disk0p1 /fat' 'FAT32 mounted'
    check_command 'mount disk0p2 /ext' 'Ext2 mounted read-write'
}

check_disk_copy() {
    local path=$1 count=$2 expected=$3
    check_command "tftp put $server \"$path\" disk-back" "TFTP sent $count bytes\."
    cmp "$files/$expected" "$files/disk-back"
}

check_disk_tftp() {
    open_test_disks
    check_command 'mkdir /fat/NEST' $'\r?\n'
    check_command 'mkdir /ext/nest' $'\r?\n'
    check_command "tftp get $server hello /fat/NEST/FILE.BIN" "TFTP received $hello_size bytes\."
    check_command 'cd /ext/nest' $'\r?\n'
    check_command "tftp get $server follow \"local file\"" 'TFTP received 1024 bytes\.'
    check_disk_copy '/fat/NEST/FILE.BIN' "$hello_size" hello
    check_disk_copy 'local file' 1024 follow
    check_command 'echo hello changed locally > /fat/NEST/FILE.BIN' $'\r?\n'
    check_command 'echo follow changed locally > "/ext/nest/local file"' $'\r?\n'
    check_command "tftp put $server /fat/NEST/FILE.BIN hello-edited-back" 'TFTP sent 22 bytes\.'
    cmp "$files/hello-edited" "$files/hello-edited-back"
    check_command "tftp put $server \"local file\" follow-edited-back" 'TFTP sent 23 bytes\.'
    cmp "$files/follow-edited" "$files/follow-edited-back"
    check_command 'cd /' $'\r?\n'
    check_command 'ln "/ext/nest/local file" /ext/alias' $'\r?\n'

    local path empty
    for path in /fat/NEST/FILE.BIN '/ext/nest/local file'; do
        check_command "tftp get $server disk-large \"$path\"" 'TFTP received 163840 bytes\.'
        check_disk_copy "$path" 163840 disk-large
        cancel_download "\"$path\""
        check_disk_copy "$path" 163840 disk-large
        check_command "tftp get $server timeout \"$path\"" 'TFTP transfer timed out\.'
        check_disk_copy "$path" 163840 disk-large
        empty=${path%/*}/EMPTY
        check_command "tftp get $server empty $empty" 'TFTP received 0 bytes\.'
        check_disk_copy "$empty" 0 empty
    done
    check_disk_copy '/ext/alias' 163840 disk-large
    cancel_download /fat/PARTIAL
    check_command 'cat /fat/PARTIAL' 'Disk file not found'
    cancel_download /ext/partial
    check_command 'cat /ext/partial' 'Ext2 entry not found'

    check_command 'umount /fat' 'FAT32 unmounted'
    check_command 'umount /ext' 'Ext2 unmounted'
    check_command 'mount -o ro disk0p1 /fat' 'FAT32 mounted read-only'
    check_command 'mount -o ro disk0p2 /ext' 'Ext2 mounted read-only'
    check_disk_copy '/fat/NEST/FILE.BIN' 163840 disk-large
    check_disk_copy '/ext/nest/local file' 163840 disk-large
    check_command "tftp get $server empty /fat/RO" 'FAT32 is read-only'
    check_command "tftp get $server empty /ext/ro" 'Ext2 is read-only'
    check_command 'umount /fat' 'FAT32 unmounted'
    check_command 'umount /ext' 'Ext2 unmounted'
}

check_disk_low_memory() {
    open_test_disks
    check_command 'mem' '4 KiB pages: 32 managed'
    local path
    for path in /fat/LARGE.BIN /ext/large.bin; do
        check_command "tftp get $server disk-large $path" 'TFTP received 163840 bytes\.'
        check_disk_copy "$path" 163840 disk-large
    done
    check_command 'umount /fat' 'FAT32 unmounted'
    check_command 'umount /ext' 'Ext2 unmounted'
}

fill_test_disks() {
    local fat_free ext_free
    fat_free=$(mdir -i "$files/fat" :: | awk '/bytes free/ { gsub(/[^0-9]/, ""); print }')
    truncate -s "$((fat_free - 32768))" "$files/fat-fill"
    mcopy -i "$files/fat" "$files/fat-fill" ::FILL.BIN
    ext_free=$(dumpe2fs -h "$files/ext" 2>/dev/null | awk '/^Free blocks:/ { print $3 }')
    dd if=/dev/urandom of="$files/ext-fill" bs=1024 count="$((ext_free - 64))" status=none
    debugfs -w -R "write $files/ext-fill /fill.bin" "$files/ext" >/dev/null 2>&1
    ext_free=$(dumpe2fs -h "$files/ext" 2>/dev/null | awk '/^Free blocks:/ { print $3 }')
    (( ext_free > 0 && ext_free <= 64 ))
}

check_disk_full() {
    open_test_disks
    local path
    for path in /fat/KEEP.BIN /ext/keep.bin; do
        check_command "tftp get $server \"test data\" $path" 'TFTP received 1024 bytes\.'
        rm -f -- "$files/error-received"
        check_command "tftp get $server disk-full $path" 'FAT32 volume is full|Ext2 has no free inode or data blocks'
        await_file "$files/error-received"
        check_disk_copy "$path" 1024 'test data'
    done
    check_command 'umount /fat' 'FAT32 unmounted'
    check_command 'umount /ext' 'Ext2 unmounted'
}

check_disk_fault() {
    open_test_disks
    check_command "tftp get $server disk-fault /ext/fault.bin" 'Test: ext2 I/O error'
    await_file "$files/error-received"
    check_command 'cat /ext/fault.bin' 'original content'
    check_command "tftp get $server empty /ext/new.bin" 'Ext2 writes are blocked'
    check_command 'umount /ext' 'Ext2 unmounted dirty'
}

ext_free_blocks() {
    dumpe2fs -h "$files/ext" 2>/dev/null | awk '/^Free blocks:/ { print $3 }'
}

prepare_ext2_last_block() {
    truncate -s 9M "$files/ext"
    mke2fs -q -F -t ext2 -b 1024 -I 256 "$files/ext" 8193
    debugfs -w -R "write $files/hello /replace.bin" "$files/ext" >/dev/null 2>&1
    local free
    free=$(ext_free_blocks)
    dd if=/dev/urandom of="$files/ext-fill" bs=1024 count="$((free - 48))" status=none
    debugfs -w -R "write $files/ext-fill /fill.bin" "$files/ext" >/dev/null 2>&1
    local index=0
    while free=$(ext_free_blocks) && (( free > 1 && index < 48 )); do
        debugfs -w -R "write $files/hello /pad$index" "$files/ext" >/dev/null 2>&1
        ((index += 1))
    done
    [[ $free == 1 ]]
    debugfs -R 'testb 8192' "$files/ext" 2>/dev/null | grep -q 'not in use'
    e2fsck -fn "$files/ext"
}

check_ext2_last_block() {
    open_test_disks
    check_command "tftp get $server \"test data\" /ext/replace.bin" 'TFTP received 1024 bytes\.'
    check_disk_copy /ext/replace.bin 1024 'test data'
    check_command 'umount /ext' 'Ext2 unmounted'
}

check_server_abort() {
    open_test_disks
    check_command 'echo original > /ext/keep' $'\r?\n'
    check_command "tftp get $server abort-download /ext/keep" 'TFTP server error: server aborted'
    await_file "$files/abort-download.checked"
    check_command 'cat /ext/keep' $'\r?\noriginal\r?\n'
    check_command "tftp put $server /ext/keep abort-upload" 'TFTP server error: server aborted'
    await_file "$files/abort-upload.checked"
    check_command 'umount /ext' 'Ext2 unmounted'
}

network_args=(-machine pc -netdev "user,id=tftp,tftp=$files" -device "$nic,netdev=tftp")
disk_args=(-drive "file=$files/disk,format=raw,if=ide,cache=writeback")
if [[ $mode == low-memory ]]; then
    run_guest 'TFTP with no free RAM pages' 1 64M check_low_memory \
        "${network_args[@]}" -kernel "$build/smp-fixture-tftp_low_memory.elf"
elif [[ $mode == disk* ]]; then
    dd if=/dev/urandom of="$files/disk-large" bs=4096 count=40 status=none
    make_test_disk
    kernel="$build/baremetal-os.elf"
    check=check_disk_tftp
    ext_size=8
    case $mode in
        disk-low-memory)
            kernel="$build/smp-fixture-tftp_disk_memory.elf"
            check=check_disk_low_memory
            ;;
        disk-full)
            cp "$files/disk-large" "$files/disk-full"
            fill_test_disks
            check=check_disk_full
            ;;
        disk-fault)
            printf 'original content\n' > "$files/fault-original"
            debugfs -w -R "write $files/fault-original /fault.bin" "$files/ext" >/dev/null 2>&1
            kernel="$build/ext2-fixture-STREAM_FLUSH.elf"
            check=check_disk_fault
            ;;
        disk-last-block)
            prepare_ext2_last_block
            ext_size=9
            check=check_ext2_last_block
            ;;
        disk-server-abort)
            kernel="$build/tftp-abort-fixture.elf"
            check=check_server_abort
            ;;
    esac
    make_partitioned_disk "$ext_size"
    run_guest "TFTP $mode on FAT32 and ext2 over $nic" 1 64M "$check" \
        "${network_args[@]}" -kernel "$kernel" "${disk_args[@]}"
    if [[ $mode != disk-fault ]]; then
        check_disk_images "$ext_size"
    fi
else
    run_guest "TFTP over $nic" 1 64M check_tftp \
        "${network_args[@]}" -kernel "$build/baremetal-os.elf"
fi
