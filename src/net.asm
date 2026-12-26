; Single-interface Ethernet. PCI adapters take priority over USB.
bits 64
default rel

%include "os_constants.inc"
%include "kernel_config.inc"

%define NET_E1000 1
%define NET_VIRTIO 2
%define NET_RTL8168H 3
%define NET_I219     4
%define NET_RTL8139  5
%define NET_USB_ECM  6
%define CONFIG_POLL_NIC (CONFIG_RTL8139 || CONFIG_USB_ECM)
%if CONFIG_RTL8139
extern rtl8139_init, rtl8139_link, rtl8139_shutdown, rtl8139_rx_poll
extern rtl8139_rx_boundary, rtl8139_rx_recycle, rtl8139_tx_submit, rtl8139_tx_complete
%endif
%if CONFIG_USB_ECM
extern ecm_init, ecm_link, ecm_shutdown, ecm_rx_poll
extern ecm_rx_boundary, ecm_rx_recycle, ecm_tx_submit, ecm_tx_complete
%endif

%macro dispatch_poll_nic 1
%if CONFIG_RTL8139
    cmp     byte [rel backend], NET_RTL8139
    je      rtl8139_%1
%endif
%if CONFIG_USB_ECM
    cmp     byte [rel backend], NET_USB_ECM
    je      ecm_%1
%endif
%endmacro
%define CONFIG_INTEL_DMA (CONFIG_E1000 || CONFIG_I219)

%define E1000_ID    0x100E8086
%define E1000E_ID   0x10D38086
%define REG_EERD    0x0014
%define EERD_WAIT_NS 100000000
%define PCI_CMD     4
%define REG_CTRL    0x0000
%define REG_STATUS  0x0008
%define REG_IMC     0x00D8
%define REG_ICR     0x00C0
%define REG_IMS     0x00D0
%define IRQ_RX      ((1 << 7) | (1 << 4))
%define REG_RCTL    0x0100
%define REG_TCTL    0x0400
%define REG_TIPG    0x0410
%define REG_RDBAL   0x2800
%define REG_RDBAH   0x2804
%define REG_RDLEN   0x2808
%define REG_RDH     0x2810
%define REG_RDT     0x2818
%define REG_TDBAL   0x3800
%define REG_TDBAH   0x3804
%define REG_TDLEN   0x3808
%define REG_TDH     0x3810
%define REG_TDT     0x3818
%define REG_RAL     0x5400
%define REG_RAH     0x5404
%define DESC_COUNT  8
%define DESC_BYTES  16
%define RING_BYTES  (DESC_COUNT * DESC_BYTES)
%define RX_BYTES    2048
%define PAGES       6
%define FRAME_HDR   14
%define FRAME_MIN   60
%define PAYLOAD_MAX 1500
%define NET_WAIT_NS 1000000000

extern pci_driver_walk, pci_memory_bar
extern pci_config_read32
extern pci_config_write16
extern page_alloc
extern page_free
extern timer_ns
extern user_file_open_at, user_file_read, user_file_close, copy_operand
extern ramfs_not_found
extern str_eq
extern console_putc
extern console_write
extern console_write_cstr
extern format_hex_raw
extern write_u64
extern ip_command, ip_info, ip_mode, ip_usage
%if CONFIG_VIRTIO_NET
extern virtio_init, virtio_shutdown, virtio_link
extern virtio_rx_poll, virtio_rx_boundary, virtio_rx_recycle
extern virtio_tx_submit, virtio_tx_complete
extern virtio_irq_mask, virtio_irq_arm
%endif
%if CONFIG_VIRTIO_BLK
extern virtio_blk_irq_ack
%endif
extern pci_irq_return

section .text
extern jobs_network_checkpoint
global command_net
global net_frame_receive
global net_frame_send
global net_boot_probe
global net_init, net_mac, net_rx_poll, net_tx_submit, net_tx_complete
global net_rx_boundary, net_rx_recycle, net_shutdown
global nic_bdf, tx_busy, invalid_frame, invalid_tx_size, link_down_error
global net_irq_line, net_irq_enable, net_irq_disable, net_irq_rearm
global pci_irq10, pci_irq11

command_net:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    lea     rsi, [rel info_arg]
    call    str_eq
    test    eax, eax
    jnz     .info
    mov     rdi, rbx
    lea     rsi, [rel recv_arg]
    call    str_eq
    test    eax, eax
    jnz     .receive
    cmp     dword [rbx], 'send'
    jne     .ip_command
    cmp     byte [rel ip_mode], 0
    jne     .raw_only
    cmp     byte [rbx + 4], ' '
    jne     .usage
    lea     rdi, [rbx + 5]
    call    parse_send
    jc      .usage
    call    copy_operand
    jc      .usage
    cmp     byte [rsi], 0
    jne     .usage
    xor     esi, esi
    call    user_file_open_at
    test    rax, rax
    js      .file_error
    mov     r13, r8
    cmp     r13, PAYLOAD_MAX
    ja      .close_large
    lea     r12, [rel console_frame]
    xor     ebx, ebx
.read_payload:
    cmp     rbx, r13
    je      .payload_ready
    lea     rdi, [r12 + FRAME_HDR + rbx]
    mov     rsi, r13
    sub     rsi, rbx
    cmp     rsi, 512
    jbe     .read_chunk
    mov     esi, 512
.read_chunk:
    call    user_file_read
    test    rax, rax
    jle     .payload_error
    add     rbx, rax
    jmp     .read_payload
