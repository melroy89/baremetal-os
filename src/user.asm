; One foreground ring-3 program, coordinated by the boot CPU.
bits 64
default rel

%include "os_constants.inc"
%include "user_abi.inc"
%include "tinyc_abi.inc"
%include "scheduler.inc"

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

; Both stages must keep their executable bytes until the pipeline is prepared.
struc launch_stage
    .argv:       resq USER_ARG_MAX + 1
    .path:       resb LINE_BUF_SIZE
    .disk_image: resb PAGE_SIZE
endstruc

extern pml4_table, bsp_tss
extern page_alloc, page_free
extern shell_word, copy_operand, vfs_program_image, ramfs_not_found
extern shell_program_lookup, shell_app_open
extern user_file_open_at, user_file_read, user_file_close, user_file_absolute_path
extern console_write_interruptible, console_write_cstr, console_putc, write_u64
extern console_cancel_begin, console_cancel_check, interrupted_text, interrupted_line
extern acpi_power_poll
extern ip_user_timer, ip_service, net_irq_rearm
extern ip_checkpoint, timer_ns, console_present_text
extern gdt64_ptr, ap_started, bsp_apic_id, g_smp_apic_base, apic_send_ipi
extern jobs_launch, jobs_launch_pipe, jobs_roots, jobs_roots_end, scheduler_spurious_irq
extern scheduler_ap_enabled, scheduler_runtime_active

section .text
global launch_program_path, user_syscall, user_fault, user_timer_irq
global user_cpu_prepare, user_address_space_init
global user_stack_args, split_pipeline, launch_pipeline
global program_size_error, redirect_target, redirect_append, background_operator

; Split native stages and decode an optional final output operand in place.
; Return the right stage or zero, CF on invalid syntax.
split_pipeline:
    mov     rsi, rdi
    xor     eax, eax
    xor     r10d, r10d                 ; Output operator, if present.
    mov     [rel redirect_target], rax
    mov     [rel redirect_append], al
    mov     [rel background_operator], al
    xor     edx, edx                   ; Inside quotes.
    mov     r9d, 1                     ; Start of a shell word.
.scan:
    mov     r8b, [rsi]
    test    r8b, r8b
    jz      .end
    test    edx, edx
    jnz     .quoted
    cmp     r8b, ' '
    je      .separator
    cmp     r8b, '"'
    jne     .operator
    test    r9d, r9d
    jz      .operator
    mov     edx, 1
    jmp     .word
.quoted:
    cmp     r8b, '"'
    je      .close_quote
    cmp     r8b, 92
    jne     .advance
    cmp     byte [rsi + 1], '"'
    je      .escaped
    cmp     byte [rsi + 1], 92
    jne     .advance
.escaped:
    inc     rsi
    jmp     .advance
.close_quote:
    xor     edx, edx
    jmp     .advance
.operator:
    cmp     r8b, '&'
    jne     .output_check
    cmp     byte [rel background_operator], 0
    jne     .bad
    cmp     rsi, rdi
    je      .bad
    cmp     byte [rsi - 1], ' '
    jne     .bad
    cmp     byte [rsi + 1], 0
    jne     .bad
    mov     byte [rel background_operator], 1
    jmp     .word
.output_check:
    cmp     r8b, '>'
    je      .output
    cmp     r8b, '|'
    jne     .word
    test    r10, r10
    jnz     .bad
    test    rax, rax
    jnz     .bad
    mov     rax, rsi
    jmp     .separator
.output:
    test    r10, r10
    jnz     .bad
    mov     r10, rsi
    cmp     byte [rsi + 1], '>'
    jne     .separator
    mov     byte [rel redirect_append], 1
    inc     rsi
.separator:
    mov     r9d, 1
    jmp     .advance
.word:
    xor     r9d, r9d
.advance:
    inc     rsi
    jmp     .scan
.end:
    mov     rcx, rax
    or      rcx, r10
    cmp     byte [rel background_operator], 0
    je      .foreground
    test    rcx, rcx
    jnz     .bad
