<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/wordmark-dark.svg">
    <img src="assets/wordmark-light.svg" alt="Bare Metal OS" width="440">
  </picture>
</p>

<p align="center">
  <a href="https://github.com/melroy89/baremetal-os/actions/workflows/boot-smoke.yml"><img src="https://github.com/melroy89/baremetal-os/actions/workflows/boot-smoke.yml/badge.svg" alt="Kernel tests"></a>
</p>

Bare Metal OS is a small x86-64 operating system written in assembly. It boots straight into a text console and puts the CPU to sleep between input interrupts.

- **Multicore scheduling** runs user programs across CPUs with preemption and shell job control.
- **Storage** supports writable ext2 and FAT32 volumes, GPT partitions and an in-memory filesystem.
- **IPv4 networking** includes DHCP, DNS, ping, TFTP and HTTP.
- **Hardware tools** report CPU frequency, memory usage and PCI devices.

<details>
<summary>Hardware support, program limits and kernel internals</summary>

- **Programs** run in ring 3 and can be up to 64 KiB. Use `&`, `jobs`, `fg` and `kill` to manage background jobs.
- **Disk drivers** support VirtIO Block, NVMe, SATA AHCI and IDE/ATA. RAM files can be up to 64 MiB each.
- **Ethernet drivers** include `virtio-net`, `e1000`, `e1000e` and [optional physical adapters](docs/networking.md).

Multiboot 1 switches from 32-bit to x86-64. Native UEFI enters in 64-bit mode. Both support up to 16 GiB of RAM. RAM files prefer high memory. Allocations requiring 32-bit addresses stay below the MMIO window.

The kernel sets up paging and CPU exception handlers and starts additional CPUs through the local APIC. When the CPU list is known and enough pages are available, the allocator supplies one 4 KiB stack page per secondary CPU, counted in `mem`. Other boot paths use stack space reserved by the loader. The boot CPU runs the console and sleeps between input interrupts. When IPv4 is enabled, a timer also wakes it to service Ethernet. Storage uses polled I/O.

</details>

## Quick start