.payload_ready:
    call    user_file_close
    mov     rax, [rel destination]
    mov     [r12], eax
    shr     rax, 32
    mov     [r12 + 4], ax
    mov     ax, [rel ether_type]
    rol     ax, 8
    mov     [r12 + 12], ax

    ; Initialize the device before taking its source MAC.
    call    net_init
    test    rax, rax
    jnz     .error
    mov     eax, [rel nic_mac]
    mov     [r12 + 6], eax
    mov     ax, [rel nic_mac + 4]
    mov     [r12 + 10], ax
    mov     rdi, r12
    lea     rsi, [r13 + FRAME_HDR]
    call    net_frame_send
    test    rax, rax
    jnz     .error
    mov     r12d, edx
    lea     rdi, [rel sent_label]
    call    console_write_cstr
    mov     edi, r12d
    call    write_u64
    lea     rdi, [rel bytes_label]
    jmp     .print

.ip_command:
    mov     rdi, rbx
    pop     r13
    pop     r12
    pop     rbx
    jmp     ip_command
.raw_only:
    lea     rdi, [rel raw_only]
    jmp     .print
.info:
    call    net_init
    test    rax, rax
    jnz     .error
%if CONFIG_USB_ECM
    cmp     byte [rel backend], NET_USB_ECM
    jne     .pci
    lea     rdi, [rel mac_label + 1]   ; No preceding PCI address on USB.
    jmp     .mac
.pci:
%endif
    lea     rdi, [rel pci_label]
    call    console_write_cstr
    call    print_bdf
    lea     rdi, [rel mac_label]
.mac:
    call    console_write_cstr
    lea     rdi, [rel nic_mac]
    call    print_mac
    call    net_link
    lea     rdi, [rel link_up]
    test    eax, eax
    jnz     .print_info
    lea     rdi, [rel link_down]
.print_info:
    call    console_write_cstr
%if CONFIG_USB_ECM
    lea     rdi, [rel ecm_driver]
    cmp     byte [rel backend], NET_USB_ECM
    je      .driver
%endif
%if CONFIG_RTL8139
    lea     rdi, [rel rtl8139_driver]
    cmp     byte [rel backend], NET_RTL8139
    je      .driver
%endif
%if CONFIG_I219
    lea     rdi, [rel i219_driver]
    cmp     byte [rel backend], NET_I219
    je      .driver
%endif
%if CONFIG_RTL8168H
    lea     rdi, [rel rtl8168h_driver]
    cmp     byte [rel backend], NET_RTL8168H
    je      .driver
%endif
%if CONFIG_E1000
    lea     rdi, [rel e1000_driver]
    cmp     dword [rel e1000_pci_id], E1000E_ID
    jne     .intel_label
    lea     rdi, [rel e1000e_driver]
.intel_label:
%endif
%if CONFIG_E1000 && CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    jne     .driver
%endif
%if CONFIG_VIRTIO_NET
    lea     rdi, [rel virtio_driver]
%endif
%if CONFIG_INTEL_DMA || CONFIG_VIRTIO_NET || CONFIG_RTL8168H || CONFIG_POLL_NIC
.driver:
    call    console_write_cstr
%endif
    lea     rdi, [rel irq_polling]
    cmp     byte [rel net_irq_line], 0
    je      .irq_mode
    lea     rdi, [rel irq_active]
.irq_mode:
    call    console_write_cstr
    call    net_tx_complete
    call    ip_info
    jmp     .done
.receive:
    cmp     byte [rel ip_mode], 0
    jne     .raw_only
    lea     rdi, [rel console_frame]
    mov     esi, FRAME_HDR + PAYLOAD_MAX
    call    net_frame_receive
    test    rax, rax
    jnz     .error
    mov     r12d, edx
    lea     r13, [rel console_frame]
    lea     rdi, [rel frame_label]
    call    console_write_cstr
    mov     edi, r12d
    call    write_u64
    lea     rdi, [rel dst_label]
    call    console_write_cstr
    mov     rdi, r13
    call    print_mac
    lea     rdi, [rel src_label]
    call    console_write_cstr
    lea     rdi, [r13 + 6]
    call    print_mac
    lea     rdi, [rel type_label]
    call    console_write_cstr
    movzx   edi, word [r13 + 12]
    rol     di, 8
    call    print_type
    jmp     .done
.error:
    mov     rdi, rax
.print:
    call    console_write_cstr
    jmp     .done
.usage:
    lea     rdi, [rel ip_usage]
    jmp     .print
.payload_error:
    call    user_file_close
    lea     rax, [rel payload_read_error]
    jmp     .error
.file_error:
    mov     rax, rdx
    test    rax, rax
    jnz     .error
    jmp     .missing_file
.close_large:
    call    user_file_close
.large_payload:
    lea     rdi, [rel too_large]
    jmp     .print
.missing_file:
    pop     r13
    pop     r12
    pop     rbx
    jmp     ramfs_not_found
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

require_link:
    sub     rsp, 8
    call    net_init
    add     rsp, 8
    test    rax, rax
    jnz     .done
    call    net_link
    test    eax, eax
    jz      .down
    xor     eax, eax
    ret
.down:
    lea     rax, [rel link_down_error]
.done:
    ret

%if CONFIG_E1000
e1000_probe:
    cmp     esi, E1000_ID
    je      .match
    xor     eax, eax
    cmp     esi, E1000E_ID
    jne     .done
.match:
    push    rdx
    call    e1000_configure
    pop     rdx
    test    rax, rax
    jz      .ready
    cmp     qword [rdx], 1
    jne     .next
    mov     [rdx], rax
.next:
    xor     eax, eax
