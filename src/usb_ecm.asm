; One CDC-ECM Ethernet adapter at boot. Descriptor parsing adapted from
; llm.asm shared/net/drivers/usb_ecm.asm (MIT).
bits 64
default rel
%include "xhci.inc"
%define DESCSZ 1024
%define BUFSZ 2048

global ecm_probe, ecm_start, ecm_complete, ecm_room
global ecm_init, ecm_link, ecm_shutdown, ecm_rx_poll
global ecm_rx_boundary, ecm_rx_recycle, ecm_tx_submit, ecm_tx_complete
extern xhci_control, xhci_configure, xhci_bulk_submit, xhci_poll, xhci_recover
extern net_mac, tx_busy, tx_error, rx_capacity

section .text
; ---------------------------------------------------------------------------
; scan_cfg: rsi = configuration descriptor, ecx = its length. Looks for an ECM
; function: first its communications interface, whose Union descriptor names the
; data interface that belongs to it (the next interface number if it has none),
; then that interface's setting with the bulk endpoints. A composite device can
; have other CDC functions, with data interfaces of their own.
; -> eax 1 and fills c_* (cfgval, iface numbers, alt, endpoints, MAC string index),
; 0 if this configuration has none.
; ---------------------------------------------------------------------------
scan_cfg:
    cmp     ecx, 9
    jb      .no
    cmp     word [rsi], 0x0209
    jne     .no
    movzx   eax, word [rsi + 2]
    cmp     eax, ecx
    jne     .no
    cmp     byte [rsi + 5], 0
    je      .no
    lea     r9, [rsi + rcx]
    mov     r11, rsi
    mov     dword [rel c_have_comm], 0
    mov     dword [rel c_in], 0
    mov     dword [rel c_out], 0
    mov     dword [rel c_mac], 0
    ; ---- pass 1: the communications interface and its class descriptors ----
.l: lea     rax, [rsi + 2]
    cmp     rax, r9
    ja      .p2
    movzx   eax, byte [rsi]             ; bLength: the whole descriptor must be inside
    cmp     eax, 2
    jb      .no
    lea     rdx, [rsi + rax]
    cmp     rdx, r9
    ja      .no
    movzx   edx, byte [rsi + 1]
    cmp     edx, 2                      ; configuration
    jne     .t4
    cmp     eax, 9
    jb      .next
    movzx   ecx, byte [rsi + 5]
    mov     [rel c_cfgval], ecx
    jmp     .next
.t4:
    cmp     edx, 4                      ; interface
    jne     .t24
    cmp     dword [rel c_have_comm], 0
    jne     .p2                         ; the ECM interface's descriptors end here
    cmp     eax, 9
    jb      .next
    cmp     word [rsi + 5], 0x0602      ; class 2, subclass 6: ECM
    jne     .next
    mov     dword [rel c_have_comm], 1
    movzx   ecx, byte [rsi + 2]
    mov     [rel c_comm_if], ecx
    inc     ecx
    mov     [rel c_data_if], ecx        ; until a Union descriptor says otherwise
    jmp     .next
.t24:
    cmp     edx, 0x24                   ; class-specific interface descriptor
    jne     .next
    cmp     dword [rel c_have_comm], 0
    je      .next
    cmp     eax, 4
    jb      .next
    cmp     byte [rsi + 2], 0x0F        ; Ethernet Networking functional descriptor
    jne     .union
    movzx   ecx, byte [rsi + 3]         ; iMACAddress
    mov     [rel c_mac], ecx
    jmp     .next
.union:
    cmp     byte [rsi + 2], 0x06        ; Union functional descriptor
    jne     .next
    cmp     eax, 5
    jb      .next
    movzx   ecx, byte [rsi + 3]         ; bControlInterface
    cmp     ecx, [rel c_comm_if]
    jne     .next
    movzx   ecx, byte [rsi + 4]         ; bSubordinateInterface0
    mov     [rel c_data_if], ecx
.next:
    movzx   eax, byte [rsi]
    add     rsi, rax
    jmp     .l
    ; ---- pass 2: the first setting of that data interface with both endpoints ----
.p2:
    cmp     dword [rel c_have_comm], 0
    je      .no
    mov     rsi, r11
    xor     r10d, r10d                  ; 1 while inside a setting of the data interface
