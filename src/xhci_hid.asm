; USB HID boot protocol and PS/2-compatible queues, adapted from llm.asm (MIT).
bits 64
default rel
%include "xhci.inc"

%define H_KDCI   (D_PRIV + 0)
%define H_MDCI   (D_PRIV + 4)
%define H_KMPS   (D_PRIV + 8)
%define H_MMPS   (D_PRIV + 12)
%define H_KINT   (D_PRIV + 16)
%define H_MINT   (D_PRIV + 20)
%define H_KIF    (D_PRIV + 24)
%define H_MIF    (D_PRIV + 28)
%define H_CFGVAL (D_PRIV + 32)
%define H_KPREV  (D_PRIV + 40)

extern xhci_control, xhci_configure, xhci_submit, xhci_recover, xhci_init, xhci_poll
global usb2ps2_kbd_byte, usb2ps2_mouse_byte, usb2ps2_init, usb2ps2_poll
global hid_probe, hid_start, hid_complete, hid_room

section .text
usb2ps2_init:
    mov     dword [rel g_kbd_head], 0
    mov     dword [rel g_kbd_tail], 0
    mov     dword [rel g_ms_head], 0
    mov     dword [rel g_ms_tail], 0
    mov     qword [rel modifier_holders], 0
    sub     rsp, 8
    call    xhci_init
    add     rsp, 8
    movzx   eax, byte [rel hid_active]
    ret

usb2ps2_poll:
    jmp     xhci_poll

hid_probe:
    push    r12
    push    r14
    sub     rsp, 24
    mov     r14, rdi
    mov     r12, rsi
    ; parse descriptors for boot keyboard / mouse interrupt-IN endpoints
    mov     rsi, r12
    cmp     edx, 9
    jb      .fail
    cmp     word [rsi], 0x0209
    jne     .fail
    movzx   ecx, word [rsi + 2]
    cmp     edx, ecx
    cmova   edx, ecx
    cmp     edx, 9
    jb      .fail
    lea     r9, [rsi + rdx]
    xor     r10d, r10d                  ; 0 none, 1 kbd, 2 mouse
    xor     r11d, r11d                  ; interface number
.pl:
    lea     rax, [rsi + 2]
    cmp     rax, r9
    ja      .pd
    movzx   eax, byte [rsi]
    cmp     eax, 2
    jb      .fail
    lea     rcx, [rsi + rax]
    cmp     rcx, r9
    ja      .pd                         ; incomplete final descriptor
    movzx   edx, byte [rsi + 1]
    cmp     edx, 2
    jne     .n2
    cmp     eax, 9
    jb      .fail
    movzx   ecx, byte [rsi + 5]
    mov     [r14 + H_CFGVAL], ecx
    jmp     .pn
.n2:
    cmp     edx, 4
    jne     .n4
    cmp     eax, 9
    jb      .fail
    xor     r10d, r10d
    cmp     byte [rsi + 5], 3           ; HID class
    jne     .pn
    cmp     byte [rsi + 6], 1           ; boot subclass
    jne     .pn
    movzx   r11d, word [rsi + 2]       ; interface number and alternate setting
    cmp     byte [rsi + 7], 1
    jne     .pn
    mov     r10d, 1
    jmp     .pn
.n4:
    cmp     edx, 5
    jne     .pn
    cmp     eax, 7
    jb      .fail
    test    r10d, r10d
    jz      .pn
    movzx   ecx, byte [rsi + 3]
    and     ecx, 3
    cmp     ecx, 3                      ; interrupt
    jne     .pn
    test    byte [rsi + 2], 0x80        ; IN
    jz      .pn
    movzx   ecx, byte [rsi + 2]
    and     ecx, 15
    lea     ecx, [rcx*2 + 1]            ; DCI
    movzx   edx, word [rsi + 4]
    and     edx, 0x7FF
    cmp     edx, 64
    jbe     .mp
    mov     edx, 64
.mp:
    movzx   r8d, byte [rsi + 6]
    cmp     r10d, 1
    jne     .ms
    cmp     dword [r14 + H_KDCI], 0
    jne     .cl
    mov     [r14 + H_KDCI], ecx
    mov     [r14 + H_KMPS], edx
    mov     [r14 + H_KINT], r8d
    mov     [r14 + H_KIF], r11d
    jmp     .cl
