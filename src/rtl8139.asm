; Realtek RTL8139 (10ec:8139), polled port I/O. Adapted from llm.asm #266 (MIT).
; The kernel image and these DMA buffers reside below 4 GiB.
bits 64
default rel
global rtl8139_init, rtl8139_link, rtl8139_shutdown
global rtl8139_rx_poll, rtl8139_rx_boundary, rtl8139_rx_recycle
global rtl8139_tx_submit, rtl8139_tx_complete
extern pci_driver_walk, pci_config_read32, pci_config_write16, timer_ns
extern net_mac, nic_bdf, net_boot_probe, tx_busy, tx_error, rx_capacity, invalid_frame
; registers (offsets from the I/O base)
%define R_MAR0      0x08
%define R_TSD0      0x10                ; + 4 * slot
%define R_TSAD0     0x20                ; + 4 * slot
%define R_RBSTART   0x30
%define R_CR        0x37
%define R_CAPR      0x38
%define R_CBR       0x3A
%define R_IMR       0x3C
%define R_ISR       0x3E
%define R_TCR       0x40
%define R_RCR       0x44
%define R_CFG9346   0x50
%define R_CONFIG1   0x52
%define R_MSR       0x58

%define RXBUF_LEN   8192
%define RXBUF_ALLOC (RXBUF_LEN + 16 + 1536)     ; WRAP mode: room for a packet running past the end
%define TXBUF       2048

section .text

; register access: port = g_io + offset. Value in al / ax / eax, clobbers dx.
%macro OUT8 1
    mov     dx, [rel g_io]
    add     dx, %1
    out     dx, al
%endmacro
%macro OUT16 1
    mov     dx, [rel g_io]
    add     dx, %1
    out     dx, ax
%endmacro
%macro OUT32 1
    mov     dx, [rel g_io]
    add     dx, %1
    out     dx, eax
%endmacro
%macro IN8 1
    mov     dx, [rel g_io]
    add     dx, %1
    in      al, dx
%endmacro

; ---------------------------------------------------------------------------
rtl8139_init:
    push    1
    mov     rsi, rsp
    lea     rdi, [rel probe]
    xor     edx, edx
    cmp     byte [rel net_boot_probe], 0
    sete    dl
    call    pci_driver_walk
    pop     rax
    ret

probe:
    xor     eax, eax
    cmp     esi, 0x813910ec
    jne     .return
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r15d, edi
    mov     r13, rdx
    mov     esi, 0x10                   ; BAR0, 256 I/O ports
    call    pci_config_read32
    cmp     eax, 0x101
    jb      .bad_bar
    cmp     eax, 0xff01
    ja      .bad_bar
    cmp     al, 1
    jne     .bad_bar
    mov     al, 0
    mov     [rel g_io], ax
    mov     edi, r15d
    mov     esi, 4
    call    pci_config_read32
    movzx   r14d, ax
    mov     edx, r14d
    and     edx, ~4
    or      edx, 0x401                  ; I/O enabled, mask INTx, DMA off.
    call    .command
    ; power on, then software reset
    mov     al, 0xC0                    ; unlock config registers
    OUT8    R_CFG9346
    xor     eax, eax
    OUT8    R_CONFIG1                   ; LWAKE / LWPTN: power on
    xor     eax, eax
    OUT8    R_CFG9346                   ; lock
    mov     al, 0x10
    OUT8    R_CR                        ; RST
    call    timer_ns
    lea     r12, [rax + 100000000]
.wait:
    IN8     R_CR
    test    al, 0x10
    jz      .ready
    pause
    call    timer_ns
    cmp     rax, r12
    jb      .wait
    mov     edx, r14d
    call    .command
    lea     rax, [rel reset_failed]
    jmp     .error
.bad_bar:
    lea     rax, [rel bar_error]
.error:
    mov     [r13], rax
    xor     eax, eax
    jmp     .out
.ready:
    mov     [rel nic_bdf], r15d
    mov     edx, r14d
    or      edx, 0x405
    call    .command
    ; MAC address
    lea     rdi, [rel net_mac]
    xor     ebx, ebx
.mac:
    mov     dx, [rel g_io]
    add     dx, bx
    in      al, dx
    mov     [rdi + rbx], al
    inc     ebx
    cmp     ebx, 6
    jb      .mac

    ; receive ring, multicast filter off, no interrupts
    lea     rax, [rel rx_buf]
    OUT32   R_RBSTART
    xor     eax, eax
    OUT32   R_MAR0
    xor     eax, eax
    OUT32   R_MAR0 + 4
    xor     eax, eax
    OUT16   R_IMR
    mov     al, 0x0C                    ; RE | TE
    OUT8    R_CR
    call    rx_config
    mov     eax, (3 << 24) | (7 << 8)   ; TCR: inter-frame gap 3, unlimited DMA burst
    OUT32   R_TCR
    mov     ax, 0xFFFF
    OUT16   R_ISR
    mov     dword [rel g_rx_off], 0
    mov     dword [rel g_tx_slot], 0
    mov     qword [r13], 0
    mov     eax, 1
.out:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
.return:
    ret
.command:
    mov     edi, r15d
    mov     esi, 4
    jmp     pci_config_write16

rtl8139_shutdown:
    xor     eax, eax
    OUT8    R_CR
    mov     edi, [rel nic_bdf]
    mov     esi, 4
    push    rdi
    call    pci_config_read32
    pop     rdi
    mov     edx, eax
    and     edx, ~4
    mov     esi, 4
    jmp     pci_config_write16

