; Effective-frequency diagnostics and boost permission only. Firmware settings
; are preserved at boot; no EPP, HWP, P-state or power-limit writes.
bits 64
default rel
%include "kernel_config.inc"
%include "os_constants.inc"
%include "cpupm.inc"
extern msr_read_safe, msr_write_safe, g_tsc_hz, timer_ns
extern console_write_cstr, write_u64, str_eq
extern g_smp_apic_base, ap_started, bsp_apic_id, apic_send_ipi
extern device_irq_return

global cpu_pm_init, cpu_pm_init_core, cpu_pm_irq
%if CONFIG_CPU_FREQUENCY
 global command_clock
%endif
%if CONFIG_CPU_BOOST
 global command_turbo
%endif
%macro PM_CPUID 0
%ifdef TEST_CPU_PM_CPUID
    call    cpu_pm_test_cpuid
%else
    cpuid
%endif
%endmacro
%ifdef TEST_CPU_PM_CPUID
extern cpu_pm_test_cpuid
%endif
section .text
cpu_pm_init:
    push    rbx
    push    r12
    sub     rsp, 8
    xor     eax, eax
    PM_CPUID
    mov     r12d, eax
    mov     dword [rel pm_features], 0
    cmp     ebx, 'Genu'
    jne     .amd
    cmp     edx, 'ineI'
    jne     .features
    cmp     ecx, 'ntel'
    jne     .features
    or      dword [rel pm_features], PM_INTEL
    jmp     .features
.amd:
    cmp     ebx, 'Auth'
    jne     .features
    cmp     edx, 'enti'
    jne     .features
    cmp     ecx, 'cAMD'
    jne     .features
    or      dword [rel pm_features], PM_AMD
.features:
    cmp     r12d, 1
    jb      .hypervisor
    mov     eax, 1
    PM_CPUID
    test    ecx, 1 << 31
    jz      .hypervisor
    or      dword [rel pm_features], PM_VIRTUAL
.hypervisor:
    ; Also recognise an advertised hypervisor leaf when ECX.31 is masked.
    mov     eax, 0x40000000
    PM_CPUID
    cmp     eax, 0x40000000
    jb      .leaf6
    cmp     eax, 0x4000ffff
    ja      .leaf6
    or      ebx, ecx
    or      ebx, edx
    jz      .leaf6
    or      dword [rel pm_features], PM_VIRTUAL
.leaf6:
    cmp     r12d, 6
    jb      .extended
    mov     eax, 6
    xor     ecx, ecx
    PM_CPUID
%if CONFIG_CPU_FREQUENCY
    test    ecx, 1
    jz      .boost
    or      dword [rel pm_features], PM_APERF
%endif
.boost:
%if CONFIG_CPU_BOOST
    test    dword [rel pm_features], PM_INTEL
    jz      .extended
    test    eax, 1 << 1
    jz      .intel_disabled
    or      dword [rel pm_features], PM_TURBO
    jmp     .extended
.intel_disabled:
    ; Intel hides CPUID.6 turbo when firmware sets MISC_ENABLE[38]. A set
    ; disable bit identifies that case; a reserved zero bit is never written.
    test    dword [rel pm_features], PM_VIRTUAL
    jnz     .extended
    mov     ecx, MSR_MISC_ENABLE
    call    msr_read_safe
    jc      .extended
    bt      rax, INTEL_BOOST_DISABLE
    jnc     .extended
    or      dword [rel pm_features], PM_TURBO
%endif
.extended:
%if CONFIG_CPU_BOOST
    test    dword [rel pm_features], PM_AMD
    jz      .done
    mov     eax, 0x80000000
    PM_CPUID
    cmp     eax, 0x80000007
    jb      .done
    mov     eax, 0x80000007
    PM_CPUID
    test    edx, 1 << 9               ; AMD Core Performance Boost
    jz      .done
    or      dword [rel pm_features], PM_TURBO
