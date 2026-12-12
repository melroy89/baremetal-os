; Foreground HTTP/1.x downloads. The parser consumes arbitrary TCP spans.
; Only complete 200 responses reach the VFS publication boundary.
%define HTTP_STATUS       0
%define HTTP_FIELDS       1
%define HTTP_FIXED        2
%define HTTP_CLOSE        3
%define HTTP_CHUNK_SIZE   4
%define HTTP_CHUNK_DATA   5
%define HTTP_CHUNK_END    6
%define HTTP_TRAILERS     7
%define HTTP_DONE         8
%define HTTP_LINE_MAX     4096
%define HTTP_FIELDS_MAX   16384

section .text
global command_http
command_http:
    push    rbx
    push    r12
    push    r13
    call    copy_operand
    jc      .usage
    cmp     dword [rdi], 'get'
    jne     .usage
    mov     rdi, rsi
    call    copy_operand
    jc      .usage
    mov     r12, rdi
    mov     rdi, rsi
    call    copy_operand
    jc      .usage
    cmp     byte [rsi], 0
    jne     .usage
    mov     r13, rdi
    mov     rdi, r12
    call    http_url
    test    rax, rax
    jnz     .error
    call    console_cancel_begin
    test    rax, rax
    jnz     .error
    cmp     dword [rel ip_address], 0
    je      .offline
    lea     rdi, [rel http_host]
    call    parse_ip
    jc      .resolve
    cmp     byte [rdi], 0
    je      .address
.resolve:
    lea     rdi, [rel http_host]
    call    dns_lookup
    jc      .error
.address:
    mov     edi, eax
    call    valid_unicast
    jc      .url
    mov     r12d, edi
    call    jobs_drain_io
    mov     rdi, r13
    call    vfs_transfer_begin
    test    rax, rax
    jnz     .error
    lea     rdi, [rel http_begin]
    mov     ecx, (http_end - http_begin) / 8
    rep     stosq
    mov     [rel http_limit], edx
    cmp     dword [rel ip_address], 0
    je      .withdrawn
    mov     edi, r12d
    mov     edx, [rel http_port]
    lea     rsi, [rel http_request]
    mov     ecx, [rel http_request_size]
    call    tcp_connect
    call    http_download
    mov     rbx, rax
    test    rax, rax
    jz      .release
    call    tcp_abort
    jmp     .release
.withdrawn:
    lea     rbx, [rel config_changed]
.release:
    call    vfs_transfer_abort
    test    rax, rax
    jnz     .error
    test    rbx, rbx
    jnz     .transfer_error
    lea     rdi, [rel http_ok]
    call    console_write_cstr
    mov     edi, [rel http_count]
    call    write_u64
    lea     rdi, [rel http_bytes]
    jmp     .print
.transfer_error:
    mov     rdi, rbx
    lea     rax, [rel http_bad_status]
    cmp     rdi, rax
    jne     .print
    call    console_write_cstr
    mov     edi, [rel http_status]
    call    write_u64
    mov     edi, 10
    call    console_putc
    jmp     .done
.usage:
    lea     rdi, [rel http_usage]
    jmp     .print
.offline:
    lea     rdi, [rel no_ip_text]
    jmp     .print
.url:
    lea     rdi, [rel http_bad_url]
    jmp     .print
.error:
    mov     rdi, rax
.print:
    call    console_write_cstr
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; Parse a plain HTTP URL. Copy the original authority into Host, retaining
; an explicit port. Request target and authority share one shell operand.
http_url:
    mov     eax, [rdi]
    or      eax, 0x20202020
    cmp     eax, 'http'
    jne     .bad
    mov     al, [rdi + 4]
    or      al, 32
    cmp     al, 's'
    je      .tls
    cmp     byte [rdi + 4], ':'
    jne     .bad
    cmp     word [rdi + 5], '//'
    jne     .bad
    add     rdi, 7
    mov     r8, rdi
    lea     r9, [rel http_host]
    xor     ecx, ecx
