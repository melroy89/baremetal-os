; Shared supervisor-only PCI mappings. Install the root before SMP startup so
; even processes created before a lazy disk probe see newly populated entries.
%define LARGE_PAGE_SIZE (2 * 1024 * 1024)
%define PAGE_PRESENT_RW 3
%define PAGE_PWT_PCD    ((1 << 3) | (1 << 4))
%define PAGE_PAT_4K     (1 << 7)
%define PAGE_PAT_2M     (1 << 12)
%define MSR_IA32_PAT    0x277
%define MMIO_BASE       (MMIO_PML4_SLOT << 39)
%define DIRECT_PAGES    (PHYS_MAP_END / LARGE_PAGE_SIZE)

section .text
bits 64
default rel
extern memory_map_walk
global mmio_init, mmio_map

; Return the PTE cache bits for strict UC, or -1. Firmware can change PAT.
; On processors without PAT, PCD+PWT selects UC directly.
mmio_uc_bits:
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

; The direct map includes PCI holes below 4 GiB as well as RAM above it.
; Change whole non-RAM frames once, before APs load CR3. Never give the
; same frame a second mapping with conflicting cache attributes.
mmio_init:
    push    rbx
    call    mmio_uc_bits
    test    eax, eax
    js      .out
    mov     edx, eax
    and     edx, PAGE_PAT_4K
    shl     edx, 5
    and     eax, PAGE_PWT_PCD
    or      eax, edx
    or      eax, 0x83                  ; present, writable, large, kernel only
    mov     [rel mmio_flags], eax
    mov     eax, 0x80000000
    cpuid
    mov     ecx, 36
    cmp     eax, 0x80000008
    jb      .width
    mov     eax, 0x80000008
    cpuid
    movzx   ecx, al
    sub     ecx, 32
    cmp     ecx, 20
    ja      .out
    add     ecx, 32
.width:
    mov     eax, 1
    shl     rax, cl
    mov     [rel mmio_limit], rax
    lea     rax, [rel mmio_pd + PAGE_PRESENT_RW]
    mov     [rel mmio_pdpt], rax
    lea     rax, [rel mmio_pdpt + PAGE_PRESENT_RW]
    mov     [rel pml4_table + MMIO_PML4_SLOT*8], rax

    mov     edi, [rel g_mb_info]
    test    edi, edi
    jz      .out
    cmp     edi, LOW_PHYS_END - MBI_SIZE
    ja      .out
    lea     rsi, [rel mark_memory]
    lea     rdx, [rel ram_frames]
    call    memory_map_walk
    cmp     eax, 1
    jne     .out
    mov     eax, [rel g_mb_info]
    mov     [rel mmio_mbi], eax
    lea     rdi, [rel pd_tables]
    lea     rsi, [rel ram_frames]
    mov     ecx, 8                     ; keep the kernel and low boot data WB
    wbinvd
.frame:
    bt      [rsi], rcx
    jc      .skip
    test    byte [rdi + rcx*8], 0x80  ; preserve split framebuffer edges
    jz      .skip
    mov     rax, rcx
    shl     rax, 21
    mov     edx, [rel mmio_flags]
    or      rax, rdx
    mov     [rdi + rcx*8], rax
.skip:
    inc     ecx
    cmp     ecx, DIRECT_PAGES
    jb      .frame
    mov     rax, cr3
    mov     cr3, rax
.out:
    pop     rbx
    ret

; Do not convert any 2 MiB frame touched by usable RAM or ACPI data.
mark_memory:
    cmp     dword [rdi + 20], 2        ; reserved, e.g. a PCI aperture
    je      .done
    mov     rax, [rdi + 4]
    mov     rcx, [rdi + 12]
    test    rcx, rcx
    jz      .done
    lea     rcx, [rax + rcx - 1]
    shr     rax, 21
    shr     rcx, 21
.next:
    cmp     rax, DIRECT_PAGES
    jae     .done
    bts     [rsi], rax
    inc     rax
    cmp     rax, rcx
    jbe     .next
.done:
    ret

