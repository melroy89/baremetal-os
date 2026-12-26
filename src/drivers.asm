; ============================================================================
; os/drivers.asm — Pure x86-64 Bare-Metal Hardware Drivers
;
;   1. COM1 Serial UART (0x3F8, 115200 8N1) — raw UTF-8 TX & RX
;   2. VGA Text Mode (0xB8000, 80x25, color attributes, HW cursor, scrolling,
;      clean UTF-8 decoder with Cyrillic transliteration on VGA)
;   3. PS/2 Keyboard Controller (0x60/0x64 polling, scancode set 1 -> ASCII)
;   4. PIT Channel 2 + RDTSC calibrated nanosecond timer & microsecond delay
;   5. QEMU / Bochs / ACPI clean poweroff
; ============================================================================

bits 64
default rel

%include "os_constants.inc"
%include "kernel_config.inc"

%define VGA_TEXT_CELLS  (0x8000 / 2)
%define VGA_ROW_BYTES   (VGA_COLS * 2)
%define VGA_HISTORY_ROWS 256
%define VGA_RING_BYTES  ((VGA_HISTORY_ROWS + VGA_ROWS) * VGA_ROW_BYTES)
%include "user_abi.inc"

extern str_eq
section .text

global serial_init
global serial_putc
global serial_try_getc
%if !CONFIG_SERIAL_ONLY
global vga_clear
global vga_set_color
global vga_putc_utf8
global ps2_try_getc
%endif
global console_write, console_write_interruptible
global console_write_cstr
global console_putc
global console_clear, command_wrap
global console_input_init
global console_input_irq
global net_timer, net_timer_irq
extern jobs_checkpoint
extern jobs_io_running, jobs_disk_cancelled
extern scheduler_bsp_idle, scheduler_pit_active
extern user_timer_irq
extern ip_service, ip_checkpoint, net_rx_boundary
extern net_irq_rearm, net_irq_line
extern prompt, shell_complete, acpi_power_poll
global console_readline
global pit_delay_us
global timer_init
global timer_ns, g_tsc_hz
global qemu_shutdown
global qemu_reboot, reboot_requested
global apic_wait_icr
global apic_send_ipi

extern g_boot_tsc

; rdx = xAPIC base. Return the last ICR low value in eax.
apic_wait_icr:
    mov     ecx, 1000000
.poll:
    mov     eax, [rdx + APIC_REG_ICR_LO]
    test    eax, APIC_ICR_BUSY
    jz      .done
    pause
    dec     ecx
    jnz     .poll
.done:
    ret

; edi = destination ID, esi = ICR low, rdx = xAPIC base. Return zero for
; completed transport, APIC_IPI_NOT_SENT for confirmed failure, or
; APIC_IPI_UNCERTAIN when transport may still complete.
apic_send_ipi:
    sub     rsp, 8
    call    apic_wait_icr
    test    eax, APIC_ICR_BUSY
    jnz     .not_sent
    mov     dword [rdx + APIC_REG_ESR], 0
    movzx   eax, dil
    shl     eax, 24
    mov     [rdx + APIC_REG_ICR_HI], eax
    mov     [rdx + APIC_REG_ICR_LO], esi
    call    apic_wait_icr
    test    eax, APIC_ICR_BUSY
    jnz     .uncertain
    mov     dword [rdx + APIC_REG_ESR], 0
    ; A rejected vector cannot be delivered. Legacy accept errors may retry.
    mov     eax, [rdx + APIC_REG_ESR]
    test    eax, 1 << 5
    jnz     .not_sent
    test    eax, 1 << 2
    jnz     .uncertain
    xor     eax, eax
    jmp     .done
.not_sent:
    mov     eax, APIC_IPI_NOT_SENT
    jmp     .done
.uncertain:
    mov     eax, APIC_IPI_UNCERTAIN
.done:
    add     rsp, 8
    ret

; ============================================================================
; 1. COM1 Serial Driver (0x3F8, 115200 8N1)
; ============================================================================
serial_init:
    mov     dx, COM1_IER
    xor     al, al
    out     dx, al                      ; Disable interrupts

    mov     dx, COM1_LCR
    mov     al, 0x80                    ; Enable DLAB
    out     dx, al

    mov     dx, COM1_PORT
    mov     al, 0x01                    ; Divisor low = 1 (115200 baud)
    out     dx, al
    mov     dx, COM1_IER
    xor     al, al                      ; Divisor high = 0
    out     dx, al

    mov     dx, COM1_LCR
    mov     al, 0x03                    ; 8 bits, no parity, 1 stop bit, DLAB=0
    out     dx, al

    mov     dx, COM1_FCR
    mov     al, 0x07                    ; Clear and enable FIFOs, IRQ at one byte
    out     dx, al

    mov     dx, COM1_MCR
    mov     al, 0x0B                    ; DTR + RTS + interrupt output (OUT2)
    out     dx, al
    ret

; Write the byte in AL to COM1.
serial_putc:
    mov     r8b, al
    mov     dx, COM1_LSR
    in      al, dx
    test    al, 0x20                    ; THRE (Transmit Holding Register Empty)
    jz      .wait
.send:
    mov     dx, COM1_PORT
    mov     al, r8b
    out     dx, al
%if CONFIG_SERIAL_ONLY
    cmp     al, 10
    je      .line_start
    cmp     al, 13
    je      .line_start
    cmp     al, ' '
    jb      .sent
    mov     byte [rel serial_line_has_text], 1
.sent:
    ret
.line_start:
    mov     byte [rel serial_line_has_text], 0
%endif
    ret
.wait:
    push    rbx
    mov     bl, r8b
.poll:
    call    ip_checkpoint
    mov     dx, COM1_LSR
    in      al, dx
    test    al, 0x20
    jz      .poll
    mov     r8b, bl
    pop     rbx
    jmp     .send