.host:
    mov     al, [rdi]
    test    al, al
    jz      .authority
    cmp     al, '/'
    je      .authority
    cmp     al, '?'
    je      .authority
    cmp     al, ':'
    je      .authority
    cmp     ecx, DNS_NAME - 1
    jae     .bad
    cmp     al, '.'
    je      .character
    cmp     al, '-'
    je      .character
    lea     edx, [rax - '0']
    cmp     dl, 9
    jbe     .character
    mov     dl, al
    or      dl, 32
    sub     dl, 'a'
    cmp     dl, 25
    ja      .bad
.character:
    mov     [r9 + rcx], al
    inc     rdi
    inc     ecx
    jmp     .host
.authority:
    test    ecx, ecx
    jz      .bad
    mov     byte [r9 + rcx], 0
    mov     edx, 80
    cmp     al, ':'
    jne     .target
    inc     rdi
    xor     edx, edx
.port:
    movzx   eax, byte [rdi]
    sub     eax, '0'
    cmp     eax, 9
    ja      .port_end
    imul    edx, edx, 10
    add     edx, eax
    cmp     edx, 65535
    ja      .bad
    inc     rdi
    jmp     .port
.port_end:
    test    edx, edx
    jz      .bad
.target:
    mov     [rel http_port], edx
    mov     r9, rdi
    mov     rsi, rdi
    lea     rdi, [rel http_request]
    mov     eax, 'GET '
    stosd
    cmp     byte [rsi], '/'
    je      .path
    cmp     byte [rsi], '?'
    je      .slash
    cmp     byte [rsi], 0
    jne     .bad
.slash:
    mov     al, '/'
    stosb
.path:
    lodsb
    test    al, al
    jz      .version
    cmp     al, '!'
    jb      .bad
    cmp     al, '~'
    ja      .bad
    cmp     al, '#'
    je      .bad
    cmp     al, 0x5C
    je      .bad
    stosb
    jmp     .path
.version:
    lea     rsi, [rel http_version]
    mov     ecx, http_version_len
    rep     movsb
    mov     rsi, r8
    mov     rcx, r9
    sub     rcx, r8
    rep     movsb
    lea     rsi, [rel http_options]
    mov     ecx, http_options_len
    rep     movsb
    lea     rax, [rel http_request]
    sub     rdi, rax
    mov     [rel http_request_size], edi
    xor     eax, eax
    ret
.bad:
    lea     rax, [rel http_bad_url]
    ret
.tls:
    lea     rax, [rel http_no_tls]
    ret

http_download:
    push    rbx
.read:
    call    tcp_read
    test    rax, rax
    jnz     .done
    test    esi, esi
    jz      .eof
    mov     ebx, esi
    call    http_parse
    test    rax, rax
    jnz     .done
    mov     edi, ebx
    call    tcp_consume
    cmp     byte [rel http_state], HTTP_DONE
    jne     .read
    jmp     .finish
.eof:
    cmp     byte [rel http_state], HTTP_CLOSE
    jne     .short
.finish:
    ; An empty final chunk also flushes a partially filled ext2 block.
    lea     rdi, [rel http_sector]
    mov     esi, [rel http_used]
    call    vfs_transfer_append
    test    rax, rax
    jnz     .done
    call    tcp_close
    test    rax, rax
    jnz     .done
    mov     edx, [rel http_count]
    lea     rsi, [rel http_commit_check]
    call    vfs_transfer_commit
.done:
    pop     rbx
    ret
.short:
    lea     rax, [rel http_truncated]
    jmp     .done

http_commit_check:
    sub     rsp, 8
    call    ip_service
    add     rsp, 8
    jmp     tcp_check

; rdi/esi = a contiguous span in the TCP receive window. Line and entity
; state survive arbitrary segment boundaries, including a split CRLF.
http_parse:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13d, esi
.next:
    test    r13d, r13d
    jz      .ok
    movzx   ebx, byte [rel http_state]
    cmp     ebx, HTTP_DONE
    je      .extra
    cmp     ebx, HTTP_FIXED
    je      .body
    cmp     ebx, HTTP_CLOSE
    je      .body
    cmp     ebx, HTTP_CHUNK_DATA
    je      .body
    cmp     ebx, HTTP_FIELDS
    jbe     .field_byte
    cmp     ebx, HTTP_TRAILERS
    jne     .line
