; At most three secondary CPUs belong to the foreground program. The BSP
; owns allocation and submission; an AP only claims and executes its slot.
%define WORKER_MAX          3
%define WORKER_RUNNING      1
%define WORKER_DONE         2
%define WORKER_FAILED       3
%define WORKER_STOPPED      4
%define WORKER_POSTED       256
%define WORKER_START_NS     500000000
%define WORKER_STOP_NS      500000000
%define WORKER_STOP_RETRY_NS 1000000
%define WORKER_STOP_REQUESTED 1
%define WORKER_STOP_RETRY      2
%define USER_CODE_BYTES     BSP_TSS_SELECTOR
%define WORKER_GDT_BYTES    (USER_CODE_BYTES + 16)

struc worker
    .pml4:      resb PAGE_SIZE
    .pdpt:      resb PAGE_SIZE
    .pd:        resb PAGE_SIZE
    .pt:        resb PAGE_SIZE
    .state:     resd 1
    .apic:      resd 1
    .stop:      resd 1
    .lane:      resd 1
    .stack:     resq 1
    .entry:     resq 1
    .kernel_sp: resq 1
    .gdtr:      resb 10
    .gdt:       resb WORKER_GDT_BYTES
    .tss:       resb TSS_SIZE
    resb 5 * PAGE_SIZE - ($ - worker)
endstruc

section .text
global user_worker_poll, user_worker_irq, user_ap_irq_return

user_workers_init:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    cmp     byte [rel workers_open], 0
    je      .closed
    cmp     byte [rel workers_disabled], 0
    jne     .unavailable
    jmp     .lanes
.closed:
    call    workers_reap
    cmp     qword [rel workers_page], 0
    jne     .unavailable             ; A retired AP still owns the old mappings.
    call    page_alloc
    test    rax, rax
    jz      .unavailable
    mov     [rel workers_page], rax
    mov     rdi, rax
    mov     ecx, PAGE_SIZE / 8
    xor     eax, eax
    rep     stosq

    lea     r12, [rel worker_slots]
    lea     r13, [rel ap_started]
    lea     r14, [rel worker_by_apic]
    xor     ebx, ebx
    xor     r15d, r15d
.next:
    cmp     bl, [rel bsp_apic_id]
    je      .advance
    cmp     byte [r13 + rbx], 0
    je      .advance
    call    page_alloc
    test    rax, rax
    jz      .mapped
    mov     [r12 + worker.stack], rax
    mov     [r12 + worker.apic], ebx
    mov     rdi, rax
    mov     ecx, PAGE_SIZE / 8
    xor     eax, eax
    rep     stosq
    inc     r15d
    mov     [r12 + worker.lane], r15d
    mov     rdi, r12
    call    worker_map
    mov     [r14 + rbx * 8], r12
    add     r12, worker_size
    cmp     r15d, WORKER_MAX
    je      .mapped
.advance:
    inc     ebx
    cmp     ebx, 256
    jb      .next
.mapped:
    mov     [rel workers_count], r15d
    mov     rax, [rel workers_page]
    or      eax, PTE_PRESENT | PTE_WRITE | PTE_USER
    bts     rax, 63
    mov     [rel user_pt + 4 * 8], rax
    mov     rax, USER_WORK_PAGE
    invlpg  [rax]
    mov     byte [rel workers_open], 1
.lanes:
    mov     eax, [rel workers_count]
    inc     eax
    jmp     .return
.unavailable:
    mov     rax, -1
.return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; APs map the same read-only image and work page. Each has its own stack
; at the usual virtual address, with unmapped pages on either side.
worker_map:
    mov     rax, [rel pml4_table]
    mov     [rdi + worker.pml4], rax
    lea     rax, [rdi + worker.pdpt + PTE_PRESENT + PTE_WRITE + PTE_USER]
    mov     [rdi + worker.pml4 + USER_PML4_SLOT * 8], rax
    lea     rax, [rdi + worker.pd + PTE_PRESENT + PTE_WRITE + PTE_USER]
    mov     [rdi + worker.pdpt], rax
    lea     rax, [rdi + worker.pt + PTE_PRESENT + PTE_WRITE + PTE_USER]
    mov     [rdi + worker.pd], rax
    mov     rax, [rel user_pt]
    mov     [rdi + worker.pt], rax
    mov     rax, [rdi + worker.stack]
    or      eax, PTE_PRESENT | PTE_WRITE | PTE_USER
    bts     rax, 63
    mov     [rdi + worker.pt + 2 * 8], rax
    mov     rax, [rel workers_page]
    or      eax, PTE_PRESENT | PTE_WRITE | PTE_USER
    bts     rax, 63
    mov     [rdi + worker.pt + 4 * 8], rax
    ret

