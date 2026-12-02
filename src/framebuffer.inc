; GRUB Multiboot 1 direct-RGB framebuffer. The console's RAM ring owns the cells.
%define MB_FB_FLAG       (1 << 12)
%define MB_FB_ADDR       88
%define MB_FB_PITCH      96
%define MB_FB_WIDTH      100
%define MB_FB_HEIGHT     104
%define MB_FB_BPP        108
%define MB_FB_TYPE       109
; GRUB aligns the color-info union to four bytes in its Multiboot 1 structure.
%define MB_FB_RGB        112
%define MB_FB_RGB_END    (MB_FB_RGB + 6)
%define FB_TEXT_WIDTH    (VGA_COLS * 8)
%define FB_TEXT_HEIGHT   (VGA_ROWS * 16)
%define FB_CELL_COUNT    (VGA_COLS * VGA_ROWS)

global framebuffer_init

section .text

framebuffer_init:
    cmp     dword [rel g_mb_magic], MB_BOOTLOADER_MAGIC
    jne     .done
    mov     edi, [rel g_mb_info]
    test    edi, edi
    jz      .done
    cmp     edi, LOW_PHYS_END - MB_FB_RGB_END
    ja      .done
    test    dword [rdi + MBI_FLAGS], MB_FB_FLAG
    jz      .done
    cmp     byte [rdi + MB_FB_TYPE], 2   ; Text mode.
    je      .done
    mov     byte [rel display_backend], 2
    cmp     byte [rdi + MB_FB_TYPE], 1   ; Direct RGB.
    jne     .done
    jmp     framebuffer_init_rgb
.done:
    ret

; rdi = validated Multiboot info pointer advertising direct RGB.
framebuffer_init_rgb:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    movzx   r12d, byte [rbx + MB_FB_BPP]
    cmp     r12d, 24
    je      .dimensions
    cmp     r12d, 32
    jne     .done
.dimensions:
    mov     r8d, [rbx + MB_FB_WIDTH]
    mov     r9d, [rbx + MB_FB_HEIGHT]
    mov     r13d, [rbx + MB_FB_PITCH]
    cmp     r8d, FB_TEXT_WIDTH
    jb      .done
    cmp     r9d, FB_TEXT_HEIGHT
    jb      .done
    mov     eax, r12d
    shr     eax, 3
    mov     [rel fb_pixel_bytes], eax
    imul    rax, r8                     ; Visible bytes in a row.
    cmp     r13, rax
    jb      .done
    mov     r14, rax
    mov     r15, [rbx + MB_FB_ADDR]
    test    r15, r15
    jz      .done
    mov     rax, r13
    mul     r9                          ; Two uint32 values fit in uint64.
    add     rax, r15
    jc      .done
    mov     rdx, LOW_PHYS_END
    cmp     rax, rdx
    ja      .done

    lea     rsi, [rbx + MB_FB_RGB]
    xor     edx, edx                    ; Combined mask.
    xor     edi, edi
.mask:
    cmp     byte [rsi + rdi * 2 + 1], 8
    jne     .done
    movzx   ecx, byte [rsi + rdi * 2]
    lea     eax, [rcx + 8]
    cmp     eax, r12d
    ja      .done
    mov     eax, 0xff
    shl     eax, cl
    test    eax, edx
    jnz     .done
    or      edx, eax
    inc     edi
    cmp     edi, 3
    jb      .mask

    ; Establish device memory attributes before the first pixel store.
    mov     rdi, r15
    mov     esi, [rbx + MB_FB_HEIGHT]
    imul    rsi, r13
    add     rsi, r15
    sub     rsp, 8
    call    framebuffer_map_uc
    add     rsp, 8
    test    eax, eax
    jz      .done
    mov     r8d, [rbx + MB_FB_WIDTH]
    mov     r9d, [rbx + MB_FB_HEIGHT]

    mov     ebp, 1
    cmp     r8d, FB_TEXT_WIDTH * 2
    jb      .scale
    cmp     r9d, FB_TEXT_HEIGHT * 2
    jb      .scale
    inc     ebp
.scale:
    mov     [rel fb_scale], ebp
    mov     [rel fb_pitch], r13
    mov     eax, ebp
    shl     eax, 4
    imul    rax, r13
    mov     [rel fb_cell_height_bytes], rax
    mov     eax, ebp
    shl     eax, 3
    imul    eax, [rel fb_pixel_bytes]
    mov     [rel fb_cell_width_bytes], rax
    imul    eax, ebp, FB_TEXT_HEIGHT
    mov     ecx, r9d
    sub     ecx, eax
    shr     ecx, 1
    imul    rcx, r13
    imul    eax, ebp, FB_TEXT_WIDTH
    sub     r8d, eax
    shr     r8d, 1
    mov     eax, [rel fb_pixel_bytes]
    imul    r8, rax
    add     rcx, r8
    add     rcx, r15
    mov     [rel fb_origin], rcx

    ; Clear visible pixels, leaving stride padding alone.
    xor     eax, eax
    mov     rdx, r15
.clear_row:
    mov     rdi, rdx
    mov     rcx, r14
    shr     rcx, 2
    rep stosd
    mov     ecx, r14d
    and     ecx, 3
    rep stosb
    add     rdx, r13
    dec     r9d
    jnz     .clear_row

    lea     rsi, [rel fb_cga_colors]
    lea     rdi, [rel fb_palette]
    mov     r9d, 16
.palette:
    xor     r8d, r8d
    xor     edx, edx
