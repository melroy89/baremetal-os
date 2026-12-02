; Synthetic CPUID/MSR tests. No host MSR access or host power changes.
bits 64
default rel
%include "cpupm.inc"
extern command_clock, command_turbo, cpu_pm_init, cpu_pm_init_core
extern pm_features, pm_policy, pm_pending, pm_result, pm_confirmed
global _start, msr_read_safe, msr_write_safe, g_tsc_hz, timer_ns
global console_write_cstr, write_u64, str_eq, cpu_pm_test_cpuid
global g_smp_apic_base, ap_started, bsp_apic_id, apic_send_ipi, device_irq_return
section .text
%macro check 2
    cmp %1, %2
    jne fail
%endmacro
%macro stage 1
    mov dword [rel current_stage], %1
%endmacro
_start:
    stage 1
    call cpu_pm_init
    check dword [rel pm_features], PM_INTEL | PM_APERF | PM_TURBO
    call cpu_pm_init_core             ; Boot and late APs preserve firmware.
    check eax, 0
    check dword [rel writes], 0
    stage 2
    mov dword [rel pm_policy], 1
    call cpu_pm_init_core
    check eax, 1
    check dword [rel writes], 1
    mov rax, [rel misc]
    mov rbx, 0x123400000001beef
    check rax, rbx                     ; Only bit 38 changes (including EIST).
    stage 3
    mov dword [rel pm_policy], -1
    call cpu_pm_init_core
    check eax, 1
    mov rax, [rel misc]
    mov rbx, 0x123400400001beef
    check rax, rbx
    stage 4
    mov byte [rel fail_read], 1
    call cpu_pm_init_core
    check eax, 0
    check dword [rel writes], 2
    mov byte [rel fail_read], 0
    mov byte [rel fail_write], 1
    call cpu_pm_init_core
    check eax, 0
    check dword [rel writes], 2
    mov byte [rel fail_write], 0
    mov byte [rel ignore_write], 1
    mov dword [rel pm_policy], 1
    call cpu_pm_init_core
    check eax, 0                       ; Readback catches silently ignored writes.
    mov byte [rel ignore_write], 0
    stage 5
    mov byte [rel vendor], 1
    mov dword [rel pm_policy], 0
    call cpu_pm_init
    check dword [rel pm_features], PM_AMD | PM_APERF | PM_TURBO
    mov dword [rel pm_policy], 1
    call cpu_pm_init_core
    check eax, 1
    mov rax, [rel hwcr]
    mov rbx, 0x123400008001beef
    check rax, rbx
    mov dword [rel pm_policy], -1
    call cpu_pm_init_core
    check eax, 1
    mov rax, [rel hwcr]
    mov rbx, 0x123400008201beef
    check rax, rbx
    stage 6
    mov byte [rel no_boost], 1
    call cpu_pm_init
    check dword [rel pm_features], PM_AMD | PM_APERF
    mov ebx, [rel reads]
    call cpu_pm_init_core
    check eax, 0
    check ebx, [rel reads]
    mov byte [rel no_boost], 0
    stage 7
    mov byte [rel vendor], 0
    mov byte [rel no_boost], 1
    call cpu_pm_init                  ; CPUID hides turbo while disabled.
    check dword [rel pm_features], PM_INTEL | PM_APERF | PM_TURBO
    mov qword [rel misc], 0
    call cpu_pm_init
    check dword [rel pm_features], PM_INTEL | PM_APERF
    mov byte [rel no_boost], 0
    stage 8
    mov byte [rel virtual], 1
    call cpu_pm_init
    mov ebx, [rel reads]
    mov r12d, [rel writes]
    call cpu_pm_init_core
    check eax, 0
    lea rdi, [rel on_name]
    call command_turbo
    call command_clock
    check ebx, [rel reads]
    check r12d, [rel writes]
    mov byte [rel virtual], 2         ; Masked hypervisor bit, advertised leaf.
    call cpu_pm_init
    test dword [rel pm_features], PM_VIRTUAL
    jz fail
    mov byte [rel virtual], 0
    stage 9
    call cpu_pm_init
    mov qword [rel mperf_step], 20000000
    mov qword [rel aperf_step], 40000000
    ; 40M APERF cycles over 40ms = 1000MHz, regardless of TSC reference.
    mov eax, 3000000000
    mov [rel g_tsc_hz], rax
    call command_clock
    check qword [rel last_number], 1000
    check dword [rel numbers], 3     ; Earlier virtual sample printed only TSC.
    mov qword [rel mperf_step], 0
    mov dword [rel numbers], 0
    call command_clock
    check dword [rel numbers], 1
    mov qword [rel mperf_step], 20000000
    mov qword [rel aperf_step], 0
    mov dword [rel numbers], 0
    call command_clock
    check dword [rel numbers], 1
    stage 10
    mov byte [rel ap_started + 1], 1
    lea rdi, [rel on_name]
    call command_turbo
    check byte [rel pm_confirmed], 1
    check dword [rel ipis], 1
    check byte [rel pm_pending + 1], 0
    mov ebx, [rel reads]
    mov dword [rel numbers], 0
    lea rdi, [rel empty]
    call command_turbo
    check dword [rel numbers], 0      ; Status does not sample clock counters.
    inc ebx
    check ebx, [rel reads]            ; One status-register read only.
    stage 11
    mov byte [rel defer_ipi], 1
    lea rdi, [rel off_name]
    call command_turbo
    check byte [rel pm_confirmed], 0
    check byte [rel pm_pending + 1], 1
    check dword [rel pm_policy], -1
    mov ebx, [rel writes]
    lea rdi, [rel on_name]
    call command_turbo                ; A delayed request blocks a new policy.
    check dword [rel pm_policy], -1
    check ebx, [rel writes]
    call cpu_pm_init_core             ; Complete the delayed AP request.
    mov [rel pm_result + 1], al
    mov byte [rel pm_pending + 1], 0
    mov byte [rel defer_ipi], 0
    lea rdi, [rel on_name]
    call command_turbo
    check byte [rel pm_confirmed], 1
    stage 12
    mov byte [rel fail_ap], 1
    lea rdi, [rel off_name]
    call command_turbo
    check byte [rel pm_confirmed], 0
    check byte [rel pm_pending + 1], 0
    stage 13
    mov byte [rel fail_ap], 0
    mov byte [rel stalled_time], 1
    lea rdi, [rel on_name]
    mov byte [rel defer_ipi], 1
    call command_turbo                ; Finite timeout even with stalled time.
    check byte [rel pm_confirmed], 0
    mov dword [rel numbers], 0
    call command_clock
    check dword [rel numbers], 1
    xor edi, edi
    jmp exit
