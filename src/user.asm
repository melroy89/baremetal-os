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
%define USER_ARG_MAX    64

extern pml4_table, bsp_tss
extern page_alloc, page_free
extern shell_word, vfs_program_lookup, ramfs_not_found
extern user_file_open_at, user_file_read, user_file_close
extern console_write_interruptible, console_write_cstr, console_putc, write_u64
extern console_cancel_begin, console_cancel_check, interrupted_text
extern acpi_power_poll
extern ip_user_timer, ip_service, net_irq_rearm

section .text
global launch_program_path, user_syscall, user_fault, user_timer_irq

; A literal path wins over argument syntax, including a filename with spaces.
launch_program_path:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    lea     r13, [rel program_argv]
    cmp     byte [r12], '"'
    je      .parse
    call    vfs_program_lookup
    test    rax, rax
    jz      .parse
    mov     [r13], r12
    mov     ebx, 1
    jmp     .run
.parse:
    xor     ebx, ebx
    mov     rdi, r12
.next_arg:
    cmp     ebx, USER_ARG_MAX
    je      .bad_args
    call    shell_word
    jc      .bad_args
    mov     [r13 + rbx * 8], rdi
    inc     ebx
    mov     rdi, rsi
    cmp     byte [rdi], 0
    jne     .next_arg
    mov     rdi, [r13]
    cmp     byte [rdi], '/'
    je      .lookup
    cmp     word [rdi], './'
    je      .lookup
    cmp     word [rdi], '..'
    jne     .bad_args
    cmp     byte [rdi + 2], '/'
    jne     .bad_args
.lookup:
    call    vfs_program_lookup
    test    rax, rax
    jz      .error
.run:
    mov     dword [rel program_argc], ebx
    mov     qword [r13 + rbx * 8], 0
    mov     rdi, rax
    mov     rsi, rdx
    call    user_run
    jmp     .done
.bad_args:
    lea     rdx, [rel args_text]
.error:
    test    rdx, rdx
    jz      .missing
    mov     rdi, rdx
    call    console_write_cstr
    jmp     .done
.missing:
    call    ramfs_not_found
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; rdi = image bytes, rsi = image size.
user_run:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    test    rsi, rsi
    jz      .bad_size
    cmp     rsi, PAGE_SIZE
    ja      .bad_size
    mov     r12, rdi
    mov     r13, rsi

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
    mov     rdi, r15
    call    user_stack_args
    mov     rcx, rax
    mov     edx, [rel program_argc]
    mov     rdi, r14
    mov     rsi, r15
    call    user_enter
    mov     ebx, eax
    mov     r12, rdx
    call    user_file_close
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

; Copy argument strings downward, then place argv on the aligned stack below
; them. Convert each address to the user mapping before copying the vector.
user_stack_args:
    mov     r11, USER_STACK_BASE
    sub     r11, rdi                    ; User virtual address minus physical address.
    lea     r9, [rdi + PAGE_SIZE]
    lea     r10, [rel program_argv]
    mov     r8d, [rel program_argc]
    xor     eax, eax
.string:
    dec     r8d
    mov     rsi, [r10 + r8 * 8]
    mov     rdi, rsi
    mov     ecx, LINE_BUF_SIZE
    repne   scasb
    mov     rcx, rdi
    sub     rcx, rsi
    sub     r9, rcx
    mov     rdi, r9
    rep     movsb
    lea     rdx, [r9 + r11]
    mov     [r10 + r8 * 8], rdx
    test    r8d, r8d
    jnz     .string
    mov     ecx, [rel program_argc]
    inc     ecx                         ; Include the null argv terminator.
    mov     rdx, rcx
    shl     rdx, 3
    sub     r9, rdx
    and     r9, -16
    mov     rdi, r9
    mov     rsi, r10
    rep     movsq
    lea     rax, [r9 + r11]
    ret

