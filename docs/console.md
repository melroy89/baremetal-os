# Console commands

Type `help` at the `baremetal>` prompt for the full list of default commands.
`ls` shows size in bytes or binary units (KiB, MiB, and larger), modification time, and name. A dash marks an unavailable value or directory size. Ext2 and archive timestamps use UTC. FAT32 displays the calendar time stored on disk.

The on-screen console uses VGA on BIOS and a supported framebuffer on UEFI. If the screen or keyboard is unavailable, use an ANSI-compatible serial terminal at least 80 columns wide.

## Keyboard and shortcuts

The default kernel accepts PS/2 keyboards and directly connected USB HID boot keyboards. Connect USB devices before boot. Hotplug is unsupported.

In `make menuconfig`, select the options you need, save with **F10** and rebuild with `make`.

- **Drivers → USB 2.0 hubs (xHCI)** scans one hub tier. Each controller supports up to four devices, including hubs and [USB Ethernet adapters](networking.md#choose-an-adapter).
- **Boot & image → French AZERTY keyboard** switches PS/2 and USB keyboards from US to French. Use **Right Alt** for AltGr. Press the circumflex or diaeresis key followed by a vowel to compose an accent, or press **Space** after the accent to enter it literally.

Serial input uses the host terminal's layout. Serial-only builds omit keyboard support.

| Keys                                   | Action                                                                               |
| -------------------------------------- | ------------------------------------------------------------------------------------ |
| **Left**, **Right**, **Home**, **End** | Move the cursor. **Ctrl+A** and **Ctrl+E** also move to the start and end.           |
| **Backspace**, **Delete**              | Erase before or after the cursor.                                                    |
| **Up**, **Down**                       | Recall up to 16 commands. Going past the newest entry restores the draft and cursor. |
| **Ctrl+W**, **Ctrl+U**, **Ctrl+K**     | Erase the preceding word, to the start, or to the end, respectively.                 |
| **Ctrl+L**                             | Clear the visible screen and redraw the draft. Keeps scrollback.                     |
| **Ctrl+D**                             | Delete forward in a draft. At an empty prompt, halt cleanly.                         |
| **Ctrl+C**                             | Cancel a draft, program, `cat`, `echo`, `cp`, `mv`, `http get` or `tftp`.            |
| **Tab**                                | Complete a command, path, or mount partition using the text before the cursor.       |
| **Ctrl+R**, serial **BREAK**           | Request a clean reboot after cancelling or finishing the current operation.          |
| **Page Up**, **Page Down**             | Browse up to 256 rows of on-screen scrollback.                                       |

Long lines scroll horizontally and can be up to 1,023 bytes. In a serial session, use your terminal’s scrollback. File updates continue once they can no longer be cancelled safely.

## System and session

| Command                | Action                                                                  |
| ---------------------- | ----------------------------------------------------------------------- |
| `help`                 | Show console commands.                                                  |
| `info`                 | Show started CPUs and usable RAM.                                       |
| `cpu`                  | Show the boot CPU model and capabilities.                               |
| `clock`                | Show TSC MHz and sampled effective core MHz when supported.             |
| `turbo [on\|off]`      | Show boost permission or permit/disable boost on all online cores.      |
| `wrap [on\|off]`       | Use word or column wrapping for display output; show the current mode.  |
| `cpu ping`             | Check which secondary CPUs respond.                                     |
| `mem`                  | Show used and free 4 KiB pages.                                         |
| `memmap`               | Show the Multiboot memory map.                                          |
| `lspci`                | List PCI addresses, IDs, and classes.                                   |
| `lspci --all`          | Probe every PCI function, including slots without function 0.           |
| `time COMMAND`         | Show elapsed milliseconds for one foreground built-in or app.           |
| `uptime`               | Show time since boot.                                                   |
| `log`                  | Show boot milestones.                                                   |
| `history`              | Show up to 16 recent commands, oldest first, including this invocation. |
| `version`              | Show the kernel version and build ID.                                   |
| `clear`                | Clear the console and on-screen scrollback.                             |
| `reboot`               | Restart the guest.                                                      |
| `halt`, `quit`, `exit` | Power off the guest.                                                    |

Display output wraps by word by default; overlong words wrap by column. Editing, terminal apps, frames, and serial output are unaffected.

`clock` samples the active core for about 20 ms and reports its average effective MHz, including interrupt time. TSC MHz is a separate timing rate. Effective MHz is `n/a` without usable counters or inside a recognised VM.

`turbo` shows the local boost permission and any requested setting. `turbo on|off` changes only Intel/AMD boost permission; it leaves power preferences and performance limits unchanged. Firmware settings are preserved at boot. Partial or unconfirmed updates are reported. Physical boost control is unavailable in recognised VMs; under KVM the host controls it. These optional commands are selected under **CPU & power** in `menuconfig`.

## Disk storage

Use `disk list` to find partition names, then mount one with a command such as `mount disk1p1 /src`. The shell detects FAT32 and ext2 automatically.

Use `df` to see disk space in KiB or `df -h /data` for human-readable sizes on the filesystem containing `/data`.

See the [storage guide](storage.md) for mount options and disk commands.

## Ethernet

DHCP starts automatically when the selected Ethernet driver initializes and DHCP at boot is enabled. Use `net info` to check the address and `ping HOST` to check connectivity. Use `net static` for manual addressing or `net off` for raw Ethernet.

Use `http get URL LOCAL_PATH` for a plain HTTP download or `tftp get` and `tftp put` for TFTP transfers. See the [networking guide](networking.md) for setup and examples.

## Files and directories

The console starts at `/`. Use `ls` there to see mounted volumes, or `cd /ram` to work with temporary files. Relative paths start in the current directory: `cat hello.txt` and `cat ./hello.txt` refer to the same file. Bare app names search registered commands, the current directory, then `/ram`. Use `./app` or an explicit path to select a particular file. Tab completes command names and path operands, including after app options, pipes, and redirection.

| Command                          | Action                                                      |
| -------------------------------- | ----------------------------------------------------------- |
| `ls [PATH]`                      | List the current directory or `PATH`.                       |
| `cd PATH`                        | Change directory. Use `cd ..` to go up.                     |
| `pwd`                            | Show the current directory.                                 |
| `cat PATH`                       | Print a file.                                               |
| `source PATH`                    | Run commands from a file in the current shell.              |
| `wc [-lwc] [FILE]`               | Count lines, words, and bytes from a file or pipe.          |
| `grep [-Fn] [--] PATTERN [FILE]` | Print lines containing literal text from a file or pipe.    |
| `echo [TEXT]`                    | Print text and a newline.                                   |
| `echo [TEXT] > PATH`             | Write text and a newline to a file. Use `>>` to append.     |
| `cp SOURCE DEST`                 | Copy a file between or within mounted volumes.              |
| `touch PATH`                     | Create an empty file. Existing files stay unchanged.        |
| `mkdir PATH`                     | Create one directory on a writable FAT32 or ext2 volume.    |
| `mv SOURCE DEST`                 | Rename or move an entry within one volume.                  |
| `ln [-s] SOURCE LINK`            | Create an ext2 hard or symbolic link.                       |
| `readlink PATH`                  | Print an ext2 symbolic link target.                         |
| `stat PATH`                      | Inspect ext2 inode metadata.                                |
| `truncate PATH SIZE`             | Set the length of an ext2 regular file in bytes.            |
| `rm PATH`                        | Remove a file or an empty directory.                        |
| `crc32 FILE`                     | Checksum a whole file on RAM, ext2, or FAT32.               |
| `crc32range OFFSET LENGTH PATH`  | Checksum up to 64 MiB of a file using decimal byte offsets. |

```sh
cd /ram
echo "3 > 2" > comparison.txt
cat comparison.txt
crc32 comparison.txt
rm comparison.txt
```

Double quotes let you include a literal `>` in the text. Files in `/ram` disappear on reboot.

Quote paths containing spaces or shell operators such as `|`, `>`, and `&`. This applies to every command. Inside quotes, use `\"` for a literal double quote and `\\` for a literal backslash.

`grep -n "mount" /ram/setup.sh` prints matching lines with their line numbers. Matching is case-sensitive and literal by default (`-F`). Use `--` before a pattern beginning with a dash. An empty pattern matches every line. An omitted file or `-` reads from a connected pipe. Lines may contain up to 1,024 bytes before the newline. The exit status is 0 for a match, 1 for no match, or 2 for an error.

### Foreground pipelines and output redirection

Use `|` between two foreground jobs, including [your own programs](developers.md). The bundled text tools include `echo`, `cat`, `crc32`, `wc`, `grep`, and optional `hexdump`. `cat`, `crc32`, and `hexdump` accept connected stdin when their file operand is omitted or `-`. On `/ram`, ext2, and FAT32, `> FILE` replaces the contents and `>> FILE` appends at the end. Both create a missing file. A foreground app, a core text tool, or the final pipeline stage can use either operator. Editing and filesystem-changing commands do not support pipes.

```sh
echo "Hello" | wc
cat hello.txt | crc32
hexdump sample.bin | wc -l
grep "mount" /ram/setup.sh | wc -l > /data/count.txt
grep "mount" /ram/setup.sh >> /data/mount.log
wc -c /ram/sample.bin > "byte count.txt"
```

The shell opens the destination before starting the app. A file keeps the bytes written before an interruption or write failure. Program exit status and kernel diagnostics appear on the console. Quote paths containing spaces or a literal `>`.

`time cp source.txt copy.txt` or `time /ram/hello` reports elapsed time, including loading, I/O, and output. It does not report CPU time. Pipelines, redirection, background execution, scripts, job foregrounding, and power commands cannot be timed.

### Run commands from a file

Build a script one line at a time, then run it in the current shell.

```sh
echo "mount disk1p1 /data" > /ram/setup.sh
echo "cd /data" >> /ram/setup.sh
source /ram/setup.sh
```

### Temporary RAM files

Writable files in `/ram` grow on demand up to 64 MiB per file, subject to available memory. Files up to 3,980 bytes use one 4 KiB page including metadata. Larger files use additional pages and page tables. Up to 4,096 multi-page files can be mapped at once, including a pending transfer.

Copies and downloads to `/ram` preserve the old file if the operation fails. Allow enough memory to stage a replacement. Redirection publishes each successful write. Removing or shortening a file releases unused pages. Rebooting discards writable RAM files.

### Optional boot archive

To run commands before the first prompt, create `boot/startup.sh` on the host,
enable **Boot & image → Include startup script in ISO** in `make menuconfig`, and rebuild with
`make os-iso`. For example, put `mount disk1p2 /data` on a line to mount your
VirtIO data volume. The option is off by default. A custom boot archive can also
include a root-level `startup.sh`. The shell runs it once using `source`.
Edit the host copy and rebuild for persistent changes.

Create a USTAR archive with root-level files and printable ASCII names up to 99 characters.

```sh
printf 'Hello from RAM\n' > hello.txt
tar --format=ustar -cf ramfs.tar hello.txt
qemu-system-x86_64 -enable-kvm -cpu host -m 64M -nic none \
  -kernel baremetal-os.elf -initrd ramfs.tar -display none -serial stdio -monitor none
```

From source, use `make os-run INITRAMFS=ramfs.tar`. In GRUB, add `module /boot/ramfs.tar` immediately after `multiboot` as the first boot module.

Archive files (like this `hello.txt` example file) are read-only. Removing a writable replacement restores the archived file. For duplicate archive names, the last entry wins.

See [Optional applications](applications.md) for ready-to-build programs and their boot archives.