fail:
    mov edi, [rel current_stage]
exit:
    mov eax, 60
    syscall

; Synthetic feature discovery, retaining normal CPUID caller-clobber semantics.
cpu_pm_test_cpuid:
    cmp eax, 0
    je .vendor
    cmp eax, 1
    je .basic
    cmp eax, 6
    je .thermal
    cmp eax, 0x40000000
    je .hypervisor
    cmp eax, 0x80000000
    je .extended
    cmp eax, 0x80000007
    je .power
    ud2
.vendor:
    mov eax, 6
    mov ebx, 'Genu'
    mov edx, 'ineI'
    mov ecx, 'ntel'
    cmp byte [rel vendor], 0
    je .ret
    mov ebx, 'Auth'
    mov edx, 'enti'
    mov ecx, 'cAMD'
.ret: ret
.basic:
    xor ecx, ecx
    cmp byte [rel virtual], 1
    jne .ret
    mov ecx, 1 << 31
    ret
.thermal:
    mov ecx, 1
    xor eax, eax
    cmp byte [rel no_boost], 0
    jne .ret
    mov eax, 2
    ret
.hypervisor:
    xor eax, eax
    xor ebx, ebx
    xor ecx, ecx
    xor edx, edx
    cmp byte [rel virtual], 0
    je .ret
    mov eax, 0x40000001
    mov ebx, 'KVMK'
    ret
.extended:
    mov eax, 0x80000007
    ret
.power:
    xor edx, edx
    cmp byte [rel no_boost], 0
    jne .ret
    mov edx, 1 << 9
    ret

msr_read_safe:
    inc dword [rel reads]
    cmp byte [rel fail_read], 0
    jne .fail
    cmp ecx, MSR_MISC_ENABLE
    je .misc
    cmp ecx, MSR_AMD_HWCR
    je .hwcr
    cmp ecx, 0xe7
    je .mperf
    cmp ecx, 0xe8
    je .aperf
    ud2                              ; Any HWP/EPP/P-state access is a regression.
.fail: stc
    ret
.misc: mov rax, [rel misc]
    clc
    ret
.hwcr: mov rax, [rel hwcr]
    clc
    ret
.mperf:
    mov rax, [rel mperf_step]
    add [rel mperf], rax
    mov rax, [rel mperf]
    clc
    ret
.aperf:
    mov rax, [rel aperf_step]
    add [rel aperf], rax
    mov rax, [rel aperf]
    clc
    ret
msr_write_safe:
    cmp byte [rel fail_write], 0
    jne msr_read_safe.fail
    inc dword [rel writes]
    cmp byte [rel ignore_write], 0
    jne .ok
    cmp ecx, MSR_MISC_ENABLE
    je .misc
    cmp ecx, MSR_AMD_HWCR
    jne .bad
    mov [rel hwcr], rdi
    jmp .ok
.misc: mov [rel misc], rdi
.ok: clc
    ret
.bad: ud2

timer_ns:
    cmp byte [rel stalled_time], 0
    jne .read
    add qword [rel time], 20000000
.read: mov rax, [rel time]
    ret
write_u64:
    inc dword [rel numbers]
    mov [rel last_number], rdi
    ret
console_write_cstr:
device_irq_return:
    ret
str_eq:
    xor eax, eax
.loop:
    mov dl, [rdi + rax]
    cmp dl, [rsi + rax]
    jne .no
    inc rax
    test dl, dl
    jnz .loop
    mov eax, 1
    ret
.no: xor eax, eax
    ret
apic_send_ipi:
    inc dword [rel ipis]
    cmp byte [rel defer_ipi], 0
    jne .sent
    push rdi
    cmp byte [rel fail_ap], 0
    jne .failed
    call cpu_pm_init_core
    jmp .result
.failed:
    xor eax, eax
.result:
    pop rcx
    lea rdx, [rel pm_result]
    mov [rdx + rcx], al
    lea rdx, [rel pm_pending]
    mov byte [rdx + rcx], 0
.sent:
    xor eax, eax
    ret
section .data
misc: dq 0x123400400001beef
hwcr: dq 0x123400008201beef
g_tsc_hz: dq 1000000000
on_name: db "on", 0
off_name: db "off", 0
empty: db 0
section .bss
alignb 8
g_smp_apic_base: resq 1
mperf: resq 1
aperf: resq 1
mperf_step: resq 1
aperf_step: resq 1
time: resq 1
last_number: resq 1
reads: resd 1
writes: resd 1
numbers: resd 1
ipis: resd 1
current_stage: resd 1
ap_started: resb 256
bsp_apic_id: resb 1
vendor: resb 1
virtual: resb 1
no_boost: resb 1
fail_read: resb 1
fail_write: resb 1
ignore_write: resb 1
defer_ipi: resb 1
fail_ap: resb 1
stalled_time: resb 1
