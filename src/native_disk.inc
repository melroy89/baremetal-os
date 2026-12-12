; One outstanding command per controller, with a private, low DMA page.
; Queue storage stays reserved even if the device stops responding.
struc pci_disk
    .sectors:  resq 1
    .buffer:   resq 1
    .issue:    resq 1
    .mmio:     resq 1
    .length:   resq 1
    .bdf:      resd 1
    .command:  resw 1
    .online:   resb 1
    .writable: resb 1
    .failure:  resq 1
endstruc

; Each backend supplies init, issue and shutdown. Transfers use the same
; operation numbers as virtio-blk (0 read, 1 write, 4 flush).
%macro native_backend 1
extern native_transfer, native_probe, native_enable, native_disable, native_model
extern timer_ns, jobs_disk_poll_at, ip_checkpoint_at
global %1_init, %1_transfer, %1_count, %1_model, %1_writable, %1_shutdown
section .data
align 8
%1_count:
disk:
    istruc pci_disk
        at pci_disk.buffer, dq dma
        at pci_disk.issue,  dq issue
    iend
section .bss
alignb PAGE_SIZE
dma: resb PAGE_SIZE
%1_model: resb 41
section .text
%1_transfer:
    lea     r8, [rel disk]
    jmp     native_transfer
%1_writable:
    movzx   eax, byte [rel disk + pci_disk.writable]
    ret
%endmacro
