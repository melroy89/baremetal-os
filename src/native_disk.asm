; Polled PCI storage. Only the BSP enters a backend. Hardware never receives
; a filesystem or userspace pointer, even for an aligned one-sector request.
bits 64
default rel
%include "os_constants.inc"
%include "native_disk.inc"

extern pci_driver_walk, pci_config_read32, pci_config_write16, pci_memory_bar
extern jobs_disk_poll
global native_probe, native_transfer, native_enable, native_disable, native_model
section .text
; rdi = descriptor, esi = class/subclass/interface, edx = BAR number.
; Return a mapped controller with memory enabled and bus mastering off.
native_probe:
    push    rdx
    push    rsi
    push    rdi
    lea     rdi, [rel match]
    mov     rsi, rsp
    xor     edx, edx
    call    pci_driver_walk
    pop     rdi
    add     rsp, 16
    xor     eax, eax
    cmp     qword [rdi + pci_disk.mmio], 0
    setne   al
    ret

match:
    push    rbx
    push    r12
    push    r13
    mov     rbx, [rdx]
    mov     r12d, [rdx + 8]
    mov     r13d, [rdx + 16]
    mov     esi, 8
    call    pci_config_read32
    shr     eax, 8
    cmp     eax, r12d
    jne     .skip
    mov     [rbx + pci_disk.bdf], edi
    mov     esi, 4
    call    pci_config_read32
    mov     [rbx + pci_disk.command], ax
    movzx   edx, ax
    and     edx, ~6
    or      edx, 1 << 10
    call    pci_config_write16
    mov     edi, [rbx + pci_disk.bdf]
    mov     esi, r13d
    call    pci_memory_bar
    mov     [rbx + pci_disk.mmio], rax
    mov     [rbx + pci_disk.length], rdx
    mov     edi, [rbx + pci_disk.bdf]
    mov     esi, 4
    movzx   edx, word [rbx + pci_disk.command]
    test    rax, rax
    jz      .restore
    and     edx, ~4
    or      edx, (1 << 10) | 2
    call    pci_config_write16
    mov     eax, 1
    jmp     .done
.restore:
    call    pci_config_write16
.skip:
    xor     eax, eax
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

native_enable:
    movzx   edx, word [rdi + pci_disk.command]
    or      edx, (1 << 10) | 6
    mov     edi, [rdi + pci_disk.bdf]
    mov     esi, 4
    jmp     pci_config_write16

; Once a controller is stopped, do not restart its DMA over old buffers.
native_disable:
    mov     byte [rdi + pci_disk.online], 0
    mov     byte [rdi + pci_disk.writable], 0
    movzx   edx, word [rdi + pci_disk.command]
    and     edx, ~4
    or      edx, 1 << 10
    mov     edi, [rdi + pci_disk.bdf]
    mov     esi, 4
    jmp     pci_config_write16

; rdi = model buffer, rsi = 40-byte space-padded controller model.
native_model:
    mov     ecx, 40
.copy:
    lodsb
    cmp     al, ' '
    jb      .space
    cmp     al, '~'
    jbe     .put
.space:
    mov     al, ' '
.put:
    stosb
    loop    .copy
    mov     ecx, 40
.trim:
    cmp     byte [rdi - 1], ' '
    jne     .done
    dec     rdi
    loop    .trim
.done:
    mov     byte [rdi], 0
    ret

; r8 = descriptor, rdi = LBA, rsi = caller buffer, edx = op, ecx = sectors.
native_transfer:
    cmp     byte [r8 + pci_disk.online], 0
    je      .offline
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, r8
    mov     r12, rdi
    mov     r13, rsi
    mov     r14d, edx
    mov     r15d, ecx
    test    edx, edx
    jz      .check
    cmp     byte [rbx + pci_disk.writable], 0
    je      .readonly
    cmp     edx, 4
    jne     .check
    xor     r12d, r12d
    xor     r15d, r15d
    jmp     .issue
.check:
    lea     eax, [r15 - 1]
    cmp     eax, PAGE_SIZE / BLOCK_SIZE
    jae     .range
    mov     rax, [rbx + pci_disk.sectors]
    sub     rax, r12
    jc      .range
    cmp     rax, r15
    jb      .range
    test    edx, edx
    jz      .issue
    mov     rdi, [rbx + pci_disk.buffer]
    mov     ecx, r15d
    shl     ecx, 6
    rep     movsq
.issue:
    call    jobs_disk_poll
    mov     rdi, r12
    mov     esi, r15d
    mov     edx, r14d
    call    [rbx + pci_disk.issue]
    test    rax, rax
    jnz     .done
    test    r14d, r14d
    jnz     .done
    mov     rdi, r13
    mov     rsi, [rbx + pci_disk.buffer]
    mov     ecx, r15d
    shl     ecx, 6
    rep     movsq
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
.range:
    lea     rax, [rel out_of_range]
    jmp     .done
.readonly:
    lea     rax, [rel read_only]
    jmp     .done
.offline:
    lea     rax, [rel offline]
    ret
section .rodata
out_of_range: db "Disk LBA out of range.", 10, 0
read_only: db "Disk is read-only or lacks flush support.", 10, 0
offline: db "Disk is offline.", 10, 0