.foreground:
    mov     rcx, rax
    or      rcx, r10
    jz      .ok
    test    edx, edx
    jnz     .bad
    test    r10, r10
    jz      .split_pipe
    movzx   esi, byte [rel redirect_append]
    lea     rsi, [r10 + rsi + 1]
    mov     rdx, r10
    call    .split
    jc      .bad
    cmp     word [rsi], '&'
    je      .bad
    push    rdi
    push    rax
    sub     rsp, 8
    mov     rdi, rsi
    call    copy_operand
    mov     r10, rdi
    lea     rsp, [rsp + 8]
    pop     rax
    pop     rdi
    jc      .bad
    cmp     byte [rsi], 0
    jne     .bad
    mov     [rel redirect_target], r10
    test    rax, rax
    jz      .ok
.split_pipe:
    lea     rsi, [rax + 1]
    mov     rdx, rax
    call    .split
    jc      .bad
    mov     rax, rsi
    ret
.split:
.trim_left:
    cmp     rdx, rdi
    je      .bad
    cmp     byte [rdx - 1], ' '
    jne     .trim_right
    dec     rdx
    jmp     .trim_left
.trim_right:
    cmp     byte [rsi], ' '
    jne     .right
    inc     rsi
    jmp     .trim_right
.right:
    cmp     byte [rsi], 0
    je      .bad
    test    r10, r10
    jz      .terminate
    cmp     byte [rdx - 1], '&'
    jne     .terminate
    lea     rcx, [rdx - 1]
    cmp     rcx, rdi
    je      .bad
    cmp     byte [rcx - 1], ' '
    je      .bad
.terminate:
    mov     byte [rdx], 0
.ok:
    clc
    ret
.bad:
    stc
    ret

; rdi = input, rsi = launch_stage, edx = allow standalone background syntax.
; Return image/size in rax/rdx, argc in ecx, background in r8d.
; A failed resolution returns zero in rax and an optional diagnostic in rdx.
resolve_program:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rdi
    mov     r13, rsi
    mov     r15d, edx
    xor     r14d, r14d
    call    console_cancel_begin
    mov     rdx, rax
    test    rax, rax
    jnz     .file_error
.parse:
    xor     ebx, ebx
    mov     rdi, r12
.next_arg:
    cmp     word [rdi], '&'
    jne     .word
    test    ebx, ebx
    jz      .bad_args
    test    r15d, r15d
    jz      .bad_args
    mov     r14d, 1
    jmp     .path
.word:
    cmp     ebx, USER_ARG_MAX
    je      .bad_args
    call    shell_word
    jc      .bad_args
    mov     [r13 + launch_stage.argv + rbx * 8], rdi
    inc     ebx
    mov     rdi, rsi
    cmp     byte [rdi], 0
    jne     .next_arg
.path:
    mov     rdi, [r13 + launch_stage.argv]
    call    shell_program_lookup
    test    rax, rax
    jnz     .ready
    mov     rdi, [r13 + launch_stage.argv]
    call    shell_app_open
    test    rax, rax
    js      .file_error
.file_image:
    lea     r12, [r13 + launch_stage.path]
    mov     rdi, r12
    call    user_file_absolute_path
    mov     [r13 + launch_stage.argv], r12
    lea     rdi, [r13 + launch_stage.disk_image]
    call    vfs_program_image
    test    rax, rax
    jz      .done
.ready:
    mov     rdi, rax
    mov     rsi, rdx
    call    user_image_info
    mov     rdx, rax
    test    rax, rax
    jnz     .file_error
    mov     rax, rdi
    mov     rdx, rsi
    mov     qword [r13 + launch_stage.argv + rbx * 8], 0
    mov     ecx, ebx
    mov     r8d, r14d
    jmp     .done
.bad_args:
    lea     rdx, [rel args_text]
.file_error:
    xor     eax, eax
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

launch_program_path:
    sub     rsp, 8
    lea     rsi, [rel main_stage]
    xor     edx, edx
    cmp     qword [rel redirect_target], 0
    sete    dl                         ; Only unredirected jobs can background.
    call    resolve_program
    test    rax, rax
    jz      .error
    mov     [rel program_argc], ecx
    mov     rdi, rax
    mov     rsi, rdx
    test    r8d, r8d
    jnz     .scheduled
    cmp     qword [rel redirect_target], 0
    jne     .scheduled
    cmp     r9d, IMAGE_TINYC
    je      .scheduled
    cmp     r9d, IMAGE_JOB
    je      .scheduled
    cmp     r9d, IMAGE_TERMINAL
    je      .legacy
    cmp     byte [rel scheduler_runtime_active], 0
    jne     .scheduled
    cmp     rsi, 10
    jb      .legacy
    cmp     word [rdi], 0x08eb
    jne     .legacy
    mov     rax, USER_SCHED_MARKER
    cmp     [rdi + 2], rax
    je      .scheduled