; int32 serial_try_getc(void) -> eax = byte (0..255) or -1 if empty
serial_try_getc:
    mov     dx, COM1_LSR
    in      al, dx
    cmp     al, 0xFF                    ; No UART on an unpopulated bus
    je      .none
    test    al, 0x10                    ; A real UART BREAK requests a clean reboot.
    jnz     .break
    test    al, 0x01                    ; DR (Data Ready)
    jz      .none
    mov     dx, COM1_PORT
    xor     eax, eax
    in      al, dx
    ret
.break:
    mov     dx, COM1_PORT
    in      al, dx                     ; Drain the BREAK character.
    mov     eax, 18                    ; Same event as Ctrl+R.
    ret
.none:
    mov     eax, -1
    ret

; ============================================================================
; 2. VGA Text Mode Driver (0xB8000, 80x25)
; ============================================================================

%if !CONFIG_SERIAL_ONLY

%macro skip_vga 1
%if CONFIG_FRAMEBUFFER_CONSOLE
    cmp     byte [rel display_backend], 0
    jne     %1
%endif
%endmacro

; void vga_clear(uint8 attr in dil)
vga_clear:
    push    rdi
    call    vga_resume
    pop     rdi
    mov     [rel vga_attr], dil
    mov     dword [rel vga_row], 0
    mov     dword [rel vga_col], 0
    mov     dword [rel vga_start_cell], 0
    mov     dword [rel vga_write_cell], 0
    mov     dword [rel vga_history_count], 0
    lea     rax, [rel vga_ring]
    mov     [rel vga_ram_row], rax
    mov     dword [rel utf8_rem], 0
    mov     dword [rel utf8_cp], 0

    movzx   eax, dil
    shl     eax, 8
    or      eax, 0x20                   ; space + attr
    mov     edx, eax
    shl     eax, 16
    or      eax, edx                    ; 2 cells in eax
    skip_vga .clear_ring
    mov     rdi, VGA_MEM
    mov     ecx, (VGA_COLS * VGA_ROWS) / 2
    rep     stosd
.clear_ring:
    lea     rdi, [rel vga_ring]
    mov     ecx, (VGA_COLS * VGA_ROWS) / 2
    rep     stosd
    sub     rsp, 8
    call    vga_update_start
    add     rsp, 8
    jmp     vga_update_cursor

; void vga_set_color(uint8 attr in dil)
vga_set_color:
    mov     [rel vga_attr], dil
    ret

; Internal: update hardware VGA cursor via CRTC 0x3D4/0x3D5
vga_update_cursor:
%if CONFIG_FRAMEBUFFER_CONSOLE
    cmp     byte [rel display_backend], 1
    je      framebuffer_present
    ja      .done
%endif
    mov     eax, [rel vga_row]
    imul    eax, eax, VGA_COLS
    add     eax, [rel vga_col]
    add     eax, [rel vga_start_cell]
    mov     ecx, eax

    mov     dx, VGA_CRTC_IDX
    mov     al, 0x0F                    ; Cursor Location Low
    out     dx, al
    mov     dx, VGA_CRTC_DATA
    mov     al, cl
    out     dx, al

    mov     dx, VGA_CRTC_IDX
    mov     al, 0x0E                    ; Cursor Location High
    out     dx, al
    mov     dx, VGA_CRTC_DATA
    mov     al, ch
    out     dx, al
.done:
    ret

; Internal: set the CRTC start address in text cells.
vga_update_start:
    mov     ecx, [rel vga_start_cell]
vga_set_start:
    skip_vga .done
    mov     dx, VGA_CRTC_IDX
    mov     al, 0x0D
    out     dx, al
    mov     dx, VGA_CRTC_DATA
    mov     al, cl
    out     dx, al
    mov     dx, VGA_CRTC_IDX
    mov     al, 0x0C
    out     dx, al
    mov     dx, VGA_CRTC_DATA
    mov     al, ch
    out     dx, al
.done:
    ret

; Internal: scroll VGA screen up by 1 line
vga_scroll:
    push    rdi
    push    rsi
    push    rcx
    skip_vga .history
    mov     rdi, VGA_MEM
    mov     eax, [rel vga_start_cell]
    add     eax, VGA_COLS
    cmp     eax, VGA_TEXT_CELLS - VGA_ROWS * VGA_COLS
    jbe     .slide

    ; Repack the visible rows only when the next row would leave the aperture.
    lea     rsi, [rdi + rax * 2]
    mov     ecx, ((VGA_ROWS - 1) * VGA_COLS) / 2
    rep     movsd
    xor     eax, eax
    jmp     .clear_row
.slide:
    lea     rdi, [rdi + rax * 2 + (VGA_ROWS - 1) * VGA_COLS * 2]

.clear_row:
    mov     [rel vga_start_cell], eax
    add     eax, (VGA_ROWS - 1) * VGA_COLS
    mov     [rel vga_write_cell], eax
.history:
    cmp     dword [rel vga_history_count], VGA_HISTORY_ROWS
    jae     .fill
    inc     dword [rel vga_history_count]
.fill:
    ; Clear bottom row with current attribute
    movzx   eax, byte [rel vga_attr]
    shl     eax, 8
    or      eax, 0x20
    mov     edx, eax
    shl     eax, 16
    or      eax, edx
    skip_vga .fill_ring
    mov     ecx, VGA_COLS / 2
    rep     stosd
.fill_ring:
    mov     rdi, [rel vga_ram_row]
    mov     ecx, VGA_COLS / 2
    rep     stosd
    mov     dword [rel vga_row], VGA_ROWS - 1
    call    vga_update_start
    pop     rcx
    pop     rsi
    pop     rdi
    ret

