# Disk storage

Use `disk list` to see the available drives. Numbers are stable when devices
are absent or drivers are disabled in `make menuconfig`. Commands without a
disk argument use the first available drive in the table.

VirtIO Block, NVMe and SATA AHCI are enabled by default. For legacy IDE,
enable **Drivers → IDE/ATA storage** or set `ATA=y` in `.config`.

| Disk | Controller | Supported device |
| --- | --- | --- |
| `disk0` | PIIX3 IDE | Primary master |
| `disk1` | Modern VirtIO block | First supported disk |
| `disk2` | PCIe NVMe | First supported namespace on the first mapped controller |
| `disk3` | SATA AHCI | First supported direct ATA disk on the first mapped controller |

The kernel uses 512-byte logical sectors. NVMe transfers use one I/O queue
and a 4 KiB DMA page. AHCI requires an active SATA link and LBA48 DMA.
Optical drives, port multipliers, hotplug and 4 KiB logical sectors are
unsupported. A lost completion takes the disk offline until reboot.

For QEMU, choose one of these examples. Use `format=qcow2` for a QCOW2 image.

```sh
# Legacy IDE on the PC machine (requires ATA=y)
-drive file=disk.raw,if=ide,index=0,format=raw
# Modern virtio-blk
-drive file=disk.raw,if=none,id=vd,format=raw -device virtio-blk-pci,drive=vd,disable-legacy=on
# NVMe
-drive file=disk.raw,if=none,id=nv,format=raw -device nvme,drive=nv,serial=BMOS01
# SATA on Q35
-machine q35 -drive file=disk.raw,if=none,id=sata,format=raw -device ide-hd,drive=sata,bus=ide.0
```

`make test-native-storage` checks binary copies between NVMe and AHCI
ext2 volumes, including a return trip through `/ram`. `make test-native-storage-full` also exercises native UEFI
boot and FAT32 writes on both, read errors and an unsupported NVMe format.

## Disk commands

| Command                                | Action                                              |
| -------------------------------------- | --------------------------------------------------- |
| `disk list`                            | List usable disks and detect partition filesystems. |
| `df [-h] [--] [PATH]`                  | Show used and available space on mounted disks.     |
| `disk info [diskN]`                    | Show the disk model and capacity.                   |
| `disk crc32 [diskN] LBA`               | Checksum one sector by its zero-based decimal LBA.  |
| `disk gpt [diskN]`                     | List partitions and identify the GPT copy in use.   |
| `disk check [PATH]`                    | Count orphaned FAT32 clusters.                      |
| `disk repair [PATH]`                   | Reclaim unreferenced FAT32 clusters.                |
| `mount`                                | List mounted volumes.                               |
| `mount [-o ro] diskNpM /NAME`          | Detect and mount a FAT32 or ext2 partition.         |
| `mount -t fat32 [-o ro] diskNpM /NAME` | Select FAT32 explicitly.                            |
| `mount -t ext2 [-o ro] diskNpM /NAME`  | Select ext2 explicitly.                             |
| `umount /NAME`                         | Flush and unmount a named volume.                   |

`disk list` keeps GPT partition numbers, including gaps, and falls back to the backup GPT if needed. Use `mount -t` to select the filesystem driver explicitly and `-o ro` for read-only access. Writable mounts require a device that can flush writes.

`df` shows space on mounted FAT32 and ext2 volumes in KiB. Use `df -h /data` for readable sizes on the filesystem containing `/data`. Ext2 available space excludes reserved blocks. Use `mem` to check the kernel page pool shared by `/ram`.

## Ext2

On Linux, create a 64 MiB ext2 filesystem image.

```sh
mke2fs -t ext2 volume.img 64M
```

Copy the filesystem image into GPT partition 2 of a disk image, then attach that disk as a VirtIO block device (`disk1`). Run these commands in the guest.

```sh
mount disk1p2 /ext
echo "Saved on ext2" > /ext/note.txt
cat /ext/note.txt
umount /ext
```

**Supported ext2 formats and features.** Bare Metal OS supports ext2 volumes with 1, 2, or 4 KiB blocks and 128- or 256-byte inodes. Writable features include `filetype`, `sparse_super`, `large_file`, `resize_inode`, `ext_attr`, and `dir_index`. Editing an indexed directory converts it to linear records. Existing extended attributes are preserved. Linux handles ACLs.

**Files and paths.** `cp` streams large files and preserves holes between ext2 volumes at the destination block size. Writes beyond 2 GiB − 1 require `large_file`. Names are case-sensitive. `mv` works within one volume. Leave a directory tree before moving it. File replacement, cross-directory moves, and link-count changes use the guest’s UTC hardware clock. See [console commands](console.md) for links, `stat`, and `truncate`.

**Recovery.** Unmount, reboot, or halt before removing a writable volume. After a power cut or write error, run `e2fsck` offline before mounting it writable again. For an interrupted move, check both paths and `lost+found`.

Run `make test-ext2` for core checks, `make test-ext2-extended` for more recovery cases, or `make bench-ext2` for sequential read timings on KVM.

## FAT32 example

This example assumes GPT partition 1 on a VirtIO disk contains a FAT32 volume.

File commands work in existing FAT32 directories with ASCII 8.3 names. You can read and replace files through short aliases such as `LONGFI~1.TXT`. Use `mkdir PATH` to create one directory with an 8.3 name. Use `rm PATH` to remove a file or an empty directory. FAT32 entries with long-name records or the read-only attribute are protected from removal, as are the current directory and its ancestors.

`mv` renames writable files within the same directory. Use an unused 8.3 name in a directory with no live long-name entries.

```sh
mount disk1p1 /disk
cd /disk
echo "Saved on disk" > note.txt
mkdir projects
ls
cat note.txt
cp note.txt /ram/note.txt
rm projects
cd /
umount /disk
```

GPT partition numbers start at 1. Use `mount disk1p2 /backup` for a second partition on the same disk. `disk check` and `disk repair` default to `/disk`. To select another volume, pass its mount point, such as `/backup` or `/backup/`.

FAT32 records creation and last-write timestamps using the RTC calendar in UTC.
FAT stores no timezone. Last-write time has two-second resolution. Writes also
update the access date. If the clock is unavailable or outside 1980–2107, new
entries use midnight on 1 January 1980 and replacements keep existing timestamps.
