bits 64
default rel
%include "user_abi.inc"

    cmp     edi, 2
    jne     fail
    mov     rax, [rsi + 8]
    movzx   ebp, byte [rax]
    sub     ebp, '0'
    mov     eax, USER_SYS_WORKERS_START
    xor     edi, edi
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     fail
    mov     eax, USER_SYS_WORKERS_INIT
    int     USER_SYSCALL_VECTOR
    cmp     eax, ebp
    jne     fail
    mov     r12, USER_WORK_PAGE
    mov     edi, image_end - $$
    mov     eax, USER_SYS_WORKERS_START
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     fail
    mov     edi, worker_entry - $$
    mov     eax, USER_SYS_WORKERS_START
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     fail
    mov     eax, USER_SYS_WORKERS_START
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     fail
    mov     ecx, ebp
    mov     eax, 1
    shl     eax, cl
    sub     eax, 2
.wait:
    cmp     [r12], eax
    je      .ready
    pause
    jmp     .wait
.ready:
    ; All AP lanes were in ring 3 while lane zero was still awaiting them.
    ; They cannot complete until lane zero also contributes to the barrier.
    lock bts dword [r12], 0
%ifdef TEST_spin
    lea     rdi, [rel spinning]
    mov     esi, spinning_len
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
%endif
    mov     eax, USER_SYS_WORKERS_JOIN
    int     USER_SYSCALL_VECTOR
%ifdef TEST_fault
    cmp     rax, -1
%else
    test    rax, rax
%endif
    jnz     fail
    xor     edi, edi
    jmp     exit

worker_entry:
    mov     r12, rdx
    mov     ebp, edi
    push    rdi                        ; Every lane needs its own physical stack.
    mov     eax, USER_SYS_WORKERS_INIT
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     fail
    mov     ax, cs
    and     eax, 3
    cmp     eax, 3
    jne     fail
    lock bts dword [r12], ebp
.barrier:
    test    byte [r12], 1
    jz      .barrier
    pop     rax
    cmp     eax, ebp
    jne     fail
%ifdef TEST_fault
    cmp     ebp, 1
    jne     spin
    ud2
%elifdef TEST_spin
    jmp     spin
%else
    xor     edi, edi
    jmp     exit
%endif

spin:
    std                                ; Cancellation must restore the AP's DF.
.wait:
    pause
    jmp     .wait
fail:
    mov     edi, 1
exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

spinning: db "Workers are rendering.", 10
spinning_len equ $ - spinning
image_end:
