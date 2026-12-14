; Tiny C runs entirely in ring 3. Only this launcher and its filesystem
; and diagnostic requests run in the kernel.
extern vfs_transfer_begin, vfs_transfer_append, vfs_transfer_commit, vfs_transfer_abort

; eax = one if the compiler was invoked with an output argument.
tinyc_check_output:
    xor     eax, eax
    cmp     edi, 3
    jb      .done
    mov     rdx, [rsi + 8]
    cmp     word [rdx], '--'
    jne     .option
    cmp     byte [rdx + 2], 0
    jne     .option
    cmp     edi, 4
    jb      .done
    add     rsi, 8
.option:
    mov     rdx, [rsi + 16]
    cmp     word [rdx], '-o'
    jne     .done
    cmp     byte [rdx + 2], 0
    sete    al
.done:
    ret

; rbx = job, rdi/esi = path and size, rdx = job-owned first page.
tinyc_map_job:
    push    r12
    push    r13
    push    r14
    mov     r12, [rbx + job.root]
    add     r12, 3 * PAGE_SIZE
    mov     qword [r12], 0            ; No executable alias of the input.
    cmp     byte [rbx + job.tinyc_kind], TINYC_JOB_BYTECODE
    jne     .program
    mov     rcx, r12
    call    user_map_tinyc_payload
    test    rax, rax
    jnz     .done
.program:
    mov     r13d, USER_EXEC_SLOT
    lea     r14, [rel tinyc_image]
    lea     rax, [rel tinyc_image_end]
    sub     rax, r14
    mov     [rbx + job.process + sched_process.image_size], eax
    mov     r12d, eax
.copy_page:
    call    user_zero_page
    test    rax, rax
    jz      .oom
    mov     rdi, rax
    or      eax, 5
    mov     rdx, [rbx + job.root]
    mov     [rdx + 3 * PAGE_SIZE + r13 * 8], rax
    mov     ecx, PAGE_SIZE
    cmp     r12d, ecx
    cmovb   ecx, r12d
    sub     r12d, ecx
    mov     rsi, r14
    rep movsb
    mov     r14, rsi
    inc     r13d
    test    r12d, r12d
    jnz     .copy_page
    mov     r13d, TINYC_STACK_SLOT
    mov     r12d, TINYC_STACK_PAGES
    call    .writable
    test    rax, rax
    jnz     .done
    mov     r13d, TINYC_ARENA_SLOT
    mov     r12d, TINYC_ARENA_PAGES
    call    .writable
.done:
    pop     r14
    pop     r13
    pop     r12
    ret
.writable:
    call    user_zero_page
    test    rax, rax
    jz      .oom
    or      eax, 7
    bts     rax, 63
    mov     rdx, [rbx + job.root]
    mov     [rdx + 3 * PAGE_SIZE + r13 * 8], rax
    inc     r13d
    dec     r12d
    jnz     .writable
    xor     eax, eax
    ret
.oom:
    lea     rax, [rel oom_text]
    ret

; rdi = inactive page table. Free only allocated pages and leave the
; payload's first page to the existing owner in job.pages. The range
; contains only this job's executable, payload, stack, arena and guard slots.
tinyc_unmap_job:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, rdi
    mov     qword [rbx + TINYC_PAYLOAD_SLOT * 8], 0
    mov     r12d, USER_EXEC_SLOT
.next:
    mov     edi, [rbx + r12 * 8]
    and     edi, -PAGE_SIZE
    mov     qword [rbx + r12 * 8], 0
    jz      .advance
    call    page_free
