; Bounded hardware reset fallbacks. Return only if every enabled mechanism failed.
qemu_reboot:
    pushfq
    cli
%ifndef TEST_REBOOT_NO_RESET
%ifndef REBOOT_SKIP_CF9
    extern acpi_reset_port, acpi_reset_value
    mov     dx, [rel acpi_reset_port]
    test    dx, dx
    jz      .chipset
    mov     al, [rel acpi_reset_value]
    out     dx, al
    mov     rdi, [rel reboot_tsc_hz]
    call    reboot_wait
.chipset:
%ifdef REBOOT_FADT_ONLY
    popfq
    ret
%endif
    mov     dx, PIIX_RESET_PORT
    mov     al, 0x02
    out     dx, al
    mov     al, 0x06
    out     dx, al
    mov     rdi, [rel reboot_tsc_hz]
    call    reboot_wait
    mov     dx, PIIX_RESET_PORT
    mov     al, 0x0e
    out     dx, al
    mov     rdi, [rel reboot_tsc_hz]
    call    reboot_wait
%endif
%ifndef REBOOT_SKIP_8042
    mov     ecx, 100000
.kbc_ready:
    in      al, PS2_STATUS
    cmp     al, 0xff
    je      .triple
    test    al, 2
    jz      .kbc_reset
    pause
    loop    .kbc_ready
    jmp     .triple
.kbc_reset:
    mov     al, 0xfe
    out     PS2_STATUS, al
    mov     rdi, [rel reboot_tsc_hz]
    call    reboot_wait
%endif
.triple:
    ; Save the old IDTR so even an emulator ignoring the fault can return.
    sub     rsp, 16
    sidt    [rsp]
    lidt    [rel reset_empty_idt]
    int3
    lidt    [rsp]
    add     rsp, 16
%else
    mov     byte [rel test_reboot_attempted], 1
    mov     rdi, [rel reboot_tsc_hz]
    call    reboot_wait
%endif
    popfq
    ret

section .rodata
reset_empty_idt: dw 0
    dq 0
section .text
