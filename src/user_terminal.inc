%define TUI_IMAGE_SLOT ((USER_TUI_BASE - USER_IMAGE_BASE) / PAGE_SIZE)
%define USER_RO (PTE_PRESENT | PTE_USER)
%define USER_RW (USER_RO | PTE_WRITE)

; Foreground terminal ABI. Only the BSP enters this address space.
section .bss
terminal_app: resb 1
alignb 8
terminal_pages: resq 1
; Four directories cover the physical allocator's entire 32-bit range.
alignb PAGE_SIZE
terminal_dirs: resb 4 * PAGE_SIZE

section .text
extern terminal_key, terminal_cursor, terminal_close, user_read_volume
extern ext_readonly_error, fat_readonly, vfs_transfer_no_space
extern vfs_transfer_begin, vfs_transfer_append, vfs_transfer_commit, vfs_transfer_abort

terminal_zero_page:
    call    page_alloc
    test    rax, rax
    jz      .done
    mov     rdi, rax
    push    rax
    xor     eax, eax
    mov     ecx, PAGE_SIZE / 8
    rep stosq
    pop     rax
.done:
    ret

; Map the executable read-only. Slot 16 aliases the first ordinary image page.
terminal_map_image:
    push    rbx
    mov     ebx, TUI_IMAGE_SLOT
    lea     rax, [r14 + USER_RO]
    lea     r9, [rel user_pt]
    mov     [r9 + rbx*8], rax
    cmp     r13, PAGE_SIZE
    jbe     .done
    mov     rdi, [rel main_stage + launch_stage.argv]
    mov     esi, PAGE_SIZE
    call    user_file_open_at
    test    rax, rax
    js      .read_failed
    cmp     r8, r13
    jne     .read_failed
.next:
    call    terminal_zero_page
    test    rax, rax
    jz      .failed
    inc     ebx
    lea     r9, [rel user_pt]
    lea     rcx, [rax + USER_RO]
    mov     [r9 + rbx*8], rcx
    mov     rdi, rax
    mov     esi, ebx
    sub     esi, TUI_IMAGE_SLOT
    shl     esi, PAGE_SHIFT
    neg     rsi
    add     rsi, r13
    mov     eax, PAGE_SIZE
    cmp     rsi, rax
    cmova   rsi, rax
    push    rsi
    call    user_file_read
    pop     rcx
    cmp     rax, rcx
    jne     .read_failed
    lea     eax, [rbx-TUI_IMAGE_SLOT+1]
    shl     eax, PAGE_SHIFT
    cmp     rax, r13
    jb      .next
    call    user_file_close
.done:
    lea     rax, [rel terminal_dirs + USER_RW]
    lea     rdi, [rel user_pdpt + 8]
    mov     ecx, 4
.dirs:
    stosq
    add     rax, PAGE_SIZE
    loop    .dirs
    xor     eax, eax
    pop     rbx
    ret
.read_failed:
    call    user_file_close
    mov     eax, -2
    pop     rbx
    ret
.failed:
    call    user_file_close
    mov     eax, -1
    pop     rbx
    ret

; Allocate sequential virtual heap pages. Allocate a page table on demand.
terminal_grow:
    push    rbx
    push    r12
    mov     rbx, [rel terminal_pages]
    mov     rax, rbx
    shr     rax, 9
    cmp     eax, 4 * 512
    jae     .failed
    lea     r12, [rel terminal_dirs]
    lea     r12, [r12 + rax*8]
    mov     eax, [r12]
    test    eax, eax
    jnz     .table
    call    terminal_zero_page
    test    rax, rax
    jz      .failed
    or      al, USER_RW
    mov     [r12], rax
.table:
    and     eax, -PAGE_SIZE
    mov     r12, rax
    mov     eax, ebx
    and     eax, 511
    lea     r12, [r12 + rax*8]
    call    terminal_zero_page
    test    rax, rax
    jz      .failed
    or      al, USER_RW
    bts     rax, 63
    mov     [r12], rax
    mov     rax, USER_HEAP_BASE
    shl     rbx, 12
    add     rax, rbx
    invlpg  [rax]
    inc     qword [rel terminal_pages]
    jmp     .done
