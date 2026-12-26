; The foreground reader owns the devices and the decoded input queue.
%define INPUT_QUEUE_SIZE 4096
%define CANCEL_OPEN 1

section .text
global console_cancel_begin, console_cancel_check, console_cancel_commit
global console_cancel_pending, console_cancel_end
global console_cancel_suspend, console_cancel_restore
global interrupted_text, interrupted_line

console_device_key:
%if CONFIG_AZERTY
    cmp     dword [rel fr_pending], 0
    jne     fr_next_byte               ; Keep each UTF-8 sequence together.
%endif
    call    serial_try_getc
    cmp     eax, -1
%if CONFIG_SERIAL_ONLY
    jne     serial_key
%else
    je      ps2_try_getc
    call    serial_key
    cmp     eax, -1
    je      ps2_try_getc
%endif
    ret

; Reboot input is latched so I/O can finish its rollback/commit before shutdown.
console_reboot_key:
    cmp     eax, 18
    jne     .done
    mov     byte [rel reboot_requested], 1
    mov     byte [rel cancel_pending], 1
    mov     eax, 3                     ; Cancel the current operation safely.
.done:
    ret

console_next_key:
    mov     ecx, [rel input_read]
    cmp     ecx, [rel input_write]
    jne     .queued
    call    console_device_key
    jmp     console_reboot_key
.queued:
    lea     rdx, [rel input_events]
    movzx   eax, word [rdx + rcx * 2]
    inc     ecx
    and     ecx, INPUT_QUEUE_SIZE - 1
    mov     [rel input_read], ecx
    jmp     console_reboot_key

console_cancel_begin:
    mov     byte [rel cancel_state], CANCEL_OPEN
    jmp     console_cancel_check

; Suspend polling while the BSP serves an unrelated job. Leave the
; pending flag and device input for the active console operation.
console_cancel_suspend:
    movzx   eax, byte [rel cancel_state]
    mov     byte [rel cancel_state], 0
    ret

console_cancel_restore:
    mov     [rel cancel_state], dil
    ret

; Check and then defer cancellation for an update that must finish.
console_cancel_commit:
    call    console_cancel_check
    test    rax, rax
    jnz     .done
    cmp     byte [rel cancel_state], 0
    je      .done
    mov     byte [rel cancel_state], CANCEL_DEFERRED
.done:
    ret

; Safe to call while registers hold a read or write's arguments.
; Only rax and flags change. Return an error string or zero.
console_cancel_check:
    cmp     byte [rel cancel_state], CANCEL_DEFERRED
    je      .console
    cmp     byte [rel jobs_io_running], 0
    je      .console
    call    jobs_disk_cancelled
    test    eax, eax
    jz      .console
    lea     rax, [rel interrupted_text]
    ret
.console:
    call    console_cancel_pending
    cmp     byte [rel cancel_state], CANCEL_DEFERRED
    jne     .done
    xor     eax, eax
.done:
    ret

; Also expose the pending interrupt to a writer at its own rollback point.
console_cancel_pending:
    xor     eax, eax
    cmp     byte [rel cancel_state], 0
    je      .inactive
    push    rbx
    push    rcx
    push    rdx
    mov     ebx, 32
.next:
%if !CONFIG_SERIAL_ONLY
    ; Give a keyboard interrupt a chance even during serial typeahead.
    call    ps2_try_getc
    cmp     eax, -1
    jne     .key
%endif
    call    serial_try_getc
    cmp     eax, -1
    je      .check_devices
    call    serial_key
    cmp     eax, -1
    je      .check_devices
.key:
    call    console_reboot_key
    cmp     byte [rel reboot_requested], 0
    jne     .interrupt
    cmp     byte [rel terminal_active], 0
    je      .shell_interrupt
    cmp     eax, KEY_TERMINAL_BREAK
    jne     .queue
    ; Keys buffered before the break belong to the terminal app. Continue
    ; polling after it so subsequent shell input keeps its ordering.
    mov     ecx, [rel input_write]
    mov     [rel input_read], ecx
    mov     byte [rel serial_escape], 0
    jmp     .interrupt
.shell_interrupt:
    cmp     eax, 3
    je      .interrupt
.queue:
    mov     ecx, [rel input_write]
    lea     edx, [rcx + 1]
    and     edx, INPUT_QUEUE_SIZE - 1
    ; Preserve queued keys. Discard excess ordinary input so either device
    ; can still deliver an interrupt behind it.
    cmp     edx, [rel input_read]
    je      .advance
    lea     rdx, [rel input_events]
    mov     [rdx + rcx * 2], ax
    inc     ecx
    and     ecx, INPUT_QUEUE_SIZE - 1
    mov     [rel input_write], ecx
    jmp     .advance
.interrupt:
    mov     byte [rel cancel_pending], 1
    jmp     .advance
.check_devices:
    mov     dx, COM1_LSR
    in      al, dx
    cmp     al, 0xFF
    je      .check_keyboard
    test    al, 1
    jnz     .advance
.check_keyboard:
%if CONFIG_SERIAL_ONLY
    jmp     .result
%else
    in      al, PS2_STATUS
    cmp     al, 0xFF
    je      .result
    test    al, 1
    jz      .result
%endif
.advance:
    dec     ebx
    jnz     .next
.result:
    xor     eax, eax
    cmp     byte [rel cancel_pending], 0
    lea     rdx, [rel interrupted_text]
    cmovne  rax, rdx
    pop     rdx
    pop     rcx
    pop     rbx
.inactive:
    ret

console_cancel_end:
    call    console_cancel_pending
    mov     byte [rel cancel_pending], 0
    mov     byte [rel cancel_state], 0
    ret

section .rodata
interrupted_text: db 10
interrupted_line: db "Interrupted.", 10, 0

section .bss
alignb 4
input_read: resd 1
input_write: resd 1
input_events: resw INPUT_QUEUE_SIZE
cancel_state: resb 1
cancel_pending: resb 1
