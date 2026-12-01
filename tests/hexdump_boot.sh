#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh
source tests/vfs_cases.sh

build=$1
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT

check_app() {
    local command=$1 status=$2 expected=$3 start actual
    printf '%s\r' "$command" >&"$serial_write"
    expect_serial $'\r?\n'
    start=${#transcript}
    expect_serial 'baremetal> '
    actual=${transcript:start}
    actual=${actual//$'\r'/}
    if [[ -n $expected ]]; then
        expected+=$'\n'
    fi
    expected+="Program exited with status $status"$'\nbaremetal> '
    if [[ $actual != "$expected" ]]; then
        printf '%s\nExpected: %q\nActual:   %q\n' "$command" "$expected" "$actual" >&2
        return 1
    fi
}

check_command() {
    printf '%s\r' "$1" >&"$serial_write"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

row() {
    printf '%016x  %-39s  |%s|\n' "$1" "$2" "$3"
}

check_hexdump() {
    local binary first_byte fat_range sparse_range default_range offset memory help_start
    local zero_hex='0000 0000 0000 0000 0000 0000 0000 0000'
    local dots='................'
    binary=$(row 0 '0001 415a 207e 7f80 ff0a 3031 3233 3435' '..AZ ~....012345'
             row 16 '3637' '67')
    first_byte=$(row 0 '00' '.')
    fat_range=$(row 510 '1011 1213 0000 0000 0000 0000 0000 0000' "$dots"
                for ((offset = 526; offset < 1022; offset += 16)); do
                    row "$offset" "$zero_hex" "$dots"
                done
                row 1022 '4142 4344' 'ABCD')
    sparse_range=$(row 4294967296 "$zero_hex" "$dots"
                   row 4294967312 '5a' 'Z')
    default_range=$(for ((offset = 0; offset < 256; offset += 16)); do
                        row "$offset" "$zero_hex" "$dots"
                    done)

    expect_serial 'baremetal> '
    help_start=${#transcript}
    check_command 'help' 'wc[ ]+Count lines, words and bytes'
    if [[ ${transcript:help_start} =~ (^|[^[:alnum:]_])(hello|hexdump|mandelbrot)([^[:alnum:]_]|$) ]]; then
        printf 'Guest help lists optional app %s\n' "${BASH_REMATCH[2]}" >&2
        return 1
    fi
    check_app '/ram/hexdump "/ram/sample file.bin"' 0 "$binary"
    check_app '"/ram/hex dump" "/ram/sample file.bin" -n 0x1' 0 "$first_byte"
    check_app '/ram/hexdump -s 0x10 "/ram/sample file.bin" -n 64' 0 "$(row 16 '3637' '67')"
    check_app '/ram/hexdump -s 18 "/ram/sample file.bin"' 0 ''
    check_app '/ram/hexdump /ram/empty' 0 ''
    check_app '/ram/hexdump -s 19 "/ram/sample file.bin"' 1 'Offset is past the end of the file.'
    check_app '/ram/hexdump -s 18446744073709551616 /ram/empty' 1 'Offset must be an unsigned 64-bit number.'
    check_app '/ram/hexdump -s 0x /ram/empty' 1 'Offset must be an unsigned 64-bit number.'
    check_app '/ram/hexdump -n 4097 /ram/empty' 1 'Length must be a number from 1 to 4096.'
    check_app '/ram/hexdump -n 0 /ram/empty' 1 'Length must be a number from 1 to 4096.'
    check_app '/ram/hexdump /ram/missing' 1 'Could not open the file for reading.'
    check_app '/ram/hexdump -n 1 /ram' 1 'Could not open the file for reading.'
    check_app '/ram/hexdump' 1 'Usage: hexdump [-s OFFSET] [-n LENGTH] [--] PATH'
    check_command '/ram/hexdump --help' 'Show 256 bytes by default'
    check_app '/ram/hexdump /ram/zeros' 0 "$default_range"
    check_command 'cd /ram' $'cd /ram\r?\n'
    check_app './hexdump -n 1 -- -sample' 0 "$first_byte"
    check_app '/ram/two words' 0 'Hello, world!'
    check_app '/ram/file_api' 0 ''
    check_command '/ram/file_fault' 'Program fault \(CPU exception vector\) 6'
    check_app '/ram/file_api' 0 ''

    printf '/ram/file_spin\r' >&"$serial_write"
    expect_serial 'Holding a file open\.'
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
    check_app '/ram/file_api' 0 ''

    printf '/ram/hexdump -n 4096 /ram/zeros\r' >&"$serial_write"
    expect_serial '0000000000000000  0000'
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
    check_app '/ram/hexdump -n 1 /ram/zeros' 0 "$first_byte"

    check_command 'mount -o ro disk0p1 /fat' 'FAT32 mounted read-only\.'
    check_command 'mount -o ro disk0p2 /ext' 'Ext2 mounted read-only\.'
    printf 'mem\r' >&"$serial_write"
    expect_serial '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    memory=${BASH_REMATCH[0]}
    expect_serial 'baremetal> '
    check_fat_ranges "$fat_range" "$first_byte"
    check_command 'mem' "$memory"
    check_app '/ram/hexdump -s 0x100000000 -n 32 "/ext/sparse file.img"' 0 "$sparse_range"

    check_app '/ram/handles join' 0 ''
    check_fat_ranges "$fat_range" "$first_byte"
    printf '/ram/hexdump -n 1025 /fat/cycle.bin\r' >&"$serial_write"
    expect_serial 'Could not read the file\.'
    expect_serial 'Program exited with status 1'
    expect_serial 'baremetal> '
    check_command 'mem' "$memory"
}

check_fat_ranges() {
    local fat_range=$1 first_byte=$2
    check_app '/ram/hexdump -s 510 -n 516 /fat/range.bin' 0 "$fat_range"
    check_app '/ram/hexdump -n 1 /fat/tail.bin' 0 "$first_byte"
    check_command 'crc32range 0 1 /fat/tail.bin' $'D202EF8D\r?\n'
    check_app '/ram/hexdump -s 2048 /fat/tail.bin' 0 ''
    check_app '/ram/hexdump -s 2049 /fat/tail.bin' 1 'Offset is past the end of the file.'
    check_app '/ram/hexdump -s 1536 -n 1 /fat/tail.bin' 1 'Could not open the file for reading.'
    check_app '/ram/hexdump -s 1535 -n 2 /fat/tail.bin' 1 'Could not read the file.'
    check_app '/ram/hexdump -s 1024 -n 1 /fat/cycle.bin' 1 'Could not open the file for reading.'
    check_app '/ram/hexdump -s 1023 -n 2 /fat/cycle.bin' 1 'Could not read the file.'
    check_command 'cp /fat/tail.bin /ram/tail.bin' 'FAT32 check failed: FAT copies disagree\.'
}

check_disk_programs() {
    local first_byte memory job
    first_byte=$(row 0 '00' '.')
    expect_serial 'baremetal> '
    check_command 'mount -o ro disk0p1 /fat' 'FAT32 mounted read-only'
    check_command 'mount -o ro disk0p2 /ext' 'Ext2 mounted read-only'
    printf 'mem\r' >&"$serial_write"
    expect_serial '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    memory=${BASH_REMATCH[0]}
    expect_serial 'baremetal> '

    check_app '/fat/hexdump -n 1 /fat/range.bin' 0 "$first_byte"
    check_command 'cd /ext' 'cd /ext'
    check_app '"./hex dump" -n 1 ../fat/range.bin' 0 "$first_byte"
    check_app '/fat/hexdump -n 17 /fat/range.bin | ./count -l' 0 '2'
    check_command '/fat/empty' 'Program must be between 1 and 4096 bytes'
    check_command '"/ext/sparse file.img"' 'Program must be between 1 and 4096 bytes'
    check_command '/fat/cycle.bin' 'Could not read the program'
    check_command 'cd /' 'cd /'

    printf '/ext/count -c /fat/range.bin &\r' >&"$serial_write"
    expect_serial 'Started job ([0-9]+) /ext/count'
    job=${BASH_REMATCH[1]}
    expect_serial 'baremetal> '
    check_command 'umount /ext' 'Ext2 unmounted'
    check_app "fg $job" 0 '2048 /fat/range.bin'
    check_command 'mem' "$memory"
}

check_fat_one_page() {
    expect_serial 'baremetal> '
    check_command 'mount -o ro disk0p1 /fat' 'FAT32 mounted read-only\.'
    check_command 'mem' '4 KiB pages: 1 managed, 0 used, 1 free'
    check_command 'crc32range 0 1 /fat/range.bin' $'D202EF8D\r?\n'
    check_command 'mem' '4 KiB pages: 1 managed, 0 used, 1 free'
}

check_fat_two_pages() {
    expect_serial 'baremetal> '
    check_command 'mount -o ro disk0p1 /fat' 'FAT32 mounted read-only\.'
    check_command 'mem' '4 KiB pages: 2 managed, 0 used, 2 free'
    check_command 'crc32range 18874368 1 /fat/deep.bin' $'D202EF8D\r?\n'
    check_command 'mem' '4 KiB pages: 2 managed, 0 used, 2 free'
}

check_job_handles() {
    local volume part mount_message memory job=2
    expect_serial 'baremetal> '
    check_app '/ram/handles join' 0 ''
    check_app '/ram/handles cancel' 0 ''
    check_command 'mount disk0p1 /fat' 'FAT32 mounted\.'
    check_command 'mount disk0p2 /ext' 'Ext2 mounted read-write\.'

    for volume in ram fat ext; do
        check_command "echo A1 >/$volume/held.txt" 'echo A1'
        job=$((job + 1))
        check_command "/ram/handles /$volume/held.txt 1 &" "Started job $job /ram/handles"
        sleep 0.2
        check_command "echo other >/$volume/other.txt" 'echo other'
        check_app "fg $job" 0 ''

        job=$((job + 1))
        check_command "/ram/handles /$volume/held.txt - &" "Started job $job /ram/handles"
        sleep 0.2
        check_command "echo B2 >/$volume/held.txt" 'echo B2'
        check_app "fg $job" 0 ''

        check_command "echo A1 >/$volume/held.txt" 'echo A1'
        job=$((job + 1))
        check_command "/ram/handles /$volume/held.txt - &" "Started job $job /ram/handles"
        sleep 0.2
        check_command "rm /$volume/held.txt" 'rm /'
        check_command "echo B2 >/$volume/held.txt" 'echo B2'
        check_app "fg $job" 0 ''
    done

    check_command 'echo A1 >/ext/held.txt' 'Ext2 file saved\.'
    check_command 'ln /ext/held.txt /ext/alias.txt' 'ln /ext/held.txt'
    job=$((job + 1))
    check_command '/ram/handles /ext/alias.txt - &' "Started job $job /ram/handles"
    sleep 0.2
    check_command 'echo B2 >/ext/held.txt' 'Ext2 file saved\.'
    check_app "fg $job" 0 ''

    for volume in fat ext; do
        case $volume in
            fat) part=1; mount_message='FAT32 mounted\.' ;;
            ext) part=2; mount_message='Ext2 mounted read-write\.' ;;
        esac
        check_command "echo A1 >/$volume/held.txt" 'echo A1'
        job=$((job + 1))
        check_command "/ram/handles /$volume/held.txt - &" "Started job $job /ram/handles"
        sleep 0.2
        check_command "umount /$volume" '(FAT32|Ext2) unmounted\.'
        check_command "mount disk0p$part /$volume" "$mount_message"
        check_app "fg $job" 0 ''
    done

    printf 'mem\r' >&"$serial_write"
    expect_serial '4 KiB pages: [0-9]+ managed, [0-9]+ used, [0-9]+ free'
    memory=${BASH_REMATCH[0]}
    expect_serial 'baremetal> '
    check_command 'echo A1 >/fat/held.txt' 'echo A1'
    job=$((job + 1))
    check_command '/ram/handles /fat/held.txt 1 &' "Started job $job /ram/handles"
    job=$((job + 1))
    check_command '/ram/handles /fat/held.txt 1 &' "Started job $job /ram/handles"
    sleep 0.2
    check_command 'crc32range 0 1 /fat/held.txt' $'D3D99E8B\r?\n'
    check_command 'mv /fat/held.txt /fat/renamed.txt' 'mv /fat/held.txt'
    check_app "fg $((job - 1))" 0 ''
    check_app "fg $job" 0 ''

    job=$((job + 1))
    check_command '/ram/handles /fat/renamed.txt - &' "Started job $job /ram/handles"
    sleep 0.2
    check_command 'rm /fat/renamed.txt' 'rm /fat/renamed.txt'
    check_app "fg $job" 0 ''
    check_command 'echo A1 >/fat/held.txt' 'echo A1'
    check_app '/ram/handles /fat/held.txt 1!' 0 ''
    check_command 'mem' "$memory"
    check_app '/ram/handles zw' 0 ''
    check_command 'mkdir /ext/work' 'Ext2 directory created'
    check_command 'echo A >/ext/work/needle' 'Ext2 file saved'
    check_command 'cd /ext/work' 'cd /ext/work'
    job=$((job + 3))
    check_command '/ram/handles cwd &' "Started job $job /ram/handles"
    check_command 'cd /' 'cd /'
    check_command 'mv /ext/work /ext/old' 'mv /ext/work /ext/old'
    check_command 'mkdir /ext/work' 'Ext2 directory created'
    check_command 'echo B >/ext/work/needle' 'Ext2 file saved'
    check_command 'echo ready >/ram/cwd-ready' 'echo ready'
    check_app "fg $job" 0 ''
}

fat_file_cluster() {
    local image=$1 entry=$2 expected=$3
    [[ $(dd if="$image" bs=1 skip="$entry" count=11 status=none) == "$expected" ]]
    printf '%d\n' "$(( ($(od -An -tu2 -j "$((entry + 20))" -N 2 "$image") << 16) |
        $(od -An -tu2 -j "$((entry + 26))" -N 2 "$image") ))"
}

