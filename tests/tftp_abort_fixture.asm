; In the abort fixture, hold the initial ACK or final DATA until ERROR has
; arrived. Return an empty poll first so the pair starts a new IP RX batch.
bits 64
default rel

%define FRAME_MAX 1514
%define UDP_PORTS 34
%define TFTP_HEADER 42
%define FIRST_HELD 1
%define ERROR_QUEUED 2

extern __real_net_rx_poll
global __wrap_net_rx_poll

section .text
__wrap_net_rx_poll:
    push    rbx
    mov     rbx, rdi
    cmp     byte [rel pair_state], ERROR_QUEUED
    je      .deliver_error
    cmp     byte [rel pair_state], FIRST_HELD
    je      .wait_for_error
    call    __real_net_rx_poll
    test    rax, rax
    jnz     .done
    cmp     edx, TFTP_HEADER + 4
    jb      .done
    cmp     word [rbx + 12], 0x0008   ; Ethernet IPv4
    jne     .done
    cmp     byte [rbx + 14], 0x45     ; IPv4 without options
    jne     .done
    cmp     byte [rbx + 23], 17
    jne     .done
    cmp     word [rbx + 38], 0x0C00   ; UDP length for ACK 0
    jne     .test_data
    cmp     dword [rbx + TFTP_HEADER], 0x00000400
    je      .hold_first
    jmp     .done
.test_data:
    cmp     word [rbx + 38], 0x0D00   ; UDP length for one-byte DATA 1
    jne     .done
    cmp     edx, TFTP_HEADER + 5
    jb      .done
    cmp     dword [rbx + TFTP_HEADER], 0x01000300
    jne     .done
    cmp     byte [rbx + TFTP_HEADER + 4], 'x'
    jne     .done
.hold_first:
    mov     [rel first_size], edx
    mov     byte [rel pair_state], FIRST_HELD
    lea     rdi, [rel first_frame]
    mov     rsi, rbx
    mov     ecx, edx
    rep     movsb
    jmp     .empty
.wait_for_error:
    lea     rdi, [rel error_frame]
    mov     esi, FRAME_MAX
    call    __real_net_rx_poll
    test    rax, rax
    jnz     .done
    cmp     edx, TFTP_HEADER + 5
    jb      .empty
    cmp     word [rel error_frame + 12], 0x0008
    jne     .empty
    cmp     byte [rel error_frame + 14], 0x45
    jne     .empty
    cmp     byte [rel error_frame + 23], 17
    jne     .empty
    mov     eax, [rel first_frame + UDP_PORTS]
    cmp     eax, [rel error_frame + UDP_PORTS]
    jne     .empty
    cmp     word [rel error_frame + TFTP_HEADER], 0x0500
    jne     .empty
    mov     [rel error_size], edx
    mov     byte [rel pair_state], ERROR_QUEUED
    lea     rsi, [rel first_frame]
    mov     edx, [rel first_size]
    jmp     .copy
.deliver_error:
    mov     byte [rel pair_state], 0
    lea     rsi, [rel error_frame]
    mov     edx, [rel error_size]
.copy:
    mov     rdi, rbx
    mov     ecx, edx
    rep     movsb
    xor     eax, eax
    jmp     .done
.empty:
    xor     eax, eax
    xor     edx, edx
.done:
    pop     rbx
    ret

section .bss
alignb 4
first_size:  resd 1
error_size:  resd 1
pair_state:  resb 1
first_frame: resb FRAME_MAX
error_frame: resb FRAME_MAX
