; RTL8168H / RTL8111H polling C+ DMA via BAR2.
; Adapted from llm.asm #159 (MIT), with Bare Metal OS PCI and network interfaces.
%define RTL_PCI_ID        0x816810EC
%define RTL_IDR           0x00
%define RTL_TX_RING       0x20
%define RTL_CMD           0x37
%define RTL_TX_POLL       0x38
%define RTL_IMR           0x3C
%define RTL_ISR           0x3E
%define RTL_TCR           0x40
%define RTL_RCR           0x44
%define RTL_CFG9346       0x50
%define RTL_PHY_STATUS    0x6C
%define RTL_PHY_OCP       0xB8
%define RTL_MCU           0xD3
%define RTL_RX_MAX_SIZE   0xDA
%define RTL_CPLUS_CMD     0xE0
%define RTL_RX_RING       0xE4
%define RTL_EARLY_TX      0xEC
%define RTL_MISC          0xF0

%define RTL_RESET        0x10
%define RTL_RX_TX        0x0C
%define RTL_XID_MASK     0x7CF00000
%define RTL_XID_8168H    0x54100000
%define RTL_OWN          (1 << 31)
%define RTL_EOR          (1 << 30)
%define RTL_SINGLE      ((1 << 29) | (1 << 28))
%define RTL_RX_ERRORS   (0xF << 19)
%define RTL_RX_LEN_MASK  0x3FFF
%define RTL_FCS_BYTES    4

extern pci_memory_bar

section .text
rtl8168h_init:
    sub     rsp, 8
    mov     qword [rsp], 1             ; No matching controller yet.
    lea     rdi, [rel rtl8168h_probe]
    mov     rsi, rsp
    xor     edx, edx
    cmp     byte [rel net_boot_probe], 0
    sete    dl
    call    pci_driver_walk
    mov     rax, [rsp]
    add     rsp, 8
    ret

; PCI visitor. Save the first error and continue looking for a supported MAC.
rtl8168h_probe:
    xor     eax, eax
    cmp     esi, RTL_PCI_ID
    jne     .return
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12d, edi
    mov     r13, rdx
    mov     esi, PCI_CMD
    call    pci_config_read32
    movzx   r14d, ax
    mov     edx, r14d
    and     edx, ~6                    ; Size BAR with memory decoding and DMA off.
    call    .set_command
    mov     edi, r12d
    mov     esi, 2
    call    pci_memory_bar
    lea     r15, [rel rtl_bad_bar]
    test    rax, rax
    jz      .restore
    cmp     rdx, 0x100
    jb      .restore
    mov     rbx, rax
    mov     edx, r14d
    and     edx, ~4
    or      edx, 2 | (1 << 10)        ; Memory decode, mask INTx.
    call    .set_command
    mov     eax, [rbx + RTL_TCR]
    and     eax, RTL_XID_MASK
    cmp     eax, RTL_XID_8168H
    lea     r15, [rel rtl_bad_xid]
    jne     .restore

    mov     word [rbx + RTL_IMR], 0
    mov     byte [rbx + RTL_CMD], RTL_RESET
    call    timer_ns
    lea     r15, [rax + 100000000]
.reset_wait:
    test    byte [rbx + RTL_CMD], RTL_RESET
    jz      .reset_done
    pause
    call    timer_ns
    cmp     rax, r15
    jb      .reset_wait
    lea     r15, [rel rtl_reset_timeout]
    jmp     .disable