damage_fat_suffix() {
    local image=$1 fat_start fat_size root root_offset tail cycle next
    fat_start=$(( $(od -An -tu2 -j 14 -N 2 "$image") * 512 ))
    fat_size=$(( $(od -An -tu4 -j 36 -N 4 "$image") * 512 ))
    root=$(od -An -tu4 -j 44 -N 4 "$image")
    root_offset=$((fat_start + 2 * fat_size + (root - 2) * 512))

    tail=$(fat_file_cluster "$image" "$((root_offset + 32))" 'TAIL    BIN')
    for _ in 1 2 3; do
        tail=$(od -An -tu4 -j "$((fat_start + tail * 4))" -N 4 "$image")
    done
    write_image_le "$image" "$((fat_start + fat_size + tail * 4))" 0 4

    cycle=$(fat_file_cluster "$image" "$((root_offset + 64))" 'CYCLE   BIN')
    next=$(od -An -tu4 -j "$((fat_start + cycle * 4))" -N 4 "$image")
    write_image_le "$image" "$((fat_start + next * 4))" "$cycle" 4
    write_image_le "$image" "$((fat_start + fat_size + next * 4))" "$cycle" 4
}

(( $(stat -c %s "$build/hexdump") <= 3980 ))
tar -xf "$build/hexdump.tar" -C "$files"
cp "$files/hexdump" "$files/hex dump"
cp "$build/hello" "$files/two words"
cp "$build/job-handles" "$files/handles"
for fixture in file_api file_fault file_spin; do
    cp "$build/user-fixture-$fixture" "$files/$fixture"