.field_byte:
    inc     dword [rel http_field_bytes]
    cmp     dword [rel http_field_bytes], HTTP_FIELDS_MAX
    ja      .bad
.line:
    mov     al, [r12]
    inc     r12
    dec     r13d
    cmp     byte [rel http_cr], 0
    jne     .lf
    cmp     al, 13
    je      .cr
    cmp     al, 9
    je      .store
    cmp     al, 32
    jb      .bad
    cmp     al, 127
    je      .bad
.store:
    mov     ecx, [rel http_line_size]
    cmp     ecx, HTTP_LINE_MAX
    jae     .bad
    lea     rdi, [rel http_line]
    mov     [rdi + rcx], al
    inc     dword [rel http_line_size]
    jmp     .next
.cr:
    mov     byte [rel http_cr], 1
    jmp     .next
.lf:
    cmp     al, 10
    jne     .bad
    mov     byte [rel http_cr], 0
    mov     ecx, [rel http_line_size]
    mov     dword [rel http_line_size], 0
    lea     rdi, [rel http_line]
    mov     byte [rdi + rcx], 0
    call    http_line_ready
    test    rax, rax
    jnz     .done
    jmp     .next
.body:
    mov     eax, [rel http_used]
    mov     ecx, BLOCK_SIZE
    sub     ecx, eax
    cmp     r13d, ecx
    cmovb   ecx, r13d
    cmp     ebx, HTTP_CLOSE
    je      .copy
    cmp     ecx, [rel http_remaining]
    cmova   ecx, [rel http_remaining]
    sub     [rel http_remaining], ecx
    jnz     .copy
    mov     byte [rel http_state], HTTP_DONE
    cmp     ebx, HTTP_FIXED
    je      .copy
    mov     byte [rel http_state], HTTP_CHUNK_END
.copy:
    mov     edx, [rel http_limit]
    sub     edx, [rel http_count]
    cmp     ecx, edx
    ja      .large
    add     [rel http_count], ecx
    add     [rel http_used], ecx
    sub     r13d, ecx
    lea     rdi, [rel http_sector]
    add     rdi, rax
    mov     rsi, r12
    rep     movsb
    mov     r12, rsi
    cmp     dword [rel http_used], BLOCK_SIZE
    jb      .next
    call    tcp_check
    test    rax, rax
    jnz     .done
    lea     rdi, [rel http_sector]
    mov     esi, BLOCK_SIZE
    call    vfs_transfer_append
    test    rax, rax
    jnz     .done
    mov     [rel http_used], eax
    jmp     .next
.extra:
    lea     rax, [rel tcp_extra]
    jmp     .done
.bad:
    lea     rax, [rel http_malformed]
    jmp     .done
.large:
    lea     rax, [rel http_too_large]
    jmp     .done
.ok:
    xor     eax, eax
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; rdi = terminated line, ecx = byte count, ebx = parser state.
http_line_ready:
    cmp     ebx, HTTP_STATUS
    je      .status
    cmp     ebx, HTTP_CHUNK_SIZE
    je      .size
    test    ecx, ecx
    jz      .empty
    cmp     ebx, HTTP_CHUNK_END
    je      http_invalid
    jmp     http_field
.empty:
    cmp     ebx, HTTP_TRAILERS
    je      .complete
    cmp     ebx, HTTP_CHUNK_END
    je      .chunk
    cmp     dword [rel http_status], 200
    jne     .informational
    cmp     byte [rel http_chunked], 0
    jne     .chunk
    cmp     byte [rel http_has_length], 0
    je      .close
    cmp     dword [rel http_remaining], 0
    je      .complete
    mov     byte [rel http_state], HTTP_FIXED
    jmp     .ok
.close:
    mov     byte [rel http_state], HTTP_CLOSE
    jmp     .ok
.complete:
    mov     byte [rel http_state], HTTP_DONE
    jmp     .ok
.chunk:
    mov     byte [rel http_state], HTTP_CHUNK_SIZE
    jmp     .ok
