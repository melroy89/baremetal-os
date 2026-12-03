; The boot CPU owns the disk selector and performs one block operation at a time.
bits 64
default rel

%include "kernel_config.inc"

%if CONFIG_ATA
extern ata_init, ata_read, ata_write, ata_flush, ata_count, ata_model, ata_writable
%endif
%if CONFIG_VIRTIO_BLK
extern virtio_blk_init, virtio_blk_transfer, virtio_blk_count, virtio_blk_writable
%endif
global block_selected, block_init, block_capacity, block_model, block_writable
global block_read, block_read_range, block_write, block_write_range, block_flush

section .text
block_init:
    cmp     dword [rel block_selected], -1
    je      block_default
    cmp     dword [rel block_selected], 0
    jne     virtio_blk_init
    jmp     ata_init

block_default:
%if CONFIG_ATA && CONFIG_VIRTIO_BLK
    push    rbx
    mov     dword [rel block_selected], 0
    call    ata_init
    test    rax, rax
    jz      .done
    mov     rbx, rax
    mov     dword [rel block_selected], 1
    call    virtio_blk_init
    test    rax, rax
    jz      .done
    mov     dword [rel block_selected], 0
    mov     rax, rbx
.done:
    pop     rbx
    ret
%elif CONFIG_ATA
    mov     dword [rel block_selected], 0
    jmp     ata_init
%elif CONFIG_VIRTIO_BLK
    mov     dword [rel block_selected], 1
    jmp     virtio_blk_init
%else
    lea     rax, [rel no_block_driver]
    ret
%endif

block_capacity:
    mov     rax, [rel ata_count]
    cmp     dword [rel block_selected], 0
    cmovne  rax, [rel virtio_blk_count]
    ret

block_model:
    lea     rax, [rel ata_model]
    lea     rdx, [rel virtio_name]
    cmp     dword [rel block_selected], 0
    cmovne  rax, rdx
    ret

block_writable:
    cmp     dword [rel block_selected], 0
    jne     virtio_blk_writable
    jmp     ata_writable

block_read:
    cmp     dword [rel block_selected], 0
    je      ata_read
    mov     ecx, 1
block_read_range:
    xor     edx, edx
    jmp     virtio_blk_transfer
block_write:
    cmp     dword [rel block_selected], 0
    je      ata_write
    mov     ecx, 1
; VirtIO-only range, 1..8 sectors, like block_read_range.
block_write_range:
    mov     edx, 1
    jmp     virtio_blk_transfer
block_flush:
    cmp     dword [rel block_selected], 0
    je      ata_flush
    mov     edx, 4
    jmp     virtio_blk_transfer

; Disabled devices keep their disk numbers and fail without probing hardware.
%if !CONFIG_ATA
ata_init:
ata_read:
ata_write:
ata_flush:
    lea     rax, [rel ata_disabled]
    ret
%endif
%if !CONFIG_VIRTIO_BLK
virtio_blk_init:
virtio_blk_transfer:
    lea     rax, [rel virtio_blk_disabled]
    ret
%endif
%if !CONFIG_ATA || !CONFIG_VIRTIO_BLK
%if !CONFIG_ATA
ata_writable:
%endif
%if !CONFIG_VIRTIO_BLK
virtio_blk_writable:
%endif
    xor     eax, eax
    ret
%endif

section .rodata
virtio_name: db "virtio-blk", 0
%if !CONFIG_ATA
ata_disabled: db "IDE/ATA driver disabled.", 10, 0
ata_model: db 0
align 8
ata_count: dq 0
%endif
%if !CONFIG_VIRTIO_BLK
virtio_blk_disabled: db "VirtIO block driver disabled.", 10, 0
align 8
virtio_blk_count: dq 0
%endif
%if !CONFIG_ATA && !CONFIG_VIRTIO_BLK
no_block_driver: db "No storage drivers enabled.", 10, 0
%endif
section .bss
alignb 4
block_selected: resd 1
