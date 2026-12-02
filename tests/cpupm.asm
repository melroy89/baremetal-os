; Execute the policy builder with synthetic MSRs; never changes host CPU state.
bits 64
default rel
extern command_clock, cpu_pm_init_core, pm_features, pm_policy
global _start, msr_read_safe, msr_write_safe, g_tsc_hz, timer_ns
global console_write_cstr, console_putc, write_u64, str_eq
global g_smp_apic_base, ap_started, bsp_apic_id, apic_send_ipi, device_irq_return
section .text
%macro check 2
    cmp %1, %2
    je %%ok
    mov edi, 1
    jmp exit
%%ok:
%endmacro
_start:
    ; No feature bits means no MSR accesses.
    mov dword [rel pm_policy], 1
    call cpu_pm_init_core
    check eax, 0
    check dword [rel writes], 0
    ; Intel + turbo/EIST/HWP/EPP; preserve unrelated request fields.
    mov dword [rel pm_features], 63
    call cpu_pm_init_core
    check eax, 1
    check dword [rel writes], 3
    mov rax, [rel request]
    mov rbx, 0x800000000000c808
    check rax, rbx
    bt qword [rel misc], 16
    jnc fail
    bt qword [rel misc], 38
    jc fail
    ; Off caps HWP at guaranteed (100) and disables turbo.
    mov dword [rel pm_policy], -1
    call cpu_pm_init_core
    check eax, 1
    mov rax, [rel request]
    mov rbx, 0x8000000080006408
    check rax, rbx
    bt qword [rel misc], 38
    jnc fail
    ; A fault is returned as failure without attempting later writes.
    mov byte [rel fail_read], 1
    call cpu_pm_init_core
    check eax, 0
    check dword [rel writes], 6
    ; Legacy EIST path preserves the upper PERF_CTL fields.
    mov byte [rel fail_read], 0
    mov dword [rel pm_features], 13
    mov dword [rel pm_policy], 1
    call cpu_pm_init_core
    check eax, 1
    mov rax, [rel perf]
    mov rbx, 0x123400003500
    check rax, rbx
    ; A missing turbo-ratio MSR falls back to the base ratio and clears IDA disable.
    mov byte [rel turbo_missing], 1
    mov rax, 0x12350000ffff
    mov [rel perf], rax
    call cpu_pm_init_core
    check eax, 1
    mov rax, [rel perf]
    mov rbx, 0x123400002800
    check rax, rbx
    ; HWP without EPP support must preserve firmware's EPP byte.
    mov dword [rel pm_features], 31
    mov rax, 0x800000005a123456
    mov [rel request], rax
    call cpu_pm_init_core
    check eax, 1
    mov rax, [rel request]
    mov rbx, 0x800000005a00c808
    check rax, rbx
    ; Faulting writes are surfaced even when the preceding read succeeded.
    mov byte [rel fail_write], 1
    call cpu_pm_init_core
    check eax, 0
    mov byte [rel fail_write], 0
    ; A 2:1 APERF/MPERF ratio at a 1-GHz TSC reports 2000 MHz.
    call command_clock
    check qword [rel last_number], 2000
    xor edi, edi
    jmp exit
fail:
    mov edi, 2
exit:
    mov eax, 60
    syscall
msr_read_safe:
    cmp byte [rel fail_read], 0
    jne .fail
    cmp ecx, 0xe7
    je .mperf
    cmp ecx, 0xe8
    je .aperf
    cmp ecx, 0x1a0
    je .misc
    cmp ecx, 0x771
    je .caps
    cmp ecx, 0x770
    je .enable
    cmp ecx, 0x774
    je .request
    cmp ecx, 0xce
    je .platform
    cmp ecx, 0x1ad
    je .limit
    cmp ecx, 0x199
    je .perf
.fail:
    stc
    ret
.misc: mov rax, [rel misc]
    clc
    ret
.caps: mov eax, 0x082064c8
    clc
    ret
.enable: xor eax, eax
    ret
.request: mov rax, [rel request]
    clc
    ret
.platform: mov eax, 0x2800
    clc
    ret
.limit:
    cmp byte [rel turbo_missing], 0
    jne .fail
    mov eax, 0x35
    clc
    ret
.perf: mov rax, [rel perf]
    clc
    ret
.mperf:
    add qword [rel mperf], 20
    mov rax, [rel mperf]
    clc
    ret
.aperf:
    add qword [rel aperf], 40
    mov rax, [rel aperf]
    clc
    ret
msr_write_safe:
    cmp byte [rel fail_write], 0
    je .available
    stc
    ret
.available:
    inc dword [rel writes]
    cmp ecx, 0x1a0
    je .misc
    cmp ecx, 0x774
    je .request
    cmp ecx, 0x199
    je .perf
    cmp ecx, 0x770
    jne msr_read_safe.fail
    check edi, 1
    clc
    ret
.misc: mov [rel misc], rdi
    clc
    ret
.request: mov [rel request], rdi
    clc
    ret
.perf: mov [rel perf], rdi
    clc
    ret
timer_ns:
    add qword [rel time], 20000000
    mov rax, [rel time]
    ret
write_u64:
    mov [rel last_number], rdi
    ret
console_write_cstr:
console_putc:
str_eq:
apic_send_ipi:
device_irq_return:
    ret
section .data
misc: dq 1 << 38
request: dq 0x80000000deadbeef
perf: dq 0x12340000ffff
g_tsc_hz: dq 1000000000
section .bss
writes: resd 1
fail_read: resb 1
g_smp_apic_base: resq 1
ap_started: resb 256
bsp_apic_id: resb 1

section .bss
fail_write: resb 1
turbo_missing: resb 1
alignb 8
mperf: resq 1
aperf: resq 1
time: resq 1
last_number: resq 1
