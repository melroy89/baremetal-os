; A synchronous, foreground file transfer. The resolved component and volume
; stay valid until the shell regains control.
extern ramfs_no_free_pages, ramfs_filename_length, ramfs_reserve_write, ramfs_publish_write
extern console_cancel_commit, interrupted_text
extern fat_stream_begin, fat_stream_append, fat_stream_commit, fat_stream_abort, fat_stream_no_space
extern ext_stream_begin, ext_stream_append, ext_stream_commit, ext_stream_abort, ext_stream_no_space

section .text
global vfs_transfer_open, vfs_transfer_read, vfs_transfer_begin
global vfs_transfer_append, vfs_transfer_commit, vfs_transfer_abort, vfs_transfer_no_space

; rdi = path. On success rax = zero and rdx = size.
vfs_transfer_open:
    push    rbp
    mov     esi, 1
    call    resolve_path
    test    rax, rax
    jnz     .done
    call    work_location
    mov     [rel transfer_volume], rax
    lea     rdi, [rel component]
    cmp     rax, RAM_MOUNT
    je      .ram
    mov     rbp, rax
    mov     esi, edx
    call    disk_reader_open
    test    rax, rax
    jnz     .done
    mov     [rel reader_size], rdx
    jmp     .done
.ram:
    call    ramfs_lookup
    test    rax, rax
    jz      .missing
    mov     [rel transfer_ram_source], rax
    xor     eax, eax
.done:
    pop     rbp
    ret
.missing:
    lea     rax, [rel transfer_missing]
    jmp     .done

; rdi = sector-sized output buffer, esi = bytes requested.
vfs_transfer_read:
    cmp     qword [rel transfer_volume], RAM_MOUNT
    jne     .disk
    mov     ecx, esi
    mov     rsi, [rel transfer_ram_source]
    add     [rel transfer_ram_source], rcx
    rep     movsb
    xor     eax, eax
    ret
.disk:
    jmp     [rel reader_chunk]

; rdi = path. On success rax = zero and edx = local transfer limit.
vfs_transfer_begin:
    xor     esi, esi                   ; Transfers replace their destination.
; esi = 1 for a shell append. Preserve the mode across path resolution.
.with_mode:
    push    rbp
    push    rbx
    sub     rsp, 8
    mov     ebx, esi
    mov     esi, 1
    call    resolve_path
    test    rax, rax
    jnz     .done
    call    work_location
    mov     rbp, rax
    mov     [rel transfer_parent], edx
    lea     rdi, [rel component]
    cmp     rbp, RAM_MOUNT
    je      .ram
    mov     esi, edx
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .ext
    call    fat_stream_begin
    jmp     .disk
.ext:
    mov     edx, ebx
    call    ext_stream_begin
.disk:
    mov     edx, -1
    jmp     .ready
.ram:
    call    ramfs_filename_length
    test    eax, eax
    jz      .name
    xor     eax, eax
    mov     edx, RAMFS_FILE_MAX
.ready:
    test    rax, rax
    jnz     .done
    mov     [rel transfer_volume], rbp
    mov     dword [rel transfer_ram_size], 0
.done:
    add     rsp, 8
    pop     rbx
    pop     rbp
    ret
.name:
    lea     rax, [rel transfer_bad_name]
    jmp     .done

; rdi = payload, esi = bytes. The last block is shorter than one sector.
vfs_transfer_append:
    push    rbp
    mov     rbp, [rel transfer_volume]
    cmp     rbp, RAM_MOUNT
    je      .ram
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .ext
    call    fat_stream_append
    jmp     .done
.ext:
    call    ext_stream_append
    jmp     .done
.ram:
    mov     ecx, esi
    mov     rsi, rdi
    mov     eax, [rel transfer_ram_size]
    add     [rel transfer_ram_size], ecx
    lea     rdi, [rel transfer_ram_data]
    add     rdi, rax
    rep     movsb
    xor     eax, eax
.done:
    pop     rbp
    ret

; edx = final size, rsi = callback just before publication.
vfs_transfer_commit:
    push    rbp
    mov     rbp, [rel transfer_volume]
    cmp     rbp, RAM_MOUNT
    je      .ram
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .ext
    call    fat_stream_commit
    jmp     .done
.ext:
    lea     rdi, [rel component]
    mov     ecx, [rel transfer_parent]
    call    ext_stream_commit
    jmp     .done
.ram:
    call    rsi
    test    rax, rax
    jnz     .done
    call    console_cancel_commit
    test    rax, rax
    jnz     .done
    lea     rdi, [rel component]
    call    ramfs_reserve_write
    jc      .done
    mov     rdi, rax
    mov     rcx, rdx
    mov     edx, [rel transfer_ram_size]
    lea     rsi, [rel transfer_ram_data]
    call    ramfs_publish_write
    xor     eax, eax
.done:
    pop     rbp
    ret

; After commit, FAT has no pending chain and ext2 has released its plans.
vfs_transfer_abort:
    push    rbp
    mov     rbp, [rel transfer_volume]
    mov     qword [rel transfer_volume], 0
    xor     eax, eax
    cmp     rbp, RAM_MOUNT
    jbe     .done
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .ext
    call    fat_stream_abort
    jmp     .done
.ext:
    call    ext_stream_abort
.done:
    pop     rbp
    ret

; rax = write error. Return true for capacity and allocation errors.
vfs_transfer_no_space:
    ; Setup failures precede transfer_volume ownership. Identify the
    ; backend diagnostic directly, also after a failed final publication.
    lea     rcx, [rel ramfs_no_free_pages]
    cmp     rax, rcx
    je      .yes
    push    rax
    call    fat_stream_no_space
    test    eax, eax
    pop     rax
    jz      ext_stream_no_space
.yes:
    mov     eax, 1
    ret

section .rodata
transfer_missing:  db "File not found.", 10, 0
transfer_bad_name: db "Invalid RAM file name.", 10, 0

section .bss
alignb 8
transfer_volume:     resq 1
transfer_ram_source: resq 1
transfer_parent:     resd 1
transfer_ram_size:   resd 1
transfer_ram_data:   resb RAMFS_FILE_MAX