.channel:
    movzx   eax, byte [rsi + rdx]
    movzx   ecx, byte [rbx + MB_FB_RGB + rdx * 2]
    shl     eax, cl
    or      r8d, eax
    inc     edx
    cmp     edx, 3
    jb      .channel
    mov     [rdi], r8d
    add     rsi, 3
    add     rdi, 4
    dec     r9d
    jnz     .palette
    mov     dword [rel fb_cursor_cell], -1
    mov     byte [rel display_backend], 1
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; Compose the selected viewport. The cached cursor is an overlay, not a cell.
framebuffer_present:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     edi, [rel vga_view_offset]
    call    viewport_first_row
    mov     r12, rsi
    mov     r13, r8
    mov     r14, r9
    lea     rbx, [rel fb_drawn]
    mov     r15d, -1
    cmp     dword [rel vga_view_offset], 0
    jne     .start
    imul    r15d, [rel vga_row], VGA_COLS
    add     r15d, [rel vga_col]
.start:
    xor     eax, eax
    cmp     r15d, [rel fb_cursor_cell]
    setne   al
    mov     [rsp + 4], eax
    xor     ebp, ebp
.row:
    mov     dword [rsp], VGA_COLS
.cell:
    movzx   esi, word [r12]
    cmp     si, [rbx + rbp * 2]
    jne     .draw
    cmp     ebp, r15d
    je      .next
    cmp     ebp, [rel fb_cursor_cell]
    jne     .next
.draw:
    mov     [rbx + rbp * 2], si
    cmp     ebp, r15d
    jne     .paint_cell
    mov     dword [rsp + 4], 1
.paint_cell:
    mov     edi, ebp
    xor     edx, edx
    call    framebuffer_draw_cell
.next:
    add     r12, 2
    inc     ebp
    dec     dword [rsp]
    jnz     .cell
    cmp     r12, r14
    cmove   r12, r13
    cmp     ebp, FB_CELL_COUNT
    jb      .row
    ; Restore and repaint the viewport before drawing the new cursor.
    test    r15d, r15d
    js      .remember_cursor
    cmp     dword [rsp + 4], 0
    je      .remember_cursor
    mov     edi, r15d
    movzx   esi, word [rbx + r15 * 2]
    mov     edx, 1
    call    framebuffer_draw_cell
.remember_cursor:
    mov     [rel fb_cursor_cell], r15d
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; edi = cell index, esi = character and attribute, edx = cursor overlay.
framebuffer_draw_cell:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     ebx, edx
    mov     eax, edi
    xor     edx, edx
    mov     ecx, VGA_COLS
    div     ecx
    imul    rax, [rel fb_cell_height_bytes]
    imul    rdx, [rel fb_cell_width_bytes]
    add     rax, rdx
    add     rax, [rel fb_origin]
    mov     rdi, rax

    lea     r11, [rel fb_palette]
    mov     eax, esi
    shr     eax, 8
    and     eax, 0xf
    mov     r8d, [r11 + rax * 4]
    mov     eax, esi
    shr     eax, 12
    mov     r9d, [r11 + rax * 4]
    movzx   eax, sil
    sub     eax, 0x20
    cmp     eax, 0x7e - 0x20
    jbe     .glyph
    xor     eax, eax
.glyph:
    lea     rsi, [rel fb_font]
    lea     rsi, [rsi + rax * 8]
    mov     r15d, [rel fb_pixel_bytes]
    mov     r13d, [rel fb_scale]
    mov     ebp, 8
.glyph_row:
    movzx   r10d, byte [rsi]
    inc     rsi
    cmp     ebp, 1
    jne     .row_ready
    test    ebx, ebx
    jz      .row_ready
    mov     r10d, 0xff
.row_ready:
    lea     r11d, [r13 * 2]
.scanline:
    mov     rdx, rdi
    mov     eax, r10d
    mov     ecx, 8
.pixel:
    mov     r12d, r9d
    test    eax, 1
    cmovnz  r12d, r8d
    shr     eax, 1
    mov     r14d, r13d
.replicate:
    cmp     r15d, 4
    jne     .rgb24
    mov     [rdx], r12d
    jmp     .advance
.rgb24:
    mov     [rdx], r12b
    ror     r12d, 8
    mov     [rdx + 1], r12b
    ror     r12d, 8
    mov     [rdx + 2], r12b
    rol     r12d, 16
.advance:
    add     rdx, r15
    dec     r14d
    jnz     .replicate
    dec     ecx
    jnz     .pixel
    add     rdi, [rel fb_pitch]
    dec     r11d
    jnz     .scanline
    dec     ebp
    jnz     .glyph_row
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

section .rodata
fb_font:
%include "font8x8.inc"
fb_cga_colors:
    db 0,0,0,       0,0,170,     0,170,0,     0,170,170
    db 170,0,0,     170,0,170,   170,85,0,    170,170,170
    db 85,85,85,    85,85,255,   85,255,85,   85,255,255
    db 255,85,85,   255,85,255,  255,255,85,  255,255,255

section .bss
alignb 8
fb_origin:            resq 1
fb_pitch:             resq 1
fb_cell_width_bytes:  resq 1
fb_cell_height_bytes: resq 1
fb_pixel_bytes:       resd 1
fb_scale:             resd 1
fb_cursor_cell:       resd 1
fb_palette:           resd 16
fb_drawn:             resw FB_CELL_COUNT
display_backend:      resb 1           ; 0: VGA, 1: framebuffer, 2: serial output only.
