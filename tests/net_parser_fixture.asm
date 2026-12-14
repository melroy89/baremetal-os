; Assemble the production parser unchanged with a host-side Ethernet stub.
%include "ip.asm"

section .text
global parser_icmp, parser_dhcp

parser_icmp:
    mov     byte [rel ip_mode], MODE_STATIC
    mov     dword [rel ip_address], 0x0302010A ; 10.1.2.3 in wire order.
    jmp     ip_frame

; rdi/rsi = frame/length, edx = 0 for an offer, or the selected server IP
; for an ACK. Return the accepted candidate's IPv4 address, or zero.
parser_dhcp:
    push    rbx
    mov     byte [rel ip_mode], MODE_DHCP
    mov     dword [rel ip_address], 0
    mov     dword [rel dhcp_xid], 0x78563412
    mov     byte [rel dhcp_state], DHCP_SELECT
    mov     ebx, DHCP_REQUEST
    test    edx, edx
    jz      .receive
    mov     [rel dhcp_candidate + dhcp_options.server], edx
    mov     byte [rel dhcp_state], DHCP_REQUEST
    mov     ebx, DHCP_PROBE
.receive:
    call    ip_frame
    xor     eax, eax
    cmp     [rel dhcp_state], bl
    jne     .done
    mov     eax, [rel dhcp_candidate + dhcp_options.address]
.done:
    pop     rbx
    ret

section .note.GNU-stack noalloc noexec nowrite progbits
