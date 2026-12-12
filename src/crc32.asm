; Standard CRC-32 (IEEE polynomial, reflected), plus the console command.
bits 64
default rel

%include "os_constants.inc"
extern user_file_open_at, user_file_read, user_file_close
extern console_cancel_begin, console_cancel_check
extern smp_crc32
extern console_write_cstr
extern console_putc
extern write_hex32_raw
extern ip_checkpoint

section .text
global crc32_buffer
global crc32_update
global crc32_foreground
global command_crc32

%include "crc32_algorithm.inc"

; rdi = bytes, rsi = length. The boot CPU services IPv4 between chunks.
crc32_foreground:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, rsi
    xor     r13d, r13d
.read:
    mov     r14d, 64 * 1024
    cmp     r12, r14
    cmovb   r14, r12
    mov     rdi, rbx
    mov     rsi, r14
    mov     edx, r13d
    call    crc32_update
    mov     r13d, eax
    add     rbx, r14
    sub     r12, r14
    jz      .done
    call    ip_checkpoint
    jmp     .read
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; Shared VFS lookup; retain the SMP path for contiguous RAM files.
command_crc32:
    call    console_cancel_begin
    test    rax, rax
    jnz     crc32_interrupted
    push    rbx
    push    r12
    sub     rsp, 520
    cmp     byte [rdi], 0
    je      .usage
    xor     esi, esi
    call    user_file_open_at
    test    rax, rax
    js      .open_error
    cmp     rdx, RAM_MOUNT
    jne     .disk
    mov     r12, r10
    mov     rbx, r8
    mov     [rsp + 512], r9d
    call    user_file_close
    mov     rdi, r12
    mov     rsi, rbx
    mov     edx, [rsp + 512]
    call    smp_crc32
    jmp     .print
.disk:
    xor     ebx, ebx
.read:
    mov     rdi, rsp
    mov     esi, 512
    call    user_file_read
    test    rax, rax
    js      .read_error
    jz      .eof
    mov     rdi, rsp
    mov     rsi, rax
    mov     edx, ebx
    call    crc32_update
    mov     ebx, eax
    jmp     .read
.eof:
    call    user_file_close
    mov     eax, ebx
.print:
    mov     edi, eax
    call    write_hex32_raw
    mov     edi, 10
    call    console_putc
    jmp     .done
.open_error:
    mov     rdi, rdx
    test    rdi, rdi
    jnz     .error
    lea     rdi, [rel crc32_missing]
    jmp     .error
.read_error:
    call    user_file_close
    call    console_cancel_check
    test    rax, rax
    jnz     crc32_interrupted_read
    lea     rdi, [rel crc32_read_error]
    jmp     .error
.usage:
    lea     rdi, [rel crc32_usage]
.error:
    call    console_write_cstr
.done:
    add     rsp, 520
    pop     r12
    pop     rbx
    ret

crc32_interrupted_read:
    mov     rdi, rax
    call    console_write_cstr
    add     rsp, 520
    pop     r12
    pop     rbx
    ret
crc32_interrupted:
    mov     rdi, rax
    jmp     console_write_cstr

section .rodata
crc32_missing: db "File not found.", 10, 0
crc32_read_error: db "Could not read the file.", 10, 0
crc32_usage: db "Usage: crc32 FILE", 10, 0
