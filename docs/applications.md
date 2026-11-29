# Optional applications

To load an application into a running guest, serve its binary from `build/` over TFTP and [download it into `/ram`](networking.md#transfer-files-with-tftp) using the same filename.

| Binary       | Description                                |
| ------------ | ------------------------------------------ |
| `hello`      | Prints `Hello, world!`.                    |
| `hexdump`    | Shows file bytes as hexadecimal and ASCII. |
| `mandelbrot` | Draws an ASCII Mandelbrot fractal.         |

## Run the Hello World program

Build with `make hello` and preload it with `make os-run INITRAMFS=build/hello.tar`.

Run `/ram/hello` from anywhere or `./hello` from `/ram`. It prints `Hello, world!`.

To try `hello` over TFTP, serve `build/hello` as `hello` on the host. In a running guest with QEMU user networking, enter these commands at the Bare Metal OS prompt.

```sh
tftp get 10.0.2.2 hello /ram/hello
/ram/hello
```

## Inspect a binary file with hexdump

Build with `make hexdump` and boot with `make os-run INITRAMFS=build/hexdump.tar`.

```sh
/ram/hexdump /ext/note.txt
/ram/hexdump -s 0x100000000 -n 64 "/ext/sparse file.img"
/ram/hexdump --help
```

The default shows the first 256 bytes. Use `-s` for the offset and `-n` for the length, up to 4,096 bytes. Both accept decimal or `0x` hexadecimal numbers. The dump stops at EOF. Use `--` before a path that starts with a dash.

## Draw an ASCII Mandelbrot fractal

Build with `make mandelbrot` and boot with `make os-run INITRAMFS=build/mandelbrot.tar`. Run `/ram/mandelbrot` to draw the fractal in the console.
