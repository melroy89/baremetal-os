bits 64
default rel

%include "user_abi.inc"

%define DUMP_DEFAULT 256
%define DUMP_MAX     4096
%define ROW_BYTES    16
%define ROW_BUFFER   80
%define SEEN_OFFSET  1
%define SEEN_LENGTH  2
%define END_OPTIONS  4

    sub     rsp, USER_READ_MAX + ROW_BUFFER
    lea     r12, [rsi + 8]             ; Skip argv[0].
    lea     r13, [rsi + rdi * 8]       ; Address of the null argv entry.
    xor     ebx, ebx                   ; Input path.
    xor     ebp, ebp
    xor     r14d, r14d                 ; Starting offset.
    mov     r15d, DUMP_DEFAULT
.argument:
    cmp     r12, r13
    je      .open
    mov     rdi, [r12]
    add     r12, 8
    test    ebp, END_OPTIONS
    jnz     .path
    cmp     byte [rdi], '-'
    jne     .path
    cmp     word [rdi], '-'
    je      .path
    lea     rsi, [rel help_option]
    call    equal
    je      .help
    lea     rsi, [rel end_option]
    call    equal
    je      .end_options
    lea     rsi, [rel offset_option]
    call    equal
    je      .offset
    lea     rsi, [rel length_option]
    call    equal
    jne     .usage
    test    ebp, SEEN_LENGTH
    jnz     .usage
    or      ebp, SEEN_LENGTH
    call    number_argument
    jc      .bad_length
    test    rax, rax
    jz      .bad_length
    cmp     rax, DUMP_MAX
    ja      .bad_length
    mov     r15, rax
    jmp     .argument
.offset:
    test    ebp, SEEN_OFFSET
    jnz     .usage
    or      ebp, SEEN_OFFSET
    call    number_argument
    jc      .bad_offset
    mov     r14, rax
    jmp     .argument
.end_options:
    or      ebp, END_OPTIONS
    jmp     .argument
.path:
    test    rbx, rbx
    jnz     .usage
    mov     rbx, rdi
    jmp     .argument

.open:
    test    rbx, rbx
    jz      .stream
    cmp     word [rbx], '-'
    je      .stream
    mov     rdi, rbx
    call    string_length
    mov     rdi, rbx
    mov     rsi, rax
    mov     rdx, r14
    mov     eax, USER_SYS_OPEN_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, USER_OFFSET_ERROR
    je      .past_eof
    test    rax, rax
    js      .open_error
    mov     rbx, rax
    jmp     .read
.stream:
    xor     ebx, ebx
    mov     r12, r14
.skip:
    test    r12, r12
    jz      .read
    mov     rdi, rsp
    mov     esi, USER_READ_MAX
    cmp     r12, rsi
    cmovb   rsi, r12
    mov     eax, USER_SYS_READ_STDIN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      .read_error
    jz      .past_eof
    sub     r12, rax
    jmp     .skip
.read:
    test    rbx, rbx
    jz      .stdin
    mov     rdi, rbx
    mov     rsi, rsp
    mov     edx, USER_READ_MAX
    cmp     rdx, r15
    cmova   rdx, r15
    mov     eax, USER_SYS_READ
    jmp     .read_call
.stdin:
    xor     r13d, r13d
    mov     r12d, USER_READ_MAX
    cmp     r12, r15
    cmova   r12, r15
.fill:
    lea     rdi, [rsp + r13]
    mov     rsi, r12
    sub     rsi, r13
    mov     eax, USER_SYS_READ_STDIN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      .read_error
    jz      .buffered
    add     r13, rax
    cmp     r13, r12
    jb      .fill
.buffered:
    mov     rax, r13
    jmp     .read_result
.read_call:
    int     USER_SYSCALL_VECTOR
.read_result:
    test    rax, rax
    js      .read_error
    jz      .close
    sub     r15, rax
    mov     r13, rax
    mov     r12, rsp
.row:
    lea     rdi, [rsp + USER_READ_MAX]
    mov     rsi, r12
    mov     edx, ROW_BYTES
    cmp     rdx, r13
    cmova   rdx, r13
    mov     rcx, r14
    add     r14, rdx
    add     r12, rdx
    sub     r13, rdx
    call    format_row
    lea     rdi, [rsp + USER_READ_MAX]
    mov     rsi, rax
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, rsi
    jne     .write_error
    test    r13, r13
    jnz     .row
    test    r15, r15
    jnz     .read
.close:
    test    rbx, rbx
    jz      .success
    mov     rdi, rbx
    mov     eax, USER_SYS_CLOSE
    int     USER_SYSCALL_VECTOR
.success:
    xor     edi, edi
    jmp     .exit

.help:
    lea     rdi, [rel help_text]
    call    print_string
    xor     edi, edi
    jmp     .exit
