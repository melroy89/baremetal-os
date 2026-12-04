; A single foreground writer stages an unlinked cluster chain.
section .text
global fat_stream_begin, fat_stream_append, fat_stream_commit, fat_stream_abort
global fat_stream_no_space

; rbp = volume, rdi = name, esi = parent cluster.
fat_stream_begin:
    cmp     byte [rbp + mount_volume.read_only], 0
    jne     .readonly
    cmp     byte [rbp + mount_volume.write_error], 0
    jne     .blocked
    push    rbx
    mov     ebx, esi
    call    short_name
    jc      .bad_name
    xor     edi, edi
    mov     esi, ebx
    call    scan_directory
    test    rax, rax
    jnz     .done
    cmp     qword [rel slot_lba], 0
    jne     .slot
    cmp     dword [rel slot_dir_cluster], 0
    je      .full
.slot:
    mov     dword [rel old_head], 0
    cmp     byte [rel slot_found], 0
    je      .validate
    call    verify_file_slot
    test    rax, rax
    jnz     .done
    mov     [rel fat_stream_old_tail], edx
    mov     eax, [rel slot_cluster]
    mov     [rel old_head], eax
.validate:
    call    verify_mutation_tree
    test    rax, rax
    jnz     .done
    mov     [rel new_head], eax
    mov     [rel new_size], eax
    mov     [rel fat_stream_tail], eax
    mov     [rel fat_stream_left], eax
    mov     [rel fat_output_check_fsinfo], al
    mov     dword [rel alloc_cursor], 2
.done:
    pop     rbx
    ret
.bad_name:
    lea     rax, [rel invalid_name]
    jmp     .done
.full:
    lea     rax, [rel root_full]
    jmp     .done
.readonly:
    lea     rax, [rel fat_readonly]
    ret
.blocked:
    lea     rax, [rel blocked_text]
    ret

; rdi = sector data, esi = byte count (0..512). Only the last chunk is short.
fat_stream_append:
    test    esi, esi
    jz      .empty
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13d, esi
    cmp     byte [rbp + mount_volume.pending_write], 0
    jne     .space
    call    console_cancel_commit
    test    rax, rax
    jnz     .done
    call    prepare_mutation
    test    rax, rax
    jnz     .io_error
.space:
    cmp     dword [rel fat_stream_left], 0
    jne     .write
    mov     edi, 1
    call    find_free
    test    rax, rax
    jnz     .search_error
    test    edx, edx
    jz      .no_space
    mov     ebx, edx
    mov     edi, ebx
    mov     esi, FAT_END_MARKER
    call    set_link
    test    rax, rax
    jnz     .io_error
    mov     edi, [rel fat_stream_tail]
    test    edi, edi
    jz      .first
    mov     esi, ebx
    call    set_link
    test    rax, rax
    jnz     .io_error
    jmp     .cluster
.first:
    mov     [rel new_head], ebx
.cluster:
    mov     [rel fat_stream_tail], ebx
    mov     edi, ebx
    call    cluster_lba
    mov     [rel fat_stream_lba], rax
    mov     eax, [rbp + mount_volume.sectors_per_cluster]
    mov     [rel fat_stream_left], eax
.write:
    lea     rdi, [rel sector_buffer]
    mov     rsi, r12
    mov     ecx, r13d
    rep     movsb
    mov     ecx, BLOCK_SIZE
    sub     ecx, r13d
    xor     eax, eax
    rep     stosb
    mov     rdi, [rel fat_stream_lba]
    call    write_sector
    test    rax, rax
    jnz     .io_error
    inc     qword [rel fat_stream_lba]
    dec     dword [rel fat_stream_left]
    add     [rel new_size], r13d
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret
.search_error:
    lea     rdx, [rel interrupted_text]
    cmp     rax, rdx
    je      .done
.io_error:
    mov     byte [rbp + mount_volume.write_error], 1
    jmp     .done
.no_space:
    lea     rax, [rel volume_full]
    jmp     .done
.empty:
    xor     eax, eax
    ret

; rsi = prepublication callback. A nonzero result leaves the chain unpublished.
fat_stream_commit:
    push    rbx
    mov     rbx, rsi
    ; Initialize unused sectors in the final cluster before publishing.
.pad:
    call    console_cancel_pending
    test    rax, rax
    jnz     .done
    cmp     dword [rel fat_stream_left], 0
    je      .publish
    lea     rdi, [rel sector_buffer]
    xor     eax, eax
    mov     ecx, BLOCK_SIZE / 8
    rep     stosq
    mov     rdi, [rel fat_stream_lba]
    call    write_sector
    test    rax, rax
    jnz     .io_error
    inc     qword [rel fat_stream_lba]
    dec     dword [rel fat_stream_left]
    jmp     .pad
.publish:
    call    console_cancel_commit
    test    rax, rax
    jnz     .done
    cmp     byte [rbp + mount_volume.pending_write], 0
    jne     .ready
    call    prepare_mutation
    test    rax, rax
    jnz     .io_error
.ready:
    call    rbx
    test    rax, rax
    jnz     .done
    call    fat_read_stamp
    mov     rdx, rax
    xor     esi, esi
    call    fat_publish_store
.done:
    pop     rbx
    ret
.io_error:
    mov     byte [rbp + mount_volume.write_error], 1
    jmp     .done

fat_stream_abort:
    xor     eax, eax
    cmp     byte [rbp + mount_volume.write_error], 0
    jne     .done
    cmp     byte [rbp + mount_volume.pending_write], 0
    je      .done
    sub     rsp, 8
    mov     edi, [rel new_head]
    call    free_chain
    test    rax, rax
    jnz     .failed
    call    fat_flush
    test    rax, rax
    jnz     .failed
    mov     byte [rbp + mount_volume.pending_write], 0
    add     rsp, 8
.done:
    ret
.failed:
    mov     byte [rbp + mount_volume.write_error], 1
    add     rsp, 8
    ret

fat_stream_no_space:
    lea     rcx, [rel volume_full]
    cmp     rax, rcx
    je      .yes
    lea     rcx, [rel root_full]
    cmp     rax, rcx
.yes:
    sete    al
    movzx   eax, al
    ret

section .bss
alignb 8
fat_stream_lba:  resq 1
fat_stream_tail: resd 1
fat_stream_old_tail: resd 1
fat_stream_left: resd 1