.ms:
    cmp     dword [r14 + H_MDCI], 0
    jne     .cl
    mov     [r14 + H_MDCI], ecx
    mov     [r14 + H_MMPS], edx
    mov     [r14 + H_MINT], r8d
    mov     [r14 + H_MIF], r11d
.cl:
    xor     r10d, r10d
.pn:
    movzx   eax, byte [rsi]
    add     rsi, rax
    jmp     .pl
.pd:
    mov     eax, [r14 + H_KDCI]
    or      eax, [r14 + H_MDCI]
    jz      .nothid
    ; The controller sees only endpoint descriptors, in keyboard/mouse order.
    xor     edx, edx
    mov     eax, [r14 + H_KDCI]
    test    eax, eax
    jz      .mouse_entry
    mov     [rsp + XHCI_EPT_DCI], eax
    mov     eax, [r14 + H_KMPS]
    mov     [rsp + XHCI_EPT_MPS], eax
    mov     eax, [r14 + H_KINT]
    mov     [rsp + XHCI_EPT_INTV], eax
    inc     edx
.mouse_entry:
    mov     eax, [r14 + H_MDCI]
    test    eax, eax
    jz      .configure
    imul    ecx, edx, XHCI_EPT_SIZE
    mov     [rsp + rcx + XHCI_EPT_DCI], eax
    mov     eax, [r14 + H_MMPS]
    mov     [rsp + rcx + XHCI_EPT_MPS], eax
    mov     eax, [r14 + H_MINT]
    mov     [rsp + rcx + XHCI_EPT_INTV], eax
    inc     edx
.configure:
    mov     rdi, r14
    mov     rsi, rsp
    mov     ecx, [r14 + H_CFGVAL]
    call    xhci_configure
    test    eax, eax
    jnz     .fail
    ; SET_CONFIGURATION activates alternate zero on every interface.
    mov     eax, [r14 + H_KIF]
    test    ah, ah
    jz      .protocol
    movzx   esi, al                     ; wIndex = interface number
    shl     rsi, 32
    and     eax, 0xff00
    shl     eax, 8                      ; wValue = alternate setting
    or      rsi, rax
    or      rsi, 0x0b01                 ; SET_INTERFACE, standard/interface
    mov     rdi, r14
    xor     edx, edx
    xor     ecx, ecx
    xor     r8d, r8d
    call    xhci_control
    test    eax, eax
    jnz     .fail
.protocol:
    ; Require boot protocol before interpreting fixed-size reports.
    cmp     dword [r14 + H_KDCI], 0
    je      .sp2
    mov     rdi, r14
    mov     esi, [r14 + H_KIF]
    and     esi, 0xFF
    shl     rsi, 32
    or      rsi, 0x0B21
    xor     edx, edx
    xor     ecx, ecx
    xor     r8d, r8d
    call    xhci_control
    test    eax, eax
    jnz     .fail
.sp2:
    cmp     dword [r14 + H_MDCI], 0
    je      .reg
    mov     rdi, r14
    mov     esi, [r14 + H_MIF]
    and     esi, 0xFF
    shl     rsi, 32
    or      rsi, 0x0B21
    xor     edx, edx
    xor     ecx, ecx
    xor     r8d, r8d
    call    xhci_control
    test    eax, eax
    jnz     .fail
.reg:
    xor     eax, eax
    jmp     .done
.nothid:
    mov     eax, 1
    jmp     .done
.fail:
    mov     eax, -1
.done:
    add     rsp, 24
    pop     r14
    pop     r12
    ret

hid_start:
    mov     byte [rel hid_active], 1
    push    r14
    mov     r14, rdi
    xor     esi, esi
    call    xhci_submit
    cmp     dword [r14 + H_KDCI], 0
    je      .done
    cmp     dword [r14 + H_MDCI], 0
    je      .done
    mov     rdi, r14
    mov     esi, 1
    call    xhci_submit
.done:
    pop     r14
    ret

; Preserve room for all set-1 transitions from a single HID boot report.
hid_room:
    mov     eax, [rel g_kbd_tail]
    sub     eax, [rel g_kbd_head]
    dec     eax
    and     eax, 127
    cmp     eax, 2 * (8 + 6 + 6)
    setae   al
    movzx   eax, al
    ret

