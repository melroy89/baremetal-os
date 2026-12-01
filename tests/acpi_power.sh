#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh

mount_writable() {
    expect_serial 'baremetal> '
    printf 'mount %s /ext\r' "${partition:-disk0p1}" >&"$serial_write"
    expect_serial 'Ext2 mounted read-write'
    expect_serial 'baremetal> '
}

expect_qmp() {
    local pattern=$1 message remaining deadline=$((SECONDS + 10))
    local error='"error"[[:space:]]*:'

    while (( (remaining = deadline - SECONDS) > 0 )) &&
        IFS= read -r -t "$remaining" -u "$qmp_read" message; do
        if [[ $message =~ $error ]]; then
            printf 'QMP command failed: %s\n' "$message" >&2
            return 1
        fi
        # QMP events can arrive before the command reply.
        if [[ $message =~ $shutdown_event ]]; then
            shutdown=$message
        fi
        if [[ $message =~ $pattern ]]; then
            return 0
        fi
    done
    printf 'QMP did not send a message matching %s\n' "$pattern" >&2
    return 1
}

request_powerdown() (
    local qmp_read qmp_write qmp_pid shutdown=
    local shutdown_event='"event"[[:space:]]*:[[:space:]]*"SHUTDOWN"'
    local guest='"guest"[[:space:]]*:[[:space:]]*true[[:space:]]*[,}]'
    local reason='"reason"[[:space:]]*:[[:space:]]*"guest-shutdown"'

    coproc QMP { exec socat - "UNIX-CONNECT:$files/qmp"; }
    qmp_pid=$!
    trap 'kill "$qmp_pid" 2>/dev/null || true; wait "$qmp_pid" 2>/dev/null || true' EXIT
    exec {qmp_read}<&"${QMP[0]}" {qmp_write}>&"${QMP[1]}"

    expect_qmp '"QMP"[[:space:]]*:'
    printf '{"execute":"qmp_capabilities"}\n' >&"$qmp_write"
    expect_qmp '"return"[[:space:]]*:'
    printf '{"execute":"system_powerdown"}\n' >&"$qmp_write"
    expect_qmp '"return"[[:space:]]*:'
    if [[ $1 == wait ]]; then
        if [[ -z $shutdown ]]; then
            expect_qmp "$shutdown_event"
        fi
        if [[ ! $shutdown =~ $guest || ! $shutdown =~ $reason ]]; then
            printf 'Expected a guest shutdown, got %s\n' "$shutdown" >&2
            return 1
        fi
    fi
)

check_shutdown() {
    mount_writable
    printf 'echo %s > /ext/sentinel\r' "$sentinel" >&"$serial_write"
    if [[ $sentinel == GATE ]]; then
        expect_serial 'Test write awaiting host power request'
    else
        expect_serial 'Ext2 file saved'
        expect_serial 'baremetal> '
    fi
    request_powerdown wait
    if [[ $sentinel == GATE ]]; then
        expect_serial 'Ext2 file saved'
    fi
    expect_serial 'Powering off'
}

check_flush_failure() {
    local start
    mount_writable
    start=${#transcript}
    if [[ ${source_powerdown:-0} == 1 ]]; then
        printf 'source /ram/power.sh\r' >&"$serial_write"
    else
        printf 'echo GATEFAIL > /ext/sentinel\r' >&"$serial_write"
    fi
    expect_serial 'Test write awaiting host power request'
    request_powerdown async
    expect_serial 'Ext2 file saved'
    expect_serial 'Test shutdown flush failed'
    expect_serial 'baremetal> '
    if [[ ${source_powerdown:-0} == 1 ]]; then
        [[ ${transcript:start} != *'UNEXPECTED AFTER POWER'* ]]
        printf 'source /ram/recover.sh\r' >&"$serial_write"
        expect_serial $'\nSOURCE RECOVERED\r?\n'
        expect_serial 'baremetal> '
    fi
    printf 'cat /ext/sentinel\r' >&"$serial_write"
    expect_serial $'\nGATEFAIL\r?\n'
    expect_serial 'baremetal> '
    printf 'umount /ext\r' >&"$serial_write"
    expect_serial 'Ext2 unmounted dirty'
    expect_serial 'baremetal> '
}

check_foreground_shutdown() {
    expect_serial 'baremetal> '
    printf '/ram/spin\r' >&"$serial_write"
    expect_serial $'Spinning\r?\n'
    request_powerdown wait
    expect_serial 'Powering off'
}

files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
build_dir=$1
truncate -s 16M "$files/ext"
mkfs.ext2 -q -F "$files/ext"
truncate -s 20M "$files/base"
sgdisk -n 1:2048:+16M "$files/base" >/dev/null
dd if="$files/ext" of="$files/base" bs=1M seek=1 conv=sparse,notrunc status=none
monitor=(-qmp "unix:$files/qmp,server=on,wait=off")
ata=(-drive "file=$files/disk,if=ide,format=raw,cache=directsync")
virtio=(-drive "file=$files/disk,if=none,id=vd,format=raw,cache=directsync"
    -device virtio-blk-pci,drive=vd,disable-legacy=on)

for machine in pc q35; do
    cp --sparse=always "$files/base" "$files/disk"
    sentinel=saved
    partition=disk0p1
    drive=("${ata[@]}")
    kernel="$build_dir/baremetal-os.elf"
    if [[ $machine == q35 ]]; then
        sentinel=GATE
        partition=disk1p1
        drive=("${virtio[@]}")
        kernel="$build_dir/acpi-power-fixture.elf"
    fi
    QEMU_TEST_EXTERNAL_SHUTDOWN=1 run_guest "$machine ACPI powerdown preserves ext2" 1 64M \
        check_shutdown -machine "$machine" -kernel "$kernel" "${drive[@]}" "${monitor[@]}"
    dd if="$files/disk" of="$files/output" bs=1M skip=1 count=16 status=none
    e2fsck -fn "$files/output"
    dumpe2fs -h "$files/output" 2>/dev/null | grep -E '^Filesystem state:[[:space:]]+clean$'
    debugfs -R 'cat /sentinel' "$files/output" 2>/dev/null | cmp - <(printf '%s\n' "$sentinel")
done

cp --sparse=always "$files/base" "$files/disk"
partition=disk0p1 run_guest 'ACPI powerdown during a write recovers from a shutdown flush failure' 1 64M check_flush_failure \
    -machine pc -kernel "$build_dir/acpi-power-fixture.elf" "${ata[@]}" "${monitor[@]}"

printf 'echo GATEFAIL > /ext/sentinel\necho UNEXPECTED AFTER POWER\n' > "$files/power.sh"
printf 'echo SOURCE RECOVERED\n' > "$files/recover.sh"
tar --format=ustar -cf "$files/power.tar" -C "$files" power.sh recover.sh
cp --sparse=always "$files/base" "$files/disk"
source_powerdown=1 partition=disk0p1 run_guest 'ACPI powerdown interrupts source and recovers after a flush failure' 1 64M \
    check_flush_failure -machine pc -kernel "$build_dir/acpi-power-fixture.elf" -initrd "$files/power.tar" \
    "${ata[@]}" "${monitor[@]}"

cp "$build_dir/user-fixture-spin" "$files/spin"
tar --format=ustar -cf "$files/spin.tar" -C "$files" spin
QEMU_TEST_EXTERNAL_SHUTDOWN=1 run_guest 'ACPI powerdown during a foreground program' 1 64M \
    check_foreground_shutdown -machine pc -kernel "$build_dir/baremetal-os.elf" \
    -initrd "$files/spin.tar" "${monitor[@]}"
