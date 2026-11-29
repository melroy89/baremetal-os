bits 64

%include "user_abi.inc"

    jmp     short start
    db      USER_SCHED_MARKER
start:
    mov     rdi, [rsi + 8]
    cmp     dword [rdi], 'join'
    je      .join
    cmp     dword [rdi], 'canc'
    je      .cancel

    mov     r13, [rsi + 16]
    xor     esi, esi
.length:
    cmp     byte [rdi + rsi], 0
    je      .open
    inc     esi
    jmp     .length
.open:
    mov     eax, USER_SYS_OPEN_READ
    xor     edx, edx
    int     USER_SYSCALL_VECTOR
    cmp     rax, USER_FILE_HANDLE
    jne     .failed
    sub     rsp, 8
    call    .read_byte
    cmp     rax, 1
    jne     .failed
    cmp     byte [rsp], 'A'
    jne     .failed

    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    lea     rdi, [rax + 1000000000]
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    call    .read_byte
    cmp     byte [r13], '-'
    je      .stale
    cmp     rax, 1
    jne     .failed
    mov     al, [r13]
    cmp     [rsp], al
    jne     .failed
    cmp     byte [r13 + 1], '!'
    je      .leave_open
    call    .close
    test    rax, rax
    jmp     .status
.stale:
    cmp     rax, -1
    jne     .failed
    call    .close                     ; A failed read has closed the handle.
    jmp     .expect_error
.read_byte:
    mov     eax, USER_SYS_READ
    mov     edi, USER_FILE_HANDLE
    lea     rsi, [rsp + 8]
    mov     edx, 1
    int     USER_SYSCALL_VECTOR
    ret
.close:
    mov     eax, USER_SYS_CLOSE
    mov     edi, USER_FILE_HANDLE
    int     USER_SYSCALL_VECTOR
    ret
.join:
    mov     eax, SCHED_SYS_JOIN
    jmp     .thread_id
.cancel:
    mov     eax, SCHED_SYS_CANCEL
.thread_id:
    xor     edi, edi
    int     USER_SYSCALL_VECTOR
.expect_error:
    cmp     rax, -1
.status:
    setne   dil
    movzx   edi, dil
    jmp     .exit
.failed:
    mov     edi, 2
    jmp     .exit
.leave_open:
    xor     edi, edi
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
