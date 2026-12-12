#!/bin/sh
# Run from the repository root with an x86-64 System V toolchain.
set -eu
out=build/examples/c
mkdir -p "$out"
nasm -f elf64 -Isrc/ examples/c/start.asm -o "$out/start.o"
gcc -m64 -Os -ffreestanding -fPIE -fno-stack-protector -mno-red-zone \
    -mgeneral-regs-only -Wall -Wextra -c examples/c/upper.c -o "$out/upper.o"
ld -m elf_x86_64 -T examples/c/app.ld "$out/start.o" "$out/upper.o" -o "$out/upper"
tar --format=ustar -cf "$out/upper.tar" -C "$out" upper
