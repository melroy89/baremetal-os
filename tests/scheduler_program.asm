bits 64
default rel
%include "os_constants.inc"
%include "user_abi.inc"
%include "scheduler.inc"

start:
    cmp     edi, 2
    je      .fault
    cmp     edi, 3
    je      .bad_stack
    cmp     edi, 12
    je      .bad_console_stack
    cmp     edi, 13
    je      .bad_acpi_stack
    cmp     edi, 14
    je      .bad_irq15_stack
    jae     fail
    cmp     edi, 10
    jae     .cpu_bound
    cmp     edi, 8
    je      .canceller
    ja      .cancelled_waiter
    cmp     edi, 4
    jae     .shared
.cpu_bound:
    ; The even and odd threads leave different visible selectors on the CPU.
    xor     eax, eax
    test    dil, 1
    jnz     .set_segments
    mov     ax, USER_DATA_SELECTOR
.set_segments:
    mov     ds, ax
    mov     es, ax
    mov     fs, ax
    mov     gs, ax
    mov     r13w, ax
    mov     eax, SCHED_SYS_YIELD
    int     USER_SYSCALL_VECTOR
    mov     ax, ds
    cmp     ax, r13w
    jne     fail
    mov     ax, es
    cmp     ax, r13w
    jne     fail
    mov     ax, fs
    cmp     ax, r13w
    jne     fail
    mov     ax, gs
    cmp     ax, r13w
    jne     fail

    push    rdi
    mov     rdi, rsi
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    pop     rdi

    mov     rbx, 0xa1a2a3a4a5a6a7a8
    mov     rbp, 0xb1b2b3b4b5b6b7b8
    mov     rsi, 0xc1c2c3c4c5c6c7c8
    mov     rdx, 0xd1d2d3d4d5d6d7d8
    mov     r8,  0xe1e2e3e4e5e6e7e8
    mov     r9,  0xf1f2f3f4f5f6f7f8
    mov     r10, 0x1112131415161718
    mov     r11, 0x2122232425262728
    mov     r12, 0x3132333435363738
    mov     r13, 0x4142434445464748
    mov     r14, 0x5152535455565758
    mov     r15, 0x6162636465666768
    sub     rsp, 144
    mov     [rsp], rsp
    mov     [rsp + 8], rdi

%macro live_regs 1
    %1 rbx, 16
    %1 rbp, 24
    %1 rsi, 32
    %1 rdx, 40
    %1 r8, 48
    %1 r9, 56
    %1 r10, 64
    %1 r11, 72
    %1 r12, 80
    %1 r13, 88
    %1 r14, 96
    %1 r15, 104
%endmacro
%macro store_reg 2
    mov     [rsp + %2], %1
%endmacro
%macro check_reg 2
    cmp     [rsp + %2], %1
    jne     fail
%endmacro
    live_regs store_reg
    mov     ecx, 0x23456789
    push    0xed7
    popfq
    mov     eax, SCHED_SYS_YIELD
    int     USER_SYSCALL_VECTOR
    pushfq
    cmp     qword [rsp], 0xed7
    lea     rsp, [rsp + 8]
    jne     fail
    test    rax, rax
    jnz     fail
    cmp     ecx, 0x23456789
    jne     fail
    cmp     rsp, [rsp]
    jne     fail
    check_reg rdi, 8
    live_regs check_reg

    mov     ecx, 12
.migration_sleep:
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    lea     rdi, [rax + 2000000]
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    loop    .migration_sleep
    cmp     rsp, [rsp]
    jne     fail
    live_regs check_reg
    mov     rdi, [rsp + 8]

    mov     ecx, 100000000
    mov     eax, 31
    push    0xed7
    popfq
.spin:
    lea     rax, [rax + 1]
    loop    .spin
    pushfq
    cmp     qword [rsp], 0xed7
    lea     rsp, [rsp + 8]
    jne     fail
    cmp     rax, 100000031
    jne     fail
    test    rcx, rcx
    jnz     fail
    cmp     rsp, [rsp]
    jne     fail
    check_reg rdi, 8
    live_regs check_reg

    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    lea     rdi, [rax + 12000000]
    mov     [rsp + 128], rdi
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     fail
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    cmp     rax, [rsp + 128]
    jb      fail
    mov     edi, [rsp + 8]
    jmp     exit

.fault:
    ud2
.bad_stack:
    mov     rsp, 0x8000000000000000
    mov     eax, SCHED_SYS_YIELD
    int     USER_SYSCALL_VECTOR
    jmp     fail
.bad_console_stack:
    mov     rsp, 0x8000000000000000
    int     PIC_MASTER_VECTOR + 1
    ud2
.bad_acpi_stack:
    mov     rsp, 0x8000000000000000
    int     PIC_SLAVE_VECTOR + 1
    ud2
.bad_irq15_stack:
    mov     rsp, 0x8000000000000000
    int     PIC_SLAVE_VECTOR + 7
    ud2

.shared:
    mov     r14d, edi
    test    dil, 1
    jnz     .worker
.joiner:
    mov     rbx, USER_WORK_PAGE
    mov     edi, 1
    mov     eax, SCHED_SYS_WAIT
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1                    ; Misaligned word.
    jne     fail
    xor     edi, edi
    xor     esi, esi
    mov     eax, SCHED_SYS_WAIT
    int     USER_SYSCALL_VECTOR
    cmp     rax, -2
    je      .word_changed
    test    rax, rax
    jne     fail
.word_changed:
    cmp     dword [rbx], 1
    jne     fail
    mov     edi, 0x10006               ; Same local ID in every pair.
    mov     eax, SCHED_SYS_JOIN
    int     USER_SYSCALL_VECTOR
    lea     rcx, [r14 + 41]
    cmp     rax, rcx
    jne     fail
    mov     eax, SCHED_SYS_JOIN
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     fail
    lea     edi, [r14 + 40]
    jmp     exit

.worker:
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    lea     rdi, [rax + 25000000]
    cmp     r14d, 5
    je      .sleep_before_wake
    add     rdi, 30000000
.sleep_before_wake:
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    mov     rbx, USER_WORK_PAGE
    mov     dword [rbx], 1
    xor     edi, edi
    mov     eax, SCHED_SYS_WAKE
    int     USER_SYSCALL_VECTOR
    cmp     rax, 1
    ja      fail
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    lea     rdi, [rax + 12000000]
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    lea     edi, [r14 + 40]
    jmp     exit

.canceller:
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    lea     rdi, [rax + 25000000]
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    mov     edi, 0x10006
    mov     eax, SCHED_SYS_CANCEL
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jne     fail
    mov     eax, SCHED_SYS_JOIN
    int     USER_SYSCALL_VECTOR
    cmp     rax, SCHED_CANCELLED
    jne     fail
    xor     edi, edi
    mov     eax, SCHED_SYS_WAKE
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jne     fail
    ; Leave an idle window for the fixture to deliver the old wake vector.
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    lea     rdi, [rax + 700000000]
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    mov     edi, 48
    jmp     exit

.cancelled_waiter:
    xor     edi, edi
    xor     esi, esi
    mov     eax, SCHED_SYS_WAIT
    int     USER_SYSCALL_VECTOR
    jmp     fail

fail:
    mov     edi, 99
exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
    ud2
