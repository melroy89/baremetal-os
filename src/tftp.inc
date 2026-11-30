; Foreground RFC 1350 client. One transfer at a time, in octet mode.
%define TFTP_PORT          69
%define TFTP_BLOCK_SIZE    512
%define TFTP_MAX_PACKET    (4 + TFTP_BLOCK_SIZE)
%define TFTP_MAX_FILE    (65535 * TFTP_BLOCK_SIZE - 1)
%define TFTP_RETRY_NS      1000000000
%define TFTP_DALLY_NS      10000000000
%define TFTP_DALLY_SLOTS   16
%define TFTP_ATTEMPTS      6
%define TFTP_ERROR_MAX     96
%define TFTP_RRQ           0x0100      ; Opcodes in wire order.
%define TFTP_WRQ           0x0200
%define TFTP_DATA          0x0300
%define TFTP_ACK           0x0400
%define TFTP_ERROR         0x0500
%define TFTP_GET           1
%define TFTP_PUT           2
%define TFTP_RX_READY      3
%define TFTP_TX_READY      4
%define TFTP_COMMITTING    5
%define TFTP_FINAL_ACK     6
%define TFTP_DONE          7
%define TFTP_FINAL_ERROR   8

struc tftp_dally
    .until:     resq 1
    .ip:        resd 1
    .ack:       resd 1
    .port:      resw 1
    .peer_port: resw 1
                resd 1
endstruc

extern copy_operand, parse_lba, acpi_power_poll
extern console_cancel_begin, console_cancel_pending, interrupted_text
extern vfs_transfer_open, vfs_transfer_read, vfs_transfer_begin, vfs_transfer_append
extern vfs_transfer_commit, vfs_transfer_abort, vfs_transfer_no_space
extern jobs_drain_io

section .text
global command_tftp
command_tftp:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    call    copy_operand
    jc      .usage
    mov     rbx, rsi
    mov     r14, rdi
    lea     rsi, [rel tftp_get_name]
    call    str_eq
    mov     r12d, TFTP_GET
    test    eax, eax
    jnz     .operands
    mov     rdi, r14
    lea     rsi, [rel tftp_put_name]
    call    str_eq
    test    eax, eax
    jz      .usage
    mov     r12d, TFTP_PUT
.operands:
    mov     rdi, rbx
    call    copy_operand
    jc      .usage
    mov     r13, rdi                    ; SERVER[:PORT]
    mov     rdi, rsi
    call    copy_operand
    jc      .usage
    mov     r14, rdi
    mov     rdi, rsi
    call    copy_operand
    jc      .usage
    cmp     byte [rsi], 0
    jne     .usage

    ; Normalize the local and remote operands for both directions.
    cmp     r12d, TFTP_PUT
    jne     .local
    xchg    r14, rdi
.local:
    mov     r15, rdi
    ; Prepare the request before DNS or transfer I/O. Each string is NUL-ended.
    lea     rdi, [rel tftp_packet]
    mov     eax, TFTP_RRQ
    cmp     r12d, TFTP_GET
    je      .opcode
    mov     eax, TFTP_WRQ
.opcode:
    stosw
    mov     rsi, r14
    mov     ecx, TFTP_MAX_PACKET - 2 - 6
.filename:
    lodsb
    stosb
    test    al, al
    jz      .mode
    loop    .filename
    lea     rdi, [rel tftp_name_long]
    jmp     .print
.mode:
    mov     eax, 'octe'
    stosd
    mov     ax, 't'
    stosw
    lea     rax, [rel tftp_packet]
    sub     rdi, rax
    mov     [rel tftp_packet_size], edi
    call    console_cancel_begin
    test    rax, rax
    jnz     .print_error
    mov     rdi, r13
    call    tftp_server
    jc      .print_error
    ; DNS may have started scheduled file I/O before resolving the server.
    ; Finish that request before opening TFTP's synchronous transaction.
    call    jobs_drain_io

    mov     rdi, r15
    cmp     r12d, TFTP_PUT
    je      .open_upload
    call    vfs_transfer_begin
    test    rax, rax
    jnz     .print_error
    mov     eax, TFTP_MAX_FILE
    cmp     edx, eax
    cmova   edx, eax
    mov     [rel tftp_limit], edx
    xor     edx, edx
    jmp     .transfer
.open_upload:
    call    vfs_transfer_open
    test    rax, rax
    jnz     .print_error
    cmp     rdx, TFTP_MAX_FILE
    ja      .too_large
.transfer:
    mov     [rel tftp_size], edx
    call    tftp_transfer
    cmp     r12d, TFTP_PUT
    je      .result
    mov     rbx, rax
    call    vfs_transfer_abort
    test    rax, rax
    cmovz   rax, rbx
.result:
    test    rax, rax
    jnz     .print_error
    cmp     r12d, TFTP_PUT
    je      .uploaded
    lea     rdi, [rel tftp_get_ok]
    jmp     .count
.uploaded:
    lea     rdi, [rel tftp_put_ok]
.count:
    call    console_write_cstr
    mov     edi, [rel tftp_size]
    call    write_u64
    lea     rdi, [rel tftp_bytes]
    jmp     .print
.too_large:
    lea     rdi, [rel tftp_size_error]
    jmp     .print
.usage:
    lea     rdi, [rel tftp_usage]
    jmp     .print
.print_error:
    mov     rdi, rax
.print:
    call    console_write_cstr
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; Parse SERVER[:PORT] and resolve it. Errors return CF with a message in rax.
tftp_server:
    push    rbx
    cmp     dword [rel ip_address], 0
    je      .no_ip
    mov     rbx, rdi
    mov     word [rel tftp_request_port], TFTP_PORT
    mov     rsi, rdi
.port_scan:
    mov     al, [rsi]
    test    al, al
    jz      .address
    inc     rsi
    cmp     al, ':'
    jne     .port_scan
    mov     byte [rsi - 1], 0
    mov     rdi, rsi
    call    parse_lba
    jc      .invalid
    test    rax, rax
    jz      .invalid
    cmp     rax, 65535
    ja      .invalid
    mov     [rel tftp_request_port], ax
.address:
    mov     rdi, rbx
    call    parse_ip
    jc      .dns
    cmp     byte [rdi], 0
    je      .validate
.dns:
    mov     rdi, rbx
    call    dns_lookup
    jc      .done
.validate:
    mov     edi, eax
    call    valid_unicast
    jc      .invalid
    mov     [rel tftp_peer_ip], edi
    call    console_cancel_check
    test    rax, rax
    jnz     .error
    clc
    jmp     .done
.invalid:
    lea     rax, [rel tftp_bad_server]
    jmp     .error
.no_ip:
    lea     rax, [rel no_ip_text]
.error:
    stc
.done:
    pop     rbx
    ret

; r12d = GET or PUT. rbp holds the reserved dally slot for a download.
; Return zero on success or a printable error.
tftp_transfer:
    push    rbx
    push    rbp
    push    r13
    call    timer_ns
    mov     r10, rax
    cmp     r12d, TFTP_GET
    jne     .allocate_port
    xor     ecx, ecx
    call    tftp_dally_find
    mov     rbp, rax
    test    rax, rax
    jz      .dally_full
.allocate_port:
    movzx   ebx, word [rel tftp_port_cursor]
    add     ebx, r10d
.port:
    inc     ebx
    and     ebx, 0x3FFF
    or      ebx, 0xC000
    mov     edi, ebx
    call    udp_port_bound
    test    eax, eax
    jnz     .port
    mov     [rel tftp_port_cursor], bx
    mov     [rel tftp_port], bx
    mov     word [rel tftp_peer_port], 0
    mov     dword [rel tftp_offset], 0
    mov     qword [rel tftp_error], 0
    mov     [rel tftp_state], r12b
    xor     eax, eax
    cmp     r12d, TFTP_PUT
    setne   al                         ; Expect DATA 1 or ACK 0.
    mov     [rel tftp_block], ax
    call    tftp_progress
.wait:
    cmp     byte [rel tftp_state], TFTP_FINAL_ACK
    je      .service                    ; The file is already committed.
    cmp     byte [rel tftp_state], TFTP_FINAL_ERROR
    je      .service
    call    acpi_power_poll
    test    eax, eax
    jnz     .abort
    call    console_cancel_pending
    test    rax, rax
    jnz     .finish
.service:
    call    ip_service
    mov     ebx, eax
    mov     rax, [rel tftp_error]
    test    rax, rax
    jnz     .transport_error
    cmp     byte [rel tftp_state], TFTP_RX_READY
    je      .received_data
    cmp     byte [rel tftp_state], TFTP_TX_READY
    je      .received_ack
    cmp     byte [rel tftp_state], TFTP_DONE
    je      .finish
.send_when_due:
    mov     rax, [rel ip_now]
    cmp     rax, [rel tftp_retry_at]
    jb      .sleep
    cmp     byte [rel tftp_attempts], 0
    je      .timeout
    dec     byte [rel tftp_attempts]
    add     rax, TFTP_RETRY_NS
    mov     [rel tftp_retry_at], rax
    movzx   edx, word [rel tftp_peer_port]
    test    edx, edx
    jnz     .send
    movzx   edx, word [rel tftp_request_port]
.send:
    movzx   eax, word [rel tftp_port]
    shl     eax, 16
    or      edx, eax
    mov     edi, [rel tftp_peer_ip]
    lea     rsi, [rel tftp_packet]
    mov     ecx, [rel tftp_packet_size]
    xor     r8d, r8d
    call    udp_send
    test    eax, eax
    jnz     .sleep
    cmp     byte [rel tftp_state], TFTP_FINAL_ERROR
    je      .local_error
    cmp     byte [rel tftp_state], TFTP_FINAL_ACK
    je      .finish
.sleep:
    mov     eax, ebx
    call    ip_wait_rx_no_io
    jmp     .wait
.received_ack:
    call    tftp_prepare_upload
    test    rax, rax
    jnz     .upload_error
    jmp     .wait
.received_data:
    call    tftp_stage_download
    test    rax, rax
    jz      .wait
    lea     rcx, [rel interrupted_text]
    cmp     rax, rcx
    je      .finish
    mov     r13, rax
    mov     rax, [rel tftp_error]
    test    rax, rax
    jnz     .transport_error
    mov     rax, r13
    call    vfs_transfer_no_space
    lea     rcx, [rel tftp_size_error]
    cmp     r13, rcx
    sete    cl
    or      al, cl
    jmp     .download_error
.upload_error:
    lea     rcx, [rel interrupted_text]
    cmp     rax, rcx
    je      .finish
    mov     r13, rax
    mov     rax, [rel tftp_error]
    test    rax, rax
    jnz     .transport_error
    xor     eax, eax
.download_error:
    ; ERROR 3 for local capacity failures, ERROR 0 for other file errors.
    lea     rsi, [rel tftp_file_error]
    mov     ecx, tftp_file_error_length
    test    eax, eax
    jz      .error_packet
    lea     rsi, [rel tftp_no_space]
    mov     ecx, tftp_no_space_length
.error_packet:
    mov     [rel tftp_packet_size], ecx
    lea     rdi, [rel tftp_packet]
    rep     movsb
    mov     byte [rel tftp_state], TFTP_FINAL_ERROR
    call    tftp_progress
    jmp     .send_when_due
.abort:
    lea     rax, [rel interrupted_text]
    jmp     .finish
.timeout:
    lea     rax, [rel tftp_timeout]
.transport_error:
    cmp     byte [rel tftp_state], TFTP_FINAL_ACK
    je      .saved
    cmp     byte [rel tftp_state], TFTP_FINAL_ERROR
    jne     .finish
.local_error:
    mov     rax, r13
    jmp     .finish
.saved:
    lea     rax, [rel tftp_saved_no_ack]
.finish:
    mov     word [rel tftp_port], 0
    mov     byte [rel tftp_state], 0
    jmp     .return
.dally_full:
    lea     rax, [rel tftp_dally_full]
.return:
    pop     r13
    pop     rbp
    pop     rbx
    ret

; The RX callback is locked out while the foreground owns this DATA block.
tftp_stage_download:
    push    rbx
    mov     ebx, [rel tftp_pending_size]
    mov     eax, [rel tftp_size]
    add     eax, ebx
    cmp     eax, [rel tftp_limit]
    ja      .large
    mov     [rel tftp_size], eax
    lea     rdi, [rel tftp_pending_data]
    mov     esi, ebx
    call    vfs_transfer_append
    test    rax, rax
    jnz     .done
    mov     rax, [rel tftp_error]        ; A lease can be lost during disk I/O.
    test    rax, rax
    jnz     .done
    call    console_cancel_pending
    test    rax, rax
    jnz     .done
    mov     ax, [rel tftp_block]
    rol     ax, 8
    mov     word [rel tftp_packet], TFTP_ACK
    mov     [rel tftp_packet + 2], ax
    mov     dword [rel tftp_packet_size], 4
    inc     word [rel tftp_block]
    cmp     ebx, TFTP_BLOCK_SIZE
    jb      .final
    mov     byte [rel tftp_state], TFTP_GET
    jmp     .progress
.final:
    mov     edx, [rel tftp_size]
    lea     rsi, [rel tftp_commit_check]
    call    vfs_transfer_commit
    test    rax, rax
    jnz     .done
    mov     byte [rel tftp_state], TFTP_FINAL_ACK
    cmp     qword [rel tftp_error], 0
    jne     .progress
    call    tftp_remember_ack
.progress:
    call    tftp_progress
    xor     eax, eax
    jmp     .done
.large:
    lea     rax, [rel tftp_size_error]
.done:
    pop     rbx
    ret

; Device I/O may service packets during staging. Check once more at the
; publication boundary, then let the filesystem finish its ordered commit.
tftp_commit_check:
    sub     rsp, 8
    call    ip_service
    mov     rax, [rel tftp_error]
    test    rax, rax
    jnz     .done
    call    console_cancel_pending
    test    rax, rax
    jnz     .done
    mov     byte [rel tftp_state], TFTP_COMMITTING
.done:
    add     rsp, 8
    ret

; Keep the packet unchanged until ACKed, including retries after TX backpressure.
tftp_prepare_upload:
    push    rbx
    mov     ax, [rel tftp_block]
    rol     ax, 8
    mov     word [rel tftp_packet], TFTP_DATA
    mov     [rel tftp_packet + 2], ax
    mov     ebx, [rel tftp_size]
    sub     ebx, [rel tftp_offset]
    mov     eax, TFTP_BLOCK_SIZE
    cmp     ebx, eax
    cmova   ebx, eax
    test    ebx, ebx
    jz      .ready
    lea     rdi, [rel tftp_packet + 4]
    mov     esi, ebx
    call    vfs_transfer_read
    test    rax, rax
    jnz     .done
.ready:
    lea     eax, [rbx + 4]
    mov     [rel tftp_packet_size], eax
    mov     byte [rel tftp_state], TFTP_PUT
    call    tftp_progress
    xor     eax, eax
.done:
    pop     rbx
    ret

tftp_progress:
    mov     byte [rel tftp_attempts], TFTP_ATTEMPTS
    mov     qword [rel tftp_retry_at], 0
    ret

tftp_withdraw:
    lea     rdi, [rel tftp_dally_slots]
    mov     ecx, TFTP_DALLY_SLOTS * tftp_dally_size / 8
    xor     eax, eax
    rep     stosq
    cmp     word [rel tftp_port], 0
    je      .done
    lea     rax, [rel config_changed]
    mov     [rel tftp_error], rax
.done:
    ret

; UDP callback: rdi = payload, esi = size, edx = source IP,
; r8w = source port, r9w = local port.
tftp_receive:
    cmp     r9w, [rel tftp_port]
    jne     tftp_dally_receive
    cmp     edx, [rel tftp_peer_ip]
    jne     .ignore
    test    r8w, r8w
    jz      .ignore
    cmp     qword [rel tftp_error], 0
    jne     .ignore
    mov     ax, [rel tftp_peer_port]
    test    ax, ax
    jz      .opcode
    cmp     ax, r8w
    jne     .wrong_port
.opcode:
    cmp     esi, 4
    jb      .ignore
    mov     ax, [rdi]
    cmp     ax, TFTP_ERROR
    je      tftp_server_error
    mov     cx, [rdi + 2]
    rol     cx, 8
    cmp     byte [rel tftp_state], TFTP_GET
    je      tftp_receive_data
    cmp     byte [rel tftp_state], TFTP_PUT
    je      tftp_receive_ack
.ignore:
    ret
.wrong_port:
    cmp     esi, 2
    jb      .ignore
    cmp     word [rdi], TFTP_ERROR
    je      .ignore
    lea     rsi, [rel tftp_bad_tid]
    mov     ecx, tftp_bad_tid_length
    jmp     tftp_send_reply

; Queue one DATA block for the foreground. Re-ACK only staged data.
tftp_receive_data:
    cmp     ax, TFTP_DATA
    jne     .ignore
    cmp     esi, TFTP_MAX_PACKET
    ja      .ignore
    cmp     cx, [rel tftp_block]
    jne     .duplicate
    mov     [rel tftp_peer_port], r8w
    sub     esi, 4
    mov     [rel tftp_pending_size], esi
    mov     ecx, esi
    lea     rsi, [rdi + 4]
    lea     rdi, [rel tftp_pending_data]
    rep     movsb
    mov     byte [rel tftp_state], TFTP_RX_READY
    ret
.duplicate:
    cmp     word [rel tftp_packet], TFTP_ACK
    jne     .ignore
    inc     cx
    cmp     cx, [rel tftp_block]
    jne     .ignore
    lea     rsi, [rel tftp_packet]
    mov     ecx, 4
    jmp     tftp_send_reply
.ignore:
    ret

; Only the expected ACK advances an upload. A duplicate ACK cannot cause a send.
tftp_receive_ack:
    cmp     ax, TFTP_ACK
    jne     .ignore
    cmp     esi, 4
    jne     .ignore
    cmp     cx, [rel tftp_block]
    jne     .ignore
    mov     [rel tftp_peer_port], r8w
    test    cx, cx
    jz      .next
    mov     eax, [rel tftp_packet_size]
    sub     eax, 4
    cmp     eax, TFTP_BLOCK_SIZE
    jb      .complete
    add     [rel tftp_offset], eax
.next:
    inc     word [rel tftp_block]
    mov     byte [rel tftp_state], TFTP_TX_READY
    ret
.complete:
    mov     byte [rel tftp_state], TFTP_DONE
.ignore:
    ret

tftp_server_error:
    cmp     byte [rel tftp_state], TFTP_TX_READY
    ja      .ignore
    cmp     esi, 5
    jb      .ignore
    cmp     byte [rdi + rsi - 1], 0
    jne     .ignore
    lea     rsi, [rdi + 4]
    lea     rdi, [rel tftp_error_message]
    mov     ecx, TFTP_ERROR_MAX
.copy:
    lodsb
    test    al, al
    jz      .report
    cmp     al, ' '
    jb      .replace
    cmp     al, '~'
    jbe     .printable
.replace:
    mov     al, '?'
.printable:
    stosb
    loop    .copy
.report:
    mov     ax, 10
    stosw
    lea     rax, [rel tftp_server_error_text]
    mov     [rel tftp_error], rax
.ignore:
    ret

; cx = local port, or zero to find a reusable slot. r10 = current time.
; Return a matching slot in rax, or zero. Only rax and r11 are clobbered.
tftp_dally_find:
    lea     rax, [rel tftp_dally_slots]
    mov     r11d, TFTP_DALLY_SLOTS
.next:
    cmp     [rax + tftp_dally.until], r10
    jbe     .expired
    cmp     [rax + tftp_dally.port], cx
    je      .found
    jmp     .advance
.expired:
    test    cx, cx
    jz      .found
.advance:
    add     rax, tftp_dally_size
    dec     r11d
    jnz     .next
    xor     eax, eax
.found:
    ret

; rbp is the slot made available before this download started.
tftp_remember_ack:
    mov     ax, [rel tftp_port]
    mov     [rbp + tftp_dally.port], ax
    mov     ax, [rel tftp_peer_port]
    mov     [rbp + tftp_dally.peer_port], ax
    mov     eax, [rel tftp_peer_ip]
    mov     [rbp + tftp_dally.ip], eax
    mov     eax, [rel tftp_packet]
    mov     [rbp + tftp_dally.ack], eax
    sub     rsp, 8
    call    timer_ns
    add     rsp, 8
    mov     rcx, TFTP_DALLY_NS
    add     rax, rcx
    mov     [rbp + tftp_dally.until], rax
    ret

tftp_dally_receive:
    cmp     esi, 4
    jb      .ignore
    cmp     esi, TFTP_MAX_PACKET
    jae     .ignore
    cmp     word [rdi], TFTP_DATA
    jne     .ignore
    mov     ecx, r9d
    mov     r10, [rel ip_now]
    sub     rsp, 8
    call    tftp_dally_find
    add     rsp, 8
    test    rax, rax
    jz      .ignore
    cmp     edx, [rax + tftp_dally.ip]
    jne     .ignore
    mov     cx, [rdi + 2]
    cmp     cx, [rax + tftp_dally.ack + 2]
    jne     .ignore
    cmp     r8w, [rax + tftp_dally.peer_port]
    jne     tftp_receive.wrong_port
    lea     rsi, [rax + tftp_dally.ack]
    mov     ecx, 4
    jmp     tftp_send_reply
.ignore:
    ret

; Send a reply to the packet's IP and UDP port, from its local port.
tftp_send_reply:
    mov     edi, edx
    mov     edx, r9d
    shl     edx, 16
    or      edx, r8d
    xor     r8d, r8d
    jmp     udp_send

section .rodata
tftp_get_name:    db "get", 0
tftp_put_name:    db "put", 0
tftp_usage:       db "Usage: tftp get SERVER[:PORT] REMOTE_FILE LOCAL_PATH", 10
                  db "       tftp put SERVER[:PORT] LOCAL_PATH REMOTE_FILE", 10, 0
tftp_name_long:   db "TFTP remote filename is too long.", 10, 0
tftp_bad_server:  db "Invalid TFTP server address or port.", 10, 0
tftp_size_error:  db "TFTP file exceeds the transfer size limit.", 10, 0
tftp_dally_full:  db "Too many recent TFTP downloads. Try again shortly.", 10, 0
tftp_saved_no_ack: db "File saved, but TFTP could not send the final ACK.", 10, 0
tftp_timeout:     db "TFTP transfer timed out.", 10, 0
tftp_get_ok:      db "TFTP received ", 0
tftp_put_ok:      db "TFTP sent ", 0
tftp_bytes:       db " bytes.", 10, 0
tftp_bad_tid:     dw TFTP_ERROR, 0x0500
                  db "Unknown transfer ID", 0
tftp_bad_tid_length equ $ - tftp_bad_tid
tftp_no_space:    dw TFTP_ERROR, 0x0300
                  db "Allocation exceeded", 0
tftp_no_space_length equ $ - tftp_no_space
tftp_file_error:  dw TFTP_ERROR, 0
                  db "Local file transfer failed", 0
tftp_file_error_length equ $ - tftp_file_error

section .data
tftp_server_error_text: db "TFTP server error: "
tftp_error_message: times TFTP_ERROR_MAX + 2 db 0

section .bss
alignb 8
tftp_dally_slots:     resb TFTP_DALLY_SLOTS * tftp_dally_size
tftp_retry_at:        resq 1
tftp_error:           resq 1
tftp_peer_ip:         resd 1
tftp_packet_size:     resd 1
tftp_size:            resd 1
tftp_limit:           resd 1
tftp_pending_size:    resd 1
tftp_offset:          resd 1
tftp_port:            resw 1
tftp_port_cursor:     resw 1
tftp_request_port:    resw 1
tftp_peer_port:       resw 1
tftp_block:           resw 1
tftp_state:           resb 1
tftp_attempts:        resb 1
tftp_packet:          resb TFTP_MAX_PACKET
tftp_pending_data:    resb TFTP_BLOCK_SIZE
