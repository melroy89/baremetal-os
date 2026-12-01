; Only the foreground consumer owns this cursor. The BSP serializes writes
; with file reads, which have their own cursors and filesystem scratch space.
section .text
global vfs_output_open, vfs_output_write
global output_key, output_size, output_tail, output_block
extern ramfs_append, ext_output_block, fat_output_sector

; rdi = decoded destination. Publish an empty file before the app can run.
vfs_output_open:
    push    rbx
    mov     rbx, rdi
    call    vfs_transfer_begin
    test    rax, rax
    jnz     .done
    lea     rsi, [rel console_cancel_check]
    xor     edx, edx
    call    vfs_transfer_commit
    push    rax
    sub     rsp, 8
    call    vfs_transfer_abort
    add     rsp, 8
    pop     rcx
    test    rcx, rcx
    cmovnz  rax, rcx
    test    rax, rax
    jnz     .done
    mov     rdi, rbx
    xor     esi, esi
    call    user_file_open_at
    test    rax, rax
    js      .error
    mov     [rel output_volume], rdx
    mov     [rel output_key], rcx
    mov     qword [rel output_size], 0
    mov     dword [rel output_tail], 0
    call    user_file_close
.done:
    pop     rbx
    ret
.error:
    mov     rax, rdx
    test    rax, rax
    jnz     .done
    lea     rax, [rel transfer_missing]
    jmp     .done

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
output_key:    resq 1                  ; RAM data, ext2 inode, or FAT entry position.
output_size:   resq 1
output_tail:   resd 1                  ; Last ext2 block or FAT cluster.
alignb 16
output_block:  resb PAGE_SIZE