; Internal: emit a single display byte (al) to VGA text buffer
vga_emit_glyph:
    cmp     al, 10                      ; '\n'
    je      .newline
    cmp     al, 13                      ; '\r'
    je      .cr
    cmp     al, 8                       ; '\b'
    je      .bs
    cmp     al, 9                       ; '\t'
    je      .tab

    ; Printable ASCII and extended glyphs
    cmp     al, 0x20
    jb      .ret
    cmp     al, 0x7F
    je      .ret

    cmp     byte [rel wrap_columns], 0
    jne     .draw
    cmp     byte [rel console_raw_depth], 0
    jne     .draw
    cmp     byte [rel terminal_active], 0
    jne     .draw
    cmp     dword [rel vga_col], VGA_COLS - 1
    jne     .draw
    cmp     al, ' '
    je      .draw
    call    vga_wrap_word
.draw:
    mov     edi, [rel vga_col]
    mov     ah, [rel vga_attr]

    skip_vga .write_ring
    mov     ecx, [rel vga_write_cell]
    add     ecx, edi
    mov     edx, VGA_MEM
    mov     [rdx + rcx*2], ax
.write_ring:
    mov     rdx, [rel vga_ram_row]
    mov     [rdx + rdi*2], ax

    inc     edi
    cmp     edi, VGA_COLS
    jb      .store_col
    xor     eax, eax
    mov     [rel vga_col], eax
    jmp     .advance_row
.store_col:
    mov     [rel vga_col], edi
    ret

.cr:
    mov     dword [rel vga_col], 0
    ret

.bs:
    mov     ecx, [rel vga_col]
    test    ecx, ecx
    jz      .ret
    dec     ecx
    mov     [rel vga_col], ecx
    mov     ah, [rel vga_attr]
    mov     al, ' '
    skip_vga .erase_ring
    mov     edx, [rel vga_write_cell]
    add     edx, ecx
    mov     [VGA_MEM + rdx*2], ax
.erase_ring:
    mov     rdx, [rel vga_ram_row]
    mov     [rdx + rcx*2], ax
    ret

.tab:
    mov     al, ' '
    call    vga_emit_glyph
    mov     eax, [rel vga_col]
    test    eax, 3
    jnz     .tab
    ret

.newline:
    mov     dword [rel vga_col], 0
.advance_row:
    mov     rdx, [rel vga_ram_row]
    add     rdx, VGA_ROW_BYTES
    lea     rcx, [rel vga_ring + VGA_RING_BYTES]
    lea     rax, [rel vga_ring]
    cmp     rdx, rcx
    cmove   rdx, rax
    mov     [rel vga_ram_row], rdx
    mov     eax, [rel vga_row]
    inc     eax
    cmp     eax, VGA_ROWS
    jb      .store_row
    jmp     vga_scroll
.store_row:
    mov     [rel vga_row], eax
    add     dword [rel vga_write_cell], VGA_COLS
.ret:
    ret

%include "console_wrap.inc"

; edi = signed number of rows to move back. A zero offset is the live screen.
vga_page:
    mov     eax, [rel vga_view_offset]
    add     edi, eax
    xor     edx, edx
    test    edi, edi
    cmovs   edi, edx
    cmp     edi, [rel vga_history_count]
    cmova   edi, [rel vga_history_count]
    cmp     edi, eax
    je      .done
    test    edi, edi
    jz      vga_resume
    mov     [rel vga_view_offset], edi
    skip_vga vga_update_cursor
    sub     rsp, 8
    test    eax, eax
    jnz     .render
    mov     dx, VGA_CRTC_IDX
    mov     al, 0x0A                    ; Cursor start and disable bit
    out     dx, al
    mov     dx, VGA_CRTC_DATA
    in      al, dx
    mov     [rel vga_cursor_start], al
    or      al, 0x20
    out     dx, al
.render:
    xor     ecx, ecx
    call    vga_render
    xor     ecx, ecx
    add     rsp, 8
    jmp     vga_set_start
.done:
    ret

vga_resume:
    cmp     dword [rel vga_view_offset], 0
    je      .done
    mov     dword [rel vga_view_offset], 0
    skip_vga vga_update_cursor
    xor     edi, edi
    mov     ecx, [rel vga_start_cell]
    sub     rsp, 8
    call    vga_render
    call    vga_update_start
    call    vga_update_cursor
    mov     dx, VGA_CRTC_IDX
    mov     al, 0x0A
    out     dx, al
    mov     dx, VGA_CRTC_DATA
    mov     al, [rel vga_cursor_start]
    out     dx, al
    add     rsp, 8
.done:
    ret

; edi = history offset in rows, ecx = start cell in video memory.
vga_render:
    sub     rsp, 8
    call    viewport_first_row
    add     rsp, 8
    lea     rdi, [VGA_MEM + rcx*2]
    mov     edx, VGA_ROWS
.row:
    mov     ecx, VGA_ROW_BYTES / 4
    rep     movsd
    cmp     rsi, r9
    cmove   rsi, r8
    dec     edx
    jnz     .row
    ret

; edi = history offset. Return first visible row and ring bounds.
viewport_first_row:
    add     edi, [rel vga_row]
    imul    edi, edi, VGA_ROW_BYTES
    mov     rsi, [rel vga_ram_row]
    sub     rsi, rdi
    lea     r8, [rel vga_ring]
    lea     r9, [rel vga_ring + VGA_RING_BYTES]
    cmp     rsi, r8
    jae     .start
    add     rsi, VGA_RING_BYTES
.start:
    ret

; void vga_putc_utf8(uint8 byte in dil)
; Streams UTF-8 bytes cleanly onto VGA text mode:
;   - ASCII passes straight through
;   - Cyrillic (U+0410..U+044F, U+0401, U+0451) transliterates cleanly to ASCII
;   - Common Unicode dashes/quotes map to '-', '\'', '"'
;   - Latin-1 maps to CP437 on VGA and extended glyphs on the framebuffer
;   - Other non-ASCII renders as '?' (COM1 serial ALWAYS gets raw UTF-8!)
vga_putc_utf8:
    movzx   eax, dil
    cmp     eax, 0x80
    jb      .ascii_fast

    ; Continuation byte 10xxxxxx?
    mov     ecx, eax
    and     ecx, 0xC0
    cmp     ecx, 0x80
    je      .cont

    ; Leading byte of multi-byte UTF-8 sequence
    cmp     eax, 0xE0
    jb      .lead2
    cmp     eax, 0xF0
    jb      .lead3
    ; 4-byte sequence
    and     eax, 0x07
    mov     [rel utf8_cp], eax
    mov     dword [rel utf8_rem], 3
    ret
