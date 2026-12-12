; Exercise entry, data, path and worker offsets beyond a flat image.
bits 64
default rel
%include "user_abi.inc"
USER_EXEC USER_EXEC_JOB, start

times 4093 - ($ - $$) db 0
path: db "/ram/input"
path_size equ $ - path
times 8189 - ($ - $$) db 0
message: db "Page boundary", 10
message_size equ $ - message

start:
    cmp     edi, 1
    je      .check
    mov     byte [rel message], 0     ; Must fault even on the second page.
.check:
    mov     rdi, USER_IMAGE_BASE + 1
    mov     esi, 1
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1                   ; No flat image alias.
    jne     failed
    mov     rdi, USER_EXEC_BASE + USER_EXEC_MAX - 1
    mov     esi, 2
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     failed

    lea     rdi, [rel path]
    mov     esi, path_size
    xor     edx, edx
    mov     eax, USER_SYS_OPEN_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, USER_FILE_HANDLE
    jne     failed
    mov     edi, USER_FILE_HANDLE
    lea     rsi, [rel message]
    mov     edx, 1
    mov     eax, USER_SYS_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1                   ; Image is never a READ destination.
    jne     failed
    sub     rsp, 8
    mov     rsi, rsp
    mov     eax, USER_SYS_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, 1
    jne     failed
    cmp     byte [rsp], 'X'
    jne     failed
    mov     eax, USER_SYS_CLOSE
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     failed

    cmp     dword [rel $$ + 8], USER_EXEC_TERMINAL
    je      .write
    mov     edi, USER_EXEC_HEADER - 1
    mov     eax, SCHED_SYS_SPAWN
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     failed
    mov     edi, worker - $$
    mov     esi, 1234
    mov     eax, SCHED_SYS_SPAWN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      failed
    mov     rdi, rax
    mov     eax, SCHED_SYS_JOIN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     failed
    mov     rax, USER_WORK_PAGE
    cmp     dword [rax], 1234
    jne     failed

.write:
    lea     rdi, [rel message]
    mov     esi, message_size
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, message_size
    jne     failed
    xor     edi, edi
    jmp     exit
failed:
    mov     edi, 31
exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

times USER_EXEC_MAX - 64 - ($ - $$) db 0
worker:
    mov     rax, USER_WORK_PAGE
    mov     [rax], edi
    xor     edi, edi
    jmp     exit
times USER_EXEC_MAX - ($ - $$) db 0
