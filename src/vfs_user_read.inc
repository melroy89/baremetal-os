; The foreground app owns the synchronous reader. Scheduled FAT handles
; keep their own cursor between BSP requests.
section .text
global user_file_open_at, user_file_read, user_file_close
global user_file_absolute_path, user_file_cwd, user_file_check_cwd
global user_file_open_with_cursor, user_file_detach, user_fat_read
global vfs_program_image
extern program_size_error, missing_entry, file_missing

; rdi = LINE_BUF_SIZE bytes of job storage.
user_file_cwd:
    lea     rsi, [rel current_path + path_state.text]
.copy:
    lodsb
    stosb
    test    al, al
    jnz     .copy
    mov     rcx, [rel current_path + path_state.depth]
    shl     rcx, 4
    lea     rax, [rel current_path + path_state.levels]
    add     rax, rcx
    mov     rdx, [rax + location.volume]
    mov     ecx, [rax + location.cluster]
    ret

; rdi = saved absolute directory, rdx/ecx = its original volume and object.
; Resolve again before using the text as a relative lookup base.
user_file_check_cwd:
    xor     eax, eax
    cmp     byte [rdi], 0
    je      .done
    cmp     rdx, -1
    je      .invalid
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rdx
    mov     r12d, ecx
    xor     esi, esi
    call    resolve_path
    test    rax, rax
    jnz     .stale
    call    work_location
    cmp     rax, rbx
    jne     .stale
    cmp     edx, r12d
    jne     .stale
    xor     eax, eax
    jmp     .restore
.stale:
    mov     rax, -1
.restore:
    add     rsp, 8
    pop     r12
    pop     rbx
.done:
    ret
.invalid:
    mov     rax, -1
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
; On success, rdx = volume, rcx = file identity, r8 = size at open.
; On -1, rdx = diagnostic or zero for a missing RAM file.
user_file_open_at:
    lea     rdx, [rel legacy_fat_handle]
; rdx = empty user_fat_handle, used only if the file is on FAT32.
user_file_open_with_cursor:
    cmp     qword [rel user_read_volume], 0
    jne     .busy
    push    rbp
    push    rbx
    push    r12
    push    r13
    sub     rsp, 8
    mov     rbx, rsi
    mov     r13, rdx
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
    jz      .missing_file
    mov     [rel user_read_ram], rax
    mov     r9d, ecx                   ; RAM mutability for safe SMP snapshots.
    mov     rcx, rax
    jmp     .bounds
.disk:
    mov     rdx, r13
    call    disk_range_open
    test    rax, rax
    jnz     .lookup_error
.bounds:
    cmp     rbx, rdx
    ja      .past_eof
    mov     r12, rdx
    mov     [rel user_read_object], rcx
    cmp     rbp, RAM_MOUNT
    je      .opened
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .opened
    mov     [r13 + user_fat_handle.offset], rbx
    mov     [r13 + user_fat_handle.size], r12
    mov     byte [r13 + user_fat_handle.cached], 0
    cmp     rbx, r12
    je      .opened
    mov     rdi, rbx
    shr     rdi, 9
    mov     rsi, r13
    call    fat_range_seek
    test    rax, rax
    jz      .opened
    jmp     .close_error
.opened:
    mov     [rel user_read_size], r12
    mov     [rel user_read_offset], rbx
    mov     [rel user_read_fat], r13
    mov     [rel user_read_volume], rbp
    mov     rdx, rbp
    mov     rcx, [rel user_read_object]
    mov     r8, r12
    mov     eax, USER_FILE_HANDLE
    jmp     .done
.past_eof:
    mov     rdi, r13
    call    fat_range_close
    mov     rax, USER_OFFSET_ERROR
    jmp     .done
.close_error:
    mov     r12, rax
    mov     rdi, r13
    call    fat_range_close
    mov     rax, r12
.lookup_error:
    lea     rdx, [rel file_missing]
    cmp     rax, rdx
    je      .missing_file
    lea     rdx, [rel missing_entry]
    cmp     rax, rdx
    jne     .error
.missing_file:
    mov     r8, -3
    jmp     .diagnostic
.error:
    mov     r8, -1
.diagnostic:
    mov     rdx, rax
    mov     rax, -1
.done:
    add     rsp, 8
    pop     r13
    pop     r12
    pop     rbx
    pop     rbp
    ret
.busy:
    mov     r8, -1
    lea     rdx, [rel reader_busy]
    mov     rax, -1
    ret