done
printf '\x00\x01AZ \x7e\x7f\x80\xff\x0a01234567' > "$files/sample file.bin"
cp "$files/sample file.bin" "$files/-sample"
touch "$files/empty"
truncate -s 4096 "$files/zeros"
tar --format=ustar -cf "$files/programs.tar" -C "$files" -- \
    hexdump 'hex dump' 'two words' file_api file_fault file_spin handles 'sample file.bin' -sample empty zeros

truncate -s 64M "$files/fat.img"
mkfs.fat -F 32 -s 1 "$files/fat.img" >/dev/null
truncate -s 2048 "$files/range.bin"
printf '\x10\x11\x12\x13' | dd of="$files/range.bin" bs=1 seek=510 conv=notrunc status=none
printf 'ABCD' | dd of="$files/range.bin" bs=1 seek=1022 conv=notrunc status=none
mcopy -i "$files/fat.img" "$files/range.bin" ::RANGE.BIN
mcopy -i "$files/fat.img" "$files/range.bin" ::TAIL.BIN
mcopy -i "$files/fat.img" "$files/range.bin" ::CYCLE.BIN
truncate -s 19M "$files/deep.bin"
mcopy -i "$files/fat.img" "$files/deep.bin" ::DEEP.BIN
mcopy -i "$files/fat.img" "$files/hexdump" "$files/empty" ::
truncate -s 16M "$files/ext.img"
mke2fs -q -F -t ext2 -b 4096 -O none,filetype,sparse_super,large_file "$files/ext.img"
printf 'Z' | dd of="$files/sparse" bs=1 seek=4294967312 status=none
debugfs -w -R "write $files/sparse \"/sparse file.img\"" "$files/ext.img" >/dev/null 2>&1
cp "$build/wc" "$files/count"
truncate -s 4096 "$files/count"
debugfs -w -R "write $files/count /count" "$files/ext.img" >/dev/null 2>&1
debugfs -w -R "write $files/hexdump \"/hex dump\"" "$files/ext.img" >/dev/null 2>&1