user_workers_start:
    cmp     byte [rel workers_open], 1
    jne     worker_invalid
    cmp     byte [rel workers_busy], 0
    jne     worker_invalid
    cmp     byte [rel workers_disabled], 0
    jne     worker_invalid
    mov     eax, [rel program_image_size]
    cmp     rdi, rax
    jae     worker_invalid
    push    rbx
    push    r12
    push    r13
    mov     r13, USER_IMAGE_BASE
    add     r13, rdi
    mov     r12d, [rel workers_count]
    lea     rbx, [rel worker_slots]
    mov     byte [rel workers_busy], 1
.post:
    test    r12d, r12d
    jz      .done
    mov     [rbx + worker.entry], r13
    mov     dword [rbx + worker.stop], 0
    mov     edi, [rbx + worker.apic]
    lea     eax, [rdi + WORKER_POSTED]
    mov     [rbx + worker.state], eax
    call    worker_wake
    test    eax, eax                  ; A possibly lost start must be retired too.
    jnz     .failed
    add     rbx, worker_size
    dec     r12d
    jmp     .post
.failed:
    call    workers_disable
    mov     rax, -1
    cmp     byte [rel workers_busy], 0
    je      .return
    dec     rax                      ; A pinned batch cannot be retried.
    jmp     .return
.done:
    call    timer_ns
    add     rax, WORKER_START_NS
    mov     [rel workers_start_deadline], rax
    xor     eax, eax
.return:
    pop     r13
    pop     r12
    pop     rbx
    ret

worker_invalid:
    mov     rax, -1
    ret

worker_wake:
    mov     esi, APIC_USER_VECTOR
    mov     rdx, [rel g_smp_apic_base]
    jmp     apic_send_ipi

user_workers_join:
    cmp     byte [rel workers_busy], 1
    jne     worker_invalid
.wait:
    mov     ecx, [rel workers_count]
    lea     rdx, [rel worker_slots]
    xor     edi, edi
    xor     esi, esi
.check:
    test    ecx, ecx
    jz      .checked
    mov     eax, [rdx + worker.state]
    cmp     eax, WORKER_FAILED
    je      .failed
    cmp     eax, WORKER_DONE
    je      .next
    mov     edi, 1
    cmp     eax, WORKER_POSTED
    jb      .next
    mov     esi, 1
.next:
    add     rdx, worker_size
    dec     ecx
    jmp     .check
.checked:
    test    edi, edi
    jz      .done
    test    esi, esi
    jz      .tick
    call    timer_ns
    cmp     rax, [rel workers_start_deadline]
    jae     .missed_start
.tick:
    call    user_wait_tick
    jmp     .wait
.missed_start:
    call    workers_disable
    mov     rax, -2
    cmp     byte [rel workers_busy], 0
    jne     worker_invalid
    ret
.failed:
    call    workers_disable
    jmp     worker_invalid
.done:
    mov     byte [rel workers_busy], 0
    xor     eax, eax
    ret

workers_disable:
    mov     byte [rel workers_disabled], 1
    call    workers_stop
    ; A timed-out AP may still write the old work page. Detach it from the
    ; foreground CPU so it can safely restart the frame on its own stack.
    mov     qword [rel user_pt + 4 * 8], 0
    mov     rax, USER_WORK_PAGE
    invlpg  [rax]
    ret

; Withdraw every unclaimed slot atomically; stop claimed slots by IPI.
; Return with workers_busy set if any AP has not left the user mappings.
workers_stop:
    cmp     byte [rel workers_busy], 0
    je      .idle
    push    rbx
    push    r12
    push    r13
    sub     rsp, 16                   ; Next eligible retry time.
    mov     r12d, [rel workers_count]
    lea     rbx, [rel worker_slots]
.request:
    test    r12d, r12d
    jz      .budget
    mov     dword [rbx + worker.stop], WORKER_STOP_REQUESTED
    mov     edi, [rbx + worker.apic]
    lea     eax, [rdi + WORKER_POSTED]
    mov     ecx, WORKER_STOPPED
    lock cmpxchg [rbx + worker.state], ecx
    cmp     eax, WORKER_RUNNING
    jne     .next
    call    worker_stop_ipi
.next:
    add     rbx, worker_size
    dec     r12d
    jmp     .request
.budget:
    call    timer_ns
    lea     r13, [rax + WORKER_STOP_NS]
.schedule_retry:
    add     rax, WORKER_STOP_RETRY_NS
    mov     [rsp], rax
.wait:
    call    workers_running
    test    eax, eax
    jz      .done
    call    timer_ns
    cmp     rax, r13
    jae     .return
    cmp     rax, [rsp]
    jae     .retry
    call    ip_checkpoint
    pause
    jmp     .wait
