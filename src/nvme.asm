; NVMe over PCIe. Two-entry admin and I/O queues, one command outstanding.
; The 4 KiB aligned payload always fits in PRP1. No interrupts or SGLs.
bits 64
default rel
%include "os_constants.inc"
%include "native_disk.inc"

%define CAP     0
%define VS      8
%define INTMS   0x0c
%define CC      0x14
%define CSTS    0x1c
%define AQA     0x24
%define ASQ     0x28
%define ACQ     0x30
%define DB      0x1000

struc nvq
    .sq:    resq 1
    .cq:    resq 1
    .door:  resq 1
    .index: resd 1
    .phase: resw 1
    .qid:   resw 1
endstruc

native_backend nvme

nvme_init:
    xor     eax, eax
    cmp     byte [rel disk + pci_disk.online], 0
    jne     .return
    mov     rax, [rel disk + pci_disk.failure]
    test    rax, rax
    jnz     .return
    push    rbx
    push    r12
    push    r13
    lea     r12, [rel disk]
    lea     rax, [rel absent]
    mov     [r12 + pci_disk.failure], rax
    mov     rdi, r12
    mov     esi, 0x010802
    xor     edx, edx
    call    native_probe
    test    eax, eax
    jz      .fail
    lea     rax, [rel unsupported]
    mov     [r12 + pci_disk.failure], rax
    mov     rbx, [r12 + pci_disk.mmio]
    cmp     qword [r12 + pci_disk.length], DB + 16
    jb      .disable
    mov     rax, [rbx + CAP]
    test    ax, ax                      ; MQES is zero-based
    jz      .disable
    bt      rax, 37                     ; NVM command set
    jnc     .disable
    shr     rax, 32
    test    eax, 0x000f0000            ; MPSMIN must allow 4 KiB pages
    jnz     .disable
    mov     ecx, eax
    and     ecx, 15
    mov     eax, 4
    shl     eax, cl
    mov     [rel stride], eax
    imul    ecx, eax, 3
    add     ecx, DB + 4
    cmp     rcx, [r12 + pci_disk.length]
    ja      .disable
    lea     rcx, [rbx + DB]
    mov     [rel admin + nvq.door], rcx
    lea     rcx, [rcx + rax*2]
    mov     [rel io + nvq.door], rcx
    mov     eax, [rbx + CAP]
    shr     eax, 24
    inc     eax
    imul    rax, rax, 500000000
    mov     [rel ready_ns], rax

    and     dword [rbx + CC], ~1
    xor     edi, edi
    call    wait_ready
    test    eax, eax
    jnz     .disable
    mov     dword [rbx + INTMS], -1
    mov     dword [rbx + AQA], 0x00010001
    lea     rax, [rel admin_sq]
    mov     [rbx + ASQ], rax
    lea     rax, [rel admin_cq]
    mov     [rbx + ACQ], rax
    mov     rdi, r12
    call    native_enable
    mov     dword [rbx + CC], (4 << 20) | (6 << 16) | 1
    mov     edi, 1
    call    wait_ready
    test    eax, eax
    jnz     .stop

    ; Identify controller and check the required SQE and CQE lengths.
    call    clear_command
    mov     byte [rel command], 6
    mov     byte [rel command + 40], 1
    lea     rax, [rel dma]
    mov     [rel command + 24], rax
    call    submit_admin
    test    eax, eax
    jnz     .stop
    mov     al, [rel dma + 512]
    and     eax, 15
    cmp     al, 6
    jne     .stop
    mov     al, [rel dma + 513]
    and     eax, 15
    cmp     al, 4
    jne     .stop
    lea     rsi, [rel dma + 24]
    lea     rdi, [rel nvme_model]
    call    native_model

    ; The unused I/O submission page can hold the active namespace list.
    lea     r13, [rel io_sq]
    cmp     dword [rbx + VS], 0x00010100
    jb      .legacy
    call    clear_command
    mov     byte [rel command], 6
    mov     byte [rel command + 40], 2
    mov     [rel command + 24], r13
    call    submit_admin
    test    eax, eax
    jz      .namespace
    js      .stop
