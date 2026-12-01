; Stage bytes in blocks that are still free in the on-disk bitmap. The
; foreground writer owns those blocks until commit or abort.
section .text
global ext_stream_begin, ext_stream_append, ext_stream_commit, ext_stream_abort
global ext_stream_no_space

; rbp = volume, rdi = name, esi = parent inode, edx = append mode.
ext_stream_begin:
    cmp     byte [rbp + mount_volume.read_only], 0
    jne     .readonly
    cmp     byte [rbp + mount_volume.write_error], 0
    jne     .blocked
    push    rbx
    mov     ebx, EXT_PROTECTED_FLAGS
    test    edx, edx
    jz      .prepare
    mov     ebx, EXT_IMMUTABLE
.prepare:
    call    rw_prepare_target
    test    rax, rax
    jnz     .done
    mov     edi, [rel target_inode]
    test    edi, edi
    jnz     .existing
    test    dword [rel dir_inode + ext_inode.flags], EXT_PROTECTED_FLAGS
    jnz     .protected
    jmp     .ready
.existing:
    lea     rsi, [rel entry_inode]
    call    load_inode
    test    rax, rax
    jnz     .done
    cmp     dword [rel entry_inode + ext_inode.mode], EXT_REG
    jne     .occupied
    test    [rel entry_inode + ext_inode.flags], ebx
    jnz     .protected
.ready:
    mov     dword [rel ext_stream_count], 0
    mov     dword [rel ext_stream_used], 0
    mov     eax, [rbp + mount_volume.ext_first_data]
    mov     [rel ext_stream_floor], eax
    mov     byte [rel ext_stream_active], 1
    xor     eax, eax
.done:
    pop     rbx
    ret
.occupied:
    lea     rax, [rel ext_exists]
    jmp     .done
.protected:
    pop     rbx
.blocked:
    lea     rax, [rel ext_write_blocked]
    ret
.readonly:
    lea     rax, [rel ext_readonly_error]
    ret

; rdi = bytes, esi = length from 0 through BLOCK_SIZE.
ext_stream_append:
    sub     rsp, 8
    mov     ecx, esi
    mov     esi, [rel ext_stream_used]
    lea     rdx, [rel ext_stream_buffer]
    add     rdx, rsi
    add     [rel ext_stream_used], ecx
    cmp     ecx, BLOCK_SIZE
    mov     rsi, rdi
    mov     rdi, rdx
    rep     movsb
    jb      .last
    mov     eax, [rel ext_stream_used]
    cmp     eax, [rbp + mount_volume.ext_block_size]
    jb      .buffered
    jmp     .stage
.last:
    mov     eax, [rel ext_stream_used]
    test    eax, eax
    jz      .buffered
    mov     ecx, [rbp + mount_volume.ext_block_size]
    sub     ecx, eax
    xor     eax, eax
    rep     stosb
.stage:
    mov     eax, [rel ext_stream_count]
    cmp     rax, [rbp + mount_volume.ext_max_blocks]
    jae     .large
    inc     eax
    mov     [rel create_total], eax
    mov     byte [rel create_inode_needed], 0
    call    rw_select_free
    test    rax, rax
    jnz     .done
    mov     rax, [rel create_plan + ext_list_state.tail]
    mov     ecx, [rel create_plan + ext_list_state.used]
    mov     edi, [rax + 4 + rcx * 4]
    lea     eax, [rdi + 1]
    mov     [rel ext_stream_floor], eax
    inc     dword [rel ext_stream_count]
    lea     rsi, [rel ext_stream_buffer]
    call    rw_write_block
    test    rax, rax
    jnz     .write_error
    mov     dword [rel ext_stream_used], 0
.buffered:
    xor     eax, eax
.done:
    add     rsp, 8
    ret
.large:
    lea     rax, [rel ext_write_large]
    jmp     .done
.write_error:
    lea     rcx, [rel interrupted_text]
    cmp     rax, rcx
    je      .done
    mov     byte [rbp + mount_volume.write_error], 1
    jmp     .done

; rdi = name, rsi = prepublication callback, ecx = parent, rdx = file size.
ext_stream_commit:
    mov     r8d, EXT_STAGED_WRITE
    xor     r9d, r9d
    jmp     ext_create

ext_stream_abort:
    mov     byte [rel ext_stream_active], 0
    xor     eax, eax
    jmp     rw_free_plans

ext_stream_no_space:
    lea     rcx, [rel ext_write_large]
    cmp     rax, rcx
    je      .yes
    lea     rcx, [rel ext_no_space]
    cmp     rax, rcx
    je      .yes
    lea     rcx, [rel rw_memory_error]
    cmp     rax, rcx
.yes:
    sete    al
    movzx   eax, al
    ret

section .bss
alignb 8
ext_stream_buffer: resb PAGE_SIZE
ext_stream_count:  resd 1
ext_stream_floor:  resd 1
ext_stream_used:   resd 1
ext_stream_active: resb 1