%endif
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; Apply an explicit request to this core. No request means no register access.
cpu_pm_init_core:
%if CONFIG_CPU_BOOST
    push    rbx
    push    r12
    push    r13
    xor     r12d, r12d
    cmp     dword [rel pm_policy], 0
    je      .done
    call    boost_register
    jc      .done
    mov     ebx, edx
    mov     r13d, ecx
    call    msr_read_safe
    mov     ecx, r13d
    jc      .done
    mov     rdi, rax
    btr     rdi, rbx
    cmp     dword [rel pm_policy], 1
    je      .write
    bts     rdi, rbx
.write:
    call    msr_write_safe
    mov     ecx, r13d
    jc      .done
    ; Read back the permission bit; a successful WRMSR alone is insufficient.
    call    msr_read_safe
    jc      .done
    bt      rax, rbx
    setnc   al
    cmp     dword [rel pm_policy], 1
    je      .enabled
    xor     al, 1
.enabled:
    movzx   r12d, al
.done:
    mov     eax, r12d
    pop     r13
    pop     r12
    pop     rbx
%else
    xor     eax, eax
%endif
    ret

%if CONFIG_CPU_BOOST
; Return ecx=register, edx=disable bit, CF=0, or CF=1 if not usable here.
boost_register:
    test    dword [rel pm_features], PM_VIRTUAL
    jnz     .unavailable
    test    dword [rel pm_features], PM_TURBO
    jz      .unavailable
    mov     ecx, MSR_MISC_ENABLE
    mov     edx, INTEL_BOOST_DISABLE
    test    dword [rel pm_features], PM_INTEL
    jnz     .ok
    mov     ecx, MSR_AMD_HWCR
    mov     edx, AMD_BOOST_DISABLE
    test    dword [rel pm_features], PM_AMD
    jz      .unavailable
.ok:
    clc
    ret
.unavailable:
    stc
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
    sub     rsp, 8
    call    cpu_pm_init_core
    add     rsp, 8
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
    je      boost_status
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
    test    dword [rel pm_features], PM_VIRTUAL
    jnz     .virtual
    test    dword [rel pm_features], PM_TURBO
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
    mov     byte [rel pm_confirmed], 0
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
    mov     dword [rel pm_wait_budget], 2000000
.wait:
    cmp     byte [r12 + rbx], 0
    je      .result
    call    timer_ns
    cmp     rax, r13
    jae     .partial
    dec     dword [rel pm_wait_budget]
    jz      .partial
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
    mov     byte [rel pm_confirmed], 1
    lea     rdi, [rel policy_on]
    cmp     dword [rel pm_policy], 1
    je      .print
    lea     rdi, [rel policy_off]
    jmp     .print
.usage:
    lea     rdi, [rel turbo_usage]
    jmp     .print
.virtual:
    lea     rdi, [rel policy_virtual]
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

; Status reads the local permission bit; requested/global confirmation is separate.
boost_status:
    push    rbx
    test    dword [rel pm_features], PM_VIRTUAL
    jnz     .virtual
    call    boost_register
    jc      .unavailable
    mov     ebx, edx
    call    msr_read_safe
    jc      .unavailable
    lea     rdi, [rel boost_on]
    bt      rax, rbx
    jnc     .state
    lea     rdi, [rel boost_off]
.state:
    call    console_write_cstr
    lea     rdi, [rel firmware_text]
    cmp     dword [rel pm_policy], 0
    je      .print
    lea     rdi, [rel requested_on]
    cmp     dword [rel pm_policy], 1
    je      .requested
    lea     rdi, [rel requested_off]
.requested:
    call    console_write_cstr
    lea     rdi, [rel unconfirmed_text]
    cmp     byte [rel pm_confirmed], 0
    je      .print
    lea     rdi, [rel confirmed_text]
    jmp     .print
.virtual:
    lea     rdi, [rel policy_virtual]
    jmp     .print
.unavailable:
    lea     rdi, [rel policy_unavailable]
.print:
    call    console_write_cstr
    pop     rbx
    ret