.lead3:
    and     eax, 0x0F
    mov     [rel utf8_cp], eax
    mov     dword [rel utf8_rem], 2
    ret
.lead2:
    and     eax, 0x1F
    mov     [rel utf8_cp], eax
    mov     dword [rel utf8_rem], 1
    ret

.cont:
    mov     ecx, [rel utf8_rem]
    test    ecx, ecx
    jz      .ret
    mov     edx, [rel utf8_cp]
    shl     edx, 6
    and     eax, 0x3F
    or      edx, eax
    mov     [rel utf8_cp], edx
    dec     ecx
    mov     [rel utf8_rem], ecx
    jnz     .ret

    ; Complete Unicode codepoint in edx!
    ; Map Cyrillic U+0410..U+044F -> single ASCII translit char
    cmp     edx, 0x0401                 ; 'Ё'
    je      .emit_E
    cmp     edx, 0x0451                 ; 'ё'
    je      .emit_e
    cmp     edx, 0x0410
    jb      .chk_punct
    cmp     edx, 0x044F
    ja      .chk_punct
    sub     edx, 0x0410
    lea     rax, [rel cyr_ascii_tbl]
    movzx   eax, byte [rax + rdx]
    jmp     vga_emit_glyph

.chk_punct:
    cmp     edx, 0xA0
    jb      .extra_glyph
    cmp     edx, 0xFF
    ja      .extra_glyph
%if CONFIG_FRAMEBUFFER_CONSOLE
    cmp     byte [rel display_backend], 1
    je      .emit_latin1
%endif
    lea     rax, [rel latin1_cp437_tbl]
    movzx   eax, byte [rax + rdx - 0xA0]
    jmp     vga_emit_glyph
%if CONFIG_FRAMEBUFFER_CONSOLE
.emit_latin1:
    mov     eax, edx
    jmp     vga_emit_glyph
%endif

.extra_glyph:
%if CONFIG_FRAMEBUFFER_CONSOLE
    cmp     byte [rel display_backend], 1
    jne     .common_punct
    mov     al, 0x80                    ; Euro
    cmp     edx, 0x20AC
    je      vga_emit_glyph
    inc     eax                         ; Uppercase OE
    cmp     edx, 0x0152
    je      vga_emit_glyph
    inc     eax                         ; Lowercase OE
    cmp     edx, 0x0153
    je      vga_emit_glyph
    inc     eax                         ; Uppercase Y with diaeresis
    cmp     edx, 0x0178
    je      vga_emit_glyph
.common_punct:
%endif
    cmp     edx, 0x2013                 ; en-dash
    je      .emit_dash
    cmp     edx, 0x2014                 ; em-dash
    je      .emit_dash
    cmp     edx, 0x2018                 ; left single quote
    je      .emit_sq
    cmp     edx, 0x2019                 ; right single quote
    je      .emit_sq
    cmp     edx, 0x201C                 ; left double quote
    je      .emit_dq
    cmp     edx, 0x201D                 ; right double quote
    je      .emit_dq
    cmp     edx, 0x2022                 ; bullet
    je      .emit_star
    mov     al, '?'
    jmp     vga_emit_glyph

.emit_E:    mov al, 'E'
            jmp vga_emit_glyph
.emit_e:    mov al, 'e'
            jmp vga_emit_glyph
.emit_dash: mov al, '-'
            jmp vga_emit_glyph
.emit_sq:   mov al, "'"
            jmp vga_emit_glyph
.emit_dq:   mov al, '"'
            jmp vga_emit_glyph
.emit_star: mov al, '*'
            jmp vga_emit_glyph

.ascii_fast:
    mov     dword [rel utf8_rem], 0
    jmp     vga_emit_glyph
.ret:
    ret
%endif

; ============================================================================
; Unified Console Output (COM1 Raw UTF-8 + VGA Text Mode)
; ============================================================================

console_clear:
%if !CONFIG_SERIAL_ONLY
    mov     edi, VGA_ATTR_GREY
    call    vga_clear
%endif
    lea     rdi, [rel serial_clear]
%if CONFIG_SERIAL_ONLY
    call    serial_write_cstr
    mov     byte [rel serial_line_has_text], 0
    ret
%else
    jmp     serial_write_cstr
%endif

; void console_putc(uint8 ch in dil)
console_putc:
    push    rbx
    mov     bl, dil
    call    ip_checkpoint
    mov     al, bl
    call    serial_putc
%if !CONFIG_SERIAL_ONLY
    movzx   edi, bl
    call    vga_putc_utf8
    call    vga_update_cursor
%endif
    pop     rbx
    ret

%include "console_frame.inc"

; rdi = bytes, rsi = length. The interruptible form returns an error
; string or zero. Both forms batch the VGA hardware cursor update.
console_write:
    xor     edx, edx
    jmp     console_write_bytes
console_write_interruptible:
    mov     edx, 1
console_write_bytes:
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     r12, rdi
    mov     r13, rsi
    mov     r14d, edx
    xor     ebx, ebx
.next_batch:
    test    r14d, r14d
    jz      .lp
    call    console_cancel_check
    test    rax, rax
    jnz     .done
.lp:
    cmp     rbx, r13
    jae     .complete
    movzx   eax, byte [r12 + rbx]
%if !CONFIG_SERIAL_ONLY
    push    rax