.done:
    ret
.ready:
    mov     qword [rdx], 0
    mov     eax, 1
    ret
%endif

; Each backend returns zero on success, one when absent, or an error string.
%macro try_net_backend 2
    call    %1
    test    rax, rax
    jnz     %%failed
    mov     byte [rel backend], %2
    jmp     .done
%%failed:
    cmp     rax, 1
    jbe     %%next
    test    rbx, rbx
    cmovz   rbx, rax
%%next:
%endmacro

net_init:
%if CONFIG_INTEL_DMA || CONFIG_VIRTIO_NET || CONFIG_RTL8168H || CONFIG_POLL_NIC
    cmp     byte [rel backend], 0
    jne     .ready
    push    rbx
    xor     ebx, ebx
%if CONFIG_VIRTIO_NET
    try_net_backend virtio_init, NET_VIRTIO
%endif
%if CONFIG_E1000
    try_net_backend e1000_init, NET_E1000
%endif
%if CONFIG_RTL8168H
    try_net_backend rtl8168h_init, NET_RTL8168H
%endif
%if CONFIG_I219
    try_net_backend i219_init, NET_I219
%endif
%if CONFIG_RTL8139
    try_net_backend rtl8139_init, NET_RTL8139
%endif
%if CONFIG_USB_ECM
    try_net_backend ecm_init, NET_USB_ECM
%endif
%if CONFIG_E1000
    lea     rax, [rel no_nic]
%else
    lea     rax, [rel no_supported_nic]
%endif
    test    rbx, rbx
    cmovnz  rax, rbx
.done:
    pop     rbx
    ret
.ready:
    xor     eax, eax
    ret
%else
    lea     rax, [rel no_supported_nic]
    ret
%endif

net_link:
    dispatch_poll_nic link
%if CONFIG_RTL8168H
    cmp     byte [rel backend], NET_RTL8168H
    je      rtl8168h_link
%endif
%if CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    je      virtio_link
%endif
%if CONFIG_INTEL_DMA
    mov     rax, [rel nic_mmio]
    mov     eax, [rax + REG_STATUS]
    shr     eax, 1
    and     eax, 1
%else
    xor     eax, eax
%endif
    ret

net_shutdown:
    sub     rsp, 8
    call    net_irq_disable
    add     rsp, 8
    dispatch_poll_nic shutdown
%if CONFIG_RTL8168H
    cmp     byte [rel backend], NET_RTL8168H
    je      rtl8168h_shutdown
%endif
%if CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    je      virtio_shutdown
%endif
%if CONFIG_INTEL_DMA
    mov     rax, [rel nic_mmio]
    test    rax, rax
    jz      .done
    mov     dword [rax + REG_IMC], -1
    mov     dword [rax + REG_RCTL], 0
    mov     dword [rax + REG_TCTL], 0
%if CONFIG_I219
    cmp     byte [rel backend], NET_I219
    jne     .disable_dma
    call    i219_release_control
.disable_dma:
%endif
    mov     eax, [rax + REG_STATUS]     ; Drain posted PCI writes before disabling DMA.
    mov     edi, [rel nic_bdf]
    mov     esi, PCI_CMD
    sub     rsp, 8
    call    pci_config_read32
    add     rsp, 8
    movzx   edx, ax
    and     edx, ~4
    jmp     set_command
.done:
%endif
    ret

%if CONFIG_E1000
e1000_init:
    push    1
    lea     rdi, [rel e1000_probe]
    mov     rsi, rsp
    xor     edx, edx
    cmp     byte [rel net_boot_probe], 0
    sete    dl
    call    pci_driver_walk
    pop     rax
    ret

e1000_configure:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     [rel nic_bdf], edi
    mov     [rel e1000_pci_id], esi
    mov     esi, PCI_CMD
    call    pci_config_read32
    movzx   r15d, ax
    mov     edx, r15d
    and     edx, ~6
    call    set_command
    mov     edi, [rel nic_bdf]
    xor     esi, esi
    call    pci_memory_bar
    test    rax, rax
    jz      .bad_bar
    cmp     rdx, 0x20000              ; 82540EM register aperture
    jb      .bad_bar
    mov     rbx, rax
    mov     edx, r15d
    or      edx, 2                     ; Memory decoding; defer DMA enable.
    and     edx, ~4
    call    set_command
    mov     dword [rbx + REG_IMC], -1
    mov     r12d, [rbx + REG_RAL]
    movzx   r13d, word [rbx + REG_RAH]
    mov     eax, [rbx + REG_CTRL]
    or      eax, 1 << 26               ; Controller reset
    mov     [rbx + REG_CTRL], eax
    call    timer_ns
    lea     r14, [rax + NET_WAIT_NS]
.reset_wait:
    test    dword [rbx + REG_CTRL], 1 << 26
    jz      .reset_done
    call    timer_ns
    cmp     rax, r14
    jb      .reset_wait
    lea     r13, [rel reset_timeout]
    jmp     .restore

.reset_done:
    mov     eax, [rbx + REG_RAL]
    movzx   ecx, word [rbx + REG_RAH]
    call    intel_mac_valid
    jnc     .mac
    mov     eax, r12d
    mov     ecx, r13d
    call    intel_mac_valid
    jnc     .mac
    call    e1000_read_mac
    jc      .bad_mac