truncate -s 84M "$files/disk.img"
sgdisk -n 1:2048:+64M -n 2:0:+16M "$files/disk.img" >/dev/null
dd if="$files/fat.img" of="$files/disk.img" bs=1M seek=1 conv=sparse,notrunc status=none
dd if="$files/ext.img" of="$files/disk.img" bs=1M seek=65 conv=sparse,notrunc status=none

run_guest 'Scheduled thread and file handle identity' 2 64M check_job_handles -machine pc \
    -kernel "$build/baremetal-os.elf" -initrd "$files/programs.tar" \
    -snapshot -drive "file=$files/disk.img,if=ide,format=raw"

damage_fat_suffix "$files/fat.img"
dd if="$files/fat.img" of="$files/disk.img" bs=1M seek=1 conv=sparse,notrunc status=none
disk_hash=$(sha256sum "$files/disk.img")

run_guest 'Native programs on FAT32 and ext2 without initramfs' 2 64M check_disk_programs \
    -kernel "$build/baremetal-os.elf" -drive "file=$files/disk.img,if=ide,format=raw"
run_guest 'User-mode hexdump' 1 64M check_hexdump -machine pc -kernel "$build/baremetal-os.elf" \
    -initrd "$files/programs.tar" -drive "file=$files/disk.img,if=ide,format=raw"
run_guest 'FAT32 range with one allocatable page' 1 64M check_fat_one_page -machine pc \
    -kernel "$build/smp-fixture-one_page.elf" -drive "file=$files/disk.img,if=ide,format=raw"
run_guest 'FAT32 range with two allocatable pages' 1 64M check_fat_two_pages -machine pc \
    -kernel "$build/smp-fixture-two_pages.elf" -drive "file=$files/disk.img,if=ide,format=raw"
[[ $(sha256sum "$files/disk.img") == "$disk_hash" ]]
