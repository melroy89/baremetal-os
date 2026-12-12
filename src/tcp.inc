; One active IPv4 stream on the BSP. Applications own the transmit bytes
; until acknowledged. RX and timers never enter the VFS, even if a disk
; operation calls ip_service while the application is draining the ring.
%define TCP_HEADER      20
%define TCP_MSS         (IP_MTU - IP_HEADER - TCP_HEADER)
; Leave RX descriptors for control traffic on eight-entry NIC rings.
%define TCP_WINDOW      8192
%define TCP_MASK        (TCP_WINDOW - 1)
%define TCP_RTO         1000000000
%define TCP_IDLE_NS     12000000000
%define TCP_LINGER_NS   120000000000
%define TCP_FIN         0x01
%define TCP_SYN         0x02
%define TCP_RST         0x04
%define TCP_PSH         0x08
%define TCP_ACK         0x10
%define TCP_SYN_SENT    1
%define TCP_CONNECTED   2
%define TCP_CLOSING     3
%define TCP_LINGER      4                ; FIN-WAIT-2 or TIME-WAIT per tcp_fin_rx.

section .bss
alignb 8
tcp_port_cursor: resw 1
alignb 8
tcp_begin:
tcp_error:       resq 1
tcp_tx_data:     resq 1
tcp_retry_at:    resq 1
tcp_deadline:    resq 1
tcp_peer_ip:     resd 1
tcp_ports:       resd 1                ; Source and destination in wire order.
tcp_una:         resd 1                ; First unacknowledged sequence number.
tcp_next:        resd 1                ; Next sequence number to send.
tcp_left:        resd 1                ; Includes the unacknowledged prefix.
tcp_mss:         resd 1
tcp_peer_window: resd 1
tcp_read_seq:    resd 1                ; First unread application byte.
tcp_write_seq:   resd 1                ; First gap, excluding FIN.
tcp_advertised:  resd 1                ; Read cursor at the last window update.
tcp_fin_seq:     resd 1
tcp_state:       resb 1
tcp_backoff:     resb 1
tcp_ack_due:     resb 1
tcp_fin_pending: resb 1
tcp_fin_rx:      resb 1
tcp_fin_tx:      resb 1
alignb 8
tcp_present:     resb TCP_WINDOW
tcp_end:
tcp_rx:          resb TCP_WINDOW
tcp_packet:      resb IP_MTU - IP_HEADER

section .text
; edi = IPv4 peer, edx = port, rsi/ecx = immutable request bytes and size.
; The first ip_service resolves the next hop and starts the handshake.
tcp_connect:
    push    rbx
    mov     ebx, edi
    mov     r8, rsi
    mov     r9d, ecx
    lea     rdi, [rel tcp_begin]
    mov     ecx, (tcp_end - tcp_begin) / 8
    xor     eax, eax
    rep     stosq
    mov     [rel tcp_peer_ip], ebx
    rol     dx, 8
    mov     [rel tcp_ports + 2], dx
    mov     [rel tcp_tx_data], r8
    mov     [rel tcp_left], r9d
    mov     dword [rel tcp_mss], 536   ; IPv4 default without an MSS option.
    call    timer_ns
    mov     [rel ip_now], rax
    mov     rbx, rax
    call    random_word
    jnc     .seed
    ; A numeric address also works on older CPUs without RDRAND.
    rdtsc
    xor     eax, edx
    xor     eax, [rel net_mac + 2]
.seed:
    xor     eax, ebx
    cmp     word [rel tcp_port_cursor], 0
    jne     .port
    mov     [rel tcp_port_cursor], ax
.port:
    movzx   edx, word [rel tcp_port_cursor]
    inc     edx
    or      dx, 0xC000
    mov     [rel tcp_port_cursor], dx
    rol     dx, 8
    mov     [rel tcp_ports], dx
    mov     [rel tcp_una], eax
    mov     [rel tcp_next], eax
    mov     byte [rel tcp_state], TCP_SYN_SENT
    pop     rbx
tcp_progress:
    mov     rax, TCP_IDLE_NS
    add     rax, [rel ip_now]
    mov     [rel tcp_deadline], rax
    ret

tcp_withdraw:
    cmp     byte [rel tcp_state], 0
    je      .done
    mov     byte [rel tcp_state], 0
    lea     rax, [rel config_changed]
    mov     [rel tcp_error], rax
.done:
    ret