.mac:
    mov     [rel nic_mac], eax
    mov     [rel nic_mac + 4], cx
    call    intel_prepare_rings
    test    rax, rax
    jnz     .ring_error
    mov     dword [rbx + REG_TIPG], 0x0060200A
    mov     eax, [rbx + REG_CTRL]
    and     eax, ~((1 << 31) | (1 << 30) | (1 << 3))
    or      eax, (1 << 6) | (1 << 5)   ; Link up, enable auto speed detection.
    mov     [rbx + REG_CTRL], eax
    mfence
    mov     edx, r15d
    or      edx, 6
    call    set_command
    mov     dword [rbx + REG_RCTL], (1 << 26) | (1 << 15) | 2
    mov     dword [rbx + REG_TCTL], 0x0004010A
    mov     [rel nic_mmio], rbx
    xor     eax, eax
    jmp     .done

.ring_error:
    mov     r13, rax
    jmp     .restore
.bad_mac:
    lea     r13, [rel bad_mac]
.restore:
    mov     edx, r15d
    and     edx, ~4                   ; A partial init must leave DMA disabled.
    call    set_command
    mov     rax, r13
    jmp     .done
.bad_bar:
    mov     edx, r15d
    and     edx, ~4
    call    set_command
    lea     rax, [rel unsupported_bar]
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; EEPROM MAC fallback, adapted from the upstream llm.asm e1000 driver.
; rbx = MMIO, eax:ecx = address on success, CF = failure.
e1000_read_mac:
    push    r12
    push    r13
    push    r14
    sub     rsp, 16
    xor     r12d, r12d
    xor     r13d, r13d
.word:
    mov     eax, r12d
    mov     r14d, 1 << 4              ; 82540EM: address at bit 8, DONE at bit 4.
    cmp     dword [rel e1000_pci_id], E1000E_ID
    jne     .legacy
    shl     eax, 2                    ; 82574L: address at bit 2, DONE at bit 1.
    mov     r14d, 1 << 1
    jmp     .start
.legacy:
    shl     eax, 8
.start:
    or      eax, 1
    mov     [rbx + REG_EERD], eax
    call    timer_ns
    add     rax, EERD_WAIT_NS
    mov     [rsp], rax
.poll:
    mov     eax, [rbx + REG_EERD]
    cmp     eax, -1
    je      .failed
    test    eax, r14d
    jnz     .complete
    pause
    call    timer_ns
    cmp     rax, [rsp]
    jb      .poll
.failed:
    stc
    jmp     .done
.complete:
    shr     eax, 16
    cmp     r12d, 2
    je      .assemble
    mov     ecx, r12d
    shl     ecx, 4
    shl     eax, cl
    or      r13d, eax
    inc     r12d
    jmp     .word
.assemble:
    mov     ecx, eax
    mov     eax, r13d
    call    intel_mac_valid
.done:
    lea     rsp, [rsp + 16]
    pop     r14
    pop     r13
    pop     r12
    ret
%endif

%if CONFIG_INTEL_DMA
; eax and cx contain six MAC bytes. Reject empty and group addresses.
intel_mac_valid:
    test    al, 1
    jnz     .invalid
    mov     edx, eax
    or      edx, ecx
    jz      .invalid
    clc
    ret
.invalid:
    stc
    ret

; rbx = Intel MMIO. Allocate the shared descriptor layout and program
; ring addresses with transmit, receive and PCI bus mastering stopped.
intel_prepare_rings:
    push    r12
    push    r14
    sub     rsp, 8
    xor     r14d, r14d
    lea     r12, [rel dma_pages]
.page:
    call    page_alloc
    test    rax, rax
    jz      .no_pages
    mov     [r12 + r14 * 8], rax
    inc     r14d
    cmp     r14d, PAGES
    jb      .page

    mov     rdi, [r12]
    xor     eax, eax
    mov     ecx, 2 * RING_BYTES / 8
    rep     stosq
    mov     rdi, [r12]
    xor     ecx, ecx
.rx_buffer:
    mov     eax, ecx
    shr     eax, 1
    mov     rdx, [r12 + rax * 8 + 8]
    test    ecx, 1
    jz      .rx_store
    add     rdx, RX_BYTES
.rx_store:
    mov     [rdi], rdx
    add     rdi, DESC_BYTES
    inc     ecx
    cmp     ecx, DESC_COUNT
    jb      .rx_buffer

    mov     eax, [rel nic_mac]
    mov     [rbx + REG_RAL], eax
    movzx   eax, word [rel nic_mac + 4]
    or      eax, 1 << 31
    mov     [rbx + REG_RAH], eax
    mov     dword [rbx + REG_IMC], -1
    mov     eax, [rbx + REG_ICR]
    mov     dword [rbx + REG_RCTL], 0
    mov     dword [rbx + REG_TCTL], 0
    mov     eax, [r12]
    mov     [rbx + REG_RDBAL], eax
    mov     dword [rbx + REG_RDBAH], 0
    mov     dword [rbx + REG_RDLEN], RING_BYTES
    mov     dword [rbx + REG_RDH], 0
    mov     dword [rbx + REG_RDT], DESC_COUNT - 1
    add     eax, RING_BYTES
    mov     [rbx + REG_TDBAL], eax
    mov     dword [rbx + REG_TDBAH], 0
    mov     dword [rbx + REG_TDLEN], RING_BYTES
    mov     dword [rbx + REG_TDH], 0
    mov     dword [rbx + REG_TDT], 0
    xor     eax, eax
    jmp     .done
.no_pages:
    test    r14d, r14d
    jz      .allocation_error
    dec     r14d
    mov     rdi, [r12 + r14 * 8]
    mov     qword [r12 + r14 * 8], 0
    call    page_free
    jmp     .no_pages
.allocation_error:
    lea     rax, [rel intel_no_dma_pages]