; rdi and rsi are the physical image and stack pages.
; edx = argc, rcx = aligned initial stack pointer and argv address.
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
    push    rcx
    push    qword 0x202                ; IF set, IOPL and DF clear.
    push    qword USER_CODE_SELECTOR
    mov     rax, USER_IMAGE_BASE
    push    rax

    xor     eax, eax
    xor     ebx, ebx
    mov     edi, edx
    mov     rsi, rcx
    xor     ecx, ecx
    xor     edx, edx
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
    mov     rcx, USER_STACK_TOP
    cmp     [rsp + 32], rcx
    ja      .bad_stack
    pop     rcx
    push    rdi
    push    rsi
    push    rdx
    push    rcx
    push    r8
    push    r9
    push    r10
    push    r11
    sub     rsp, 8
    cmp     rax, USER_SYS_OPEN_READ
    je      .open
    cmp     rax, USER_SYS_READ
    je      .read
    cmp     rax, USER_SYS_CLOSE
    je      .close
    cmp     rax, USER_SYS_WRITE
    jne     .invalid
    test    rsi, rsi
    jz      .return_zero
    xor     r8d, r8d
    call    user_buffer
    test    rax, rax
    jz      .invalid
    mov     rdi, rax
    mov     [rsp], rsi
    call    console_write_interruptible
    test    rax, rax
    jnz     user_cancel
    mov     rax, [rsp]
    jmp     .restore
.open:
    test    rsi, rsi
    jz      .invalid
    cmp     rsi, LINE_BUF_SIZE - 1
    ja      .invalid
    xor     r8d, r8d
    call    user_buffer
    test    rax, rax
    jz      .invalid
    mov     r8, rax
    mov     rdi, rax
    mov     rcx, rsi
    xor     eax, eax
    repne   scasb
    je      .invalid                    ; The supplied bytes must contain no NUL.
    lea     rdi, [rel user_path]
    mov     rcx, rsi
    mov     rsi, r8
    rep     movsb
    mov     byte [rdi], 0
    lea     rdi, [rel user_path]
    mov     rsi, rdx
    call    user_file_open_at
    jmp     .file_result
.read:
    cmp     rdi, USER_FILE_HANDLE
    jne     .invalid
    cmp     rdx, USER_READ_MAX
    ja      .invalid
    mov     rdi, rsi
    mov     rsi, rdx
    mov     r8d, 1
    call    user_buffer
    test    rax, rax
    jz      .invalid
    mov     [rsp], rax
    lea     rdi, [rel user_read_buffer]
    call    user_file_read
    test    rax, rax
    jle     .file_result
    mov     rcx, rax
    mov     rdi, [rsp]
    lea     rsi, [rel user_read_buffer]
    rep     movsb
.file_result:
    mov     [rsp], rax
    call    console_cancel_check
    test    rax, rax
    jnz     user_cancel
    mov     rax, [rsp]
    jmp     .restore
.close:
    cmp     rdi, USER_FILE_HANDLE
    jne     .invalid
    call    user_file_close
    jmp     .restore
.return_zero:
    xor     eax, eax
    jmp     .restore
.invalid:
    mov     rax, -1
.restore:
    add     rsp, 8
    pop     r11
    pop     r10
    pop     r9
    pop     r8
    pop     rcx
    pop     rdx
    pop     rsi
    pop     rdi
    iretq
.bad_stack:
    mov     eax, RESULT_STACK
    jmp     user_resume
.exit:
    mov     edx, edi
    mov     eax, RESULT_EXIT
    jmp     user_resume

; Translate a buffer contained in one mapped user page. r8d is nonzero
; when the caller needs a writable buffer. Preserve the syscall arguments.
user_buffer:
    mov     rax, USER_STACK_BASE
    mov     ecx, [rel user_pt + 2 * 8]
    cmp     rdi, rax
    jae     .bounds
    test    r8d, r8d
    jnz     .invalid
    mov     rax, USER_IMAGE_BASE
    mov     ecx, [rel user_pt]
.bounds:
    neg     rax
    add     rax, rdi
    cmp     rax, PAGE_SIZE
    jae     .invalid
    mov     r8d, PAGE_SIZE
    sub     r8, rax
    cmp     rsi, r8
    ja      .invalid
    and     ecx, -PAGE_SIZE
    add     rax, rcx
    ret
.invalid:
    xor     eax, eax
    ret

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
args_text:   db "Invalid program path or arguments (maximum 64 words).", 10, 0

section .bss
alignb PAGE_SIZE
user_pml4:        resb PAGE_SIZE
user_pdpt:        resb PAGE_SIZE
user_pd:          resb PAGE_SIZE
user_pt:          resb PAGE_SIZE
saved_kernel_rsp: resq 1
program_argv:     resq USER_ARG_MAX + 1
program_argc:     resd 1
user_path:        resb LINE_BUF_SIZE
user_read_buffer: resb USER_READ_MAX