; edi = flags, esi = sequence, edx = request payload length. Only a
; submitted packet advances SND.NXT. Return nonzero for ARP or TX pressure.
tcp_emit:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12d, edi
    mov     r13d, esi
    mov     r14d, edx
    mov     edi, [rel tcp_peer_ip]
    xor     esi, esi
    call    route_mac
    jc      .blocked
    mov     r15, rax
    lea     rbx, [rel tcp_packet]
    mov     eax, [rel tcp_ports]
    mov     [rbx], eax
    bswap   r13d
    mov     [rbx + 4], r13d
    movzx   eax, byte [rel tcp_fin_rx]
    add     eax, [rel tcp_write_seq]
    bswap   eax
    mov     [rbx + 8], eax
    mov     byte [rbx + 12], 0x50
    mov     [rbx + 13], r12b
    mov     eax, TCP_WINDOW
    sub     eax, [rel tcp_write_seq]
    add     eax, [rel tcp_read_seq]
    rol     ax, 8
    mov     [rbx + 14], ax
    mov     dword [rbx + 16], 0
    lea     rdi, [rbx + TCP_HEADER]
    test    r12b, TCP_SYN
    jz      .payload
    mov     byte [rbx + 12], 0x60
    mov     word [rdi], 0x0402         ; MSS, four bytes.
    mov     ax, TCP_MSS
    rol     ax, 8
    mov     [rdi + 2], ax
    add     rdi, 4
.payload:
    mov     rsi, [rel tcp_tx_data]
    mov     ecx, r14d
    rep     movsb
    sub     rdi, rbx
    mov     r14d, edi
    mov     rdi, rbx
    mov     esi, r14d
    mov     edx, [rel ip_address]
    mov     ecx, [rel tcp_peer_ip]
    call    tcp_checksum
    mov     [rbx + 16], ax
    mov     edi, [rel tcp_peer_ip]
    mov     esi, 6
    mov     rdx, rbx
    mov     ecx, r14d
    mov     r8, r15
    call    ipv4_send
    test    rax, rax
    jnz     .blocked
    mov     byte [rel tcp_ack_due], 0
    mov     edx, [rel tcp_read_seq]
    mov     [rel tcp_advertised], edx
    jmp     .done
.blocked:
    mov     eax, 1
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; One segment in flight. Back off retransmissions independently of RX
; progress. A pure ACK or window update does not restart the send timer.
tcp_tick:
    cmp     byte [rel tcp_state], 0
    je      .out
    cmp     qword [rel tcp_error], 0
    jne     .out
    mov     rax, [rel ip_now]
    cmp     rax, [rel tcp_deadline]
    jae     .expired
    cmp     byte [rel tcp_state], TCP_LINGER
    je      .ack
    mov     esi, [rel tcp_una]
    mov     edx, [rel tcp_next]
    sub     edx, esi
    jz      .new
    cmp     rax, [rel tcp_retry_at]
    jb      .ack
    cmp     byte [rel tcp_backoff], 4
    jae     .timeout
.new:
    cmp     byte [rel tcp_state], TCP_SYN_SENT
    je      .syn
    cmp     dword [rel tcp_left], 0
    je      .close
    test    edx, edx
    jnz     .data
    mov     edx, [rel tcp_peer_window]
    test    edx, edx
    jnz     .limit
    cmp     rax, [rel tcp_retry_at]
    jb      .ack
    mov     edx, 1                     ; One-byte zero-window probe.
.limit:
    cmp     edx, [rel tcp_mss]
    cmova   edx, [rel tcp_mss]
    cmp     edx, [rel tcp_left]
    cmova   edx, [rel tcp_left]
.data:
    mov     edi, TCP_ACK | TCP_PSH
    lea     eax, [rsi + rdx]
    jmp     .send
.syn:
    mov     edi, TCP_SYN
    jmp     .control
.close:
    cmp     byte [rel tcp_state], TCP_CLOSING
    jne     .ack
    test    edx, edx
    jnz     .fin
    cmp     byte [rel tcp_fin_tx], 0
    jne     .ack
.fin:
    mov     edi, TCP_FIN | TCP_ACK
.control:
    lea     eax, [rsi + 1]
    xor     edx, edx
.send:
    push    rax
    call    tcp_emit
    test    eax, eax
    pop     rax
    jnz     .out
    mov     [rel tcp_next], eax
    cmp     byte [rel tcp_state], TCP_CLOSING
    jne     .retry
    cmp     dword [rel tcp_left], 0
    jne     .retry
    mov     byte [rel tcp_fin_tx], 1
.retry:
    movzx   ecx, byte [rel tcp_backoff]
    inc     byte [rel tcp_backoff]
    mov     eax, TCP_RTO
    shl     rax, cl
    add     rax, [rel ip_now]
    mov     [rel tcp_retry_at], rax