.dl:
    lea     rax, [rsi + 2]
    cmp     rax, r9
    ja      .end
    movzx   eax, byte [rsi]
    cmp     eax, 2
    jb      .no
    lea     rdx, [rsi + rax]
    cmp     rdx, r9
    ja      .no
    movzx   edx, byte [rsi + 1]
    cmp     edx, 4
    jne     .t5
    cmp     dword [rel c_in], 0         ; did the setting that ends here have both?
    je      .new
    cmp     dword [rel c_out], 0
    jne     .yes
.new:
    xor     r10d, r10d
    mov     dword [rel c_in], 0
    mov     dword [rel c_out], 0
    cmp     eax, 9
    jb      .dnext
    cmp     byte [rsi + 5], 0x0A        ; CDC Data
    jne     .dnext
    movzx   ecx, byte [rsi + 2]
    cmp     ecx, [rel c_data_if]
    jne     .dnext
    mov     r10d, 1
    movzx   ecx, byte [rsi + 3]
    mov     [rel c_alt], ecx
    jmp     .dnext
.t5:
    cmp     edx, 5                      ; endpoint
    jne     .dnext
    test    r10d, r10d
    jz      .dnext
    cmp     eax, 7
    jb      .dnext
    movzx   ecx, byte [rsi + 3]
    and     ecx, 3
    cmp     ecx, 2                      ; bulk
    jne     .dnext
    movzx   ecx, byte [rsi + 2]
    test    ecx, 0x70
    jnz     .no
    test    ecx, 15                     ; 0 is the control endpoint
    jz      .dnext
    movzx   edx, word [rsi + 4]
    cmp     edx, 8
    jb      .no
    cmp     edx, 1024
    ja      .no
    lea     eax, [rdx - 1]
    test    edx, eax                    ; Bulk packet sizes are powers of two.
    jnz     .no
    test    cl, 0x80
    jz      .bo
    mov     [rel c_in], ecx
    mov     [rel c_in_mps], edx
    jmp     .dnext
.bo:
    mov     [rel c_out], ecx
    mov     [rel c_out_mps], edx
.dnext:
    movzx   eax, byte [rsi]
    add     rsi, rax
    jmp     .dl
.end:
    cmp     dword [rel c_in], 0
    je      .no
    cmp     dword [rel c_out], 0
    je      .no
.yes:
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret

; ---------------------------------------------------------------------------
; ecm_probe: rdi = dev -> 0 claimed, 1 not ECM, -1 set-up failed
ecm_probe:
    push    r12
    push    r13
    push    r14
    cmp     qword [rel device], 0
    jne     .no
    mov     r14, rdi
    mov     ecx, edx
    call    scan_cfg
    test    eax, eax
    jnz     .found

    ; Some adapters expose a vendor protocol or RNDIS first. Check up to
    ; three more configurations, using the returned byte count every time.
    mov     rsi, 0x0012000001000680
    mov     ecx, 18
    call    descriptor
    test    eax, eax
    jnz     .fail
    cmp     edx, 18
    jb      .fail
    movzx   r12d, byte [rel desc_buf + 17]
    mov     r13d, 1
.more:
    cmp     r13d, r12d
    jae     .no
    cmp     r13d, 4
    jae     .no
    mov     esi, r13d
    shl     esi, 16
    or      esi, 0x02000680
    mov     ecx, DESCSZ
    mov     rax, DESCSZ << 48
    or      rsi, rax
    call    descriptor
    test    eax, eax
    jnz     .fail
    cmp     edx, 9
    jb      .fail
    lea     rsi, [rel desc_buf]
    cmp     word [rsi], 0x0209
    jne     .fail
    movzx   ecx, word [rsi + 2]
    cmp     ecx, edx
    ja      .next
    call    scan_cfg
    test    eax, eax
    jnz     .found
.next:
    inc     r13d
    jmp     .more
.no:
    mov     eax, 1
    jmp     .out
