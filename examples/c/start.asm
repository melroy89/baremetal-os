bits 64
%include "user_abi.inc"

global image_base
image_base equ USER_EXEC_BASE

section .entry progbits alloc exec nowrite align=1
extern main
dq USER_EXEC_MAGIC
dd USER_EXEC_JOB, start - $$

start:
    and rsp, -16                    ; System V AMD64 call alignment
    call main                       ; argc and argv already in rdi and rsi
    mov edi, eax
    mov eax, USER_SYS_EXIT
    int USER_SYSCALL_VECTOR

global read_stdin, write_stdout
read_stdin:
    mov eax, USER_SYS_READ_STDIN
    int USER_SYSCALL_VECTOR
    ret

write_stdout:
    mov eax, USER_SYS_WRITE
    int USER_SYSCALL_VECTOR
    ret