%endif
    call    serial_putc
%if !CONFIG_SERIAL_ONLY
    pop     rdi
    call    vga_putc_utf8
%endif
    inc     rbx
    test    bl, 63
    jnz     .lp
    call    ip_checkpoint
    cmp     rbx, r13
    jb      .next_batch
.complete:
    xor     eax, eax
    test    r14d, r14d
    jz      .done
    call    console_cancel_check
.done:
%if !CONFIG_SERIAL_ONLY
    mov     r14, rax
    call    vga_update_cursor
    mov     rax, r14
%endif
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; void console_write_cstr(const char *s in rdi)
console_write_cstr:
    push    rbx
    mov     rbx, rdi
.lp:
    movzx   eax, byte [rbx]
    test    al, al
    jz      .done
%if !CONFIG_SERIAL_ONLY
    push    rax
%endif
    call    serial_putc
%if !CONFIG_SERIAL_ONLY
    pop     rdi
    call    vga_putc_utf8
%endif
    inc     rbx
    test    bl, 63
    jnz     .lp
    call    ip_checkpoint
    jmp     .lp
.done:
%if !CONFIG_SERIAL_ONLY
    call    vga_update_cursor
%endif
    pop     rbx
    ret

; ============================================================================
; 3. PS/2 Keyboard Driver (0x60 / 0x64 polling, Scancode Set 1 -> ASCII)
; ============================================================================

%if !CONFIG_SERIAL_ONLY
; Return ASCII, a special key event, or -1 if no key was decoded.
struc keyboard_state
    .shift: resb 1
    .ctrl: resb 1
    .extended: resb 1
    .pause_bytes: resb 1
    .alt: resb 1
%if CONFIG_AZERTY
    .accent: resb 1
%endif
endstruc

%if CONFIG_AZERTY
%include "azerty.inc"
%endif

ps2_try_getc:
%if CONFIG_AZERTY
    cmp     dword [rel fr_pending], 0
    jne     fr_next_byte
%endif
    lea     rdx, [rel ps2_state]
    in      al, PS2_STATUS
    cmp     al, 0xff
    je      .usb
    test    al, 0x01                    ; Output buffer full?
    jz      .usb
    test    al, 0x20                    ; Mouse data? Skip
    jnz     .drain_none

    xor     eax, eax
    in      al, PS2_DATA

    jmp     .decode
.usb:
%if CONFIG_USB_KEYBOARD
    extern usb2ps2_poll, usb2ps2_kbd_byte
    push rcx
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    call usb2ps2_poll
    call usb2ps2_kbd_byte
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rcx
    test eax, eax
    js .none
    lea rdx, [rel usb_state]
%else
    jmp .none
%endif
.decode:
    ; Consume the remaining bytes of the Pause key sequence.
    cmp     byte [rdx + keyboard_state.pause_bytes], 0
    jne     .pause_byte
    cmp     al, 0xE0
    je      .prefix
    cmp     al, 0xE1
    je      .pause
    cmp     byte [rdx + keyboard_state.extended], 0
    jne     .extended

    ; Track Left/Right Shift make & break
    cmp     al, 0x2A                    ; LShift make
    je      .shift_on
    cmp     al, 0x36                    ; RShift make
    je      .right_shift_on
    cmp     al, 0xAA                    ; LShift break
    je      .shift_off
    cmp     al, 0xB6                    ; RShift break
    je      .right_shift_off

    cmp     al, 0x1D
    je      .ctrl_left_on
    cmp     al, 0x9D
    je      .ctrl_left_off

    cmp     al, 0x38
    je      .alt_on
    cmp     al, 0xb8
    je      .alt_off
    ; Ignore other key releases (bit 7 set)
    test    al, 0x80
    jnz     .none

    ; Translate a set-1 make code into a console byte.
.translate:
%if CONFIG_AZERTY
    call    fr_translate
%else
    push    rdx
    cmp     byte [rdx + keyboard_state.shift], 0
    jne     .use_shift
    lea     rdx, [rel ps2_tbl_norm]
    jmp     .lookup
.use_shift:
    lea     rdx, [rel ps2_tbl_shift]
.lookup:
    movzx   eax, byte [rdx + rax]
    pop     rdx
%endif
    test    eax, eax
    jz      .none
    cmp     byte [rdx + keyboard_state.ctrl], 0
    je      .key
    cmp     al, 0x5c                    ; Ctrl+backslash
    jne     .ctrl_letter
    cmp     byte [rel terminal_active], 0
    je      .none
    mov     eax, KEY_TERMINAL_BREAK
    ret
.ctrl_letter:
    or      al, 0x20
    sub     eax, 'a'
    cmp     eax, 'z' - 'a'
    ja      .none
    inc     eax
.key:
    cmp     byte [rel terminal_active], 0
    je      .return
%if CONFIG_AZERTY
    test    byte [rdx + keyboard_state.alt], 1 ; Right Alt is AltGr.
%else
    cmp     byte [rdx + keyboard_state.alt], 0
%endif
    je      .return
    or      eax, KEY_ALT
.return:
    ret
.alt_on:
    or      byte [rdx + keyboard_state.alt], 1
    jmp     .none
.alt_off:
    and     byte [rdx + keyboard_state.alt], ~1
    jmp     .none
.right_alt_on:
    or      byte [rdx + keyboard_state.alt], 2
    jmp     .none
.right_alt_off:
    and     byte [rdx + keyboard_state.alt], ~2
    jmp     .none

.ctrl_left_on:
    or      byte [rdx + keyboard_state.ctrl], 1
    jmp     .none
.ctrl_left_off:
    and     byte [rdx + keyboard_state.ctrl], ~1
    jmp     .none
.ctrl_right_on:
    or      byte [rdx + keyboard_state.ctrl], 2
    jmp     .none
.ctrl_right_off:
    and     byte [rdx + keyboard_state.ctrl], ~2
    jmp     .none
