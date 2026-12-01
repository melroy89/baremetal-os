; A synchronous copy validates the full chain. Range readers track the
; visited clusters in their own cursor and validate each link on demand.
section .text

; rbp = volume, rdi = name, esi = parent. Return size in edx or error in rax.
fat_copy_open:
    sub     rsp, 8
    call    fat_lookup_file
    test    rax, rax
    jnz     .done
    mov     edi, [rel slot_cluster]
    mov     esi, [rel slot_size]
    call    check_copy_chain
    test    rax, rax
    jnz     .done
    mov     [rel copy_volume], rbp
    mov     rax, [rel slot_lba]
    mov     [rel copy_entry_lba], rax
    mov     eax, [rel slot_offset]
    mov     [rel copy_entry_offset], eax
    mov     edi, [rel slot_cluster]
    test    edi, edi
    jz      .size
    call    copy_start_cluster
.size:
    mov     edx, [rel slot_size]
    xor     eax, eax
.done:
    add     rsp, 8
    ret

; Same inputs plus rdx = empty range cursor. Also return the file key in rcx.
fat_range_open:
    push    r12
    mov     r12, rdx
    call    fat_lookup_file
    test    rax, rax
    jnz     .done
    mov     [r12 + fat_range.volume], rbp
    mov     eax, [rel slot_cluster]
    mov     [r12 + fat_range.next_cluster], eax
    mov     dword [r12 + fat_range.sectors_left], 0
    mov     edx, [rel slot_size]
    mov     byte [rel fat_read_link_count], 0
    call    fat_slot_key
    xor     eax, eax
.done:
    pop     r12
    ret

fat_lookup_file:
    call    fat_lookup_entry
    test    rax, rax
    jnz     .done
    test    byte [rel slot_attr], 0x10
    jz      .done
    lea     rax, [rel name_is_directory]
.done:
    ret

global fat_lookup_entry
fat_lookup_entry:
    push    rbx
    mov     ebx, esi
    call    short_name
    jc      .bad_name
    mov     esi, ebx
    xor     edi, edi
    call    scan_directory
    test    rax, rax
    jnz     .done
    cmp     byte [rel slot_found], 0
    je      .missing
.done:
    pop     rbx
    ret
.bad_name:
    lea     rax, [rel invalid_name]
    jmp     .done
.missing:
    lea     rax, [rel file_missing]
    jmp     .done

; FAT32 sector counts fit in 32 bits. The byte position is unique per mount.
fat_slot_key:
    mov     rcx, [rel slot_lba]
    shl     rcx, 9
    mov     r8d, [rel slot_offset]
    or      rcx, r8
    ret

; rdi = zero-based sector within the file, rsi = range cursor. Seek once.
fat_range_seek:
    push    rbp
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     r12, rsi
    mov     rbp, [r12 + fat_range.volume]
    mov     rax, rdi
    xor     edx, edx
    div     dword [rbp + mount_volume.sectors_per_cluster]
    mov     r13, rax
    mov     r14d, edx
.walk:
    call    fat_range_enter_cluster
    test    rax, rax
    jnz     .done
    test    r13, r13
    jz      .position
    dec     r13
    jmp     .walk
.position:
    call    fat_range_position
    add     [r12 + fat_range.next_sector], r14
    sub     [r12 + fat_range.sectors_left], r14d
    xor     eax, eax
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    ret

; rdi = sector-sized destination, rsi = range cursor.
fat_range_read:
    push    rbx
    push    rbp
    push    r12
    mov     rbx, rdi
    mov     r12, rsi
    mov     rbp, [r12 + fat_range.volume]
    cmp     dword [r12 + fat_range.sectors_left], 0
    jne     .read
    call    fat_range_enter_cluster
    test    rax, rax
    jnz     .done
    call    fat_range_position
.read:
    mov     rdi, [r12 + fat_range.next_sector]
    mov     rsi, rbx
    call    read_sector_into
    test    rax, rax
    jnz     .done
    inc     qword [r12 + fat_range.next_sector]
    dec     dword [r12 + fat_range.sectors_left]
.done:
    pop     r12
    pop     rbp
    pop     rbx
    ret

; Visit only the cluster being entered. Check both FAT copies and remember
; the exposed link. Return the validated cluster in edi on success.
fat_range_enter_cluster:
    push    rbx
    mov     ebx, [r12 + fat_range.next_cluster]
    cmp     ebx, 2
    jb      .invalid
    cmp     ebx, [rbp + mount_volume.last_cluster]
    ja      .invalid
    call    fat_range_mark
    test    rax, rax
    jnz     .done
    mov     edi, ebx
    call    fat_read_link
    test    rax, rax
    jnz     .done
    cmp     edx, FAT_END
    jae     .allocated
    cmp     edx, 2
    jb      .invalid
    cmp     edx, [rbp + mount_volume.last_cluster]
    ja      .invalid
.allocated:
    mov     [r12 + fat_range.next_cluster], edx
    mov     edi, ebx
    xor     eax, eax
.done:
    pop     rbx
    ret
.invalid:
    lea     rax, [rel invalid_chain]
    jmp     .done

fat_range_position:
    sub     rsp, 8
    call    cluster_lba
    mov     [r12 + fat_range.next_sector], rax
    mov     eax, [rbp + mount_volume.sectors_per_cluster]
    mov     [r12 + fat_range.sectors_left], eax
    add     rsp, 8
    ret

