; rdi = packed ASCII; esi, edx = width and height; ecx nonzero to redraw.
; The foreground program owns these rows until it prints ordinary text.
global console_present_text
console_present_text:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     r12, rdi
    mov     r13d, esi
    mov     ebp, edx
    test    ecx, ecx
    jnz     .redraw
    cmp     dword [rel vga_col], 0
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
    mov     ah, [rel vga_attr]
    mov     [r14 + rbx * 2], ax
    mov     [r15 + rbx * 2], ax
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
    add     r14, VGA_ROW_BYTES
    add     r15, VGA_ROW_BYTES
    lea     rax, [rel vga_ring + VGA_RING_BYTES]
    cmp     r15, rax
    jne     .next_row
    lea     r15, [rel vga_ring]
.next_row:
    dec     ebp
    jnz     .row
.return:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

section .rodata
frame_newline: db 13, 10
section .text
