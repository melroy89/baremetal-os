; Source cursor for a single synchronous copy. The destination uses the
; regular FAT32 writer and publishes its replacement only after all reads.
section .text

; rbp = volume, rdi = name, esi = parent. Return size in edx or error in rax.
fat_copy_open:
    xor     edx, edx
    jmp     fat_cursor_open

; Range readers check the directory entry now and validate clusters on demand.
fat_range_open:
    mov     edx, 1
fat_cursor_open:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     ebx, esi
    mov     r12d, edx
    call    short_name
    jc      .bad_name
    mov     esi, ebx
    xor     edi, edi
    call    scan_directory
    test    rax, rax
    jnz     .done
    cmp     byte [rel slot_found], 0
    je      .missing
    test    byte [rel slot_attr], 0x10
    jnz     .directory
    test    r12d, r12d
    jnz     .range
    mov     edi, [rel slot_cluster]
    mov     esi, [rel slot_size]
    call    check_copy_chain
    test    rax, rax
    jnz     .done
    jmp     .cursor
.range:
    mov     dword [rel cached_fat_lba], -1
    mov     byte [rel fat_read_link_count], 0
    mov     dword [rel range_first_page], FAT_BITMAP_PAGES
.cursor:
    mov     byte [rel copy_range], r12b
    mov     [rel copy_volume], rbp
    mov     rax, [rel slot_lba]
    mov     [rel copy_entry_lba], rax
    mov     eax, [rel slot_offset]
    mov     [rel copy_entry_offset], eax
    mov     edx, [rel slot_size]
    mov     edi, [rel slot_cluster]
    mov     [rel copy_cluster], edi
    xor     eax, eax
    test    r12d, r12d
    jnz     .done
    test    edx, edx
    jz      .done
    call    copy_start_cluster
    mov     edx, [rel slot_size]
    xor     eax, eax
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret
.bad_name:
    lea     rax, [rel invalid_name]
    jmp     .done
.missing:
    lea     rax, [rel file_missing]
    jmp     .done
.directory:
    lea     rax, [rel name_is_directory]
    jmp     .done

; rdi = zero-based sector within the file. Seek once from the range cursor.
fat_range_seek:
    push    rbp
    push    r12
    push    r13
    mov     rbp, [rel copy_volume]
    mov     rax, rdi
    xor     edx, edx
    div     dword [rbp + mount_volume.sectors_per_cluster]
    mov     r12, rax
    mov     r13d, edx
    mov     edi, [rel copy_cluster]
.walk:
    call    fat_range_enter_cluster
    test    rax, rax
    jnz     .done
    test    r12, r12
    jz      .position
    mov     edi, [rel range_next_cluster]
    dec     r12
    jmp     .walk
.position:
    mov     edi, [rel copy_cluster]
    call    copy_start_cluster
    add     [rel copy_next_sector], r13
    sub     [rel copy_sectors_left], r13d
    xor     eax, eax
.done:
    pop     r13
    pop     r12
    pop     rbp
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
    cmp     byte [rel copy_range], 0
    jne     .range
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
    jmp     .read
.range:
    mov     edi, [rel range_next_cluster]
    call    fat_range_enter_cluster
    test    rax, rax
    jnz     .done
    mov     edi, [rel copy_cluster]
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

; Visit only the cluster being entered. Check both FAT copies and remember
; the exposed link, without following it until the caller needs more data.
fat_range_enter_cluster:
    push    rbx
    cmp     edi, 2
    jb      .invalid
    cmp     edi, [rbp + mount_volume.last_cluster]
    ja      .invalid
    mov     ebx, edi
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
    mov     [rel range_next_cluster], edx
    mov     [rel copy_cluster], ebx
    xor     eax, eax
.done:
    pop     rbx
    ret
.invalid:
    lea     rax, [rel invalid_chain]
    jmp     .done

; The foreground cursor shares the checker bitmap, allocating only pages
; containing visited clusters. A repeated cluster is a broken chain.
fat_range_mark:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     ebx, edi
    call    check_cluster_bit
    test    rax, rax
    jnz     .mark
    mov     r12d, ebx
    shr     r12d, FAT_BITMAP_SHIFT
    call    page_alloc
    test    rax, rax
    jz      .oom
    lea     rcx, [rel check_pages]
    mov     [rcx + r12 * 8], rax
    mov     edx, [rel range_first_page]
    cmp     edx, r12d
    cmova   edx, r12d
    mov     [rel range_first_page], edx
    lea     edx, [r12 + 1]
    cmp     edx, [rel range_page_end]
    jbe     .clear
    mov     [rel range_page_end], edx
.clear:
    mov     rdi, rax
    mov     ecx, PAGE_SIZE / 8
    xor     eax, eax
    rep     stosq
    mov     edi, ebx
    call    check_cluster_bit
.mark:
    bts     qword [rax], rcx
    jc      .cycle
    xor     eax, eax
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret
.cycle:
    lea     rax, [rel invalid_chain]
    jmp     .done
.oom:
    lea     rax, [rel check_no_memory]
    jmp     .done

fat_range_close:
    push    rbx
    push    r12
    sub     rsp, 8
    lea     r12, [rel check_pages]
    mov     ebx, [rel range_first_page]
.next:
    cmp     ebx, [rel range_page_end]
    jae     .done
    mov     rdi, [r12 + rbx * 8]
    mov     qword [r12 + rbx * 8], 0
    inc     ebx
    test    rdi, rdi
    jz      .next
    call    page_free
    jmp     .next
.done:
    mov     dword [rel range_page_end], 0
    xor     eax, eax
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

copy_start_cluster:
    sub     rsp, 8
    mov     [rel copy_cluster], edi
    call    cluster_lba
    mov     [rel copy_next_sector], rax
    mov     eax, [rbp + mount_volume.sectors_per_cluster]
    mov     [rel copy_sectors_left], eax
    add     rsp, 8
    ret

section .bss
alignb 4
range_next_cluster: resd 1
range_first_page:   resd 1
range_page_end:     resd 1
copy_range:         resb 1