.usage:
    lea     rdi, [rel usage_text]
    jmp     .error
.bad_length:
    lea     rdi, [rel length_text]
    jmp     .error
.bad_offset:
    lea     rdi, [rel offset_text]
    jmp     .error
.past_eof:
    lea     rdi, [rel eof_text]
    jmp     .error
.open_error:
    lea     rdi, [rel open_text]
    jmp     .error
.read_error:
    lea     rdi, [rel read_text]
    jmp     .error
.write_error:
    lea     rdi, [rel write_text]
.error:
    call    print_string
    mov     edi, 1
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

; Return the next argument as an unsigned decimal or hexadecimal number.
number_argument:
    cmp     r12, r13
    je      .bad
    mov     rdi, [r12]
    add     r12, 8
    mov     r8d, 10
    cmp     byte [rdi], '0'
    jne     .start
    mov     al, [rdi + 1]
    or      al, 0x20
    cmp     al, 'x'
    jne     .start
    add     rdi, 2
    mov     r8d, 16
.start:
    xor     eax, eax
    cmp     byte [rdi], 0
    je      .bad
.digit:
    movzx   ecx, byte [rdi]
    sub     ecx, '0'
    cmp     ecx, 9
    jbe     .accumulate
    movzx   ecx, byte [rdi]
    or      ecx, 0x20
    sub     ecx, 'a'
    cmp     ecx, 5
    ja      .bad
    add     ecx, 10
    cmp     ecx, r8d
    jae     .bad
.accumulate:
    mul     r8
    test    rdx, rdx
    jnz     .bad
    add     rax, rcx
    jc      .bad
    inc     rdi
    cmp     byte [rdi], 0
    jne     .digit
    clc
    ret
.bad:
    stc
    ret

; rdi = row buffer, rsi = bytes, edx = count, rcx = offset.
format_row:
    mov     r8, rdi
    lea     r9, [rel digits]
    mov     r10d, edx
    mov     r11d, 16
.offset_digit:
    rol     rcx, 4
    mov     eax, ecx
    and     eax, 15
    mov     al, [r9 + rax]
    stosb
    dec     r11d
    jnz     .offset_digit
    mov     ax, '  '
    stosw
.byte:
    mov     ax, '  '
    cmp     r11d, r10d
    jae     .hex
    movzx   edx, byte [rsi + r11]
    mov     eax, edx
    shr     eax, 4
    and     edx, 15
    mov     al, [r9 + rax]
    movzx   edx, byte [r9 + rdx]
    shl     edx, 8
    or      eax, edx
.hex:
    stosw
    inc     r11d
    cmp     r11d, ROW_BYTES
    je      .column
    test    r11b, 1
    jnz     .byte
    mov     al, ' '
    stosb
    jmp     .byte
.column:
    mov     ax, '  '
    stosw
    mov     al, '|'
    stosb
    mov     ecx, r10d
.ascii:
    lodsb
    movzx   edx, al
    sub     edx, 0x20
    cmp     edx, 0x7e - 0x20
    jbe     .emit
    mov     al, '.'
.emit:
    stosb
    loop    .ascii
    mov     ax, 0x0a7c                 ; Closing pipe and newline.
    stosw
    mov     rax, rdi
    sub     rax, r8
    ret

; Return ZF on a match. Preserve the argument pointer.
equal:
    mov     rdx, rdi
.next:
    lodsb
    cmp     al, [rdx]
    jne     .done
    inc     rdx
    test    al, al
    jnz     .next
.done:
    ret

string_length:
    mov     rdx, rdi
    xor     eax, eax
    mov     rcx, -1
    repne   scasb
    lea     rax, [rdi - 1]
    sub     rax, rdx
    ret

print_string:
    push    rdi
    call    string_length
    pop     rdi
    mov     rsi, rax
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    ret

digits:        db "0123456789abcdef"
help_option:   db "--help", 0
end_option:    db "--", 0
offset_option: db "-s", 0
length_option: db "-n", 0
help_text:
    db "Usage: hexdump [-s OFFSET] [-n LENGTH] [--] [PATH|-]", 10
    db "Show 256 bytes by default. Use decimal or 0x hexadecimal numbers.", 10
    db "Example: /ram/hexdump -s 0x100 -n 32 /ext/file.bin", 10, 0
usage_text:    db "Usage: hexdump [-s OFFSET] [-n LENGTH] [--] [PATH|-]", 10, 0
length_text:   db "Length must be a number from 1 to 4096.", 10, 0
offset_text:   db "Offset must be an unsigned 64-bit number.", 10, 0
eof_text:      db "Offset is past the end of the file.", 10, 0
open_text:     db "Could not open the file for reading.", 10, 0
read_text:     db "Could not read the file.", 10, 0
write_text:    db "Could not write the dump to the console.", 10, 0