.retry:
    mov     r12d, [rel workers_count]
    lea     rbx, [rel worker_slots]
.retry_slot:
    test    r12d, r12d
    jz      .retried
    cmp     dword [rbx + worker.stop], WORKER_STOP_RETRY
    jne     .retry_next
    cmp     dword [rbx + worker.state], WORKER_RUNNING
    jne     .retry_next
    call    timer_ns
    cmp     rax, r13
    jae     .return
    call    worker_stop_ipi
.retry_next:
    add     rbx, worker_size
    dec     r12d
    jmp     .retry_slot
.retried:
    call    timer_ns
    jmp     .schedule_retry
.done:
    mov     byte [rel workers_busy], 0
.return:
    add     rsp, 16
    pop     r13
    pop     r12
    pop     rbx
.idle:
    ret

; An uncertain send may still arrive. Only a confirmed rejection is retried.
; Both stop values tell the AP to leave user mode when an interrupt arrives.
worker_stop_ipi:
    sub     rsp, 8
    mov     edi, [rbx + worker.apic]
    call    worker_wake
    mov     ecx, WORKER_STOP_REQUESTED
    mov     edx, WORKER_STOP_RETRY
    cmp     eax, APIC_IPI_NOT_SENT
    cmove   ecx, edx
    mov     [rbx + worker.stop], ecx
    add     rsp, 8
    ret

workers_running:
    mov     ecx, [rel workers_count]
    lea     rdx, [rel worker_slots]
    xor     eax, eax
.check:
    test    ecx, ecx
    jz      .return
    cmp     dword [rdx + worker.state], WORKER_RUNNING
    je      .running
    add     rdx, worker_size
    dec     ecx
    jmp     .check
.running:
    mov     eax, 1
.return:
    ret

; rdi = this launch's image. Return 1 if it must stay pinned. Only the BSP
; frees pages, after an AP has switched back to the kernel page table.
user_workers_finish:
    push    rbx
    mov     rbx, rdi
    cmp     byte [rel workers_open], 0
    je      .reap
    call    workers_stop
    mov     byte [rel workers_open], 0
    cmp     byte [rel workers_busy], 0
    je      .reap
    mov     [rel workers_retired_image], rbx
    mov     eax, 1
    pop     rbx
    ret
.reap:
    call    workers_reap
    xor     eax, eax
    pop     rbx
    ret

workers_reap:
    cmp     qword [rel workers_page], 0
    je      .idle
    call    workers_running
    test    eax, eax
    jnz     .idle
    push    rbx
    push    r12
    sub     rsp, 8
    mov     r12d, [rel workers_count]
    lea     rbx, [rel worker_slots]
.free:
    test    r12d, r12d
    jz      .pages
    mov     eax, [rbx + worker.apic]
    lea     rcx, [rel worker_by_apic]
    mov     qword [rcx + rax * 8], 0
    mov     dword [rbx + worker.state], 0
    mov     rdi, [rbx + worker.stack]
    call    page_free
    add     rbx, worker_size
    dec     r12d
    jmp     .free
.pages:
    mov     rdi, [rel workers_page]
    mov     qword [rel workers_page], 0
    call    page_free
    mov     rdi, [rel workers_retired_image]
    test    rdi, rdi
    jz      .reset
    mov     qword [rel workers_retired_image], 0
    call    page_free
.reset:
    mov     dword [rel workers_count], 0
    mov     byte [rel workers_busy], 0
    mov     byte [rel workers_disabled], 0
    add     rsp, 8
    pop     r12
    pop     rbx
.idle:
    ret

; Called from the AP idle loop with interrupts masked and edi = APIC ID.
user_worker_poll:
    lea     rdx, [rel worker_by_apic]
    mov     rdx, [rdx + rdi * 8]
    test    rdx, rdx
    jz      .idle
    lea     eax, [rdi + WORKER_POSTED]
    cmp     [rdx + worker.state], eax
    jne     .idle
    mov     ecx, WORKER_RUNNING
    lock cmpxchg [rdx + worker.state], ecx
    jne     .idle

    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rax, cr0
    push    rax
    mov     rbx, rdx
    mov     [rbx + worker.kernel_sp], rsp
    call    user_cpu_prepare
    mov     rdi, rbx
    test    eax, eax
    jz      .failed
    cmp     dword [rbx + worker.stop], 0
    jne     .stopped
    call    worker_load_tss
    mov     rax, cr0
    or      eax, CR0_TS
    mov     cr0, rax
    mov     cr3, rbx
    mov     ax, USER_DATA_SELECTOR
    mov     ds, ax
    mov     es, ax
    xor     eax, eax
    mov     fs, ax
    mov     gs, ax
    push    qword USER_DATA_SELECTOR
    mov     rcx, USER_STACK_TOP
    push    rcx
    push    qword 0x202
    push    qword USER_CODE_SELECTOR
    push    qword [rbx + worker.entry]
    mov     edi, [rbx + worker.lane]
    mov     esi, [rel workers_count]
    inc     esi
    mov     rdx, USER_WORK_PAGE
    xor     ecx, ecx
    xor     ebx, ebx
    xor     ebp, ebp
    xor     r8d, r8d
    xor     r9d, r9d
    xor     r10d, r10d
    xor     r11d, r11d
    xor     r12d, r12d
    xor     r13d, r13d
    xor     r14d, r14d
    xor     r15d, r15d
    iretq