; dev, endpoint index, completion code, actual length, DMA buffer.
hid_complete:
    push    r14
    push    r12
    sub     rsp, 8
    mov     r14, rdi
    mov     r12d, esi
    test    esi, esi
    jnz     .mouse
    cmp     dword [r14 + H_KDCI], 0
    je      .mouse
    cmp     edx, 1
    je      .keyboard
    cmp     edx, 13
    je      .keyboard
    cmp     edx, 2
    je      .rearm
    cmp     edx, 6
    sete    dl
    movzx   edx, dl
    call    xhci_recover
    jmp     .done
.keyboard:
    cmp     ecx, 8
    jb      .rearm
    mov     rsi, r8
    call    kbd_report
    jmp     .rearm
.mouse:
    cmp     edx, 1
    je      .mouse_report
    cmp     edx, 13
    jne     .done
.mouse_report:
    cmp     ecx, 3
    jb      .rearm
    mov     rsi, r8
    call    mouse_report
.rearm:
    mov     rdi, r14
    mov     esi, r12d
    call    xhci_submit
.done:
    add     rsp, 8
    pop     r12
    pop     r14
    ret

kbd_emit:
    push    rcx
    mov     ecx, [rel g_kbd_head]
    lea     r11, [rel g_kbd_buf]
    test    r10d, 0x100
    jz      .code
    mov     byte [r11 + rcx], 0xE0
    inc     ecx
    and     ecx, 127
.code:
    mov     [r11 + rcx], r10b
    inc     ecx
    and     ecx, 127
    mov     [rel g_kbd_head], ecx
    pop     rcx
    ret

hid_to_set1:                            ; eax = usage -> eax = code | E0<<8, 0 = none
    cmp     eax, 0x66
    jae     .none
    lea     rdx, [rel hid_tbl]
    movzx   eax, byte [rdx + rax]
    test    al, 0x80
    jz      .r
    and     eax, 0x7F
    or      eax, 0x100
.r: ret
.none:
    xor     eax, eax
    ret

kbd_report:                             ; rsi = 8-byte report, r14 = dev state
    movzx   eax, byte [rsi]
    movzx   ecx, byte [r14 + H_KPREV]
    mov     edx, eax
    xor     edx, ecx                    ; changed modifier bits
    xor     r8d, r8d
.mb:
    bt      edx, r8d
    jnc     .mn
    lea     r9, [rel mod_tbl]
    movzx   r10d, word [r9 + r8*2]
    bt      eax, r8d
    lea     rdi, [rel modifier_holders]
    jnc     .release_modifier
    inc     byte [rdi + r8]
    cmp     byte [rdi + r8], 1
    jne     .mn
    jmp     .mk
.release_modifier:
    dec     byte [rdi + r8]
    jnz     .mn
    or      r10d, 0x80                  ; break
.mk:
    call    kbd_emit
.mn:
    inc     r8d
    cmp     r8d, 8
    jb      .mb
    ; HID boot protocol reports an indeterminate key array on rollover.
    ; Modifiers remain valid; keep the last known ordinary keys until the
    ; next valid array so held keys are not released and pressed again.
    mov     [r14 + H_KPREV], al
    mov     ecx, 2
.check_array:
    movzx   edx, byte [rsi + rcx]
    dec     edx
    cmp     edx, 2                      ; ErrorRollOver, POSTFail, ErrorUndefined
    jbe     .done
    inc     ecx
    cmp     ecx, 8
    jb      .check_array
    mov     r8d, 2                      ; keys released
.bk:
    movzx   eax, byte [r14 + r8 + H_KPREV]
    cmp     eax, 4
    jb      .bkn
    lea     rdi, [rsi + 2]
    mov     ecx, 6
    repne   scasb
    je      .bkn
    movzx   eax, byte [r14 + r8 + H_KPREV]
    call    hid_to_set1
    test    eax, eax
    jz      .bkn
    or      eax, 0x80
    mov     r10d, eax
    call    kbd_emit
.bkn:
    inc     r8d
    cmp     r8d, 8
    jb      .bk
    mov     r8d, 2                      ; keys pressed
.ml:
    movzx   eax, byte [rsi + r8]
    cmp     eax, 4
    jb      .mln
    lea     rdi, [r14 + H_KPREV + 2]
    mov     ecx, 6
    repne   scasb
    je      .mln
    movzx   eax, byte [rsi + r8]
    call    hid_to_set1
    test    eax, eax
    jz      .mln
    mov     r10d, eax
    call    kbd_emit
.mln:
    inc     r8d
    cmp     r8d, 8
    jb      .ml
    mov     rax, [rsi]
    mov     [r14 + H_KPREV], rax
.done:
    ret

