; The BSP serializes disk operations. Slots stay fixed across configurations.
bits 64
default rel
%include "kernel_config.inc"
%include "os_constants.inc"

global block_selected, block_init, block_capacity, block_model, block_writable
global block_read, block_read_range, block_write, block_write_range, block_flush
global block_shutdown

; init, capacity address, model string, writable, transfer
%macro device 3
%if %2
    extern %1_init, %1_count, %1_writable
    dq %1_init, %1_count, %1_model, %1_writable, %1_transfer
%else
    dq %1_disabled, empty_count, empty_model, unavailable, %1_disabled
    [section .text]
%1_disabled:
    lea     rax, [rel %1_message]
    ret
    [section .rodata.strings]
%1_message: db %3, " driver disabled.", 10, 0
    [section .rodata]
%endif
%endmacro

section .rodata
align 8
disks:
    device ata, CONFIG_ATA, "IDE/ATA"
    device virtio_blk, CONFIG_VIRTIO_BLK, "VirtIO block"
    device nvme, CONFIG_NVME, "NVMe"
    device ahci, CONFIG_AHCI, "AHCI"
DISK_SIZE equ ($ - disks) / DISK_COUNT
invalid_slot: dq invalid, empty_count, empty_model, unavailable, invalid
empty_count: dq 0
empty_model: db 0
virtio_blk_model: db "virtio-blk", 0
no_block_driver: db "No storage drivers enabled.", 10, 0
%define ENABLED (CONFIG_ATA | CONFIG_VIRTIO_BLK << 1 | CONFIG_NVME << 2 | CONFIG_AHCI << 3)

section .text
%if CONFIG_ATA
extern ata_model, ata_read, ata_write, ata_flush
ata_transfer:
    cmp     edx, 4
    je      ata_flush
    test    edx, edx
    jnz     ata_write
    jmp     ata_read
%endif
%if CONFIG_VIRTIO_BLK
extern virtio_blk_transfer, virtio_blk_shutdown
%endif
%if CONFIG_NVME
extern nvme_model, nvme_transfer, nvme_shutdown
%endif
%if CONFIG_AHCI
extern ahci_model, ahci_transfer, ahci_shutdown
%endif

%macro selected 0
    mov     eax, [rel block_selected]
    cmp     eax, DISK_COUNT
    jb      %%in_range
    mov     eax, DISK_COUNT
%%in_range:
    imul    eax, eax, DISK_SIZE
    lea     r8, [rel disks]
    add     rax, r8
%endmacro
block_init:
    cmp     dword [rel block_selected], -1
    je      block_default
    selected
    jmp     [rax]

; Match the old default order, retaining the first enabled driver's error.
block_default:
    push    rbx
    push    r12
    push    r13
    mov     ebx, ENABLED
    xor     r12d, r12d
    lea     r13, [rel no_block_driver]
.next:
    test    ebx, ebx
    jz      .none
    bsf     eax, ebx
    mov     [rel block_selected], eax
    btr     ebx, eax
    call    block_init
    test    rax, rax
    jz      .done
    test    r12d, r12d
    jnz     .next
    mov     r13, rax
    mov     r12d, [rel block_selected]
    inc     r12d
    jmp     .next
.none:
    dec     r12d
    mov     [rel block_selected], r12d
    mov     rax, r13
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

block_capacity:
    selected
    mov     rax, [rax + 8]
    mov     rax, [rax]
    ret
block_model:
    selected
    mov     rax, [rax + 16]
    ret
block_writable:
    selected
    jmp     [rax + 24]
invalid:
    lea     rax, [rel no_block_driver]
    ret
unavailable:
    xor     eax, eax
    ret
block_read:
    mov     ecx, 1
block_read_range:
    xor     edx, edx
    jmp     transfer
block_write:
    mov     ecx, 1
block_write_range:
    mov     edx, 1
    jmp     transfer
block_flush:
    mov     edx, 4
transfer:
    selected
    jmp     [rax + 32]

block_shutdown:
    sub     rsp, 8
%if CONFIG_VIRTIO_BLK
    call    virtio_blk_shutdown
%endif
%if CONFIG_NVME
    call    nvme_shutdown
%endif
%if CONFIG_AHCI
    call    ahci_shutdown
%endif
    add     rsp, 8
    ret

section .bss
alignb 4
block_selected: resd 1