.done:
    add     rsp, 8
    pop     r14
    pop     r12
    ret
%endif

set_command:
    mov     edi, [rel nic_bdf]
    mov     esi, PCI_CMD
    jmp     pci_config_write16

; rdi = completion byte. Return CF set on timeout.
%if CONFIG_INTEL_DMA
wait_descriptor:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rdi
    call    timer_ns
    lea     r12, [rax + NET_WAIT_NS]
.next:
    test    byte [rbx], 1
    jnz     .ready
    call    timer_ns
    cmp     rax, r12
    jae     .timeout
    call    jobs_network_checkpoint
    pause
    jmp     .next
.ready:
    mfence
    xor     eax, eax
    jmp     .done
.timeout:
    stc
.done:
    lea     rsp, [rsp + 8]
    pop     r12
    pop     rbx
    ret
%endif

; rdi = caller buffer, rsi = capacity. Return error string in rax or
; zero with frame length in edx. DMA buffers stay private to the driver.
net_rx_poll:
    xor     edx, edx
    jmp     receive_frame
net_frame_receive:
    mov     edx, 1
receive_frame:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r13, rdi
    mov     r14, rsi
    mov     r15d, edx
    call    require_link
    test    rax, rax
    jnz     .done
%if CONFIG_RTL8139
    lea     rdx, [rel rtl8139_rx_poll]
    cmp     byte [rel backend], NET_RTL8139
    je      .poll_backend
%endif
%if CONFIG_USB_ECM
    lea     rdx, [rel ecm_rx_poll]
    cmp     byte [rel backend], NET_USB_ECM
    je      .poll_backend
%endif
%if CONFIG_RTL8168H
    cmp     byte [rel backend], NET_RTL8168H
    je      .realtek
%endif
%if CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    je      .virtio
%endif
%if CONFIG_INTEL_DMA
    mov     r12d, [rel rx_next]
    mov     ebx, r12d
    shl     ebx, 4
    add     rbx, [rel dma_pages]
    lea     rdi, [rbx + 12]
    test    r15d, r15d
    jz      .poll
    call    wait_descriptor
    jc      .timeout
    jmp     .ready
.poll:
    test    byte [rdi], 1
    jz      .empty
.ready:
    xor     r15d, r15d
    test    byte [rbx + 12], 2         ; EOP
    jz      .invalid
    cmp     byte [rbx + 13], 0         ; Errors
    jne     .invalid
    movzx   r15d, word [rbx + 8]
    cmp     r15d, FRAME_HDR
    jb      .invalid
    cmp     r15d, FRAME_HDR + PAYLOAD_MAX
    ja      .invalid
    cmp     r15, r14
    ja      .too_small
    mov     rdi, r13
    mov     rsi, [rbx]
    mov     rcx, r15
    rep     movsb
    xor     eax, eax
    jmp     .recycle
.invalid:
    lea     rax, [rel invalid_frame]
    jmp     .recycle
.too_small:
    lea     rax, [rel rx_capacity]
.recycle:
    mov     qword [rbx + 8], 0
    mfence
    mov     rdx, [rel nic_mmio]
    mov     [rdx + REG_RDT], r12d
    inc     r12d
    and     r12d, DESC_COUNT - 1
    mov     [rel rx_next], r12d
    mov     edx, r15d
    jmp     .done
.empty:
    xor     edx, edx
    xor     eax, eax
    jmp     .done
.timeout:
    lea     rax, [rel rx_timeout]
    jmp     .done
%endif
%if CONFIG_VIRTIO_NET
.virtio:
    lea     rdx, [rel virtio_rx_poll]
    jmp     .poll_backend
%endif
%if CONFIG_RTL8168H
.realtek:
    lea     rdx, [rel rtl8168h_rx_poll]
%endif
%if CONFIG_VIRTIO_NET || CONFIG_RTL8168H || CONFIG_POLL_NIC
.poll_backend:
    mov     rdi, r13
    mov     rsi, r14
    test    r15d, r15d
    jnz     .wait_backend
    call    rdx
    jmp     .done
.wait_backend:
    call    wait_backend_rx
%endif
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

%if CONFIG_VIRTIO_NET || CONFIG_RTL8168H || CONFIG_POLL_NIC
wait_backend_rx:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     r14, rdx
    mov     rbx, rdi
    mov     r12, rsi
    call    timer_ns
    lea     r13, [rax + NET_WAIT_NS]
.next:
    mov     rdi, rbx
    mov     rsi, r12
    call    r14
    test    rax, rax
    jnz     .done
    test    edx, edx
    jnz     .done
    call    timer_ns
    cmp     rax, r13
    jae     .timeout
    call    jobs_network_checkpoint
    jmp     .next
.timeout:
    lea     rax, [rel rx_timeout]
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
%endif

; rdi = complete Ethernet header and payload, rsi = length without FCS.
; Return error string or zero with the padded byte count in edx.
net_frame_send:
    push    rbx
    push    r12
    sub     rsp, 8
    call    net_tx_submit
    test    rax, rax
    jnz     .done
    mov     ebx, edx
    call    timer_ns
    lea     r12, [rax + NET_WAIT_NS]
.next:
    call    net_tx_complete
    lea     rcx, [rel tx_busy]
    cmp     rax, rcx
    jne     .complete
    call    timer_ns
    cmp     rax, r12
    jb      .next
    lea     rax, [rel tx_timeout]
    jmp     .done
.complete:
    mov     edx, ebx
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

net_tx_complete:
    dispatch_poll_nic tx_complete
