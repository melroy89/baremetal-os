; Embedded adapters for the built-in text tools. Existing user I/O ABI only.
bits 64
default rel
%include "user_abi.inc"

%ifdef STREAM_echo
    lea     r12, [rsi + 8]
    lea     r13, [rsi + rdi * 8]
    xor     ebx, ebx
.next:
    cmp     r12, r13
    je      .newline
    test    ebx, ebx
    jz      .word
    lea     rdi, [rel space]
    mov     esi, 1
    call    write
.word:
    mov     rdi, [r12]
    xor     esi, esi
.length:
    cmp     byte [rdi + rsi], 0
    je      .output
    inc     esi
    jmp     .length
.output:
    call    write
    add     r12, 8
    mov     ebx, 1
    jmp     .next
.newline:
    lea     rdi, [rel newline]
    mov     esi, 1
    call    write
    jmp     success
%else
    sub     rsp, USER_READ_MAX + 16
    xor     r14d, r14d
    xor     r15d, r15d                 ; Running CRC.
    cmp     edi, 2
    ja      usage
    jb      .read
    mov     rdi, [rsi + 8]
    cmp     word [rdi], '-'
    je      .read
    xor     esi, esi
.length:
    cmp     byte [rdi + rsi], 0
    je      .open
    inc     esi
    jmp     .length
.open:
    xor     edx, edx
    mov     eax, USER_SYS_OPEN_READ
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jle     failure
    mov     r14, rax
.read:
    test    r14, r14
    jz      .stdin
    mov     rdi, r14
    mov     rsi, rsp
    mov     edx, USER_READ_MAX
    mov     eax, USER_SYS_READ
    jmp     .input
.stdin:
    mov     rdi, rsp
    mov     esi, USER_READ_MAX
    mov     eax, USER_SYS_READ_STDIN
.input:
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      failure
    jz      .eof
%ifdef STREAM_cat
    mov     rdi, rsp
    mov     rsi, rax
    call    write
%else
    mov     rdi, rsp
    mov     rsi, rax
    mov     edx, r15d
    call    crc32_update
    mov     r15d, eax
%endif
    jmp     .read
.eof:
    test    r14, r14
    jz      .result
    mov     rdi, r14
    mov     eax, USER_SYS_CLOSE
    int     USER_SYSCALL_VECTOR
.result:
%ifdef STREAM_crc32
    lea     rdi, [rsp + USER_READ_MAX]
    mov     ecx, 8
.hex:
    rol     r15d, 4
    mov     eax, r15d
    and     eax, 15
    lea     rdx, [rel digits]
    mov     al, [rdx + rax]
    stosb
    loop    .hex
    mov     byte [rdi], 10
    lea     rdi, [rsp + USER_READ_MAX]
    mov     esi, 9
    call    write
%endif
    jmp     success
%endif

write:
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, rsi
    jne     failure
    ret
success:
    xor     edi, edi
    jmp     exit
usage:
    mov     edi, 2
    jmp     exit
failure:
    mov     edi, 1
exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
space: db ' '
newline: db 10
digits: db '0123456789ABCDEF'

%ifdef STREAM_crc32
%define CRC32_COMPACT_TABLE
%include "crc32_algorithm.inc"
%endif