.legacy:
    mov     dword [r13], 1
    mov     dword [r13 + 4], 0
.namespace:
    mov     eax, [r13]
    test    eax, eax
    jz      .stop
    mov     [rel nsid], eax
    call    clear_command
    mov     byte [rel command], 6
    mov     eax, [rel nsid]
    mov     [rel command + 4], eax
    lea     rax, [rel dma]
    mov     [rel command + 24], rax
    call    submit_admin
    test    eax, eax
    js      .stop
    jnz     .next
    lea     rdx, [rel dma]
    cmp     qword [rdx + 8], 0         ; NCAP
    je      .next
    mov     rax, [rdx]
    cmp     rax, [rdx + 8]
    jb      .next
    test    byte [rdx + 29], 7         ; no protection information
    jnz     .next
    movzx   ecx, byte [rdx + 26]
    test    ecx, 0x60                  ; extended format indexes unsupported
    jnz     .next
    and     ecx, 15
    cmp     cl, [rdx + 25]
    ja      .next
    cmp     word [rdx + rcx*4 + 128], 0
    jne     .next
    cmp     byte [rdx + rcx*4 + 130], 9
    je      .format_ok
.next:
    add     r13, 4
    lea     rax, [rel io_sq + PAGE_SIZE]
    cmp     r13, rax
    jb      .namespace
    jmp     .stop
.format_ok:
    mov     [r12 + pci_disk.sectors], rax
    test    byte [rdx + 99], 1         ; NSATTR write protection
    setz    byte [r12 + pci_disk.writable]

    ; Set Features requests one SQ and one CQ. Create the CQ before the SQ.
    call    clear_command
    mov     byte [rel command], 9
    mov     byte [rel command + 40], 7
    call    submit_admin
    test    eax, eax
    jnz     .stop
    call    clear_command
    mov     byte [rel command], 5
    lea     rax, [rel io_cq]
    mov     [rel command + 24], rax
    mov     dword [rel command + 40], 0x00010001
    mov     dword [rel command + 44], 1
    call    submit_admin
    test    eax, eax
    jnz     .stop
    call    clear_command
    mov     byte [rel command], 1
    lea     rax, [rel io_sq]
    mov     [rel command + 24], rax
    mov     dword [rel command + 40], 0x00010001
    mov     dword [rel command + 44], 0x00010001
    call    submit_admin
    test    eax, eax
    jnz     .stop
    mov     byte [r12 + pci_disk.online], 1
    lea     rax, [rel stopped]
    mov     [r12 + pci_disk.failure], rax
    xor     eax, eax
    jmp     .done
.stop:
    and     dword [rbx + CC], ~1
    xor     edi, edi
    call    wait_ready
.disable:
    mov     rdi, r12
    call    native_disable
.fail:
    mov     rax, [r12 + pci_disk.failure]
.done:
    pop     r13
    pop     r12
    pop     rbx
.return:
    ret

; rbx = controller, edi = expected CSTS.RDY (or 8 for shutdown complete).
wait_ready:
    push    r12
    push    r13
    push    r14
    mov     r12d, edi
    mov     r13d, 1
    cmp     edi, 8
    jne     .deadline
    mov     r13d, 12
.deadline:
    call    timer_ns
    mov     r14, rax
    add     r14, [rel ready_ns]
.loop:
    mov     eax, [rbx + CSTS]
    cmp     eax, -1
    je      .timeout
    and     eax, r13d
    sub     eax, r12d
    jz      .done
    pause
    call    timer_ns
    cmp     rax, r14
    jae     .timeout
    call    jobs_disk_poll_at
    call    ip_checkpoint_at
    jmp     .loop
.timeout:
    mov     eax, -1
.done:
    pop     r14
    pop     r13
    pop     r12
    ret

clear_command:
    lea     rdi, [rel command]
    xor     eax, eax
    mov     ecx, 8
    rep     stosq
    ret

