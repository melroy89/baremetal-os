#!/usr/bin/env bash
set -euo pipefail
source tests/qemu_serial.sh
build=$(realpath "$1")
files=$(mktemp -d)
trap 'rm -rf "$files"' EXIT
firmware=${OVMF_FIRMWARE:-/usr/share/ovmf/OVMF.fd}
check_native() {
    expect_serial 'baremetal> '
    printf 'info\rcpu ping\rclock\recho native-ok > /ram/native\rcat /ram/native\r' >&"$serial_write"
    expect_serial 'CPUs started: 4/4'
    expect_serial 'Secondary CPUs replied: 3/3'
    expect_serial 'TSC: '
    expect_serial 'native-ok'
    expect_serial 'baremetal> '
    printf 'rm /ram/native\r' >&"$serial_write"
    expect_serial 'baremetal> '
    printf 'mem\r' >&"$serial_write"
    expect_serial '4 KiB pages: [1-9][0-9]* managed'
    expect_serial 'baremetal> '
}
check_archive() {
    expect_serial 'baremetal> '
    printf 'cat /ram/greeting.txt\r/ram/hello\r' >&"$serial_write"
    expect_serial 'native-archive-ok'
    expect_serial 'Hello, world!'
    expect_serial 'baremetal> '
}
check_rejected() {
    expect_serial 'UEFI loader error: '
    expect_serial "$reject_reason"
}
check_fallback() {
    check_rejected
    expect_serial 'UEFI: leaving firmware and entering kernel'
    expect_serial 'baremetal> '
}
ram_sizes=(128M)
if [[ ${2:-} == highmem ]]; then
    ram_sizes=(4G 16G)
fi
for test_ram in "${ram_sizes[@]}"; do
    run_guest "Native UEFI ($test_ram)" 4 "$test_ram" check_native \
        -bios "$firmware" -snapshot -drive "format=raw,file=$build/baremetal-os-uefi.img"
done
mkdir "$files/archive"
printf 'native-archive-ok\n' > "$files/archive/greeting.txt"
cp "$build/hello" "$files/archive/hello"
tar --format=ustar -cf "$files/ramfs.tar" -C "$files/archive" greeting.txt hello
bash tools/mkuefi.sh "$files/archive.img" "$build/baremetal-os.elf64" "$build/BOOTX64.EFI" "$files/ramfs.tar"
run_guest 'Native UEFI RAM archive' 4 128M check_archive \
    -bios "$firmware" -snapshot -drive "format=raw,file=$files/archive.img"
for test_case in missing truncated machine phoff extent handoff; do
    cp --reflink=auto "$build/baremetal-os-uefi.img" "$files/reject.img"
    cp "$build/baremetal-os.elf64" "$files/kernel"
    reject_reason='invalid kernel ELF64'
    case "$test_case" in
        missing)
            mdel -i "$files/reject.img@@1048576" ::/BOOT/KERNEL.ELF
            reject_reason='BOOT/KERNEL.ELF not found' ;;
        truncated) truncate -s 8 "$files/kernel" ;;
        machine) printf '\000\000' | dd of="$files/kernel" bs=1 seek=18 conv=notrunc status=none ;;
        phoff) printf '\377\377\377\377\377\377\377\377' | dd of="$files/kernel" bs=1 seek=32 conv=notrunc status=none ;;
        extent)
            phoff=$(od -An -j32 -N8 -tu8 "$files/kernel")
            printf '\377\377\377\377\377\377\377\377' | dd of="$files/kernel" bs=1 seek=$((phoff + 32)) conv=notrunc status=none ;;
        handoff)
            offset=$(LC_ALL=C grep -oba 'BOSUEFI1' "$files/kernel" | cut -d: -f1)
            printf '\002\000\000\000' | dd of="$files/kernel" bs=1 seek=$((offset + 16)) conv=notrunc status=none
            reject_reason='kernel has no valid native UEFI entry' ;;
    esac
    if [[ $test_case != missing ]]; then
        mcopy -o -i "$files/reject.img@@1048576" "$files/kernel" ::/BOOT/KERNEL.ELF
    fi
    if [[ $test_case == handoff ]]; then
        # A late rejection must release the fixed kernel span before OVMF retries.
        run_guest 'Native UEFI fallback after invalid handoff' 1 128M check_fallback \
            -bios "$firmware" -snapshot \
            -drive "format=raw,file=$files/reject.img,if=none,id=bad" -device virtio-blk-pci,drive=bad,bootindex=1 \
            -drive "format=raw,file=$build/baremetal-os-uefi.img,if=none,id=good" -device virtio-blk-pci,drive=good,bootindex=2
        continue
    fi
    QEMU_TEST_POWER_CUT=1 run_guest "Native UEFI rejects $test_case kernel" 1 128M check_rejected \
        -bios "$firmware" -snapshot -drive "format=raw,file=$files/reject.img"
done
