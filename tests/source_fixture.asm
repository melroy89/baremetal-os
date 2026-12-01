bits 64
default rel

%include "os_constants.inc"

global __wrap_ext_read_at, __wrap_console_write_cstr, __wrap_console_cancel_end
extern __real_ext_read_at, __real_console_write_cstr, __real_console_cancel_end
extern str_eq

section .text

; The file beginning with this marker fails after its first successful read.
__wrap_ext_read_at:
    test    rsi, rsi
    jz      .first
    cmp     byte [rel fail_read], 0
    je      __real_ext_read_at
    mov     byte [rel fail_read], 0
    lea     rax, [rel read_error]
    ret
.first:
    cmp     edx, 512
    jne     __real_ext_read_at
    push    rbx
    mov     rbx, rdi
    call    __real_ext_read_at
    test    rax, rax
    jnz     .done
    mov     rdx, '# fault!'
    cmp     [rbx], rdx
    sete    byte [rel fail_read]
.done:
    pop     rbx
    ret

; Synchronize on the nested diagnostic or the first command in the
; between-lines fixture, then let the host queue Ctrl+C over serial.
__wrap_console_write_cstr:
    push    rdi
    lea     rsi, [rel nested_message]
    call    str_eq
    test    eax, eax
    jz      .between
    mov     byte [rel cancel_gate], 1
    jmp     .print
.between:
    mov     rdi, [rsp]
    lea     rsi, [rel between_message]
    call    str_eq
    test    eax, eax
    jz      .print
    mov     byte [rel cancel_gate], 2
.print:
    pop     rdi
    jmp     __real_console_write_cstr

__wrap_console_cancel_end:
    movzx   eax, byte [rel cancel_gate]
    test    eax, eax
    jz      __real_console_cancel_end
    mov     byte [rel cancel_gate], 0
    cmp     eax, 2
    je      .after_cleanup
    sub     rsp, 8
    call    wait_for_ctrl_c
    add     rsp, 8
    jmp     __real_console_cancel_end
.after_cleanup:
    push    rbx
    call    __real_console_cancel_end
    mov     rbx, rax
    call    wait_for_ctrl_c
    mov     rax, rbx
    pop     rbx
    ret

wait_for_ctrl_c:
    sub     rsp, 8
    lea     rdi, [rel gate_message]
    call    __real_console_write_cstr
    add     rsp, 8
    mov     dx, COM1_LSR
.wait:
    in      al, dx
    test    al, 1
    jz      .wait
    ret

section .rodata
read_error:      db "Test ext2 read failure.", 10, 0
nested_message:  db "source: nested calls are not supported.", 10, 0
between_message: db "/ext", 0
gate_message:    db "Test source awaiting Ctrl+C.", 10, 0

section .bss
fail_read:   resb 1
cancel_gate: resb 1
