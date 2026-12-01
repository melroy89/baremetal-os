#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh

send() {
    printf '%s\r' "$1" >&"$serial_write"
}

output_line() {
    expect_serial $'(^|\n)'"$1"$'\r?\n'
}

ready() {
    expect_serial 'baremetal> '
}

console_check() {
    send "$1"
    output_line "$2"
    ready
}

recover() {
    console_check 'echo INTERACTIVE-OK' 'INTERACTIVE-OK'
    console_check 'source /ram/recover.sh' 'SOURCE-RECOVERED'
}

assert_skipped() {
    local marker=$'\nUNEXPECTED\r?\n'
    [[ ! ${transcript:$1} =~ $marker ]]
}

rejected() {
    local start=${#transcript}
    console_check "source $1" "$2"
    assert_skipped "$start"
    recover
}

mount_disks() {
    send 'mount disk0p1 /fat'
    expect_serial 'FAT32 mounted'
    ready
    send 'mount disk0p2 /ext'
    expect_serial 'Ext2 mounted'
    ready
}

check_source() {
    check_no_startup
    mount_disks
    console_check 'source' 'Usage: source PATH'
    console_check 'source /ram/recover.sh extra' 'Usage: source PATH'
    rejected /ram/missing.sh 'source: cannot open file\.'
    rejected /ext 'source: cannot open file\.'

    send 'source "/ram/setup #1.sh"'
    output_line 'RAM # literal'
    output_line 'Hello, world!'
    output_line '1'
    expect_serial 'Unknown command'
    output_line 'source: nested calls are not supported\.'
    output_line 'FAT relative path'
    ready
    console_check 'pwd' '/fat'
    console_check 'source FATSETUP.SH' 'FAT SOURCE'

    send 'source "/ext/setup #2.sh"'
    expect_serial 'Ext2 unmounted'
    output_line 'EXT2 AFTER UNMOUNT'
    ready
    send 'mount disk0p2 /ext'
    expect_serial 'Ext2 mounted'
    ready

    send 'source /ram/empty.sh'
    ready
    printf 'source /ram/reco\t\r' >&"$serial_write"
    output_line 'SOURCE-RECOVERED'
    ready
    console_check 'source /ram/max-command.sh' 'COMMAND-LIMIT'
    console_check 'source /ram/max-comment.sh' 'COMMENT-LIMIT'
    console_check 'source /ram/max-space.sh' 'SPACE-LIMIT'
    console_check 'source /ext/max-size.sh' 'FILE-LIMIT'
    rejected /ext/too-large.sh 'source: file exceeds 16 KiB\.'
    rejected /ram/long-command.sh 'source: line 2: line exceeds 1023 bytes\.'
    rejected /ram/long-comment.sh 'source: line 2: line exceeds 1023 bytes\.'
    rejected /ram/long-space.sh 'source: line 2: line exceeds 1023 bytes\.'
    rejected /ram/bare-cr.sh 'source: line 3: bare CR\.'
    rejected /ram/eof-cr.sh 'source: line 2: bare CR\.'
    rejected /ram/chunk-crlf.sh 'source: line 3: embedded NUL\.'

    local start=${#transcript}
    send 'source /ram/spin.sh'
    output_line 'Spinning'
    printf '\003' >&"$serial_write"
    output_line 'source: interrupted\.'
    ready
    assert_skipped "$start"
    recover
}

check_no_startup() {
    expect_serial $'Type help for commands\.\r?\nbaremetal> '
}

check_startup() {
    ready
    [[ $transcript == *'Ext2 mounted'* ]]
    console_check pwd '/data'
    console_check 'wc -l marker' '1 marker'
}

check_invalid_startup() {
    ready
    [[ $transcript == *'source: line 2: bare CR.'* ]]
    assert_skipped 0
    console_check 'echo INTERACTIVE-OK' 'INTERACTIVE-OK'
}

check_interrupted_startup() {
    output_line 'Test source awaiting Ctrl\+C\.'
    printf '\003' >&"$serial_write"
    output_line 'source: interrupted\.'
    ready
    assert_skipped 0
    console_check 'echo INTERACTIVE-OK' 'INTERACTIVE-OK'
}

check_faults() {
    ready
    mount_disks
    rejected /ext/read-fault.sh 'source: cannot read file\.'
    local start=${#transcript}
    send 'source /ram/nested.sh'
    output_line 'source: nested calls are not supported\.'
    output_line 'Test source awaiting Ctrl\+C\.'
    printf '\003' >&"$serial_write"
    output_line 'source: interrupted\.'
    ready
    assert_skipped "$start"
    recover

    send 'cd /ext'
    ready
    start=${#transcript}
    send 'source /ram/between.sh'
    output_line '/ext'
    output_line 'Test source awaiting Ctrl\+C\.'
    printf '\003' >&"$serial_write"
    output_line 'source: interrupted\.'
    ready
    assert_skipped "$start"
    recover
}

check_background_jobs() {
    local start
    ready
    start=${#transcript}
    send 'source /ram/jobs.sh'
    ready
    local output=${transcript:start}
    [[ $output != *'All job slots are in use'* ]]
    [[ $(printf '%s' "$output" | grep -c '^Started job ') == 10 ]]
    [[ $output =~ Done\ job\ [0-9]+\ /ram/hello\ \|\ CPUs\ used:\ 1 ]]
}

repeat_byte() {
    head -c "$1" /dev/zero | tr '\000' "$2"
}

files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
build_dir=$1
mkdir "$files/ram" "$files/extroot"
cp "$build_dir/hello" "$files/ram/hello"
cp "$build_dir/user-fixture-spin" "$files/ram/spin"
printf 'echo SOURCE-RECOVERED\n' > "$files/ram/recover.sh"
printf '%s\n' 'source "broken' 'echo UNEXPECTED' > "$files/ram/nested.sh"
printf 'pwd\necho UNEXPECTED\n' > "$files/ram/between.sh"
printf '/ram/spin\necho UNEXPECTED\n' > "$files/ram/spin.sh"
{ printf '/ram/hello &\n%.0s' {1..10}; printf 'jobs\n'; } > "$files/ram/jobs.sh"
touch "$files/ram/empty.sh"
printf '%s\r\n' '  # setup' $'\t ' $'\techo RAM # literal' '/ram/hello' \
    '/ram/hello | wc -l' 'unknown-source-command' 'source "broken' 'cd /fat' > "$files/ram/setup #1.sh"
printf 'cat TEXT.TXT' >> "$files/ram/setup #1.sh"

command_limit='echo COMMAND-LIMIT'
{ printf '%s' "$command_limit"; repeat_byte "$((1023 - ${#command_limit}))" ' '; } > "$files/ram/max-command.sh"
{ printf '#'; repeat_byte 1022 x; printf '\necho COMMENT-LIMIT'; } > "$files/ram/max-comment.sh"
{ repeat_byte 1023 ' '; printf '\necho SPACE-LIMIT'; } > "$files/ram/max-space.sh"
for prefix in command comment space; do
    {
        printf 'echo UNEXPECTED\n'
        case $prefix in
            command) printf 'echo '; repeat_byte 1019 x ;;
            comment) printf '#'; repeat_byte 1023 x ;;
            space) repeat_byte 1024 ' ' ;;
        esac
    } > "$files/ram/long-$prefix.sh"
done
printf 'echo UNEXPECTED\r\n# comment\necho bare\rCR' > "$files/ram/bare-cr.sh"
printf 'echo UNEXPECTED\necho bare CR\r' > "$files/ram/eof-cr.sh"
{
    printf 'echo UNEXPECTED\n#'
    repeat_byte 494 x
    printf '\r\necho invalid\000byte\n'
} > "$files/ram/chunk-crlf.sh"

limit_line='echo FILE-LIMIT'
printf '%s\n' "$limit_line" > "$files/extroot/max-size.sh"
repeat_byte "$((16383 - ${#limit_line}))" '\n' >> "$files/extroot/max-size.sh"
printf 'echo UNEXPECTED\n' > "$files/extroot/too-large.sh"
repeat_byte 16369 '\n' >> "$files/extroot/too-large.sh"
printf 'umount /ext\necho EXT2 AFTER UNMOUNT' > "$files/extroot/setup #2.sh"
{ printf '# fault!\necho UNEXPECTED\n'; repeat_byte 600 '\n'; } > "$files/extroot/read-fault.sh"
(cd "$files/ram" && tar --format=ustar -cf "$files/ram.tar" *)

truncate -s 40M "$files/fat"
mkfs.fat -F 32 "$files/fat" >/dev/null
printf 'FAT relative path\n' > "$files/text.txt"
printf 'echo FAT SOURCE\n' > "$files/fatsetup.sh"
mcopy -i "$files/fat" "$files/text.txt" "$files/fatsetup.sh" ::
truncate -s 16M "$files/ext"
mke2fs -q -F -t ext2 -b 4096 -d "$files/extroot" "$files/ext"
truncate -s 60M "$files/disk"
sgdisk -n 1:2048:+40M -n 2:86016:+16M "$files/disk" >/dev/null
dd if="$files/fat" of="$files/disk" bs=1M seek=1 conv=sparse,notrunc status=none
dd if="$files/ext" of="$files/disk" bs=1M seek=42 conv=sparse,notrunc status=none
disk=(-drive "file=$files/disk,if=ide,format=raw,snapshot=on")
devices=(-initrd "$files/ram.tar" "${disk[@]}")
run_guest 'source files and shell execution' 1 64M check_source \
    -kernel "$build_dir/baremetal-os.elf" "${devices[@]}"
run_guest 'source services background jobs on one CPU' 1 64M check_background_jobs \
    -kernel "$build_dir/baremetal-os.elf" -initrd "$files/ram.tar"
run_guest 'source read failure and cancellation boundaries' 1 64M check_faults \
    -kernel "$build_dir/source-fixture.elf" "${devices[@]}"

run_guest 'No startup archive' 1 64M check_no_startup -kernel "$build_dir/baremetal-os.elf"
startup_archive() {
    tar --format=ustar -cf "$files/startup.tar" -C "$files" startup.sh
}
printf '%s\n' 'mount disk0p2 /data' 'cd /data' 'echo boot >> marker' > "$files/startup.sh"
startup_archive
run_guest 'Mount and change directory at startup' 1 64M check_startup \
    -kernel "$build_dir/baremetal-os.elf" -initrd "$files/startup.tar" "${disk[@]}"
printf 'echo UNEXPECTED\necho bare\rCR' > "$files/startup.sh"
startup_archive
run_guest 'Invalid startup script' 1 64M check_invalid_startup \
    -kernel "$build_dir/baremetal-os.elf" -initrd "$files/startup.tar"
cp "$files/ram/nested.sh" "$files/startup.sh"
startup_archive
run_guest 'Interrupt startup script' 1 64M check_interrupted_startup \
    -kernel "$build_dir/source-fixture.elf" -initrd "$files/startup.tar"