.legacy:
    call    user_run
    jmp     .done
.scheduled:
    mov     edx, ecx
    lea     r9, [rel main_stage + launch_stage.argv]
    mov     rcx, [r9]
    call    jobs_launch
    jmp     .done
.error:
    call    program_error
.done:
    add     rsp, 8
    ret

; rdi/rsi = stage strings. Each descriptor contains image, size, argc, argv.
launch_pipeline:
    push    rbx
    sub     rsp, 64
    mov     rbx, rsi
    lea     rsi, [rel main_stage]
    xor     edx, edx
    call    resolve_program
    test    rax, rax
    jz      .error
    mov     [rsp], rax
    mov     [rsp + 8], rdx
    mov     [rsp + 16], rcx
    lea     rax, [rel main_stage + launch_stage.argv]
    mov     [rsp + 24], rax
    mov     rdi, rbx
    lea     rsi, [rel pipe_stage]
    xor     edx, edx
    call    resolve_program
    test    rax, rax
    jz      .error
    mov     [rsp + 32], rax
    mov     [rsp + 40], rdx
    mov     [rsp + 48], rcx
    lea     rax, [rel pipe_stage + launch_stage.argv]
    mov     [rsp + 56], rax
    mov     rdi, rsp
    lea     rsi, [rsp + 32]
    call    jobs_launch_pipe
    jmp     .done
.error:
    call    program_error
.done:
    add     rsp, 64
    pop     rbx
    ret

program_error:
    test    rdx, rdx
    jz      ramfs_not_found
    mov     rdi, rdx
    jmp     console_write_cstr

; rdi = image bytes, rsi = image size.
user_run:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    cmp     r9d, IMAGE_TERMINAL
    sete    [rel terminal_app]
    mov     [rel program_entry], r10d
    mov     r12, rdi
    mov     r13, rsi
    mov     [rel program_image_size], esi
    call    user_cpu_prepare
    test    eax, eax
    jz      .no_nx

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
    mov     ecx, PAGE_SIZE
    cmp     r13, rcx
    cmovb   rcx, r13
    rep     movsb
    cmp     byte [rel terminal_app], 0
    je      .image_ready
    mov     rdi, [rel main_stage + launch_stage.argv]
    mov     rsi, r13
    mov     rdx, r14
    lea     rcx, [rel user_pt]
    call    user_map_image
    test    rax, rax
    jnz     .image_failed
    call    terminal_map_heap
.image_ready:

    xor     r13d, r13d                  ; Unless a worker still owns the image.
    mov     dword [rel program_frame_shape], 0
    mov     qword [rel program_frame_deadline], 0
    call    console_cancel_begin
    mov     ebx, RESULT_CANCEL
    test    rax, rax
    jnz     .free_pages
    mov     edi, 1
    call    ip_user_timer
    mov     rdi, r15
    lea     rsi, [rel main_stage + launch_stage.argv]
    mov     edx, [rel program_argc]
    call    user_stack_args
    mov     rcx, rax
    mov     edx, [rel program_argc]
    mov     rdi, r14
    mov     rsi, r15
    call    user_enter
    mov     ebx, eax
    mov     r12, rdx
    mov     rdi, r14
    call    user_workers_finish
    mov     r13d, eax
    call    user_file_close
    xor     edi, edi
    call    ip_user_timer
.free_pages:
    mov     rdi, r15
    call    page_free
    test    r13d, r13d
    jnz     .report_result
    mov     rdi, r14
    call    page_free

.report_result:
    call    terminal_release
    cmp     ebx, RESULT_POWER
    je      .done                     ; The shell consumes the pending ACPI event.
    cmp     ebx, RESULT_CANCEL
    je      .cancelled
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
.cancelled:
    lea     rdi, [rel interrupted_text]
    lea     rax, [rel interrupted_line]
    cmp     dword [rel program_frame_shape], 0
    cmovne  rdi, rax                    ; A frame already ended at a fresh row.
    jmp     .print