%if CONFIG_RTL8168H
    cmp     byte [rel backend], NET_RTL8168H
    je      rtl8168h_tx_complete
%endif
%if CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    je      virtio_tx_complete
%endif
%if CONFIG_INTEL_DMA
    mov     rcx, [rel tx_pending]
    xor     eax, eax
    test    rcx, rcx
    jz      .done
    mov     dl, [rcx + 12]
    test    dl, 1
    jz      .busy
    mov     qword [rel tx_pending], 0
    mfence
    test    dl, 0x0E
    jz      .done
    lea     rax, [rel tx_error]
.done:
    ret
.busy:
    lea     rax, [rel tx_busy]
%else
    xor     eax, eax
%endif
    ret

net_tx_submit:
    push    rbx
    push    r12
    push    r13
    cmp     rsi, FRAME_HDR
    jb      .invalid
    cmp     rsi, FRAME_HDR + PAYLOAD_MAX
    ja      .invalid
    mov     r12, rdi
    mov     r13, rsi
    call    require_link
    test    rax, rax
    jnz     .done
%if CONFIG_RTL8139
    lea     rdx, [rel rtl8139_tx_submit]
    cmp     byte [rel backend], NET_RTL8139
    je      .submit
%endif
%if CONFIG_USB_ECM
    lea     rdx, [rel ecm_tx_submit]
    cmp     byte [rel backend], NET_USB_ECM
    je      .submit
%endif
%if CONFIG_RTL8168H
    cmp     byte [rel backend], NET_RTL8168H
    je      .realtek
%endif
%if CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    je      .virtio
%endif
%if CONFIG_INTEL_DMA
    call    net_tx_complete
    cmp     qword [rel tx_pending], 0
    jne     .done
    mov     rsi, r12
    mov     r12, [rel dma_pages + 5 * 8]
    mov     rdi, r12
    mov     rcx, r13
    rep     movsb
    cmp     r13d, FRAME_MIN
    jae     .descriptor
    mov     ecx, FRAME_MIN
    sub     ecx, r13d
    xor     eax, eax
    rep     stosb
    mov     r13d, FRAME_MIN
.descriptor:
    mov     eax, [rel tx_next]
    mov     ebx, eax
    shl     ebx, 4
    add     rbx, [rel dma_pages]
    add     rbx, RING_BYTES
    mov     [rbx], r12
    mov     qword [rbx + 8], 0
    mov     [rbx + 8], r13w
    mov     byte [rbx + 11], 0x0B     ; EOP, IFCS, RS
    mov     [rel tx_pending], rbx
    inc     eax
    and     eax, DESC_COUNT - 1
    mov     [rel tx_next], eax
    mfence
    mov     rdx, [rel nic_mmio]
    mov     [rdx + REG_TDT], eax
    mov     edx, r13d
    xor     eax, eax
    jmp     .done
%endif
%if CONFIG_VIRTIO_NET
.virtio:
    lea     rdx, [rel virtio_tx_submit]
    jmp     .submit
%endif
%if CONFIG_RTL8168H
.realtek:
    lea     rdx, [rel rtl8168h_tx_submit]
%endif
%if CONFIG_VIRTIO_NET || CONFIG_RTL8168H || CONFIG_POLL_NIC
.submit:
    mov     rdi, r12
    mov     rsi, r13
    call    rdx
    jmp     .done
%endif
.invalid:
    lea     rax, [rel invalid_tx_size]
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; Parse MAC, EtherType, then file path. CF marks malformed syntax.
parse_send:
    sub     rsp, 8
    call    skip_spaces
    lea     r8, [rel destination]
    mov     r9d, 6
.octet:
    mov     ecx, 2
    call    parse_hex
    jc      .bad
    mov     [r8], al
    inc     r8
    dec     r9d
    jz      .type
    cmp     byte [rdi], ':'
    jne     .bad
    inc     rdi
    jmp     .octet
.type:
    cmp     byte [rdi], ' '
    jne     .bad
    call    skip_spaces
    mov     ecx, 4
    call    parse_hex
    jc      .bad
    cmp     eax, 0x600
    jb      .bad
    mov     [rel ether_type], ax
    cmp     byte [rdi], ' '
    jne     .bad
    call    skip_spaces
    cmp     byte [rdi], 0
    je      .bad
    clc
    jmp     .done
.bad:
    stc
.done:
    lea     rsp, [rsp + 8]
    ret

skip_spaces:
    cmp     byte [rdi], ' '
    jne     .done
    inc     rdi
    jmp     skip_spaces
.done:
    ret

parse_hex:
    xor     eax, eax
.next:
    movzx   edx, byte [rdi]
    sub     edx, '0'
    cmp     edx, 9
    jbe     .digit
    or      edx, 0x20
    sub     edx, 'a' - '0'
    cmp     edx, 5
    ja      .bad
    add     edx, 10
.digit:
    shl     eax, 4
    or      eax, edx
    inc     rdi
    loop    .next
    clc
    ret
.bad:
    stc
    ret

print_type:
    sub     rsp, 24
    mov     esi, 4
    mov     rdx, rsp
    call    format_hex_raw
    mov     byte [rsp + 4], 10
    mov     rdi, rsp
    mov     esi, 5
    call    console_write
    add     rsp, 24
    ret

print_mac:
    push    rbx
    push    r12
    push    r13
    sub     rsp, 32
    mov     rbx, rdi
    mov     r12, rsp
    mov     r13d, 6
