; Synthetic boost registers per virtual core; real guest IPIs and #GP recovery.
bits 64
default rel
%include "cpupm.inc"
extern __real_cpu_pm_init, __real_cpu_pm_init_core, __real_console_readline
extern __real_msr_read_safe, __real_msr_write_safe
extern pm_features, pm_policy
extern g_smp_apic_base, ap_started, bsp_apic_id, console_write_cstr, g_smp_online_cpus
global __wrap_cpu_pm_init, __wrap_msr_read_safe, __wrap_msr_write_safe
global __wrap_console_readline, __wrap_cpu_pm_init_core
%ifdef TEST_CPU_PM_AMD
%define TEST_FEATURES (PM_AMD | PM_APERF | PM_TURBO)
%define TEST_MSR MSR_AMD_HWCR
%define TEST_BIT AMD_BOOST_DISABLE
%else
%define TEST_FEATURES (PM_INTEL | PM_APERF | PM_TURBO)
%define TEST_MSR MSR_MISC_ENABLE
%define TEST_BIT INTEL_BOOST_DISABLE
%endif
section .text
__wrap_cpu_pm_init:
    sub rsp, 8
    call __real_cpu_pm_init
    ; An unaligned SVM save-area address must fault, including under TCG.
    ; Older TCG accepts unknown RDMSRs as zero, so those cannot test recovery.
    mov ecx, 0xc0010117
    mov edi, 1
    call __real_msr_write_safe
    jnc failure
    mov dword [rel pm_features], TEST_FEATURES
    lea rdx, [rel registers]
    xor ecx, ecx
    mov rax, 0x123400000001beef
    bts rax, TEST_BIT
.fill:
    mov [rdx + rcx * 8], rax
    inc ecx
    cmp ecx, 256
    jb .fill
    lea rdi, [rel recovery_ok]
    call console_write_cstr
    add rsp, 8
    ret
; Pause AP startup after its first policy read until the first command. This
; forces a request across the online-publication boundary, with real PM IPIs.
__wrap_cpu_pm_init_core:
    sub rsp, 8
    call __real_cpu_pm_init_core
    mov ecx, 200000000
.wait:
    cmp dword [rel pm_policy], 0
    jne .done
    pause
    dec ecx
    jnz .wait
    jmp failure
.done:
    add rsp, 8
    ret
__wrap_msr_read_safe:
    cmp ecx, TEST_MSR
    je .register
    cmp ecx, 0xe7
    je .zero
    cmp ecx, 0xe8
    jne failure
.zero:
    xor eax, eax
    ret
.register:
    mov rax, [rel g_smp_apic_base]
    mov eax, [rax + 0x20]
    shr eax, 24
    lea rdx, [rel registers]
    mov rax, [rdx + rax * 8]
    clc
    ret
__wrap_msr_write_safe:
    cmp ecx, TEST_MSR
    jne failure                     ; No HWP/EPP/P-state writes are permitted.
    mov rax, [rel g_smp_apic_base]
    mov eax, [rax + 0x20]
    shr eax, 24
    lea rdx, [rel registers]
    mov [rdx + rax * 8], rdi
    inc dword [rel writes]
    clc
    ret
__wrap_console_readline:
    push rdi
    push rsi
    push rbx
    push r12
    push r13
    cmp dword [rel pm_policy], 0
    je .ready
    mov ecx, 200000000
.wait_online:
    cmp dword [rel g_smp_online_cpus], 4
    jae .ready
    pause
    dec ecx
    jnz .wait_online
    jmp failure
.ready:
    xor ebx, ebx
    mov r12, 0x123400000001beef
    cmp dword [rel pm_policy], 1
    je .scan
    bts r12, TEST_BIT
.scan:
    cmp bl, [rel bsp_apic_id]
    je .check
    lea rax, [rel ap_started]
    cmp byte [rax + rbx], 0
    je .next
.check:
    lea rax, [rel registers]
    cmp [rax + rbx * 8], r12
    jne failure
.next:
    inc ebx
    cmp ebx, 256
    jb .scan
    cmp dword [rel pm_policy], 0
    jne .updated
    cmp dword [rel writes], 0
    jne failure
    lea rdi, [rel boot_ok]
    jmp .print
.updated:
    lea rdi, [rel cores_ok]
.print:
    call console_write_cstr
    pop r13
    pop r12
    pop rbx
    pop rsi
    pop rdi
    jmp __real_console_readline
failure:
    lea rdi, [rel failed]
    and rsp, -16
    call console_write_cstr
.halt: cli
    hlt
    jmp .halt
section .rodata
recovery_ok: db "Boost fixture: real WRMSR fault recovery passed.", 10, 0
boot_ok: db "Boost fixture: firmware unchanged at boot.", 10, 0
cores_ok: db "Boost fixture: every online core and unrelated bits checked.", 10, 0
failed: db "BOOST FIXTURE FAILED", 10, 0
section .bss
alignb 8
registers: resq 256
writes: resd 1