rx_config:                              ; RCR: AB | APM | WRAP | max DMA burst | no FIFO threshold, 8K ring
    mov     eax, 0x0A | 0x80 | (7 << 8) | (7 << 13)
    OUT32   R_RCR
    ret

; ---------------------------------------------------------------------------
rtl8139_link:
    cmp     word [rel g_io], 0
    je      .no
    IN8     R_MSR
    test    al, 0x04                    ; LINKB: 1 = no link
    jnz     .no
    mov     eax, 1
    ret
.no:
    xor     eax, eax
    ret


; One frame in flight, rotating through the four hardware slots.
rtl8139_tx_complete:
    xor     eax, eax
    cmp     byte [rel pending], 0
    je      .return
    mov     edx, [rel g_tx_slot]
    lea     edx, [rdx*4 + R_TSD0]
    add     dx, [rel g_io]
    in      eax, dx
    test    eax, 0x4000c000             ; aborted, transmit OK, underrun
    jz      .busy
    mov     byte [rel pending], 0
    inc     dword [rel g_tx_slot]
    and     dword [rel g_tx_slot], 3
    test    eax, 0x40004000
    jnz     .failed
    xor     eax, eax
.return:
    ret
.busy:
    lea     rax, [rel tx_busy]
    ret
.failed:
    mov     eax, (3 << 24) | (7 << 8) | 1
    OUT32   R_TCR
    lea     rax, [rel tx_error]
    ret

rtl8139_tx_submit:
    push    rbx
    call    rtl8139_tx_complete
    test    rax, rax
    jnz     .out
    mov     r10d, esi
    mov     r11d, [rel g_tx_slot]
    mov     edx, r11d
    imul    edx, TXBUF
    lea     r9, [rel tx_buf]
    add     r9, rdx
    mov     rsi, rdi
    mov     rdi, r9
    mov     ecx, r10d
    cld
    rep     movsb
    cmp     r10d, 60                    ; pad to the minimum frame
    jae     .padded
    mov     ecx, 60
    sub     ecx, r10d
    xor     eax, eax
    rep     stosb
    mov     r10d, 60
.padded:
    mfence
    mov     eax, r9d                    ; buffer address (below 4 GiB)
    mov     dx, [rel g_io]
    lea     ebx, [r11*4 + R_TSAD0]
    add     dx, bx
    out     dx, eax
    mov     eax, r10d                   ; writing the length (OWN clear) starts the transfer
    mov     dx, [rel g_io]
    lea     ebx, [r11*4 + R_TSD0]
    add     dx, bx
    out     dx, eax
    mov     byte [rel pending], 1
    mov     edx, r10d
    xor     eax, eax
.out:
    pop     rbx
    ret

; Snapshot the hardware write offset as a byte distance, so handover
; discards only frames already present when switching IPv4 modes.
rtl8139_rx_boundary:
    mov     dx, [rel g_io]
    add     dx, R_CBR
    in      ax, dx
    sub     eax, [rel g_rx_off]
    and     eax, RXBUF_LEN - 1
    ret

rtl8139_rx_recycle:
    test    edi, edi
    jz      .done
    mov     eax, edi
    add     eax, [rel g_rx_off]
    and     eax, RXBUF_LEN - 1
    mov     [rel g_rx_off], eax
    sub     eax, 16
    OUT16   R_CAPR
    mov     ax, 0xffff
    OUT16   R_ISR
.done:
    ret

rtl8139_rx_poll:
    IN8     R_CR
    test    al, 1
    jnz     .none
    mov     r8d, [rel g_rx_off]
    lea     r9, [rel rx_buf]
    mov     eax, [r9 + r8]
    mov     r10d, eax
    shr     r10d, 16
    cmp     r10d, 0xfff0                ; DMA in progress
    je      .none
    test    al, 1
    jz      .err
    cmp     r10d, 18
    jb      .err
    cmp     r10d, 1518
    ja      .err
    sub     r10d, 4                     ; strip FCS
    lea     r11, [rel rx_capacity]
    cmp     rsi, r10
    jb      .advance
    lea     rsi, [r9 + r8 + 4]
    mov     ecx, r10d
    rep movsb
    xor     r11d, r11d
.advance:
    lea     edi, [r10 + 11]             ; header + data + FCS, dword aligned
    and     edi, ~3
    mfence
    call    rtl8139_rx_recycle
    mov     edx, r10d
    mov     rax, r11
    ret
.err:
    mov     al, 4                       ; leave transmitter enabled
    OUT8    R_CR
    mov     al, 0x0c
    OUT8    R_CR
    call    rx_config
    lea     rax, [rel rx_buf]
    OUT32   R_RBSTART
    mov     ax, 0xfff0
    OUT16   R_CAPR
    mov     dword [rel g_rx_off], 0
    lea     rax, [rel invalid_frame]
    xor     edx, edx
    ret
.none:
    xor     edx, edx
    xor     eax, eax
    ret

section .rodata
reset_failed: db "RTL8139 reset timed out.", 10, 0
bar_error: db "Invalid RTL8139 I/O port range.", 10, 0

section .bss
alignb 256
rx_buf:         resb RXBUF_ALLOC
alignb 16
tx_buf:         resb 4 * TXBUF
g_rx_off:       resd 1
g_tx_slot:      resd 1
g_io:           resw 1
pending:        resb 1