.advance:
    inc     r12d
    cmp     r12d, TINYC_ARENA_SLOT + TINYC_ARENA_PAGES
    jb      .next
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; The scheduled user frame carries path/length and payload/length.
; Only the foreground compiler may issue this synchronous VFS operation.
tinyc_publish:
    cmp     byte [rbx + job.tinyc_output], 1
    jne     .invalid
    cmp     byte [rbx + job.foreground], 1
    jne     .invalid
    cmp     byte [rbx + job.pipeline], 0
    jne     .invalid
    cmp     byte [rbx + sched_process.redirected], 0
    jne     .invalid
    cmp     byte [rbx + job.file_path], 0
    jne     .invalid
    cmp     qword [rbx + job.tinyc_source_volume], 0
    je      .invalid
    mov     r14, [r12 + SF_RDX]
    mov     r15, [r12 + SF_RCX]
    test    r14d, 511
    jnz     .invalid
    mov     rax, TINYC_ARENA_BASE
    mov     rcx, r14
    sub     rcx, rax
    cmp     rcx, TINYC_ARENA_PAGES * PAGE_SIZE
    jae     .invalid
    cmp     r15, TINYC_HEADER
    jbe     .invalid
    cmp     r15, TINYC_MAX_IMAGE
    ja      .invalid
    add     rcx, r15
    cmp     rcx, TINYC_ARENA_PAGES * PAGE_SIZE
    ja      .invalid
    call    jobs_operand_path
    jc      .invalid

    ; Resolve the target against the same snapshot used for source reads.
    ; Existing aliases compare the VFS identity, including on FAT and ext2.
    push    rdi
    xor     esi, esi
    call    user_file_open_at
    cmp     rax, USER_FILE_HANDLE
    jne     .target
    cmp     rdx, [rbx + job.tinyc_source_volume]
    jne     .different
    cmp     rcx, [rbx + job.tinyc_source_object]
    jne     .different
    call    user_file_close
    pop     rdi
    mov     rax, -4
    ret
.different:
    call    user_file_close
.target:
    pop     rdi
    call    vfs_transfer_begin
    test    rax, rax
    jnz     .invalid
    cmp     r15, rdx
    ja      .abort
    push    r15                       ; Total size for commit.
.stage:
    call    console_cancel_check
    test    rax, rax
    jnz     .abort_staging
    mov     eax, r14d
    shr     eax, PAGE_SHIFT
    mov     rdx, [rbx + job.root]
    mov     edi, [rdx + 3 * PAGE_SIZE + rax * 8]
    and     edi, -PAGE_SIZE
    jz      .abort_staging
    mov     eax, r14d
    and     eax, PAGE_SIZE - 1
    add     rdi, rax
    mov     esi, 512
    cmp     rsi, r15
    cmova   rsi, r15
    add     r14, rsi
    sub     r15, rsi
    call    vfs_transfer_append
    test    rax, rax
    jnz     .abort_staging
    test    r15, r15
    jnz     .stage
    test    dword [rsp], 511
    jnz     .commit
    ; A short sector terminates the stream. Exact-sector files still
    ; need the terminator so ext2 can flush a partial filesystem block.
    xor     esi, esi
    call    vfs_transfer_append
    test    rax, rax
    jnz     .abort_staging
.commit:
    pop     rdx
    lea     rsi, [rel console_cancel_check]
    call    vfs_transfer_commit
    test    rax, rax
    jnz     .abort
    call    vfs_transfer_abort        ; Drop ownership after publication.
    xor     eax, eax
    ret
.abort_staging:
    pop     rdx
.abort:
    call    vfs_transfer_abort
.invalid:
    mov     rax, -1
    ret

; One diagnostic per invocation, separate from the job stdout buffer.
tinyc_save_diagnostic:
    cmp     byte [rbx + job.tinyc_kind], 0
    je      .invalid
    mov     rsi, [r12 + SF_RSI]
    cmp     rsi, TINYC_DIAG_MAX
    ja      .invalid
    mov     rdx, [r12 + SF_RDI]
    call    job_buffer.writable
    test    rax, rax
    jz      .invalid
    mov     rcx, rsi
    mov     rsi, rax
    lea     rdi, [rbx + job.tinyc_diagnostic]
    rep movsb
    mov     word [rdi], 10
    xor     eax, eax
    ret
.invalid:
    mov     rax, -1
    ret

section .rodata
tinyc_output_mode: db "Tiny C: -o requires a foreground command without a pipe or redirection.", 10, 0