; rdi = physical base, rsi = byte length. BSP only. Return a UC address,
; or zero. Existing mappings remain valid for the lifetime of the kernel.
mmio_map:
    test    rsi, rsi
    jz      .bad
    mov     rcx, rdi
    add     rcx, rsi
    jc      .bad
    cmp     rcx, [rel mmio_limit]
    ja      .bad
    dec     rcx
    shr     rcx, 21                    ; last frame
    mov     rax, rdi
    shr     rax, 21
    cmp     rax, DIRECT_PAGES
    jae     .high
    cmp     rcx, DIRECT_PAGES
    jae     .bad
    cmp     eax, 8
    jb      .bad
    lea     r8, [rel ram_frames]
    lea     rdx, [rel pd_tables]
.direct:
    bt      [r8], rax
    jc      .bad
    mov     esi, [rdx + rax*8]
    and     esi, PAGE_PAT_2M | PAGE_PWT_PCD | 0x87
    cmp     esi, [rel mmio_flags]
    jne     .bad
    inc     rax
    cmp     rax, rcx
    jbe     .direct
    mov     rax, rdi
    ret
.high:
    ; There may also be usable physical RAM beyond the 16 GiB direct map.
    cmp     dword [rel mmio_mbi], 0
    je      .bad
    push    rdi
    push    rcx
    push    rax
    mov     rdx, rsp
    mov     edi, [rel mmio_mbi]
    lea     rsi, [rel .overlap]
    call    memory_map_walk
    cmp     eax, 1
    pop     rax
    pop     rcx
    pop     rdi
    jne     .bad
    test    rax, rax
    jz      .bad
    ; Find the complete run before growing the 1 GiB window. A VirtIO
    ; capability walk can ask for the same BAR several times, as can retries.
    sub     rcx, rax
    inc     rcx
    cmp     rcx, 512
    ja      .bad
    shl     rax, 21
    mov     edx, [rel mmio_flags]
    or      rax, rdx
    lea     rdx, [rel mmio_pd]
    xor     esi, esi
.find:
    lea     r8, [rsi + rcx]
    cmp     r8, 512
    ja      .bad
    cmp     qword [rdx + rsi*8], 0
    je      .add
    mov     r8, [rdx + rsi*8]
    and     r8, ~0x60                  ; hardware accessed/dirty
    cmp     r8, rax
    jne     .advance
    xor     r9d, r9d
.match:
    inc     r9
    cmp     r9, rcx
    je      .mapped
    lea     r8, [rsi + r9]
    mov     r8, [rdx + r8*8]
    and     r8, ~0x60
    mov     r10, r9
    shl     r10, 21
    add     r10, rax
    cmp     r8, r10
    je      .match
.advance:
    inc     esi
    jmp     .find
.add:
    lea     r8, [rdx + rsi*8]
.fill:
    mov     [r8], rax
    add     rax, LARGE_PAGE_SIZE
    add     r8, 8
    loop    .fill
    mov     rax, cr3
    mov     cr3, rax
.mapped:
    mov     rax, MMIO_BASE
    shl     rsi, 21
    add     rax, rsi
    and     edi, LARGE_PAGE_SIZE - 1
    add     rax, rdi
    ret
.bad:
    xor     eax, eax
    ret

; rsi points at first/last frame numbers on the caller's stack. Zero the
; first on any overlap, including a partial frame at the edge of a RAM bank.
.overlap:
    cmp     dword [rdi + 20], 2
    je      .return
    mov     rax, [rdi + 4]
    mov     rcx, [rdi + 12]
    test    rcx, rcx
    jz      .return
    lea     rcx, [rax + rcx - 1]
    shr     rax, 21
    shr     rcx, 21
    cmp     rax, [rsi + 8]
    ja      .return
    cmp     rcx, [rsi]
    jb      .return
    mov     qword [rsi], 0
.return:
    ret

section .bss
alignb PAGE_SIZE
mmio_pdpt:  resb PAGE_SIZE
mmio_pd:    resb PAGE_SIZE
mmio_limit: resq 1
mmio_flags: resd 1
mmio_mbi:   resd 1
alignb 8
ram_frames: resb DIRECT_PAGES / 8
