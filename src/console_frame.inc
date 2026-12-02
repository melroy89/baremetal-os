; rdi = packed ASCII; esi, edx = width and height; ecx nonzero to redraw.
; The foreground program owns these rows until it prints ordinary text.
global console_present_text
console_present_text:
    inc     byte [rel console_raw_depth]
    push    rbx
    push    rbp
    push    r12
    push    r13
%if !CONFIG_SERIAL_ONLY
    push    r14
    push    r15
%endif
    sub     rsp, 8
    mov     r12, rdi
    mov     r13d, esi
    mov     ebp, edx
    test    ecx, ecx
    jnz     .redraw
%if CONFIG_SERIAL_ONLY
    cmp     byte [rel serial_line_has_text], 0
%else
    cmp     dword [rel vga_col], 0
%endif
    je      .first_row
    lea     rdi, [rel frame_newline]
    mov     esi, 2
    call    console_write
.first_row:
    mov     rdi, r12
    mov     esi, r13d
    call    console_write
    lea     rdi, [rel frame_newline]
    mov     esi, 2
    call    console_write
    add     r12, r13
    dec     ebp
    jnz     .first_row
    jmp     .return

.redraw:
%if !CONFIG_SERIAL_ONLY
    call    vga_resume
    imul    ecx, ebp, VGA_ROW_BYTES
    mov     eax, [rel vga_write_cell]
    lea     r14, [VGA_MEM + rax * 2]
    sub     r14, rcx
    mov     r15, [rel vga_ram_row]
    sub     r15, rcx
    lea     rax, [rel vga_ring]
    cmp     r15, rax
    jae     .cursor_up
    add     r15, VGA_RING_BYTES
.cursor_up:
%endif
    ; The first frame left the cursor just below the image on both outputs.
    mov     al, 27
    call    serial_putc
    mov     al, '['
    call    serial_putc
    mov     eax, ebp
    xor     edx, edx
    mov     ecx, 10
    div     ecx
    mov     ebx, edx
    add     al, '0'
    call    serial_putc
    lea     eax, [rbx + '0']
    call    serial_putc
    mov     al, 'A'
    call    serial_putc
    mov     al, 13
    call    serial_putc

.row:
    xor     ebx, ebx
.column:
    mov     al, [r12 + rbx]
%if !CONFIG_SERIAL_ONLY
    mov     ah, [rel vga_attr]
    skip_vga .store_ring
    mov     [r14 + rbx * 2], ax
.store_ring:
    mov     [r15 + rbx * 2], ax
%endif
    call    serial_putc
    inc     ebx
    cmp     ebx, r13d
    jb      .column
    mov     al, 13
    call    serial_putc
    mov     al, 10
    call    serial_putc
    call    ip_checkpoint
    add     r12, r13
%if !CONFIG_SERIAL_ONLY
    add     r14, VGA_ROW_BYTES
    add     r15, VGA_ROW_BYTES
    lea     rax, [rel vga_ring + VGA_RING_BYTES]
    cmp     r15, rax
    jne     .next_row
    lea     r15, [rel vga_ring]
.next_row:
%endif
    dec     ebp
    jnz     .row
%if CONFIG_FRAMEBUFFER_CONSOLE
    cmp     byte [rel display_backend], 1
    jne     .return
    call    framebuffer_present
%endif
.return:
    dec     byte [rel console_raw_depth]
    add     rsp, 8
%if !CONFIG_SERIAL_ONLY
    pop     r15
    pop     r14
%endif
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

section .rodata
frame_newline: db 13, 10
section .text
