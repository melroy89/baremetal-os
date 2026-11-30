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
    option("E1000", "Drivers", "Intel e1000", "y",
           "Include the Intel 82540EM Ethernet driver used by QEMU's e1000 adapter.")
    option("BUILD_ISO", "Boot & image", "Build an ISO alongside the ELF", "n",
           "Create a bootable ISO you can attach to a VM as a virtual CD.")
    option("APP_HELLO", "Boot & image", "Bundle hello", "n",
           "Include /ram/hello in the ISO. Also applies when running make os-iso directly.")
    option("APP_HEXDUMP", "Boot & image", "Bundle hexdump", "n",
           "Include /ram/hexdump in the ISO. Also applies when running make os-iso directly.")
    option("APP_MANDELBROT", "Boot & image", "Bundle Mandelbrot", "n",
           "Include /ram/mandelbrot in the ISO. Also applies when running make os-iso directly.")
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
    if (values["VIRTIO_NET"] == "n" && values["E1000"] == "n")
        unavailable["DHCP_BOOT"] = "Requires a network driver"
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
