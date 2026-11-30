bits 64
default rel

%include "os_constants.inc"
%include "user_abi.inc"
%include "scheduler.inc"

%define THREAD_COUNT 15
%define USER_STACK_SLOT 2

extern scheduler_run, scheduler_cpu_epoch
extern user_cpu_prepare, user_address_space_init
extern serial_init, timer_init, timer_ns, console_write_cstr
extern console_input_init, write_u64, console_putc
extern g_mb_info, g_smp_online_cpus, smp_init
extern g_smp_apic_base, bsp_apic_id
extern pml4_table
extern __real_apic_send_ipi, __real_user_cpu_prepare
global scheduler_fixture_main, __wrap_apic_send_ipi, __wrap_user_cpu_prepare
global scheduler_fixture_retirement

section .text
scheduler_fixture_main:
    sub     rsp, 8
    call    serial_init
    call    timer_init
    call    console_input_init
    mov     eax, 1
    cpuid
    test    edx, 1 << 9
    jz      .no_apic
    mov     edi, [rel g_mb_info]
    call    smp_init
.no_apic:
    call    user_cpu_prepare
    test    eax, eax
    jz      .fail

    ; Release the CPU-bound threads together after the CPUs have had a
    ; chance to idle. This exercises wake IPIs after scheduler startup.
    call    timer_ns
    lea     rbp, [rax + 150000000]
    lea     r12, [rel records]
    lea     r13, [rel roots]
    lea     r14, [rel user_stacks]
    lea     r15, [rel kernel_stacks + PAGE_SIZE]
    xor     ebx, ebx
.prepare:
    mov     rdi, r13
    lea     rsi, [rel test_program]
    call    user_address_space_init
    lea     rax, [r14 + 7]
    bts     rax, 63                    ; User stack is NX, image is read-only.
    mov     [r13 + 3 * PAGE_SIZE + USER_STACK_SLOT * 8], rax
    mov     [r12 + sched_thread.root], r13
    mov     [r12 + sched_thread.stack_top], r15
    mov     rax, USER_IMAGE_BASE + USER_STACK_SLOT * PAGE_SIZE
    mov     [r12 + sched_thread.stack_base], rax
    add     rax, PAGE_SIZE
    mov     [r12 + sched_thread.stack_limit], rax

    lea     rdx, [r15 - SF_SIZE]
    mov     [rdx + SF_RSP], rax
    mov     qword [rdx + SF_SS], USER_DATA_SELECTOR
    mov     qword [rdx + SF_CS], USER_CODE_SELECTOR
    mov     qword [rdx + SF_FLAGS], 0x202
    mov     rax, USER_IMAGE_BASE
    mov     [rdx + SF_RIP], rax
    mov     [rdx + SF_RDI], rbx
    mov     [rdx + SF_RSI], rbp
    mov     [r12 + sched_thread.saved_rsp], rdx
    lea     rax, [rbx + 0x10001]
    mov     [r12 + sched_thread.id], rax
    cmp     ebx, 4
    jb      .next_thread
    cmp     ebx, 10
    jae     .next_thread
    mov     eax, ebx
    and     eax, 1
    add     eax, 0x10005
    mov     [r12 + sched_thread.id], rax
    mov     ecx, ebx
    sub     ecx, 4
    shr     ecx, 1                    ; Every pair has its own root and work page.
    lea     rax, [rel shared_process]
    imul    esi, ecx, sched_process_size
    add     rax, rsi
    mov     [r12 + sched_thread.process], rax
    lea     rsi, [rel work_page]
    mov     rdi, rcx
    shl     rdi, PAGE_SHIFT
    add     rsi, rdi
    mov     [rax + sched_process.work_page], rsi
    lea     rax, [rel roots + 4 * 4 * PAGE_SIZE]
    shl     rdi, 3
    add     rax, rdi
    mov     [r12 + sched_thread.root], rax
    bts     rsi, 63
    or      esi, 7
    mov     [rax + 3 * PAGE_SIZE + 4 * 8], rsi
    test    bl, 1
    jz      .next_thread
    lea     rsi, [r14 + 7]
    bts     rsi, 63
    mov     [rax + 3 * PAGE_SIZE + 6 * 8], rsi
    mov     rax, USER_IMAGE_BASE + 6 * PAGE_SIZE
    mov     [r12 + sched_thread.stack_base], rax
    add     rax, PAGE_SIZE
    mov     [r12 + sched_thread.stack_limit], rax
    mov     [rdx + SF_RSP], rax
