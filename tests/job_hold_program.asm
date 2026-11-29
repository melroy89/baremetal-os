bits 64

%include "user_abi.inc"

    cmp     edi, 2
    je      .yield
    mov     rax, USER_WORK_PAGE
.wait:
    pause
    cmp     dword [rax], 0
    je      .wait
    xor     edi, edi
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

.yield:
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    mov     r12, rax
    mov     ecx, 100
.again:
    mov     eax, SCHED_SYS_YIELD
    int     USER_SYSCALL_VECTOR
    dec     ecx
    jnz     .again
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    sub     rax, r12
    ; A 5 ms halt on each yield would take about 500 ms.
    xor     edi, edi
    cmp     rax, 250000000
    setae   dil
    jmp     .exit
