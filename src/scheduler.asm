; Ring 3 scheduler and the BSP's bounded dispatch entry.
bits 64
default rel

%include "os_constants.inc"
%include "user_abi.inc"
%include "tinyc_abi.inc"
%include "scheduler.inc"

%define LAPIC_LVT_TIMER  0x320
%define LAPIC_INITIAL    0x380
%define LAPIC_CURRENT    0x390
%define LAPIC_DIVIDE     0x3e0
%define LAPIC_MASKED     (1 << 16)
%define QUANTUM_US      5000
%define QUANTUM_NS      (QUANTUM_US * 1000)
%define IDLE_NS         (10 * QUANTUM_NS)
%define TIMER_IRQ       0x20
%define CONSOLE_IRQ     0x21
%define APIC_ID_COUNT   256
%define WAKE_SEND_ATTEMPTS 2
%define MSR_FS_BASE     0xc0000100
%define MSR_GS_BASE     0xc0000101

struc sched_cpu
    .stack_top: resq 1
    .tss_ptr:   resq 1
    .current:   resq 1
    .epoch:     resq 1
    .reserved:  resq 1
    .retry_at:  resq 1
    .slice_end: resq 1
    .idle:      resb 1
    .idle_io:   resb 1
    .wake_seen: resb 1
    .apic_id:   resb 1
    .tss:       resb TSS_SIZE
    .gdt:       resb BSP_TSS_SELECTOR + 16
    .gdtr:      resb 10
    alignb 8
endstruc

extern bsp_tss, gdt64_ptr, pml4_table, apic_send_ipi
extern g_smp_online_cpus
extern user_cpu_prepare
extern pit_delay_us, timer_ns, net_timer, console_input_irq
extern jobs_syscall, jobs_file_request, jobs_roots, jobs_roots_end, user_ap_irq_return
extern jobs_write_locked, jobs_worker_stack, job_buffer, jobs_pipe_read_buffer
extern jobs_io_active
%ifdef TEST_SCHEDULER_RETIREMENT
extern scheduler_fixture_retirement
%endif
global scheduler_run, scheduler_syscall, scheduler_fault
global scheduler_pit_irq, scheduler_lapic_irq, scheduler_wake_irq
global scheduler_ap_entry, scheduler_spurious_irq, scheduler_cpu_epoch
global scheduler_console_irq
global scheduler_runtime_init, scheduler_runtime_step, scheduler_runtime_active
global scheduler_bsp_idle, scheduler_bsp_idle_no_io
global scheduler_ap_enabled, scheduler_pit_active
global scheduler_submit, scheduler_cancel_process, scheduler_lock, scheduler_unlock
global scheduler_io_pending
global scheduler_init_frame
global scheduler_parallelism
global scheduler_service_io, scheduler_refill_output_locked
global scheduler_empty_wakes
global scheduler_dispatches, scheduler_idle_wakes, scheduler_wake_ipis
global scheduler_lock_contention, scheduler_bsp_overrun
global scheduler_bsp_service, scheduler_bsp_max_gap
global scheduler_io_cancellations

global scheduler_submit_pair, scheduler_cancel_pair

section .text

; rdi = array of initialized sched_thread records, esi = count (nonzero).
; rdx = optional BSP service callback: rdi = now, rax = positive interval in ns.
; Runs with IF clear until IRET or idle. After retirement, returns 1 for
; LAPIC scheduling or 0 for BSP-only PIT scheduling.
scheduler_run:
    push    rbp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rax, cr3
    mov     [rel host_cr3], rax
    mov     [rel host_rsp], rsp
    mov     [rel threads], rdi
    mov     [rel thread_count], esi
    mov     [rel living], esi
    mov     [rel bsp_service], rdx
    lea     rdi, [rel host_segments]
    call    save_segments
    mov     rax, [rel bsp_tss + TSS_RSP0]
    mov     [rel host_rsp0], rax
    mov     rax, cr0
    mov     [rel host_cr0], rax
    or      eax, 1 << 3                ; No live user FP/SIMD state.
    mov     cr0, rax
    lea     rsp, [rel dispatch_stack_top]
    call    timer_setup
    call    get_cpu
    mov     [rel host_cpu], r15
    mov     [r15 + sched_cpu.stack_top], rsp
    lea     rax, [rel bsp_tss]
    mov     [r15 + sched_cpu.tss_ptr], rax
    call    lock_queue
    mov     rdi, [rel threads]
    mov     r12, rdi
    mov     r13d, [rel thread_count]
.enqueue:
    mov     rdi, r12
    call    enqueue
    add     r12, sched_thread_size
    dec     r13d
    jnz     .enqueue
    ; Publish the initialized queue to APs. Each AP dispatches as soon as its
    ; own setup succeeds, independently of BSP progress.
    mov     byte [rel scheduler_started], 1
    call    unlock_queue
    jmp     dispatch

; BSP, with interrupts masked. Dynamic thread slots live for the kernel's
; lifetime. Publish the scheduler only after the queue and BSP are ready.
; rdi = thread pool, esi = number of slots, rdx = optional BSP service.
scheduler_runtime_init:
    cmp     byte [rel scheduler_runtime_active], 0
    jne     .done
    push    r15
    mov     [rel threads], rdi
    mov     [rel thread_count], esi
    mov     [rel bsp_service], rdx
    call    timer_setup
    call    get_cpu
    mov     [rel host_cpu], r15
    lea     rax, [rel dispatch_stack_top]
    mov     [r15 + sched_cpu.stack_top], rax
    lea     rax, [rel bsp_tss]
    mov     [r15 + sched_cpu.tss_ptr], rax
    mov     byte [rel scheduler_started], 1
    mov     byte [rel scheduler_runtime_active], 1
    mov     rdx, [rel lapic_base]
    test    rdx, rdx
    jz      .restore
    mov     eax, [rel g_smp_online_cpus]
    mov     ecx, SCHED_JOB_THREADS
    cmp     eax, ecx
    cmova   eax, ecx
    mov     [rel scheduler_parallelism], eax
    mov     byte [rel scheduler_ap_enabled], 1
    cmp     dword [rel g_smp_online_cpus], 1
    jbe     .restore
    mov     byte [rel ap_start_pending], 1
    call    wake_scheduler_aps
.restore:
    pop     r15
.done:
    ret

; Stop only after the online APs have reached scheduler setup. Transport
; completion does not guarantee that an AP observed the interrupt.
wake_scheduler_aps:
    push    r12
    mov     eax, [rel g_smp_online_cpus]
    dec     eax
    cmp     [rel ap_start_seen], eax
    jae     .seen
    call    timer_ns
    cmp     rax, [rel ap_start_retry_at]
    jb      .done
    add     rax, QUANTUM_NS
    mov     [rel ap_start_retry_at], rax
    mov     r12d, WAKE_SEND_ATTEMPTS
.send:
    xor     edi, edi
    mov     esi, APIC_WAKE_VECTOR | (3 << 18) ; All APs, excluding the BSP.
    mov     rdx, [rel lapic_base]
%ifdef TEST_REJECT_SCHEDULER_AP_WAKE
    cmp     byte [rel ap_start_fault], 2
    jae     .transport
    inc     byte [rel ap_start_fault]
    xor     eax, eax                   ; Second attempt is accepted but lost.
    cmp     byte [rel ap_start_fault], 2
    je      .result
    mov     eax, APIC_IPI_NOT_SENT
    jmp     .result
.transport:
%endif
    call    apic_send_ipi
.result:
    test    eax, eax
    jz      .done
    dec     r12d
    jnz     .send
    jmp     .done
.seen:
    mov     byte [rel ap_start_pending], 0
.done:
    pop     r12
    ret

; Run at most one BSP quantum and return to the shell or foreground wait.
scheduler_runtime_step:
    cmp     byte [rel ap_start_pending], 0
    je      .dispatch
    sub     rsp, 8
    call    wake_scheduler_aps
    add     rsp, 8