.next_thread:
    add     r12, sched_thread_size
    add     r13, 4 * PAGE_SIZE
    add     r14, PAGE_SIZE
    add     r15, PAGE_SIZE
    inc     ebx
    cmp     ebx, THREAD_COUNT
    jne     .prepare

    lea     rdi, [rel records]
    mov     esi, THREAD_COUNT
    lea     rdx, [rel fixture_bsp_service]
    mov     ebp, 0x51c0ffee
    call    scheduler_run
    cmp     ebp, 0x51c0ffee
    jne     .fail
    mov     ebp, eax

    cmp     dword [rel service_count], 3
    jb      .fail
    cmp     dword [rel retirement_pauses], 0
    je      .fail
    cmp     byte [rel retirement_failed], 0
    jne     .fail
    lea     r12, [rel records]
    lea     r13, [rel expected_status]
    xor     ebx, ebx
    xor     r9d, r9d                  ; Some thread must cross CPUs on SMP.
    lea     r15, [rel scheduling_mask]
.check:
    cmp     dword [r12 + sched_thread.state], SCHED_RECLAIMABLE
    jne     .fail
    cmp     qword [r12 + sched_thread.saved_rsp], 0
    jne     .fail
    mov     eax, [r13 + rbx * 4]
    cmp     [r12 + sched_thread.status], rax
    jne     .fail_thread
    xor     ecx, ecx
    xor     r10d, r10d
.merge:
    mov     rax, [r12 + sched_thread.cpu_mask + rcx * 8]
    or      [r15 + rcx * 8], rax
    test    rax, rax
    jz      .advance_mask
    test    r10d, r10d
    jnz     .migrated
    mov     r10d, 1
    lea     rdx, [rax - 1]
    test    rax, rdx
    jz      .advance_mask
.migrated:
    cmp     ebx, 2                    ; Only count the register-check fixtures.
    jb      .register_migration
    cmp     ebx, 10
    jb      .advance_mask
    cmp     ebx, 12
    jae     .advance_mask
.register_migration:
    mov     r9d, 1
.advance_mask:
    inc     ecx
    cmp     ecx, 4
    jne     .merge
    add     r12, sched_thread_size
    inc     ebx
    cmp     ebx, THREAD_COUNT
    jne     .check
    cmp     qword [rel shared_process + sched_process.wait_refs], 0
    jne     .fail
    cmp     qword [rel shared_process + sched_process_size + sched_process.wait_refs], 0
    jne     .fail
    cmp     qword [rel shared_process + 2 * sched_process_size + sched_process.wait_refs], 0
    jne     .fail
    xor     r14d, r14d
    xor     ecx, ecx
.count_word:
    mov     rax, [r15 + rcx * 8]
.count_cpu:
    test    rax, rax
    jz      .next_word
    inc     r14d
    lea     rdx, [rax - 1]
    and     rax, rdx
    jmp     .count_cpu
.next_word:
    inc     ecx
    cmp     ecx, 4
    jne     .count_word
    mov     eax, 1
%ifdef TEST_REJECT_AP_SETUP
    cmp     dword [rel ap_setup_rejections], 1
    jne     .fail
%else
    test    ebp, ebp
    jz      .expected_cpus
    mov     eax, [rel g_smp_online_cpus]
.expected_cpus:
%endif
    cmp     r14d, eax
    jne     .fail_cpus
    cmp     r14d, 1
    jne     .check_smp
    cmp     dword [rel records + sched_thread.preemptions], 0
    je      .fail
    cmp     dword [rel records + sched_thread_size + sched_thread.preemptions], 0
    je      .fail
    jmp     .passed
