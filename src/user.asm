; One foreground ring-3 program on the boot CPU.
bits 64
default rel

%include "os_constants.inc"
%include "user_abi.inc"

%define USER_STACK_BASE (USER_IMAGE_BASE + 2 * PAGE_SIZE)
%define USER_STACK_TOP  (USER_STACK_BASE + PAGE_SIZE)
%define USER_PML4_SLOT  (USER_IMAGE_BASE >> 39)
%define PTE_PRESENT     1
%define PTE_WRITE       2
%define PTE_USER        4
%define EFER_MSR        0xC0000080
%define EFER_SCE        1
%define EFER_NXE        (1 << 11)
%define SYSENTER_CS_MSR 0x174
%define CR0_TS          (1 << 3)
%define RESULT_EXIT     0
%define RESULT_FAULT    1
%define RESULT_STACK    2
%define RESULT_CANCEL   3
%define RESULT_POWER    4

extern pml4_table, bsp_tss
extern page_alloc, page_free
extern ramfs_lookup, ramfs_not_found
extern console_write_interruptible, console_write_cstr, console_putc, write_u64
extern console_cancel_begin, console_cancel_check, interrupted_text
extern acpi_power_poll
extern ip_user_timer, ip_service, net_irq_rearm

section .text
global user_run_file, user_run_disk, user_syscall, user_fault, user_timer_irq

; rdi = filename resolved within /ram.
user_run_file:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    call    ramfs_lookup
    test    rax, rax
    jz      .missing
    test    rdx, rdx
    jz      .bad_size
    cmp     rdx, PAGE_SIZE
    ja      .bad_size
    mov     r12, rax
    mov     r13, rdx

    mov     eax, 0x80000001
    cpuid
    test    edx, 1 << 20                ; NX
    jz      .no_nx
    mov     ecx, EFER_MSR
    rdmsr
    or      eax, EFER_NXE
    and     eax, ~EFER_SCE             ; int 0x80 is the only user-callable entry.
    wrmsr
    mov     eax, 1
    cpuid
    test    edx, 1 << 11               ; SEP (SYSENTER/SYSEXIT)
    jz      .alloc
    mov     ecx, SYSENTER_CS_MSR
    xor     eax, eax
    xor     edx, edx
    wrmsr

.alloc:
    call    page_alloc
    test    rax, rax
    jz      .no_memory
    mov     r14, rax
    call    page_alloc
    test    rax, rax
    jz      .free_image
    mov     r15, rax

    mov     rdi, r14
    mov     ecx, PAGE_SIZE / 8
    xor     eax, eax
    rep     stosq
    mov     rdi, r15
    mov     ecx, PAGE_SIZE / 8
    rep     stosq
    mov     rdi, r14
    mov     rsi, r12
    mov     rcx, r13
    rep     movsb

    call    console_cancel_begin
    mov     ebx, RESULT_CANCEL
    test    rax, rax
    jnz     .free_pages
    mov     edi, 1
    call    ip_user_timer
    mov     rdi, r14
    mov     rsi, r15
    call    user_enter
    mov     ebx, eax
    mov     r12, rdx
    xor     edi, edi
    call    ip_user_timer
.free_pages:
    mov     rdi, r15
    call    page_free
    mov     rdi, r14
    call    page_free

    cmp     ebx, RESULT_POWER
    je      .done                     ; The shell consumes the pending ACPI event.
    lea     rdi, [rel interrupted_text]
    cmp     ebx, RESULT_CANCEL
    je      .print
    lea     rdi, [rel exit_text]
    cmp     ebx, RESULT_EXIT
    je      .report
    lea     rdi, [rel fault_text]
    cmp     ebx, RESULT_FAULT
    je      .report
    lea     rdi, [rel stack_text]
    jmp     .print
.report:
    call    console_write_cstr
    mov     rdi, r12
    call    write_u64
    mov     edi, 10
    call    console_putc
    jmp     .done
.missing:
    call    ramfs_not_found
    jmp     .done
.bad_size:
    lea     rdi, [rel size_text]
    jmp     .print
.no_nx:
    lea     rdi, [rel nx_text]
    jmp     .print
.free_image:
    mov     rdi, r14
    call    page_free
.no_memory:
    lea     rdi, [rel memory_text]
.print:
    call    console_write_cstr
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

user_run_disk:
    lea     rdi, [rel volume_text]
    jmp     console_write_cstr

; rdi and rsi are the physical image and stack pages.
; Keep the kernel identity map supervisor-only in a separate PML4 slot.
user_enter:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rax, cr0
    push    rax
    or      eax, CR0_TS                 ; A program cannot use unsaved FP/SIMD state.
    mov     cr0, rax
    mov     [rel saved_kernel_rsp], rsp
    mov     [rel bsp_tss + TSS_RSP0], rsp

    mov     rax, [rel pml4_table]
    mov     [rel user_pml4], rax
    lea     rax, [rel user_pdpt]
    or      eax, PTE_PRESENT | PTE_WRITE | PTE_USER
    mov     [rel user_pml4 + USER_PML4_SLOT * 8], rax
    lea     rax, [rel user_pd]
    or      eax, PTE_PRESENT | PTE_WRITE | PTE_USER
    mov     [rel user_pdpt], rax
    lea     rax, [rel user_pt]
    or      eax, PTE_PRESENT | PTE_WRITE | PTE_USER
    mov     [rel user_pd], rax
    or      edi, PTE_PRESENT | PTE_USER
    mov     [rel user_pt], rdi
    ; The intervening page stays unmapped as a stack guard.
    or      esi, PTE_PRESENT | PTE_WRITE | PTE_USER
    bts     rsi, 63                     ; NX
    mov     [rel user_pt + 2 * 8], rsi
    lea     rax, [rel user_pml4]
    mov     cr3, rax

    mov     ax, USER_DATA_SELECTOR
    mov     ds, ax
    mov     es, ax
    xor     eax, eax
    mov     fs, ax
    mov     gs, ax
    push    qword USER_DATA_SELECTOR
    mov     rax, USER_STACK_TOP
    push    rax
    push    qword 0x202                ; IF set, IOPL and DF clear.
    push    qword USER_CODE_SELECTOR
    mov     rax, USER_IMAGE_BASE
    push    rax

    xor     eax, eax
    xor     ebx, ebx
    xor     ecx, ecx
    xor     edx, edx
    xor     edi, edi
    xor     esi, esi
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

