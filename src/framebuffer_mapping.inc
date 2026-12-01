; Framebuffer cache attributes for the bootstrap identity map.

%define LARGE_PAGE_SIZE (2 * 1024 * 1024)
%define PAGE_PRESENT_RW 3
%define PAGE_PWT_PCD    ((1 << 3) | (1 << 4))
%define PAGE_PAT_4K     (1 << 7)
%define PAGE_PAT_2M     (1 << 12)
%define MSR_IA32_PAT    0x277

section .text
bits 64
default rel

global framebuffer_map_uc

; rdi = framebuffer start, rsi = exclusive end, both validated below 4 GiB.
; Called on the BSP before AP startup and before the first framebuffer write.
; Returns 1 on success, 0 if the current PAT has no strict UC entry.
framebuffer_map_uc:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rdi
    and     r12, -PAGE_SIZE
    lea     r13, [rsi + PAGE_SIZE - 1]
    and     r13, -PAGE_SIZE

    call    framebuffer_uc_bits
    test    eax, eax
    js      .unavailable
    mov     r11d, eax
    lea     rbx, [rel pd_tables]
    lea     r14, [rel framebuffer_edge_tables]

    ; Write back any cache lines left by firmware before changing the mapping.
    wbinvd
.next_directory:
    mov     r9, r12
    and     r9, -LARGE_PAGE_SIZE
    lea     r15, [r9 + LARGE_PAGE_SIZE]
    mov     r10, r9
    shr     r10, 21
    lea     r10, [rbx + r10 * 8]
    cmp     r12, r9
    jne     .split
    cmp     r13, r15
    jb      .split

    ; A fully covered 2 MiB page may keep its large mapping.
    mov     eax, r11d
    and     eax, PAGE_PWT_PCD
    mov     edx, r11d
    and     edx, PAGE_PAT_4K
    shl     edx, 5
    or      eax, edx
    mov     rdx, [r10]
    and     rdx, ~(PAGE_PWT_PCD | PAGE_PAT_2M)
    or      rax, rdx
    mov     [r10], rax
    jmp     .advance

.split:
    ; At most two boundary regions need 4 KiB tables. Preserve the old
    ; cache selection for pages outside the framebuffer.
    mov     rdx, [r10]
    mov     ecx, edx
    and     ecx, PAGE_PWT_PCD
    test    edx, PAGE_PAT_2M
    jz      .fill
    or      ecx, PAGE_PAT_4K
.fill:
    mov     rdi, r14
    mov     rax, r9
.next_page:
    mov     edx, ecx
    cmp     rax, r12
    jb      .store_page
    cmp     rax, r13
    cmovb   edx, r11d
.store_page:
    or      rdx, rax
    or      edx, PAGE_PRESENT_RW
    mov     [rdi], rdx
    add     rdi, 8
    add     rax, PAGE_SIZE
    cmp     rax, r15
    jb      .next_page
    lea     rax, [r14 + PAGE_PRESENT_RW]
    mov     [r10], rax
    add     r14, PAGE_SIZE
.advance:
    mov     r12, r15
    cmp     r12, r13
    jb      .next_directory

    ; Bootstrap translations are non-global. APs load this map later.
    mov     rax, cr3
    mov     cr3, rax
    mov     eax, 1
    jmp     .done
.unavailable:
    xor     eax, eax
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; Return the PTE cache bits for strict UC, or -1. Firmware can change PAT.
; On processors without PAT, PCD+PWT selects UC directly.
framebuffer_uc_bits:
    mov     eax, 1
    cpuid
    test    edx, 1 << 16               ; PAT
    jz      .legacy_uc
    mov     ecx, MSR_IA32_PAT
    rdmsr
    test    eax, 0xff000000             ; Prefer the architectural default.
    jz      .legacy_uc
    shl     rdx, 32
    or      rax, rdx
    xor     ecx, ecx
.find_uc:
    test    al, al                     ; Memory type 0 is strict UC.
    jz      .found_uc
    shr     rax, 8
    inc     ecx
    cmp     ecx, 8
    jb      .find_uc
    mov     eax, -1
    ret
.found_uc:
    mov     eax, ecx
    and     eax, 3
    shl     eax, 3                     ; Index bits 0..1 -> PWT and PCD.
    and     ecx, 4
    shl     ecx, 5                     ; Index bit 2 -> PAT in a 4 KiB PTE.
    or      eax, ecx
    ret
.legacy_uc:
    mov     eax, PAGE_PWT_PCD
    ret

section .bss
alignb PAGE_SIZE
framebuffer_edge_tables: resb 2 * PAGE_SIZE