; Index the first few bitmap pages directly, without allocating tables.
; Cache the last bitmap for sequential cluster walks.
fat_range_mark:
    push    r13
    mov     rax, [r12 + fat_range.last_bitmap]
    mov     ecx, ebx
    shr     ecx, FAT_BITMAP_SHIFT
    test    rax, rax
    jz      .search
    cmp     ecx, [r12 + fat_range.last_index]
    je      .mark
.search:
    lea     r13, [r12 + fat_range.inline]
.inline:
    mov     rax, [r13 + fat_bitmap_ref.page]
    test    rax, rax
    jz      .allocate_inline
    cmp     ecx, [r13 + fat_bitmap_ref.index]
    je      .cache
    add     r13, fat_bitmap_ref_size
    lea     rax, [r12 + fat_range.tables]
    cmp     r13, rax
    jb      .inline
    mov     eax, ebx
    shr     eax, FAT_BITMAP_SHIFT + FAT_RANGE_TABLE_SHIFT
    lea     r13, [r12 + fat_range.tables + rax * 8]
    mov     rax, [r13]
    test    rax, rax
    jnz     .table
    call    fat_range_alloc_page
    test    rax, rax
    jz      .oom
    mov     [r13], rax
.table:
    mov     ecx, ebx
    shr     ecx, FAT_BITMAP_SHIFT
    and     ecx, FAT_RANGE_TABLE_ENTRIES - 1
    lea     r13, [rax + rcx * 8]
    mov     rax, [r13]
    test    rax, rax
    jnz     .cache
    call    fat_range_alloc_page
    test    rax, rax
    jz      .oom
    mov     [r13], rax
    jmp     .cache
.allocate_inline:
    mov     [r13 + fat_bitmap_ref.index], ecx
    call    fat_range_alloc_page
    test    rax, rax
    jz      .oom
    mov     [r13 + fat_bitmap_ref.page], rax
.cache:
    mov     ecx, ebx
    shr     ecx, FAT_BITMAP_SHIFT
    mov     [r12 + fat_range.last_index], ecx
    mov     [r12 + fat_range.last_bitmap], rax
.mark:
    mov     ecx, ebx
    and     ecx, FAT_BITMAP_BITS - 1
    bts     qword [rax], rcx
    jc      .cycle
    xor     eax, eax
.done:
    pop     r13
    ret
.cycle:
    lea     rax, [rel invalid_chain]
    jmp     .done
.oom:
    lea     rax, [rel check_no_memory]
    jmp     .done

fat_range_alloc_page:
    sub     rsp, 8
    call    page_alloc
    add     rsp, 8
    test    rax, rax
    jz      .done
    mov     rdx, rax
    mov     rdi, rax
    mov     ecx, PAGE_SIZE / 8
    xor     eax, eax
    rep     stosq
    mov     rax, rdx
.done:
    ret

; rdi = range cursor. Free its private bitmap even after an incomplete seek.
fat_range_close:
    cmp     qword [rdi + fat_range.volume], 0
    je      .empty
    mov     qword [rdi + fat_range.volume], 0
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     qword [rdi + fat_range.last_bitmap], 0
    lea     r12, [rdi + fat_range.inline]
    lea     r13, [rdi + fat_range.tables]
.inline:
    mov     rdi, [r12 + fat_bitmap_ref.page]
    test    rdi, rdi
    jz      .tables
    mov     qword [r12 + fat_bitmap_ref.page], 0
    add     r12, fat_bitmap_ref_size
    call    page_free
    cmp     r12, r13
    jb      .inline
.tables:
    mov     r12, r13
    add     r13, FAT_RANGE_TABLES * 8
.table:
    mov     r14, [r12]
    mov     qword [r12], 0
    add     r12, 8
    test    r14, r14
    jz      .next
    mov     rbx, r14
.page:
    mov     rdi, [rbx]
    add     rbx, 8
    test    rdi, rdi
    jz      .advance
    call    page_free
.advance:
    lea     rax, [r14 + PAGE_SIZE]
    cmp     rbx, rax
    jb      .page
    mov     rdi, r14
    call    page_free
.next:
    cmp     r12, r13
    jb      .table
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
.empty:
    xor     eax, eax
    ret

; rdi = sector-sized destination. The caller supplies the byte count.
fat_copy_chunk:
    push    rbx
    push    rbp
    sub     rsp, 8
    mov     rbx, rdi
    mov     rbp, [rel copy_volume]
    cmp     dword [rel copy_sectors_left], 0
    jne     .read
    mov     edi, [rel copy_cluster]
    call    get_link
    test    rax, rax
    jnz     .done
    cmp     edx, 2
    jb      .invalid
    cmp     edx, [rbp + mount_volume.last_cluster]
    ja      .invalid
    mov     edi, edx
    call    copy_start_cluster
.read:
    mov     rdi, [rel copy_next_sector]
    mov     rsi, rbx
    call    read_sector_into
    test    rax, rax
    jnz     .done
    inc     qword [rel copy_next_sector]
    dec     dword [rel copy_sectors_left]
.done:
    add     rsp, 8
    pop     rbp
    pop     rbx
    ret
.invalid:
    lea     rax, [rel invalid_chain]
    jmp     .done

copy_start_cluster:
    sub     rsp, 8
    mov     [rel copy_cluster], edi
    call    cluster_lba
    mov     [rel copy_next_sector], rax
    mov     eax, [rbp + mount_volume.sectors_per_cluster]
    mov     [rel copy_sectors_left], eax
    add     rsp, 8
    ret