.dispatch:
    cmp     dword [rel living], 0
    je      .done
    push    rbp
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     rax, cr3
    mov     [rel host_cr3], rax
    mov     [rel host_rsp], rsp
    lea     rdi, [rel host_segments]
    call    save_segments
    mov     rax, [rel bsp_tss + TSS_RSP0]
    mov     [rel host_rsp0], rax
    mov     rax, cr0
    mov     [rel host_cr0], rax
    or      eax, 1 << 3
    mov     cr0, rax
    mov     r15, [rel host_cpu]
    mov     rsp, [r15 + sched_cpu.stack_top]
    mov     byte [rel bsp_dispatched], 0
    jmp     dispatch
.done:
    mov     qword [rel service_deadline], 0
    mov     qword [rel service_last], 0
    ret

; Called by the shell after synchronous I/O and console work. Those calls
; may already have consumed the one-shot timer armed at the last dispatch.
scheduler_bsp_idle:
    mov     eax, 1
    jmp     bsp_idle
scheduler_bsp_idle_no_io:
    xor     eax, eax
bsp_idle:
    cmp     dword [rel living], 0
    jne     .arm
    cmp     byte [rel ap_start_pending], 0
    je      .no_jobs
.arm:
    push    rax
    cmp     qword [rel lapic_base], 0
    jne     .lapic
    in      al, PIC_MASTER_DATA
    test    al, 1
    jz      .restore
    mov     edi, 1
    mov     esi, 1
    call    net_timer
    jmp     .restore
.lapic:
    call    timer_arm
.restore:
    pop     rax
    call    lock_queue
    cmp     qword [rel ready_head], 0
    jne     unlock_queue
    test    al, al
    jz      .idle
    cmp     byte [rel jobs_io_active], 0
    jne     .active_io
    cmp     dword [rel io_waiting], 0
    jne     unlock_queue
    jmp     .idle
.active_io:
    xor     eax, eax
.idle:
    mov     rdi, [rel host_cpu]
    mov     [rdi + sched_cpu.idle_io], al
    call    mark_idle
    call    unlock_queue
    sti
    hlt
    cli
    call    lock_queue
    mov     rdi, [rel host_cpu]
    call    clear_idle
    jmp     unlock_queue
.no_jobs:
    sti
    hlt
    cli
    ret

; BSP publishes fully initialized main threads under one queue lock.
scheduler_submit:
    xor     esi, esi
scheduler_submit_pair:
    push    r13
    push    r14
    sub     rsp, 8
    call    lock_queue
    call    submit_locked
    test    rsi, rsi
    jz      .wake
    mov     rdi, rsi
    call    submit_locked
.wake:
    call    reserve_wake
    call    unlock_queue
    call    send_wake
    add     rsp, 8
    pop     r14
    pop     r13
    ret

submit_locked:
    mov     rax, [rdi + sched_thread.process]
    inc     dword [rax + sched_process.live]
    inc     dword [rel living]
    jmp     enqueue

; BSP cancellation. Workers already in ring 3 stop at their next entry.
scheduler_cancel_process:
    xor     esi, esi
scheduler_cancel_pair:
    push    rbx
    push    r13
    push    r14
    mov     rbx, rsi
    call    lock_queue
    call    cancel_process_locked
    test    rbx, rbx
    jz      .wake
    mov     rdi, rbx
    call    cancel_process_locked
.wake:
    call    reserve_wake
    call    unlock_queue
    call    send_wake
    pop     r14
    pop     r13
    pop     rbx
    ret

cancel_process_locked:
    mov     byte [rdi + sched_process.closing], 1
    mov     r9, rdi
    mov     r10, [rel threads]
    mov     r11d, [rel thread_count]
.next:
    cmp     [r10 + sched_thread.process], r9
    jne     .advance
    call    cancel_thread_locked
.advance:
    add     r10, sched_thread_size
    dec     r11d
    jnz     .next
    ret

cancel_thread_locked:
    mov     eax, [r10 + sched_thread.state]
    test    eax, eax
    jz      .done
    cmp     eax, SCHED_RETIRING
    jae     .done
    mov     rdi, r10
    call    mark_cancelled_locked
    cmp     eax, SCHED_BLOCKED
    jne     .done
    cmp     byte [r10 + sched_thread.wait_kind], SCHED_WAIT_IO_ACTIVE
    je      .done                       ; BSP still owns the request and frame.
    mov     rdi, r10
    call    unlink_waiter
    call    enqueue
.done:
    ret

; rdi = thread. Invalidate an OPEN result that has yet to reach user mode.
mark_cancelled_locked:
    mov     byte [rdi + sched_thread.cancelled], 1
    mov     rdx, [rdi + sched_thread.process]
    test    rdx, rdx
    jz      .done
    cmp     [rdx + sched_process.open_owner], rdi
    jne     .done
    mov     qword [rdx + sched_process.open_owner], SCHED_OPEN_ABANDONED
.done:
    ret

; rdi = thread, rsi = entry RIP, rdx = user RSP.
; Return the zero-initialized frame for the caller to populate with arguments.
scheduler_init_frame:
    mov     rax, [rdi + sched_thread.stack_top]
    sub     rax, SF_SIZE
    mov     [rdi + sched_thread.saved_rsp], rax
    mov     r8, rax
    mov     rdi, rax
    xor     eax, eax
    mov     ecx, SF_SIZE / 8
    rep     stosq
    mov     [r8 + SF_RIP], rsi
    mov     [r8 + SF_RSP], rdx
    mov     qword [r8 + SF_CS], USER_CODE_SELECTOR
    mov     qword [r8 + SF_SS], USER_DATA_SELECTOR
    mov     qword [r8 + SF_FLAGS], 0x202
    mov     rax, r8
    ret

; APs enter on their permanent kernel stack after SMP bring-up.
scheduler_ap_entry:
    cmp     byte [rel scheduler_started], 0
    jne     .start
    pause
    jmp     scheduler_ap_entry
.start:
    cmp     qword [rel lapic_base], 0   ; The PIT can preempt only the BSP.
    je      park_cpu
    call    get_cpu
    mov     [r15 + sched_cpu.stack_top], rsp
    call    load_ap_tss
    call    user_cpu_prepare
    ; Record arrival even if this AP cannot execute user code.
    lock inc dword [rel ap_start_seen]
    test    eax, eax
    jz      park_cpu
    mov     rax, cr0
    or      eax, 1 << 3
    mov     cr0, rax
    mov     rax, [rel lapic_base]
    mov     dword [rax + LAPIC_DIVIDE], 3
    mov     dword [rax + LAPIC_LVT_TIMER], APIC_SCHED_VECTOR
    jmp     dispatch

load_ap_tss:
    lea     rsi, [rel gdt64_ptr + 2]
    mov     rsi, [rsi]
    lea     rdi, [r15 + sched_cpu.gdt]
    mov     ecx, BSP_TSS_SELECTOR / 8
    rep     movsq
    lea     rax, [r15 + sched_cpu.tss]
    mov     [r15 + sched_cpu.tss_ptr], rax
    mov     word [rax + TSS_IO_MAP], TSS_SIZE
    mov     word [rdi], TSS_SIZE - 1
    mov     [rdi + 2], ax
    shr     rax, 16
    mov     [rdi + 4], al
    mov     byte [rdi + 5], 0x89
    mov     [rdi + 7], ah
    shr     rax, 16
    mov     [rdi + 8], rax
    lea     rax, [r15 + sched_cpu.gdt]
    mov     word [r15 + sched_cpu.gdtr], BSP_TSS_SELECTOR + 15
    mov     [r15 + sched_cpu.gdtr + 2], rax
    lgdt    [r15 + sched_cpu.gdtr]
    mov     ax, BSP_TSS_SELECTOR
    ltr     ax
    ret

; Fetch the local scheduler record. The PIT-only fixture uses record zero.
get_cpu:
    xor     edx, edx
    mov     rax, [rel lapic_base]
    test    rax, rax
    jz      .record
    mov     edx, [rax + APIC_REG_ID]
    shr     edx, 24
.record:
    lea     r15, [rel cpus]
    imul    eax, edx, sched_cpu_size
    add     r15, rax
    mov     [r15 + sched_cpu.apic_id], dl
    ret

; Entry stubs from the test IDT. A kernel-mode timer can only arrive in idle.
scheduler_pit_irq:
    test    byte [rsp + 8], 3
    jnz     .user
    push    rax
    mov     al, PIC_EOI
    out     PIC_MASTER_CMD, al
    pop     rax
    iretq
.user:
    push    0
    push    TIMER_IRQ
    jmp     save_user

scheduler_console_irq:
    test    byte [rsp + 8], 3
    jz      console_input_irq
    push    0
    push    CONSOLE_IRQ
    jmp     save_user

scheduler_lapic_irq:
    test    byte [rsp + 8], 3
    jnz     .user
    push    rax
    mov     rax, [rel lapic_base]
    mov     dword [rax + APIC_REG_EOI], 0
    pop     rax
    iretq
.user:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .scheduled
    SCHED_JUMP_MANAGED .scheduled
    jmp     scheduler_legacy_irq
.scheduled:
    push    0
    push    APIC_SCHED_VECTOR
    jmp     save_user

scheduler_wake_irq:
    test    byte [rsp + 8], 3
    jnz     .user
    push    rax
    mov     rax, [rel lapic_base]
    mov     dword [rax + APIC_REG_EOI], 0
    pop     rax
    push    rax
    push    rdx
    push    r15
    call    get_cpu
    mov     byte [r15 + sched_cpu.wake_seen], 1
    pop     r15
    pop     rdx
    pop     rax
    iretq
.user:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .scheduled
    SCHED_JUMP_MANAGED .scheduled
    jmp     scheduler_legacy_irq
.scheduled:
    push    0
    push    APIC_WAKE_VECTOR
    jmp     save_user

scheduler_legacy_irq:
    push    rax
    mov     rax, [rel lapic_base]
    mov     dword [rax + APIC_REG_EOI], 0
    pop     rax
    jmp     user_ap_irq_return

scheduler_spurious_irq:
    test    byte [rsp + 8], 3
    jz      .return
    push    0
    push    APIC_SPURIOUS_VECTOR
    jmp     save_user
.return:
    iretq

scheduler_syscall:
    push    0
    push    USER_SYSCALL_VECTOR
scheduler_fault:                       ; Exception stubs supplied vector and error.
save_user:
    push    rax
    push    rbx
    push    rcx
    push    rdx
    push    rbp
    push    rsi
    push    rdi
    push    r8
    push    r9
    push    r10
    push    r11
    push    r12
    push    r13
    push    r14
    push    r15
    cld
    call    get_cpu
    mov     rbx, [r15 + sched_cpu.current]
%ifdef TEST_SCHEDULER_RETIREMENT
    mov     rax, [r15 + sched_cpu.tss_ptr]
    mov     rdx, [rbx + sched_thread.stack_top]
    cmp     [rax + TSS_RSP0], rdx
    jne     .wrong_fixture_stack
    lea     rax, [rsp + SF_SIZE]
    cmp     rax, rdx
    jne     .wrong_fixture_stack
%endif
    mov     [rbx + sched_thread.saved_rsp], rsp
    mov     r12, rsp
    and     rsp, -16
    mov     eax, [r12 + SF_VECTOR]
    cmp     eax, TIMER_IRQ
    je      .pit
    cmp     eax, APIC_SCHED_VECTOR
    je      .lapic
    cmp     eax, APIC_WAKE_VECTOR
    je      .ipi
    cmp     eax, CONSOLE_IRQ
    je      .console
    cmp     eax, APIC_SPURIOUS_VECTOR
    je      .check_return
    cmp     eax, USER_SYSCALL_VECTOR
    je      .syscall
    mov     byte [rbx + sched_thread.exit_reason], SCHED_EXIT_FAULT
    or      eax, 0x100
    jmp     .exit
%ifdef TEST_SCHEDULER_RETIREMENT
.wrong_fixture_stack:
    mov     eax, 0x300
    jmp     .exit
%endif
.pit:
    mov     al, PIC_EOI
    out     PIC_MASTER_CMD, al
    cmp     qword [rel lapic_base], 0
    jne     .check_return
    jmp     .tick
.lapic:
    mov     rax, [rel lapic_base]
    mov     dword [rax + APIC_REG_EOI], 0
.tick:
    call    check_stack
    jc      .bad_stack
    call    lock_queue
    cmp     byte [rbx + sched_thread.cancelled], 0
    jne     .cancel_locked
    cmp     r15, [rel host_cpu]
    jne     .quantum_elapsed
    cmp     qword [rel bsp_service], 0
    je      .quantum_elapsed
    call    timer_ns
    cmp     rax, [r15 + sched_cpu.slice_end]
    jae     .quantum_elapsed
    call    unlock_queue
    jmp     restore_user              ; Service timer fired within the quantum.
.quantum_elapsed:
    call    wake_sleepers
    cmp     byte [rel scheduler_runtime_active], 0
    je      .check_queue
    cmp     r15, [rel host_cpu]
    je      .reschedule_locked
.check_queue:
    cmp     qword [rel ready_head], 0
    je      .keep_running
    inc     dword [rbx + sched_thread.preemptions]
    jmp     .reschedule_locked
.keep_running:
    call    unlock_queue
    jmp     resume_current
.ipi:
    mov     rax, [rel lapic_base]
    mov     dword [rax + APIC_REG_EOI], 0
    jmp     .check_return
.console:
    mov     al, PIC_EOI
    out     PIC_MASTER_CMD, al
.check_return:
    call    check_stack
    jc      .bad_stack
    jmp     restore_user
.syscall:
    call    check_stack
    jc      .bad_stack
    mov     rax, [r12 + SF_RAX]
    cmp     rax, USER_SYS_EXIT
    je      .user_exit
    cmp     rax, SCHED_SYS_YIELD
    je      .yield
    cmp     rax, SCHED_SYS_SLEEP
    je      .sleep
    cmp     rax, SCHED_SYS_WAIT
    je      .wait_word
    cmp     rax, SCHED_SYS_WAKE
    je      .wake_word
    cmp     rax, SCHED_SYS_JOIN
    je      .join
    cmp     rax, SCHED_SYS_CANCEL
    je      .cancel
    cmp     rax, SCHED_SYS_TIME
    jne     .runtime_call
    call    timer_ns
    jmp     .return
.runtime_call:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .invalid
    cmp     rax, SCHED_SYS_SPAWN
    je      .spawn
    cmp     rax, USER_SYS_WORKERS_START
    je      .legacy_start
    cmp     rax, USER_SYS_WORKERS_JOIN
    je      .legacy_join
    cmp     rax, USER_SYS_READ_STDIN
    je      .pipe_read
    cmp     rax, USER_SYS_WRITE
    je      .write
    cmp     rax, TINYC_SYS_PUBLISH
    je      .defer_io
    cmp     rax, USER_SYS_OPEN_READ
    jb      .console_call
    cmp     rax, USER_SYS_CLOSE
    jbe     .defer_io
.console_call:
    mov     rdi, rbx
    mov     rsi, r12
    call    jobs_syscall
    cmp     qword [r12 + SF_RAX], USER_SYS_PRESENT_TEXT
    jne     .return
    test    rax, rax
    jnz     .return
    call    timer_ns
    add     rax, 250000000
    jmp     .sleep_until
.write:
    mov     rax, [rbx + sched_thread.process]
    cmp     byte [rax + sched_process.pipe_writer], 0
    jne     .pipe_write
    cmp     byte [rax + sched_process.redirected], 0
    jne     .defer_io
    call    lock_queue
    mov     rdi, rbx
    mov     rsi, r12
    call    jobs_write_locked
    cmp     rax, SCHED_OUTPUT_FULL
    jne     .write_result
    mov     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_OUTPUT
    jmp     .block
.write_result:
    call    unlock_queue
    jmp     .return
.pipe_read:
    mov     edx, SCHED_WAIT_PIPE_READ
    jmp     .pipe
.pipe_write:
    mov     edx, SCHED_WAIT_PIPE_WRITE
