#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C
source tests/qemu_serial.sh
enabled=$1
default=$2
files=$(mktemp -d)
trap 'find "$files" -depth -delete' EXIT
cp "$default/edit" "$files/edit"
cp "$default/user-fixture-spin" "$files/spin"

cat > "$files/upper.c" <<'C'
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
C
cat > "$files/args.c" <<'C'
int visits = 0;
int fib(int n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
int main(int argc, char **argv) {
    visits++;
    if (argc != 2 || argv[argc] != 0 || fib(10) != 55) return 9;
    write_stdout(argv[1], strlen(argv[1]));
    write_stdout("\n", 1);
    return visits;
}
C
printf 'int main(void) {\nreturn missing;\n}\n' > "$files/fail.c"
printf 'int main(void) { int z = 0; return 42 / z; }\n' > "$files/div.c"
printf 'int main(void) { int *p = 0; return *p; }\n' > "$files/oob.c"
printf 'int main(void) { for (;;) {} }\n' > "$files/loop.c"
printf 'char padding[432]; int main(void) { return 0; }\n' > "$files/sector.c"
cat > "$files/strings.c" <<'C'
char plain[] = "abc";
char embedded[] = "A\0B";
char padded[8] = "abc";
char exact[3] = "x\0y";
int main(void) {
    char local[5] = "A\0B";
    char shortbuf[2] = "abc";
    if (sizeof(plain) != 4 || plain[3] != 0) return 1;
    if (sizeof(embedded) != 4 || embedded[2] != 'B') return 2;
    if (padded[2] != 'c' || padded[4] != 0 || padded[7] != 0) return 3;
    if (exact[2] != 'y' || local[2] != 'B' || local[4] != 0) return 4;
    if (sizeof("") != 1 || sizeof("hello") != 6) return 5;
    if (sizeof("a\0" "bc") != 5 || sizeof("\n\t") != 3) return 6;
    return shortbuf[1] != 'b';
}
C
cat > "$files/casts.c" <<'C'
char padding[300];
char bytes[2] = {17, 23};
int main(void) {
    int x = 300;
    unsigned char *p = (unsigned char *)bytes;
    if ((unsigned char)x++ != 44 || x != 301) return 1;
    if ((unsigned char)-1 != 255 || (unsigned char)256 != 0) return 2;
    if ((char *)p != bytes || p[1] != 23) return 3;
    return (int)300 != 300;
}
C
printf 'int main(void) { char a[4294967297]; return sizeof(a); }\n' > "$files/dim.c"
printf 'int main(void) { char a[1][4294967297]; return sizeof(a); }\n' > "$files/dim2.c"
printf 'char a[24560]; int main(void) { return strlen(""); }\n' > "$files/full.c"
cat > "$files/concurrent.c" <<'C'
int counter = 0;
int main(void) {
    counter++;
    for (int i = 0; i < 80; i++)
        write_stdout("01234567890123456789012345678901234567890123456789012345678901234\n", 64);
    return counter;
}
C
printf BMTCEX01 > "$files/truncated"
printf BMTCEX02 > "$files/version"
# A structurally valid image with a HALT instruction.
{ printf 'BMTCEX01\001\000\000\000\020'; head -c 35 /dev/zero; } > "$files/valid"
head -c 47 "$files/valid" > "$files/bad-length"
cp "$files/valid" "$files/bad-entry"
printf '\001' | dd of="$files/bad-entry" bs=1 seek=16 conv=notrunc status=none
cp "$files/valid" "$files/bad-opcode"
printf '\377\377\377\377' | dd of="$files/bad-opcode" bs=1 seek=24 conv=notrunc status=none
# Emit a source whose compiled image spans multiple pages.
{
    printf 'int main(void) { int x = 0;\n'
    printf 'x++;\n%.0s' {1..580}
    printf 'return x == 580 ? 0 : 1; }\n'
} > "$files/large.c"
tar --format=ustar -cf "$files/apps.tar" -C "$files" \
    edit spin upper.c args.c fail.c div.c oob.c loop.c sector.c concurrent.c large.c \
    strings.c casts.c dim.c dim2.c full.c valid truncated version bad-entry bad-length bad-opcode

truncate -s 7M "$files/ext"
mke2fs -q -F -t ext2 -b 1024 "$files/ext"
truncate -s 40M "$files/fat"
mkfs.fat -F32 -s 1 "$files/fat" >/dev/null
truncate -s 50M "$files/disk"
sgdisk -n 1:2048:+7M -n 2:0:+40M "$files/disk" >/dev/null
dd if="$files/ext" of="$files/disk" bs=1M seek=1 conv=sparse,notrunc status=none
dd if="$files/fat" of="$files/disk" bs=1M seek=8 conv=sparse,notrunc status=none

command() {
    printf '%s\r' "$1" >&"$serial_write"
}

check() {
    command "$1"
    expect_serial "$2"
    job_id=${BASH_REMATCH[1]:-}
    expect_serial 'baremetal> '
}

first_boot() {
    local first second
    expect_serial 'baremetal> '
    check 'tinyc --help' 'Usage: tinyc'
    check 'tinyc /ram/strings.c' 'Program exited with status 0'
    check 'tinyc /ram/casts.c' 'Program exited with status 0'
    check 'tinyc /ram/dim.c' 'Invalid array dimension'
    check 'tinyc /ram/dim2.c' 'Invalid array dimension'
    check 'tinyc /ram/full.c' 'Static data buffer full'
    command 'edit /ram/status.c'
    expect_serial '\^U Paste'
    printf 'int main(void) { return 7; }\017\r' >&"$serial_write"
    expect_serial 'Saved'
    printf '\030' >&"$serial_write"
    expect_serial 'baremetal> '
    check 'tinyc /ram/status.c' 'Program exited with status 7'
    check 'echo hello | tinyc /ram/upper.c' $'\nHELLO\r?\n'
    check 'mount disk0p1 /ext' 'Ext2 mounted read-write'
    check 'cd /ram' 'cd /ram'
    check 'tinyc upper.c -o /ext/upper' 'Program exited with status 0'
    check 'mount disk0p2 /fat' 'FAT32 mounted'
    check 'tinyc upper.c -o /fat/upper' 'Program exited with status 0'
    check 'tinyc sector.c -o /ext/sector' 'Program exited with status 0'
    check 'wc -c /ext/sector' '512 /ext/sector'
    check 'tinyc /ram/upper.c -o /ram/./upper.c' 'source and output refer to the same file'
    check 'tinyc /ram/fail.c -o /ext/upper' 'Line 2: Undefined identifier'
    check 'echo hello | tinyc /ram/upper.c -o /ext/upper' 'requires a foreground command'
    check 'tinyc /ram/upper.c -o /ext/upper > /ram/untouched' 'requires a foreground command'
    check '/ram/untouched' 'File not found'
    check 'tinyc /ram/upper.c -o /ext/upper &' 'requires a foreground command'
    check 'tinyc /ram/args.c -o /ram/args' 'Program exited with status 0'
    check '/ram/args first' $'\nfirst\r?\nProgram exited with status 1'
    check '/ram/args second' $'\nsecond\r?\nProgram exited with status 1'
    check 'tinyc /ram/concurrent.c -o /ram/concurrent' 'Program exited with status 0'
    check '/ram/concurrent &' 'Started job ([0-9]+) '
    first=${job_id}
    check '/ram/concurrent &' 'Started job ([0-9]+) '
    second=${job_id}
    check "fg $first" 'Program exited with status 1'
    check "fg $second" 'Program exited with status 1'
    check 'tinyc /ram/div.c > /ram/data' 'Division by zero'
    check 'wc -c /ram/data' '0 /ram/data'
    check 'tinyc /ram/oob.c' 'Memory out of bounds'
    check 'tinyc /ram/loop.c' 'Step limit exceeded'
    check 'tinyc /ram/large.c -o /ext/large' 'Program exited with status 0'
    check '/ext/large' 'Program exited with status 0'
    command '/ram/spin | /ext/upper'
    expect_serial $'\nSPINNING\r?\n'
    printf '\003' >&"$serial_write"
    expect_serial 'Interrupted'
    expect_serial 'baremetal> '
    for image in truncated version bad-entry bad-length; do
        check "/ram/$image" 'Invalid or unsupported Tiny C executable header'
    done
    check '/ram/bad-opcode' 'Invalid instruction pointer'
}

second_boot() {
    expect_serial 'baremetal> '
    check 'mount disk0p1 /ext' 'Ext2 mounted read-write'
    check 'cd /ext' 'cd /ext'
    check 'echo persisted | ./upper > /ext/out' 'Program exited with status 0'
    check 'cat /ext/out' $'\nPERSISTED\r?\n'
    check './large' 'Program exited with status 0'
    check './sector' 'Program exited with status 0'
    check 'mount disk0p2 /fat' 'FAT32 mounted'
    check 'echo fat | /fat/upper' $'\nFAT\r?\n'
}

disabled_boot() {
    expect_serial 'baremetal> '
    check '/ram/valid' 'Tiny C execution is disabled'
}

run_guest 'Tiny C shell and compiler' 2 64M first_boot -kernel "$enabled/baremetal-os.elf" \
    -initrd "$files/apps.tar" -drive "file=$files/disk,if=ide,format=raw"
run_guest 'Tiny C executables after reboot without source' 1 64M second_boot \
    -kernel "$enabled/baremetal-os.elf" -drive "file=$files/disk,if=ide,format=raw"
run_guest 'Tiny C disabled' 1 64M disabled_boot -kernel "$default/baremetal-os.elf" -initrd "$files/apps.tar"