.out:
    ret
.ack:
    cmp     byte [rel tcp_ack_due], 0
    je      .out
    mov     edi, TCP_ACK
    mov     esi, [rel tcp_next]
    xor     edx, edx
    jmp     tcp_emit
.expired:
    cmp     byte [rel tcp_state], TCP_LINGER
    jne     .timeout
    mov     byte [rel tcp_state], 0
    ret
.timeout:
    lea     rax, [rel tcp_timeout]
    mov     [rel tcp_error], rax
    ret

; Parse the options of a SYN-ACK. Ignore unfamiliar well-formed options.
; rdi..rsi = options. A valid MSS can only lower the interface limit.
tcp_options:
    mov     edx, 536
.next:
    cmp     rdi, rsi
    jae     .done
    movzx   eax, byte [rdi]
    test    eax, eax
    jz      .done
    cmp     al, 1
    je      .nop
    lea     rcx, [rdi + 2]
    cmp     rcx, rsi
    ja      .bad
    movzx   ecx, byte [rdi + 1]
    cmp     ecx, 2
    jb      .bad
    add     rdi, rcx
    cmp     rdi, rsi
    ja      .bad
    cmp     al, 2
    jne     .next
    cmp     ecx, 4
    jne     .bad
    movzx   edx, word [rdi - 2]
    rol     dx, 8
    test    edx, edx
    jz      .bad
    mov     ecx, TCP_MSS
    cmp     edx, ecx
    cmova   edx, ecx
    jmp     .next
.nop:
    inc     rdi
    jmp     .next
.bad:
    stc
    ret
.done:
    mov     [rel tcp_mss], edx
    clc
    ret

; Incoming validated IPv4 payload. Sequence comparisons use signed deltas
; modulo 2^32. All windows are smaller than half the sequence space.
tcp_receive:
    cmp     byte [rel tcp_state], 0
    je      .ignore
    cmp     qword [rel tcp_error], 0
    jne     .ignore
    cmp     esi, TCP_HEADER
    jb      .ignore
    cmp     edx, [rel tcp_peer_ip]
    jne     .ignore
    cmp     ecx, [rel ip_address]
    jne     .ignore
    mov     eax, [rdi]
    rol     eax, 16
    cmp     eax, [rel tcp_ports]
    jne     .ignore
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    mov     r12d, esi
    call    tcp_checksum
    test    ax, ax
    jnz     .done
    movzx   eax, byte [rbx + 12]
    shr     eax, 4
    shl     eax, 2
    cmp     eax, TCP_HEADER
    jb      .done
    sub     r12d, eax
    jc      .done
    lea     r10, [rbx + rax]           ; Payload.
    mov     r13d, [rbx + 4]
    bswap   r13d
    mov     r14d, [rbx + 8]
    bswap   r14d
    movzx   r15d, byte [rbx + 13]
    cmp     byte [rel tcp_state], TCP_SYN_SENT
    jne     .established
    test    r15b, TCP_ACK
    jz      .done
    cmp     r14d, [rel tcp_next]
    jne     .done
    cmp     r14d, [rel tcp_una]
    je      .done                      ; No SYN was submitted yet.
    test    r15b, TCP_RST
    jnz     .refused
    test    r15b, TCP_FIN
    jnz     .done
    test    r15b, TCP_SYN
    jz      .done
    lea     rdi, [rbx + TCP_HEADER]
    mov     rsi, r10
    call    tcp_options
    jc      .done
    inc     r13d
    mov     [rel tcp_write_seq], r13d
    mov     [rel tcp_read_seq], r13d
    mov     byte [rel tcp_state], TCP_CONNECTED
    mov     byte [rel tcp_ack_due], 1
    jmp     .acknowledged
.established:
    movzx   eax, byte [rel tcp_fin_rx]
    add     eax, [rel tcp_write_seq]
    mov     edx, r13d
    sub     edx, eax
    test    r15b, TCP_RST
    jz      .check_sequence
    cmp     byte [rel tcp_state], TCP_LINGER
    je      .done
    test    edx, edx
    jnz     .ack
    lea     rax, [rel tcp_reset]
    jmp     .error
.check_sequence:
    ; A retransmitted SYN-ACK or a hole elicits the current cumulative ACK.
    test    r15b, TCP_SYN
    jnz     .ack
    test    r15b, TCP_ACK
    jz      .done
    test    edx, edx
    jz      .check_ack
    js      .overlap
    mov     eax, TCP_WINDOW
    sub     eax, [rel tcp_write_seq]
    add     eax, [rel tcp_read_seq]
    cmp     edx, eax
    jae     .ack
    jmp     .check_ack
