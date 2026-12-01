bits 64
default rel
%include "os_constants.inc"

global test_fb_init, test_fb_draw

section .text
test_fb_init:
    ; The host passes a Multiboot information structure in low memory.
    mov     dword [rel g_mb_magic], MB_BOOTLOADER_MAGIC
    mov     [rel g_mb_info], edi
    mov     byte [rel display_backend], 0
    sub     rsp, 8
    call    framebuffer_init
    add     rsp, 8
    movzx   eax, byte [rel display_backend]
    ret

test_fb_draw:
    jmp     framebuffer_draw_cell

viewport_first_row:
    ud2                                ; These tests exercise single-cell drawing.

framebuffer_map_uc:
    mov     eax, 1                     ; The host controls its own page tables.
    ret

section .bss
g_mb_magic:     resd 1
g_mb_info:      resd 1
vga_row:        resd 1
vga_col:        resd 1
vga_view_offset: resd 1

%include "framebuffer.inc"
