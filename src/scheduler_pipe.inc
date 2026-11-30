; Anonymous foreground pipe. All entry points hold the scheduler lock.
; A blocked thread's .next links its endpoint queue until it is made ready.

; rdi = calling thread, already tagged with the requested wait kind.
pipe_call_locked:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     rax, [rbx + sched_thread.process]
    mov     r12, [rax + sched_process.pipe]
    mov     r13, [rbx + sched_thread.saved_rsp]
    xor     eax, eax
    cmp     qword [r13 + SF_RSI], 0
    je      .done
    test    r12, r12
    jz      .invalid
    call    pipe_wait_head
    ; A consumer owns stdin and a producer owns stdout.
    cmp     byte [rbx + sched_thread.wait_kind], SCHED_WAIT_PIPE_WRITE
    je      .owner
    cmp     [r12 + sched_pipe.reader], rdx
    jne     .invalid
.owner:
    xor     esi, esi                   ; Do not bypass older parked requests.
    call    pipe_transfer
    cmp     rax, SCHED_PIPE_PENDING
    je      .park
    mov     rcx, [r12 + sched_pipe.read_wait]
    or      rcx, [r12 + sched_pipe.write_wait]
    jz      .done
    push    rax
    sub     rsp, 8
    call    pipe_service
    add     rsp, 8
    pop     rax
    jmp     .done
.park:
    mov     rdi, rbx
    call    pipe_wait_head
.tail:
    mov     rax, [rcx]
    test    rax, rax
    jz      .link
    lea     rcx, [rax + sched_thread.next]
    jmp     .tail
.link:
    mov     qword [rbx + sched_thread.next], 0
    mov     [rcx], rbx
    mov     rax, SCHED_PIPE_PENDING
    jmp     .done
.invalid:
    mov     rax, -1
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; rdi = thread, r12 = pipe. Return endpoint wait head address and process.
pipe_wait_head:
    lea     rcx, [r12 + sched_pipe.read_wait]
    cmp     byte [rdi + sched_thread.wait_kind], SCHED_WAIT_PIPE_WRITE
    jne     .reader
    lea     rcx, [r12 + sched_pipe.write_wait]
.reader:
    mov     rdx, [rdi + sched_thread.process]
    ret

; rdi = thread being cancelled. Preserve the cancellation scan's registers.
pipe_unlink_locked:
    push    rcx
    push    rdx
    push    r12
    mov     rax, [rdi + sched_thread.process]
    mov     r12, [rax + sched_process.pipe]
    call    pipe_wait_head
.find:
    mov     rax, [rcx]
    test    rax, rax
    jz      .done
    cmp     rax, rdi
    je      .unlink
    lea     rcx, [rax + sched_thread.next]
    jmp     .find
.unlink:
    mov     rax, [rdi + sched_thread.next]
    mov     [rcx], rax
    ; Removing a writer at the head can make a smaller successor eligible
    ; without another read. Service it before leaving the queue lock.
    push    rdi
    push    rsi
    push    r8
    push    r9
    push    r10
    push    r11
    call    pipe_service
    pop     r11
    pop     r10
    pop     r9
    pop     r8
    pop     rsi
    pop     rdi
.done:
    mov     byte [rdi + sched_thread.wait_kind], 0
    mov     qword [rdi + sched_thread.next], 0
    pop     r12
    pop     rdx
    pop     rcx
    ret

; rdi = process whose final thread has retired.
pipe_close_locked:
    push    r12
    mov     r12, [rdi + sched_process.pipe]
    cmp     byte [rdi + sched_process.pipe_writer], 0
    jne     .writer
    mov     qword [r12 + sched_pipe.reader], 0
    jmp     .service
.writer:
    mov     qword [r12 + sched_pipe.writer], 0
.service:
    call    pipe_service
    pop     r12
    ret

; Try both queue heads until neither can progress. Each success removes
; one waiter, so this loop is bounded by the number of parked threads.
pipe_service:
    push    rbx
    push    r13
    push    r14
.next:
    xor     r14d, r14d
    lea     r13, [r12 + sched_pipe.read_wait]
    call    pipe_service_head
    lea     r13, [r12 + sched_pipe.write_wait]
    call    pipe_service_head
    test    r14d, r14d
    jnz     .next
    pop     r14
    pop     r13
    pop     rbx
    ret