.octet:
    movzx   edi, byte [rbx]
    mov     esi, 2
    mov     rdx, r12
    call    format_hex_raw
    mov     byte [r12 + 2], ':'
    inc     rbx
    add     r12, 3
    dec     r13d
    jnz     .octet
    mov     rdi, rsp
    mov     esi, 17
    call    console_write
    add     rsp, 32
    pop     r13
    pop     r12
    pop     rbx
    ret

print_bdf:
    sub     rsp, 24
    mov     edi, [rel nic_bdf]
    shr     edi, 8
    mov     esi, 2
    mov     rdx, rsp
    call    format_hex_raw
    mov     byte [rsp + 2], ':'
    mov     edi, [rel nic_bdf]
    shr     edi, 3
    and     edi, 31
    lea     rdx, [rsp + 3]
    call    format_hex_raw
    mov     byte [rsp + 5], '.'
    mov     edi, [rel nic_bdf]
    and     edi, 7
    mov     esi, 1
    lea     rdx, [rsp + 6]
    call    format_hex_raw
    mov     rdi, rsp
    mov     esi, 7
    call    console_write
    add     rsp, 24
    ret

; Snapshot completed descriptors without returning ownership to the NIC.
net_rx_boundary:
    dispatch_poll_nic rx_boundary
%if CONFIG_RTL8168H
    cmp     byte [rel backend], NET_RTL8168H
    je      rtl8168h_rx_boundary
%endif
%if CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    je      virtio_rx_boundary
%endif
    xor     eax, eax
%if CONFIG_INTEL_DMA
    cmp     qword [rel nic_mmio], 0
    je      .done
    mov     rdx, [rel dma_pages]
    mov     ecx, [rel rx_next]
.next:
    mov     esi, ecx
    shl     esi, 4
    test    byte [rdx + rsi + 12], 1
    jz      .done
    inc     eax
    inc     ecx
    and     ecx, DESC_COUNT - 1
    cmp     eax, DESC_COUNT
    jb      .next
.done:
%endif
    ret

; edi = count from net_rx_boundary. No dispatch during this operation.
net_rx_recycle:
    dispatch_poll_nic rx_recycle
%if CONFIG_RTL8168H
    cmp     byte [rel backend], NET_RTL8168H
    je      rtl8168h_rx_recycle
%endif
%if CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    je      virtio_rx_recycle
%endif
%if CONFIG_INTEL_DMA
    test    edi, edi
    jz      .done
    mov     r8, [rel nic_mmio]
    test    r8, r8
    jz      .done
    mov     rdx, [rel dma_pages]
    mov     ecx, [rel rx_next]
.next:
    mov     eax, ecx
    shl     eax, 4
    mov     qword [rdx + rax + 8], 0
    mov     esi, ecx
    inc     ecx
    and     ecx, DESC_COUNT - 1
    dec     edi
    jnz     .next
    mov     [rel rx_next], ecx
    mfence
    mov     [r8 + REG_RDT], esi
.done:
%endif
    ret

; Only claim the two level-triggered PCI routes used on our PC target.
; The caller owns the boot CPU with interrupts disabled.
net_irq_enable:
%if CONFIG_RTL8139
    cmp     byte [rel backend], NET_RTL8139
    je      .polling
%endif
%if CONFIG_USB_ECM
    cmp     byte [rel backend], NET_USB_ECM
    je      .polling
%endif
%if CONFIG_I219
    cmp     byte [rel backend], NET_I219
    je      .polling
%endif
%if CONFIG_RTL8168H
    cmp     byte [rel backend], NET_RTL8168H
    je      .polling
%endif
    push    rbx
    mov     edi, [rel nic_bdf]
    mov     esi, 0x3c
    call    pci_config_read32
    test    ah, ah                    ; Interrupt pin zero means no INTx.
    jz      .done
    movzx   ebx, al
    cmp     ebx, 10
    jb      .done
    cmp     ebx, 11
    ja      .done
    mov     ecx, ebx
    sub     ecx, 8
    mov     dx, 0x4d1                 ; Slave edge/level control register.
    in      al, dx
    bt      eax, ecx
    jnc     .done
    in      al, PIC_SLAVE_DATA
    bt      eax, ecx
    jnc     .done                     ; A live route belongs to someone else.
    mov     [rel net_irq_line], bl
    mov     edi, [rel nic_bdf]
    mov     esi, PCI_CMD
    call    pci_config_read32
    movzx   edx, ax
    and     edx, ~(1 << 10)
    call    set_command
    mov     ecx, ebx
    sub     ecx, 8
    in      al, PIC_SLAVE_DATA
    btr     eax, ecx
    out     PIC_SLAVE_DATA, al
    in      al, PIC_MASTER_DATA
    and     al, 0xfb
    out     PIC_MASTER_DATA, al
.done:
    pop     rbx
.polling:
    ret

net_irq_disable:
    movzx   ecx, byte [rel net_irq_line]
    test    ecx, ecx
    jz      .done
    sub     ecx, 8
    in      al, PIC_SLAVE_DATA
    bts     eax, ecx
    out     PIC_SLAVE_DATA, al
    mov     byte [rel net_irq_line], 0
    mov     byte [rel net_irq_armed], 0
    jmp     mask_nic_irq
.done:
    ret

; Acknowledge only the source owning this route. The BSP processes the rings.
pci_irq10:
    push    rdi
    mov     edi, 10
    jmp     pci_irq_handler
pci_irq11:
    push    rdi
    mov     edi, 11
pci_irq_handler:
    push    rax
    push    rdx
%if CONFIG_VIRTIO_BLK
    call    virtio_blk_irq_ack
    test    eax, eax
    jnz     .eoi
