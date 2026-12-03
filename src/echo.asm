; Echo shares shell word decoding with app argv and uses atomic built-in writes.
bits 64
default rel
%include "os_constants.inc"
extern console_cancel_begin, shell_word, console_write_interruptible, console_write_cstr
extern vfs_write, vfs_append, redirect_target, redirect_append
section .text
global command_echo
command_echo:
    call    console_cancel_begin
    test    rax, rax
    jnz     echo_interrupted
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    xor     ebx, ebx
    xor     r13d, r13d
.next:
    cmp     byte [r12], 0
    je      .output
    mov     rdi, r12
    call    shell_word
    jc      .usage
    mov     r12, rsi
    lea     rdx, [rel output_bytes]
    test    r13d, r13d
    jz      .copy
    mov     byte [rdx + rbx], ' '
    inc     ebx
.copy:
    mov     al, [rdi]
    test    al, al
    jz      .word_done
    cmp     ebx, LINE_BUF_SIZE - 1
    jae     .usage
    mov     [rdx + rbx], al
    inc     ebx
    inc     rdi
    jmp     .copy
.word_done:
    mov     r13d, 1
    jmp     .next
.output:
    lea     rsi, [rel output_bytes]
    mov     byte [rsi + rbx], 10
    inc     ebx
    mov     rdi, [rel redirect_target]
    test    rdi, rdi
    jz      .console
    mov     edx, ebx
    cmp     byte [rel redirect_append], 0
    jne     .append
    call    vfs_write
    jmp     .done
.append:
    call    vfs_append
    jmp     .done
.console:
    mov     rdi, rsi
    mov     esi, ebx
    call    console_write_interruptible
    test    rax, rax
    jz      .done
    mov     rdi, rax
    call    console_write_cstr
    jmp     .done
.usage:
    lea     rdi, [rel echo_usage]
    call    console_write_cstr
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret
echo_interrupted:
    mov     rdi, rax
    jmp     console_write_cstr
section .rodata
echo_usage: db "Usage: echo [TEXT] [> FILE | >> FILE]", 10, 0
section .bss
output_bytes: resb LINE_BUF_SIZE
