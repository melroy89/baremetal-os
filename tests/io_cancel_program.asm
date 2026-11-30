bits 64
default rel
%include "user_abi.inc"
%include "scheduler.inc"
%include "io_cancel.inc"

    mov     r12, USER_WORK_PAGE
    mov     edi, park_worker - $$
    mov     eax, SCHED_SYS_SPAWN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jle     fail
    mov     r13, rax
    call    wait_for_worker
    mov     edi, wake_worker - $$
    mov     eax, SCHED_SYS_SPAWN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jle     fail
    mov     r15, rax
    call    cancel_worker
    mov     rdi, r15
    mov     eax, SCHED_SYS_JOIN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     fail

    mov     dword [r12], 0
    mov     edi, read_worker - $$
    mov     eax, SCHED_SYS_SPAWN
    int     USER_SYSCALL_VECTOR
    cmp     rax, r13
    jle     fail
    mov     r14, rax
    mov     rdi, r13
    mov     eax, SCHED_SYS_JOIN
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1                    ; The preceding incarnation is gone.
    jne     fail
    mov     r13, r14
    call    wait_for_worker
.wait_for_copy:
    cmp     dword [r12 + IO_CANCEL_WORD], IO_CANCEL_READY
    je      .cancel_copy
    mov     eax, SCHED_SYS_YIELD
    int     USER_SYSCALL_VECTOR
    jmp     .wait_for_copy
.cancel_copy:
    call    cancel_worker
    xor     edi, edi
    jmp     exit

wait_for_worker:
    cmp     dword [r12], 0
    jne     .done
    xor     edi, edi
    xor     esi, esi
    mov     eax, SCHED_SYS_WAIT
    int     USER_SYSCALL_VECTOR
    jmp     wait_for_worker
.done:
    ret

cancel_worker:
    mov     rdi, r13
    mov     eax, SCHED_SYS_CANCEL
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jne     fail
    mov     eax, SCHED_SYS_JOIN
    int     USER_SYSCALL_VECTOR
    cmp     rax, SCHED_CANCELLED
    jne     fail
    ret

park_worker:
    call    publish_worker
.wait:
    mov     edi, 4
    mov     esi, [r12 + 4]
    mov     eax, SCHED_SYS_WAIT
    int     USER_SYSCALL_VECTOR
    jmp     .wait

wake_worker:
    mov     r12, USER_WORK_PAGE
    mov     dword [r12 + 4], 1
    mov     edi, 4
    mov     eax, SCHED_SYS_WAKE
    int     USER_SYSCALL_VECTOR
    xor     edi, edi
    jmp     exit

read_worker:
    lea     rdi, [rel filename]
    mov     esi, filename_len
    xor     edx, edx
    mov     eax, USER_SYS_OPEN_READ
    int     USER_SYSCALL_VECTOR
    cmp     eax, USER_FILE_HANDLE
    jne     fail
    call    publish_worker
    mov     dword [r12 + IO_CANCEL_WORD], IO_CANCEL_ARMED
    sub     rsp, 32
    mov     rsi, rsp
    mov     edx, 24
    mov     edi, USER_FILE_HANDLE
    mov     eax, USER_SYS_READ
    int     USER_SYSCALL_VECTOR
    jmp     fail

publish_worker:
    mov     r12, USER_WORK_PAGE
    mov     dword [r12], 1
    xor     edi, edi
    mov     eax, SCHED_SYS_WAKE
    int     USER_SYSCALL_VECTOR
    ret

fail:
    mov     edi, 1
exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
    ud2

filename: db "/data/needle"
filename_len equ $ - filename