.check_smp:
    test    r9d, r9d
    jz      .fail_migration
    cmp     dword [rel wake_retry_seen], 1
    jne     .fail_wake
    cmp     byte [rel stale_sent], 2
    jne     .fail_stale
.passed:
    lea     rdi, [rel cpus_text]
    call    console_write_cstr
    mov     edi, [rel g_smp_online_cpus]
    cmp     edi, 1
    adc     edi, 0                    ; PIT-only boot skipped SMP discovery.
    call    write_u64
    mov     edi, 10
    call    console_putc
    lea     rdi, [rel used_cpus_text]
    call    console_write_cstr
    mov     edi, r14d
    call    write_u64
    mov     edi, 10
    call    console_putc
    lea     rdi, [rel gap_text]
    call    console_write_cstr
    mov     rdi, [rel service_gap]
    call    write_u64
    mov     edi, 10
    call    console_putc
    lea     rdi, [rel passed]
    call    console_write_cstr
    mov     al, 0x10
    jmp     .quit
.fail_thread:
    lea     rdi, [rel status_text]
    call    console_write_cstr
    mov     rdi, [r12 + sched_thread.status]
    jmp     .print_failure
.fail_cpus:
    lea     rdi, [rel used_cpus_text]
    call    console_write_cstr
    mov     edi, r14d
    jmp     .print_failure
.fail_wake:
    lea     rdi, [rel wake_text]
    call    console_write_cstr
    jmp     .fail
.fail_stale:
    lea     rdi, [rel stale_text]
    call    console_write_cstr
    jmp     .fail
.fail_migration:
    lea     rdi, [rel migration_text]
    call    console_write_cstr
    jmp     .fail
.print_failure:
    call    write_u64
    mov     edi, 10
    call    console_putc
.fail:
    lea     rdi, [rel failed]
    call    console_write_cstr
    mov     al, 0x11
.quit:
    out     0xf4, al
    cli
    hlt
    jmp     .quit

; Count BSP service opportunities and measure service deadline overrun.
fixture_bsp_service:
    mov     eax, 20000000
    inc     dword [rel service_count]
    cmp     dword [rel service_count], 1
    je      .record
    mov     rdx, rdi
    sub     rdx, [rel service_next]
    cmp     rdx, [rel service_gap]
    jbe     .pressure
    mov     [rel service_gap], rdx
.pressure:
    mov     eax, 5000000
.record:
    add     rdi, rax
    mov     [rel service_next], rdi
    cmp     byte [rel stale_sent], 2
    je      .done
    cmp     qword [rel delayed_epoch], 0
    je      .done
    push    rax
    mov     edi, [rel delayed_target]
    call    scheduler_cpu_epoch
    test    edx, edx
    jz      .restore
    cmp     rax, [rel delayed_epoch]
    jbe     .restore
    mov     edi, [rel delayed_target]
    mov     esi, APIC_WAKE_VECTOR
    mov     rdx, [rel g_smp_apic_base]
    call    __real_apic_send_ipi
    test    eax, eax
    jnz     .restore
    inc     byte [rel stale_sent]
.restore:
    pop     rax
.done:
    ret

; The exiting thread has left its stack and root, with the joiner still
; blocked. Hold the retirement boundary open in the test fixture.
scheduler_fixture_retirement:
    mov     rax, [rdi + sched_thread.joiner]
    test    rax, rax
    jz      .done
    cmp     dword [rdi + sched_thread.state], SCHED_RETIRING
    jne     .fail
    mov     rdx, cr3
    lea     rcx, [rel pml4_table]
    cmp     rdx, rcx
    jne     .fail
    mov     rdx, [rdi + sched_thread.stack_top]
    cmp     rsp, rdx
    jae     .off_stack
    sub     rdx, PAGE_SIZE
    cmp     rsp, rdx
    jae     .fail
.off_stack:
    cmp     dword [rax + sched_thread.state], SCHED_BLOCKED
    jne     .fail
    cmp     byte [rax + sched_thread.wait_kind], SCHED_WAIT_JOIN
    jne     .fail
    push    r12
    push    r13
    sub     rsp, 8
    mov     r12, rax
    call    timer_ns
    lea     r13, [rax + 2000000]
