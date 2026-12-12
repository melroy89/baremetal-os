; AHCI 1.x, one directly attached ATA disk. Only slot zero is issued.
; Quiesce firmware-owned ports before enabling DMA to kernel buffers.
bits 64
default rel
%include "os_constants.inc"
%include "native_disk.inc"

%define GHC    0x04
%define PI     0x0c
%define VS     0x10
%define CAP2   0x24
%define BOHC   0x28
%define CLB    0
%define FB     8
%define IS     0x10
%define IE     0x14
%define CMD    0x18
%define TFD    0x20
%define SIG    0x24
%define SSTS   0x28
%define SERR   0x30
%define SACT   0x34
%define CI     0x38
%define ST     1
%define FRE    (1 << 4)
%define FR     (1 << 14)
%define CR     (1 << 15)
%define ATA_IDENTIFY 0xec
%define ATA_READ_DMA_EXT 0x25
%define ATA_WRITE_DMA_EXT 0x35
%define ATA_FLUSH_EXT 0xea
%define ATA_FLUSH 0xe7

native_backend ahci

ahci_init:
    xor     eax, eax
    cmp     byte [rel disk + pci_disk.online], 0
    jne     .return
    mov     rax, [rel disk + pci_disk.failure]
    test    rax, rax
    jnz     .return
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    lea     r12, [rel disk]
    lea     rax, [rel absent]
    mov     [r12 + pci_disk.failure], rax
    mov     rdi, r12
    mov     esi, 0x010601
    mov     edx, 5
    call    native_probe
    test    eax, eax
    jz      .fail
    lea     rax, [rel unsupported]
    mov     [r12 + pci_disk.failure], rax
    cmp     qword [r12 + pci_disk.length], 0x180
    jb      .disable
    mov     rbx, [r12 + pci_disk.mmio]
    cmp     dword [rbx + VS], 0x00010200
    jb      .owned
    test    byte [rbx + CAP2], 1
    jz      .owned
    or      dword [rbx + BOHC], 2       ; request OS ownership
    lea     rdi, [rbx + BOHC]
    mov     esi, 0x11                   ; BIOS owned or busy
    xor     edx, edx
    call    wait_bits
    test    eax, eax
    jnz     .disable
.owned:
    mov     eax, [rbx + GHC]
    test    eax, 1
    jnz     .disable
    or      eax, 1 << 31
    and     eax, ~2                     ; AHCI enabled, interrupts off
    mov     [rbx + GHC], eax
    test    dword [rbx + GHC], 1 << 31
    jz      .disable
    mov     r14d, [rbx + PI]
    test    r14d, r14d
    jz      .disable
    bsr     eax, r14d
    shl     eax, 7
    add     eax, 0x180
    cmp     rax, [r12 + pci_disk.length]
    ja      .disable

    ; Stop all previous FIS receivers as well as command processing. An
    ; unselected port may still point into memory reclaimed from firmware.
    mov     r15d, r14d
.stop:
    bsf     eax, r15d
    btr     r15d, eax
    shl     eax, 7
    lea     r13, [rbx + rax + 0x100]
    mov     dword [r13 + IE], 0
    mov     rdi, r13
    call    stop_port
    test    eax, eax
    jnz     .disable
    test    r15d, r15d
    jnz     .stop
    mov     rdi, r12
    call    native_enable
.next:
    test    r14d, r14d
    jz      .disable
    bsf     eax, r14d
    btr     r14d, eax
    shl     eax, 7
    lea     r13, [rbx + rax + 0x100]
    mov     eax, [r13 + SSTS]
    and     eax, 0xf0f
    cmp     eax, 0x103                  ; device present, active link
    jne     .next
    cmp     dword [r13 + SIG], 0x101    ; direct ATA, skip optical drives
    jne     .next
    mov     eax, [r13 + CI]
    or      eax, [r13 + SACT]
    jnz     .next
    lea     rdi, [rel command_list]
    xor     eax, eax
    mov     ecx, PAGE_SIZE / 8
    rep     stosq
    lea     rax, [rel command_list]
    mov     [r13 + CLB], eax
    mov     dword [r13 + CLB + 4], 0
    lea     rax, [rel received_fis]
    mov     [r13 + FB], eax
    mov     dword [r13 + FB + 4], 0
    mov     dword [r13 + SERR], -1
    mov     dword [r13 + IS], -1
    mfence
    or      dword [r13 + CMD], FRE
    lea     rdi, [r13 + TFD]
    mov     esi, 0x88
    xor     edx, edx
    call    wait_bits
    test    eax, eax
    jnz     .skip
    or      dword [r13 + CMD], ST
    mov     [rel port], r13
    xor     edi, edi
    mov     esi, 1
    mov     edx, ATA_IDENTIFY
    call    send
    test    eax, eax
    jnz     .skip

    lea     rsi, [rel dma]
    movzx   eax, word [rsi + 49*2]
    and     eax, 0x300
    cmp     eax, 0x300                  ; DMA + LBA
    jne     .skip
    movzx   eax, word [rsi + 106*2]
    and     eax, 0xd000
    cmp     eax, 0x5000                 ; logical sector longer than 512
    je      .skip
    movzx   ecx, word [rsi + 83*2]
    mov     eax, ecx
    and     eax, 0xc400
    cmp     eax, 0x4400                 ; valid LBA48 feature word
    jne     .skip
    mov     rax, [rsi + 100*2]
    test    rax, rax
    jz      .skip
    mov     rdx, 1 << 48
    cmp     rax, rdx
    ja      .skip
    mov     [r12 + pci_disk.sectors], rax
    mov     al, ATA_FLUSH_EXT
    test    ecx, 1 << 13
    jnz     .writable
    mov     al, ATA_FLUSH
    test    ecx, 1 << 12
    jz      .model
