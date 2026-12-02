; CPU frequency diagnostics and Intel performance policy. Architectural feature
; checks precede fault-contained MSR accesses. Unsupported machines keep firmware
; policy. No AVX, model runtime, or busy worker pool is required.
bits 64
default rel
%include "os_constants.inc"
extern msr_read_safe, msr_write_safe, g_tsc_hz, timer_ns
extern console_write_cstr, console_putc, write_u64, str_eq
extern g_smp_apic_base, ap_started, bsp_apic_id, apic_send_ipi
extern device_irq_return

global cpu_pm_boot, cpu_pm_init, cpu_pm_init_core, cpu_pm_irq, command_clock, command_turbo
%define PM_INTEL 1
%define PM_APERF 2
%define PM_TURBO 4
%define PM_EIST 8
%define PM_HWP 16
%define PM_EPP 32
section .text
cpu_pm_init:
    push    rbx
    xor     eax, eax
    cpuid
    mov     r8d, eax
    mov     r9d, ebx
    mov     r10d, edx
    mov     r11d, ecx
    ; CPUID.6:ECX.0 is shared by Intel and AMD. Reading frequency counters
    ; does not require opting other vendors into Intel-specific policy MSRs.
    cmp     r8d, 6
    jb      .vendor
    mov     eax, 6
    xor     ecx, ecx
    cpuid
    test    ecx, 1
    jz      .vendor
    or      dword [rel pm_features], PM_APERF
.vendor:
    cmp     r9d, 'Genu'
    jne     .done
    cmp     r10d, 'ineI'
    jne     .done
    cmp     r11d, 'ntel'
    jne     .done
    or      dword [rel pm_features], PM_INTEL
    mov     eax, 1
    cpuid
    test    ecx, 1 << 7
    jz      .leaf6
    or      dword [rel pm_features], PM_EIST
.leaf6:
    cmp     r8d, 6
    jb      .done
    mov     eax, 6
    xor     ecx, ecx
    cpuid
    test    ecx, 1
    jz      .turbo
    or      dword [rel pm_features], PM_APERF
.turbo:
    test    eax, 1 << 1
    jz      .hwp
    or      dword [rel pm_features], PM_TURBO
.hwp:
    test    eax, 1 << 7
    jz      .done
    or      dword [rel pm_features], PM_HWP
    test    eax, 1 << 10
    jz      .done
    or      dword [rel pm_features], PM_EPP
.done:
    pop     rbx
    ret

; Default to the performance policy where the CPU advertises support.
cpu_pm_boot:
    test    dword [rel pm_features], PM_EIST | PM_TURBO | PM_HWP
    jz      .done
    lea     rdi, [rel on_name]
    jmp     command_turbo
.done:
    ret

; Apply the current policy on the calling CPU. Return eax=1 on full success.
; IRQs remain in their caller's state; no global probe lock or shared scratch.
cpu_pm_init_core:
    push    rbx
    push    r12
    push    r13
    xor     r12d, r12d
    mov     ebx, [rel pm_features]
    test    ebx, PM_INTEL
    jz      .done
    cmp     dword [rel pm_policy], 0
    je      .done
    test    ebx, PM_EIST | PM_TURBO
    jz      .hwp
    mov     ecx, 0x1a0                ; IA32_MISC_ENABLE
    call    msr_read_safe
    jc      .done
    mov     rdi, rax
    test    ebx, PM_EIST
    jz      .turbo
    bts     rdi, 16
.turbo:
    test    ebx, PM_TURBO
    jz      .write_misc
    btr     rdi, 38
    cmp     dword [rel pm_policy], 1
    je      .write_misc
    bts     rdi, 38
.write_misc:
    mov     ecx, 0x1a0
    call    msr_write_safe
    jc      .done
    mov     r12d, 1
.hwp:
    test    ebx, PM_HWP
    jz      .legacy
    mov     ecx, 0x771                ; HWP capabilities: highest, guaranteed, lowest
    call    msr_read_safe
    jc      .failed
    mov     r13d, eax
    mov     ecx, 0x770
    call    msr_read_safe
    jc      .failed
    mov     rdi, rax
    or      rdi, 1
    mov     ecx, 0x770
    call    msr_write_safe
    jc      .failed
    mov     ecx, 0x774
    call    msr_read_safe
    jc      .failed
    mov     rdi, rax
    ; Preserve activity-window, package-control and reserved fields.
    mov     rax, ~0xffffff
    test    ebx, PM_EPP
    jz      .keep_epp
    mov     rax, ~0xffffffff