.no_nx:
    lea     rdi, [rel nx_text]
    jmp     .print
.free_image:
    mov     rdi, r14
    call    page_free
    jmp     .no_memory
.image_failed:
    mov     rbx, rax
    call    terminal_release
    mov     rdi, r15
    call    page_free
    mov     rdi, r14
    call    page_free
    mov     rdi, rbx
    jmp     .print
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

; Set the CPU-local controls before either context enters ring 3.
user_cpu_prepare:
    push    rbx
    mov     eax, 0x80000001
    cpuid
    xor     eax, eax
    test    edx, 1 << 20                ; NX
    jz      .done
    mov     ecx, EFER_MSR
    rdmsr
    or      eax, EFER_NXE
    and     eax, ~EFER_SCE              ; int 0x80 is the only user-callable entry.
    wrmsr
    mov     eax, 1
    cpuid
    test    edx, 1 << 11                ; SEP (SYSENTER/SYSEXIT)
    jz      .ready
    mov     ecx, SYSENTER_CS_MSR
    xor     eax, eax
    xor     edx, edx
    wrmsr
.ready:
    mov     eax, 1
.done:
    pop     rbx
    ret

; rdi = physical stack, rsi = argv, edx = argc. Copy the strings
; downward and write their user addresses directly to the new stack.
global user_stack_args_at
user_stack_args:
    mov     rcx, USER_STACK_BASE
; rcx = virtual address of the physical stack page in rdi.
user_stack_args_at:
    mov     r11, rcx
    sub     r11, rdi
    lea     r9, [rdi + PAGE_SIZE]
    lea     r8, [rsi + rdx * 8]
    mov     r10, rsp
    push    qword 0                    ; argv terminator.
.string:
    sub     r8, 8
    mov     rsi, [r8]
    mov     rdi, rsi
    mov     ecx, LINE_BUF_SIZE
    xor     eax, eax
    repne   scasb
    sub     rdi, rsi
    mov     rcx, rdi
    sub     r9, rcx
    mov     rdi, r9
    rep     movsb
    lea     rax, [r9 + r11]
    push    rax
    dec     edx
    jnz     .string
    mov     rsi, rsp
    mov     rcx, r10
    sub     rcx, rsi
    sub     r9, rcx
    and     r9, -16
    mov     rdi, r9
    shr     rcx, 3
    rep     movsq
    mov     rsp, r10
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
    mov     rax, [rel bsp_tss + TSS_RSP0]
    mov     [rel saved_tss_rsp], rax
    mov     [rel bsp_tss + TSS_RSP0], rsp

    mov     r8, rsi
    mov     rsi, rdi
    lea     rdi, [rel user_pml4]
    call    user_address_space_init
    cmp     byte [rel terminal_app], 0
    je      .stack
    mov     qword [rel user_pt], 0      ; Only the versioned image is mapped.
.stack:
    ; The intervening page stays unmapped as a stack guard.
    or      r8d, PTE_PRESENT | PTE_WRITE | PTE_USER
    bts     r8, 63                      ; NX
    mov     [rel user_pt + 2 * 8], r8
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
    cmp     byte [rel terminal_app], 0
    je      .entry
    mov     rax, USER_EXEC_BASE
    mov     r8d, [rel program_entry]
    add     rax, r8
.entry:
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

; rdi = four contiguous table pages starting with the inactive PML4.
; rsi = page-aligned image address. The caller installs stack/work mappings.
user_address_space_init:
    mov     rax, [rel pml4_table]
    mov     [rdi], rax
    ; Share the supervisor-only PCI register window during console syscalls.
    mov     rax, [rel pml4_table + MMIO_PML4_SLOT*8]
    mov     [rdi + MMIO_PML4_SLOT*8], rax
    mov     rax, [rel pml4_table + RAMFS_PML4_SLOT*8]
    mov     [rdi + RAMFS_PML4_SLOT*8], rax
    lea     rax, [rdi + PAGE_SIZE + PTE_PRESENT + PTE_WRITE + PTE_USER]
    mov     [rdi + USER_PML4_SLOT * 8], rax
    lea     rax, [rdi + 2 * PAGE_SIZE + PTE_PRESENT + PTE_WRITE + PTE_USER]
    mov     [rdi + PAGE_SIZE], rax
    lea     rax, [rdi + 3 * PAGE_SIZE + PTE_PRESENT + PTE_WRITE + PTE_USER]
    mov     [rdi + 2 * PAGE_SIZE], rax
    lea     rax, [rsi + PTE_PRESENT + PTE_USER]
    mov     [rdi + 3 * PAGE_SIZE], rax
    ret

