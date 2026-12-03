; Native functional checks: cached context, early stop, overflow and fresh probes.
bits 64
default rel
extern pci_driver_walk
global _start, pci_walk
section .text
_start:
    mov     dword [rel devices], 3
    mov     edi, 99
    call    cached
    test    eax, eax
    jnz     fail
    cmp     dword [rel last_mode], 0
    jne     fail
    mov     edi, 2
    call    cached
    cmp     eax, 1
    jne     fail
    cmp     dword [rel walks], 1
    jne     fail
    mov     edi, 99
    call    cached
    test    eax, eax
    jnz     fail
    cmp     dword [rel visits], 9
    jne     fail
    call    invalidate
    cmp     dword [rel last_mode], 1
    jne     fail
    mov     edi, 0
    call    cached
    cmp     eax, 1
    jne     fail
    mov     edi, 2
    call    cached
    cmp     eax, 1
    jne     fail
    cmp     dword [rel walks], 4 ; Initial, fresh, then two partial scans.
    jne     fail
    call    invalidate
    mov     dword [rel devices], 257
    mov     edi, 999
    call    cached
    test    eax, eax
    jnz     fail
    mov     edi, 256
    call    cached
    cmp     eax, 1
    jne     fail
    cmp     dword [rel walks], 7 ; Overflow must not cache a truncated inventory.
    jne     fail
    call    invalidate
    mov     byte [rel unavailable], 1
    mov     edi, 999
    call    cached
    cmp     eax, -1
    jne     fail
    mov     byte [rel unavailable], 0
    mov     dword [rel devices], 1
    mov     edi, 0
    call    cached
    cmp     eax, 1
    jne     fail
    cmp     dword [rel walks], 10
    jne     fail
    xor     edi, edi
    jmp     exit
cached:
    mov     esi, edi
    lea     rdi, [rel visitor]
    xor     edx, edx
    jmp     pci_driver_walk
invalidate:
    mov     esi, 999
    lea     rdi, [rel visitor]
    mov     edx, 1
    jmp     pci_driver_walk
visitor:
    inc     dword [rel visits]
    cmp     esi, 0x100e8086
    jne     fail
    xor     eax, eax
    cmp     edi, edx
    sete    al
    ret
pci_walk:
    mov     [rel last_mode], edx
    inc     dword [rel walks]
    cmp     byte [rel unavailable], 0
    jne     .unavailable
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r13, rsi
    xor     r12d, r12d
.next:
    cmp     r12d, [rel devices]
    jae     .complete
    mov     edi, r12d
    mov     esi, 0x100e8086
    mov     rdx, r13
    call    rbx
    test    eax, eax
    jnz     .found
    inc     r12d
    jmp     .next
.complete:
    xor     eax, eax
    jmp     .done
.found:
    mov     eax, 1
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret
.unavailable:
    mov     eax, -1
    ret
fail:
    mov     edi, 1
exit:
    mov     eax, 60
    syscall
section .bss
last_mode: resd 1
walks: resd 1
visits: resd 1
devices: resd 1
unavailable: resb 1