.overlap:
    add     edx, r12d
    mov     eax, r15d
    and     eax, TCP_FIN
    add     edx, eax
    test    edx, edx
    jle     .ack
.check_ack:
    mov     eax, r14d
    sub     eax, [rel tcp_next]
    test    eax, eax
    jg      .ack                       ; ACK for bytes never sent.
    mov     eax, r14d
    sub     eax, [rel tcp_una]
    js      .payload
    jz      .window
    cmp     dword [rel tcp_left], 0
    je      .acknowledged              ; Local FIN.
    sub     [rel tcp_left], eax
    add     [rel tcp_tx_data], rax
.acknowledged:
    mov     [rel tcp_una], r14d
    mov     byte [rel tcp_backoff], 0
    call    tcp_progress
.window:
    movzx   eax, word [rbx + 14]
    rol     ax, 8
    test    eax, eax
    jnz     .opened
    cmp     byte [rel tcp_backoff], 0
    jne     .save_window
    mov     rdx, [rel ip_now]
    add     rdx, TCP_RTO
    mov     [rel tcp_retry_at], rdx
    jmp     .save_window
.opened:
    cmp     dword [rel tcp_peer_window], 0
    jne     .save_window
    mov     qword [rel tcp_retry_at], 0
.save_window:
    mov     [rel tcp_peer_window], eax
.payload:
    test    r12d, r12d
    jnz     .queue
    test    r15b, TCP_FIN
    jz      .done
.queue:
    cmp     byte [rel tcp_fin_rx], 0
    jne     .ack
    cmp     byte [rel tcp_state], TCP_LINGER
    je      .late_fin
    call    tcp_queue
.ack:
    mov     byte [rel tcp_ack_due], 1
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
.ignore:
    ret
.late_fin:
    ; Only a FIN at RCV.NXT is still outstanding. The application no
    ; longer owns a receive buffer once its active close was acknowledged.
    test    r15b, TCP_FIN
    jz      .ack
    add     r13d, r12d
    cmp     r13d, [rel tcp_write_seq]
    jne     .ack
    mov     byte [rel tcp_fin_rx], 1
    call    tcp_linger
    jmp     .ack
.refused:
    lea     rax, [rel tcp_refused]
.error:
    mov     [rel tcp_error], rax
    mov     byte [rel tcp_state], 0
    jmp     .done

; r10/r12d = payload/size, r13d = first sequence, r15b = flags.
; Keep the first copy of each in-window byte. Advance the cumulative ACK
; only across a contiguous prefix. An out-of-order FIN waits for its gap.
tcp_queue:
    mov     edi, [rel tcp_write_seq]
    mov     esi, [rel tcp_read_seq]
    add     esi, TCP_WINDOW             ; Exclusive right edge.
    test    r15b, TCP_FIN
    jz      .clip
    cmp     byte [rel tcp_fin_pending], 0
    jne     .clip
    lea     eax, [r13 + r12]
    mov     edx, eax
    sub     edx, edi
    js      .clip
    mov     edx, eax
    sub     edx, esi
    jns     .clip
    mov     [rel tcp_fin_seq], eax
    mov     byte [rel tcp_fin_pending], 1
.clip:
    cmp     byte [rel tcp_fin_pending], 0
    je      .prefix
    mov     esi, [rel tcp_fin_seq]
.prefix:
    mov     eax, edi
    sub     eax, r13d
    test    eax, eax
    jle     .right
    ; A previous segment already supplied these bytes, possibly across wrap.
    cmp     eax, r12d
    jae     .advance
    add     r10, rax
    sub     r12d, eax
    mov     r13d, edi
.right:
    mov     eax, esi
    sub     eax, r13d
    test    eax, eax
    jle     .advance
    cmp     r12d, eax
    cmova   r12d, eax
    test    r12d, r12d
    jz      .advance
    lea     r8, [rel tcp_present]
    lea     r9, [rel tcp_rx]
.copy:
    mov     eax, r13d
    and     eax, TCP_MASK
    cmp     byte [r8 + rax], 0
    jne     .next
    mov     dl, [r10]
    mov     [r9 + rax], dl
    mov     byte [r8 + rax], 1
.next:
    inc     r10
    inc     r13d
    dec     r12d
    jnz     .copy
.advance:
    lea     r8, [rel tcp_present]
