#!/usr/bin/env bash
# Build and boot the actual configured kernels (ordinary test targets use defaults).
set -euo pipefail
source tests/qemu_serial.sh
root=$1
check_configured() {
    expect_serial 'baremetal> '
    printf 'help\r' >&"$serial_write"
    expect_serial 'baremetal> '
    local help_output=$transcript
    if [[ $frequency == y ]]; then
        [[ $help_output == *'Show TSC and sampled effective CPU frequency'* ]]
    else
        [[ $help_output != *'Show TSC and sampled effective CPU frequency'* ]]
    fi
    if [[ $boost == y ]]; then
        [[ $help_output == *'Show boost permission;'* ]]
    else
        [[ $help_output != *'Show boost permission;'* ]]
    fi
    printf 'clock\r' >&"$serial_write"
    if [[ $frequency == y ]]; then
        expect_serial 'TSC: [0-9]+ MHz; effective: n/a'
    else
        expect_serial 'Unknown command. Type help.'
    fi
    expect_serial 'baremetal> '
    printf 'turbo\r' >&"$serial_write"
    if [[ $boost == y ]]; then
        expect_serial 'CPU boost control unavailable in a virtual machine; physical boost is host controlled.'
    else
        expect_serial 'Unknown command. Type help.'
    fi
    expect_serial 'baremetal> '
    printf 'cpu ping\r' >&"$serial_write"
    expect_serial 'Secondary CPUs replied: 3/3'
    expect_serial 'baremetal> '
}
for variant in frequency-only boost-only neither qemu; do
    directory="$root/$variant"
    mkdir -p "$directory"
    frequency=n boost=n
    case $variant in
        frequency-only|qemu) frequency=y ;;
        boost-only) boost=y ;;
    esac
    printf 'CPU_FREQUENCY=%s\nCPU_BOOST=%s\n' "$frequency" "$boost" > "$directory/config"
    if [[ $variant == qemu ]]; then
        printf 'E1000=n\nATA=n\nNVME=n\nAHCI=n\n' >> "$directory/config"
    fi
    make --no-print-directory -j4 BUILD="$directory" CONFIG="$directory/config" os > "$directory/build.log" 2>&1 || {
        cat "$directory/build.log" >&2
        exit 1
    }
    symbols=$(nm "$directory/baremetal-os.elf64")
    for entry in "command_clock:$frequency" "command_turbo:$boost"; do
        symbol=${entry%:*}
        if [[ ${entry#*:} == y ]]; then
            [[ $symbols == *" $symbol"* ]]
        else
            [[ $symbols != *" $symbol"* ]]
        fi
    done
    run_guest "CPU configuration $variant" 4 64M check_configured -kernel "$directory/baremetal-os.elf"
done
