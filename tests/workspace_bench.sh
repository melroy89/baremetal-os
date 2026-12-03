#!/usr/bin/env bash
# Manual KVM measurements. Never touches an existing VM or disk.
set -euo pipefail
export LC_ALL=C QEMU_TEST_ACCEL=kvm
source tests/qemu_serial.sh
build=${1:-build}
results=${2:-$build/workspace-benchmark}
[[ -r /dev/kvm && -w /dev/kvm ]] || { echo 'KVM access is required.' >&2; exit 1; }
mkdir -p "$results"
files=$(mktemp -d)
trap 'rm -rf -- "$files"' EXIT
{
    git rev-parse HEAD
    git diff --stat
    uname -sr
    lscpu | sed -n '/Model name:/p'
    qemu-system-x86_64 --version | head -1
    nasm -v
    ld --version | head -1
    sha256sum "$build/baremetal-os.elf" "$build/mandelbrot"
    cat "$build/kernel_config.inc"
    for setting in scaling_driver scaling_governor energy_performance_preference; do
        file="/sys/devices/system/cpu/cpufreq/policy0/$setting"
        if [[ -r $file ]]; then printf '%s=' "$setting"; cat "$file"; fi
    done
    printf 'KVM; cpu=host; machine=pc; RAM=128M; serial console; default kernel configuration\n'
    printf 'Copy uses cache=none; guest-visible throughput, not durable media throughput.\n'
    printf 'Mandelbrot includes application startup and serial output. Boot includes QEMU startup.\n'
} > "$results/environment.txt"
printf 'metric\tvcpus\tnetwork\tsample\tvalue\tunit\n' > "$results/samples.tsv"
cp "$build/mandelbrot" "$files/"
tar --format=ustar -cf "$files/apps.tar" -C "$files" mandelbrot
# Deterministic 4 MiB payload and two disposable GPT/ext2 volumes.
awk 'BEGIN {for (i=0;i<65536;i++) printf "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n"}' > "$files/payload"
truncate -s 4194304 "$files/payload"
crc=$(gzip -n < "$files/payload" | tail -c8 | od -An -N4 -tx4 | tr -d ' \n' | tr a-f A-F)
for volume in src dst; do
    truncate -s 16M "$files/$volume.ext"
    mke2fs -q -F -t ext2 "$files/$volume.ext"
    if [[ $volume == src ]]; then debugfs -w -R "write $files/payload /payload" "$files/$volume.ext" >/dev/null 2>&1; fi
done
truncate -s 36M "$files/volumes.disk"
sgdisk -n 1:2048:+16M -n 2:34816:+16M "$files/volumes.disk" >/dev/null
dd if="$files/src.ext" of="$files/volumes.disk" bs=1M seek=1 conv=notrunc status=none
dd if="$files/dst.ext" of="$files/volumes.disk" bs=1M seek=17 conv=notrunc status=none
sample() { printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$cpus" "$network" "$iteration" "$2" "$3" >> "$results/samples.tsv"; }
command() { printf '%s\r' "$1" >&"$serial_write"; expect_serial 'baremetal> '; }
check_bench() {
    expect_serial 'baremetal> '
    sample boot_ms "$(( ($(date +%s%N) - boot_start) / 1000000 ))" ms
    # Let DHCP/startup finish before sampling the entire QEMU process.
    sleep 1
    local before after started elapsed hz
    before=$(awk '{print $14+$15}' "/proc/$qemu_pid/stat")
    started=$(date +%s%N)
    sleep 10
    elapsed=$(( $(date +%s%N) - started ))
    after=$(awk '{print $14+$15}' "/proc/$qemu_pid/stat")
    hz=$(getconf CLK_TCK)
    sample idle_cpu "$(awk -v t="$((after-before))" -v ns="$elapsed" -v hz="$hz" 'BEGIN {printf "%.3f",t*1e11/(ns*hz)}')" percent_one_host_cpu
    [[ $network == none ]] || return 0
    command 'mount disk1p1 /src'
    command 'mount disk1p2 /dst'
    started=$(date +%s%N)
    command 'cp /src/payload /dst/copy'
    elapsed=$(( $(date +%s%N) - started ))
    sample copy_mib_s "$(awk -v ns="$elapsed" 'BEGIN {printf "%.3f",4e9/ns}')" MiB_s
    printf 'crc32range 0 4194304 /dst/copy\r' >&"$serial_write"
    expect_serial "$crc"$'\r?\n'
    expect_serial 'baremetal> '
    command 'rm /dst/copy'
    started=$(date +%s%N)
    printf '/ram/mandelbrot --once\r' >&"$serial_write"
    expect_serial 'Program exited with status 0'
    expect_serial 'baremetal> '
    sample render_ms "$(( ($(date +%s%N) - started) / 1000000 ))" ms
}
for cpus in 1 4; do
    for network in none virtio; do
        netargs=()
        [[ $network == none ]] || netargs=(-netdev user,id=bench,restrict=on -device virtio-net-pci,netdev=bench,disable-legacy=on)
        for iteration in 1 2 3 4 5; do
            boot_start=$(date +%s%N)
            run_guest "workspace $network sample $iteration" "$cpus" 128M check_bench \
                -machine pc -cpu host -kernel "$build/baremetal-os.elf" -initrd "$files/apps.tar" \
                -drive "file=$files/volumes.disk,if=none,id=src,format=raw,cache=none" -device virtio-blk-pci,drive=src,disable-legacy=on \
                "${netargs[@]}"
        done
    done
done
{ head -1 "$results/samples.tsv"; tail -n +2 "$results/samples.tsv" | sort -t $'\t' -k1,1 -k2,2n -k3,3 -k5,5n; } > "$results/sorted.tsv"
awk -F '\t' 'NR>1 {k=$1 FS $2 FS $3; v[k,++n[k]]=$5; unit[k]=$6} END {OFS="\t"; print "metric", "vcpus", "network", "median", "min", "max", "unit"; for(k in n) {m=int((n[k]+1)/2); med=v[k,m]; if(n[k]%2==0) med=(med+v[k,m+1])/2; split(k,p,FS); print p[1],p[2],p[3],med,v[k,1],v[k,n[k]],unit[k]}}' "$results/sorted.tsv" > "$results/summary.tsv"
cat "$results/summary.tsv"