.scan:
    cmp     edi, esi
    je      .edge
    mov     eax, edi
    and     eax, TCP_MASK
    cmp     byte [r8 + rax], 0
    je      .progress
    mov     byte [r8 + rax], 0
    inc     edi
    jmp     .scan
.edge:
    cmp     byte [rel tcp_fin_pending], 0
    je      .progress
    mov     byte [rel tcp_fin_rx], 1
    jmp     .update
.progress:
    cmp     edi, [rel tcp_write_seq]
    je      .done
.update:
    mov     [rel tcp_write_seq], edi
    jmp     tcp_progress
.done:
    ret

; Check for a pending transfer failure, including when a disk commit
; already deferred normal shell cancellation.
tcp_check:
    mov     rax, [rel tcp_error]
    test    rax, rax
    jnz     .done
    sub     rsp, 8
    call    acpi_power_poll
    add     rsp, 8
    test    eax, eax
    jz      console_cancel_pending
    lea     rax, [rel interrupted_text]
.done:
    ret

; Return an unread span in rdi/esi (zero length at EOF), or a diagnostic
; in rax. The bytes remain pinned until tcp_consume, including across nested
; network polls during disk writes. Foreground transfers own the VFS.
tcp_read:
    push    rbx
.wait:
    call    ip_service
    mov     ebx, eax
    call    tcp_check
    test    rax, rax
    jnz     .done
    mov     edx, [rel tcp_read_seq]
    mov     esi, [rel tcp_write_seq]
    sub     esi, edx
    jnz     .data
    cmp     byte [rel tcp_fin_rx], 0
    jne     .done
    mov     eax, ebx
    call    ip_wait_rx_no_io
    jmp     .wait
.data:
    and     edx, TCP_MASK
    mov     ecx, TCP_WINDOW
    sub     ecx, edx
    cmp     esi, ecx
    cmova   esi, ecx
    lea     rdi, [rel tcp_rx]
    add     rdi, rdx
.done:
    pop     rbx
    ret

; edi = bytes consumed. Avoid an extra ACK for every short span. Reopen
; the window after draining at least one full segment or on the next ACK.
tcp_consume:
    add     [rel tcp_read_seq], edi
    cmp     byte [rel tcp_fin_rx], 0
    jne     .done
    mov     eax, [rel tcp_read_seq]
    sub     eax, [rel tcp_advertised]
    cmp     eax, TCP_MSS
    jb      .done
    mov     byte [rel tcp_ack_due], 1
.done:
    ret

; A framed response can finish before the remote FIN. Wait for the ACK
; of our FIN and retain the last tuple to ACK a delayed or repeated FIN.
; Each active open uses a fresh port.
tcp_close:
    mov     rax, [rel tcp_error]
    test    rax, rax
    jnz     .error
    push    rbx
    mov     byte [rel tcp_state], TCP_CLOSING
.wait:
    call    ip_service
    mov     ebx, eax
    call    tcp_check
    test    rax, rax
    jnz     .done
    mov     edx, [rel tcp_write_seq]
    cmp     edx, [rel tcp_read_seq]
    jne     .extra
    cmp     byte [rel tcp_fin_tx], 0
    je      .idle
    mov     edx, [rel tcp_una]
    cmp     edx, [rel tcp_next]
    jne     .idle
    cmp     byte [rel tcp_ack_due], 0
    jne     .idle
    pop     rbx
    jmp     tcp_linger
.extra:
    lea     rax, [rel tcp_extra]
.done:
    pop     rbx
.error:
    ret
.idle:
    mov     eax, ebx
    call    ip_wait_rx_no_io
    jmp     .wait

tcp_linger:
    mov     byte [rel tcp_state], TCP_LINGER
    mov     rdx, TCP_LINGER_NS
    add     rdx, [rel ip_now]
    mov     [rel tcp_deadline], rdx
    ret

tcp_abort:
    cmp     byte [rel tcp_state], TCP_CONNECTED
    jb      .clear
    cmp     byte [rel tcp_state], TCP_LINGER
    je      .clear
    mov     edi, TCP_RST | TCP_ACK
    mov     esi, [rel tcp_next]
    xor     edx, edx
    sub     rsp, 8
    call    tcp_emit
    add     rsp, 8
.clear:
    mov     byte [rel tcp_state], 0
    ret

section .rodata
tcp_timeout: db "TCP transfer timed out.", 10, 0
tcp_refused: db "TCP connection refused.", 10, 0
tcp_reset:   db "TCP connection reset.", 10, 0
tcp_extra:   db "Unexpected data after response.", 10, 0
