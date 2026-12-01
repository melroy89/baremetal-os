; A BSP filesystem request owns the device and VFS scratch state across
; yields. The shell stack can run users and job-control commands meanwhile.
%define IO_SLICE_NS 1000000
%define IO_STACK_BYTES (16 * 1024)

section .text
global jobs_io_active, jobs_io_running
global jobs_disk_poll, jobs_disk_poll_at, jobs_disk_cancelled, jobs_drain_io
global jobs_disk_wait
global jobs_network_checkpoint
global jobs_drain_io_interruptible

jobs_io_step:
    cmp     byte [rel jobs_io_active], 0
    jne     .switch
    sub     rsp, 8
    call    scheduler_io_pending
    add     rsp, 8
    test    eax, eax
    jz      .done
.switch:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     [rel io_host_rsp], rsp
    call    console_cancel_suspend
    mov     [rel io_host_cancel], al
    call    timer_ns
    add     rax, IO_SLICE_NS
    mov     [rel io_slice_end], rax
    mov     byte [rel jobs_io_running], 1
    mov     rax, [rel io_worker_rsp]
    test    rax, rax
    jz      .start
    mov     rsp, rax
    jmp     io_worker_resume
.start:
    mov     byte [rel jobs_io_active], 1
    lea     rsp, [rel io_stack_top]
    call    scheduler_service_io
    mov     qword [rel io_thread], 0
    mov     qword [rel io_worker_rsp], 0
    mov     byte [rel jobs_io_active], 0
    jmp     io_return_to_host
.done:
    ret

; The editor and foreground wait share cancellation state on the BSP.
; Only a request from the current foreground job may observe its Ctrl+C.
io_job_console:
    xor     edi, edi
    mov     rax, [rel io_thread]
    mov     rax, [rax + sched_thread.process]
    cmp     byte [rax + job.foreground], 0
    jne     .foreground
    cmp     byte [rax + job.pipeline], 0
    je      .restore
.foreground:
    movzx   edi, byte [rel io_host_cancel]
.restore:
    jmp     console_cancel_restore

io_return_to_host:
    mov     byte [rel jobs_io_running], 0
    mov     rsp, [rel io_host_rsp]
    movzx   edi, byte [rel io_host_cancel]
    call    console_cancel_restore
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; Called before issuing a new operation or while waiting for completion.
; Keep the current operation alive across the return to the shell.
; rax is the current monotonic time, preserved on return.
jobs_disk_poll_at:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .done
    cmp     rax, [rel io_slice_end]
    jb      .done
    cmp     byte [rel jobs_io_running], 0
    jne     jobs_disk_wait
    jmp     cpu_checkpoint_at
.done:
    ret

; Raw RX owns its device state and may dispatch users between polls.
jobs_network_checkpoint:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .done
    cmp     rax, [rel io_slice_end]
    jb      .done
    jmp     cpu_checkpoint_at
.done:
    ret

cpu_checkpoint_at:
    ; A synchronous shell command can also give the BSP to ready users.
    push    rax
    add     rax, IO_SLICE_NS
    mov     [rel io_slice_end], rax
    call    jobs_cpu_checkpoint
    pop     rax
    ret

; An armed device can wake the BSP through the shell's idle path.
jobs_disk_wait:
    push    rax
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    call    console_cancel_suspend
    mov     [rel io_worker_cancel], al
    mov     [rel io_worker_rsp], rsp
    jmp     io_return_to_host

io_worker_resume:
    cmp     byte [rel io_worker_cancel], CANCEL_DEFERRED
    jne     .job_console
    mov     edi, CANCEL_DEFERRED
    call    console_cancel_restore
    jmp     .resume
.job_console:
    call    io_job_console
.resume:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    pop     rax
    ret

; Fast paths that have no timestamp. Preserve the sector or cluster in rdi.
jobs_disk_poll:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .done
    push    rdi
    call    timer_ns
    call    jobs_disk_poll_at
    pop     rdi
.done:
    ret

; Only rax and flags change. The claimed request pins the thread.
jobs_disk_cancelled:
    mov     rax, [rel io_thread]
    test    rax, rax
    jz      .done
    movzx   eax, byte [rax + sched_thread.cancelled]
.done:
    ret

; Serialize commands that can reuse the filesystem or disk scratch state.
jobs_drain_io:
    xor     eax, eax
    jmp     drain_io

; Return the pending Ctrl+C as an error while leaving the request pinned.
jobs_drain_io_interruptible:
    mov     eax, 1
drain_io:
    push    rbx
    mov     ebx, eax
.next:
    test    ebx, ebx
    jz      .active
    call    console_cancel_check
    test    rax, rax
    jnz     .restore
.active:
    cmp     byte [rel jobs_io_active], 0
    je      .done
    call    jobs_cpu_checkpoint
    call    jobs_io_step
    cmp     byte [rel jobs_io_active], 0
    je      .next
    call    scheduler_bsp_idle_no_io
    jmp     .next
.done:
    xor     eax, eax
.restore:
    pop     rbx
    ret

section .bss
alignb 16
io_stack:       resb IO_STACK_BYTES
io_stack_top:
io_host_rsp:    resq 1
io_worker_rsp:  resq 1
io_thread:      resq 1
io_slice_end:   resq 1
io_host_cancel: resb 1
io_worker_cancel: resb 1
jobs_io_active: resb 1
jobs_io_running: resb 1
