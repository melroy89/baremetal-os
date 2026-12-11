; Move the trailing word before printing in the final column. The RAM ring is
; authoritative, including on GOP or serial-fallback displays. Preserve cell
; attributes, and let the existing newline path own scrolling and row pointers.
vga_wrap_word:
    push    rax
    push    rbx
    push    rcx
    push    rdx
    push    rsi
    push    rdi
    push    r8
    push    r9
    push    r12
    push    r13
    mov     r12, [rel vga_ram_row]
    mov     ecx, VGA_COLS - 1
    cmp     byte [r12 + (VGA_COLS - 2) * 2], ' '
    je      .newline_only
.find:
    test    ecx, ecx
    jz      .done                     ; Overlong words retain column wrapping.
    dec     ecx
    cmp     byte [r12 + rcx * 2], ' '
    jne     .find
    inc     ecx
    mov     r13d, ecx                  ; first cell to relocate
    mov     ebx, VGA_COLS - 1
    sub     ebx, ecx                   ; number of existing cells in this word
    lea     rsi, [r12 + rcx * 2]
    lea     rdi, [rel wrap_cells]
    mov     ecx, ebx
    rep     movsw
    lea     rdi, [r12 + r13 * 2]
    mov     ah, [rel vga_attr]
    mov     al, ' '
    mov     ecx, ebx
    rep     stosw
    skip_vga .next_row
    mov     edi, [rel vga_write_cell]
    add     edi, r13d
    lea     rdi, [VGA_MEM + rdi * 2]
    mov     ecx, ebx
    rep     stosw
.next_row:
    mov     al, 10
    call    vga_emit_glyph
    mov     rdi, [rel vga_ram_row]
    lea     rsi, [rel wrap_cells]
    mov     ecx, ebx
    rep     movsw
    skip_vga .column
    mov     edi, [rel vga_write_cell]
    lea     rdi, [VGA_MEM + rdi * 2]
    lea     rsi, [rel wrap_cells]
    mov     ecx, ebx
    rep     movsw
.column:
    mov     [rel vga_col], ebx
    jmp     .done
.newline_only:
    mov     al, 10
    call    vga_emit_glyph
.done:
    pop     r13
    pop     r12
    pop     r9
    pop     r8
    pop     rdi
    pop     rsi
    pop     rdx
    pop     rcx
    pop     rbx
    pop     rax
    ret
section .bss
wrap_cells: resw VGA_COLS
section .text
