; Boot-time driver discovery reuses a complete, standard PCI walk. Explicit
; probes retain exhaustive discovery, including isolated PCI functions.
bits 64
default rel
extern pci_walk
global pci_driver_walk
%define PCI_CACHE_LIMIT 256
section .text
; Same visitor/context/result as pci_walk; edx != 0 requests a fresh exhaustive walk.
pci_driver_walk:
    test    edx, edx
    jnz     .fresh
    cmp     byte [rel ready], 0
    jne     .replay
    push    rbx
    sub     rsp, 16
    mov     [rsp], rdi
    mov     [rsp+8], rsi
    mov     dword [rel count], 0
    mov     byte [rel overflow], 0
    lea     rdi, [rel collect]
    mov     rsi, rsp
    xor     edx, edx
    call    pci_walk
    test    eax, eax
    jnz     .done
    cmp     byte [rel overflow], 0
    jne     .done
    mov     byte [rel ready], 1
.done:
    add     rsp, 16
    pop     rbx
    ret
.fresh:
    mov     byte [rel ready], 0
    jmp     pci_walk
.replay:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13, rsi
    xor     ebx, ebx
.next:
    cmp     ebx, [rel count]
    jae     .complete
    lea     rax, [rel entries]
    mov     edi, [rax+rbx*8]
    mov     esi, [rax+rbx*8+4]
    mov     rdx, r13
    call    r12
    test    eax, eax
    jnz     .found
    inc     ebx
    jmp     .next
.complete:
    xor     eax, eax
    jmp     .return
.found:
    mov     eax, 1
.return:
    pop     r13
    pop     r12
    pop     rbx
    ret
collect:
    mov     ecx, [rel count]
    cmp     ecx, PCI_CACHE_LIMIT
    jae     .full
    lea     rax, [rel entries]
    mov     [rax+rcx*8], edi
    mov     [rax+rcx*8+4], esi
    inc     dword [rel count]
    jmp     .visit
.full:
    mov     byte [rel overflow], 1
.visit:
    mov     rax, [rdx]
    mov     rdx, [rdx+8]
    jmp     rax
section .bss
alignb 8
entries: resq PCI_CACHE_LIMIT
count: resd 1
ready: resb 1
overflow: resb 1