.found:
    ; The controller indexes endpoints by 2 * number + direction.
    lea     rsi, [rel endpoints]
    mov     eax, [rel c_in]
    and     eax, 15
    lea     eax, [rax*2 + 1]
    mov     [rsi + XHCI_EPT_DCI], eax
    mov     eax, [rel c_in_mps]
    mov     [rsi + XHCI_EPT_MPS], eax
    mov     dword [rsi + XHCI_EPT_INTV], XHCI_BULK
    mov     eax, [rel c_out]
    shl     eax, 1
    mov     [rsi + XHCI_EPT_SIZE + XHCI_EPT_DCI], eax
    mov     eax, [rel c_out_mps]
    mov     [rsi + XHCI_EPT_SIZE + XHCI_EPT_MPS], eax
    mov     dword [rsi + XHCI_EPT_SIZE + XHCI_EPT_INTV], XHCI_BULK
    mov     rdi, r14
    mov     edx, 2
    mov     ecx, [rel c_cfgval]
    call    xhci_configure
    test    eax, eax
    jnz     .fail
    cmp     dword [rel c_alt], 0
    je      .filter
    ; SET_INTERFACE(data interface, alternate setting with the endpoints)
    mov     rdi, r14
    mov     rsi, 0x01 | (0x0B << 8)
    mov     eax, [rel c_alt]
    shl     rax, 16
    or      rsi, rax
    mov     eax, [rel c_data_if]
    shl     rax, 32
    or      rsi, rax
    xor     edx, edx
    xor     ecx, ecx
    xor     r8d, r8d
    call    xhci_control
    test    eax, eax
    jnz     .fail
.filter:
    call    read_mac
    test    eax, eax
    jnz     .fail
    mov     esi, 0x000c4321             ; SET_ETHERNET_PACKET_FILTER (directed, broadcast)
    mov     eax, [rel c_comm_if]
    shl     rax, 32
    or      rsi, rax
    xor     ecx, ecx
    call    descriptor
    test    eax, eax
    jnz     .fail
    mov     [rel device], r14
    xor     eax, eax
    jmp     .out
.fail:
    mov     eax, -1
.out:
    pop     r14
    pop     r13
    pop     r12
    ret

descriptor:
    mov     rdi, r14
    lea     rdx, [rel desc_buf]
    xor     r8d, r8d
    test    ecx, ecx
    setnz   r8b
    jmp     xhci_control

read_mac:
    mov     eax, [rel c_mac]
    test    eax, eax
    jz      .fail
    shl     eax, 16
    mov     rsi, 0x0040040903000680
    or      rsi, rax
    mov     ecx, 64
    call    descriptor
    test    eax, eax
    jnz     .fail
    cmp     edx, 26
    jb      .fail
    lea     rsi, [rel desc_buf]
    cmp     word [rsi], 0x031a
    jne     .fail
    lea     rdi, [rel mac_tmp]
    lea     rsi, [rsi + 2]
    xor     ecx, ecx
.b: movzx   eax, word [rsi + rcx*4]     ; high digit
    call    hexval
    js      .fail
    mov     edx, eax
    shl     edx, 4
    movzx   eax, word [rsi + rcx*4 + 2] ; low digit
    call    hexval
    js      .fail
    or      eax, edx
    mov     [rdi + rcx], al
    inc     ecx
    cmp     ecx, 6
    jb      .b
    test    byte [rdi], 1
    jnz     .fail
    mov     eax, [rdi]
    or      ax, [rdi + 4]
    test    eax, eax
    jz      .fail
    xor     eax, eax
    ret
.fail:
    mov     eax, -1
    ret

hexval:                                 ; eax = ASCII hex digit -> eax value, sign flag set if invalid
    cmp     eax, '0'
    jb      .bad
    cmp     eax, '9'
    jbe     .d
    or      eax, 0x20
    cmp     eax, 'a'
    jb      .bad
    cmp     eax, 'f'
    ja      .bad
    sub     eax, 'a' - 10
    test    eax, eax
    ret
.d: sub     eax, '0'
    test    eax, eax
    ret
.bad:
    mov     eax, -1
    test    eax, eax
    ret

; The controller scans at boot even if the kernel selects a PCI NIC.
; Only arm the receive pipe once the network stack actually selects us.
ecm_start:
    ret

ecm_room:
    mov     eax, 1
    ret

ecm_init:
    mov     rdi, [rel device]
    mov     eax, 1
    test    rdi, rdi
    jz      .out
    mov     eax, [rel mac_tmp]
    mov     [rel net_mac], eax
    mov     ax, [rel mac_tmp + 4]
    mov     [rel net_mac + 4], ax
    mov     byte [rel active], 1
    sub     rsp, 8
    call    arm_rx
    add     rsp, 8
    xor     eax, eax
.out:
    ret

ecm_shutdown:
    mov     byte [rel active], 0
    ret

ecm_link:
    movzx   eax, byte [rel active]
    ret

arm_rx:
    mov     rdi, [rel device]
    xor     esi, esi
    lea     rdx, [rel rx_buf]
    mov     ecx, BUFSZ
    jmp     xhci_bulk_submit