%endif
    cmp     dil, [rel net_irq_line]
    jne     .eoi
    mov     byte [rel net_irq_armed], 0
    call    mask_nic_irq
.eoi:
    mov     al, PIC_EOI
    out     PIC_SLAVE_CMD, al
    out     PIC_MASTER_CMD, al
    pop     rdx
    pop     rax
    pop     rdi
    jmp     pci_irq_return

mask_nic_irq:
%if CONFIG_VIRTIO_NET
    cmp     byte [rel backend], NET_VIRTIO
    je      virtio_irq_mask
%endif
%if CONFIG_E1000
    mov     rax, [rel nic_mmio]
    mov     dword [rax + REG_IMC], IRQ_RX
    mov     eax, [rax + REG_ICR]
%endif
    ret

net_irq_rearm:
    cmp     byte [rel net_irq_line], 0
    je      .done
    cmp     byte [rel net_irq_armed], 0
    jne     .done
    sub     rsp, 8
    call    net_rx_boundary
    test    eax, eax
    jnz     .pending
    mov     byte [rel net_irq_armed], 1
%if CONFIG_VIRTIO_NET && CONFIG_E1000
    cmp     byte [rel backend], NET_VIRTIO
    jne     .e1000
%endif
%if CONFIG_VIRTIO_NET
    call    virtio_irq_arm
%endif
%if CONFIG_VIRTIO_NET && CONFIG_E1000
    jmp     .recheck
.e1000:
%endif
%if CONFIG_E1000
    mov     rax, [rel nic_mmio]
    mov     dword [rax + REG_IMS], IRQ_RX
%endif
.recheck:
    mfence
    call    net_rx_boundary
.pending:
    add     rsp, 8
    ret
.done:
    xor     eax, eax
    ret

section .rodata
irq_polling: db "RX wakeup: polling", 10, 0
irq_active:  db "RX wakeup: PCI interrupt", 10, 0
raw_only:        db "Raw Ethernet commands require net off.", 10, 0
%if CONFIG_E1000
e1000_driver:    db "Driver: e1000", 10, 0
e1000e_driver:   db "Driver: e1000e", 10, 0
%endif
%if CONFIG_VIRTIO_NET
virtio_driver:   db "Driver: virtio-net", 10, 0
%endif
info_arg:        db "info", 0
recv_arg:        db "recv", 0
%if CONFIG_E1000
no_nic:          db "QEMU e1000 NIC unavailable.", 10, 0
unsupported_bar: db "e1000 BAR0 is outside supported uncached MMIO.", 10, 0
bad_mac:         db "e1000 has no valid station address.", 10, 0
reset_timeout:   db "e1000 reset timed out.", 10, 0
%else
no_supported_nic: db "No supported network adapter.", 10, 0
%endif
link_down_error: db "Ethernet link is down.", 10, 0
payload_read_error: db "Could not read Ethernet payload.", 10, 0
too_large:       db "Ethernet payload exceeds 1500 bytes.", 10, 0
pci_label:       db "PCI: ", 0
mac_label:       db 10, "MAC: ", 0
link_up:         db 10, "Link: up", 10, 0
link_down:       db 10, "Link: down", 10, 0
frame_label:     db "Frame: ", 0
dst_label:       db " bytes", 10, "Destination: ", 0
src_label:       db 10, "Source: ", 0
type_label:      db 10, "EtherType: ", 0
sent_label:      db "Sent ", 0
bytes_label:     db " bytes.", 10, 0
%if CONFIG_INTEL_DMA || CONFIG_VIRTIO_NET || CONFIG_RTL8168H || CONFIG_POLL_NIC
rx_timeout:      db "Ethernet receive timed out.", 10, 0
%endif
invalid_frame:   db "Invalid Ethernet receive descriptor.", 10, 0
tx_busy:         db "Previous transmit is still pending.", 10, 0
tx_timeout:      db "Ethernet transmit timed out.", 10, 0
%if CONFIG_USB_ECM
ecm_driver: db "Driver: USB CDC-ECM", 10, 0
%endif
%if CONFIG_RTL8139
rtl8139_driver: db "Driver: RTL8139", 10, 0
%endif
%if CONFIG_INTEL_DMA || CONFIG_RTL8168H || CONFIG_POLL_NIC
global rx_capacity
rx_capacity:     db "Ethernet receive buffer is too small.", 10, 0
%endif
invalid_tx_size: db "Invalid Ethernet transmit length.", 10, 0
%if CONFIG_INTEL_DMA
intel_no_dma_pages: db "No free DMA pages for the Intel Ethernet adapter.", 10, 0
%endif
%if CONFIG_INTEL_DMA || CONFIG_POLL_NIC
global tx_error
tx_error:        db "Ethernet transmit failed.", 10, 0
%endif

section .bss
alignb 8
%if CONFIG_INTEL_DMA
nic_mmio:    resq 1
dma_pages:   resq PAGES
tx_pending:  resq 1
%endif
destination: resq 1
net_mac:
nic_mac:     resb 6
ether_type:  resw 1
nic_bdf:     resd 1
%if CONFIG_E1000
e1000_pci_id: resd 1
%endif
%if CONFIG_INTEL_DMA
rx_next:     resd 1
tx_next:     resd 1
%endif
net_boot_probe: resb 1
backend:     resb 1

console_frame: resb FRAME_HDR + PAYLOAD_MAX

net_irq_line: resb 1
net_irq_armed: resb 1

%if CONFIG_RTL8168H
%include "rtl8168h.inc"
%endif

%if CONFIG_I219
%include "i219.inc"
%endif
