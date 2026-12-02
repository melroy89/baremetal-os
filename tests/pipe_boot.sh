#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

source tests/qemu_serial.sh

build=$1
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT

for app in hello hexdump pipe-fixture; do
    cp "$build/$app" "$files/$app"
done
cp "$build/hello" "$files/pipe|name"
printf 'literal pipe\n' > "$files/a|b"
printf 'literal ampersand\n' > "$files/a&b"
printf '%0600d\tword\r\nnon\000ascii\377 final' 0 > "$files/sample"
truncate -s 4096 "$files/dump"
touch "$files/empty"
printf 'mount one\n\nmount mount\nmounting\nax b\na. b\n-dash' > "$files/setup.sh"
printf '%0511dXY%0509dYZ\nXY\n' 0 0 > "$files/boundary"
printf 'first\n%01025d' 0 > "$files/long"
tar --format=ustar -cf "$files/apps.tar" -C "$files" \
    hello hexdump pipe-fixture 'pipe|name' 'a|b' 'a&b' sample dump empty setup.sh boundary long
cp "$build/hello" "$files/wc"
tar --format=ustar -cf "$files/shadow.tar" -C "$files" wc
printf 'invalid archive' > "$files/invalid.tar"

command() {
    printf '%s\r' "$1" >&"$serial_write"
}

check_result() {
    command "$1"
    expect_serial "$2"
    expect_serial 'baremetal> '
}

check_count() {
    command "$1"
    expect_serial $'\r?\n'"$2"$'\r?\n'
    expect_serial 'Program exited with status 0'
    expect_serial 'baremetal> '
}

free_pages() {
    command mem
    expect_serial '4 KiB pages: [0-9]+ managed, [0-9]+ used, ([0-9]+) free'
}

check_bundled() {
    expect_serial 'baremetal> '
    command 'ls /ram'
    expect_serial $'ls /ram\r?\n(No RAM filesystem loaded|Invalid RAM filesystem archive)\\.\r?\nbaremetal> '
    check_result 'echo "one two" > /ram/data' $'echo "one two" > /ram/data\r?\n'
    check_result '/ram/wc' 'File not found'
    check_count 'wc /ram/data' '1 2 8 /ram/data'
    check_result help 'grep +Print lines containing literal text'
    check_count 'grep two /ram/data' 'one two'
    # w is now ambiguous between wc and wrap; both candidates must be listed.
    printf 'w\t' >&"$serial_write"
    expect_serial $'wc\r?\nwrap\r?\n'
    expect_serial 'baremetal> w'
    printf '\025wc\t /ram/data\r' >&"$serial_write"
    expect_serial $'\r?\n1 2 8 /ram/data\r?\n'
    expect_serial 'Program exited with status 0'
    expect_serial 'baremetal> '
    check_result 'wc' 'Program exited with status 1'
    check_result 'wc -m /ram/data' 'Program exited with status 2'
    check_result 'wc /ram/data /ram/data' 'Program exited with status 2'
    check_result 'echo override > /ram/wc' 'echo override'
    check_result 'cat /ram/wc' $'\r?\noverride\r?\n'
    check_count 'wc -c /ram/data' '8 /ram/data'
    check_result 'rm /ram/wc' 'rm /ram/wc'
}

check_archive_wc() {
    expect_serial 'baremetal> '
    command 'ls /ram'
    expect_serial $'ls /ram\r?\nwc\r?\nbaremetal> '
    check_result 'cd /ram' 'cd /ram'
    check_result 'wc' 'Program exited with status 1'
    check_result './wc' 'Hello, world!'
}