.size:
    mov     edx, 16
    call    http_number
    test    rax, rax
    jnz     .done
    mov     byte [rel http_state], HTTP_CHUNK_DATA
    cmp     dword [rel http_remaining], 0
    jne     .ok
    mov     byte [rel http_state], HTTP_TRAILERS
    jmp     .ok
.informational:
    mov     byte [rel http_state], HTTP_STATUS
    jmp     .ok
.status:
    cmp     ecx, 12
    jb      http_invalid
    cmp     dword [rdi], 'HTTP'
    jne     http_invalid
    cmp     word [rdi + 4], '/1'
    jne     http_invalid
    cmp     byte [rdi + 6], '.'
    jne     http_invalid
    mov     al, [rdi + 7]
    sub     al, '0'
    cmp     al, 1
    ja      http_invalid
    mov     [rel http_minor], al
    cmp     byte [rdi + 8], ' '
    jne     http_invalid
    cmp     byte [rdi + 12], 0
    je      .code
    cmp     byte [rdi + 12], ' '
    jne     http_invalid
.code:
    xor     eax, eax
    mov     ecx, 9
.digit:
    movzx   edx, byte [rdi + rcx]
    sub     edx, '0'
    cmp     edx, 9
    ja      http_invalid
    imul    eax, eax, 10
    add     eax, edx
    inc     ecx
    cmp     ecx, 12
    jb      .digit
    mov     [rel http_status], eax
    cmp     eax, 100
    jb      http_invalid
    cmp     eax, 101                  ; Upgrading the protocol is unsupported.
    je      .status_error
    cmp     eax, 200
    ja      .status_error
    mov     byte [rel http_state], HTTP_FIELDS
.ok:
    xor     eax, eax
.done:
    ret
.status_error:
    lea     rax, [rel http_bad_status]
    ret

; Parse a field-name token and trim optional whitespace from its value.
; No folding, conflicting framing or repeated length/coding fields.
http_field:
    mov     r8, rdi
    lea     r10, [rdi + rcx]
.name:
    mov     al, [rdi]
    cmp     al, ':'
    je      .value
    test    al, al
    jz      http_invalid
    mov     dl, al
    or      dl, 32
    sub     dl, 'a'
    cmp     dl, 25
    jbe     .letter
    mov     dl, al
    sub     dl, '0'
    cmp     dl, 9
    jbe     .next
    lea     rsi, [rel http_token]
.other:
    cmp     byte [rsi], 0
    je      http_invalid
    cmp     [rsi], al
    je      .next
    inc     rsi
    jmp     .other
.letter:
    or      byte [rdi], 32
.next:
    inc     rdi
    jmp     .name
.value:
    cmp     rdi, r8
    je      http_invalid
    mov     byte [rdi], 0
    inc     rdi
    call    http_ows
    mov     r9, rdi
.tail:
    cmp     r10, rdi
    jbe     .lower
    cmp     byte [r10 - 1], 9
    je      .trim
    cmp     byte [r10 - 1], ' '
    jne     .lower
.trim:
    dec     r10
    mov     byte [r10], 0
    jmp     .tail
.lower:
    cmp     rdi, r10
    jae     .dispatch
    mov     al, [rdi]
    sub     al, 'A'
    cmp     al, 25
    ja      .advance
    or      byte [rdi], 32
.advance:
    inc     rdi
    jmp     .lower
.dispatch:
    mov     rdi, r8
    lea     rsi, [rel http_length_name]
    call    str_eq
    test    eax, eax
    jnz     .length
    mov     rdi, r8
    lea     rsi, [rel http_transfer_name]
    call    str_eq
    test    eax, eax
    jnz     .transfer
    mov     rdi, r8
    lea     rsi, [rel http_encoding_name]
    call    str_eq
    test    eax, eax
    jz      .done
    mov     rdi, r9
    lea     rsi, [rel http_identity]
    call    str_eq
    test    eax, eax
    jz      .unsupported
    xor     eax, eax
.done:
    ret
.length:
    call    .framing
    jc      http_invalid
    mov     byte [rel http_has_length], 1
    mov     rdi, r9
    mov     edx, 10
    jmp     http_number
