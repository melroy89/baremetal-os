; One USB 2 hub tier at boot, adapted from llm.asm #366 (MIT).
; rbx = controller, r14 = hub, r15 = DMA block, r13d = downstream port.
; Keep the hub's slot allocated while its children use it for routing.
hub_scan:
    push    rbp
    push    r12
    push    r13
    movzx   esi, byte [r15 + DV_BUF + 5]
    shl     esi, 16
    or      esi, 0x0900                 ; SET_CONFIGURATION
    xor     ecx, ecx
    call    hub_request
    test    eax, eax
    jnz     .fail
    mov     rsi, 0x00090000290006a0     ; GET_DESCRIPTOR(HUB)
    mov     ecx, 9
    call    hub_request
    test    eax, eax
    jnz     .fail
    cmp     edx, 7
    jb      .fail
    cmp     byte [r15 + DV_BUF + 1], 0x29
    jne     .fail
    movzx   ebp, byte [r15 + DV_BUF + 2]
    test    ebp, ebp
    jz      .fail
    movzx   r12d, byte [r15 + DV_BUF + 5]

    ; Configure the hub slot with its port count and TT think time.
    lea     rdi, [rbx + CB_INCTX]
    xor     eax, eax
    mov     ecx, 512
    rep stosq
    mov     dword [rbx + CB_INCTX + 4], 1
    mov     eax, [rbx + S_CSZ]
    lea     rdi, [rbx + CB_INCTX + rax]
    mov     rax, [r15]
    bts     rax, 26
    mov     [rdi], rax
    mov     [rdi + 7], bpl
    cmp     dword [r14 + D_SPEED], 3
    jne     .configure
    movzx   eax, byte [r15 + DV_BUF + 3]
    shr     eax, 5
    and     eax, 3
    mov     [rdi + 10], al
.configure:
    lea     rsi, [rbx + CB_INCTX]
    xor     edx, edx
    mov     ecx, [r14 + D_SLOT]
    shl     ecx, 24
    or      ecx, 12 << 10
    call    cmd_submit
    cmp     eax, 1
    jne     .fail

    cmp     ebp, 15                     ; One route nibble.
    jbe     .power
    mov     ebp, 15
.power:
    mov     r13d, 1
.next_power:
    mov     esi, 0x080323               ; SET_FEATURE(PORT_POWER)
    call    hub_feature
    test    eax, eax
    jnz     .fail
    inc     r13d
    cmp     r13d, ebp
    jbe     .next_power
    lea     ecx, [r12*2 + 200]
    call    usb_mdelay
    inc     dword [rbx + S_NDEV]        ; Reserve before allocating any child.
    mov     r13d, 1
.port:
    cmp     dword [rbx + S_NDEV], MAXDEV
    jae     .done
    call    hub_status
    test    eax, eax
    jnz     .done
    test    ecx, 1
    jz      .next
    mov     esi, 0x040323               ; SET_FEATURE(PORT_RESET)
    call    hub_feature
    test    eax, eax
    jnz     .done
    mov     r12d, 50
.wait:
    mov     ecx, 10
    call    usb_mdelay
    call    hub_status
    test    eax, eax
    jnz     .done
    mov     eax, ecx
    and     eax, 0x13                   ; connected, enabled, reset complete
    cmp     eax, 3
    je      .ready
    dec     r12d
    jnz     .wait
    jmp     .disable
.ready:
    mov     r12d, ecx
    mov     esi, 0x140123               ; CLEAR_FEATURE(C_PORT_RESET)
    call    hub_feature
    test    eax, eax
    jnz     .done
    mov     esi, 0x100123               ; CLEAR_FEATURE(C_PORT_CONNECTION)
    call    hub_feature
    test    eax, eax
    jnz     .done
    mov     ecx, 20
    call    usb_mdelay
    mov     esi, 1                      ; Full speed.
    test    r12d, 1 << 9
    jz      .high
    mov     esi, 2                      ; Low speed.
.high:
    xor     ecx, ecx
    test    r12d, 1 << 10
    jz      .translator
    mov     esi, 3
    jmp     .child
.translator:
    cmp     dword [r14 + D_SPEED], 3
    jne     .child
    mov     ecx, r13d
    shl     ecx, 8
    or      ecx, [r14 + D_SLOT]
.child:
    mov     edi, [r14 + D_PORT]
    mov     edx, r13d
    call    enum_dev
    cmp     eax, -2                     ; Never reuse DMA after teardown failure.
    je      .out
    test    eax, eax
    jz      .next
.disable:
    mov     esi, 0x010123               ; CLEAR_FEATURE(PORT_ENABLE)
    call    hub_feature
    test    eax, eax
    jnz     .done
.next:
    inc     r13d
    cmp     r13d, ebp
    jbe     .port
.done:
    xor     eax, eax
    jmp     .out
.fail:
    mov     eax, -1
.out:
    pop     r13
    pop     r12
    pop     rbp
    ret

hub_status:
    mov     rsi, 0x00040000000000a3
    mov     eax, r13d
    shl     rax, 32
    or      rsi, rax
    mov     ecx, 4
    call    hub_request
    test    eax, eax
    jnz     .out
    cmp     edx, 4
    setne   al
    mov     ecx, [r15 + DV_BUF]
.out:
    ret

hub_feature:
    mov     eax, r13d
    shl     rax, 32
    or      rsi, rax
    xor     ecx, ecx
hub_request:
    mov     rdi, r14
    lea     rdx, [r15 + DV_BUF]
    xor     r8d, r8d
    test    ecx, ecx
    setnz   r8b
    jmp     ctrl_xfer
