#!/usr/bin/env bash
set -euo pipefail

qemu=$1
kernel=$2
pit_kernel=$3
ap_reject_kernel=$4

check_timer() {
    local label=$1 cpu=$2 cpus=$3 used=$4 image=${5:-$kernel} output status=0
    output=$(timeout 15 "$qemu" -machine pc -accel tcg -cpu "$cpu" -smp "$cpus" -m 64M \
        -kernel "$image" -display none -serial stdio -monitor none -nic none \
        -device isa-debug-exit,iobase=0xf4,iosize=4) || status=$?
    printf '%s: %s\n' "$label" "$output"
    [[ $status -eq 33 &&
        ${output//$'\r'/} == *"Scheduling CPUs online: $cpus"$'\n'* &&
        ${output//$'\r'/} == *"Scheduling CPUs used: $used"$'\n'* &&
        $output == *'Scheduler fixture passed'* ]]
}

check_timer 'LAPIC timer' qemu64 1 1
check_timer 'PIT fallback' qemu64,-apic 1 1
check_timer 'PIT fallback after failed LAPIC calibration' qemu64 2 1 "$pit_kernel"
check_timer 'BSP makes progress after AP setup rejection' qemu64 2 1 "$ap_reject_kernel"
check_timer 'Shared ready queue, two CPUs' qemu64 2 2
check_timer 'Shared ready queue, four CPUs' qemu64 4 4
