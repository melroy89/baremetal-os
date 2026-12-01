bits 64
default rel

%define REBOOT_POLL_LIMIT 16
%macro reboot_read_tsc 0
    mov     rax, [rel stamp]
    inc     dword [rel reads]
    add     [rel stamp], rsi
%endmacro
%include "reboot_wait.inc"

global _start
_start:
    ; Round up: 100000001 Hz requires 10000001 ticks, so the first sample
    ; after the start leaves the wait active at 10000000 ticks.
    mov     edi, 100000001
    mov     esi, 10000000
    call    reboot_wait
    cmp     dword [rel reads], 3
    jne     .fail

    ; Untrusted calibration goes straight to the iteration cap.
    mov     dword [rel reads], 0
    xor     edi, edi
    call    reboot_wait
    cmp     dword [rel reads], 0
    jne     .fail
    test    r8d, r8d
    jnz     .fail

    mov     edi, 100000000
    xor     esi, esi                   ; Frozen clock.
    call    reboot_wait
    cmp     dword [rel reads], REBOOT_POLL_LIMIT + 1
    jne     .fail
    test    r8d, r8d
    jnz     .fail

    mov     dword [rel reads], 0
    mov     rsi, -1                    ; Clock goes backwards.
    call    reboot_wait
    cmp     dword [rel reads], 2
    jne     .fail
    test    r8d, r8d
    jnz     .fail

    xor     edi, edi
    jmp     .exit
.fail:
    mov     edi, 1
.exit:
    mov     eax, 60
    syscall

section .data
stamp: dq 1000000
reads: dd 0
