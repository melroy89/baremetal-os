; Append to the regular file that the shell has already truncated.
; rbp = mount, rdi = new file size. output_block contains its final block.
section .text
global ext_output_block
extern output_key, output_size, output_tail, output_block

ext_output_block:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     rax, EXT_4K_MAX_SIZE
    cmp     r12, rax
    ja      .large
    cmp     r12, 0x7fffffff
    jbe     .time
    test    dword [rbp + mount_volume.ext_features], EXT_LARGE_FILE << 16
    jz      .large
.time:
    call    rtc_unix_seconds
    jc      .clock
    mov     r13d, eax
    call    rw_drop_cache
    mov     rax, [rel output_size]
    mov     ebx, [rbp + mount_volume.ext_block_size]
    dec     ebx
    and     ebx, eax                   ; Zero when appending a new block.
    jnz     .tail
    mov     edi, [rel output_key]
    lea     rsi, [rel entry_inode]
    call    load_inode
    test    rax, rax
    jnz     .done
    mov     rax, [rel output_size]
    ext_block_index rax
    cmp     rax, [rbp + mount_volume.ext_max_blocks]
    jae     .large
    mov     [rel create_total], ebx
    mov     [rel create_owned_count], ebx
    mov     [rel growth_depth], ebx
    mov     [rel growth_old_count], ebx
    mov     [rel create_inode_needed], bl
    lea     rsi, [rel entry_inode]
    call    rw_plan_append
    test    rax, rax
    jnz     .done
    call    rw_select_free
    test    rax, rax
    jnz     .done
    call    console_cancel_commit
    test    rax, rax
    jnz     .done
    mov     rax, [rel create_plan + ext_list_state.head]
    mov     edi, [rax + 8]
    mov     [rel output_tail], edi
    lea     rsi, [rel output_block]
    call    rw_allocate_growth
    test    rax, rax
    jnz     .write_error
    jmp     .publish
.tail:
    call    console_cancel_commit
    test    rax, rax
    jnz     .done
    mov     edi, [rel output_tail]
    lea     rsi, [rel output_block]
    call    rw_write_block
    test    rax, rax
    jnz     .write_error
    call    ext_flush
    test    rax, rax
    jnz     .write_error
.publish:
    mov     edi, [rel output_key]
    call    rw_read_inode_sector
    test    rax, rax
    jnz     .write_error
    test    ebx, ebx
    jnz     .size
    call    rw_attach_growth
.size:
    mov     [rcx + 4], r12d
    mov     rax, r12
    shr     rax, 32
    mov     [rcx + 108], eax
    mov     eax, r13d
    call    rw_set_mtime_ctime
    call    rw_save_inode_sector
    test    rax, rax
    jnz     .write_error
    call    ext_flush
    test    rax, rax
    jnz     .write_error
    test    ebx, ebx
    jnz     .done
    cmp     dword [rel growth_old_count], 0
    je      .done
    call    rw_reclaim
    test    rax, rax
    jz      .done
.write_error:
    mov     byte [rbp + mount_volume.write_error], 1
.done:
    call    rw_free_plans
    pop     r13
    pop     r12
    pop     rbx
    ret
.large:
    lea     rax, [rel ext_write_large]
    jmp     .done
.clock:
    lea     rax, [rel ext_clock_error]
    jmp     .done
