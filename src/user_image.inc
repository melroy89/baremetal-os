; Executable header and page ownership shared by jobs and foreground apps.
section .text
global user_image_info, user_map_image, user_unmap_image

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
; Stream remaining bytes straight into zeroed, read-only executable pages.
; The PT owns these pages, including on an incomplete or cancelled load.
user_map_image:
    push    rbx
    push    r12
    push    r13
    lea     r12, [rcx + USER_EXEC_SLOT*8]
    lea     rax, [rdx + PTE_PRESENT + PTE_USER]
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
    pop     r13
    pop     r12
    pop     rbx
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
image_read_error: db "Could not read the program.", 10, 0
