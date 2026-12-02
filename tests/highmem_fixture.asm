; Exercise high physical pages and exact-instruction #GP recovery in a real guest.
bits 64
default rel
%include "os_constants.inc"
extern __real_ramfs_mount, page_alloc_any, page_free, console_write_cstr
extern pages_free
extern msr_read_safe, msr_write_safe
global __wrap_ramfs_mount
section .text
__wrap_ramfs_mount:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    rdi
    mov     r13, [rel pages_free]
    call    page_alloc_any
    mov     rbx, LOW_PHYS_END
    cmp     rax, rbx
    jb      .bad
    mov     r12, rax
    mov     rbx, 0x1234567887654321
    mov     [r12], rbx
    not     rbx
    mov     [r12 + PAGE_SIZE - 8], rbx
    cmp     [r12 + PAGE_SIZE - 8], rbx
    jne     .bad
    not     rbx
    cmp     [r12], rbx
    jne     .bad
    mov     rdi, r12
    call    page_free
    test    eax, eax
    jnz     .bad
    ; Exhaust the high pool without touching every payload page. This keeps
    ; host memory bounded while reaching the actual last usable mapped page.
    xor     r14d, r14d
.exhaust_high:
    call    page_alloc_any
    mov     rdx, LOW_PHYS_END
    cmp     rax, rdx
    jb      .low_page
    mov     r14, rax
    test    eax, (1 << 30) - 1        ; Exercise each GiB boundary physically.
    jnz     .exhaust_high
    mov     rdx, 0x987654321abcdef0
    mov     [rax], rdx
    cmp     [rax], rdx
    jne     .bad
    jmp     .exhaust_high
.low_page:
    test    rax, rax
    jz      .top_page
    mov     rdi, rax                  ; Return the low fallback page immediately.
    call    page_free
    test    eax, eax
    jnz     .bad
.top_page:
    test    r14, r14
    jz      .bad
    mov     rdx, 0xfedcba9876543210
    mov     [r14 + PAGE_SIZE - 8], rdx
    cmp     [r14 + PAGE_SIZE - 8], rdx
    jne     .bad
    mov     r12, LOW_PHYS_END
.return_high:
    mov     rdi, r12
    call    page_free                 ; Reserved holes correctly return -1.
    add     r12, PAGE_SIZE
    cmp     r12, r14
    jbe     .return_high
    mov     rax, [rel pages_free]
    cmp     rax, r13
    jne     .bad
    mov     ecx, 0xc0000080          ; EFER reads succeed; an unaligned VM_HSAVE_PA write must fault.
    call    msr_read_safe
    jc      .bad
    mov     edi, 1
    mov     ecx, 0xc0010117
    call    msr_write_safe
    jnc     .bad
    ; Recovery must not break subsequent valid accesses.
    mov     ecx, 0xc0000080
    call    msr_read_safe
    jc      .bad
    lea     rdi, [rel passed]
    call    console_write_cstr
    pop     rdi
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    jmp     __real_ramfs_mount
.bad:
    ud2
section .rodata
passed: db "High RAM and MSR recovery passed.", 10, 0