.reset_done:
    mov     word [rbx + RTL_IMR], 0
    mov     word [rbx + RTL_ISR], 0xFFFF
    mov     eax, [rbx + RTL_IDR]
    movzx   ecx, word [rbx + RTL_IDR + 4]
    lea     r15, [rel rtl_bad_mac]
    test    al, 1
    jnz     .disable
    or      ecx, eax
    jz      .disable

    ; Keep PHY tuning from firmware and restart standard copper negotiation.
    and     byte [rbx + RTL_MCU], ~0x80
    lea     r15, [rel rtl_phy_timeout]
    mov     edi, 4
    mov     esi, 0x01E1
    call    rtl8168h_phy_write
    test    eax, eax
    jz      .disable
    mov     edi, 9
    mov     esi, 0x0200
    call    rtl8168h_phy_write
    test    eax, eax
    jz      .disable
    xor     edi, edi
    mov     esi, 0x1200
    call    rtl8168h_phy_write
    test    eax, eax
    jz      .disable

    lea     rdi, [rel rtl_rx_ring]
    lea     rsi, [rel rtl_rx_buffers]
    mov     r8d, RTL_OWN | RX_BYTES
    call    rtl8168h_ring_init
    lea     rdi, [rel rtl_tx_ring]
    lea     rsi, [rel rtl_tx_buffers]
    xor     r8d, r8d
    call    rtl8168h_ring_init

    mov     eax, [rbx + RTL_IDR]
    mov     [rel nic_mac], eax
    mov     ax, [rbx + RTL_IDR + 4]
    mov     [rel nic_mac + 4], ax
    mov     byte [rbx + RTL_CFG9346], 0xC0
    mov     word [rbx + RTL_CPLUS_CMD], 0x0080
    lea     rax, [rel rtl_rx_ring]
    mov     dword [rbx + RTL_RX_RING + 4], 0
    mov     [rbx + RTL_RX_RING], eax
    lea     rax, [rel rtl_tx_ring]
    mov     dword [rbx + RTL_TX_RING + 4], 0
    mov     [rbx + RTL_TX_RING], eax
    mov     word [rbx + RTL_RX_MAX_SIZE], FRAME_HDR + PAYLOAD_MAX + RTL_FCS_BYTES
    mov     byte [rbx + RTL_EARLY_TX], 0x27
    mov     byte [rbx + RTL_CFG9346], 0
    mov     dword [rbx + RTL_TCR], (3 << 24) | (7 << 8) | (1 << 7)
    mov     dword [rbx + RTL_RCR], (1 << 15) | (1 << 11) | (7 << 8) | 0x0A
    and     dword [rbx + RTL_MISC], ~(1 << 19)

    mfence
    mov     edx, r14d
    or      edx, 6 | (1 << 10)
    call    .set_command
    mov     byte [rbx + RTL_CMD], RTL_RX_TX
    mov     [rel rtl_mmio], rbx
    mov     [rel nic_bdf], r12d
    mov     qword [r13], 0
    mov     eax, 1
    jmp     .done

.restore:
    mov     edx, r14d                  ; No device registers changed.
    jmp     .report
.disable:
    mov     edx, r14d
    and     edx, ~4                    ; A failed device must stay off the bus.
.report:
    call    .set_command
    cmp     qword [r13], 1
    jne     .keep_error
    mov     [r13], r15
.keep_error:
    xor     eax, eax
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
.return:
    ret

.set_command:
    mov     edi, r12d
    mov     esi, PCI_CMD
    jmp     pci_config_write16

; ebx = controller BAR, edi = MII register, esi = value.
rtl8168h_phy_write:
    push    r12
    lea     eax, [rdi * 2 + 0xA400]
    shl     eax, 15
    or      eax, (1 << 31)
    or      eax, esi
    mov     [rbx + RTL_PHY_OCP], eax
    call    timer_ns
    lea     r12, [rax + 10000000]
.wait:
    test    dword [rbx + RTL_PHY_OCP], (1 << 31)
    jz      .done
    pause
    call    timer_ns
    cmp     rax, r12
    jb      .wait
    xor     eax, eax
    pop     r12
    ret
.done:
    mov     eax, 1
    pop     r12
    ret

; rdi = descriptor ring, rsi = first 2 KiB buffer, r8d = initial opts1.
rtl8168h_ring_init:
    mov     ecx, DESC_COUNT
.next:
    mov     [rdi + 8], rsi
    mov     dword [rdi + 4], 0
    mov     [rdi], r8d
    add     rdi, DESC_BYTES
    add     rsi, RX_BYTES
    dec     ecx
    jnz     .next
    or      dword [rdi - DESC_BYTES], RTL_EOR
    ret

rtl8168h_link:
    xor     eax, eax
    mov     rdx, [rel rtl_mmio]
    test    byte [rdx + RTL_PHY_STATUS], 2
    setnz   al
    ret

rtl8168h_shutdown:
    mov     rax, [rel rtl_mmio]
    mov     word [rax + RTL_IMR], 0
    mov     byte [rax + RTL_CMD], 0
    mov     edi, [rel nic_bdf]
    mov     esi, PCI_CMD
    sub     rsp, 8
    call    pci_config_read32
    add     rsp, 8
    movzx   edx, ax
    and     edx, ~4
    jmp     set_command

rtl8168h_rx_poll:
    xor     r10d, r10d
    lea     r8, [rel rtl_rx_ring]
    mov     ecx, [rel rtl_rx_next]
    shl     ecx, 4
    mov     eax, [r8 + rcx]
    test    eax, RTL_OWN
    jnz     .empty
    lfence
    mov     edx, eax
    and     edx, RTL_SINGLE | RTL_RX_ERRORS
    cmp     edx, RTL_SINGLE
    jne     .invalid
    and     eax, RTL_RX_LEN_MASK
    sub     eax, RTL_FCS_BYTES
    cmp     eax, FRAME_HDR
    jb      .invalid
    cmp     eax, FRAME_HDR + PAYLOAD_MAX
    ja      .invalid
    cmp     rax, rsi
    ja      .capacity
    mov     r10d, eax
    mov     rsi, [r8 + rcx + 8]
    mov     ecx, eax
    rep     movsb
    xor     r11d, r11d
    jmp     .recycle