.pipe:
    ; Check cancellation under the lock before touching either endpoint.
    call    lock_queue
    cmp     byte [rbx + sched_thread.cancelled], 0
    jne     .cancel_locked
    mov     [rbx + sched_thread.wait_kind], dl
    mov     rdi, rbx
    call    pipe_call_locked
    cmp     rax, SCHED_PIPE_PENDING
    je      .block
    mov     byte [rbx + sched_thread.wait_kind], 0
    mov     [r12 + SF_RAX], rax
    call    reserve_wake
    call    unlock_queue
    call    send_wake
    jmp     restore_user
.defer_io:
    call    lock_queue
    inc     dword [rel io_waiting]
    mov     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_IO
    jmp     .block
.spawn:
    call    lock_queue
    mov     rdi, [rbx + sched_thread.process]
    mov     rsi, [r12 + SF_RDI]
    mov     rdx, [r12 + SF_RSI]
    xor     ecx, ecx
    xor     r8d, r8d
    call    spawn_locked
    test    rax, rax
    jz      .invalid_locked
    mov     rax, [rax + sched_thread.id]
    jmp     .spawn_result
.legacy_start:
    call    lock_queue
    mov     rdi, [rbx + sched_thread.process]
    cmp     [rdi + sched_process.threads], rbx
    jne     .invalid_locked
    cmp     byte [rdi + sched_process.legacy_open], 0
    je      .invalid_locked
    cmp     byte [rdi + sched_process.legacy_started], 0
    jne     .invalid_locked
    mov     rsi, [r12 + SF_RDI]
    call    worker_entry_valid
    jc      .invalid_locked
    cmp     dword [rdi + sched_process.live], 1
    jne     .invalid_locked
    ; Allocate every requested lane before publishing the legacy batch.
    mov     r13d, 1
    mov     r14, [rdi + sched_process.threads]
.legacy_stacks:
    cmp     r13d, [rel scheduler_parallelism]
    jae     .legacy_begin
    add     r14, sched_thread_size
    mov     rdi, r14
    call    jobs_worker_stack
    test    rax, rax
    jz      .invalid_locked
    inc     r13d
    jmp     .legacy_stacks
.legacy_begin:
    mov     rdi, [rbx + sched_thread.process]
    mov     byte [rdi + sched_process.legacy_started], 1
    mov     byte [rdi + sched_process.legacy_failed], 0
    mov     r13d, 1
.legacy_next:
    cmp     r13d, [rel scheduler_parallelism]
    jae     .legacy_started
    mov     rdi, [rbx + sched_thread.process]
    mov     rsi, [r12 + SF_RDI]
    mov     edx, r13d
    mov     ecx, [rel scheduler_parallelism]
    mov     r8, USER_WORK_PAGE
    call    spawn_locked
    test    rax, rax
    jz      .legacy_failed
    mov     byte [rax + sched_thread.legacy_worker], 1
    mov     rdi, [rbx + sched_thread.process]
    inc     dword [rdi + sched_process.legacy_live]
    inc     r13d
    jmp     .legacy_next
.legacy_started:
    xor     eax, eax
    jmp     .spawn_result
.legacy_failed:
    mov     rax, -2
.spawn_result:
    mov     [r12 + SF_RAX], rax
    call    reserve_wake
    call    unlock_queue
    call    send_wake
    jmp     restore_user
.legacy_join:
    call    lock_queue
    mov     rdi, [rbx + sched_thread.process]
    cmp     [rdi + sched_process.threads], rbx
    jne     .invalid_locked
    cmp     byte [rdi + sched_process.legacy_started], 0
    je      .invalid_locked
    cmp     dword [rdi + sched_process.legacy_live], 0
    je      .legacy_status
    mov     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_LEGACY
    jmp     .block
.legacy_status:
    mov     byte [rdi + sched_process.legacy_started], 0
    movzx   eax, byte [rdi + sched_process.legacy_failed]
    neg     rax
    call    unlock_queue
    jmp     .return
.invalid:
    mov     rax, -1
.return:
    mov     [r12 + SF_RAX], rax
    jmp     restore_user
.yield:
    mov     qword [r12 + SF_RAX], 0
    jmp     .reschedule
.sleep:
    mov     rax, [r12 + SF_RDI]
.sleep_until:
    mov     [rbx + sched_thread.wait_key], rax
    mov     qword [r12 + SF_RAX], 0
    call    lock_queue
    inc     dword [rel sleeping_count]
    mov     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_SLEEP
.block:
    cmp     byte [rbx + sched_thread.cancelled], 0
    je      .park_waiter
    mov     rdi, rbx
    call    unlink_waiter
    jmp     .cancel_locked
.park_waiter:
    mov     dword [rbx + sched_thread.state], SCHED_BLOCKED
    jmp     .reschedule_locked
.wait_word:
    call    lock_queue
    call    work_word
    jc      .invalid_locked
    mov     eax, [r12 + SF_RSI]
    cmp     [rsi + rdx], eax
    jne     .changed
    inc     qword [rcx + sched_process.wait_refs]
    mov     [rbx + sched_thread.wait_key], rdx
    mov     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_WORD
    mov     qword [r12 + SF_RAX], 0
    jmp     .block
.changed:
    call    unlock_queue
    mov     rax, -2
    jmp     .return
.wake_word:
    call    lock_queue
    call    work_word
    jc      .invalid_locked
    xor     r8d, r8d
    mov     r9d, [rel thread_count]
    mov     r10, [rel threads]
.wake_next:
    cmp     qword [r10 + sched_thread.process], rcx
    jne     .advance
    cmp     byte [r10 + sched_thread.wait_kind], SCHED_WAIT_WORD
    jne     .advance
    cmp     qword [r10 + sched_thread.wait_key], rdx
    jne     .advance
    mov     byte [r10 + sched_thread.wait_kind], 0
    dec     qword [rcx + sched_process.wait_refs]
    inc     r8d
    mov     rdi, r10
    call    enqueue
.advance:
    add     r10, sched_thread_size
    dec     r9d
    jnz     .wake_next
    mov     [r12 + SF_RAX], r8
    call    reserve_wake
    call    unlock_queue
    call    send_wake
    jmp     restore_user
.join:
    call    lock_queue
    call    sibling_lookup
    jc      .invalid_locked
    cmp     qword [rax + sched_thread.joiner], 0
    jne     .invalid_locked
    cmp     byte [rax + sched_thread.joined], 0
    jne     .invalid_locked
    cmp     dword [rax + sched_thread.state], SCHED_RECLAIMABLE
    je      .collect
    mov     rsi, rax
.check_cycle:
    cmp     byte [rsi + sched_thread.wait_kind], SCHED_WAIT_JOIN
    jne     .register_join
    mov     rsi, [rsi + sched_thread.wait_key]
    cmp     rsi, rbx
    je      .invalid_locked
    jmp     .check_cycle
.register_join:
    mov     [rax + sched_thread.joiner], rbx
    mov     [rbx + sched_thread.wait_key], rax
    mov     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_JOIN
    jmp     .block
.collect:
    mov     byte [rax + sched_thread.joined], 1
    mov     rax, [rax + sched_thread.status]
    call    unlock_queue
    jmp     .return
.invalid_locked:
    call    unlock_queue
    jmp     .invalid
.cancel:
    call    lock_queue
    call    sibling_lookup
    jc      .invalid_locked
    cmp     dword [rax + sched_thread.state], SCHED_RETIRING
    jae     .invalid_locked
    mov     rdi, rax
    call    mark_cancelled_locked
    cmp     dword [rax + sched_thread.state], SCHED_BLOCKED
    jne     .cancel_sent
    cmp     byte [rax + sched_thread.wait_kind], SCHED_WAIT_IO_ACTIVE
    jne     .cancel_parked
    inc     qword [rel scheduler_io_cancellations]
    jmp     .cancel_sent
.cancel_parked:
    mov     rdi, rax
    call    unlink_waiter
    call    enqueue
.cancel_sent:
    mov     qword [r12 + SF_RAX], 0
    call    reserve_wake
    call    unlock_queue
    call    send_wake
    jmp     restore_user
.user_exit:
    mov     eax, [r12 + SF_RDI]
    jmp     .exit
.bad_stack:
    mov     byte [rbx + sched_thread.exit_reason], SCHED_EXIT_STACK
    mov     eax, 0x200
