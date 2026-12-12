; Only the foreground consumer owns this cursor. The BSP serializes writes
; with file reads, which have their own cursors and filesystem scratch space.
section .text
global vfs_output_open, vfs_output_write, vfs_append
global output_key, output_size, output_tail, output_block
extern ramfs_append, ext_output_block, fat_output_sector
extern ext_output_resume, fat_output_resume, ext_saved, fat_saved
extern fat_output_stamp_pending

; rdi = decoded destination, esi = 0 to truncate or 1 to append.
vfs_output_open:
    push    rbp
    push    rbx
    push    r12
    mov     rbx, rdi
    mov     r12d, esi
    call    vfs_transfer_begin.with_mode
    test    rax, rax
    jnz     .done
    mov     rbp, [rel transfer_volume]
    ; Creating or truncating a FAT entry stamps it in the opening commit.
    mov     byte [rel fat_output_stamp_pending], 0
    mov     [rel output_volume], rbp
    mov     [rel output_key], rax
    mov     [rel output_size], rax
    mov     [rel output_tail], eax
    test    r12d, r12d
    jz      .publish
    cmp     rbp, RAM_MOUNT
    je      .ram
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .ext
    call    fat_output_resume
    jmp     .resumed
.ext:
    call    ext_output_resume
.resumed:
    test    rax, rax
    jnz     .release
    cmp     qword [rel output_key], 0
    jne     .release
    jmp     .publish
.ram:
    lea     rdi, [rel component]
    call    ramfs_lookup
    test    rax, rax
    jz      .publish
    test    ecx, ecx
    jz      .archive
    mov     [rel output_key], r8
    xor     eax, eax
    jmp     .release
.archive:
    ; Appending to the boot archive creates a writable RAM copy.
    cmp     rdx, RAMFS_FILE_MAX
    ja      .large
    mov     rdi, rax
    mov     esi, edx
    call    vfs_transfer_append
    test    rax, rax
    jnz     .release
.publish:
    lea     rsi, [rel console_cancel_check]
    xor     edx, edx
    call    vfs_transfer_commit
.release:
    mov     r12, rax
    call    vfs_transfer_abort
    test    r12, r12
    cmovnz  rax, r12
    test    rax, rax
    jnz     .done
    cmp     qword [rel output_key], 0
    jne     .done
    mov     rdi, rbx
    xor     esi, esi
    call    user_file_open_at
    test    rax, rax
    js      .error
    mov     [rel output_key], rcx
    call    user_file_close
.done:
    pop     r12
    pop     rbx
    pop     rbp
    ret
.large:
    lea     rax, [rel copy_large_ram]
    jmp     .release
.error:
    mov     rax, rdx
    test    rax, rax
    jnz     .done
    lea     rax, [rel transfer_missing]
    jmp     .done

; echo >> uses the same append cursor and reports disk writes like echo >.
; rdi = path, rsi = data, rdx = length.
vfs_append:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rsi
    mov     r12, rdx
    mov     esi, 1
    call    vfs_output_open
    test    rax, rax
    jnz     .report
    mov     rdi, rbx
    mov     rsi, r12
    call    vfs_output_write
    test    rax, rax
    jnz     .report
    mov     rdx, [rel output_volume]
    cmp     rdx, RAM_MOUNT
    je      .done
    lea     rax, [rel fat_saved]
    cmp     byte [rdx + mount_volume.type], FS_EXT2
    jne     .report
    lea     rax, [rel ext_saved]
.report:
    mov     rdi, rax
    call    console_write_cstr
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; rdi = kernel-owned bytes, rsi = count. Each successful disk update
; publishes the new length, including the last partial sector or block.
vfs_output_write:
    push    rbp
    push    rbx
    push    r12
    push    r13
    push    r14
    mov     rbp, [rel output_volume]
    mov     r12, rdi
    mov     r13, rsi
    cmp     rbp, RAM_MOUNT
    je      .ram
    mov     ebx, BLOCK_SIZE
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    jne     .next
    mov     ebx, [rbp + mount_volume.ext_block_size]
.next:
    call    console_cancel_begin
    test    rax, rax
    jnz     .done
    mov     rax, [rel output_size]
    lea     edx, [rbx - 1]
    and     edx, eax
    lea     rdi, [rel output_block]
    test    edx, edx
    jnz     .copy
    mov     ecx, ebx
    shr     ecx, 3
    xor     eax, eax
    rep     stosq
    lea     rdi, [rel output_block]
.copy:
    add     rdi, rdx
    mov     r14d, ebx
    sub     r14d, edx
    cmp     r14, r13
    cmova   r14, r13
    mov     rcx, r14
    mov     rsi, r12
    rep     movsb
    mov     rdi, [rel output_size]
    add     rdi, r14
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .ext
    call    fat_output_sector
    jmp     .written
.ext:
    call    ext_output_block
.written:
    test    rax, rax
    jnz     .done
    add     [rel output_size], r14
    add     r12, r14
    sub     r13, r14
    jnz     .next
.done:
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
.ram:
    call    console_cancel_check
    test    rax, rax
    jnz     .done
    mov     rdi, [rel output_key]
    mov     rsi, r12
    mov     rdx, r13
    call    ramfs_append
    jmp     .done

section .bss
alignb 8
output_volume: resq 1
output_key:    resq 1                  ; RAM record, ext2 inode, or FAT entry position.
output_size:   resq 1
output_tail:   resd 1                  ; Last ext2 block or FAT cluster.
alignb 16
output_block:  resb PAGE_SIZE
