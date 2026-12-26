; French AZERTY, adapted from llm.asm #429 (MIT). Both keyboards use
; set-1 codes and have independent modifier and dead-key state.
; Return one UTF-8 byte per call, as for serial input. Preserve rdx.
fr_next_byte:
    movzx   eax, byte [rel fr_pending]
    shr     dword [rel fr_pending], 8
    ret

fr_translate:
    push    rsi
    push    rcx
    test    byte [rdx + keyboard_state.alt], 2
    jnz     .altgr
    cmp     al, 0x1a
    je      .accent
    lea     rsi, [rel ps2_tbl_fr_norm]
    cmp     byte [rdx + keyboard_state.shift], 0
    je      .lookup
    lea     rsi, [rel ps2_tbl_fr_shift]
.lookup:
    movzx   eax, byte [rsi + rax]
    jmp     .compose
.altgr:
    lea     rsi, [rel ps2_tbl_fr_altgr]
    movzx   eax, word [rsi + rax*2]
    jmp     .compose
.accent:
    mov     al, '^'
    cmp     byte [rdx + keyboard_state.shift], 0
    je      .store
    mov     al, 0xa8
.store:
    xchg    al, [rdx + keyboard_state.accent]
    jmp     .encode
.compose:
    test    eax, eax
    jz      .out
    movzx   ecx, byte [rdx + keyboard_state.accent]
    test    ecx, ecx
    jz      .encode
    mov     byte [rdx + keyboard_state.accent], 0
    cmp     eax, ' '
    je      .literal
    lea     rsi, [rel ps2_compose_tbl]
.search:
    cmp     byte [rsi], 0
    je      .fallback
    cmp     [rsi], cl
    jne     .next
    movzx   ecx, byte [rsi + 1]
    cmp     ecx, eax
    movzx   ecx, byte [rsi]
    je      .match
.next:
    add     rsi, 4
    jmp     .search
.match:
    movzx   eax, word [rsi + 2]
    jmp     .encode
.fallback:
    ; Preserve both the accent and the unmatched character.
    call    fr_pack
    mov     esi, eax
    mov     eax, ecx
    call    fr_pack
    mov     ecx, 8
    cmp     eax, 0x100
    jb      .join
    mov     ecx, 16
.join:
    shl     rsi, cl
    or      rax, rsi
    jmp     .emit
.literal:
    mov     eax, ecx
.encode:
    ; Ctrl shortcuts consume ASCII. Never leave a partial UTF-8 character.
    cmp     byte [rdx + keyboard_state.ctrl], 0
    je      .pack
    cmp     eax, 0x80
    jb      .pack
    xor     eax, eax
    jmp     .out
.pack:
    call    fr_pack
.emit:
    mov     rsi, rax
    shr     rsi, 8
    mov     [rel fr_pending], esi
    movzx   eax, al
.out:
    pop     rcx
    pop     rsi
    ret

; The layout uses ASCII, Latin-1, U+0178 and U+20AC only.
fr_pack:
    cmp     eax, 0x80
    jb      .done
    cmp     eax, 0x20ac
    je      .euro
    cmp     eax, 0x178
    jne     .latin1
    mov     eax, 0xb8c5
    ret
.latin1:
    mov     ah, al
    and     ah, 0x3f
    or      ah, 0x80
    shr     al, 6
    or      al, 0xc0
.done:
    ret
.euro:
    mov     eax, 0xac82e2
    ret

section .bss
fr_pending: resd 1
section .rodata
; Supports AltGr and circumflex/diaeresis dead keys.
; PS/2 Scancode Set 1, 128 entries per table.
ps2_tbl_fr_norm:
    db 0,   27,  '&', 0xE9,'"', "'", '(', '-', 0xE8,'_', 0xE7,0xE0,')', '=', 8,   9
    db 'a', 'z', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p', 0,   '$', 10,  0,   'q', 's'
    db 'd', 'f', 'g', 'h', 'j', 'k', 'l', 'm', 0xF9,0xB2,0,   '*', 'w', 'x', 'c', 'v'
    db 'b', 'n', ',', ';', ':', '!', 0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0
    times (0x56 - ($ - ps2_tbl_fr_norm)) db 0
    db '<'
    times (128 - ($ - ps2_tbl_fr_norm)) db 0

ps2_tbl_fr_shift:
    db 0,   27,  '1', '2', '3', '4', '5', '6', '7', '8', '9', '0', 0xB0,'+', 8,   9
    db 'A', 'Z', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P', 0,   0xA3,10,  0,   'Q', 'S'
    db 'D', 'F', 'G', 'H', 'J', 'K', 'L', 'M', '%', 0,   0,   0xB5,'W', 'X', 'C', 'V'
    db 'B', 'N', '?', '.', '/', 0xA7,0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0
    times (0x56 - ($ - ps2_tbl_fr_shift)) db 0
    db '>'
    times (128 - ($ - ps2_tbl_fr_shift)) db 0

; French AltGr layout: Unicode code points.
align 2
ps2_tbl_fr_altgr:
    dw 0, 0, 0, '~', '#', '{', '[', '|'
    dw 0x60, 0x5C, '^', '@', ']', '}', 8, 9
    dw 0, 0, 0x20AC, 0, 0, 0, 0, 0
    dw 0, 0, 0, 0, 10, 0, 0, 0
    times (128 - ($ - ps2_tbl_fr_altgr)/2) dw 0

; Dead-key composition: accent, ASCII base, Unicode result.
align 2
ps2_compose_tbl:
    db 0x5E, 'a'
    dw 0x00E2
    db 0x5E, 'e'
    dw 0x00EA
    db 0x5E, 'i'
    dw 0x00EE
    db 0x5E, 'o'
    dw 0x00F4
    db 0x5E, 'u'
    dw 0x00FB
    db 0x5E, 'A'
    dw 0x00C2
    db 0x5E, 'E'
    dw 0x00CA
    db 0x5E, 'I'
    dw 0x00CE
    db 0x5E, 'O'
    dw 0x00D4
    db 0x5E, 'U'
    dw 0x00DB
    db 0xA8, 'a'
    dw 0x00E4
    db 0xA8, 'e'
    dw 0x00EB
    db 0xA8, 'i'
    dw 0x00EF
    db 0xA8, 'o'
    dw 0x00F6
    db 0xA8, 'u'
    dw 0x00FC
    db 0xA8, 'y'
    dw 0x00FF
    db 0xA8, 'A'
    dw 0x00C4
    db 0xA8, 'E'
    dw 0x00CB
    db 0xA8, 'I'
    dw 0x00CF
    db 0xA8, 'O'
    dw 0x00D6
    db 0xA8, 'U'
    dw 0x00DC
    db 0xA8, 'Y'
    dw 0x0178
    db 0, 0, 0, 0
section .text
