# Ethernet and IPv4

## Choose an adapter

The default kernel supports modern `virtio-net`, Intel 82540EM (`e1000`) and Intel 82574L (`e1000e`). It uses one adapter, trying VirtIO first and USB last. DHCP starts in the background by default.

For Intel I217/I218/I219, Realtek RTL8168H/RTL8111H, Realtek RTL8139 or USB Ethernet, select the adapter under **Drivers** in `make menuconfig`. Save with **F10** and run `make`. These drivers use polling and are omitted from the **Default** and **QEMU** presets.

Connect one USB CDC-ECM adapter before boot. USB Ethernet includes xHCI even in serial-only builds. For an adapter behind a hub, also enable [USB 2.0 hubs (xHCI)](console.md#keyboard-and-shortcuts). The driver reports link up once the adapter is configured. Use `ping` to check connectivity after a cable change.

## Network commands

Use `net info` to check the selected driver, RX wakeup mode and IP address. On QEMU's PC machine, a supported PCI interrupt wakes the guest for received packets. The driver uses timer polling when the firmware route is unavailable.

| Command                               | Action                                                          |
| ------------------------------------- | --------------------------------------------------------------- |
| `net info`                            | Show the adapter, link state, and IPv4 configuration.           |
| `net dhcp`                            | Switch to DHCP or restart lease discovery.                      |
| `net static ADDRESS/PREFIX [GATEWAY]` | Set an IPv4 address and an optional on-link gateway.            |
| `net dns ADDRESS`                     | Set the DNS server for static IPv4.                             |
| `net resolve NAME`                    | Look up an IPv4 address through the configured resolver.        |
| `ping HOST`                           | Send one IPv4 echo request to an address or DNS name.           |
| `http get URL LOCAL_PATH`             | Download a file over plain HTTP.                                |
| `tftp get SERVER FILE LOCAL_PATH`     | Download a binary file.                                         |
| `tftp put SERVER LOCAL_PATH FILE`     | Upload a binary file.                                           |
| `net off`                             | Clear IPv4 configuration and return to raw Ethernet mode.       |
| `net recv`                            | Receive one raw frame and show its addresses, type, and length. |
| `net send MAC ETHERTYPE PATH`         | Send up to 1,500 bytes from a file as one frame.                |

## Try IPv4 in QEMU

In the [QEMU quick start](../README.md#boot-the-kernel-in-qemukvm), replace `-nic none` with one row below. For an optional driver, boot the ELF you rebuilt. Disconnect other network adapters when testing USB so a PCI adapter cannot take priority.

| Adapter | QEMU arguments |
| --- | --- |
| VirtIO | `-netdev user,id=lan -device virtio-net-pci,netdev=lan,disable-legacy=on` |
| Intel | `-nic user,model=e1000` or `-nic user,model=e1000e` |
| Realtek RTL8139 (optional) | `-netdev user,id=lan -device rtl8139,netdev=lan` |
| USB CDC-ECM (optional) | `-device qemu-xhci,id=x -netdev user,id=lan -device usb-net,bus=x.0,netdev=lan` |

Wait for `net info` to show an IPv4 address before pinging the QEMU gateway. If **Networking → Start DHCP at boot** is disabled, run `net dhcp` first.

```sh
net info
ping 10.0.2.2
```

IPv4 fragmentation is unsupported. DNS uses UDP A queries and requires the guest CPU to expose `RDRAND`.

## Download a file over HTTP

With QEMU user networking, a host HTTP server on port 8080 is reachable at `10.0.2.2:8080`. For example, if it serves `example.bin`, run these commands in the guest.

```sh
http get http://10.0.2.2:8080/example.bin /ram/example.bin
wc -c /ram/example.bin
crc32 /ram/example.bin
```

Use an IPv4 address or DNS name and an optional port (default 80). Paths can include a query string. Quote URLs containing shell operators such as `&` and use percent escapes for spaces in the URL. Double-quote a local path containing spaces.

The client saves a complete HTTP/1.0 or HTTP/1.1 response with status 200 to `/ram` or a writable FAT32 or ext2 mount. It supports `Content-Length`, chunked transfer coding and bodies delimited by connection close. Each line is limited to 4,096 bytes and the status lines, headers and trailers together to 16 KiB. Downloads are staged so a transfer error or Ctrl+C before publication leaves the previous file intact. Staging requires space for the new file while the old one still exists.

Use a trusted network. Plain HTTP provides no encryption or server authentication. The client rejects HTTPS, redirects and compressed bodies. It uses a single outbound IPv4 TCP connection with an 8 KiB receive window, retransmission and out-of-order reassembly. There is no listening socket or userspace socket API.

`make test-http` downloads binary data into RAM and onto both filesystems. `make test-http-full` also covers cancellation, timeouts, memory pressure, an ext2 flush failure and the isolated packet tests in `make test-tcp`. These tests run against local peers.

## Transfer files with TFTP

Bare Metal OS is the TFTP client. On a Debian or Ubuntu host, download and install the appropriate `.deb` from the [uftpd releases page](https://github.com/troglobit/uftpd/releases).

On the host, create `~/tftp` once and reuse it for future transfers. Start `uftpd` in the foreground on port 6969.

```sh
mkdir -p "$HOME/tftp"
test -e "$HOME/tftp/example.bin" || printf 'TFTP test\n' > "$HOME/tftp/example.bin"
uftpd -n -o ftp=0,tftp=6969,writable "$HOME/tftp"
```

Leave the server running. With QEMU user networking, use `10.0.2.2:6969` at the Bare Metal OS prompt to download the file and upload it back as `example-back.bin`.

```sh
tftp get 10.0.2.2:6969 example.bin /ram/example.bin
tftp put 10.0.2.2:6969 /ram/example.bin example-back.bin
```

For bridged networking, replace `10.0.2.2` in the guest commands with the host’s reachable address, such as `192.168.1.10`. Stop the server with Ctrl+C when done.

Use `/ram` or a mounted FAT32 or ext2 volume for local paths. The server can be an IPv4 address or DNS name with an optional `:PORT` (default UDP 69). Double-quote filenames with spaces.

## Send a raw frame

Use the peer's colon-separated MAC address and a four-digit hexadecimal EtherType of `0600` or higher.

```sh
net off
echo Hello Ethernet > /ram/payload.txt
net send 52:54:00:AB:CD:EF 88B5 /ram/payload.txt
```