; One buffer per direction. Leave IN idle while an unread frame is held.
; Keep OUT owned until the final short packet completes.
ecm_complete:
    cmp     byte [rel active], 0
    je      .out
    test    esi, esi
    jnz     .tx
    cmp     edx, 1
    je      .received
    cmp     edx, 13
    jne     .recover
.received:
    cmp     ecx, 14
    jb      arm_rx
    cmp     ecx, 1514
    ja      arm_rx
    mov     [rel rx_length], ecx
.out:
    ret
.recover:
    cmp     edx, 6
    sete    dl
    movzx   edx, dl
    jmp     xhci_recover
.tx:
    cmp     edx, 1
    jne     .failed
    cmp     byte [rel tx_zlp], 0
    je      .sent
    mov     byte [rel tx_zlp], 0
    xor     ecx, ecx
    lea     rdx, [rel tx_buf]
    jmp     xhci_bulk_submit
.sent:
    mov     byte [rel tx_state], 0
    ret
.failed:
    ; Keep ownership of the failed transfer during one asynchronous
    ; reset. A repeated error takes the adapter offline until reboot.
    cmp     byte [rel tx_retry], 0
    jne     .offline
    mov     byte [rel tx_retry], 1
    jmp     .recover
.offline:
    mov     byte [rel tx_state], 2
    mov     byte [rel active], 0
    ret

ecm_rx_boundary:
    sub     rsp, 8
    call    xhci_poll
    add     rsp, 8
    xor     eax, eax
    cmp     dword [rel rx_length], 0
    setne   al
    ret

ecm_rx_recycle:
    test    edi, edi
    jz      .out
    mov     dword [rel rx_length], 0
    jmp     arm_rx
.out:
    ret

ecm_rx_poll:
    push    rdi
    push    rsi
    sub     rsp, 8
    call    xhci_poll
    add     rsp, 8
    pop     rsi
    pop     rdi
    mov     edx, [rel rx_length]
    xor     eax, eax
    test    edx, edx
    jz      .out
    push    rbx
    mov     ebx, edx
    cmp     rsi, rdx
    jb      .small
    lea     rsi, [rel rx_buf]
    mov     ecx, edx
    rep movsb
    xor     eax, eax
    jmp     .release
.small:
    lea     rax, [rel rx_capacity]
.release:
    push    rax
    sub     rsp, 8
    mov     edi, 1
    call    ecm_rx_recycle
    add     rsp, 8
    pop     rax
    mov     edx, ebx
    pop     rbx
.out:
    ret

ecm_tx_complete:
    sub     rsp, 8
    call    xhci_poll
    add     rsp, 8
    xor     eax, eax
    cmp     byte [rel tx_state], 0
    je      .out
    lea     rax, [rel tx_busy]
    cmp     byte [rel tx_state], 1
    je      .out
    lea     rax, [rel tx_error]
.out:
    ret

ecm_tx_submit:
    push    rbx
    push    rdi
    push    rsi
    call    ecm_tx_complete
    pop     rsi
    pop     rdi
    test    rax, rax
    jnz     .out
    mov     ebx, esi
    mov     ecx, esi
    mov     rsi, rdi
    lea     rdi, [rel tx_buf]
    rep movsb
    cmp     ebx, 60
    jae     .send
    mov     ecx, 60
    sub     ecx, ebx
    xor     eax, eax
    rep stosb
    mov     ebx, 60
.send:
    mov     eax, [rel c_out_mps]
    dec     eax
    test    eax, ebx
    setz    byte [rel tx_zlp]
    mov     byte [rel tx_retry], 0
    mov     byte [rel tx_state], 1
    mov     rdi, [rel device]
    mov     esi, 1
    lea     rdx, [rel tx_buf]
    mov     ecx, ebx
    call    xhci_bulk_submit
    mov     edx, ebx
    xor     eax, eax
.out:
    pop     rbx
    ret

section .bss
alignb BUFSZ
rx_buf:         resb BUFSZ
tx_buf:         resb BUFSZ
desc_buf:       resb DESCSZ
endpoints:      resb 2 * XHCI_EPT_SIZE
device:         resq 1
mac_tmp:        resb 8
rx_length:      resd 1
c_cfgval:       resd 1
c_comm_if:      resd 1
c_data_if:      resd 1
c_alt:          resd 1
c_in:           resd 1
c_out:          resd 1
c_in_mps:       resd 1
c_out_mps:      resd 1
c_mac:          resd 1
c_have_comm:    resd 1
active:         resb 1
tx_state:       resb 1
tx_zlp:         resb 1
tx_retry:       resb 1