.keep_epp:
    and     rdi, rax
    test    ebx, PM_EPP
    jz      .request_limits
    cmp     dword [rel pm_policy], 1
    je      .request_limits
    bts     rdi, 31                   ; EPP=0x80 for the balanced non-turbo policy.
.request_limits:
    mov     eax, r13d
    shr     eax, 24                   ; lowest performance
    or      rdi, rax
    mov     eax, r13d
    cmp     dword [rel pm_policy], 1
    je      .highest
    shr     eax, 8                    ; guaranteed performance when turbo is off
.highest:
    movzx   eax, al
    shl     eax, 8
    or      rdi, rax                  ; maximum; desired=0 lets HWP select
    mov     ecx, 0x774
    call    msr_write_safe
    jc      .failed
    mov     r12d, 1
    jmp     .done
.legacy:
    test    ebx, PM_EIST
    jz      .done
    mov     ecx, 0xce                 ; PLATFORM_INFO: maximum non-turbo ratio
    call    msr_read_safe
    jc      .failed
    mov     r13d, eax
    and     r13d, 0xff00
    jz      .failed
    cmp     dword [rel pm_policy], 1
    jne     .read_ctl
    test    ebx, PM_TURBO
    jz      .read_ctl
    mov     ecx, 0x1ad                ; Request a turbo ratio when exposed.
    call    msr_read_safe
    jc      .read_ctl                 ; Some hypervisors expose only the base ratio.
    movzx   eax, al
    shl     eax, 8
    cmp     eax, r13d
    cmova   r13d, eax
.read_ctl:
    mov     ecx, 0x199
    call    msr_read_safe
    jc      .failed
    mov     rdi, rax
    and     rdi, ~0xffff
    or      rdi, r13
    test    ebx, PM_TURBO
    jz      .write_ctl
    cmp     dword [rel pm_policy], 1
    jne     .write_ctl
    btr     rdi, 32                   ; Do not retain a firmware turbo-disable request.
.write_ctl:
    mov     ecx, 0x199
    call    msr_write_safe
    jc      .failed
    mov     r12d, 1
    jmp     .done
.failed:
    xor     r12d, r12d
.done:
    mov     eax, r12d
    pop     r13
    pop     r12
    pop     rbx
    ret

; IPI handler: apply bounded per-core work and acknowledge only after completion.
cpu_pm_irq:
    push    rax
    push    rcx
    push    rdx
    push    rdi
    push    rsi
    push    r8
    push    r9
    push    r10
    push    r11
    cld
    mov     rax, [rel g_smp_apic_base]
    mov     eax, [rax + APIC_REG_ID]
    shr     eax, 24
    lea     rdx, [rel pm_pending]
    cmp     byte [rdx + rax], 0
    je      .eoi
    push    rax
    call    cpu_pm_init_core
    lea     rdx, [rel pm_result]
    pop     rcx
    mov     [rdx + rcx], al
    lea     rdx, [rel pm_pending]
    mov     byte [rdx + rcx], 0
.eoi:
    mov     rax, [rel g_smp_apic_base]
    mov     dword [rax + APIC_REG_EOI], 0
    pop     r11
    pop     r10
    pop     r9
    pop     r8
    pop     rsi
    pop     rdi
    pop     rdx
    pop     rcx
    pop     rax
    jmp     device_irq_return

; rdi empty, "on", or "off". All changes run on the BSP and every online AP.
command_turbo:
    cmp     byte [rdi], 0
    je      command_clock
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     r12, rdi
    lea     rsi, [rel on_name]
    call    str_eq
    test    eax, eax
    jnz     .on
    mov     rdi, r12
    lea     rsi, [rel off_name]
    call    str_eq
    test    eax, eax
    jz      .usage
    mov     r13d, -1
    jmp     .request
.on:
    mov     r13d, 1
.request:
    test    dword [rel pm_features], PM_EIST | PM_TURBO | PM_HWP
    jz      .unavailable
    ; A timed-out IPI retains its slot. Do not change the desired policy until
    ; all previous requests have finished; delayed handlers cannot apply a new
    ; command under an old acknowledgement.
    lea     r12, [rel pm_pending]
    xor     ebx, ebx
.check_pending:
    cmp     byte [r12 + rbx], 0
    jne     .busy
    inc     ebx
    cmp     ebx, 256
    jb      .check_pending
    mov     [rel pm_policy], r13d
    call    cpu_pm_init_core
    mov     r14d, eax
    xor     ebx, ebx
