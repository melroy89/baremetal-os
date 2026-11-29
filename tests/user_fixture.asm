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
%elifdef TEST_argv
    cmp     edi, 2
    jb      .failed
    cmp     qword [rsi + rdi * 8], 0
    jne     .failed
    mov     rax, [rsi + 8]
    test    rax, rax
    jz      .failed
    cmp     byte [rax], 0
    jne     .failed
    cmp     edi, 2
    je      .exit
    cmp     edi, 4
    jne     .failed
    mov     rax, [rsi + 16]
    cmp     dword [rax], 'next'
    jne     .failed
    cmp     byte [rax + 4], 0
    jne     .failed
    mov     rax, [rsi + 24]
    test    rax, rax
    jz      .failed
    cmp     byte [rax], 0
    je      .exit
.failed:
    mov     edi, 1
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
%elifdef TEST_file_api
%define CHECK_FILE_API
%elifdef TEST_file_fault
%define CHECK_FILE_API
%elifdef TEST_file_spin
%define CHECK_FILE_API
%endif

%ifdef CHECK_FILE_API
    lea     rdi, [rel sample_path]
    mov     esi, sample_length
    xor     edx, edx
    mov     eax, USER_SYS_OPEN_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, USER_FILE_HANDLE
    jne     .failed

%ifdef TEST_file_fault
    ud2
%elifdef TEST_file_spin
    lea     rdi, [rel holding]
    mov     esi, holding_end - holding
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
.hold:
    pause
    jmp     .hold
%else
    mov     eax, USER_SYS_OPEN_READ    ; A second open cannot replace the first.
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed
    sub     rsp, 16
    mov     edi, USER_FILE_HANDLE + 1
    mov     rsi, rsp
    mov     edx, 4
    mov     eax, USER_SYS_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed
    mov     edi, USER_FILE_HANDLE
    mov     rsi, USER_IMAGE_BASE
    mov     eax, USER_SYS_READ          ; The image page is read-only.
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed
    mov     rsi, USER_IMAGE_BASE + 3 * PAGE_SIZE - 1
    mov     eax, USER_SYS_READ          ; The buffer crosses the stack end.
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed
    mov     rsi, rsp
    mov     edx, USER_READ_MAX + 1
    mov     eax, USER_SYS_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed
    mov     edx, 4
    mov     eax, USER_SYS_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, 4
    jne     .failed
    cmp     dword [rsp], 0x5A410100
    jne     .failed
    mov     eax, USER_SYS_CLOSE
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     .failed
    mov     eax, USER_SYS_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed
    mov     rdi, USER_IMAGE_BASE + PAGE_SIZE - 1
    mov     esi, 2
    xor     edx, edx
    mov     eax, USER_SYS_OPEN_READ     ; The pathname crosses into the guard.
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     .failed
    ; Leave a valid handle open on normal exit to exercise automatic cleanup.
    lea     rdi, [rel sample_path]
    mov     esi, sample_length
    mov     eax, USER_SYS_OPEN_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, USER_FILE_HANDLE
    jne     .failed
    xor     edi, edi
    jmp     .exit
%endif
.failed:
    mov     edi, 1
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

sample_path: db "/ram/sample file.bin"
sample_length equ $ - sample_path
holding: db "Holding a file open.", 10
holding_end:
%endif

; Unexpected fall-through must show up as an exit, never a passing fault.
    xor     edi, edi
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR
