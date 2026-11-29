; Foreground RFC 1350 client. One transfer at a time, in octet mode.
%define TFTP_PORT          69
%define TFTP_BLOCK_SIZE    512
%define TFTP_MAX_PACKET    (4 + TFTP_BLOCK_SIZE)
%define TFTP_MAX_UPLOAD    (65535 * TFTP_BLOCK_SIZE - 1)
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
%define TFTP_FINAL_ACK     3
%define TFTP_DONE          4
%define TFTP_FINAL_ERROR   5

struc tftp_dally
    .until:     resq 1
    .ip:        resd 1
    .ack:       resd 1
    .port:      resw 1
    .peer_port: resw 1
                resd 1
endstruc

extern copy_operand, parse_lba, acpi_power_poll
extern console_cancel_begin, page_free
extern ramfs_lookup, ramfs_reserve_write, ramfs_publish_write
extern ramfs_not_found, ramfs_filename_length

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
    cmp     dword [rdi], '/ram'
    jne     .bad_local
    cmp     byte [rdi + 4], '/'
    jne     .bad_local
    add     rdi, 5
    cmp     word [rdi], '.'
    je      .bad_local
    cmp     word [rdi], '..'
    jne     .filename_validity
    cmp     byte [rdi + 2], 0
    je      .bad_local
.filename_validity:
    call    ramfs_filename_length
    test    eax, eax
    jz      .bad_local
    mov     r15, rdi
    mov     dword [rel tftp_size], 0
    cmp     r12d, TFTP_PUT
    jne     .request
    mov     rdi, r15
    call    ramfs_lookup
    test    rax, rax
    jz      .missing_file
    cmp     rdx, TFTP_MAX_UPLOAD
    ja      .too_large
    mov     [rel tftp_source], rax
    mov     [rel tftp_size], edx
.request:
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

    call    tftp_transfer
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
.missing_file:
    call    ramfs_not_found
    jmp     .done
.bad_local:
    lea     rdi, [rel tftp_local_error]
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

; r12d = GET or PUT, r15 = local RAM filename.
; Returns zero on success or a printable error.
tftp_transfer:
    push    rbx
    push    rbp
    push    r13
    push    r14
    sub     rsp, 8
    xor     r13d, r13d                 ; Reserved page, or local allocation error.
    xor     r14d, r14d                 ; Nonzero only for a new, unpublished page.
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
    call    acpi_power_poll
    test    eax, eax
    jnz     .abort
    call    console_cancel_check
    test    rax, rax
    jnz     .finish
    call    ip_service
    mov     ebx, eax
    mov     rax, [rel tftp_error]
    test    rax, rax
    jnz     .finish
    cmp     byte [rel tftp_state], TFTP_DONE
    je      .finish
    mov     rax, [rel ip_now]
    cmp     rax, [rel tftp_retry_at]
    jb      .sleep
    cmp     byte [rel tftp_attempts], 0
    je      .timeout
    dec     byte [rel tftp_attempts]
    add     rax, TFTP_RETRY_NS
    mov     [rel tftp_retry_at], rax

    cmp     byte [rel tftp_state], TFTP_FINAL_ACK
    jne     .ports
    call    console_cancel_check
    test    rax, rax
    jnz     .finish
    test    r13, r13
    jnz     .ports
    mov     rdi, r15
    call    ramfs_reserve_write
    mov     r13, rax
    jc      .no_space
    mov     r14, rdx
    jmp     .ports
.no_space:
    mov     byte [rel tftp_state], TFTP_FINAL_ERROR
.ports:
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
    cmp     byte [rel tftp_state], TFTP_FINAL_ERROR
    jne     .submit
    lea     rsi, [rel tftp_no_space]
    mov     ecx, tftp_no_space_length
.submit:
    xor     r8d, r8d
    call    udp_send
    test    eax, eax
    jnz     .sleep
    cmp     byte [rel tftp_state], TFTP_FINAL_ERROR
    je      .allocation_error
    cmp     byte [rel tftp_state], TFTP_FINAL_ACK
    jne     .sleep

    ; The destination is ready and the final ACK is queued. Publish without
    ; another cancellation point or any operation that could fail.
    lea     rsi, [rel tftp_download]
    mov     edx, [rel tftp_size]
    mov     rdi, r13
    mov     rcx, r14
    call    ramfs_publish_write
    xor     r14d, r14d
    call    tftp_remember_ack
    xor     eax, eax
    jmp     .finish
.sleep:
    mov     eax, ebx
    call    ip_wait_rx
    jmp     .wait
.abort:
    lea     rax, [rel interrupted_text]
    jmp     .finish
.timeout:
    cmp     byte [rel tftp_state], TFTP_FINAL_ERROR
    je      .allocation_error
    lea     rax, [rel tftp_timeout]
    jmp     .finish
.allocation_error:
    mov     rax, r13
.finish:
    mov     word [rel tftp_port], 0
    mov     byte [rel tftp_state], 0
    test    r14, r14
    jz      .return
    mov     rbx, rax
    mov     rdi, r13
    call    page_free
    mov     rax, rbx
    jmp     .return
.dally_full:
    lea     rax, [rel tftp_dally_full]
.return:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     rbp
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

; Accept each DATA block once. Re-ACK a duplicate without extending the deadline.
tftp_receive_data:
    cmp     ax, TFTP_DATA
    jne     .ignore
    cmp     esi, TFTP_MAX_PACKET
    ja      .ignore
    cmp     cx, [rel tftp_block]
    jne     .duplicate
    mov     [rel tftp_peer_port], r8w
    sub     esi, 4
    mov     eax, [rel tftp_size]
    lea     edx, [rax + rsi]
    cmp     edx, RAMFS_FILE_MAX
    ja      .too_large
    mov     [rel tftp_size], edx
    lea     r10, [rel tftp_download]
    add     r10, rax
    mov     r11d, esi
    lea     rsi, [rdi + 4]
    mov     rdi, r10
    mov     ecx, r11d
    rep     movsb
    mov     ax, [rel tftp_block]
    rol     ax, 8
    mov     word [rel tftp_packet], TFTP_ACK
    mov     [rel tftp_packet + 2], ax
    mov     dword [rel tftp_packet_size], 4
    inc     word [rel tftp_block]
    cmp     r11d, TFTP_BLOCK_SIZE
    je      tftp_progress
    mov     byte [rel tftp_state], TFTP_FINAL_ACK
    jmp     tftp_progress
.duplicate:
    cmp     word [rel tftp_peer_port], 0
    je      .ignore
    inc     cx
    cmp     cx, [rel tftp_block]
    jne     .ignore
    lea     rsi, [rel tftp_packet]
    mov     ecx, 4
    jmp     tftp_send_reply
.too_large:
    lea     rax, [rel tftp_size_error]
    mov     [rel tftp_error], rax
    lea     rsi, [rel tftp_no_space]
    mov     ecx, tftp_no_space_length
    mov     edx, [rel tftp_peer_ip]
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
    mov     eax, [rel tftp_offset]
    test    cx, cx
    jz      .next
    mov     edx, [rel tftp_packet_size]
    sub     edx, 4
    cmp     edx, TFTP_BLOCK_SIZE
    jb      .complete
    add     eax, edx
    mov     [rel tftp_offset], eax
.next:
    inc     cx
    mov     [rel tftp_block], cx
    rol     cx, 8
    lea     rdi, [rel tftp_packet]
    mov     word [rdi], TFTP_DATA
    mov     [rdi + 2], cx
    add     rdi, 4
    mov     rsi, [rel tftp_source]
    add     rsi, rax
    mov     ecx, [rel tftp_size]
    sub     ecx, eax
    mov     edx, TFTP_BLOCK_SIZE
    cmp     ecx, edx
    cmova   ecx, edx
    lea     eax, [rcx + 4]
    mov     [rel tftp_packet_size], eax
    rep     movsb
    jmp     tftp_progress
.complete:
    mov     byte [rel tftp_state], TFTP_DONE
.ignore:
    ret

tftp_server_error:
    cmp     byte [rel tftp_state], TFTP_DONE
    jae     .ignore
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
    mov     rax, TFTP_DALLY_NS
    add     rax, [rel ip_now]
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
tftp_usage:       db "Usage: tftp get SERVER[:PORT] REMOTE_FILE /ram/LOCAL_FILE", 10
                  db "       tftp put SERVER[:PORT] /ram/LOCAL_FILE REMOTE_FILE", 10, 0
tftp_local_error: db "Expected a valid /ram/NAME.", 10, 0
tftp_name_long:   db "TFTP remote filename is too long.", 10, 0
tftp_bad_server:  db "Invalid TFTP server address or port.", 10, 0
tftp_size_error:  db "TFTP file exceeds the transfer size limit.", 10, 0
tftp_dally_full:  db "Too many recent TFTP downloads. Try again shortly.", 10, 0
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

section .data
tftp_server_error_text: db "TFTP server error: "
tftp_error_message: times TFTP_ERROR_MAX + 2 db 0

section .bss
alignb 8
tftp_dally_slots:     resb TFTP_DALLY_SLOTS * tftp_dally_size
tftp_retry_at:        resq 1
tftp_error:           resq 1
tftp_source:          resq 1
tftp_peer_ip:         resd 1
tftp_packet_size:     resd 1
tftp_size:            resd 1
tftp_offset:          resd 1
tftp_port:            resw 1
tftp_port_cursor:     resw 1
tftp_request_port:    resw 1
tftp_peer_port:       resw 1
tftp_block:           resw 1
tftp_state:           resb 1
tftp_attempts:        resb 1
tftp_packet:          resb TFTP_MAX_PACKET
tftp_download:        resb RAMFS_FILE_MAX
