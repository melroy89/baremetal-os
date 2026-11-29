bits 64
default rel

%include "user_abi.inc"

    lea     rdi, [rel message]
    mov     esi, message_length
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR

    xor     edi, edi
    cmp     rax, message_length
    setne   dil
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

message: db "Hello, world!", 10
message_length equ $ - message
