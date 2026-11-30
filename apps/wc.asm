bits 64
default rel
%include "user_abi.inc"

%define COUNT_LINES 1
%define COUNT_WORDS 2
%define COUNT_BYTES 4
%define FORMAT_BYTES 64

    xor     ebx, ebx                    ; Selected counts.
    xor     ebp, ebp                    ; End of options.
    xor     r15d, r15d                  ; Operand, if supplied.
    dec     edi
    add     rsi, 8
.next_arg:
    test    edi, edi
    jz      .input
    lodsq
    dec     edi
    test    ebp, ebp
    jnz     .operand
    cmp     byte [rax], '-'
    jne     .operand
    cmp     byte [rax + 1], 0
    je      .operand
    cmp     word [rax + 1], '-'
    jne     .option
    inc     ebp
    jmp     .next_arg
.option:
    inc     rax
    mov     cl, [rax]
    test    cl, cl
    jz      .next_arg
    mov     edx, COUNT_LINES
    cmp     cl, 'l'
    je      .select
    mov     edx, COUNT_WORDS
    cmp     cl, 'w'
    je      .select
    mov     edx, COUNT_BYTES
    cmp     cl, 'c'
    jne     .usage
.select:
    or      ebx, edx
    jmp     .option
.operand:
    test    r15, r15
    jnz     .usage
    mov     r15, rax
    mov     ebp, 1
    jmp     .next_arg

.input:
    test    ebx, ebx
    jnz     .buffer
    mov     ebx, COUNT_LINES | COUNT_WORDS | COUNT_BYTES
.buffer:
    sub     rsp, USER_READ_MAX + FORMAT_BYTES
    xor     r14d, r14d                  ; File handle, or 0 for stdin.
    test    r15, r15
    jz      .start_count
    cmp     word [r15], '-'
    je      .start_count
    mov     rdi, r15
    call    string_length
    mov     eax, USER_SYS_OPEN_READ
    xor     edx, edx
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jle     .io_error
    mov     r14, rax
.start_count:
    xor     r8d, r8d                    ; Lines.
    xor     r9d, r9d                    ; Words.
    xor     r10d, r10d                  ; Bytes.
    xor     r11d, r11d                  ; Inside a word.
.read:
    test    r14, r14
    jz      .stdin
    mov     rdi, r14
    mov     rsi, rsp
    mov     edx, USER_READ_MAX
    mov     eax, USER_SYS_READ
    jmp     .read_call
.stdin:
    mov     rdi, rsp
    mov     esi, USER_READ_MAX
    mov     eax, USER_SYS_READ_STDIN
.read_call:
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      .io_error
    jz      .eof
    add     r10, rax
    mov     rcx, rax
    mov     rsi, rsp
.byte:
    lodsb
    cmp     al, 10
    jne     .word
    inc     r8
.word:
    cmp     al, ' '
    je      .space
    sub     al, 9
    cmp     al, 4
    jbe     .space
    test    r11b, r11b
    jnz     .advance
    inc     r9
    inc     r11b
    jmp     .advance
.space:
    xor     r11d, r11d
.advance:
    dec     rcx
    jnz     .byte
    jmp     .read

.eof:
    test    r14, r14
    jz      .format
    mov     rdi, r14
    mov     eax, USER_SYS_CLOSE
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      .io_error
.format:
    mov     rdi, rsp
    test    bl, COUNT_LINES
    jz      .words
    mov     rax, r8
    call    append_number
.words:
    test    bl, COUNT_WORDS
    jz      .bytes
    mov     rax, r9
    call    append_number
.bytes:
    test    bl, COUNT_BYTES
    jz      .emit
    mov     rax, r10
    call    append_number
.emit:
    dec     rdi
    test    r15, r15
    jnz     .number_prefix
    mov     byte [rdi], 10
    inc     rdi
.number_prefix:
    mov     rsi, rdi
    sub     rsi, rsp
    test    r15, r15
    jz      .write_prefix
    inc     rsi                         ; Include the space before the operand.
.write_prefix:
    mov     rdi, rsp
    call    write
    test    r15, r15
    jz      .success
    mov     rdi, r15
    call    string_length
    call    write
    mov     byte [rsp], 10
    mov     rdi, rsp
    mov     esi, 1
    call    write
.success:
    xor     edi, edi
    jmp     .exit
.io_error:
    mov     edi, 1
    jmp     .exit
.usage:
    mov     edi, 2
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

; rax = count, rdi = output cursor. Append digits followed by a space.
append_number:
    xor     ecx, ecx
    mov     esi, 10
.digit:
    xor     edx, edx
    div     rsi
    push    rdx
    inc     ecx
    test    rax, rax
    jnz     .digit
.copy:
    pop     rax
    add     al, '0'
    stosb
    dec     ecx
    jnz     .copy
    mov     al, ' '
    stosb
    ret

string_length:
    xor     esi, esi
.next:
    cmp     byte [rdi + rsi], 0
    je      .done
    inc     rsi
    jmp     .next
.done:
    ret

write:
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, rsi
    jne     .error
    ret
.error:
    mov     edi, 1
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