.failed:
    mov     rax, -1
.done:
    pop     r12
    pop     rbx
    ret

terminal_release:
    cmp     byte [rel terminal_app], 0
    je      .return
    push    rbx
    push    r12
    push    r13
    lea     r12, [rel user_pt + TUI_IMAGE_SLOT*8]
    mov     qword [r12], 0
    mov     ebx, 1
.image:
    mov     edi, [r12 + rbx*8]
    and     edi, -PAGE_SIZE
    jz      .heap
    mov     qword [r12 + rbx*8], 0
    call    page_free
    inc     ebx
    cmp     ebx, USER_TUI_MAX / PAGE_SIZE
    jb      .image
.heap:
    lea     r12, [rel terminal_dirs]
    lea     r13, [rel terminal_dirs + 4*PAGE_SIZE]
.next_table:
    mov     ebx, [r12]
    and     ebx, -PAGE_SIZE
    jz      .close
    mov     qword [r12], 0
    push    rbx
    xor     ecx, ecx
.next_page:
    mov     edi, [rbx + rcx*8]
    and     edi, -PAGE_SIZE
    jz      .free_table
    push    rcx
    call    page_free
    pop     rcx
    inc     ecx
    cmp     ecx, 512
    jb      .next_page
.free_table:
    pop     rdi
    call    page_free
    add     r12, 8
    cmp     r12, r13
    jb      .next_table
.close:
    lea     rdi, [rel user_pdpt + 8]
    xor     eax, eax
    mov     ecx, 4
    rep stosq
    call    terminal_close
    mov     qword [rel terminal_pages], 0
    mov     byte [rel terminal_app], 0
    pop     r13
    pop     r12
    pop     rbx
.return:
    ret

; A translated scalar I/O buffer must lie in one mapped page.
terminal_buffer:
    mov     rcx, USER_TUI_BASE
    cmp     rdi, rcx
    jb      user_legacy_buffer
    mov     rax, USER_HEAP_BASE
    cmp     rdi, rax
    jae     .heap
    test    r8d, r8d
    jnz     .bad
    mov     rax, rdi
    sub     rax, rcx
    cmp     rax, USER_TUI_MAX
    jae     .bad
    shr     eax, 12
    lea     rcx, [rel user_pt + TUI_IMAGE_SLOT*8]
    jmp     .page
.heap:
    neg     rax
    add     rax, rdi
    shr     rax, 12
    cmp     rax, [rel terminal_pages]
    jae     .bad
    mov     rcx, rax
    shr     rcx, 9
    lea     r8, [rel terminal_dirs]
    mov     ecx, [r8 + rcx*8]
    and     ecx, -PAGE_SIZE
    and     eax, 511
.page:
    mov     ecx, [rcx + rax*8]
    and     ecx, -PAGE_SIZE
    jz      .bad
    mov     eax, edi
    and     eax, PAGE_SIZE - 1
    mov     r8d, PAGE_SIZE
    sub     r8, rax
    cmp     rsi, r8
    ja      .bad
    add     rax, rcx
    ret
.bad:
    xor     eax, eax
    ret

; A synchronous replacement consumes a contiguous, validated heap range.
; No transfer state escapes the syscall, even when staging fails.
terminal_replace:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdx
    mov     r13, rcx
    cmp     qword [rel user_read_volume], 0
    jne     .bad
    test    rsi, rsi
    jz      .bad
    cmp     rsi, LINE_BUF_SIZE - 1
    ja      .bad
    xor     r8d, r8d
    call    user_buffer
    test    rax, rax
    jz      .bad
    mov     rcx, rsi
    mov     rsi, rax
    lea     rdi, [rel user_path]