; Called by the exception handler with edi = vector and a ring-3 frame.
user_fault:
    mov     edx, edi
    mov     eax, RESULT_FAULT
    jmp     user_resume

; IRQ0 reached ring 3. Preserve the app's volatile registers and service one
; network batch with interrupts masked. IRET restores its flags, including DF.
user_timer_irq:
    push    rax
    mov     al, PIC_EOI
    out     PIC_MASTER_CMD, al
    cld
    push    rcx
    push    rdx
    push    rdi
    push    rsi
    push    r8
    push    r9
    push    r10
    push    r11
    call    acpi_power_poll
    test    eax, eax
    jnz     .power
    call    console_cancel_check
    test    rax, rax
    jnz     user_cancel
    call    ip_service
    call    net_irq_rearm
    ; The program may have temporarily put a noncanonical value in RSP.
    mov     rax, [rsp + 9 * 8 + 24]    ; Saved user RSP
    shl     rax, 16
    sar     rax, 16
    cmp     rax, [rsp + 9 * 8 + 24]
    jne     .bad_stack
    pop     r11
    pop     r10
    pop     r9
    pop     r8
    pop     rsi
    pop     rdi
    pop     rdx
    pop     rcx
    pop     rax
    iretq
.power:
    mov     eax, RESULT_POWER
    jmp     user_resume
.bad_stack:
    mov     eax, RESULT_STACK
    jmp     user_resume

user_cancel:
    mov     eax, RESULT_CANCEL
    jmp     user_resume

user_syscall:
    cld
    cmp     rax, USER_SYS_EXIT
    je      .exit
    ; Reject an invalid saved RSP before an IRET could fault in ring 0.
    push    rcx
    mov     rcx, USER_STACK_BASE
    cmp     [rsp + 32], rcx
    jb      .bad_stack
    add     rcx, PAGE_SIZE
    cmp     [rsp + 32], rcx
    ja      .bad_stack
    pop     rcx
    cmp     rax, USER_SYS_WRITE
    jne     .invalid
    test    rsi, rsi
    jz      .return_zero

    push    rdi
    push    rsi
    push    rdx
    push    rcx
    push    r8
    push    r9
    push    r10
    push    r11
    mov     rax, USER_STACK_BASE
    cmp     rdi, rax
    jae     .stack_buffer
    mov     rax, USER_IMAGE_BASE
    sub     rdi, rax
    mov     eax, [rel user_pt]
    jmp     .bounds
.stack_buffer:
    sub     rdi, rax
    mov     eax, [rel user_pt + 2 * 8]
.bounds:
    cmp     rdi, PAGE_SIZE
    jae     .bad_buffer
    mov     edx, PAGE_SIZE
    sub     rdx, rdi
    cmp     rsi, rdx
    ja      .bad_buffer
    and     rax, -PAGE_SIZE
    add     rdi, rax
    push    rsi
    call    console_write_interruptible
    test    rax, rax
    jnz     user_cancel
    pop     rax
    jmp     .restore
.bad_buffer:
    mov     rax, -1
.restore:
    pop     r11
    pop     r10
    pop     r9
    pop     r8
    pop     rcx
    pop     rdx
    pop     rsi
    pop     rdi
    iretq
.return_zero:
    xor     eax, eax
    iretq
.invalid:
    mov     rax, -1
    iretq
.bad_stack:
    mov     eax, RESULT_STACK
    jmp     user_resume
.exit:
    mov     edx, edi
    mov     eax, RESULT_EXIT

; Return to the suspended kernel call before the caller frees either page.
user_resume:
    lea     rcx, [rel pml4_table]
    mov     cr3, rcx
    mov     qword [rel user_pt], 0
    mov     qword [rel user_pt + 2 * 8], 0
    mov     rsp, [rel saved_kernel_rsp]
    mov     ecx, 0x10
    mov     ds, cx
    mov     es, cx
    mov     ss, cx
    mov     fs, cx
    mov     gs, cx
    pop     rcx
    mov     cr0, rcx
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

section .rodata
exit_text:   db "Program exited with status ", 0
fault_text:  db "Program fault (CPU exception vector) ", 0
stack_text:  db "Program fault: invalid stack pointer.", 10, 0
size_text:   db "Program must be between 1 and 4096 bytes.", 10, 0
nx_text:     db "Running programs requires CPU support for NX.", 10, 0
memory_text: db "Not enough memory to run program.", 10, 0
volume_text: db "Programs must be loaded from /ram.", 10, 0

section .bss
alignb PAGE_SIZE
user_pml4:        resb PAGE_SIZE
user_pdpt:        resb PAGE_SIZE
user_pd:          resb PAGE_SIZE
user_pt:          resb PAGE_SIZE
saved_kernel_rsp: resq 1