.exit:
    mov     [rbx + sched_thread.status], rax
    call    lock_queue
    cmp     byte [rbx + sched_thread.cancelled], 0
    je      .retiring
.cancel_locked:
    mov     byte [rbx + sched_thread.exit_reason], SCHED_EXIT_CANCEL
    mov     qword [rbx + sched_thread.status], SCHED_CANCELLED
.retiring:
    mov     dword [rbx + sched_thread.state], SCHED_RETIRING
    jmp     .reschedule_locked
.reschedule:
    call    lock_queue
.reschedule_locked:
    lea     rdi, [rbx + sched_thread.segments]
    call    save_segments
    mov     rsp, [r15 + sched_cpu.stack_top]
    mov     rax, [r15 + sched_cpu.tss_ptr]
    mov     [rax + TSS_RSP0], rsp
    mov     qword [r15 + sched_cpu.current], 0
    cmp     dword [rbx + sched_thread.state], SCHED_RUNNING
    jne     .blocked_or_retiring
    mov     rdi, rbx
    call    enqueue
    jmp     dispatch_locked
.blocked_or_retiring:
    cmp     dword [rbx + sched_thread.state], SCHED_RETIRING
    je      retire_locked
    cmp     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_IO
    jne     dispatch_locked
    mov     rax, [rel host_cpu]
    cmp     byte [rax + sched_cpu.idle_io], 0
    je      dispatch_locked
    cmp     qword [rax + sched_cpu.reserved], 0
    jne     dispatch_locked
    call    reserve_target
    call    unlock_queue
    call    send_wake
    jmp     dispatch
retire_locked:
    lea     rax, [rel pml4_table]
    mov     cr3, rax
    mov     qword [rbx + sched_thread.saved_rsp], 0
%ifdef TEST_SCHEDULER_RETIREMENT
    mov     rdi, rbx
    call    scheduler_fixture_retirement
%endif
    mov     dword [rbx + sched_thread.state], SCHED_RECLAIMABLE
    cmp     byte [rel scheduler_runtime_active], 0
    je      .joiner
    mov     rdi, [rbx + sched_thread.process]
    cmp     [rdi + sched_process.threads], rbx
    jne     .legacy_worker
    call    cancel_process_locked
    jmp     .joiner
.legacy_worker:
    cmp     byte [rbx + sched_thread.legacy_worker], 0
    je      .joiner
    mov     byte [rbx + sched_thread.joined], 1
    cmp     qword [rbx + sched_thread.status], 0
    je      .legacy_finished
    mov     byte [rdi + sched_process.legacy_failed], 1
    mov     r10, [rdi + sched_process.threads]
    mov     r11d, SCHED_JOB_THREADS
.cancel_legacy:
    cmp     byte [r10 + sched_thread.legacy_worker], 0
    je      .legacy_next
    call    cancel_thread_locked
.legacy_next:
    add     r10, sched_thread_size
    dec     r11d
    jnz     .cancel_legacy
    mov     rdi, [rbx + sched_thread.process]
.legacy_finished:
    dec     dword [rdi + sched_process.legacy_live]
    jnz     .joiner
    movzx   edx, byte [rdi + sched_process.legacy_failed]
    neg     rdx
    mov     rdi, [rdi + sched_process.threads]
    cmp     byte [rdi + sched_thread.wait_kind], SCHED_WAIT_LEGACY
    jne     .joiner
    mov     rax, [rbx + sched_thread.process]
    mov     byte [rax + sched_process.legacy_started], 0
    mov     byte [rdi + sched_thread.wait_kind], 0
    mov     rax, [rdi + sched_thread.saved_rsp]
    mov     [rax + SF_RAX], rdx
    call    enqueue
.joiner:
    mov     rdi, [rbx + sched_thread.joiner]
    test    rdi, rdi
    jz      .retired
    mov     qword [rbx + sched_thread.joiner], 0
    mov     byte [rbx + sched_thread.joined], 1
    mov     byte [rdi + sched_thread.wait_kind], 0
    mov     rax, [rdi + sched_thread.saved_rsp]
    mov     rdx, [rbx + sched_thread.status]
    mov     [rax + SF_RAX], rdx
    call    enqueue
.retired:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .decrement
    mov     rdi, [rbx + sched_thread.process]
    cmp     dword [rdi + sched_process.live], 1
    jne     .live
    cmp     qword [rdi + sched_process.pipe], 0
    je      .live
    call    pipe_close_locked
    mov     rdi, [rbx + sched_thread.process]
.live:
    dec     dword [rdi + sched_process.live]
.decrement:
    dec     dword [rel living]
    jmp     dispatch_locked

dispatch:
    call    lock_queue
dispatch_locked:
    mov     rdi, r15
    call    clear_idle
    cmp     byte [rel scheduler_runtime_active], 0
    je      .fixture
    cmp     r15, [rel host_cpu]
    jne     .runtime_ap
    cmp     byte [rel bsp_dispatched], 0
    jne     return_to_bsp
.runtime_ap:
    cmp     dword [rel living], 0
    je      dispatch_idle
    jmp     .ready
.fixture:
    cmp     dword [rel living], 0
    je      all_retired
.ready:
    call    wake_sleepers
    mov     rbx, [rel ready_head]
    test    rbx, rbx
    jz      dispatch_idle
    mov     rax, [rbx + sched_thread.next]
    mov     [rel ready_head], rax
    test    rax, rax
    jnz     .claimed
    mov     [rel ready_tail], rax
.claimed:
    cmp     byte [rbx + sched_thread.cancelled], 0
    je      .switch
    mov     qword [rbx + sched_thread.status], SCHED_CANCELLED
    mov     byte [rbx + sched_thread.exit_reason], SCHED_EXIT_CANCEL
    mov     dword [rbx + sched_thread.state], SCHED_RETIRING
    jmp     retire_locked
.switch:
    cmp     r15, [rel host_cpu]
    jne     .claimed_cpu
    mov     byte [rel bsp_dispatched], 1
.claimed_cpu:
    inc     qword [rel scheduler_dispatches]
    mov     dword [rbx + sched_thread.state], SCHED_RUNNING
    mov     [r15 + sched_cpu.current], rbx
    movzx   ecx, byte [r15 + sched_cpu.apic_id]
    bts     qword [rbx + sched_thread.cpu_mask], rcx
    mov     byte [r15 + sched_cpu.wake_seen], 0
    cmp     byte [rel scheduler_runtime_active], 0
    je      .wake
    mov     rax, [rbx + sched_thread.process]
    bts     qword [rax + sched_process.cpu_mask], rcx
    cmp     [rax + sched_process.open_owner], rbx
    jne     .wake
    mov     qword [rax + sched_process.open_owner], 0
.wake:
    call    reserve_wake
    call    unlock_queue
    call    send_wake
    lea     rdi, [rbx + sched_thread.segments]
    call    load_segments
    mov     rax, [rbx + sched_thread.stack_top]
    mov     rdx, [r15 + sched_cpu.tss_ptr]
    mov     [rdx + TSS_RSP0], rax
    mov     rax, cr3
    cmp     rax, [rbx + sched_thread.root]
    je      resume_current
    mov     rax, [rbx + sched_thread.root]
    mov     cr3, rax
resume_current:
    cmp     r15, [rel host_cpu]
    jne     .regular
    cmp     qword [rel bsp_service], 0
    je      .regular
    call    timer_ns
    add     rax, QUANTUM_NS
    mov     [r15 + sched_cpu.slice_end], rax
    jmp     restore_user
.regular:
    call    timer_arm
restore_user:
    call    bsp_checkpoint
    mov     rsp, [rbx + sched_thread.saved_rsp]
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     r11
    pop     r10
    pop     r9
    pop     r8
    pop     rdi
    pop     rsi
    pop     rbp
    pop     rdx
    pop     rcx
    pop     rbx
    pop     rax
    add     rsp, 16
    iretq