.pause:
    pause
    call    timer_ns
    cmp     rax, r13
    jb      .pause
    cmp     dword [r12 + sched_thread.state], SCHED_BLOCKED
    lea     rsp, [rsp + 8]
    pop     r13
    pop     r12
    jne     .fail
    inc     dword [rel retirement_pauses]
.done:
    ret
.fail:
    mov     byte [rel retirement_failed], 1
    ret

; Exercise the scheduler's AP setup call after SMP has counted the CPU online.
__wrap_user_cpu_prepare:
    cmp     dword [rel g_smp_online_cpus], 1
    jbe     __real_user_cpu_prepare
    mov     rax, [rel g_smp_apic_base]
    mov     eax, [rax + APIC_REG_ID]
    shr     eax, 24
    cmp     al, [rel bsp_apic_id]
    je      __real_user_cpu_prepare
%ifdef TEST_REJECT_AP_SETUP
    lock inc dword [rel ap_setup_rejections]
    xor     eax, eax
    ret
%else
    ; AP setup succeeds only after the BSP has started dispatching.
.wait_for_bsp:
    cmp     dword [rel service_count], 0
    jne     __real_user_cpu_prepare
    pause
    jmp     .wait_for_bsp
%endif

; Reject new reservations until a retry matches its target and idle epoch.
; The first matching retry is accepted but held for later stale delivery.
__wrap_apic_send_ipi:
    cmp     esi, APIC_WAKE_VECTOR
    jne     __real_apic_send_ipi
    cmp     dword [rel wake_retry_seen], 0
    jne     __real_apic_send_ipi
    lea     rax, [rel rejected_epoch]
    test    r8b, r8b
    jnz     .retry
    mov     [rax + rdi * 8], rcx
    mov     eax, APIC_IPI_NOT_SENT
    ret
.retry:
    cmp     [rax + rdi * 8], rcx
    jne     __real_apic_send_ipi
    xor     eax, eax
    mov     r9d, 1
    lock cmpxchg dword [rel wake_retry_seen], r9d
    jne     __real_apic_send_ipi
    mov     [rel delayed_target], edi
    mov     [rel delayed_epoch], rcx
    xor     eax, eax
    ret

section .rodata
expected_status: dd 0, 1, 0x106, 0x200, 44, 45, 46, 47, 48, SCHED_CANCELLED, 10, 11, 0x200, 0x200, 0x200
passed: db "Scheduler fixture passed", 10, 0
failed: db "Scheduler fixture failed", 10, 0
cpus_text: db "Scheduling CPUs online: ", 0
used_cpus_text: db "Scheduling CPUs used: ", 0
gap_text: db "Maximum BSP service overrun (ns): ", 0
status_text: db "Unexpected thread exit status: ", 0
wake_text: db "No rejected wake IPI was retried for the same target and idle epoch.", 10, 0
stale_text: db "The delayed and duplicate wake IPIs were not both delivered.", 10, 0
migration_text: db "No test thread migrated between CPUs.", 10, 0
align 4096
test_program:
    incbin "scheduler-program.bin"
    times PAGE_SIZE - ($ - test_program) db 0

section .bss
alignb 4096
roots:         resb THREAD_COUNT * 4 * PAGE_SIZE
user_stacks:   resb THREAD_COUNT * PAGE_SIZE
kernel_stacks: resb THREAD_COUNT * PAGE_SIZE
records:       resb THREAD_COUNT * sched_thread_size
shared_process: resb 3 * sched_process_size
scheduling_mask: resq 4
wake_retry_seen: resd 1
service_count:  resd 1
retirement_pauses: resd 1
retirement_failed: resb 1
%ifdef TEST_REJECT_AP_SETUP
ap_setup_rejections: resd 1
%endif
alignb 8
service_next:   resq 1
service_gap:    resq 1
rejected_epoch: resq 256             ; One entry per xAPIC target ID.
delayed_epoch:  resq 1
delayed_target: resd 1
stale_sent:     resb 1
alignb 4096
work_page:     resb 3 * PAGE_SIZE
