bits 64
default rel

%include "os_constants.inc"
%include "user_abi.inc"

%ifdef TEST_status
    mov     ax, cs
    and     eax, 3
    cmp     eax, 3
    jne     .failed

    ; Reject a buffer that crosses from the image page into the guard page.
    mov     rdi, USER_IMAGE_BASE + PAGE_SIZE - 1
    mov     esi, 2
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed

    mov     eax, -1
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed

    push    qword 0x0A334C50          ; "PL3\n" on the user stack.
    mov     rdi, rsp
    mov     esi, 4
    std
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    pushfq
    pop     rdx
    cld
    test    edx, 1 << 10
    jz      .failed
    cmp     rax, 4
    jne     .failed
    cmp     rdi, rsp
    jne     .failed
    cmp     esi, 4
    jne     .failed
    add     rsp, 8
    mov     edi, 42
    jmp     .exit
.failed:
    mov     edi, 1
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
%elifdef TEST_fault
    ud2
%elifdef TEST_kernel
    mov     eax, [abs 0x100000]       ; The first kernel page is supervisor-only.
%elifdef TEST_code
    mov     byte [rel $], 0           ; The program image is read-only.
%elifdef TEST_stack
    push    qword 0xC3
    jmp     rsp                       ; The stack is writable and nonexecutable.
%elifdef TEST_bad_sp
    mov     rsp, 0x0000800000000000    ; Noncanonical on the four-level page map.
    xor     esi, esi
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
%elifdef TEST_spin
    lea     rdi, [rel spinning]
    mov     esi, spinning_end - spinning
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    mov     r8d, 0x12345678
    std
.spin:
    cmp     r8d, 0x12345678
    jne     .corrupted
    pushfq
    pop     rax
    test    eax, 1 << 10
    jz      .corrupted
    pause
    jmp     .spin
.corrupted:
    mov     edi, 1
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

spinning: db "Spinning", 10
spinning_end:
%elifdef TEST_long_write
    lea     rdi, [rel message]
    mov     esi, message_end - message
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    xor     edi, edi
    cmp     rax, message_end - message
    setne   dil
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

message: db "Long write:", 10
    times 3900 db "x"
    db 10, "Long write complete", 10
message_end:
%endif

; Unexpected fall-through must show up as an exit, never a passing fault.
    xor     edi, edi
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
