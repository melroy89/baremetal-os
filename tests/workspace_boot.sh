#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
build=${1:-build}
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT
cp "$build/"{hello,edit,hexdump,mandelbrot} "$files/"
printf 'Hello\n' > "$files/work.txt"
printf 'space name\n' > "$files/with space.txt"
printf 'pipe name\n' > "$files/with|pipe.txt"
printf 'dash name\n' > "$files/-note.txt"
printf '%017000d' 0 > "$files/large.bin"
large_crc=$(gzip -n < "$files/large.bin" | tail -c8 | od -An -N4 -tx4 | tr -d ' \n' | tr a-f A-F)
tar --format=ustar -cf "$files/apps.tar" -C "$files" -- hello edit hexdump mandelbrot work.txt large.bin 'with space.txt' 'with|pipe.txt' -note.txt
truncate -s 16M "$files/ext"
mke2fs -q -F -t ext2 "$files/ext"
truncate -s 40M "$files/fat"
mkfs.fat -F32 "$files/fat" >/dev/null
truncate -s 60M "$files/disk"
sgdisk -n 1:2048:+16M -n 2:34816:+40M "$files/disk" >/dev/null
dd if="$files/ext" of="$files/disk" bs=1M seek=1 conv=notrunc status=none
dd if="$files/fat" of="$files/disk" bs=1M seek=17 conv=notrunc status=none
cp --sparse=always "$files/disk" "$files/pristine"
check() {
    local input=$1 pattern=$2 start=${#transcript} actual
    printf '%s\r' "$input" >&"$serial_write"
    expect_serial $'\r?\n'
    start=${#transcript}
    expect_serial 'baremetal> '
    actual=${transcript:start}
    if [[ ! $actual =~ $pattern ]]; then
        printf 'Command %q returned %q; expected %q\n' "$input" "$actual" "$pattern" >&2
        return 1
    fi
}
complete() {
    printf '%s\t' "$1" >&"$serial_write"
    expect_serial "$2"
    printf '\003' >&"$serial_write"
    expect_serial 'baremetal> '
}
session() {
    expect_serial 'baremetal> '
    check 'net off' 'IPv4: off'
    check 'cd /ram' ''
    local input volume command
    for input in 'hello' './hello' '/ram/hello'; do
        check "$input" 'Hello, world!'
    done
    check './ram/hello' 'Directory not found'
    check 'cat work.txt' 'Hello'
    check 'cat ./work.txt' 'Hello'
    check 'wc -c work.txt' '6 work.txt'
    check 'hexdump work.txt' '4865 6c6c 6f0a'
    check 'crc32 ./work.txt' '31963516'
    check 'crc32 work.txt | wc -l' $'1\r?\n'
    check 'echo "Hello" | wc' $'1 1 6\r?\n'
    check 'echo "Hello" "again"' 'Hello again'
    check 'echo "a|b"' 'a\|b'
    check 'cat work.txt | wc -c' $'6\r?\n'
    check 'cat work.txt | crc32' '31963516'
    check 'cat large.bin | crc32' "$large_crc"
    check 'cat large.bin | wc -c' $'17000\r?\n'
    check 'echo "Hello" | cat' $'Hello\r?\n'
    check 'net send 52:54:00:ab:cd:ef 88B5 ./work.txt' 'Sent 60 bytes'
    check 'echo "Hello" | hexdump' '4865 6c6c 6f0a'
    check 'echo "Hello" | hexdump -s 1 -n 2' '656c'
    check 'echo "Hello" | hexdump -s 99' 'Offset is past'
    check 'cat work.txt > copy.txt' 'Program exited with status 0'
    check 'cat copy.txt' 'Hello'
    check 'echo "again" >> copy.txt' ''
    check 'wc -l copy.txt' '2 copy.txt'
    check 'cat "with space.txt"' 'space name'
    check 'cat "with|pipe.txt"' 'pipe name'
    check 'touch "new file.txt"' ''
    check 'rm "new file.txt"' ''
    check 'cat work.txt extra' 'Expected one path'
    for input in 'cat work.txt' 'cat "with space.txt"' 'hello' '/ram/hello' 'cat missing'; do
        check "time $input" 'Elapsed: [0-9]+\.[0-9]{3} ms'
    done
    for input in 'time' 'time time hello' 'time source work.txt' 'time fg 1' 'time halt' 'time reboot' 'time hello &' 'time echo x | wc' 'time echo x > prohibited'; do
        check "$input" 'Usage: time'
    done
    check 'cat prohibited' 'File not found'
    check 'rm work.txt | wc > prohibited' 'does not support streaming'
    check 'cat work.txt' 'Hello'
    check 'cat prohibited' 'File not found'
    for input in 'hello & ' 'hexdump work.txt & ' 'wc & '; do
        # Ctrl+U clears the draft without cancelling completion at entry.
        printf '%s\t\025echo completion recovered\r' "$input" >&"$serial_write"
        expect_serial $'\r?\ncompletion recovered\r?\n'
        expect_serial 'baremetal> '
    done
    complete 'hex' 'hexdump'
    complete 'edit -no' 'edit -note.txt'
    complete 'wc -- -no' 'wc -- -note.txt'
    complete 'hexdump -- -no' 'hexdump -- -note.txt'
    complete 'edit wor' 'edit wor[kK]\.[tT][xX][tT]'
    complete '/ram/edit wor' '/ram/edit work.txt'
    complete 'hexdump -n 4 wor' 'hexdump -n 4 work.txt'
    complete 'wc -c wor' 'wc -c work.txt'
    complete 'grep Hello wor' 'grep Hello work.txt'
    complete 'http get http://10.0.2.2/file wor' 'http get http://10\.0\.2\.2/file work\.txt'
    complete 'cat ./wor' 'cat ./work.txt'
    complete 'time edit wor' 'time edit work.txt'
    complete 'echo Hello | wc -c wor' 'wc -c work.txt'
    complete 'echo Hi > cop' 'echo Hi > copy.txt'
    complete 'cat "with s' 'with space.txt'
    check 'mount disk1p1 /ext' 'Ext2 mounted'
    check 'mount disk1p2 /fat' 'FAT32 mounted'
    for volume in ext fat; do
        check "cp /ram/hello /$volume/hello" ''
        check "cp /ram/work.txt /$volume/work.txt" ''
        check "cd /$volume" ''
        check 'hello' 'Hello, world!'
        check 'hexdump work.txt' '4865 6c6c 6f0a'
        check 'crc32 work.txt' '31963516'
        check 'crc32 ./work.txt' '31963516'
        check 'net send 52:54:00:ab:cd:ef 88B5 ./work.txt' 'Sent 60 bytes'
        check 'cat work.txt | wc -c' $'6\r?\n'
        check 'echo saved > saved.txt' ''
        check 'cat saved.txt' 'saved'
        for command in edit hexdump touch; do
            complete "$command wor" "$command wor[kK]\\.[tT][xX][tT]"
        done
        check 'touch temp' ''
        check 'rm ./temp' ''
    done
    check 'cd /ext' ''
    check 'echo "time mandelbrot" > timed.sh' ''
    check 'echo "touch continued" >> timed.sh' ''
    for input in 'time mandelbrot' 'source timed.sh'; do
        printf '%s\r' "$input" >&"$serial_write"
        expect_serial '[ .:=+*#%@-]{40}'
        printf '\003' >&"$serial_write"
        expect_serial 'Elapsed: [0-9]+\.[0-9]{3} ms'
        if [[ $input == 'source timed.sh' ]]; then expect_serial 'source: interrupted'; fi
        expect_serial 'baremetal> '
    done
    check 'cat continued' 'Ext2 entry not found'
    check 'rm timed.sh' ''
    check 'stat ./work.txt' 'Size:'
    check 'rm hello' ''
    check 'touch hello' ''
    check 'hello' 'Program must be between'
    check '/ram/hello' 'Hello, world!'
    check 'cp /ram/hello hexdump' ''
    check 'hexdump' 'Hello, world!'
    check '/ram/hexdump work.txt' '4865 6c6c 6f0a'
    check 'echo "a file" > /ram/wc' ''
    check 'wc -c work.txt' '6 work.txt'
    check 'cd /' ''
    check 'hello' 'Hello, world!'
    printf '\003' >&"$serial_write"
    expect_serial 'baremetal> '
}
for cpus in 1 4; do
    cp --sparse=always "$files/pristine" "$files/disk"
    run_guest 'shell commands and completion' "$cpus" 128M session -machine pc -kernel "$build/baremetal-os.elf" -initrd "$files/apps.tar" -netdev user,id=wire,restrict=on -device virtio-net-pci,netdev=wire,disable-legacy=on \
        -drive "file=$files/disk,if=none,id=vd,format=raw,cache=directsync" -device virtio-blk-pci,drive=vd,disable-legacy=on
done