; Consume the open file at offset zero. rdi = this stage's PAGE_SIZE buffer.
; Return image/length in rax/rdx, or zero/diagnostic. RAM images are in place.
vfs_program_image:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rdi
    mov     r12, [rel user_read_size]
    lea     rax, [r12 - 1]
    cmp     rax, USER_TUI_MAX - 1
    ja      .bad_size
    cmp     qword [rel user_read_volume], RAM_MOUNT
    je      .ram
    ; Only stage the first page. The foreground loader streams the rest
    ; directly into its allocated image pages after dispatch is resolved.
    mov     esi, PAGE_SIZE
    cmp     r12, rsi
    cmovb   rsi, r12
    mov     [rsp], rsi
    call    user_file_read
    cmp     rax, [rsp]
    je      .validate
    lea     r12, [rel program_read_error]
    jmp     .error
.ram:
    mov     rbx, [rel user_read_ram]
.validate:
    cmp     r12, 8
    jne     .size
    mov     rax, USER_TUI_MAGIC
    cmp     [rbx], rax
    je      .bad_size
.size:
    cmp     r12, PAGE_SIZE
    jbe     .close
    mov     rax, USER_TUI_MAGIC
    cmp     [rbx], rax
    je      .close
.bad_size:
    lea     r12, [rel program_size_error]
.error:
    xor     ebx, ebx
.close:
    call    user_file_close
    ; Ctrl+C may have arrived while the last disk request was in flight.
    call    console_cancel_check
    test    rax, rax
    jz      .return
    mov     r12, rax
    xor     ebx, ebx
.return:
    mov     rax, rbx
    mov     rdx, r12
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; rdi = kernel output buffer, esi = count. User syscalls cap this at USER_READ_MAX.
; Return bytes read or a negative error. An I/O error discards the cursor.
user_file_read:
    mov     rax, [rel user_read_volume]
    test    rax, rax
    je      .closed
    cmp     rax, RAM_MOUNT
    je      .simple
    cmp     byte [rax + mount_volume.type], FS_EXT2
    je      .simple
    mov     rdx, [rel user_read_fat]
    sub     rsp, 8
    call    user_fat_read
    add     rsp, 8
    test    rax, rax
    jns     .fat_done
    mov     qword [rel user_read_volume], 0
.fat_done:
    ret
.simple:
    push    rbx
    push    r14
    sub     rsp, 8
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
    pop     rbx
    ret
.closed:
    mov     rax, -1
    ret

; rdi = kernel buffer, esi = requested bytes, rdx = live user_fat_handle.
user_fat_read:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rdi
    mov     r15, rdx
    mov     r14, [r15 + user_fat_handle.offset]
    mov     rbx, [r15 + user_fat_handle.size]
    sub     rbx, r14
    mov     esi, esi
    cmp     rbx, rsi
    cmova   rbx, rsi
    test    rbx, rbx
    jz      .complete
    call    console_cancel_check
    test    rax, rax
    jnz     .error
    mov     r13d, ebx
.sector:
    cmp     byte [r15 + user_fat_handle.cached], 0
    jne     .cached
    lea     rdi, [r15 + user_fat_handle.sector]
    mov     rsi, r15
    call    fat_range_read
    test    rax, rax
    jnz     .error
.cached:
    mov     edx, r14d
    and     edx, BLOCK_SIZE - 1
    mov     ecx, BLOCK_SIZE
    sub     ecx, edx
    cmp     ecx, r13d
    cmova   ecx, r13d
    lea     rsi, [r15 + user_fat_handle.sector]
    add     rsi, rdx
    mov     rdi, r12
    add     r14, rcx
    sub     r13d, ecx
    rep     movsb
    mov     r12, rdi
    test    r14d, BLOCK_SIZE - 1
    setnz   byte [r15 + user_fat_handle.cached]
    test    r13d, r13d
    jnz     .sector
.complete:
    mov     [r15 + user_fat_handle.offset], r14
    mov     rax, rbx
    jmp     .done
.error:
    mov     rdi, r15
    call    fat_range_close
    mov     rax, -1
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret
; Release the synchronous reader after a scheduled OPEN. A FAT handle
; remains live in the job until CLOSE, an I/O error, or job teardown.
user_file_detach:
    mov     qword [rel user_read_volume], 0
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
    je      .done
    mov     rdi, [rel user_read_fat]
    jmp     fat_range_close
.done:
    ret

section .rodata
reader_busy:        db "File reader is busy.", 10, 0
program_read_error: db "Could not read the program.", 10, 0

section .bss
alignb 8
global user_read_volume
user_read_volume:     resq 1
user_read_object:     resq 1
user_read_offset:     resq 1
user_read_size:       resq 1
user_read_ram:        resq 1
user_read_fat:        resq 1
legacy_fat_handle:    resb user_fat_handle_size