pipe_service_head:
    mov     rbx, [r13]
    test    rbx, rbx
    jz      .done
    sub     rsp, 8
    mov     rdi, rbx
    mov     esi, 1
    call    pipe_transfer
    add     rsp, 8
    cmp     rax, SCHED_PIPE_PENDING
    je      .done
    mov     rcx, [rbx + sched_thread.next]
    mov     [r13], rcx
    mov     rcx, [rbx + sched_thread.saved_rsp]
    mov     [rcx + SF_RAX], rax
    mov     byte [rbx + sched_thread.wait_kind], 0
    mov     rdi, rbx
    mov     r14d, 1
    jmp     enqueue
.done:
    ret

; rdi = thread, r12 = pipe, esi = 1 to service the current queue head.
; Return count, error, or SCHED_PIPE_PENDING. Validate before parking.
pipe_transfer:
    push    rbx
    push    r13
    push    r14
    mov     r13d, esi
    mov     r14, [rdi + sched_thread.saved_rsp]
    mov     rdx, [r14 + SF_RDI]
    mov     rsi, [r14 + SF_RSI]
    cmp     byte [rdi + sched_thread.wait_kind], SCHED_WAIT_PIPE_WRITE
    je      .write
    cmp     rsi, USER_READ_MAX
    ja      .invalid
    mov     rax, rdx
    sub     rax, [rdi + sched_thread.stack_base]
    mov     ecx, PAGE_SIZE
    sub     rcx, rax
    jc      .invalid
    cmp     rsi, rcx
    ja      .invalid
    add     rax, [rdi + sched_thread.user_page]
    mov     rdi, rax
    mov     edx, [r12 + sched_pipe.used]
    test    edx, edx
    jnz     .read_data
    cmp     qword [r12 + sched_pipe.writer], 0
    jne     .pending
    xor     eax, eax
    jmp     .done
.read_data:
    test    r13d, r13d
    jnz     .read_count
    cmp     qword [r12 + sched_pipe.read_wait], 0
    jne     .pending
.read_count:
    cmp     edx, esi
    cmova   edx, esi
    mov     ecx, [r12 + sched_pipe.read_pos]
    sub     [r12 + sched_pipe.used], edx
    lea     eax, [rcx + rdx]
    and     eax, PAGE_SIZE - 1
    mov     [r12 + sched_pipe.read_pos], eax
    mov     rsi, [r12 + sched_pipe.data]
    add     rsi, rcx
    jmp     .copy
.write:
    cmp     rsi, PAGE_SIZE
    ja      .invalid
    mov     rbx, [rdi + sched_thread.process]
    call    job_buffer
    test    rax, rax
    jz      .invalid
    cmp     qword [r12 + sched_pipe.reader], 0
    je      .invalid
    mov     edx, esi
    mov     esi, [r12 + sched_pipe.used]
    mov     ecx, PAGE_SIZE
    sub     ecx, esi
    cmp     edx, ecx
    ja      .pending
    test    r13d, r13d
    jnz     .write_data
    cmp     qword [r12 + sched_pipe.write_wait], 0
    jne     .pending
.write_data:
    mov     ecx, [r12 + sched_pipe.read_pos]
    add     ecx, esi
    and     ecx, PAGE_SIZE - 1
    add     [r12 + sched_pipe.used], edx
    mov     rdi, [r12 + sched_pipe.data]
    add     rdi, rcx
    mov     rsi, rax
.copy:
    ; Length of the contiguous portion before wrapping the ring.
    mov     eax, PAGE_SIZE
    sub     eax, ecx
    mov     ecx, edx
    cmp     ecx, eax
    cmova   ecx, eax
    mov     r8d, edx
    sub     r8d, ecx
    rep     movsb
    test    r8d, r8d
    jz      .copied
    mov     rax, [r12 + sched_pipe.data]
    ; The ring-side cursor is now at its end. The user span cannot alias it.
    lea     r9, [rax + PAGE_SIZE]
    cmp     rsi, r9
    cmove   rsi, rax
    cmp     rdi, r9
    cmove   rdi, rax
    mov     ecx, r8d
    rep     movsb
.copied:
    mov     eax, edx
    jmp     .done
.pending:
    mov     rax, SCHED_PIPE_PENDING
    jmp     .done
.invalid:
    mov     rax, -1
.done:
    pop     r14
    pop     r13
    pop     rbx
    ret
