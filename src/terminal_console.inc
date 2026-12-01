section .text
global terminal_cursor, terminal_key, terminal_close

terminal_key:
    jmp     console_next_key

; Position both outputs within the 80x24 editing area. Clear the screen
; when the app first takes ownership so local rows have a known origin.
terminal_cursor:
    cmp     edi, 79
    ja      .invalid
    cmp     esi, 23
    ja      .invalid
    push    rbx
    push    r12
    mov     ebx, edi
    mov     r12d, esi
    cmp     byte [rel terminal_active], 0
    jne     .position
    mov     byte [rel terminal_active], 1
    lea     rdi, [rel terminal_enter_sequence]
    call    serial_write_cstr
%if !CONFIG_SERIAL_ONLY
    ; Keep the shell's ring and live cursor intact across exit and faults.
    lea     rsi, [rel vga_row]
    lea     rdi, [rel terminal_saved_state]
    mov     ecx, vga_cursor_start - vga_row + 1
    rep movsb
    mov     rax, [rel vga_ram_row]
    mov     [rel terminal_saved_row], rax
    lea     rsi, [rel vga_ring]
    lea     rdi, [rel terminal_saved_ring]
    mov     ecx, VGA_RING_BYTES / 8
    rep movsq
%endif
    call    console_clear
.position:
%if !CONFIG_SERIAL_ONLY
    mov     [rel vga_row], r12d
    mov     [rel vga_col], ebx
    imul    eax, r12d, VGA_COLS
    mov     [rel vga_write_cell], eax
    lea     rdx, [rel vga_ring]
    lea     rax, [rdx + rax*2]
    mov     [rel vga_ram_row], rax
    call    vga_update_cursor
%endif
    mov     al, 27
    call    serial_putc
    mov     al, '['
    call    serial_putc
    lea     eax, [r12 + 1]
    call    .decimal
    mov     al, ';'
    call    serial_putc
    lea     eax, [rbx + 1]
    call    .decimal
    mov     al, 'H'
    call    serial_putc
    xor     eax, eax
    pop     r12
    pop     rbx
    ret
.decimal:
    xor     edx, edx
    mov     ecx, 10
    div     ecx
    push    rdx
    test    eax, eax
    jz      .units
    add     al, '0'
    call    serial_putc
.units:
    pop     rax
    add     al, '0'
    jmp     serial_putc
.invalid:
    mov     rax, -1
    ret

terminal_close:
    cmp     byte [rel terminal_active], 0
    je      .done
    mov     byte [rel terminal_active], 0
    lea     rdi, [rel terminal_leave_sequence]
    call    serial_write_cstr
%if CONFIG_SERIAL_ONLY
    mov     byte [rel serial_line_has_text], 0
%else
    lea     rsi, [rel terminal_saved_state]
    lea     rdi, [rel vga_row]
    mov     ecx, vga_cursor_start - vga_row + 1
    rep movsb
    mov     rax, [rel terminal_saved_row]
    mov     [rel vga_ram_row], rax
    lea     rsi, [rel terminal_saved_ring]
    lea     rdi, [rel vga_ring]
    mov     ecx, VGA_RING_BYTES / 8
    rep movsq
    skip_vga .cursor
    mov     edi, [rel vga_view_offset]
    mov     ecx, [rel vga_start_cell]
    call    vga_render
    call    vga_update_start
.cursor:
    call    vga_update_cursor
%endif
.done:
    ret

section .bss
terminal_active: resb 1
ps2_alt: resb 1
%if !CONFIG_SERIAL_ONLY
terminal_saved_state: resb vga_cursor_start - vga_row + 1
alignb 8
terminal_saved_row: resq 1
terminal_saved_ring: resb VGA_RING_BYTES
%endif

section .rodata
terminal_enter_sequence: db 27, "[?1049h", 0
terminal_leave_sequence: db 27, "[?1049l", 0

section .text
global terminal_draw_row
terminal_draw_row:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    mov     r13, rdx
    xor     edi, edi
    mov     esi, ecx
    call    terminal_cursor
.serial:
    test    r12, r12
    jz      .local
    mov     al, [rbx]
    call    serial_putc
    inc     rbx
    dec     r12
    jmp     .serial
.local:
%if !CONFIG_SERIAL_ONLY
    mov     ebx, 78
.cell:
    mov     al, [r13]
    cmp     al, 32
    jb      .fallback
    cmp     al, 126
    jbe     .emit
.fallback:
    mov     al, '?'
.emit:
    call    vga_emit_ascii
    inc     r13
    dec     ebx
    jnz     .cell
    call    vga_update_cursor
%endif
    xor     eax, eax
    pop     r13
    pop     r12
    pop     rbx
    ret
