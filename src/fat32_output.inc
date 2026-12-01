; rbp = mount, rdi = new file size. The open operation already invalidated
; FSInfo hints. Each sector and its FAT links precede the directory update.
section .text
global fat_output_sector
extern output_key, output_size, output_tail, output_block

fat_output_sector:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    shr     rdi, 32
    jnz     .full
    mov     rax, [rel output_size]
    mov     ebx, eax
    shr     ebx, 9
    mov     edx, [rbp + mount_volume.sectors_per_cluster]
    dec     edx
    and     ebx, edx                   ; Sector within the tail cluster.
    xor     r13d, r13d                 ; New cluster, if needed.
    test    eax, BLOCK_SIZE - 1
    jnz     .commit
    test    ebx, ebx
    jnz     .commit
    test    eax, eax
    jnz     .allocate
    mov     dword [rel alloc_cursor], 2
.allocate:
    mov     edi, 1
    call    find_free
    test    rax, rax
    jnz     .done
    test    edx, edx
    jz      .full
    mov     r13d, edx
.commit:
    call    console_cancel_commit
    test    rax, rax
    jnz     .cancelled
    mov     byte [rbp + mount_volume.pending_write], 1
    mov     edi, [rel output_tail]
    test    r13d, r13d
    cmovnz  edi, r13d
    call    cluster_lba
    lea     rdi, [rax + rbx]
    lea     rsi, [rel output_block]
    call    write_sector_from
    test    rax, rax
    jnz     .write_error
    test    r13d, r13d
    jz      .publish
    mov     edi, r13d
    mov     esi, FAT_END_MARKER
    call    set_link
    test    rax, rax
    jnz     .write_error
    mov     edi, [rel output_tail]
    test    edi, edi
    jz      .publish
    mov     esi, r13d
    call    set_link
    test    rax, rax
    jnz     .write_error
.publish:
    call    fat_flush
    test    rax, rax
    jnz     .write_error
    mov     rbx, [rel output_key]
    mov     rdi, rbx
    shr     rdi, 9
    call    read_sector
    test    rax, rax
    jnz     .write_error
    mov     eax, ebx
    and     eax, BLOCK_SIZE - 1
    lea     rdi, [rel sector_buffer]
    add     rdi, rax
    mov     [rdi + 28], r12d
    cmp     dword [rel output_tail], 0
    jne     .save
    mov     eax, r13d
    mov     [rdi + 26], ax
    shr     eax, 16
    mov     [rdi + 20], ax
.save:
    mov     rdi, rbx
    shr     rdi, 9
    call    write_sector
    test    rax, rax
    jnz     .write_error
    call    fat_flush
    test    rax, rax
    jnz     .write_error
    mov     byte [rbp + mount_volume.pending_write], 0
    test    r13d, r13d
    jz      .done
    mov     [rel output_tail], r13d
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret
.write_error:
    mov     byte [rbp + mount_volume.write_error], 1
    jmp     .done
.cancelled:
    test    r13d, r13d
    jz      .done
    mov     [rel alloc_cursor], r13d    ; The selected cluster is still free.
    jmp     .done
.full:
    lea     rax, [rel volume_full]
    jmp     .done
