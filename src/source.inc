%include "user_abi.inc"

%define SOURCE_MAX_BYTES (16 * 1024)

extern acpi_power_poll, console_cancel_begin, console_cancel_check
extern jobs_checkpoint, jobs_drain_io_interruptible, copy_operand
extern user_file_open_at, user_file_read, user_file_close

section .text

; The interactive dispatcher keeps its existing I/O wait. Sourced commands
; can stop before invoking a handler if an interrupt arrived during the wait.
shell_drain_io:
    cmp     byte [rel source_active], 0
    je      jobs_drain_io
    sub     rsp, 8
    call    jobs_drain_io_interruptible
    add     rsp, 8
    test    rax, rax
    jnz     .done
    jmp     source_check_events
.done:
    ret

source_check_events:
    sub     rsp, 8
    call    acpi_power_poll
    add     rsp, 8
    test    eax, eax
    jnz     .done
    jmp     console_cancel_check
.done:
    ret

command_source:
    cmp     byte [rel source_active], 0
    jne     .nested
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    call    copy_operand
    jc      .usage
    cmp     byte [rsi], 0
    jne     .usage

    mov     r12, rdi
    mov     byte [rel source_active], 1
    xor     ebx, ebx                    ; Owns the foreground VFS reader.
    xor     r14d, r14d                  ; Diagnostic line number, or zero.
    xor     r15d, r15d                  ; Diagnostic message, or zero.
    call    console_cancel_begin
    test    rax, rax
    jnz     .finish
    call    shell_drain_io
    test    rax, rax
    jnz     .finish
    mov     rdi, r12
    xor     esi, esi
    call    user_file_open_at
    test    rax, rax
    js      .open_error

    mov     ebx, 1
    lea     r12, [rel source_file]
    mov     r13, r12                    ; End of data loaded so far.
.read:
    call    source_check_events
    test    rax, rax
    jnz     .finish
    mov     rdi, r13
    lea     rsi, [r12 + SOURCE_MAX_BYTES + 1]
    sub     rsi, r13
    mov     eax, USER_READ_MAX
    cmp     esi, eax
    cmova   esi, eax
    call    user_file_read
    test    rax, rax
    js      .read_error
    jz      .loaded
    add     r13, rax
    lea     rax, [r12 + SOURCE_MAX_BYTES]
    cmp     r13, rax
    jbe     .read
    lea     r15, [rel source_too_large]
    jmp     .finish

.loaded:
    call    user_file_close
    xor     ebx, ebx
    mov     r14d, 1
.validate:
    call    source_check_events
    test    rax, rax
    jnz     .finish
    cmp     r12, r13
    je      .validated
    mov     rdi, r12
    mov     rsi, r13
    call    source_scan_line
    test    rcx, rcx
    jnz     .invalid_line
    mov     r12, rax
    inc     r14d
    jmp     .validate

.validated:
    xor     r14d, r14d
    lea     r12, [rel source_file]
.next_line:
    cmp     r12, r13
    je      .finish
    mov     rdi, r12
    mov     rsi, r13
    call    source_scan_line
    mov     rsi, r12
    mov     r12, rax
    mov     rcx, rdx
.indent:
    test    rcx, rcx
    jz      .next_line
    cmp     byte [rsi], '#'
    je      .next_line
    cmp     byte [rsi], ' '
    je      .skip_indent
    cmp     byte [rsi], 9
    jne     .copy_line
.skip_indent:
    inc     rsi
    dec     rcx
    jmp     .indent
.copy_line:
    mov     r15, rcx
    lea     rdi, [rel source_line]
    rep     movsb
    mov     byte [rdi], 0
    call    console_cancel_begin
    test    rax, rax
    jnz     .check_interrupted
    call    source_check_events
    test    rax, rax
    jnz     .check_interrupted
    lea     rdi, [rel source_line]
    mov     rsi, r15
    xor     r15d, r15d
    call    shell_dispatch_line
    test    rax, rax
    jnz     .interrupted
    call    acpi_power_poll
    test    eax, eax
    jnz     .finish
    call    jobs_checkpoint
    jmp     .next_line

.check_interrupted:
    xor     r15d, r15d                  ; Only a length was saved here.
    jmp     .finish
.interrupted:
    lea     r15, [rel source_interrupted]
    jmp     .finish
.open_error:
    lea     r15, [rel source_open_error]
    jmp     .finish
.read_error:
    xor     ebx, ebx                    ; A negative read releases the reader.
    lea     r15, [rel source_read_error]
    jmp     .finish
.invalid_line:
    mov     r15, rcx
.finish:
    test    ebx, ebx
    jz      .cancel_end
    call    user_file_close
.cancel_end:
    call    console_cancel_end
    test    rax, rax
    jz      .power
    xor     r14d, r14d
    lea     r15, [rel source_interrupted]
.power:
    call    acpi_power_poll
    mov     byte [rel source_active], 0
    test    eax, eax
    jnz     .return                     ; The top-level loop owns shutdown.
    test    r15, r15
    jz      .return
    test    r14d, r14d
    jz      .message
    lea     rdi, [rel source_line_error]
    call    console_write_cstr
    mov     edi, r14d
    call    write_u64
    lea     rdi, [rel source_separator]
    call    console_write_cstr
.message:
    mov     rdi, r15
    call    console_write_cstr
.return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
.usage:
    lea     rdi, [rel source_usage]
    call    console_write_cstr
    jmp     .return
.nested:
    lea     rdi, [rel source_nested]
    jmp     console_write_cstr

; rdi = start, rsi = file end. Return next line in rax, length in rdx,
; and an error string or zero in rcx. Shared by preflight and execution.
source_scan_line:
    mov     rax, rdi
    xor     edx, edx
    xor     ecx, ecx
.scan:
    cmp     rax, rsi
    je      .done
    mov     r8b, [rax]
    inc     rax
    test    r8b, r8b
    jz      .nul
    cmp     r8b, 10
    je      .done
    cmp     r8b, 13
    je      .cr
    inc     edx
    cmp     edx, LINE_BUF_SIZE - 1
    jbe     .scan
    lea     rcx, [rel source_long_line]
.done:
    ret
.cr:
    cmp     rax, rsi
    je      .bare_cr
    cmp     byte [rax], 10
    jne     .bare_cr
    inc     rax
    ret
.bare_cr:
    lea     rcx, [rel source_bare_cr]
    ret
.nul:
    lea     rcx, [rel source_nul]
    ret

section .rodata
source_usage:       db "Usage: source PATH", 10, 0
source_nested:      db "source: nested calls are not supported.", 10, 0
source_open_error:  db "source: cannot open file.", 10, 0
source_read_error:  db "source: cannot read file.", 10, 0
source_too_large:   db "source: file exceeds 16 KiB.", 10, 0
source_interrupted: db "source: interrupted.", 10, 0
source_line_error:  db "source: line ", 0
source_separator:   db ": ", 0
source_long_line:   db "line exceeds 1023 bytes.", 10, 0
source_bare_cr:     db "bare CR.", 10, 0
source_nul:         db "embedded NUL.", 10, 0

section .bss
source_active: resb 1
source_file:   resb SOURCE_MAX_BYTES + 1
source_line:   resb LINE_BUF_SIZE

section .text