; CS and SS live in the IRET frame. Preserve selectors and the separately
; cached FS/GS bases only on a context switch.
save_segments:
    mov     [rdi + sched_segments.ds], ds
    mov     [rdi + sched_segments.es], es
    mov     [rdi + sched_segments.fs], fs
    mov     [rdi + sched_segments.gs], gs
    mov     ecx, MSR_FS_BASE
    rdmsr
    mov     [rdi + sched_segments.fs_base], eax
    mov     [rdi + sched_segments.fs_base + 4], edx
    mov     ecx, MSR_GS_BASE
    rdmsr
    mov     [rdi + sched_segments.gs_base], eax
    mov     [rdi + sched_segments.gs_base + 4], edx
    ret

load_segments:
    mov     ds, [rdi + sched_segments.ds]
    mov     es, [rdi + sched_segments.es]
    mov     fs, [rdi + sched_segments.fs]
    mov     gs, [rdi + sched_segments.gs]
    mov     ecx, MSR_FS_BASE
    mov     eax, [rdi + sched_segments.fs_base]
    mov     edx, [rdi + sched_segments.fs_base + 4]
    wrmsr
    mov     ecx, MSR_GS_BASE
    mov     eax, [rdi + sched_segments.gs_base]
    mov     edx, [rdi + sched_segments.gs_base + 4]
    wrmsr
    ret

dispatch_idle:
    cmp     byte [r15 + sched_cpu.wake_seen], 0
    je      .mode
    inc     qword [rel scheduler_empty_wakes]
    mov     byte [r15 + sched_cpu.wake_seen], 0
.mode:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .idle
    cmp     r15, [rel host_cpu]
    je      return_to_bsp
    ; The BSP already checks scheduling work at its service ticks. APs
    ; can leave their timer off until there is a runnable thread.
    lea     rax, [rel pml4_table]
    mov     cr3, rax
    mov     rdi, r15
    call    mark_idle
    call    unlock_queue
    mov     rax, [rel lapic_base]
    mov     dword [rax + LAPIC_INITIAL], 0
    jmp     .halt
.idle:
    lea     rax, [rel pml4_table]
    mov     cr3, rax
    mov     rdi, r15
    call    mark_idle
    mov     ecx, 10                   ; 50 ms lost-IPI fallback.
    cmp     dword [rel sleeping_count], 0
    je      .arm
    mov     ecx, 1                    ; Check sleeping threads every quantum.
.arm:
    call    unlock_queue
    cmp     r15, [rel host_cpu]
    jne     .regular
    cmp     qword [rel bsp_service], 0
    je      .regular
    imul    ecx, QUANTUM_NS
    mov     r12d, ecx
    call    timer_ns
    add     rax, r12
    mov     [r15 + sched_cpu.slice_end], rax
    call    bsp_checkpoint
    jmp     .halt
.regular:
    call    timer_arm_multiple
.halt:
    sti
    hlt
    cli
    jmp     dispatch

; Both the scheduler and the BSP shell use the locked idle reservation.
mark_idle:
    inc     qword [rdi + sched_cpu.epoch]
    mov     byte [rdi + sched_cpu.idle], 1
    inc     dword [rel idle_count]
    ret

clear_idle:
    cmp     byte [rdi + sched_cpu.idle], 0
    je      .done
    dec     dword [rel idle_count]
    inc     qword [rel scheduler_idle_wakes]
    mov     byte [rdi + sched_cpu.idle], 0
    mov     byte [rdi + sched_cpu.idle_io], 0
    mov     qword [rdi + sched_cpu.reserved], 0
.done:
    ret

return_to_bsp:
    mov     rax, [rel host_cr3]       ; Disk checkpoints can dispatch from an app syscall.
    mov     cr3, rax
    call    unlock_queue
    call    timer_arm
    jmp     finish.restore

all_retired:
    call    unlock_queue
    cmp     r15, [rel host_cpu]
    je      finish
park_cpu:
    cli
.park:
    hlt
    jmp     .park

; BSP callers save IF in r11 across their bounded critical section.
scheduler_lock:
    pushfq
    cli
    call    lock_queue
    pop     r11
    ret

scheduler_unlock:
    call    unlock_queue
    push    r11
    popfq
    ret

; Internal entry paths already have IF clear.
lock_queue:
    lock bts dword [rel queue_lock], 0
    jnc     .got
    lock inc qword [rel scheduler_lock_contention]
.wait:
    pause
    test    byte [rel queue_lock], 1
    jnz     .wait
    jmp     lock_queue
.got:
    ret

unlock_queue:
    mov     dword [rel queue_lock], 0
    ret

; Fixture observation. edi = xAPIC ID. Return its last idle epoch in rax
; and whether the target is currently idle in edx.
scheduler_cpu_epoch:
    imul    edi, sched_cpu_size
    lea     rdx, [rel cpus]
    add     rdx, rdi
    call    lock_queue
    mov     rax, [rdx + sched_cpu.epoch]
    movzx   edx, byte [rdx + sched_cpu.idle]
    jmp     unlock_queue

; With the lock held, reserve an idle target for any remaining work.
; Returns target and epoch in r13/r14, or a null target.
reserve_wake:
    xor     r13d, r13d
    cmp     dword [rel idle_count], 0
    je      .done
    cmp     qword [rel ready_head], 0
    je      .done
    lea     rax, [rel cpus]
    mov     ecx, APIC_ID_COUNT
.next:
    cmp     byte [rax + sched_cpu.idle], 0
    je      .advance
    cmp     qword [rax + sched_cpu.reserved], 0
    je      reserve_target
    ; The BSP owns the watchdog for lost runtime wakes. Retry a reservation
    ; only when work is still ready and its epoch has gone unobserved.
    cmp     byte [rel scheduler_runtime_active], 0
    je      .advance
    cmp     r15, [rel host_cpu]
    jne     .advance
    push    rax
    push    rcx
    call    timer_ns
    mov     rdx, rax
    pop     rcx
    pop     rax
    cmp     rdx, [rax + sched_cpu.retry_at]
    jb      .advance
    jmp     reserve_target
.advance:
    add     rax, sched_cpu_size
    dec     ecx
    jnz     .next
.done:
    ret

; rax = an idle CPU with no reservation, under the queue lock.
reserve_target:
    mov     r14, [rax + sched_cpu.epoch]
    mov     [rax + sched_cpu.reserved], r14
    mov     r13, rax
    cmp     byte [rel scheduler_runtime_active], 0
    je      .done
    sub     rsp, 8
    call    timer_ns
    add     rsp, 8
    add     rax, IDLE_NS
    mov     [r13 + sched_cpu.retry_at], rax
.done:
    ret

send_wake:
    test    r13, r13
    jz      .done
    push    r12
    mov     r12d, WAKE_SEND_ATTEMPTS
.check:
    call    lock_queue
    cmp     [r13 + sched_cpu.reserved], r14
    jne     .unlock
    cmp     qword [rel ready_head], 0
    jne     .send
    cmp     byte [r13 + sched_cpu.idle_io], 0
    je      .withdraw
    cmp     dword [rel io_waiting], 0
    je      .withdraw
.send:
    call    unlock_queue
    movzx   edi, byte [r13 + sched_cpu.apic_id]
    mov     esi, APIC_WAKE_VECTOR
    mov     rdx, [rel lapic_base]
    ; The fixture's transport wrapper also observes the epoch and retry flag.
    mov     rcx, r14
    cmp     r12d, WAKE_SEND_ATTEMPTS
    setb    r8b
    lock inc qword [rel scheduler_wake_ipis]
    call    apic_send_ipi
    cmp     eax, APIC_IPI_NOT_SENT
    jne     .sent
    dec     r12d
    jnz     .check
    jmp     .sent
.withdraw:
    mov     qword [r13 + sched_cpu.reserved], 0
.unlock:
    call    unlock_queue
.sent:
    pop     r12
.done:
    ret

; rdi = thread. The caller holds the ready-queue lock.
enqueue:
    mov     dword [rdi + sched_thread.state], SCHED_READY
    mov     qword [rdi + sched_thread.next], 0
    mov     rax, [rel ready_tail]
    mov     [rel ready_tail], rdi
    test    rax, rax
    jz      .first
    mov     [rax + sched_thread.next], rdi
    ret
