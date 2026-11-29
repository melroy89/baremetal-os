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
cp "$files/limit" "$files/oversize"
printf 'x' >> "$files/oversize"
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

python3 tests/tftp_peer.py "$files" &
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
    check_command "tftp get $server oversize /ram/limit" 'exceeds the transfer size limit'
    check_limit_unchanged
    check_command "tftp get $server oversize /ram/partial" 'exceeds the transfer size limit'
    check_command 'cat /ram/partial' 'File not found\.'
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

network_args=(-machine pc -netdev "user,id=tftp,tftp=$files" -device "$nic,netdev=tftp")
if [[ $mode == low-memory ]]; then
    run_guest 'TFTP with no free RAM pages' 1 64M check_low_memory \
        "${network_args[@]}" -kernel "$build/smp-fixture-tftp_low_memory.elf"
else
    run_guest "TFTP over $nic" 1 64M check_tftp \
        "${network_args[@]}" -kernel "$build/baremetal-os.elf"
fi
