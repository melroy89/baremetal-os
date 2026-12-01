bits 64
default rel
%include "user_abi.inc"

%define LINE_MAX 1024
struc frame
    .input:    resb USER_READ_MAX
    .digits:   resb 20
    .line:     resb LINE_MAX + 1        ; Room for the output newline.
    .numbered: resb 1
    .matched:  resb 1
endstruc

    sub     rsp, frame_size
    mov     rbp, rsp
    mov     word [rbp + frame.numbered], 0
    add     rsi, 8                      ; argv is NULL terminated.
.options:
    lodsq
    test    rax, rax
    jz      usage
    cmp     byte [rax], '-'
    jne     .pattern
    cmp     byte [rax + 1], 0
    je      .pattern
    inc     rax
    cmp     word [rax], '-'
    jne     .flag
    lodsq
    test    rax, rax
    jz      usage
    jmp     .pattern
.flag:
    mov     dl, [rax]
    inc     rax
    test    dl, dl
    jz      .options
    cmp     dl, 'F'
    je      .flag
    cmp     dl, 'n'
    jne     usage
    mov     byte [rbp + frame.numbered], 1
    jmp     .flag

.pattern:
    mov     r12, rax
    mov     rdi, rax
    call    length
    mov     r13, rcx
    xor     ebx, ebx                    ; File handle or zero for stdin.
    lodsq
    test    rax, rax
    jz      .start
    cmp     qword [rsi], 0
    jne     usage
    cmp     byte [rax], '-'
    jne     .open
    cmp     byte [rax + 1], 0
    je      .start
.open:
    mov     rdi, rax
    call    length
    mov     rsi, rcx
    xor     edx, edx
    mov     eax, USER_SYS_OPEN_READ
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jle     io_error
    mov     rbx, rax
.start:
    mov     r14d, 1                     ; One-based line number.
    xor     r15d, r15d                  ; Bytes accumulated in this line.
.read:
    lea     rsi, [rbp + frame.input]
    mov     edx, USER_READ_MAX
    mov     rdi, rbx
    mov     eax, USER_SYS_READ
    test    rbx, rbx
    jnz     .read_call
    mov     rdi, rsi
    mov     esi, edx
    mov     eax, USER_SYS_READ_STDIN
.read_call:
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      io_error
    jz      .eof
    lea     r8, [rbp + frame.input]
    lea     r9, [r8 + rax]
.byte:
    mov     al, [r8]
    inc     r8
    cmp     al, 10
    je      .newline
    cmp     r15d, LINE_MAX
    je      too_long
    mov     [rbp + frame.line + r15], al
    inc     r15d
    jmp     .advance
.newline:
    call    select_line
    xor     r15d, r15d
    inc     r14
.advance:
    cmp     r8, r9
    jb      .byte
    jmp     .read
.eof:
    test    r15d, r15d
    jz      .close
    call    select_line
.close:
    test    rbx, rbx
    jz      .status
    mov     rdi, rbx
    mov     eax, USER_SYS_CLOSE
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      io_error
.status:
    movzx   edi, byte [rbp + frame.matched]
    xor     edi, 1
    jmp     exit

; Search all legal starting offsets, including offset zero for an empty pattern.
select_line:
    mov     rdx, r15
    sub     rdx, r13
    jc      .done
    lea     r10, [rbp + frame.line]
    add     rdx, r10
.try:
    mov     rdi, r10
    mov     rsi, r12
    mov     rcx, r13
    test    rcx, rcx
    repe    cmpsb
    je      .found
    inc     r10
    cmp     r10, rdx
    jbe     .try
.done:
    ret
.found:
    mov     byte [rbp + frame.matched], 1
    cmp     byte [rbp + frame.numbered], 0
    je      .emit
    call    write_number
    lea     rdi, [rel colon]
    mov     esi, 1
    call    write
.emit:
    lea     rdi, [rbp + frame.line]
    mov     byte [rdi + r15], 10
    lea     rsi, [r15 + 1]
    jmp     write

write_number:
    lea     rdi, [rbp + frame.line]
    mov     rax, r14
    mov     ecx, 10
.digit:
    xor     edx, edx
    div     rcx
    add     dl, '0'
    dec     rdi
    mov     [rdi], dl
    test    rax, rax
    jnz     .digit
    lea     rsi, [rbp + frame.line]
    sub     rsi, rdi
write:
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, rsi
    jne     error_exit
    ret

length:
    xor     ecx, ecx
.next:
    cmp     byte [rdi + rcx], 0
    je      .done
    inc     rcx
    jmp     .next
.done:
    ret

too_long:
    lea     rdi, [rel limit_msg]
    mov     esi, limit_len
    call    write
    call    write_number
    lea     rdi, [rel newline]
    mov     esi, 1
    jmp     error_msg
usage:
    lea     rdi, [rel usage_msg]
    mov     esi, usage_len
    jmp     error_msg
io_error:
    lea     rdi, [rel io_msg]
    mov     esi, io_len
error_msg:
    call    write
error_exit:
    mov     edi, 2
exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

colon: db ':'
newline: db 10
limit_msg: db 'grep: 1024-byte limit exceeded on line '
limit_len equ $ - limit_msg
usage_msg: db 'Usage: grep [-Fn] [--] PATTERN [FILE]', 10
usage_len equ $ - usage_msg
io_msg: db 'grep: input error', 10
io_len equ $ - io_msg