; rdi = starting LBA, esi = sector count, edx = operation.
issue:
    push    rdi
    call    clear_command
    pop     rdi
    mov     eax, [rel nsid]
    mov     [rel command + 4], eax
    cmp     edx, 4
    je      .send                         ; Flush is opcode zero
    mov     eax, 2
    sub     eax, edx                      ; Read 2, Write 1
    mov     [rel command], al
    mov     [rel command + 40], rdi
    dec     esi
    mov     [rel command + 48], esi
    lea     rax, [rel dma]
    mov     [rel command + 24], rax
.send:
    sub     rsp, 8
    lea     rdi, [rel io]
    call    submit
    add     rsp, 8
    test    eax, eax
    js      .lost
    jz      .done
    lea     rax, [rel io_error]
.done:
    ret
.lost:
    push    rbx
    mov     rbx, [rel disk + pci_disk.mmio]
    and     dword [rbx + CC], ~1
    xor     edi, edi
    call    wait_ready
    lea     rdi, [rel disk]
    call    native_disable
    pop     rbx
    lea     rax, [rel stopped]
    ret

; Return 0 for success, 1 for command status, -1 for a lost completion.
submit_admin:
    lea     rdi, [rel admin]
submit:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    mov     r12d, [rbx + nvq.index]
    mov     r13, [rbx + nvq.door]
    mov     r14, [rbx + nvq.cq]
    mov     eax, r12d
    shl     eax, 4
    add     r14, rax
    shl     eax, 2
    add     rax, [rbx + nvq.sq]
    inc     word [rel cid]
    mov     cx, [rel cid]
    mov     [rel command + 2], cx
    lea     rsi, [rel command]
    mov     rdi, rax
    mov     ecx, 8
    rep     movsq
    mfence
    xor     r12d, 1
    mov     [r13], r12d
    call    timer_ns
    mov     r15, 5000000000
    add     r15, rax
.wait:
    movzx   eax, word [r14 + 14]
    and     eax, 1
    cmp     ax, [rbx + nvq.phase]
    je      .complete
    mov     rax, [rel disk + pci_disk.mmio]
    test    dword [rax + CSTS], 2
    jnz     .lost
    pause
    call    timer_ns
    cmp     rax, r15
    jae     .lost
    call    jobs_disk_poll_at
    call    ip_checkpoint_at
    jmp     .wait
.complete:
    lfence
    mov     ax, [r14 + 12]
    cmp     ax, [rel cid]
    jne     .lost
    mov     ax, [r14 + 10]
    cmp     ax, [rbx + nvq.qid]
    jne     .lost
    cmp     [r14 + 8], r12w
    jne     .lost
    movzx   eax, word [r14 + 14]
    and     eax, 0xffe                  ; status code and status code type
    setnz   al
    movzx   eax, al
    mov     [rbx + nvq.index], r12d
    test    r12d, r12d
    jnz     .ack
    xor     word [rbx + nvq.phase], 1
.ack:
    mov     edx, [rel stride]
    mfence
    mov     [r13 + rdx], r12d
    jmp     .done
.lost:
    mov     eax, -1
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

nvme_shutdown:
    cmp     byte [rel disk + pci_disk.online], 0
    je      .done
    push    rbx
    mov     rbx, [rel disk + pci_disk.mmio]
    or      dword [rbx + CC], 1 << 14
    mov     edi, 8
    call    wait_ready
    and     dword [rbx + CC], ~1
    xor     edi, edi
    call    wait_ready
    lea     rdi, [rel disk]
    call    native_disable
    pop     rbx
.done:
    ret

section .rodata
absent: db "No NVMe controller at disk2.", 10, 0
unsupported: db "NVMe initialization failed or no supported 512-byte namespace.", 10, 0
stopped: db "NVMe completion lost or invalid. Disk stopped.", 10, 0
io_error: db "NVMe command failed.", 10, 0
section .data
align 8
admin: dq admin_sq, admin_cq, 0
       dd 0
       dw 1, 0
io:    dq io_sq, io_cq, 0
       dd 0
       dw 1, 1
section .bss
alignb PAGE_SIZE
admin_sq: resb PAGE_SIZE
admin_cq: resb PAGE_SIZE
io_sq:    resb PAGE_SIZE
io_cq:    resb PAGE_SIZE
command:  resb 64
ready_ns: resq 1
stride:   resd 1
nsid:     resd 1
cid:      resw 1
