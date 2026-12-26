%ifdef TEST_HID
%include "xhci_hid.asm"

section .text
global fixture_hid_room
fixture_hid_room:                      ; edi = free bytes, with a wrapped queue.
    mov     dword [rel g_kbd_head], 100
    lea     eax, [rdi + 101]
    and     eax, 127
    mov     [rel g_kbd_tail], eax
    jmp     hid_room

%else
%include "xhci.asm"

section .text
global fixture_device, fixture_control_event, fixture_command_event
global fixture_operation, fixture_submissions, fixture_pending_event, fixture_events_consumed
global fixture_scratchpads

fixture_scratchpads:
    push    rbx
    push    r14
    sub     rsp, 8
    lea     rbx, [rel g_cb]
    mov     r14d, edi
    call    allocate_scratchpads
    test    eax, eax
    jnz     .out
    call    release_scratchpads
    xor     eax, eax
.out:
    add     rsp, 8
    pop     r14
    pop     rbx
    ret

fixture_device:
    lea     rdi, [rel g_cb]
    xor     eax, eax
    mov     ecx, CB_SIZE / 8
    rep stosq
    push    rbx
    lea     rbx, [rel g_cb]
    mov     dword [rbx + S_NDEV], 1
    lea     rax, [rel fixture_doorbell]
    mov     [rbx + S_DB], rax
    lea     rdi, [rbx + S_CMDR]
    lea     rsi, [rbx + CB_CMD]
    call    ring_init
    lea     rdi, [rbx + S_DEVS + D_EP0R]
    lea     rsi, [rbx + CB_DEV + DV_EP0]
    call    ring_init
    lea     rdi, [rbx + S_DEVS + D_EP + EP_RING]
    lea     rsi, [rbx + CB_DEV + DV_RING]
    call    ring_init
    lea     rax, [rbx + S_DEVS]
    mov     [rax + D_CTRL], rbx
    lea     rdx, [rbx + CB_DEV]
    mov     [rax + D_DMA], rdx
    mov     dword [rax + D_SLOT], 1
    mov     dword [rax + D_NEPS], 1
    mov     dword [rax + D_EP + EP_DCI], 3
    mov     dword [rax + D_EP + EP_LEN], 8
    pop     rbx
    ret

fixture_pending_event:
    mov     dword [rel g_nctrl], 1
    mov     dword [rel g_cb + S_EVTCYC], 1
    lea     rax, [rel fixture_runtime]
    mov     [rel g_cb + S_RT], rax
    mov     dword [rel g_cb + CB_EVT + 12], (34 << 10) | 1
    ret

fixture_events_consumed:
    mov     eax, [rel g_cb + S_EVTIDX]
    ret

fixture_control_event:                 ; edi = completion code, esi = 0 status, 1 setup, 2 unrelated.
    push    rbx
    push    r14
    sub     rsp, 8
    lea     rbx, [rel g_cb]
    lea     r14, [rbx + S_DEVS]
    mov     edx, edi
    mov     rax, [r14 + D_RECOVERY_TRB]
    test    esi, esi
    jz      .event
    mov     eax, [r14 + D_CLEAR_SETUP]
    cmp     esi, 1
    je      .event
    add     rax, 4096
.event:
    mov     [rbx + S_ETRB], rax
    call    control_complete
    add     rsp, 8
    pop     r14
    pop     rbx
    ret

fixture_command_event:                 ; edi = completion code.
    push    rbx
    push    r14
    sub     rsp, 8
    lea     rbx, [rel g_cb]
    mov     rax, [rbx + S_DEVS + D_RECOVERY_TRB]
    mov     [rbx + S_ETRB], rax
    mov     [rbx + S_ETRB + 11], dil
    call    recovery_complete
    add     rsp, 8
    pop     r14
    pop     rbx
    ret

fixture_operation:
    movzx   eax, byte [rel g_cb + S_DEVS + D_RECOVER_EP0]
    shl     eax, 8
    mov     al, [rel g_cb + S_DEVS + D_RECOVERY_OP]
    ret

fixture_submissions:
    mov     eax, [rel g_cb + S_DEVS + D_EP + EP_RING + R_IDX]
    ret

section .bss
alignb 4
fixture_doorbell: resd 2
fixture_runtime: resb 64
%endif

section .note.GNU-stack noalloc noexec nowrite progbits