.next:
    cmp     bl, [rel bsp_apic_id]
    je      .advance
    lea     rax, [rel ap_started]
    cmp     byte [rax + rbx], 0
    je      .advance
    mov     byte [r12 + rbx], 1
    mov     edi, ebx
    mov     esi, APIC_PM_VECTOR
    mov     rdx, [rel g_smp_apic_base]
    call    apic_send_ipi
    cmp     eax, APIC_IPI_NOT_SENT
    je      .not_sent
    call    timer_ns
    lea     r13, [rax + 100000000]
.wait:
    cmp     byte [r12 + rbx], 0
    je      .result
    call    timer_ns
    cmp     rax, r13
    jae     .partial
    pause
    jmp     .wait
.not_sent:
    mov     byte [r12 + rbx], 0
.partial:
    xor     r14d, r14d
    jmp     .advance
.result:
    lea     rax, [rel pm_result]
    and     r14b, [rax + rbx]
.advance:
    inc     ebx
    cmp     ebx, 256
    jb      .next
    lea     rdi, [rel policy_partial]
    test    r14d, r14d
    jz      .print
    lea     rdi, [rel policy_on]
    cmp     dword [rel pm_policy], 1
    je      .print
    lea     rdi, [rel policy_off]
    jmp     .print
.usage:
    lea     rdi, [rel turbo_usage]
    jmp     .print
.unavailable:
    lea     rdi, [rel policy_unavailable]
    jmp     .print
.busy:
    lea     rdi, [rel policy_busy]
.print:
    call    console_write_cstr
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

command_clock:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    lea     rdi, [rel tsc_text]
    call    console_write_cstr
    mov     rax, [rel g_tsc_hz]
    xor     edx, edx
    mov     ecx, 1000000
    div     rcx
    mov     rdi, rax
    call    write_u64
    lea     rdi, [rel effective_text]
    call    console_write_cstr
    test    dword [rel pm_features], PM_APERF
    jz      .unavailable
    mov     ecx, 0xe7
    call    msr_read_safe
    jc      .unavailable
    mov     r12, rax
    mov     ecx, 0xe8
    call    msr_read_safe
    jc      .unavailable
    mov     r13, rax
    call    timer_ns
    lea     r14, [rax + 20000000]
    mov     ebx, 2000000             ; Finite even with a stalled time source.
.busy:
    pause
    call    timer_ns
    cmp     rax, r14
    jae     .sample
    dec     ebx
    jnz     .busy
.sample:
    mov     ecx, 0xe7
    call    msr_read_safe
    jc      .unavailable
    sub     rax, r12
    jz      .unavailable
    mov     r12, rax
    mov     ecx, 0xe8
    call    msr_read_safe
    jc      .unavailable
    sub     rax, r13
    jz      .unavailable
    ; Convert TSC to MHz first to keep the 128-bit ratio division bounded.
    mov     r13, rax
    mov     rax, [rel g_tsc_hz]
    xor     edx, edx
    mov     ecx, 1000000
    div     rcx
    mul     r13
    cmp     rdx, r12
    jae     .unavailable
    div     r12
    mov     rdi, rax
    call    write_u64
    lea     rdi, [rel mhz_text]
    jmp     .print
.unavailable:
    lea     rdi, [rel unavailable_text]
.print:
    call    console_write_cstr
    lea     rdi, [rel firmware_text]
    cmp     dword [rel pm_policy], 0
    je      .tail
    lea     rdi, [rel requested_on]
    cmp     dword [rel pm_policy], 1
    je      .tail
    lea     rdi, [rel requested_off]
.tail:
    call    console_write_cstr
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
section .rodata
on_name: db "on", 0
off_name: db "off", 0
turbo_usage: db "Usage: turbo [on|off]", 10, 0
policy_unavailable: db "CPU performance control unavailable; firmware policy retained.", 10, 0
policy_busy: db "CPU performance request still pending; retry later.", 10, 0
policy_partial: db "Performance policy requested; unavailable or unconfirmed on some cores.", 10, 0
policy_on: db "Performance policy enabled on all online cores (turbo permitted).", 10, 0
policy_off: db "Turbo disabled on all online cores; balanced HWP limits requested.", 10, 0
tsc_text: db "TSC: ", 0
effective_text: db " MHz; effective: ", 0
mhz_text: db " MHz", 0
unavailable_text: db "n/a", 0
firmware_text: db "; policy: firmware", 10, 0
requested_on: db "; policy: performance requested", 10, 0
requested_off: db "; policy: turbo off requested", 10, 0
%ifdef TEST_CPU_PM
global pm_features, pm_policy
%endif
section .bss
alignb 4
pm_features: resd 1
pm_policy: resd 1
pm_pending: resb 256
pm_result: resb 256