# Compare the entire guest output, including blank lines and the final LF.
check_grep() {
    local cmd=$1 expected=$2 status=$3 output start
    command "$cmd"
    expect_serial $'\r?\n' # Consume the echoed command.
    start=${#transcript}
    expect_serial 'baremetal> '
    output=${transcript:start}
    output=${output//$'\r'/}
    [[ $output == "$expected""Program exited with status $status"$'\nbaremetal> ' ]]
}

check_grep_streams() {
    local pattern expected
    for pattern in 'mount' 'a. b' '-dash' ''; do
        expected=$(grep -Fn -- "$pattern" "$files/setup.sh")
        check_grep "grep -Fn -- \"$pattern\" /ram/setup.sh" "$expected"$'\n' 0
    done
    for pattern in XY YZ; do
        expected=$(grep -F "$pattern" "$files/boundary")
        check_grep "grep $pattern /ram/boundary" "$expected"$'\n' 0
    done
    check_grep 'grep XY /ram/empty' '' 1
    check_grep 'grep absent /ram/setup.sh' '' 1
    check_grep 'grep -n mount /ram/setup.sh' "$(grep -Fn mount "$files/setup.sh")"$'\n' 0
    check_count 'grep "mount" /ram/setup.sh | wc -l' '3'
    check_count '/ram/hello | grep Hello -' 'Hello, world!'
    check_grep 'grep X /ram/long' $'grep: 1024-byte limit exceeded on line 2\n' 2
    check_result 'grep -n XY /ram/boundary | grep X' 'grep: 1024-byte limit exceeded on line 1'
    check_grep 'grep mount' $'grep: input error\n' 2
    check_grep 'grep x ""' $'grep: input error\n' 2
    check_grep 'grep x /ram/missing' $'grep: input error\n' 2
    check_result 'grep -x bad' 'Program exited with status 2'
}

check_streams() {
    local before flags expected pair bad wait_field observed_value
    local -a fields
    expect_serial 'baremetal> '
    free_pages
    before=${BASH_REMATCH[1]}
    expect_serial 'baremetal> '
    check_grep_streams
    check_count '/ram/hello | wc' '1 2 14'
    check_count '"/ram/pipe|name"|wc -c -' '14 -'
    check_count '/ram/hexdump -n 4096 /ram/dump | wc -l' '256'
    check_result 'cat /ram/a|b' $'\r?\nliteral pipe\r?\n'
    check_count 'wc /ram/a&b' '1 2 18 /ram/a&b'
    check_count '/ram/hello | wc /ram/a&b' '1 2 18 /ram/a&b'
    check_count 'wc /ram/a&b | wc -l' '1'
    for flags in '' -l -w -c -cl -cw -wl -cwl; do
        expected=$(wc $flags "$files/sample")
        read -ra fields <<< "$expected"
        unset 'fields[-1]'
        check_count "wc $flags -- /ram/sample" "${fields[*]} /ram/sample"
    done
    check_count 'wc /ram/empty' '0 0 0 /ram/empty'

    for pair in 'send-late | receive' 'send | receive-late'; do
        command "/ram/pipe-fixture ${pair/| /| /ram/pipe-fixture }"
        expect_serial 'Pipe bytes verified'
        expect_serial 'Program exited with status 0'
        expect_serial 'baremetal> '
    done
    command '/ram/pipe-fixture broken | /ram/pipe-fixture early'
    expect_serial 'Program exited with status 0'
    expect_serial 'baremetal> '
    [[ $transcript != *'Pipe producer:'* ]]

    command '/ram/pipe-fixture fault | wc'
    expect_serial $'\r?\n0 0 0\r?\n'
    expect_serial 'Pipe producer: Program fault'
    expect_serial 'Program exited with status 0'
    expect_serial 'baremetal> '

    for bad in '| wc' '/ram/hello |' '/ram/hello || wc'; do
        check_result "$bad" 'Usage:'
    done
    check_result '/ram/hello | wc &' 'Invalid program path'
    check_result '/ram/hello & | wc' 'Invalid program path'
    check_result '/ram/hello | echo text' 'Invalid program path'
    check_result 'echo text | wc' $'\r?\ntext \\| wc\r?\n'
    check_result 'echo "a|b"' $'\r?\na\|b\r?\n'

    for pair in 'idle | wr' 'send | ww'; do
        command "/ram/pipe-fixture ${pair/| /| /ram/pipe-fixture }"
        expect_serial 'Pipe cancellation fixture ready'
        wait_field=sched_pipe.read_wait
        if [[ $pair == *ww ]]; then
            wait_field=sched_pipe.write_wait
        fi
        wait_guest_memory "$(( $(symbol foreground_pipe) + $(symbol "$wait_field") ))" 8 0
        printf '\003' >&"$serial_write"
        expect_serial 'Interrupted\.'
        expect_serial 'baremetal> '
    done
    free_pages
    [[ ${BASH_REMATCH[1]} == "$before" ]]
    expect_serial 'baremetal> '
    check_count '/ram/hello | wc -l' '1'
    check_result 'cd /ram' 'cd /ram'
    check_count 'hello | wc -l' '1'
}

check_rollback() {
    expect_serial 'baremetal> '
    command '/ram/hello | /ram/hello'
    expect_serial 'Not enough memory to start a job'
    expect_serial 'baremetal> '
    [[ $transcript != *'Hello, world!'* ]]
    free_pages
    [[ ${BASH_REMATCH[1]} == 5 ]]
    expect_serial 'baremetal> '
    check_result '/ram/hello' 'Hello, world!'
}

symbol() {
    local hex
    hex=$(nm "$build/baremetal-os.elf64" | awk -v name="$1" '$3 == name && !found++ { print $1 }')
    printf '%d\n' "$((16#$hex))"
}

guest_memory() {
    local address=$1 size=$2 value
    : > "$files/guest-memory"
    printf '%s\n' '{"execute":"qmp_capabilities"}' \
        "{\"execute\":\"pmemsave\",\"arguments\":{\"val\":$address,\"size\":$size,\"filename\":\"$files/guest-memory\"}}" |
        socat -t 0.1 - "UNIX-CONNECT:$files/qmp" > "$files/qmp-reply"
    value=$(od -An -N"$size" -t "u$size" "$files/guest-memory" | tr -d ' ')
    [[ $value =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$value"
}

wait_guest_memory() {
    local deadline=$((SECONDS + 5))
    while (( SECONDS < deadline )); do
        observed_value=$(guest_memory "$1" "$2")
        if [[ $observed_value != "$3" ]]; then
            return
        fi
        sleep 0.02
    done
    printf 'Guest memory at %#x stayed at %s\n' "$1" "$3" >&2
    return 1
}

check_disk_cancellation() {
    local before block_waits producer_thread observed_value
    expect_serial 'baremetal> '
    check_result 'mount -o ro disk1p1 /data' 'Ext2 mounted read-only'
    free_pages
    before=${BASH_REMATCH[1]}
    expect_serial 'baremetal> '
    check_result '/ram/pipe-fixture guest &' 'Started job 1 /ram/pipe-fixture'
    block_waits=$(guest_memory "$(symbol virtio_blk_irq_waits)" 8)
    command '/ram/hexdump -n 4096 /data/needle | wc'
    wait_guest_memory "$(( $(symbol foreground_pipe) + $(symbol sched_pipe.writer) ))" 8 0
    producer_thread=$(guest_memory "$(( observed_value + $(symbol sched_process.threads) ))" 8)
    wait_guest_memory "$(symbol virtio_blk_irq_waits)" 8 "$block_waits"
    [[ $(guest_memory "$(symbol io_thread)" 8) == "$producer_thread" ]]
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted\.'
    expect_serial 'baremetal> '
    check_result 'fg 1' 'Program exited with status 0'
    free_pages
    [[ ${BASH_REMATCH[1]} == "$before" ]]
    expect_serial 'baremetal> '
}

run_guest 'Bundled wc without initramfs' 1 64M check_bundled -kernel "$build/baremetal-os.elf"
run_guest 'Bundled wc with invalid initramfs' 1 64M check_bundled \
    -kernel "$build/baremetal-os.elf" -initrd "$files/invalid.tar"
run_guest 'Embedded wc and an archive file named wc' 1 64M check_archive_wc \
    -kernel "$build/baremetal-os.elf" -initrd "$files/shadow.tar"
for cpus in 1 4; do
    run_guest 'Foreground pipe and wc' "$cpus" 64M check_streams \
        -kernel "$build/baremetal-os.elf" -initrd "$files/apps.tar" \
        -qmp "unix:$files/qmp,server=on,wait=off"
done
run_guest 'Pipeline preparation rollback' 1 64M check_rollback \
    -kernel "$build/smp-fixture-pipe_low_memory.elf" -initrd "$files/apps.tar"

mkdir "$files/root"
dd if=/dev/zero of="$files/root/needle" bs=4096 count=4 status=none
truncate -s 16M "$files/volume"
mke2fs -q -F -t ext2 -b 4096 -d "$files/root" "$files/volume"
truncate -s 20M "$files/disk"
sgdisk -n 1:2048:+16M "$files/disk" >/dev/null
dd if="$files/volume" of="$files/disk" bs=1M seek=1 conv=notrunc,sparse status=none
run_guest 'Foreground pipe cancellation during disk I/O' 2 64M check_disk_cancellation \
    -kernel "$build/baremetal-os.elf" -initrd "$files/apps.tar" \
    -drive "if=none,id=vd,format=raw,file=$files/disk,throttling.iops-total=20" \
    -device virtio-blk-pci,drive=vd,disable-legacy=on \
    -qmp "unix:$files/qmp,server=on,wait=off"
