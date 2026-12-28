# Optional applications

Select apps under **Boot & image** in `make menuconfig` to bundle them into an ISO or native UEFI image. Direct ELF boot needs an explicit app archive, as shown below.

Run available apps by name: `edit hello.txt`, `hello`, or `hexdump hello.txt`. Registered commands take priority, followed by files in the current directory and `/ram`. Use `./app` or an explicit path to select a file on RAM, ext2, or FAT32. App file operands are relative to the current directory.

| Binary       | Description                                |
| ------------ | ------------------------------------------ |
| `edit`       | Edits a UTF-8 text file.                   |
| `hello`      | Prints `Hello, world!`.                    |
| `hexdump`    | Shows file bytes as hexadecimal and ASCII. |
| `mandelbrot` | Draws an ASCII Mandelbrot fractal.         |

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

For details on writing your own programs, see the [developer guide](developers.md).

## Compile C inside Bare Metal OS

Enable **Tiny C** under **Boot & image** in menuconfig. To write source in
the guest, also bundle **edit** or supply the editor in an initramfs.
Open a file with `edit /ram/upper.c`, save with **Ctrl+O** and **Enter**,
then exit with **Ctrl+X**.

```c
int main(void) {
    char buf[64];
    int n;
    while ((n = read_stdin(buf, 64)) > 0) {
        for (int i = 0; i < n; i++) {
            if (buf[i] >= 'a' && buf[i] <= 'z') buf[i] -= 'a' - 'A';
        }
        if (write_stdout(buf, n) != n) return 1;
    }
    return n < 0;
}
```

```sh
echo hello | tinyc /ram/upper.c
tinyc /ram/upper.c -o /ram/upper
echo hello | /ram/upper > /ram/out
cat /ram/out
```

`tinyc SOURCE` compiles and runs the saved source immediately.
`tinyc SOURCE -o OUTPUT` saves a Tiny C bytecode executable. It can be
launched by name or path like a native app, using its versioned file
header to select the VM. Save it on a writable mounted volume to keep
it across boots. The destination is replaced only after successful
compilation and publication. Use `-o` from a foreground command without
a pipe or redirection. Use `--` before a source path beginning with a dash.

Tiny C supports an integer-based C subset with functions, control flow,
arrays, and pointers. It accepts up to 64 KiB of source, 4,096 bytecode
instructions, and 24 KiB of static data. Programs run with a 32 KiB data
arena and a 500,000-instruction budget. Use `int main(void)` or
`int main(int argc, char **argv)`. The immediate form passes the source
path as `argv[0]`. Pass additional arguments when running a saved executable.

Each local array can occupy up to 4 KiB. Global arrays and string literals
share the 24 KiB static data limit. A string initializer preserves embedded
zeros. For example, `char data[4] = "A\0B";` stores four bytes including
the final zero. Use `write_stdout(data, sizeof(data))` to send all four
bytes. `strlen(data)` returns 1.

The VM provides `read_stdin(buf, len)`, `write_stdout(buf, len)`, and
small helpers such as `strlen`, `strcmp`, and `memset`. Reads and writes
can return a short count, and errors return a negative value. An
unconnected stdin returns an error. For native x86-64 applications,
see the [freestanding C example](developers.md#write-a-pipe-filter-in-c).

The compiler and VM were adapted from Alexey Fateev's
[llm.asm](https://github.com/alesha-pro/llm.asm/tree/094b7ad6df33294cef7c4dde42788f6a184f21ab/00-engine/baremetal/os).
See the [upstream MIT license](../apps/tinyc/LICENSE).
The compiler also includes upstream fixes for [array bounds](https://github.com/alesha-pro/llm.asm/pull/320),
[global strings](https://github.com/alesha-pro/llm.asm/pull/619),
[local strings](https://github.com/alesha-pro/llm.asm/pull/635),
[`sizeof` on string literals](https://github.com/alesha-pro/llm.asm/pull/637)
and [`unsigned char` casts](https://github.com/alesha-pro/llm.asm/pull/641).
