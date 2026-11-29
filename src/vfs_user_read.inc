; The foreground app owns a single read cursor until it returns to the shell.
section .text
global user_file_open_at, user_file_read, user_file_close
global user_file_absolute_path, user_file_cwd

; rdi = LINE_BUF_SIZE bytes of job storage.
user_file_cwd:
    lea     rsi, [rel current_path + path_state.text]
.copy:
    lodsb
    stosb
    test    al, al
    jnz     .copy
    ret

; Copy the most recently resolved file path into a LINE_BUF_SIZE buffer.
; resolve_path checked the combined directory and operand lengths.
user_file_absolute_path:
    lea     rsi, [rel work_path + path_state.text]
.directory:
    lodsb
    test    al, al
    jz      .separator
    stosb
    jmp     .directory
.separator:
    mov     al, '/'
    stosb
    lea     rsi, [rel component]
.name:
    lodsb
    stosb
    test    al, al
    jnz     .name
    ret

; rdi = kernel path string, rsi = offset. Return a handle or a negative error.
user_file_open_at:
    cmp     qword [rel user_read_volume], 0
    jne     .busy
    push    rbp
    push    rbx
    push    r12
    mov     rbx, rsi
    call    console_cancel_check
    test    rax, rax
    jnz     .error
    mov     esi, 1
    call    resolve_path
    test    rax, rax
    jnz     .error
    call    work_location
    mov     rbp, rax
    mov     esi, edx
    lea     rdi, [rel component]
    cmp     rbp, RAM_MOUNT
    jne     .disk
    call    ramfs_lookup
    test    rax, rax
    jz      .error
    mov     [rel user_read_ram], rax
    jmp     .bounds
.disk:
    call    disk_range_open
    test    rax, rax
    jnz     .error
.bounds:
    cmp     rbx, rdx
    ja      .past_eof
    mov     r12, rdx
    je      .opened
    cmp     rbp, RAM_MOUNT
    je      .opened
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .opened
    mov     rdi, rbx
    shr     rdi, 9
    call    fat_range_seek
    test    rax, rax
    jz      .opened
    call    fat_range_close
    jmp     .error
.opened:
    mov     [rel user_read_size], r12
    mov     [rel user_read_offset], rbx
    mov     byte [rel user_read_fat_cached], 0
    mov     [rel user_read_volume], rbp
    mov     eax, USER_FILE_HANDLE
    jmp     .done
.past_eof:
    mov     rax, USER_OFFSET_ERROR
    jmp     .done
.error:
    mov     rax, -1
.done:
    pop     r12
    pop     rbx
    pop     rbp
    ret
.busy:
    mov     rax, -1
    ret

; rdi = kernel output buffer, esi = count (at most USER_READ_MAX).
; Return bytes read or a negative error. An I/O error discards the cursor.
user_file_read:
    cmp     qword [rel user_read_volume], 0
    je      .closed
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     r12, rdi
    mov     r14, [rel user_read_offset]
    mov     rbx, [rel user_read_size]
    sub     rbx, r14
    mov     esi, esi
    cmp     rbx, rsi
    cmova   rbx, rsi
    test    rbx, rbx
    jz      .complete
    call    console_cancel_check
    test    rax, rax
    jnz     .error
    mov     rax, [rel user_read_volume]
    cmp     rax, RAM_MOUNT
    je      .ram
    cmp     byte [rax + mount_volume.type], FS_EXT2
    jne     .fat
    mov     rsi, r14
    mov     edx, ebx
    call    ext_read_at
    test    rax, rax
    jnz     .error
    jmp     .complete
.ram:
    mov     rsi, [rel user_read_ram]
    add     rsi, r14
    mov     ecx, ebx
    rep     movsb
    jmp     .complete
.fat:
    mov     r13d, ebx
.sector:
    cmp     byte [rel user_read_fat_cached], 0
    jne     .cached
    call    console_cancel_check
    test    rax, rax
    jnz     .error
    lea     rdi, [rel user_read_fat_sector]
    call    fat_copy_chunk
    test    rax, rax
    jnz     .error
    mov     byte [rel user_read_fat_cached], 1
.cached:
    mov     edx, r14d
    and     edx, BLOCK_SIZE - 1
    mov     ecx, BLOCK_SIZE
    sub     ecx, edx
    cmp     ecx, r13d
    cmova   ecx, r13d
    lea     rsi, [rel user_read_fat_sector]
    add     rsi, rdx
    mov     rdi, r12
    add     r14, rcx
    sub     r13d, ecx
    rep     movsb
    mov     r12, rdi
    test    r14d, BLOCK_SIZE - 1
    setnz   byte [rel user_read_fat_cached]
    test    r13d, r13d
    jnz     .sector
.complete:
    add     [rel user_read_offset], rbx
    mov     rax, rbx
    jmp     .done
.error:
    call    user_file_close
    mov     rax, -1
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
.closed:
    mov     rax, -1
    ret

user_file_close:
    mov     rdx, [rel user_read_volume]
    mov     qword [rel user_read_volume], 0
    mov     rax, -1
    test    rdx, rdx
    jz      .done
    xor     eax, eax
    cmp     rdx, RAM_MOUNT
    je      .done
    cmp     byte [rdx + mount_volume.type], FS_EXT2
    jne     fat_range_close
.done:
    ret

section .bss
alignb 8
user_read_volume:     resq 1
user_read_offset:     resq 1
user_read_size:       resq 1
user_read_ram:        resq 1
user_read_fat_cached: resb 1
user_read_fat_sector: resb BLOCK_SIZE
