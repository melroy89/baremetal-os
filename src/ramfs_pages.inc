; Small files use only the directly mapped record page. For a larger file
; alias that same page and its successors in a contiguous supervisor window.
; Only the BSP dereferences this window (including scheduled file requests).
; AP checksums use snapshots for mutable files. No TLB shootdown is needed.
%define RAMFS_BASE       (RAMFS_PML4_SLOT << 39)
%define SLOT_PD_ENTRIES  64                      ; 128 MiB of virtual space
%define SLOT_PAGES       (SLOT_PD_ENTRIES * 512)
%define TABLE_RW         3
%if RAMFS_FILE_MAX + FILE_DATA > SLOT_PAGES * PAGE_SIZE
    %error RAM file exceeds its virtual slot
%endif

section .bss
alignb PAGE_SIZE
ramfs_pdpt: resq 512

section .text
; rdi = physical record, return the contiguous data address. Preserve rdi.
file_data:
    mov     eax, [rdi + FILE_MAP]
    shl     rax, PAGE_SHIFT
    cmovz   rax, rdi
    add     rax, FILE_DATA
    ret

new_table:
    call    page_alloc_any
    test    rax, rax
    jz      .done
    mov     rdi, rax
    xor     eax, eax
    mov     ecx, PAGE_SIZE / 8
    rep     stosq
    lea     rax, [rdi - PAGE_SIZE]
.done:
    ret

; rbx = physical record. Allocate the first PT and reuse an empty slot.
; A PD holds eight independently growing files. Its unused entries stay zero.
file_alias:
    push    r12
    push    r13
    push    r14
    call    new_table
    test    rax, rax
    jz      .out
    mov     r12, rax
    lea     rax, [rbx + TABLE_RW]
    mov     [r12], rax
    lea     r13, [rel ramfs_pdpt]
    mov     r14d, RAMFS_BASE >> PAGE_SHIFT
.directory:
    mov     rax, [r13]
    and     rax, -PAGE_SIZE
    jnz     .slots
    call    new_table
    test    rax, rax
    jz      .failed
    lea     rdx, [rax + TABLE_RW]
    mov     [r13], rdx
.slots:
    lea     rcx, [rax + PAGE_SIZE]
.scan:
    cmp     qword [rax], 0
    je      .found
    add     r14d, SLOT_PAGES
    add     rax, SLOT_PD_ENTRIES * 8
    cmp     rax, rcx
    jb      .scan
    add     r13, 8
    lea     rcx, [rel ramfs_pdpt + PAGE_SIZE]
    cmp     r13, rcx
    jb      .directory
.failed:
    mov     rdi, r12
    call    page_free
    xor     eax, eax
    jmp     .out
.found:
    add     r12, TABLE_RW
    mov     [rax], r12
    mov     [rbx + FILE_MAP], r14d
.out:
    pop     r14
    pop     r13
    pop     r12
    ret

; rbx = physical record, esi = page index. Return VA in rax, PT index
; in ecx, PDE address in rdx and the address of the PDPT entry in r8.
file_page:
    mov     eax, [rbx + FILE_MAP]
    add     eax, esi
    mov     ecx, eax
    shr     ecx, 18
    and     ecx, 511
    lea     r8, [rel ramfs_pdpt]
    lea     r8, [r8 + rcx*8]
    mov     rdx, [r8]
    and     rdx, -PAGE_SIZE
    mov     ecx, eax
    shr     ecx, 9
    and     ecx, 511
    lea     rdx, [rdx + rcx*8]
    mov     ecx, eax
    and     ecx, 511
    shl     rax, PAGE_SHIFT
    ret

; rdi = record, esi = new byte count. Change only the backing pages.
; The caller commits FILE_SIZE after copying. If growth fails, unwind
; exactly the new mappings, preserving the old bytes and list links.
file_resize:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, rdi
    lea     r12d, [rsi + FILE_DATA - 1]
    shr     r12d, PAGE_SHIFT                    ; Desired last page index.
    mov     r13d, [rbx + FILE_SIZE]
    add     r13d, FILE_DATA - 1
    shr     r13d, PAGE_SHIFT                    ; Current last page index.
    xor     r14d, r14d
    cmp     r13d, r12d
    je      .done
    ja      .trim
    test    r13d, r13d
    jnz     .grow
    call    file_alias
    test    rax, rax
    jz      .oom
.grow:
    call    page_alloc_any
    test    rax, rax
    jz      .rollback
    lea     r15, [rax + TABLE_RW]
    lea     esi, [r13 + 1]
    call    file_page
    test    ecx, ecx
    jnz     .map
    push    rdx
    call    new_table
    pop     rdx
    test    rax, rax
    jz      .free_unmapped
    add     rax, TABLE_RW
    mov     [rdx], rax
    xor     ecx, ecx
.map:
    mov     rdi, [rdx]
    and     rdi, -PAGE_SIZE
    mov     [rdi + rcx*8], r15
    inc     r13d
    cmp     r13d, r12d
    jb      .grow
    jmp     .done
.free_unmapped:
    lea     rdi, [r15 - TABLE_RW]
    call    page_free
.rollback:
    lea     r14, [rel ramfs_no_free_pages]
    mov     r12d, [rbx + FILE_SIZE]
    add     r12d, FILE_DATA - 1
    shr     r12d, PAGE_SHIFT
.trim:
    cmp     r13d, r12d
    jbe     .check_alias
    mov     esi, r13d
    call    file_page
    mov     r15, [rdx]
    and     r15, -PAGE_SIZE
    mov     rdi, [r15 + rcx*8]
    mov     qword [r15 + rcx*8], 0
    test    ecx, ecx
    jnz     .invalidate
    mov     qword [rdx], 0             ; This PT lost its last mapping.
.invalidate:
    invlpg  [rax]
    and     rdi, -PAGE_SIZE
    call    page_free
    test    r13d, 511
    jnz     .previous
    mov     rdi, r15
    call    page_free
.previous:
    dec     r13d
    jmp     .trim
.check_alias:
    test    r13d, r13d
    jnz     .done
    ; Return to a single direct page and reclaim the last PT and empty PD.
    xor     esi, esi
    call    file_page
    mov     dword [rbx + FILE_MAP], 0
    mov     r15, [rdx]
    and     r15, -PAGE_SIZE
    mov     qword [rdx], 0
    mov     rdi, [r8]
    and     rdi, -PAGE_SIZE
    xor     ecx, ecx
.scan:
    cmp     qword [rdi + rcx*8], 0
    jne     .keep_pd
    add     ecx, SLOT_PD_ENTRIES
    cmp     ecx, 512
    jb      .scan
    mov     qword [r8], 0
    invlpg  [rax]
    call    page_free
    jmp     .free_pt
.keep_pd:
    invlpg  [rax]
.free_pt:
    mov     rdi, r15
    call    page_free
    jmp     .done
.oom:
    lea     r14, [rel ramfs_no_free_pages]
.done:
    mov     rax, r14
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

file_free:
    push    rdi
    xor     esi, esi
    call    file_resize
    pop     rdi
    jmp     page_free
