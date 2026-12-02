; Supply an Intel HWP interface on each virtual core to exercise real policy IPIs.
bits 64
default rel
extern __real_cpu_pm_init, __real_console_readline, pm_features
extern g_smp_apic_base, ap_started, console_write_cstr
global __wrap_cpu_pm_init, __wrap_msr_read_safe, __wrap_msr_write_safe
; MSR state is indexed by the hardware APIC ID, not by a shared BSP scratch slot.
section .text
__wrap_cpu_pm_init:
    sub rsp, 8
    call __real_cpu_pm_init
    add rsp, 8
    mov dword [rel pm_features], 63
    ret
__wrap_msr_read_safe:
    cmp ecx, 0x771
    je .caps
    cmp ecx, 0x774
    je .request
    cmp ecx, 0x1a0
    je .misc
    cmp ecx, 0x770
    je .enabled
    cmp ecx, 0xe7
    je .zero
    cmp ecx, 0xe8
    je .zero
    stc
    ret
.caps: mov eax, 0x082064c8
    clc
    ret
.enabled: mov eax, 1
    clc
    ret
.zero: xor eax, eax
    ret
.request:
    mov rax, [rel g_smp_apic_base]
    mov eax, [rax + 0x20]
    shr eax, 24
    lea rdx, [rel requests]
    mov rax, [rdx + rax * 8]
    clc
    ret
.misc:
    mov rax, [rel g_smp_apic_base]
    mov eax, [rax + 0x20]
    shr eax, 24
    lea rdx, [rel misc]
    mov rax, [rdx + rax * 8]
    clc
    ret
__wrap_msr_write_safe:
    mov rax, [rel g_smp_apic_base]
    mov eax, [rax + 0x20]
    shr eax, 24
    cmp ecx, 0x774
    je .request
    cmp ecx, 0x1a0
    je .misc
    cmp ecx, 0x770
    jne .bad
    clc
    ret
.request:
    lea rdx, [rel requests]
    mov [rdx + rax * 8], rdi
    clc
    ret
.misc:
    lea rdx, [rel misc]
    mov [rdx + rax * 8], rdi
    clc
    ret
.bad: stc
    ret
section .bss
alignb 8
requests: resq 256
misc: resq 256
