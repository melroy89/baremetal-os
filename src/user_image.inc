; Executable header and page ownership shared by jobs and foreground apps.
section .text
global user_zero_page
global user_image_info, user_map_image, user_unmap_image, user_map_tinyc_payload
extern tinyc_image, tinyc_image_end

; rdi = first page, rsi = file length. Preserve all arguments. Return
; rax = diagnostic or zero, r9d = image kind and r10d = entry offset.
user_image_info:
    lea     rax, [rsi - 1]
    cmp     rax, USER_EXEC_MAX - 1
    ja      .size
    xor     r9d, r9d
    xor     r10d, r10d
    cmp     esi, 6
    jb      .flat
    cmp     dword [rdi], 'BMTC'
    jne     .native
    cmp     word [rdi + 4], 'EX'
    je      .tinyc
.native:
    cmp     dword [rdi], 'BMEX'
    jne     .legacy
    cmp     word [rdi + 4], 'EC'
    jne     .legacy
    cmp     esi, USER_EXEC_HEADER
    jbe     .bad
    mov     rax, USER_EXEC_MAGIC
    cmp     [rdi], rax
    jne     .bad
    mov     r9d, [rdi + 8]
    cmp     r9d, USER_EXEC_TERMINAL
    ja      .bad
    mov     r10d, [rdi + 12]
    cmp     r10d, USER_EXEC_HEADER
    jb      .bad
    cmp     r10d, esi
    jae     .bad
    inc     r9d                        ; 0 flat, 1 job, 2 terminal.
    jmp     .ok
.tinyc:
    cmp     esi, TINYC_HEADER
    jb      .bad_tinyc
    mov     rax, TINYC_MAGIC
    cmp     [rdi], rax
    jne     .bad_tinyc
    cmp     dword [rdi + TINYC_RESERVED], 0
    jne     .bad_tinyc
    mov     eax, [rdi + TINYC_CODE_COUNT]
    lea     r9d, [rax - 1]
    cmp     r9d, TINYC_MAX_OPS - 1
    ja      .bad_tinyc
    cmp     [rdi + TINYC_ENTRY], eax
    jae     .bad_tinyc
    mov     r9d, [rdi + TINYC_DATA_SIZE]
    cmp     r9d, TINYC_MAX_DATA
    ja      .bad_tinyc
    cmp     r9d, 16
    jb      .bad_tinyc
    test    r9b, 7
    jnz     .bad_tinyc
    lea     eax, [r9 + rax * 8 + TINYC_HEADER]
    cmp     rax, rsi
    jne     .bad_tinyc
    lea     rax, [rel tinyc_image]
    lea     r9, [rel tinyc_image_end]
    cmp     rax, r9
    je      .tinyc_disabled
    mov     r9d, IMAGE_TINYC
    jmp     .ok
.bad_tinyc:
    lea     rax, [rel bad_tinyc_text]
    ret
.tinyc_disabled:
    lea     rax, [rel tinyc_disabled_text]
    ret
.legacy:
    cmp     esi, 8
    jb      .flat
    mov     rax, USER_TUI_MAGIC
    cmp     [rdi], rax
    jne     .flat
    cmp     esi, 8
    je      .bad
    mov     r9d, IMAGE_TERMINAL
    mov     r10d, 8
    jmp     .ok
.flat:
    cmp     esi, PAGE_SIZE
    ja      .size
.ok:
    xor     eax, eax
    ret
.size:
    lea     rax, [rel program_size_error]
    ret
.bad:
    lea     rax, [rel bad_header_text]
    ret

user_zero_page:
    call    page_alloc
    test    rax, rax
    jz      .done
    mov     rdi, rax
    push    rax
    xor     eax, eax
    mov     ecx, PAGE_SIZE / 8
    rep     stosq
    pop     rax
.done:
    ret

; Map a validated versioned image in an inactive address space. rdi = path,
; rsi = length, rdx = populated first page (caller-owned), rcx = user PT.
; Stream the remaining bytes into zeroed, read-only user pages.
; The PT owns these pages, including on an incomplete or cancelled load.
user_map_tinyc_payload:
    add     rcx, (TINYC_PAYLOAD_SLOT - USER_EXEC_SLOT) * 8
    mov     r8, 1 << 63
    jmp     user_map_image_at
user_map_image:
    xor     r8d, r8d
user_map_image_at:
    push    r14
    mov     r14, r8
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    lea     r12, [rcx + USER_EXEC_SLOT*8]
    lea     rax, [rdx + PTE_PRESENT + PTE_USER]
    or      rax, r14
    mov     [r12], rax
    mov     r13d, esi
    sub     r13d, PAGE_SIZE
    jbe     .success
    mov     esi, PAGE_SIZE
    call    user_file_open_at
    test    rax, rax
    js      .read_failed
    lea     eax, [r13 + PAGE_SIZE]
    cmp     r8, rax
    jne     .read_failed
.next:
    call    user_zero_page
    test    rax, rax
    jz      .oom
    add     r12, 8
    lea     rdx, [rax + PTE_PRESENT + PTE_USER]
    or      rdx, r14
    mov     [r12], rdx
    mov     rdi, rax
    mov     ebx, PAGE_SIZE
    cmp     r13d, ebx
    cmovb   ebx, r13d
    mov     esi, ebx
    call    user_file_read
    cmp     rax, rbx
    jne     .read_failed
    sub     r13d, ebx
    jnz     .next
    call    user_file_close
.success:
    call    console_cancel_check
    jmp     .done
.oom:
    call    user_file_close
    lea     rax, [rel memory_text]
    jmp     .done
.read_failed:
    call    user_file_close
    call    console_cancel_check
    test    rax, rax
    jnz     .done
    lea     rax, [rel image_read_error]
.done:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     r14
    ret

; rdi = inactive PT. The owner frees the first page with the main stack.
user_unmap_image:
    push    rbx
    lea     rbx, [rdi + USER_EXEC_SLOT*8]
    mov     qword [rbx], 0
    add     rbx, 8
    mov     ecx, USER_EXEC_MAX / PAGE_SIZE - 1
.next:
    mov     edi, [rbx]
    and     edi, -PAGE_SIZE
    jz      .done
    mov     qword [rbx], 0
    push    rcx
    call    page_free
    pop     rcx
    add     rbx, 8
    loop    .next
.done:
    pop     rbx
    ret

section .rodata
bad_header_text: db "Invalid or unsupported BMEXEC header.", 10, 0
bad_tinyc_text: db "Invalid or unsupported Tiny C executable header.", 10, 0
tinyc_disabled_text: db "Tiny C execution is disabled in this kernel.", 10, 0
image_read_error: db "Could not read the program.", 10, 0