Download [the latest release](https://github.com/melroy89/baremetal-os/releases). Choose **`baremetal-os.elf`** for direct boot in QEMU/KVM or **`baremetal-os.iso`** for BIOS or UEFI boot. Use `SHA256SUMS` to verify your download.

### Boot the kernel in QEMU/KVM

On Debian, Ubuntu or Linux Mint with KVM available, run these commands from the download directory.

```sh
sudo apt install qemu-system-x86
qemu-system-x86_64 -enable-kvm -cpu host -m 64M -smp 1 -nic none \
  -kernel baremetal-os.elf -display none -serial stdio -monitor none
```

This starts one vCPU with 64 MiB of RAM. Use `-smp 4` for four virtual CPUs.

<details>
<summary>Boot the ISO with SeaBIOS or UEFI instead</summary>

Attach `baremetal-os.iso` as a CD/DVD image and boot from it.

- **SeaBIOS** shows the prompt on VGA and serial. Allocate 64 MiB of RAM.
- **UEFI (OVMF)** shows the prompt on a supported framebuffer supplied by GRUB. Select x86-64 UEFI firmware with Secure Boot disabled and allocate 128 MiB of RAM. Use the VM's serial console if the display or PS/2 keyboard is unavailable.

This QEMU command boots the ISO with SeaBIOS and opens the serial console in your terminal.

```sh
qemu-system-x86_64 -m 64M -nic none -cdrom baremetal-os.iso \
  -display none -serial stdio -monitor none
```

For UEFI, install `ovmf` (`ovmf-generic` on Ubuntu 26.04). Replace `-m 64M` with `-m 128M` and add `-bios /usr/share/ovmf/OVMF.fd`. The firmware path may vary by distribution.

</details>

### Try the console

The console starts at `/`. List the available volumes, then write and read a temporary file in RAM.

```text
ls
echo "Hello from Bare Metal OS" > /ram/hello.txt
cat /ram/hello.txt
```

Type `help` to list commands or `halt` to power off. The QEMU examples above disable networking with `-nic none`. See the [networking guide](docs/networking.md) to enable it.

<details>
<summary>Console commands and keyboard shortcuts</summary>

| Command                    | Action                                                   |
| -------------------------- | -------------------------------------------------------- |
| `help`                     | List console commands.                                   |
| `info`, `cpu`, `mem`       | Inspect the guest, CPU, and memory.                      |
| `lspci`                    | List PCI devices.                                        |
| `disk list`                | List disks, GPT partitions, and detected filesystems.    |
| `df [-h] [PATH]`           | Show space on mounted FAT32 and ext2 volumes.            |
| `net info`                 | Show the Ethernet adapter and IPv4 configuration.        |
| `http get URL LOCAL_PATH`  | Download a file over plain HTTP.                         |
| `tftp get`, `tftp put`     | Transfer files to or from `/ram` and mounted disks.      |
| `ls [PATH]`                | List a directory or show mounts at `/`.                  |
| `cd PATH`, `pwd`           | Change or show the current directory.                    |
| `cat PATH`                 | Print a file.                                            |
| `grep PATTERN [FILE]`      | Print lines containing literal text from a file or pipe. |
| `echo [TEXT] > PATH`       | Write text to a file. Use `>>` to append.                |
| `touch PATH`               | Create an empty file.                                    |
| `cp SOURCE DEST`           | Copy a file.                                             |
| `mkdir PATH`               | Create a directory on writable FAT32 or ext2.            |
| `mv SOURCE DEST`           | Rename or move an entry within one volume.               |
| `rm PATH`                  | Remove a file or an empty directory.                     |
| `mount [diskNpM /NAME]`    | List mounts or autodetect and mount FAT32 or ext2.       |
| `umount /NAME`             | Unmount a named volume.                                  |
| `uptime`, `log`, `version` | Check runtime, boot milestones, and build details.       |
| `reboot`, `halt`           | Restart or power off the guest.                          |

**↑/↓** history | **Tab** complete | **Ctrl+L** clear | **Ctrl+C** cancel

</details>

![Bare Metal OS running in QEMU/KVM, showing console help, CPU details, and page counts](assets/baremetal-os.png)

## Build from source

On Debian, Ubuntu or Linux Mint, run these commands from the project root.

```sh
sudo apt install nasm binutils make coreutils qemu-system-x86
make
make os-run
```

`make` builds `build/baremetal-os.elf`. `make os-run` boots it in QEMU using KVM when available on Linux x86-64 and software emulation otherwise.

Use `make os-run SMP=4` for four vCPUs. Set `QEMU_ACCEL=tcg` to force software emulation or `QEMU_ACCEL=kvm` to require KVM.

<details>
<summary>Build and run on Apple Silicon</summary>

On Apple Silicon, use GNU Make and the x86-64 ELF binutils from Homebrew to build and boot the kernel with software emulation.

```sh
brew install make nasm coreutils x86_64-elf-binutils qemu
gmake os-run LD=x86_64-elf-ld OBJCOPY=x86_64-elf-objcopy
```

</details>

<details>
<summary>Configure drivers, DHCP, console output and bundled apps with menuconfig</summary>

With no saved configuration, `make` builds the standard ELF.

Run `make menuconfig`, press **F3** to choose a preset, save to `.config` with **F10**, and run `make` again. This optional editor requires Rust 1.88 or newer and Cargo. Configuration files use one `KEY=y` or `KEY=n` per line.

- **Default** enables IDE/ATA, VirtIO Block, NVMe and SATA AHCI for storage, plus `virtio-net`, `e1000` and `e1000e` for networking.
- **QEMU** uses VirtIO for storage and networking and disables physical CPU boost control.
- **Full image** enables all storage and network drivers, USB 2.0 hubs and all apps, and builds an ISO. The startup script remains opt-in.

Under **Drivers**, enable [USB Ethernet or RTL8139](docs/networking.md) and [USB hubs](docs/console.md) as needed. These drivers are omitted from the Default and QEMU presets. All presets use the US keyboard layout unless you select **Boot & image → French AZERTY keyboard**.

IDE/ATA is enabled by default for compatibility. Saved configurations with `ATA=n` keep it disabled. Enable **Drivers → IDE/ATA storage** to restore it.

**CPU & power** offers optional frequency reporting and Intel/AMD boost control, both enabled by default. Boot preserves firmware settings.

Under **Boot & image**, **UEFI framebuffer console** is on by default. Turn it off to omit the framebuffer renderer. For headless builds, enable **Serial-only console** to omit display and PS/2 keyboard support and use COM1 at 115200 baud (8N1).

Use `make CONFIG=path/to/config` for a named configuration.

Run `make size-report` to compare your ELF with a default build from the same checkout.

</details>

<details>
<summary>Build a BIOS and UEFI bootable ISO</summary>

Install both GRUB platform packages for a hybrid image. GRUB uses the platform modules available when it builds the ISO.

```sh
sudo apt install grub-common grub-pc-bin grub-efi-amd64-bin mtools xorriso
make os-iso
```

The image is `build/baremetal-os.iso`. If you added a GRUB platform after building it, run `make -B os-iso` to rebuild it. To use the ELF or ISO with the run instructions above, run them from the `build/` directory.

</details>

<details>
<summary>Build and boot a native UEFI disk image without GRUB</summary>

The optional native loader boots without GRUB. Install `gdisk` and `mtools`, then run `make os-uefi`. This creates `build/baremetal-os-uefi.img`, a GPT disk image with an EFI System Partition. Secure Boot must be disabled.

```sh
qemu-system-x86_64 -m 128M -smp 4 -nic none \
  -bios /usr/share/ovmf/OVMF.fd \
  -drive format=raw,file=build/baremetal-os-uefi.img \
  -display none -serial stdio -monitor none
```

Configured bundled apps and startup scripts are included as on the ISO. Use `make os-uefi INITRAMFS=path/to/ramfs.tar` for a custom archive, up to 64 MiB. The native loader accepts the kernel ELF64 at `BOOT/KERNEL.ELF` and an optional `BOOT/RAMFS.TAR`. Its EFI application is `EFI/BOOT/BOOTX64.EFI`.

</details>

<details>
<summary>Run tests and benchmarks</summary>

Run the CI suite with `make test`, or a focused target such as `make test-fat32`. Tests use an isolated standard build when your configuration differs. Besides the build and ISO tools above, install QEMU, OVMF, `qemu-img`, `sgdisk`, `dosfstools`, `e2fsprogs`, `socat`, and a C compiler with libc headers.

Run `make test-optional-drivers` to check the default kernel for unwanted drivers and boot separate builds with USB hubs, AZERTY, USB Ethernet and RTL8139.

Use `make test-pci-mmio-full` for the firmware and device matrix, `make test-native-storage-full` for NVMe and AHCI, `make test-exec` for multi-page programs, and `make test-http-full` for TCP and HTTP failure cases.

`make bench-workspace` measures boot, idle CPU, ext2 copies, and rendering in disposable KVM guests. Results go to `build/workspace-benchmark/`. Use `make bench-ext2` or `make bench-network` for focused measurements. Benchmarks are excluded from `make test` and CI.

</details>

## Documentation

- [Console commands and RAM files](docs/console.md)
- [Disk setup, GPT, ext2, and FAT32](docs/storage.md)
- [IPv4 setup, Ethernet commands, HTTP and TFTP](docs/networking.md)
- [Optional applications](docs/applications.md)
- [Run with libvirt or Proxmox VE](docs/virtualization.md)
- [Developer guide](docs/developers.md)

## Credits

Bootstrap and drivers adapted from Alexey Fateev's [llm.asm (MIT)](https://github.com/alesha-pro/llm.asm).
