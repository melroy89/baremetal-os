# Developer guide

You can write native x86-64 applications in C or assembly, or write Tiny C programs inside the guest.

Run the host build commands below from the repository root. See the [build instructions](../README.md#build-from-source) for prerequisites.

## Compile and run with Tiny C

Enable **Tiny C** under **Boot & image** in `make menuconfig`. In the guest, use `edit /ram/upper.c` to save the [Tiny C pipe filter example](applications.md#compile-c-inside-bare-metal-os), then try it at the shell.

```sh
echo hello | tinyc /ram/upper.c
tinyc /ram/upper.c -o /ram/upper
echo hello | /ram/upper
```

The first command compiles and runs the source immediately. The second saves a bytecode executable, which the third runs directly. Tiny C supports an integer-based C subset and provides `read_stdin` and `write_stdout` for filters. Use the host toolchain below to build native x86-64 apps.

## Write a pipe filter in C

The [upper example](../examples/c/upper.c) reads from a pipe, converts ASCII letters to uppercase and writes the result. To try it on Linux with x86-64 GCC, NASM and GNU binutils, run these commands on the host.

```sh
sh examples/c/build.sh
make os-run INITRAMFS=build/examples/c/upper.tar
```

At the guest prompt, try both direct output and redirection.

```sh
echo Hello | /ram/upper
echo Hello | /ram/upper > /ram/out
cat /ram/out
```

Both the first and last commands print `HELLO`. Edit `upper.c` to change the transformation, then rebuild the archive and boot again.

### How C reaches the kernel

- [The build script](../examples/c/build.sh) compiles freestanding C. There is no hosted C library. Use `write_stdout` for output and `read_stdin` for piped input. A read returns a byte count, zero at EOF or a negative value on failure. Process only the returned bytes.
- [The startup code](../examples/c/start.asm) aligns the stack, calls `main` and passes its return value to the kernel as the exit status. You can also declare `int main(int argc, char **argv)`. The first argument is the program path.
- [The linker script](../examples/c/app.ld) puts the executable header first and links at the address expected by the loader. The guest runs the resulting `upper` binary. The intermediate ELF objects stay on the host.

### Common pitfalls

- Keep local buffers small. The main thread has a 4 KiB stack shared with arguments and call frames. Reads accept up to 512 bytes per call. The image is read-only, so the example rejects mutable global and static data at link time.
- Use `/ram/upper` or `./upper` to avoid name collisions. The shell checks built-in commands before searching the current directory and `/ram`.
- For a custom kernel configuration, boot the actual image with `make os-run`. Test targets can build separate kernels with default options or legacy IDE enabled.
- Check [user_abi.inc](../src/user_abi.inc) for register assignments and return values before adding a syscall wrapper. Bare Metal OS uses its own syscall numbers with `int 0x80`.

## Build a versioned program in assembly

Save this minimal program as `program.asm` in the repository root. It exits with status 0.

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

Assemble it, package it in a boot archive and start QEMU.

```sh
nasm -f bin -Isrc/ program.asm -o program
tar --format=ustar -cf program.tar program
make os-run INITRAMFS=program.tar
```

At the guest prompt, run `/ram/program`. The console should print `Program exited with status 0`.

### Choose a mode

- `USER_EXEC_JOB` (0) supports pipes, redirection and background jobs. Each write can span image pages and carry up to 4 KiB.
- `USER_EXEC_TERMINAL` (1) gives a foreground app access to the keyboard, display and growing heap used by the editor.

### Executable layout

The `USER_EXEC` macro emits a 16-byte header. The complete file, including the header, can be up to 64 KiB.

| Byte offset | Size    | Value                       |
| ----------- | ------- | --------------------------- |
| 0           | 8 bytes | ASCII signature `BMEXEC01`  |
| 8           | 4 bytes | Mode, little-endian         |
| 12          | 4 bytes | Entry offset, little-endian |

Entry and worker offsets count from the start of the file and must point past the header into the image. The loader maps the image read-only at `USER_EXEC_BASE`. Stack and work pages are writable and non-executable.

The kernel also accepts flat binaries up to 4 KiB and the original `BMTEXT01` terminal images. See [the application ABI](../src/user_abi.inc) and [a multi-page program](../tests/exec_fixture.asm).

## Tiny C executable layout

With **Tiny C** enabled, the launcher recognizes the `BMTCEX01` header
during normal command lookup. The file contains bytecode for the Tiny C
VM and its initial data. The launcher maps the file read-only and
non-executable, then runs the VM in a scheduled ring-3 job.

| Byte offset | Size | Meaning                                                       |
| ----------- | ---- | ------------------------------------------------------------- |
| 0           | 8    | ASCII signature `BMTCEX01`.                                   |
| 8           | 4    | Number of 8-byte instructions.                                |
| 12          | 4    | Initial data size in bytes, including the 16-byte null guard. |
| 16          | 4    | Entry instruction index.                                      |
| 20          | 4    | Reserved, zero.                                               |

Integer fields are little-endian. Instructions follow the header,
then the initial data. The file length must match the declared sizes.
The VM creates a fresh mutable data arena on each launch. Firmware and
kernel addresses are outside that arena.