.invalid:
    lea     r11, [rel invalid_frame]
    jmp     .recycle
.capacity:
    lea     r11, [rel rx_capacity]
.recycle:
    mov     edi, 1
    sub     rsp, 8
    call    rtl8168h_rx_recycle
    add     rsp, 8
    mov     edx, r10d
    mov     rax, r11
    ret
.empty:
    xor     eax, eax
    xor     edx, edx
    ret

rtl8168h_rx_boundary:
    xor     eax, eax
    lea     r8, [rel rtl_rx_ring]
    mov     ecx, [rel rtl_rx_next]
.next:
    mov     edx, ecx
    shl     edx, 4
    test    dword [r8 + rdx], RTL_OWN
    jnz     .done
    inc     ecx
    and     ecx, DESC_COUNT - 1
    inc     eax
    cmp     eax, DESC_COUNT
    jb      .next
.done:
    ret

rtl8168h_rx_recycle:
    test    edi, edi
    jz      .done
    lea     r8, [rel rtl_rx_ring]
    mov     ecx, [rel rtl_rx_next]
.next:
    mov     edx, ecx
    shl     edx, 4
    mov     eax, RTL_OWN | RX_BYTES
    cmp     ecx, DESC_COUNT - 1
    jne     .publish
    or      eax, RTL_EOR
.publish:
    mov     dword [r8 + rdx + 4], 0
    sfence
    mov     [r8 + rdx], eax
    inc     ecx
    and     ecx, DESC_COUNT - 1
    dec     edi
    jnz     .next
    mov     [rel rtl_rx_next], ecx
.done:
    ret

rtl8168h_tx_complete:
    xor     eax, eax
    mov     rcx, [rel rtl_tx_pending]
    test    rcx, rcx
    jz      .done
    test    dword [rcx], RTL_OWN
    jnz     .busy
    mov     qword [rel rtl_tx_pending], 0
.done:
    ret
.busy:
    lea     rax, [rel tx_busy]
    ret

rtl8168h_tx_submit:
    push    r12
    push    r13
    sub     rsp, 8
    mov     r12, rdi
    mov     r13, rsi
    call    rtl8168h_tx_complete
    test    rax, rax
    jnz     .done
    mov     r8d, [rel rtl_tx_next]
    mov     edx, r8d
    shl     edx, 4
    lea     r9, [rel rtl_tx_ring]
    add     rdx, r9
    mov     rsi, r12
    mov     rdi, [rdx + 8]
    mov     rcx, r13
    rep     movsb
    mov     ecx, FRAME_MIN
    sub     ecx, r13d
    jbe     .descriptor
    xor     eax, eax
    rep     stosb
    mov     r13d, FRAME_MIN
.descriptor:
    mov     eax, r13d
    or      eax, RTL_OWN | RTL_SINGLE
    cmp     r8d, DESC_COUNT - 1
    jne     .publish
    or      eax, RTL_EOR
.publish:
    mov     dword [rdx + 4], 0
    mov     [rel rtl_tx_pending], rdx
    sfence
    mov     [rdx], eax
    sfence
    mov     rax, [rel rtl_mmio]
    mov     byte [rax + RTL_TX_POLL], 0x40
    inc     r8d
    and     r8d, DESC_COUNT - 1
    mov     [rel rtl_tx_next], r8d
    mov     edx, r13d
    xor     eax, eax
.done:
    add     rsp, 8
    pop     r13
    pop     r12
    ret

section .rodata
rtl8168h_driver:   db "Driver: RTL8168H", 10, 0
rtl_bad_bar:       db "RTL8168H BAR2 is outside the mapped PCI MMIO range.", 10, 0
rtl_bad_xid:       db "Unsupported Realtek MAC revision (expected RTL8168H).", 10, 0
rtl_bad_mac:       db "RTL8168H has no valid station MAC.", 10, 0
rtl_reset_timeout: db "RTL8168H reset timed out.", 10, 0
rtl_phy_timeout:   db "RTL8168H PHY request timed out.", 10, 0

section .bss
alignb 256
rtl_rx_ring:    resb RING_BYTES
alignb 256
rtl_tx_ring:    resb RING_BYTES
alignb 64
rtl_rx_buffers: resb DESC_COUNT * RX_BYTES
rtl_tx_buffers: resb DESC_COUNT * RX_BYTES
rtl_mmio:       resq 1
rtl_tx_pending: resq 1
rtl_rx_next:    resd 1
rtl_tx_next:    resd 1
