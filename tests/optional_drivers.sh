#!/usr/bin/env bash
# Build opt-in kernels separately. Never change the user's .config.
set -euo pipefail
export LC_ALL=C
build=$(realpath "$1")
nm "$build/baremetal-os.elf64" > "$build/default-symbols"
if grep -E ' (ecm_init|rtl8139_init|hub_scan|xhci_bulk_submit|fr_translate)$' "$build/default-symbols"; then
    echo 'Optional driver or layout found in the default kernel.' >&2
    exit 1
fi

build_variant() {
    local directory="$build/$1"
    shift
    mkdir -p "$directory"
    printf '%s\n' "$@" > "$directory/config"
    make --no-print-directory BUILD="$directory" CONFIG="$directory/config" os os-uefi > "$directory/build.log" 2>&1 || {
        cat "$directory/build.log" >&2
        exit 1
    }
}

build_variant hubs USB_HUB=y USB_ECM=y RTL8139=y
bash tests/usb_keyboard_boot.sh "$build/hubs" uefi hub
bash tests/network_boot.sh "$build/hubs" usb-net
bash tests/network_boot.sh "$build/hubs" rtl8139

build_variant french AZERTY=y
bash tests/azerty_boot.sh "$build/french"

# The controller must also work without linking any HID input code.
build_variant usb-headless SERIAL_ONLY=y E1000=n VIRTIO_NET=n USB_ECM=y
bash tests/network_boot.sh "$build/usb-headless" usb-net
