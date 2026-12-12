# Bare Metal OS

[![Kernel tests](https://github.com/melroy89/baremetal-os/actions/workflows/boot-smoke.yml/badge.svg)](https://github.com/melroy89/baremetal-os/actions/workflows/boot-smoke.yml)

Bare Metal OS is a small operating system written in x86-64 assembly and designed for speed and simplicity. It boots directly to an interactive text console and idles the CPU while waiting for input.

**Key features**

- Fast direct kernel boot in QEMU/KVM, plus ISO boot on BIOS and UEFI.
- Preemptive multicore scheduling for ring 3 programs up to 64 KiB, with job control via `&`, `jobs`, `fg`, and `kill`.
- VirtIO Block, NVMe, SATA AHCI and optional legacy IDE/ATA storage with GPT partitions, writable ext2 and FAT32, and a built-in RAM filesystem with files up to 64 MiB.
- Browse multiple mounted volumes with `cd` and `ls`, read files with `cat`, and copy them between volumes with `cp`.
- IPv4 networking with `virtio-net` and Intel `e1000` adapters, including DHCP, DNS, `ping`, TFTP transfers over UDP and HTTP downloads over TCP.
- Tools to inspect CPUs, effective clock frequency, memory, and PCI devices.
- Optional `make menuconfig` to select network and storage drivers, set DHCP startup behaviour, and bundle apps into the bootable ISO.

## Download

Download the latest release from [GitHub Releases](https://github.com/melroy89/baremetal-os/releases).

- `baremetal-os.elf` boots directly as a kernel in QEMU/KVM.
- `baremetal-os.iso` boots as a CD/DVD image with BIOS or UEFI firmware.
- `SHA256SUMS` lets you verify the downloads.

![Bare Metal OS running in QEMU/KVM, showing console help, CPU details, and page counts](assets/baremetal-os.png)

## Quick start

Run these commands from the directory containing the downloaded file.

### Run directly with QEMU/KVM

For a quick boot in QEMU/KVM, load the kernel ELF directly with `-kernel`.

```sh
sudo apt install qemu-system-x86
qemu-system-x86_64 -enable-kvm -cpu host -m 64M -smp 1 -nic none \
  -kernel baremetal-os.elf -display none -serial stdio -monitor none
```

This starts one vCPU with 64 MiB of RAM. Use `-smp 4` for four virtual CPUs.

### Boot the ISO

Alternatively, attach `baremetal-os.iso` as a CD/DVD image and boot from it.

- **SeaBIOS** shows the prompt on VGA and serial. Allocate 64 MiB of RAM.
- **UEFI (OVMF)** shows the prompt on a supported framebuffer supplied by GRUB. Select x86-64 UEFI firmware with Secure Boot disabled and allocate 128 MiB of RAM. Use the VM's serial console if the display or PS/2 keyboard is unavailable.

This QEMU command boots the ISO with SeaBIOS and opens the serial console in your terminal.

```sh
qemu-system-x86_64 -m 64M -nic none -cdrom baremetal-os.iso \
  -display none -serial stdio -monitor none
```

For UEFI, install `ovmf` (`ovmf-generic` on Ubuntu 26.04). Replace `-m 64M` with `-m 128M` and add `-bios /usr/share/ovmf/OVMF.fd`. The firmware path may vary by distribution.

## Console quick reference

The console starts at `/`. Run `help` for commands or `ls` to see available volumes.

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

**↑/↓** history · **Tab** complete · **Ctrl+L** clear · **Ctrl+C** cancel

## Documentation

- [Console commands and RAM files](docs/console.md)
- [Disk setup, GPT, ext2, and FAT32](docs/storage.md)
- [IPv4 setup, Ethernet commands, HTTP and TFTP](docs/networking.md)
- [Optional applications](docs/applications.md)
- [Run with libvirt or Proxmox VE](docs/virtualization.md)
- [Developer guide](docs/developers.md)

---

## Build from source

The build uses NASM. On Debian, Ubuntu, or Linux Mint, install the build tools, then run `make` from the project checkout.

```sh
sudo apt install nasm binutils make coreutils
make
```

The kernel is `build/baremetal-os.elf`. Use `make os-run` to build and boot it directly, or `make os-run SMP=4` for four vCPUs. The default uses KVM when available on Linux x86-64 and otherwise uses software emulation. Set `QEMU_ACCEL=tcg` to use software emulation or `QEMU_ACCEL=kvm` to require KVM.

On Apple Silicon, use GNU Make and the x86-64 ELF binutils from Homebrew to build and boot the kernel with software emulation.

```sh
brew install make nasm coreutils x86_64-elf-binutils qemu
gmake os-run LD=x86_64-elf-ld OBJCOPY=x86_64-elf-objcopy
```

### Optional build configuration

With no saved configuration, `make` builds the standard ELF.

Run `make menuconfig`, press **F3** to choose a preset, save to `.config` with **F10**, and run `make` again. This optional editor requires Rust 1.88 or newer and Cargo. Configuration files use one `KEY=y` or `KEY=n` per line.

- **Default** enables VirtIO Block, NVMe and SATA AHCI for storage, plus VirtIO and Intel e1000 for networking.
- **QEMU** uses VirtIO for storage and networking and disables physical CPU boost control.
- **Full image** enables every storage and network driver, including IDE/ATA and Realtek RTL8168H, and builds an ISO with all apps. The startup script remains opt-in.

To use a legacy IDE disk, enable **Drivers → IDE/ATA storage** or set `ATA=y` in `.config`. Existing configurations with `ATA=y` keep IDE support.

**CPU & power** offers optional frequency reporting and Intel/AMD boost control, both enabled by default. Boot preserves firmware settings.

Under **Boot & image**, **UEFI framebuffer console** is on by default. Turn it off to omit the framebuffer renderer. For headless builds, enable **Serial-only console** to omit display and PS/2 keyboard support and use COM1 at 115200 baud (8N1).

Use `make CONFIG=path/to/config` for a named configuration.

Run `make size-report` to compare your ELF with a default build from the same checkout.

### Build a BIOS and UEFI bootable ISO

Install both GRUB platform packages for a hybrid image. GRUB uses the platform modules available when it builds the ISO.

```sh
sudo apt install grub-common grub-pc-bin grub-efi-amd64-bin mtools xorriso
make os-iso
```

The image is `build/baremetal-os.iso`. If you added a GRUB platform after building it, run `make -B os-iso` to rebuild it. To use the ELF or ISO with the run instructions above, run them from the `build/` directory.

### Build a native UEFI image

The optional native loader boots without GRUB. Install `gdisk` and `mtools`, then run `make os-uefi`. This creates `build/baremetal-os-uefi.img`, a GPT disk image with an EFI System Partition. Secure Boot must be disabled.

```sh
qemu-system-x86_64 -m 128M -smp 4 -nic none \
  -bios /usr/share/ovmf/OVMF.fd \
  -drive format=raw,file=build/baremetal-os-uefi.img \
  -display none -serial stdio -monitor none
```

Configured bundled apps and startup scripts are included as on the ISO. Use `make os-uefi INITRAMFS=path/to/ramfs.tar` for a custom archive, up to 64 MiB. The native loader accepts the kernel ELF64 at `BOOT/KERNEL.ELF` and an optional `BOOT/RAMFS.TAR`; its EFI application is `EFI/BOOT/BOOTX64.EFI`.

### Run the tests

Run the CI suite with `make test`, or a focused target such as `make test-fat32`. Tests use an isolated standard build when your configuration differs. Tests that attach legacy IDE disks use a separate kernel with `ATA=y`. Besides the build and ISO tools above, install QEMU, OVMF, `qemu-img`, `sgdisk`, `dosfstools`, `e2fsprogs`, `socat`, and a C compiler with libc headers.

Use `make test-pci-mmio-full` for the firmware and device matrix, `make test-native-storage-full` for NVMe and AHCI, `make test-exec` for multi-page programs, and `make test-http-full` for TCP and HTTP failure cases.

Manual benchmarks: `make bench-workspace` measures boot, idle CPU, ext2 copies, and rendering in disposable KVM guests; results go to `build/workspace-benchmark/`. Use `make bench-ext2` or `make bench-network` for focused measurements. Benchmarks are excluded from `make test` and CI.

### Kernel overview

Multiboot 1 switches from 32-bit to x86-64; native UEFI enters in 64-bit mode. Both support up to 16 GiB of RAM. RAM files prefer high memory; allocations requiring 32-bit addresses stay below the MMIO window.

The kernel sets up paging and CPU exception handlers and starts additional CPUs through the local APIC. When the CPU list is known and enough pages are available, the allocator supplies one 4 KiB stack page per secondary CPU, counted in `mem`. Other boot paths use stack space reserved by the loader. The boot CPU runs the console and sleeps between input interrupts. When IPv4 is enabled, a timer also wakes it to service Ethernet. Storage uses polled I/O.

## Credits

Bootstrap and drivers adapted from Alexey Fateev's [llm.asm (MIT)](https://github.com/alesha-pro/llm.asm).