; Called by the exception handler with edi = vector and a ring-3 frame.
user_fault:
    mov     edx, edi
    mov     eax, RESULT_FAULT
    mov     rdi, cr3
    lea     rcx, [rel user_pml4]
    cmp     rdi, rcx
    jne     user_worker_fault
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
    push    r11
    push    r10
    mov     r11, cr3
    lea     r10, [rel user_pml4]
    cmp     r11, r10
    pop     r10
    pop     r11
    jne     user_worker_syscall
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
    cmp     byte [rel terminal_app], 0
    je      .classic
    cmp     eax, USER_SYS_GROW
    je      .grow
    cmp     eax, USER_SYS_KEY
    je      .key
    cmp     eax, USER_SYS_CURSOR
    je      .cursor
    cmp     eax, USER_SYS_REPLACE
    je      .replace
    cmp     eax, USER_SYS_OPEN_TEXT
    je      .open
    cmp     eax, USER_SYS_ROW
    je      .row
    cmp     eax, USER_SYS_WORKERS_INIT
    jb      .classic
    cmp     eax, USER_SYS_PRESENT_TEXT
    jbe     .invalid
.classic:
    cmp     rax, USER_SYS_WORKERS_INIT
    je      .workers_init
    cmp     rax, USER_SYS_WORKERS_START
    je      .workers_start
    cmp     rax, USER_SYS_WORKERS_JOIN
    je      .workers_join
    cmp     rax, USER_SYS_PRESENT_TEXT
    je      .present_text
    cmp     rax, USER_SYS_OPEN_READ
    je      .open
    cmp     rax, USER_SYS_READ
    je      .read
    cmp     rax, USER_SYS_CLOSE
    je      .close
    cmp     rax, USER_SYS_READ_STDIN
    je      .stdin_unconnected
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
    mov     dword [rel program_frame_shape], 0
    call    console_write_interruptible
    test    rax, rax
    jnz     user_cancel
    mov     rax, [rsp]
    jmp     .restore
.grow:
    call    terminal_grow
    jmp     .restore
.key:
    call    terminal_key
    cmp     eax, -1
    jne     .got_key
    call    terminal_idle
    call    user_wait_tick
    jmp     .key
.got_key:
    cmp     eax, KEY_TERMINAL_BREAK
    je      user_cancel
    cdqe
    jmp     .restore
.row:
    call    terminal_row
    jmp     .restore
.cursor:
    call    terminal_cursor
    jmp     .restore
.replace:
    call    terminal_replace
    mov     [rsp], rax
    ; A completed publication no longer needs to defer interruption.
    call    console_cancel_begin
    test    rax, rax
    jnz     user_cancel
    mov     rax, [rsp]
    jmp     .restore
.stdin_unconnected:
    test    rsi, rsi
    jz      .return_zero
    jmp     .invalid
.workers_init:
    call    user_workers_init
    jmp     .restore
.workers_start:
    call    user_workers_start
    jmp     .restore
.workers_join:
    call    user_workers_join
    jmp     .restore
.present_text:
    call    user_present_text
    jmp     .restore
.open:
    mov     [rsp], rax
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
    cmp     qword [rsp], USER_SYS_OPEN_TEXT
    jne     .file_result
    cmp     rax, -1
    jne     .file_result
    mov     rax, r8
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

; Validate a syscall buffer up to one page long. r8d is nonzero
; when the caller needs a writable buffer. Preserve the syscall arguments.
user_buffer:
    cmp     byte [rel terminal_app], 0
    jne     terminal_buffer
user_legacy_buffer:
    mov     rax, USER_WORK_PAGE
    cmp     rdi, rax
    jb      .stack
    mov     ecx, [rel user_pt + 4 * 8]
    test    cl, PTE_PRESENT
    jz      .invalid
    jmp     .bounds
