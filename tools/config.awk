function option(key, category, label, default_value, help) {
    keys[++count] = key
    categories[key] = category
    labels[key] = label
    defaults[key] = default_value
    values[key] = default_value
    descriptions[key] = help
}

function invalid(message) {
    source = ENVIRON["CONFIG_SOURCE"]
    if (source != "")
        printf "%s:", source > "/dev/stderr"
    printf "line %d: %s\n", FNR, message > "/dev/stderr"
    failed = 1
    exit 1
}

BEGIN {
    option("DHCP_BOOT", "Networking", "Start DHCP at boot", "y",
           "Start address discovery automatically. Manual net dhcp remains available.")
    option("VIRTIO_NET", "Drivers", "VirtIO network", "y",
           "Include the virtio-net driver for modern virtual network adapters.")
    option("E1000", "Drivers", "Intel E1000", "y",
           "Include the Intel 82540EM and 82574L Ethernet driver used by QEMU's e1000 and e1000e adapters.")
    option("RTL8168H", "Drivers", "Realtek RTL8168H / RTL8111H", "n",
           "Include the polling Ethernet driver for Realtek MAC revision 0x541.")
    option("I219", "Drivers", "Intel I217 / I218 / I219 Ethernet", "n",
           "Include the polling Ethernet driver for Intel I217, I218 and I219 chipset LAN ports.")
    option("RTL8139", "Drivers", "Realtek RTL8139", "n",
           "Include the polling PCI Fast Ethernet driver for 10ec:8139.")
    option("USB_ECM", "Drivers", "USB Ethernet (CDC-ECM)", "n",
           "Use one CDC-ECM adapter present at startup. Includes the xHCI controller.")
    option("USB_HUB", "Drivers", "USB 2.0 hubs (xHCI)", "n",
           "Enumerate one tier of USB 2.0 hubs at startup.")
    option("ATA", "Drivers", "IDE/ATA storage", "y",
           "Include the legacy IDE/ATA disk driver. The primary IDE disk is disk0.")
    option("VIRTIO_BLK", "Drivers", "VirtIO block storage", "y",
           "Include the virtio-blk driver for modern virtual disks. The first VirtIO disk is disk1.")
    option("NVME", "Drivers", "NVMe storage", "y",
           "Include PCIe NVM Express storage. The first supported namespace is disk2.")
    option("AHCI", "Drivers", "SATA AHCI storage", "y",
           "Include SATA hard disks and SSDs on AHCI controllers. The first supported disk is disk3.")
    option("BUILD_ISO", "Boot & image", "Build an ISO alongside the ELF", "n",
           "Create a bootable ISO you can attach to a VM as a virtual CD.")
    option("BUNDLE_STARTUP_SH", "Boot & image", "Include startup script in ISO", "n",
           "Include boot/startup.sh in the ISO and run its shell commands before the first prompt.")
    option("TINY_C", "Boot & image", "Enable Tiny C", "n",
           "Include the Tiny C compiler and support for running Tiny C executables.")
    option("APP_EDIT", "Boot & image", "Bundle edit", "n",
           "Include the optional /ram/edit text editor in the ISO.")
    option("APP_HELLO", "Boot & image", "Bundle hello", "n",
           "Include /ram/hello in the ISO. Also applies when running make os-iso directly.")
    option("APP_HEXDUMP", "Boot & image", "Bundle hexdump", "n",
           "Include /ram/hexdump in the ISO. Also applies when running make os-iso directly.")
    option("APP_MANDELBROT", "Boot & image", "Bundle Mandelbrot", "n",
           "Include /ram/mandelbrot in the ISO. Also applies when running make os-iso directly.")
    option("SERIAL_ONLY", "Boot & image", "Serial-only console", "n",
           "Use COM1 for all kernel console input and output. Disables the display and PS/2 keyboard. Connect at 115200 baud, 8N1.")
    option("USB_KEYBOARD", "Boot & image", "USB keyboard (xHCI)", "y",
           "Accept input from a directly connected USB boot keyboard present at startup.")
    option("AZERTY", "Boot & image", "French AZERTY keyboard", "n",
           "Use the French layout with AltGr and dead keys for PS/2 and USB keyboards. Serial input is unchanged.")
    option("FRAMEBUFFER_CONSOLE", "Boot & image", "UEFI framebuffer console", "y",
           "Display the text console on supported framebuffers supplied by GRUB. COM1 remains available.")
    option("CPU_FREQUENCY", "CPU & power", "CPU frequency reporting", "y",
           "Include clock to report TSC timing and sampled effective frequency when supported.")
    option("CPU_BOOST", "CPU & power", "CPU boost control - Intel/AMD", "y",
           "Include turbo to permit or disable boost. Keep firmware settings at boot; unavailable in virtual machines.")
}

/^[[:space:]]*(#|$)/ { next }

{
    if ($0 !~ /^[A-Z][A-Z0-9_]*=[yn]$/)
        invalid("expected KEY=y or KEY=n")
    split($0, assignment, "=")
    key = assignment[1]
    if (!(key in defaults))
        invalid("unknown option " key)
    if (seen[key]++)
        invalid("duplicate option " key)
    values[key] = assignment[2]
}

END {
    if (failed)
        exit 1
    if (values["VIRTIO_NET"] == "n" && values["E1000"] == "n" && values["RTL8168H"] == "n" &&
        values["I219"] == "n" && values["RTL8139"] == "n" && values["USB_ECM"] == "n")
        unavailable["DHCP_BOOT"] = "Requires a network driver"
    if (values["SERIAL_ONLY"] == "y") {
        unavailable["FRAMEBUFFER_CONSOLE"] = "Disabled by serial-only console"
        unavailable["USB_KEYBOARD"] = "Disabled by serial-only console"
        unavailable["AZERTY"] = "Disabled by serial-only console"
    }
    if (values["USB_ECM"] == "n" && (values["USB_KEYBOARD"] == "n" || unavailable["USB_KEYBOARD"]))
        unavailable["USB_HUB"] = "Requires USB keyboard or USB Ethernet"
    for (i = 1; i <= count; i++) {
        key = keys[i]
        effective = unavailable[key] ? "n" : values[key]
        if (format == "menu")
            printf "%s|%s|%s|%s|%s|%s|%s|%s\n", key, categories[key], labels[key],
                   defaults[key], values[key], effective, descriptions[key], unavailable[key]
        else
            printf "%s=%s\n", key, effective
    }
}