.shift_on:
    or      byte [rdx + keyboard_state.shift], 1
    jmp     .none
.shift_off:
    and     byte [rdx + keyboard_state.shift], ~1
    jmp     .none
.right_shift_on:
    or      byte [rdx + keyboard_state.shift], 2
    jmp     .none
.right_shift_off:
    and     byte [rdx + keyboard_state.shift], ~2
    jmp     .none
.prefix:
    mov     byte [rdx + keyboard_state.extended], 1
    jmp     .none
.pause:
    mov     byte [rdx + keyboard_state.extended], 0
    mov     byte [rdx + keyboard_state.pause_bytes], 5
    jmp     .none
.pause_byte:
    dec     byte [rdx + keyboard_state.pause_bytes]
    jmp     .none
.extended:
    mov     byte [rdx + keyboard_state.extended], 0
    cmp     al, 0x38
    je      .right_alt_on
    cmp     al, 0xb8
    je      .right_alt_off
    cmp     al, 0x1D
    je      .ctrl_right_on
    cmp     al, 0x9D
    je      .ctrl_right_off
    cmp     al, 0x1C                    ; Keypad Enter
    je      .translate
    cmp     al, 0x35                    ; Keypad Divide
%if CONFIG_AZERTY
    jne     .navigation
    mov     eax, '/'
    jmp     .key
.navigation:
%else
    je      .translate
%endif
    sub     eax, 0x47
    cmp     eax, 0x53 - 0x47
    ja      .none
    lea     rdx, [rel ps2_extended_keys]
    movsx   eax, word [rdx + rax * 2]
    ret
.drain_none:
    in      al, PS2_DATA
.none:
    mov     eax, -1
    ret
%endif

; ============================================================================
; Input interrupts and interactive line reader
; ============================================================================
console_input_init:
    ; Remap legacy IRQs above CPU exceptions in cascaded 8086 mode.
    mov     al, 0x11
    out     PIC_MASTER_CMD, al
    out     PIC_SLAVE_CMD, al
    mov     al, PIC_MASTER_VECTOR
    out     PIC_MASTER_DATA, al
    mov     al, PIC_SLAVE_VECTOR
    out     PIC_SLAVE_DATA, al
    mov     al, 1 << 2                  ; Slave connected to master IRQ2
    out     PIC_MASTER_DATA, al
    mov     al, 2
    out     PIC_SLAVE_DATA, al
    mov     al, 1                       ; 8086 mode on both PICs
    out     PIC_MASTER_DATA, al
    out     PIC_SLAVE_DATA, al
    mov     al, 0xFF
    out     PIC_SLAVE_DATA, al
%if CONFIG_SERIAL_ONLY
    mov     al, 0xFF ^ (1 << 4)          ; COM1 only
%else
    mov     al, 0xFF ^ ((1 << 1) | (1 << 4)) ; PS/2 keyboard and COM1
%endif
    out     PIC_MASTER_DATA, al

    mov     dx, COM1_IER
    mov     al, 1                       ; Receive data available
    out     dx, al
%if CONFIG_USB_KEYBOARD
    cmp byte [rel usb_input_active], 0
    jne net_timer.fast_timer
%endif
    ret

; The handler wakes the reader. The foreground code drains the device.
console_input_irq:
    push    rax
    mov     al, PIC_EOI
    out     PIC_MASTER_CMD, al
    pop     rax
    iretq

; edi = nonzero to enable the network timer. esi = nonzero for 5 ms.
net_timer:
    cmp byte [rel usb_input_active], 0
    jne .fast_timer
    ; IRQ0 belongs to the scheduler when the LAPIC timer is unavailable.
    cmp     byte [rel scheduler_pit_active], 0
    je      .network
.fast_timer:
    mov     edi, 1
    mov     esi, 1
.network:
    in      al, PIC_MASTER_DATA
    or      al, 1
    test    edi, edi
    jz      .mask
    push    rax
    mov     al, 0x34                   ; Channel 0, periodic mode, low/high.
    out     0x43, al
    mov     ax, 23864
    test    esi, esi
    jnz     .fast
    cmp     byte [rel net_irq_line], 0
    je      .reload
    mov     ax, 59659                 ; 50 ms watchdog in interrupt mode.
    jmp     .reload
.fast:
    mov     ax, 5966
.reload:
    out     0x40, al
    mov     al, ah
    out     0x40, al
    pop     rax
    and     al, 0xFE
.mask:
    out     PIC_MASTER_DATA, al
    ret

; Wake HLT in the kernel, or service the foreground app on its kernel stack.
net_timer_irq:
    test    byte [rsp + 8], 3          ; Saved CS
    jnz     user_timer_irq
    jmp     console_input_irq

; int64 console_readline(char *buf in rdi, uint64 max_len in rsi)
; Returns length >= 0 (NUL-terminated), -1 on Ctrl-D, or LINE_TOO_LONG
; after consuming an overlong line through its terminator.
; ============================================================================
%include "console_edit.inc"

; ============================================================================
; 4. PIT Channel 2 Delay & RDTSC Calibrated Nanosecond Timer
; ============================================================================

; Internal: wait for exact N PIT ticks (1..65535 in edi) using PIT Channel 2
pit_wait_ticks:
    mov     ecx, edi
    ; Gate CH2 ON (bit 0 = 1), Speaker OFF (bit 1 = 0)
    in      al, PIT_PORT_B
    and     al, 0xFC                    ; clear bits 0,1
    out     PIT_PORT_B, al
    or      al, 0x01                    ; enable CH2 gate
    out     PIT_PORT_B, al

    ; Program CH2: mode 0 (interrupt on terminal count), lobyte/hibyte
    mov     al, 0xB0
    out     PIT_CMD, al
    mov     al, cl
    out     PIT_CH2_DATA, al
    mov     al, ch
    out     PIT_CH2_DATA, al

    ; Poll OUT2 (bit 5 of port 0x61) until high