.name:
    lodsb
    test    al, al
    jz      .bad
    stosb
    loop    .name
    mov     byte [rdi], 0
    mov     rax, USER_HEAP_BASE
    mov     rcx, r12
    sub     rcx, rax
    jb      .bad
    add     rcx, r13
    jc      .bad
    mov     rax, [rel terminal_pages]
    shl     rax, 12
    cmp     rcx, rax
    ja      .bad
    lea     rdi, [rel user_path]
    call    vfs_transfer_begin
    test    rax, rax
    jz      .opened
    lea     rdx, [rel ext_readonly_error]
    cmp     rax, rdx
    je      .readonly
    lea     rdx, [rel fat_readonly]
    cmp     rax, rdx
    je      .readonly
    call    vfs_transfer_no_space
    test    eax, eax
    jz      .bad
    jmp     .full
.readonly:
    mov     rax, -2
    jmp     .done
.opened:
    mov     rbx, r13
    cmp     rbx, rdx
    ja      .capacity
.stage:
    test    rbx, rbx
    jz      .publish
    call    console_cancel_check
    test    rax, rax
    jnz     .abort
    mov     esi, 512
    cmp     rsi, rbx
    cmova   rsi, rbx
    sub     rbx, rsi
    mov     rdi, r12
    add     r12, rsi
    call    vfs_transfer_append
    test    rax, rax
    jz      .stage
.stage_error:
    call    vfs_transfer_no_space
    test    eax, eax
    jz      .abort
.capacity:
    call    vfs_transfer_abort
.full:
    mov     rax, -3
    jmp     .done
.abort:
    call    vfs_transfer_abort
.bad:
    mov     rax, -1
    jmp     .done
.publish:
    ; The streaming writer flushes a final partial ext2 block on a short
    ; sector, including the zero-byte terminator of an exact-sector file.
    test    r13d, 511
    jnz     .commit
    mov     rdi, r12
    xor     esi, esi
    call    vfs_transfer_append
    test    rax, rax
    jnz     .stage_error
.commit:
    mov     edx, r13d
    lea     rsi, [rel console_cancel_check]
    call    vfs_transfer_commit
    test    rax, rax
    jnz     .stage_error
    call    vfs_transfer_abort
    test    rax, rax
    jnz     .bad
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; The app supplies an ASCII cell projection for the local console and UTF-8
; for serial. Both input ranges must fit in the process's mapped pages.
extern terminal_draw_row
terminal_row:
    push    r12
    push    r13
    push    r14
    mov     r12, rdx
    mov     r13, rcx
    cmp     r13, 23
    ja      .bad
    xor     r8d, r8d
    call    user_buffer
    test    rax, rax
    jz      .bad
    mov     r14, rax
    push    rsi
    mov     rdi, r12
    mov     esi, 78
    xor     r8d, r8d
    call    user_buffer
    pop     rsi
    test    rax, rax
    jz      .bad
    mov     rdx, rax
    mov     rdi, r14
    mov     ecx, r13d
    call    terminal_draw_row
    jmp     .done
.bad:
    mov     rax, -1
.done:
    pop     r14
    pop     r13
    pop     r12
    ret

section .rodata
terminal_image_error: db "Could not read foreground application.", 10, 0

; Give background jobs the same BSP service they get at the shell prompt.
; Service unrelated job I/O in the kernel address space. A live reader owns scratch
; state until it closes; only advance CPU work in that case.
section .text
extern jobs_checkpoint, jobs_cpu_checkpoint, jobs_drain_io
terminal_idle:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .done
    lea     rax, [rel pml4_table]
    mov     cr3, rax
    cmp     qword [rel user_read_volume], 0
    jne     .cpu
    call    jobs_checkpoint
    call    jobs_drain_io
    jmp     .restore
.cpu:
    call    jobs_cpu_checkpoint
.restore:
    lea     rax, [rel user_pml4]
    mov     cr3, rax
.done:
    ret
