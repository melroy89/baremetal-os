# Optional applications

Select apps under **Boot & image** in `make menuconfig` to bundle them into an ISO or native UEFI image. Direct ELF boot needs an explicit app archive, as shown below.

Run available apps by name: `edit hello.txt`, `hello`, or `hexdump hello.txt`. Registered commands take priority, followed by files in the current directory and `/ram`. Use `./app` or an explicit path to select a file on RAM, ext2, or FAT32. App file operands are relative to the current directory.

| Binary       | Description                                |
| ------------ | ------------------------------------------ |
| `edit`       | Edits a UTF-8 text file.                   |
| `hello`      | Prints `Hello, world!`.                    |
| `hexdump`    | Shows file bytes as hexadecimal and ASCII. |
| `mandelbrot` | Draws an ASCII Mandelbrot fractal.         |

## Build a versioned program

Ordinary jobs and foreground terminal apps share a 64 KiB executable format, including the header. The kernel also accepts flat binaries up to 4 KiB and the original `BMTEXT01` terminal images.

```nasm
bits 64
default rel
%include "user_abi.inc"
USER_EXEC USER_EXEC_JOB, start

start:
    xor edi, edi
    mov eax, USER_SYS_EXIT
    int USER_SYSCALL_VECTOR
```

Assemble with `nasm -f bin -Isrc/ program.asm -o program`. The 16-byte header contains the eight bytes `BMEXEC01`, a 32-bit mode and a 32-bit entry offset, both little-endian. The entry and worker offsets count from the start of the file and must point past the header into the image. The loader maps the image read-only at `USER_EXEC_BASE`. Stack and work pages are writable and non-executable.

Use mode `USER_EXEC_JOB` (0) for ordinary programs, including pipes, redirection and background jobs. Each write can span image pages and carry up to 4 KiB. Mode `USER_EXEC_TERMINAL` (1) provides the foreground keyboard, display and growing heap used by the editor. See [the ABI](../src/user_abi.inc) and [a multi-page program](../tests/exec_fixture.asm).

## Edit a text file

Build with `make edit`, then boot with `make os-run INITRAMFS=build/edit.tar`. For an ISO, select **Bundle edit** under **Boot & image** in menuconfig. Run `edit PATH` to open a file or start a new one. To install on a mounted disk, use `cp /ram/edit /apps/edit`.

| Keys | Action |
| --- | --- |
| Arrows, Home, End, PgUp, PgDn | Move through the file. |
| Ctrl+O, Enter | Save. Change the filename for Save As. |
| Ctrl+X | Exit. A modified buffer offers save, discard, or cancel. |
| Ctrl+F or Ctrl+W | Find literal text. Accept the previous query to find the next occurrence. |
| Ctrl+K, Ctrl+U | Cut a line and paste. Consecutive cuts collect lines in order. |
| Alt+U, Alt+E | Undo and redo. |
| Ctrl+G | Show additional keys. |
| Ctrl+C | Cancel the current editor prompt. |
| Ctrl+backslash | Force a foreground terminal app to exit, discarding unsaved edits. |

Use an 80×24 or larger UTF-8 serial terminal for Unicode glyphs. Movement is by Unicode code point. Joined emoji may render at a different width depending on the terminal. The local display substitutes unsupported glyphs. Saving preserves tabs, line endings, and an unterminated final line. Disk documents grow with available guest memory. Writable `/ram` files hold up to 64 MiB each. Undo stores up to 64 KiB of edit history.

## Run the Hello World program

From the source checkout, build the app. This creates the `build/hello` binary and the `build/hello.tar` boot archive.

```sh
make hello
```

### Boot with the RAM disk

On the host, start a new guest with the boot archive.

```sh
make os-run INITRAMFS=build/hello.tar
```

At the Bare Metal OS prompt, run `/ram/hello` or use `./hello` from `/ram`. It prints `Hello, world!`. This option works without networking.

Hint: To keep `hello` across reboots, mount a writable volume at `/apps` and run `cp /ram/hello /apps/hello`.

### Download over TFTP

Optionally, load `hello` into a running guest over TFTP. Follow the [host server setup](networking.md#transfer-files-with-tftp), then copy the binary from the source checkout into `~/tftp`.

```sh
cp build/hello "$HOME/tftp/"
```

Download and run `hello` at the Bare Metal OS prompt.

```sh
tftp get 10.0.2.2:6969 hello /ram/hello
hello
```

To use QEMU’s built-in read-only TFTP server, place `hello` in a directory on the host and start QEMU with `-netdev user,id=net0,tftp=/path/to/directory -device e1000,netdev=net0` in place of `-nic none`. Use `10.0.2.2` without `:6969`. On UDP port 69, this address returns `Access violation` if QEMU’s TFTP directory is unset.

## Inspect a binary file with hexdump

Build with `make hexdump` and boot with `make os-run INITRAMFS=build/hexdump.tar`.

```sh
hexdump /ext/note.txt
hexdump -s 0x100000000 -n 64 "/ext/sparse file.img"
hexdump --help
```

The default shows the first 256 bytes. Use `-s` for the offset and `-n` for the length, up to 4,096 bytes. Both accept decimal or `0x` hexadecimal numbers. The dump stops at EOF. Use `--` before a path that starts with a dash.

If a background job runs out of room for its next write, that write waits until you bring the job to the foreground with `fg`.

## Draw an ASCII Mandelbrot fractal

Build with `make mandelbrot` and boot with `make os-run INITRAMFS=build/mandelbrot.tar`. Use `SMP=4` to give the guest four virtual CPUs. You can also copy `build/mandelbrot` to the TFTP directory and download it to `/ram/mandelbrot`.

Run `/ram/mandelbrot` to animate the fractal on up to four CPUs. Press **Ctrl+C** to return to the prompt. Run `/ram/mandelbrot --once` to draw one frame and exit.

To render in the background while you use the shell, start it with `&`.

```sh
mandelbrot &
jobs
fg 1
```

Use the job ID shown by `jobs` in the `fg` command. Bring Mandelbrot to the foreground to display its animation, or use `kill 1` to cancel it from the shell.