.writable:
    mov     [rel flush_cmd], al
    mov     byte [r12 + pci_disk.writable], 1
.model:
    add     rsi, 27*2
    mov     ecx, 20
.swap:
    rol     word [rsi + rcx*2 - 2], 8
    loop    .swap
    lea     rdi, [rel ahci_model]
    call    native_model
    mov     byte [r12 + pci_disk.online], 1
    lea     rax, [rel stopped]
    mov     [r12 + pci_disk.failure], rax
    xor     eax, eax
    jmp     .done
.skip:
    mov     rdi, r13
    call    stop_port
    test    eax, eax
    jz      .next
.disable:
    mov     rdi, r12
    call    native_disable
.fail:
    mov     rax, [r12 + pci_disk.failure]
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
.return:
    ret

; Clear ST and wait for CR before clearing FRE and waiting for FR.
stop_port:
    push    rbx
    mov     rbx, rdi
    and     dword [rbx + CMD], ~ST
    lea     rdi, [rbx + CMD]
    mov     esi, CR
    xor     edx, edx
    call    wait_bits
    test    eax, eax
    jnz     .failed
    and     dword [rbx + CMD], ~FRE
    lea     rdi, [rbx + CMD]
    mov     esi, FR
    xor     edx, edx
    pop     rbx
    jmp     wait_bits
.failed:
    pop     rbx
    ret

; rdi = register, esi = mask, edx = expected.
wait_bits:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12d, esi
    mov     r13d, edx
    call    timer_ns
    mov     r14, 3000000000
    add     r14, rax
.wait:
    mov     eax, [rbx]
    cmp     eax, -1
    je      .timeout
    and     eax, r12d
    sub     eax, r13d
    jz      .done
    pause
    call    timer_ns
    cmp     rax, r14
    jae     .timeout
    call    jobs_disk_poll_at
    call    ip_checkpoint_at
    jmp     .wait
.timeout:
    mov     eax, -1
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

issue:
    cmp     edx, 4
    je      .flush
    imul    edx, edx, ATA_WRITE_DMA_EXT - ATA_READ_DMA_EXT
    add     edx, ATA_READ_DMA_EXT
    jmp     .issue
.flush:
    movzx   edx, byte [rel flush_cmd]
.issue:
    sub     rsp, 8
    call    send
    test    eax, eax
    jz      .done
    call    ahci_shutdown
    lea     rax, [rel stopped]
.done:
    add     rsp, 8
    ret

; rdi = LBA, esi = sectors, edx = ATA command byte. Set up one H2D
; register FIS and (for data commands) one bounded PRDT entry.
send:
    push    rbx
    push    r12
    push    r13
    mov     rbx, [rel port]
    mov     r12d, esi
    shl     r12d, 9
    lea     r8, [rel command_table]
    mov     [rel command_list + 8], r8
    mov     dword [rel command_list + 4], 0
    mov     eax, 5
    test    esi, esi
    jz      .header
    or      eax, 1 << 16
    cmp     edx, ATA_WRITE_DMA_EXT
    jne     .prdt
    or      eax, 1 << 6
.prdt:
    lea     rcx, [rel dma]
    mov     [r8 + 128], rcx
    lea     ecx, [r12 - 1]
    mov     [r8 + 140], ecx
.header:
    mov     [rel command_list], eax
    mov     word [r8], 0x8027
    mov     [r8 + 2], dl
    mov     [r8 + 4], edi
    shr     rdi, 24
    mov     [r8 + 8], edi
    mov     [r8 + 12], si
    mov     byte [r8 + 7], 0x40
    cmp     edx, ATA_IDENTIFY
    jne     .start
    mov     byte [r8 + 7], 0
    mov     word [r8 + 12], 0
.start:
    mov     dword [rbx + IS], -1
    mfence
    mov     dword [rbx + CI], 1
    call    timer_ns
    mov     r13, 5000000000
    add     r13, rax
.wait:
    test    dword [rbx + IS], 0x7d800010 ; task file, bus, interface or overflow
    jnz     .failed
    test    dword [rbx + CI], 1
    jz      .complete
    pause
    call    timer_ns
    cmp     rax, r13
    jae     .failed
    call    jobs_disk_poll_at
    call    ip_checkpoint_at
    jmp     .wait
.complete:
    lfence
    test    dword [rbx + IS], 0x7d800010
    jnz     .failed
    test    dword [rbx + TFD], 0xa9     ; BSY, DF, DRQ, ERR
    jnz     .failed
    cmp     [rel command_list + 4], r12d
    jne     .failed
    xor     eax, eax
    jmp     .done
.failed:
    mov     eax, -1
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

ahci_shutdown:
    cmp     byte [rel disk + pci_disk.online], 0
    je      .done
    sub     rsp, 8
    mov     rdi, [rel port]
    call    stop_port
    lea     rdi, [rel disk]
    call    native_disable
    add     rsp, 8
.done:
    ret

section .rodata
absent: db "No AHCI controller at disk3.", 10, 0
unsupported: db "AHCI initialization failed or no supported 512-byte SATA disk.", 10, 0
stopped: db "AHCI command failed or timed out. Disk stopped.", 10, 0
section .bss
alignb PAGE_SIZE
command_list:  resb 1024
received_fis:  resb 256
command_table: resb PAGE_SIZE - 1280
port:          resq 1
flush_cmd:     resb 1