.stack:
    mov     rax, USER_STACK_BASE
    mov     ecx, [rel user_pt + 2 * 8]
    cmp     rdi, rax
    jae     .bounds
    test    r8d, r8d
    jnz     .invalid
    mov     rax, USER_IMAGE_BASE
    mov     ecx, [rel user_pt]
    test    cl, PTE_PRESENT
    jz      .invalid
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
    mov     qword [rel user_pt + 4 * 8], 0
    mov     rcx, [rel saved_tss_rsp]
    mov     [rel bsp_tss + TSS_RSP0], rcx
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

; Called on the BSP's syscall stack. A cancellation abandons the syscall.
user_wait_tick:
    call    acpi_power_poll
    test    eax, eax
    jnz     .power
    call    console_cancel_check
    test    rax, rax
    jnz     user_cancel
    call    ip_checkpoint
    sti
    hlt
    cli
    ret
.power:
    mov     eax, RESULT_POWER
    jmp     user_resume

; Accept a packed ASCII frame only after all workers have finished writing it.
user_present_text:
    cmp     byte [rel workers_busy], 0
    jne     worker_invalid
    test    rsi, rsi
    jz      worker_invalid
    cmp     rsi, USER_FRAME_WIDTH_MAX
    ja      worker_invalid
    test    rdx, rdx
    jz      worker_invalid
    cmp     rdx, USER_FRAME_HEIGHT_MAX
    ja      worker_invalid
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12d, esi
    mov     r13d, edx
    mov     esi, r12d
    imul    esi, r13d
    xor     r8d, r8d
    call    user_buffer
    test    rax, rax
    jz      .invalid
    mov     r14, rax
    lea     rcx, [rax + rsi]
.validate:
    movzx   edx, byte [rax]
    sub     edx, 32
    cmp     edx, 94
    ja      .invalid
    inc     rax
    cmp     rax, rcx
    jb      .validate

    mov     r15d, r13d
    shl     r15d, 8
    or      r15d, r12d
    mov     ebx, [rel program_frame_shape]
    test    ebx, ebx
    jz      .wait
    cmp     r15d, ebx
    jne     .invalid
.wait:
    call    timer_ns
    cmp     rax, [rel program_frame_deadline]
    jae     .draw
    call    user_wait_tick
    jmp     .wait
.draw:
    lea     rax, [rax + 250000000]      ; At most four frames per second.
    mov     [rel program_frame_deadline], rax
    mov     rdi, r14
    mov     esi, r12d
    mov     edx, r13d
    mov     ecx, ebx
    call    console_present_text
    mov     [rel program_frame_shape], r15d
    call    console_cancel_check
    test    rax, rax
    jnz     user_cancel
    jmp     .return
.invalid:
    mov     rax, -1
.return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

%include "user_workers.inc"

section .rodata
exit_text:   db "Program exited with status ", 0
fault_text:  db "Program fault (CPU exception vector) ", 0
stack_text:  db "Program fault: invalid stack pointer.", 10, 0
program_size_error: db "Program must be between 1 and 4096 bytes in flat format or up to 65536 bytes with a header.", 10, 0
nx_text:     db "Running programs requires CPU support for NX.", 10, 0
memory_text: db "Not enough memory to run program.", 10, 0
args_text:   db "Invalid program path or arguments (maximum 64 words).", 10, 0

section .bss
alignb PAGE_SIZE
user_pml4:        resb PAGE_SIZE
user_pdpt:        resb PAGE_SIZE
user_pd:          resb PAGE_SIZE
user_pt:          resb PAGE_SIZE
saved_tss_rsp: resq 1
saved_kernel_rsp: resq 1
redirect_target:  resq 1
program_image_size: resd 1
program_entry:      resd 1
program_frame_shape: resd 1
program_frame_deadline: resq 1
main_stage:       resb launch_stage_size
pipe_stage:       resb launch_stage_size
program_argc:     resd 1
user_path:        resb LINE_BUF_SIZE
user_read_buffer: resb USER_READ_MAX
background_operator: resb 1
redirect_append:  resb 1

%include "user_image.inc"
%include "user_terminal.inc"