.first:
    mov     [rel ready_head], rdi
    ret

; rdi = job process. The BSP has copied its foreground output and still
; holds the queue lock. Complete parked writes before making writers ready.
scheduler_refill_output_locked:
    push    r12
    push    r13
    push    r14
    mov     r14, rdi
    movzx   r13d, byte [r14 + sched_process.output_cursor]
    lea     eax, [r13 + 1]
    and     eax, SCHED_JOB_THREADS - 1
    mov     [r14 + sched_process.output_cursor], al
    mov     r12d, SCHED_JOB_THREADS
.next:
    imul    eax, r13d, sched_thread_size
    add     rax, [r14 + sched_process.threads]
    cmp     byte [rax + sched_thread.wait_kind], SCHED_WAIT_OUTPUT
    jne     .advance
    mov     rdi, rax
    mov     rsi, [rax + sched_thread.saved_rsp]
    call    jobs_write_locked
    cmp     rax, SCHED_OUTPUT_FULL
    je      .advance
    mov     rsi, [rdi + sched_thread.saved_rsp]
    mov     [rsi + SF_RAX], rax
    mov     byte [rdi + sched_thread.wait_kind], 0
    call    enqueue
.advance:
    inc     r13d
    and     r13d, SCHED_JOB_THREADS - 1
    dec     r12d
    jnz     .next
    pop     r14
    pop     r13
    pop     r12
    ret

wake_sleepers:
    cmp     dword [rel sleeping_count], 0
    je      .done
    push    r13
    push    r14
    sub     rsp, 8
    call    timer_ns
    mov     rdx, rax
    mov     r13, [rel threads]
    mov     r14d, [rel thread_count]
.next:
    cmp     byte [r13 + sched_thread.wait_kind], SCHED_WAIT_SLEEP
    jne     .advance
    cmp     rdx, [r13 + sched_thread.wait_key]
    jb      .advance
    dec     dword [rel sleeping_count]
    mov     byte [r13 + sched_thread.wait_kind], 0
    mov     rdi, r13
    call    enqueue
.advance:
    add     r13, sched_thread_size
    dec     r14d
    jnz     .next
    add     rsp, 8
    pop     r14
    pop     r13
.done:
    ret

check_stack:
    mov     rax, [r12 + SF_RSP]
    cmp     rax, [rbx + sched_thread.stack_base]
    jb      .bad
    cmp     rax, [rbx + sched_thread.stack_limit]
    ja      .bad
    clc
    ret
.bad:
    stc
    ret

; With the queue lock held, resolve an aligned word without touching a user VA.
; rcx = owner, rsi = identity-mapped physical page, rdx = aligned byte offset.
work_word:
    mov     rcx, [rbx + sched_thread.process]
    test    rcx, rcx
    jz      .bad
    cmp     byte [rcx + sched_process.closing], 0
    jne     .bad
    mov     rsi, [rcx + sched_process.work_page]
    test    rsi, rsi
    jz      .bad
    mov     rdx, [r12 + SF_RDI]
    cmp     rdx, PAGE_SIZE - 4
    ja      .bad
    test    dl, 3
    jnz     .bad
    clc
    ret
.bad:
    stc
    ret

; Resolve a join/cancel handle in the caller's process under the queue lock.
sibling_lookup:
    mov     rcx, [rbx + sched_thread.process]
    test    rcx, rcx
    jz      .bad
    mov     rdx, [r12 + SF_RDI]
    test    rdx, rdx
    jz      .bad
    mov     rax, [rel threads]
    mov     esi, [rel thread_count]
.find:
    cmp     [rax + sched_thread.id], rdx
    jne     .next
    cmp     [rax + sched_thread.process], rcx
    je      .found
.next:
    add     rax, sched_thread_size
    dec     esi
    jnz     .find
    jmp     .bad
.found:
    cmp     rax, rbx
    je      .bad
    clc
    ret
.bad:
    stc
    ret

; Cancel a fully parked thread's wait while holding the queue lock.
unlink_waiter:
    mov     al, [rdi + sched_thread.wait_kind]
    cmp     al, SCHED_WAIT_PIPE_READ
    je      pipe_unlink_locked
    cmp     al, SCHED_WAIT_PIPE_WRITE
    je      pipe_unlink_locked
    mov     byte [rdi + sched_thread.wait_kind], 0
    cmp     al, SCHED_WAIT_SLEEP
    je      .sleep
    cmp     al, SCHED_WAIT_JOIN
    je      .join
    cmp     al, SCHED_WAIT_IO
    je      .io
    cmp     al, SCHED_WAIT_WORD
    jne     .done
    mov     rax, [rdi + sched_thread.process]
    dec     qword [rax + sched_process.wait_refs]
.done:
    ret
.sleep:
    dec     dword [rel sleeping_count]
    ret
.join:
    mov     rax, [rdi + sched_thread.wait_key]
    mov     qword [rax + sched_thread.joiner], 0
    ret
.io:
    dec     dword [rel io_waiting]
    ret

; One BSP transaction per checkpoint. The parked frame and process stay
; pinned from claim through final copy-back or cancellation.
scheduler_io_pending:
    mov     eax, [rel io_waiting]
    ret

scheduler_service_io:
    cmp     dword [rel io_waiting], 0
    je      .none
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    call    lock_queue
    mov     ebx, [rel io_cursor]
    mov     r12d, [rel thread_count]
    test    r12d, r12d
    jz      .unlock
.next:
    imul    eax, ebx, sched_thread_size
    add     rax, [rel threads]
    inc     ebx
    cmp     ebx, [rel thread_count]
    jb      .check
    xor     ebx, ebx
.check:
    cmp     byte [rax + sched_thread.wait_kind], SCHED_WAIT_IO
    je      .claim
    dec     r12d
    jnz     .next
    jmp     .unlock
.claim:
    dec     dword [rel io_waiting]
    mov     [rel io_cursor], ebx
    mov     rbx, rax
    mov     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_IO_ACTIVE
    mov     rax, [rbx + sched_thread.process]
    inc     dword [rax + sched_process.io_refs]
    call    unlock_queue
    mov     rdi, rbx
    mov     rsi, [rbx + sched_thread.saved_rsp]
    call    jobs_file_request
    call    lock_queue
    mov     rdx, [rbx + sched_thread.saved_rsp]
    mov     [rdx + SF_RAX], rax
    mov     byte [rbx + sched_thread.wait_kind], 0
    mov     rdx, [rbx + sched_thread.process]
    dec     dword [rdx + sched_process.io_refs]
    mov     rdi, rbx
    call    enqueue
    call    reserve_wake
    call    unlock_queue
    call    send_wake
    jmp     .done
.unlock:
    call    unlock_queue
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
.none:
    ret

; rdi = process, rsi = file offset. The initial thread and every worker
; must start after the header. Flat programs may still start at offset 0.
worker_entry_valid:
    mov     rax, USER_EXEC_BASE
    cmp     [rdi + sched_process.image_base], rax
    jne     .end
    cmp     rsi, USER_EXEC_HEADER
    jb      .done
.end:
    mov     eax, [rdi + sched_process.image_size]
    cmp     rsi, rax
    cmc                                  ; CF set for offset >= image size.
.done:
    ret

; With the queue lock held, initialize and publish a worker thread.
; rdi = process, rsi = entry offset, rdx/rcx/r8 = its first three arguments.
; Return the selected thread, or zero.
spawn_locked:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    cmp     byte [rdi + sched_process.closing], 0
    jne     .invalid
    call    worker_entry_valid
    jc      .invalid
    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    mov     r15, rcx
    mov     rbx, [rdi + sched_process.threads]
    add     rbx, sched_thread_size
    mov     ecx, SCHED_JOB_THREADS - 1
.find:
    mov     eax, [rbx + sched_thread.state]
    test    eax, eax
    jz      .slot
    cmp     eax, SCHED_RECLAIMABLE
    jne     .advance
    cmp     byte [rbx + sched_thread.joined], 0
    jne     .slot
.advance:
    add     rbx, sched_thread_size
    dec     ecx
    jnz     .find
    jmp     .invalid