; ---------------------------------------------------------------------------
; mouse: HID boot report (buttons, dx, dy) -> 3-byte PS/2 packet
; ---------------------------------------------------------------------------
mouse_report:                           ; rsi = report
    movsx   eax, byte [rsi + 1]         ; dx
    movsx   ecx, byte [rsi + 2]
    neg     ecx                         ; PS/2 Y is up-positive
    cmp     ecx, 127
    jle     .y
    mov     ecx, 127
.y:
    movzx   edx, byte [rsi]
    and     edx, 7
    or      edx, 8
    test    eax, eax
    jns     .xp
    or      edx, 0x10
.xp:
    test    ecx, ecx
    jns     .yp
    or      edx, 0x20
.yp:
    mov     r8d, [rel g_ms_head]
    mov     r9d, [rel g_ms_tail]
    mov     r10d, r9d
    sub     r10d, r8d
    dec     r10d
    and     r10d, 63
    cmp     r10d, 3
    jb      .drop
    lea     r11, [rel g_ms_buf]
    mov     [r11 + r8], dl
    inc     r8d
    and     r8d, 63
    mov     [r11 + r8], al
    inc     r8d
    and     r8d, 63
    mov     [r11 + r8], cl
    inc     r8d
    and     r8d, 63
    mov     [rel g_ms_head], r8d
.drop:
    ret

; ---------------------------------------------------------------------------
; consumer readers (interrupt-safe against nested use)
; ---------------------------------------------------------------------------
usb2ps2_kbd_byte:
    pushfq
    cli
    mov     ecx, [rel g_kbd_tail]
    cmp     ecx, [rel g_kbd_head]
    je      .none
    lea     rdx, [rel g_kbd_buf]
    movzx   eax, byte [rdx + rcx]
    inc     ecx
    and     ecx, 127
    mov     [rel g_kbd_tail], ecx
    popfq
    ret
.none:
    popfq
    mov     eax, -1
    ret

usb2ps2_mouse_byte:
    pushfq
    cli
    mov     ecx, [rel g_ms_tail]
    cmp     ecx, [rel g_ms_head]
    je      .none
    lea     rdx, [rel g_ms_buf]
    movzx   eax, byte [rdx + rcx]
    inc     ecx
    and     ecx, 63
    mov     [rel g_ms_tail], ecx
    popfq
    ret
.none:
    popfq
    mov     eax, -1
    ret

section .rodata
align 4
; HID usage (0x00..0x65) -> set-1 code, bit 7 = E0 prefix, 0 = unmapped
hid_tbl:
    db 0x00,0x00,0x00,0x00,0x1E,0x30,0x2E,0x20,0x12,0x21,0x22,0x23,0x17,0x24,0x25,0x26 ; 00-0F
    db 0x32,0x31,0x18,0x19,0x10,0x13,0x1F,0x14,0x16,0x2F,0x11,0x2D,0x15,0x2C,0x02,0x03 ; 10-1F
    db 0x04,0x05,0x06,0x07,0x08,0x09,0x0A,0x0B,0x1C,0x01,0x0E,0x0F,0x39,0x0C,0x0D,0x1A ; 20-2F
    db 0x1B,0x2B,0x2B,0x27,0x28,0x29,0x33,0x34,0x35,0x3A,0x3B,0x3C,0x3D,0x3E,0x3F,0x40 ; 30-3F
    db 0x41,0x42,0x43,0x44,0x57,0x58,0x00,0x46,0x00,0xD2,0xC7,0xC9,0xD3,0xCF,0xD1,0xCD ; 40-4F
    db 0xCB,0xD0,0xC8,0x45,0xB5,0x37,0x4A,0x4E,0x9C,0x4F,0x50,0x51,0x4B,0x4C,0x4D,0x47 ; 50-5F
    db 0x48,0x49,0x52,0x53,0x56,0xDD                                                    ; 60-65
align 2
; modifier bit -> code | (E0 << 8): LCtrl LShift LAlt LGui RCtrl RShift RAlt RGui
mod_tbl:
    dw 0x1D, 0x2A, 0x38, 0x15B, 0x11D, 0x36, 0x138, 0x15C

section .bss
alignb 4
g_kbd_head:       resd 1
g_kbd_tail:       resd 1
g_ms_head:        resd 1
g_ms_tail:        resd 1
modifier_holders: resb 8
g_kbd_buf:        resb 128
hid_active:       resb 1
g_ms_buf:         resb 64