.wait:
%ifdef TEST_REBOOT_NO_RESET
    cmp     byte [rel test_reboot_attempted], 0 ; Model a stuck OUT2 after reset.
    jne     .wait
%endif
    in      al, PIT_PORT_B
    test    al, 0x20
    jz      .wait
    ret

; void pit_delay_us(uint64 us in rdi)
; Accurate microsecond delay using PIT Channel 2 (supports arbitrary durations).
pit_delay_us:
    push    rbx
    ; Total PIT ticks = us * 1193182 / 1000000
    mov     rax, rdi
    mov     rcx, PIT_FREQ_HZ
    mul     rcx
    mov     rcx, 1000000
    div     rcx
    test    rax, rax
    jnz     .have_ticks
    mov     rax, 1
.have_ticks:
    mov     rbx, rax
.chunk_lp:
    test    rbx, rbx
    jz      .done
    mov     rdi, rbx
    cmp     rdi, 50000
    jbe     .run_chunk
    mov     rdi, 50000
.run_chunk:
    sub     rbx, rdi
    call    pit_wait_ticks
    jmp     .chunk_lp
.done:
    pop     rbx
    ret

; void timer_init(void)
; Calibrates RDTSC frequency against PIT Channel 2 using the median of three 20 ms windows
; (23,864 PIT ticks = 20.0003 ms).
timer_init:
    push    rbx
    push    r12
    push    r13
    push    r14

    ; Warm up PIT channel 2 briefly (1 ms)
    mov     edi, 1193
    call    pit_wait_ticks

    call    .measure
    mov     r13, rax
    call    .measure
    mov     r14, rax
    call    .measure

    ; Order the first two samples, then clamp the third between them.
    cmp     r13, r14
    jbe     .ordered
    xchg    r13, r14
.ordered:
    cmp     rax, r13
    cmovb   rax, r13
    cmp     rax, r14
    cmova   rax, r14

    ; tsc_hz = (delta_tsc * 1,193,182) / 23864
    mov     rcx, PIT_FREQ_HZ
    mul     rcx                         ; rdx:rax = delta_tsc * PIT_FREQ_HZ
    mov     rcx, 23864
    cmp     rdx, rcx
    jae     .fallback
    div     rcx                         ; rax = tsc_hz

    ; Sanity floor (>= 100 MHz) to prevent division by zero in weird emulators
    cmp     rax, 100000000
    jae     .measured
.fallback:
    mov     rax, 2000000000             ; fallback 2.0 GHz
    mov     [rel g_tsc_hz], rax
    jmp     .done
.measured:
    mov     [rel g_tsc_hz], rax
    mov     rcx, 16000000000
    cmp     rax, rcx
    ja      .done
    mov     eax, 1
    cpuid
    test    edx, 1 << 4                 ; TSC
    jz      .clock_done
    mov     eax, 0x80000000
    cpuid
    cmp     eax, 0x80000007
    jb      .clock_done
    mov     eax, 0x80000007
    cpuid
    test    edx, 1 << 8                 ; Invariant TSC
    jz      .clock_done
    mov     rax, [rel g_tsc_hz]
    mov     [rel reboot_tsc_hz], rax
.clock_done:

.done:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

.measure:
    ; Measure RDTSC across 23,864 PIT ticks (~20.000 ms)
    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    mov     r12, rax                    ; t0

    mov     edi, 23864
    call    pit_wait_ticks

    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    sub     rax, r12                    ; delta_tsc
    ja      .sample_done
    xor     eax, eax
.sample_done:
    ret

; uint64 timer_ns(void) -> rax = nanoseconds since boot (_start)
timer_ns:
    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    sub     rax, [rel g_boot_tsc]
    jnc     .pos
    xor     eax, eax
.pos:
    mov     rcx, 1000000000
    mul     rcx                         ; rdx:rax = delta_tsc * 1e9
    div     qword [rel g_tsc_hz]        ; rax = ns
    ret

; ============================================================================
; 5. QEMU reset and poweroff
; ============================================================================
%include "reboot.inc"

%include "reboot_wait.inc"

qemu_shutdown:
    ; QEMU PIIX4 / i440fx / q35 ACPI S5 shutdown
    mov     dx, 0x604
    mov     ax, 0x2000
    out     dx, ax

    ; Older QEMU / Bochs ACPI shutdown
    mov     dx, 0xB004
    mov     ax, 0x2000
    out     dx, ax

    ; VirtualBox ACPI shutdown
    mov     dx, 0x4004
    mov     ax, 0x3400
    out     dx, ax

    ; QEMU isa-debug-exit device (if enabled)
    mov     dx, 0x501
    xor     al, al
    out     dx, al

.halt:
    cli
    hlt
    jmp     .halt

; ============================================================================
; Read-only Lookup Tables
; ============================================================================
section .rodata

serial_clear: db 27, "[2J", 27, "[H", 0

%if !CONFIG_SERIAL_ONLY
; Unicode U+00A0..U+00FF in CP437, with ? for unavailable glyphs.
latin1_cp437_tbl:
    db 0xFF, 0xAD, 0x9B, 0x9C, 0x3F, 0x9D, 0x3F, 0x3F, 0x3F, 0x3F, 0xA6, 0xAE, 0xAA, 0x3F, 0x3F, 0x3F
    db 0xF8, 0xF1, 0xFD, 0x3F, 0x3F, 0xE6, 0x3F, 0xFA, 0x3F, 0x3F, 0xA7, 0xAF, 0xAC, 0xAB, 0x3F, 0xA8
    db 0x3F, 0x3F, 0x3F, 0x3F, 0x8E, 0x8F, 0x92, 0x80, 0x3F, 0x90, 0x3F, 0x3F, 0x3F, 0x3F, 0x3F, 0x3F
    db 0x3F, 0xA5, 0x3F, 0x3F, 0x3F, 0x3F, 0x99, 0x3F, 0x3F, 0x3F, 0x3F, 0x3F, 0x9A, 0x3F, 0x3F, 0xE1
    db 0x85, 0xA0, 0x83, 0x3F, 0x84, 0x86, 0x91, 0x87, 0x8A, 0x82, 0x88, 0x89, 0x8D, 0xA1, 0x8C, 0x8B
    db 0x3F, 0xA4, 0x95, 0xA2, 0x93, 0x3F, 0x94, 0xF6, 0x3F, 0x97, 0xA3, 0x96, 0x81, 0x3F, 0x3F, 0x98