%else
; No boost requests are issued in this build. Still acknowledge a stray PM IPI.
cpu_pm_irq:
    push    rax
    mov     rax, [rel g_smp_apic_base]
    mov     dword [rax + APIC_REG_EOI], 0
    pop     rax
    jmp     device_irq_return
%endif

%if CONFIG_CPU_FREQUENCY
command_clock:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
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
    ; Guest counters have no guaranteed physical-core semantics.
    test    dword [rel pm_features], PM_VIRTUAL
    jnz     .unavailable
    test    dword [rel pm_features], PM_APERF
    jz      .unavailable
    call    timer_ns
    mov     r15, rax
    mov     ecx, 0xe7
    call    msr_read_safe
    jc      .unavailable
    mov     r12, rax
    mov     ecx, 0xe8
    call    msr_read_safe
    jc      .unavailable
    mov     r13, rax
    lea     r14, [r15 + 20000000]
    mov     ebx, 2000000
.busy:
    pause
    call    timer_ns
    cmp     rax, r14
    jae     .sample
    dec     ebx
    jnz     .busy
    jmp     .unavailable             ; Stalled timer: do not report a measurement.
.sample:
    mov     ecx, 0xe7
    call    msr_read_safe
    jc      .unavailable
    sub     rax, r12
    jc      .unavailable
    jz      .unavailable
    mov     ecx, 0xe8
    call    msr_read_safe
    jc      .unavailable
    sub     rax, r13
    jc      .unavailable
    jz      .unavailable
    mov     r13, rax
    call    timer_ns
    sub     rax, r15
    jc      .unavailable
    jz      .unavailable
    mov     r12, rax
    ; Sample stays busy (no HLT). APERF cycles / elapsed nanoseconds * 1000
    ; gives average MHz without assuming MPERF's reference equals the TSC.
    ; MPERF above must advance too. Interrupt time is included in this average.
    mov     rax, r13
    mov     ecx, 1000
    mul     rcx
    cmp     rdx, r12
    jae     .unavailable
    div     r12
    test    rax, rax
    jz      .unavailable
    mov     rdi, rax
    call    write_u64
    lea     rdi, [rel mhz_text]
    jmp     .print
.unavailable:
    lea     rdi, [rel unavailable_text]
.print:
    call    console_write_cstr
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
%endif
section .rodata
%if CONFIG_CPU_BOOST
on_name: db "on", 0
off_name: db "off", 0
turbo_usage: db "Usage: turbo [on|off]", 10, 0
policy_virtual: db "CPU boost control unavailable in a virtual machine; physical boost is host controlled.", 10, 0
policy_unavailable: db "CPU boost control unavailable.", 10, 0
policy_busy: db "CPU boost request still pending; retry later.", 10, 0
policy_partial: db "Boost permission requested; unavailable or unconfirmed on some cores.", 10, 0
policy_on: db "Boost permitted on all online cores.", 10, 0
policy_off: db "Boost disabled on all online cores.", 10, 0
boost_on: db "Boost permission on this core: enabled", 0
boost_off: db "Boost permission on this core: disabled", 0
firmware_text: db "; policy: firmware", 10, 0
requested_on: db "; requested: on", 0
requested_off: db "; requested: off", 0
confirmed_text: db "; confirmed on all online cores at last request", 10, 0
unconfirmed_text: db "; unavailable or unconfirmed on some cores", 10, 0
%endif
%if CONFIG_CPU_FREQUENCY
tsc_text: db "TSC: ", 0
effective_text: db " MHz; effective: ", 0
mhz_text: db " MHz (sample average)", 10, 0
unavailable_text: db "n/a", 10, 0
%endif
%ifdef TEST_CPU_PM
global pm_features, pm_policy, pm_pending, pm_result, pm_confirmed
%endif
section .bss
alignb 4
pm_features: resd 1
%if CONFIG_CPU_BOOST
pm_policy: resd 1
pm_wait_budget: resd 1
pm_confirmed: resb 1
pm_pending: resb 256
pm_result: resb 256
%endif
