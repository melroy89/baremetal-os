; Shared fixed search path and elapsed-time prefix. No environment or PATH state.
extern user_file_cwd
section .text
shell_app_open:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     r12, rdi
    mov     rbx, rdi
.scan:
    cmp     byte [rbx], '/'
    je      .explicit
    cmp     byte [rbx], 0
    je      .bare
    inc     rbx
    jmp     .scan
.bare:
    call    shell_command_lookup
    test    rax, rax
    jnz     .unsupported
    mov     rdi, r12
    xor     esi, esi
    call    user_file_open_at
    test    rax, rax
    jns     .done
    cmp     r8, -3                    ; Only absence permits fallback.
    je      .fallback
    push    rax
    push    rdx
    lea     rdi, [rel app_search_path]
    call    user_file_cwd
    pop     rdx
    pop     rax
    cmp     byte [rel app_search_path], 0 ; The virtual root has no files.
    jne     .done
.fallback:
    mov     rcx, rbx
    sub     rcx, r12
    cmp     rcx, LINE_BUF_SIZE - 6
    ja      .done
    lea     rdi, [rel app_search_path]
    mov     dword [rdi], '/ram'
    mov     byte [rdi + 4], '/'
    add     rdi, 5
    mov     rsi, r12
    inc     rcx
    rep     movsb
    lea     rdi, [rel app_search_path]
    xor     esi, esi
    call    user_file_open_at
    test    rax, rax
    jns     .done
    cmp     r8, -3
    jne     .done
    lea     rdx, [rel unknown]
    jmp     .done
.explicit:
    xor     esi, esi
    call    user_file_open_at
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret
.unsupported:
    lea     rdx, [rel stream_unsupported]
    mov     rax, -1
    jmp     .done

command_time:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     qword [rsp], 0             ; Preserve nested dispatch cancellation.
    mov     r12, rdi
    cmp     byte [rdi], 0
    je      .usage
    xor     ebx, ebx
    mov     r13, rdi
.scan:
    mov     al, [r13]
    test    al, al
    jz      .validate
    cmp     al, 0x5C
    jne     .quote
    test    bl, bl
    jz      .quote
    cmp     byte [r13 + 1], '"'
    je      .escape
    cmp     byte [r13 + 1], 0x5C
    jne     .next
.escape:
    inc     r13
    jmp     .next
.quote:
    cmp     al, '"'
    jne     .operator
    xor     bl, 1
    jmp     .next
.operator:
    test    bl, bl
    jnz     .next
    cmp     al, '|'
    je      .usage
    cmp     al, '>'
    je      .usage
    cmp     al, '&'
    je      .usage
.next:
    inc     r13
    jmp     .scan
.validate:
    test    bl, bl
    jnz     .usage
    mov     rdi, r12
    cmp     byte [rdi], '/'
    jne     .name
    inc     rdi
.name:
    call    shell_command_end
    mov     r14b, [rsi]
    mov     byte [rsi], 0
    push    rsi
    sub     rsp, 8
    call    shell_command_lookup
    add     rsp, 8
    pop     rsi
    mov     [rsi], r14b
    test    rax, rax
    jz      .run
    mov     rax, [rax + 8]
    lea     rdx, [rel command_time]
    cmp     rax, rdx
    je      .usage
    lea     rdx, [rel command_source]
    cmp     rax, rdx
    je      .usage
    lea     rdx, [rel command_fg]
    cmp     rax, rdx
    je      .usage
    lea     rdx, [rel command_halt]
    cmp     rax, rdx
    je      .usage
    lea     rdx, [rel command_reboot]
    cmp     rax, rdx
    je      .usage
.run:
    call    shell_drain_io
    test    rax, rax
    jnz     .cancelled
    call    timer_ns
    mov     rbx, rax
    mov     rdi, r12
    mov     rsi, r13
    sub     rsi, r12
    call    shell_dispatch_line
    mov     [rsp], rax
    call    timer_ns
    sub     rax, rbx
    jc      .unavailable
    xor     edx, edx
    mov     ecx, 1000000
    div     rcx
    mov     r12, rax
    mov     rax, rdx
    xor     edx, edx
    mov     ecx, 1000
    div     rcx
    mov     ebx, eax
    lea     rdi, [rel elapsed_text]
    call    console_write_cstr
    mov     rdi, r12
    call    write_u64
    mov     edi, '.'
    call    console_putc
    cmp     ebx, 100
    jae     .fraction
    mov     edi, '0'
    call    console_putc
    cmp     ebx, 10
    jae     .fraction
    mov     edi, '0'
    call    console_putc
.fraction:
    mov     edi, ebx
    call    write_u64
    lea     rdi, [rel elapsed_unit]
    call    console_write_cstr
    jmp     .done
.unavailable:
    lea     rdi, [rel elapsed_unavailable]
    call    console_write_cstr
    jmp     .done
.usage:
    lea     rdi, [rel time_usage]
    call    console_write_cstr
    jmp     .done
.cancelled:
    mov     [rsp], rax
.done:
    call    console_cancel_end
    test    rax, rax
    cmovz   rax, [rsp]
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

section .rodata
stream_unsupported: db "Command does not support streaming.", 10, 0
time_usage: db "Usage: time COMMAND (one foreground command; no pipes or redirection)", 10, 0
elapsed_text: db "Elapsed: ", 0
elapsed_unit: db " ms", 10, 0
elapsed_unavailable: db "Elapsed: unavailable", 10, 0
section .bss
app_search_path: resb LINE_BUF_SIZE
section .text