; Cyrillic U+0410..U+044F (А..Я, а..я) -> single-char ASCII translit for VGA
cyr_ascii_tbl:
    ; А Б В Г Д Е Ж З И Й К Л М Н О П Р С Т У Ф Х Ц Ч Ш Щ Ъ Ы Ь Э Ю Я
    db 'A','B','V','G','D','E','Z','Z','I','Y','K','L','M','N','O','P'
    db 'R','S','T','U','F','H','C','C','S','S',"'",'Y',"'",'E','U','A'
    ; а б в г д е ж з и й к л м н о п р с т у ф х ц ч ш щ ъ ы ь э ю я
    db 'a','b','v','g','d','e','z','z','i','y','k','l','m','n','o','p'
    db 'r','s','t','u','f','h','c','c','s','s',"'",'y',"'",'e','u','a'

; PS/2 Scancode Set 1 -> ASCII (unshifted, 128 bytes)
ps2_extended_keys:
    dw KEY_HOME, KEY_UP, KEY_PAGE_UP, -1, KEY_LEFT, -1, KEY_RIGHT
    dw -1, KEY_END, KEY_DOWN, KEY_PAGE_DOWN, -1, KEY_DELETE

%if !CONFIG_AZERTY
ps2_tbl_norm:
    db 0,   27,  '1', '2', '3', '4', '5', '6', '7', '8', '9', '0', '-', '=', 8,   9
    db 'q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o', 'p', '[', ']', 10,  0,   'a', 's'
    db 'd', 'f', 'g', 'h', 'j', 'k', 'l', ';', "'", '`', 0,   '\', 'z', 'x', 'c', 'v'
    db 'b', 'n', 'm', ',', '.', '/', 0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0
    times 64 db 0

; PS/2 Scancode Set 1 -> ASCII (shifted, 128 bytes)
ps2_tbl_shift:
    db 0,   27,  '!', '@', '#', '$', '%', '^', '&', '*', '(', ')', '_', '+', 8,   9
    db 'Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P', '{', '}', 10,  0,   'A', 'S'
    db 'D', 'F', 'G', 'H', 'J', 'K', 'L', ':', '"', '~', 0,   '|', 'Z', 'X', 'C', 'V'
    db 'B', 'N', 'M', '<', '>', '?', 0,   '*', 0,   ' ', 0,   0,   0,   0,   0,   0
    times 64 db 0
%endif
%endif

; ============================================================================
; Driver State (.bss)
; ============================================================================
section .bss
alignb 8
global usb_input_active
usb_input_active: resb 1
alignb 8
g_tsc_hz:       resq 1
reboot_tsc_hz:  resq 1                  ; Zero when the measured rate is untrusted.
%ifdef TEST_REBOOT_NO_RESET
test_reboot_attempted: resb 1
%endif
%if CONFIG_SERIAL_ONLY
serial_line_has_text: resb 1
%else
vga_row:        resd 1
vga_col:        resd 1
vga_start_cell: resd 1
vga_write_cell: resd 1               ; First VGA cell of the current output row
vga_history_count: resd 1
vga_view_offset: resd 1
utf8_cp:        resd 1
utf8_rem:       resd 1
vga_attr:       resb 1
vga_cursor_start: resb 1
%if CONFIG_USB_KEYBOARD
usb_state: resb keyboard_state_size
%endif
ps2_state: resb keyboard_state_size
alignb 8
vga_ram_row:    resq 1
vga_ring:       resb VGA_RING_BYTES
%endif
last_was_cr:    resb 1

%include "history.inc"

%if CONFIG_FRAMEBUFFER_CONSOLE
extern g_mb_magic, g_mb_info, framebuffer_map_uc
%include "framebuffer.inc"
%endif
%include "console_input.inc"

%include "terminal_console.inc"

section .bss
reboot_requested: resb 1
section .text
command_wrap:
    cmp     byte [rdi], 0
    je      .show
    push    rbx
    mov     rbx, rdi
    lea     rsi, [rel wrap_on]
    call    str_eq
    test    eax, eax
    jnz     .on
    mov     rdi, rbx
    lea     rsi, [rel wrap_off]
    call    str_eq
    test    eax, eax
    jz      .usage
    mov     byte [rel wrap_columns], 1
    pop     rbx
    jmp     .show
.on:
    mov     byte [rel wrap_columns], 0
    pop     rbx
.show:
%if CONFIG_SERIAL_ONLY
    lea     rdi, [rel wrap_serial]
%else
    lea     rdi, [rel wrap_words_text]
    cmp     byte [rel wrap_columns], 0
    je      .print
    lea     rdi, [rel wrap_columns_text]
%endif
.print:
    jmp     console_write_cstr
.usage:
    pop     rbx
    lea     rdi, [rel wrap_usage]
    jmp     console_write_cstr
section .rodata
wrap_on: db "on", 0
wrap_off: db "off", 0
wrap_usage: db "Usage: wrap [on|off]", 10, 0
wrap_words_text: db "Display wrapping: words", 10, 0
wrap_columns_text: db "Display wrapping: columns", 10, 0
wrap_serial: db "Display wrapping unavailable in serial-only builds.", 10, 0
section .bss
wrap_columns: resb 1
console_raw_depth: resb 1