.failed:
    mov     eax, WORKER_FAILED
    jmp     worker_leave
.stopped:
    mov     eax, WORKER_STOPPED
    jmp     worker_leave
.idle:
    ret

worker_load_tss:
    lea     rdi, [rbx + worker.gdt]
    mov     rsi, [rel gdt64_ptr + 2]
    mov     ecx, USER_CODE_BYTES / 8
    rep     movsq
    lea     rax, [rbx + worker.tss]
    mov     word [rdi], TSS_SIZE - 1
    mov     [rdi + 2], ax
    shr     rax, 16
    mov     [rdi + 4], al
    mov     byte [rdi + 5], 0x89
    mov     byte [rdi + 6], 0
    mov     [rdi + 7], ah
    shr     rax, 16
    mov     [rdi + 8], rax
    mov     rax, [rbx + worker.kernel_sp]
    mov     [rbx + worker.tss + TSS_RSP0], rax
    mov     word [rbx + worker.tss + TSS_IO_MAP], TSS_SIZE
    lea     rax, [rbx + worker.gdt]
    mov     word [rbx + worker.gdtr], WORKER_GDT_BYTES - 1
    mov     [rbx + worker.gdtr + 2], rax
    lgdt    [rbx + worker.gdtr]
    mov     ax, BSP_TSS_SELECTOR
    ltr     ax
    ret

user_worker_syscall:
    cmp     rax, USER_SYS_EXIT
    jne     .invalid
    test    edi, edi
    mov     eax, WORKER_DONE
    mov     edi, WORKER_FAILED
    cmovnz  eax, edi
    mov     rdi, cr3
    jmp     worker_leave
.invalid:
    mov     rax, -1
    jmp     user_ap_irq_return

user_worker_fault:
    mov     eax, WORKER_FAILED
    jmp     worker_leave

user_worker_irq:
    push    rax
    mov     rax, [rel g_smp_apic_base]
    mov     dword [rax + APIC_REG_EOI], 0
    pop     rax

; A delayed wake may interrupt a new user batch. The current slot's stop
; flag, rather than the interrupt alone, authorizes tearing down its frame.
user_ap_irq_return:
    test    byte [rsp + 8], 3
    jz      .return
    push    rdi
    push    rax
    mov     rdi, cr3
    lea     rax, [rel user_pml4]
    cmp     rdi, rax
    je      .restore
    mov     eax, WORKER_STOPPED
    cmp     dword [rdi + worker.stop], 0
    jne     worker_leave
    mov     rax, USER_STACK_BASE
    cmp     [rsp + 16 + 24], rax
    jb      .bad_stack
    mov     rax, USER_STACK_TOP
    cmp     [rsp + 16 + 24], rax
    ja      .bad_stack
.restore:
    pop     rax
    pop     rdi
.return:
    iretq
.bad_stack:
    mov     eax, WORKER_FAILED

; rdi = slot, eax = terminal state. Completion means the AP can no longer
; touch the image, work page or user stack from this batch.
worker_leave:
    cld
    lea     rcx, [rel pml4_table]
    mov     cr3, rcx
    lgdt    [rel gdt64_ptr]
    mov     ecx, 0x10
    mov     ds, cx
    mov     es, cx
    mov     ss, cx
    mov     fs, cx
    mov     gs, cx
    mov     rsp, [rdi + worker.kernel_sp]
    pop     rcx
    mov     cr0, rcx
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    mov     [rdi + worker.state], eax
    ret

section .bss
alignb PAGE_SIZE
worker_slots:          resb worker_size * WORKER_MAX
worker_by_apic:        resq 256
workers_page:          resq 1
workers_retired_image: resq 1
workers_start_deadline: resq 1
workers_count:         resd 1
workers_open:          resb 1
workers_busy:          resb 1
workers_disabled:      resb 1