.transfer:
    call    .framing
    jc      http_invalid
    cmp     byte [rel http_minor], 0
    je      http_invalid
    mov     rdi, r9
    lea     rsi, [rel http_chunked_value]
    call    str_eq
    test    eax, eax
    jz      .unsupported
    mov     byte [rel http_chunked], 1
    xor     eax, eax
    ret
.framing:
    cmp     ebx, HTTP_FIELDS
    jne     .reject
    cmp     dword [rel http_status], 200
    jne     .reject
    cmp     byte [rel http_has_length], 0
    jne     .reject
    cmp     byte [rel http_chunked], 0
    jne     .reject
    clc
    ret
.reject:
    stc
    ret
.unsupported:
    lea     rax, [rel http_encoding_error]
    ret

http_ows:
    cmp     byte [rdi], ' '
    je      .more
    cmp     byte [rdi], 9
    jne     .done
.more:
    inc     rdi
    jmp     http_ows
.done:
    ret

; edx = 10 for Content-Length, 16 for a chunk size. Check the destination
; limit at every digit, before a long numeral can overflow the accumulator.
http_number:
    mov     r8, rdi
    mov     r9d, [rel http_limit]
    sub     r9d, [rel http_count]
    xor     eax, eax
.digit:
    movzx   ecx, byte [rdi]
    sub     ecx, '0'
    cmp     ecx, 9
    jbe     .add
    cmp     edx, 16
    jne     .end
    movzx   ecx, byte [rdi]
    or      ecx, 32
    sub     ecx, 'a'
    cmp     ecx, 5
    ja      .end
    add     ecx, 10
.add:
    imul    rax, rdx
    add     rax, rcx
    cmp     rax, r9
    ja      .large
    inc     rdi
    jmp     .digit
.end:
    cmp     rdi, r8
    je      http_invalid
    cmp     byte [rdi], 0
    je      .store
    cmp     edx, 16
    jne     http_invalid
    call    http_ows
    cmp     byte [rdi], ';'           ; Ignore bounded chunk extensions.
    jne     http_invalid
    cmp     byte [rdi + 1], 0
    je      http_invalid
.store:
    mov     [rel http_remaining], eax
    xor     eax, eax
    ret
.large:
    lea     rax, [rel http_too_large]
    ret

http_invalid:
    lea     rax, [rel http_malformed]
    ret

section .rodata
http_usage: db "Usage: http get http://HOST[:PORT]/PATH LOCAL_PATH", 10, 0
http_bad_url: db "Invalid HTTP URL.", 10, 0
http_no_tls: db "HTTPS requires TLS, which is not supported.", 10, 0
http_bad_status: db "HTTP status ", 0
http_truncated: db "Incomplete HTTP response.", 10, 0
http_malformed: db "Malformed HTTP response.", 10, 0
http_encoding_error: db "Unsupported HTTP encoding.", 10, 0
http_too_large: db "HTTP response exceeds the destination size limit.", 10, 0
http_ok: db "HTTP received ", 0
http_bytes: db " bytes.", 10, 0
http_version: db " HTTP/1.1", 13, 10, "Host: "
http_version_len equ $ - http_version
http_options: db 13, 10, "Accept-Encoding: identity", 13, 10, "Connection: close", 13, 10, 13, 10
http_options_len equ $ - http_options
http_token: db "!#$%&'*+-.^_|~", 96, 0
http_length_name: db "content-length", 0
http_transfer_name: db "transfer-encoding", 0
http_encoding_name: db "content-encoding", 0
http_chunked_value: db "chunked", 0
http_identity: db "identity", 0

section .bss
alignb 8
http_begin:
http_field_bytes:  resd 1
http_line_size:    resd 1
http_limit:        resd 1
http_remaining:    resd 1
http_count:        resd 1
http_used:         resd 1
http_status:       resd 1
http_state:        resb 1
http_has_length:   resb 1
http_chunked:      resb 1
http_cr:           resb 1
http_minor:        resb 1
alignb 8
http_end:
http_port:         resd 1
http_request_size: resd 1
http_host:         resb DNS_NAME
http_request:      resb LINE_BUF_SIZE + http_version_len + http_options_len + 5
http_line:         resb HTTP_LINE_MAX + 1
http_sector:       resb BLOCK_SIZE