.slot:
    mov     rdi, rbx
    call    jobs_worker_stack
    test    rax, rax
    jz      .invalid
    mov     byte [rbx + sched_thread.wait_kind], 0
    mov     byte [rbx + sched_thread.joined], 0
    mov     byte [rbx + sched_thread.cancelled], 0
    mov     byte [rbx + sched_thread.legacy_worker], 0
    mov     byte [rbx + sched_thread.exit_reason], 0
    mov     qword [rbx + sched_thread.joiner], 0
    inc     qword [r12 + sched_process.next_tid]
    mov     rax, [r12 + sched_process.next_tid]
    mov     [rbx + sched_thread.id], rax
    xor     eax, eax
    lea     rdi, [rbx + sched_thread.segments]
    mov     ecx, sched_segments_size / 8
    rep     stosq
    mov     rdi, [rbx + sched_thread.user_page]
    mov     ecx, PAGE_SIZE / 8
    rep     stosq
    mov     rdi, rbx
    mov     rsi, [r12 + sched_process.image_base]
    add     rsi, r13
    mov     rdx, [rbx + sched_thread.stack_limit]
    push    r8
    sub     rsp, 8
    call    scheduler_init_frame
    add     rsp, 8
    pop     rdx
    mov     [rax + SF_RDI], r14
    mov     [rax + SF_RSI], r15
    mov     [rax + SF_RDX], rdx
    inc     dword [r12 + sched_process.live]
    inc     dword [rel living]
    mov     rdi, rbx
    call    enqueue
    mov     rax, rbx
    jmp     .done
.invalid:
    xor     eax, eax
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; Calibrate the APIC countdown against one PIT-measured quantum.
timer_setup:
    push    rbx
    mov     eax, 1
    cpuid
    test    edx, 1 << 9
    jz      .pit
    mov     ecx, 0x1b
    rdmsr
    test    eax, 1 << 11               ; APIC enabled
    jz      .pit
    test    eax, 1 << 10               ; x2APIC uses a different transport.
    jnz     .pit
    shl     rdx, 32
    or      rax, rdx
    and     rax, -4096
    mov     rbx, rax
    or      dword [rbx + APIC_REG_SVR], 0x100 | APIC_SPURIOUS_VECTOR
    mov     dword [rbx + LAPIC_DIVIDE], 3
    mov     dword [rbx + LAPIC_LVT_TIMER], LAPIC_MASKED | APIC_SCHED_VECTOR
    mov     dword [rbx + LAPIC_INITIAL], -1
    mov     edi, QUANTUM_US
    call    pit_delay_us
    mov     eax, [rbx + LAPIC_CURRENT]
    not     eax
    mov     dword [rbx + LAPIC_INITIAL], 0
%ifdef TEST_ZERO_LAPIC_TICKS
    xor     eax, eax
%endif
    test    eax, eax
    jz      .pit
    mov     [rel quantum_ticks], eax
    mov     [rel lapic_base], rbx
    mov     dword [rbx + LAPIC_LVT_TIMER], APIC_SCHED_VECTOR
    pop     rbx
    ret
.pit:
    mov     byte [rel scheduler_pit_active], 1
    mov     edi, 1
    mov     esi, 1
    call    net_timer
    pop     rbx
    ret

timer_arm:
    mov     ecx, 1
timer_arm_multiple:
    mov     rax, [rel lapic_base]
    test    rax, rax
    jz      .done
    mov     edx, [rel quantum_ticks]
    imul    edx, ecx
    mov     [rax + LAPIC_INITIAL], edx
.done:
    ret

; Only the BSP services this deadline. No ready-queue lock spans the callback.
; The LAPIC's next event is the earlier of the quantum and service deadline.
bsp_checkpoint:
    cmp     r15, [rel host_cpu]
    jne     .done
    cmp     qword [rel bsp_service], 0
    je      .done
    sub     rsp, 8
    call    service_due
    add     rsp, 8
    mov     rcx, [rel lapic_base]
    test    rcx, rcx
    jz      .done
    mov     rdx, [r15 + sched_cpu.slice_end]
    cmp     rdx, [rel service_deadline]
    cmova   rdx, [rel service_deadline]
    sub     rdx, rax
    jbe     .soon
    mov     eax, [rel quantum_ticks]
    imul    rax, rdx
    add     rax, QUANTUM_NS - 1
    xor     edx, edx
    mov     esi, QUANTUM_NS
    div     rsi
    jmp     .program
.soon:
    mov     eax, 1
.program:
    mov     [rcx + LAPIC_INITIAL], eax
.done:
    ret

; Shell-side and user-return checkpoints share the same deadline.
scheduler_bsp_service:
    cmp     dword [rel living], 0
    jne     service_due
    ret

service_due:
    push    r14
    call    timer_ns
    cmp     rax, [rel service_deadline]
    jb      .done
    mov     rdx, [rel service_deadline]
    test    rdx, rdx
    jz      .gap
    neg     rdx
    add     rdx, rax
    cmp     rdx, [rel scheduler_bsp_overrun]
    jbe     .gap
    mov     [rel scheduler_bsp_overrun], rdx
.gap:
    mov     rdx, [rel service_last]
    mov     [rel service_last], rax
    test    rdx, rdx
    jz      .service
    neg     rdx
    add     rdx, rax
    cmp     rdx, [rel scheduler_bsp_max_gap]
    jbe     .service
    mov     [rel scheduler_bsp_max_gap], rdx
.service:
    mov     r14, rax
    mov     rdi, rax
    call    [rel bsp_service]
    add     rax, r14
    mov     [rel service_deadline], rax
    call    timer_ns
.done:
    pop     r14
    ret

finish:
    mov     rax, [rel host_cr3]
    mov     cr3, rax
    mov     rax, [rel lapic_base]
    test    rax, rax
    jz      .pit
    mov     dword [rax + LAPIC_LVT_TIMER], LAPIC_MASKED | APIC_SCHED_VECTOR
    mov     dword [rax + LAPIC_INITIAL], 0
    jmp     .restore
.pit:
    mov     byte [rel scheduler_pit_active], 0
    xor     edi, edi
    call    net_timer
.restore:
    lea     rdi, [rel host_segments]
    call    load_segments
    mov     rsp, [rel host_rsp]
    mov     rax, [rel host_rsp0]
    mov     [rel bsp_tss + TSS_RSP0], rax
    mov     rax, [rel host_cr0]
    mov     cr0, rax
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    xor     eax, eax
    cmp     qword [rel lapic_base], 0
    setne   al
    ret

%include "scheduler_pipe.inc"

section .data
scheduler_parallelism: dd 1

section .bss
alignb 16
dispatch_stack: resb 4096
dispatch_stack_top:
host_cr3:       resq 1
host_rsp:       resq 1
host_rsp0:      resq 1
host_segments:  resb sched_segments_size
host_cr0:       resq 1
service_deadline: resq 1
service_last:    resq 1
bsp_service:    resq 1
threads:        resq 1
ready_head:     resq 1
ready_tail:     resq 1
host_cpu:       resq 1
lapic_base:     resq 1
cpus:           resb APIC_ID_COUNT * sched_cpu_size
quantum_ticks:  resd 1
thread_count:   resd 1
living:         resd 1
queue_lock:     resd 1
idle_count:     resd 1
sleeping_count: resd 1
io_cursor:      resd 1
io_waiting:     resd 1
ap_start_seen:  resd 1
alignb 8
scheduler_empty_wakes: resq 1
scheduler_dispatches: resq 1
scheduler_idle_wakes: resq 1
scheduler_wake_ipis: resq 1
scheduler_lock_contention: resq 1
scheduler_bsp_overrun: resq 1
scheduler_bsp_max_gap: resq 1
scheduler_io_cancellations: resq 1
scheduler_started: resb 1
scheduler_runtime_active: resb 1
scheduler_ap_enabled: resb 1
ap_start_pending: resb 1
%ifdef TEST_REJECT_SCHEDULER_AP_WAKE
ap_start_fault: resb 1
%endif
alignb 8
ap_start_retry_at: resq 1
scheduler_pit_active: resb 1
bsp_dispatched: resb 1
