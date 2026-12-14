; BSP job control and bounded console buffers for scheduled user programs.
bits 64
default rel

%include "os_constants.inc"
%include "user_abi.inc"
%include "tinyc_abi.inc"
%include "scheduler.inc"
%include "fat32_cursor.inc"
%ifdef TEST_IO_CANCEL
%include "io_cancel.inc"
%endif

%define JOB_LIMIT            8
%define JOB_STACK_BYTES      (2 * PAGE_SIZE)
%define JOB_PAGE_COUNT       (2 + SCHED_JOB_THREADS)
%define JOB_ROOT_BYTES       (4 * PAGE_SIZE)
%define JOB_OUTPUT_BYTES     4096
%define JOB_FRAME_BYTES      (USER_FRAME_WIDTH_MAX * USER_FRAME_HEIGHT_MAX)

struc job
    .process:   resb sched_process_size
    .id:        resq 1
    .root:      resq 1
    .pages:     resq JOB_PAGE_COUNT      ; Image, work page, and guarded stacks.
    .tinyc_kind: resb 1
    .tinyc_output: resb 1
    alignb 8
    .tinyc_source_volume: resq 1
    .tinyc_source_object: resq 1
    .tinyc_diagnostic: resb TINYC_DIAG_MAX + 2
    alignb 8
    .file_offset: resq 1
    .file_size: resq 1
    .file_volume: resq 1
    .file_object: resq 1
    .output_error: resq 1
    .cwd_volume: resq 1
    .cwd_cluster: resd 1
    .fat_handle: resb user_fat_handle_size
    .output_len: resd 1
    .frame_shape: resd 1
    .foreground: resb 1
    .pipeline:   resb 1
    .name:      resb LINE_BUF_SIZE
    .cwd:       resb LINE_BUF_SIZE
    .file_path: resb LINE_BUF_SIZE
    .output:    resb JOB_OUTPUT_BYTES
    .frame:     resb JOB_FRAME_BYTES
    alignb 8
endstruc

extern scheduler_runtime_init, scheduler_runtime_step, scheduler_runtime_active
extern scheduler_bsp_idle, scheduler_bsp_idle_no_io
extern scheduler_bsp_service
extern scheduler_submit, scheduler_submit_pair, scheduler_cancel_process, scheduler_cancel_pair, scheduler_init_frame
extern scheduler_service_io, scheduler_io_pending
extern timer_ns
extern scheduler_refill_output_locked
extern scheduler_lock, scheduler_unlock
extern scheduler_parallelism
extern user_cpu_prepare, user_address_space_init, user_stack_args
extern user_image_info, user_map_image, user_unmap_image, user_map_tinyc_payload
extern tinyc_image, tinyc_image_end, user_stack_args_at, user_zero_page
extern user_file_open_at, user_file_read, user_file_close, user_file_absolute_path
extern user_file_open_with_cursor, user_file_detach, user_fat_read, fat_range_close
extern user_file_cwd, user_file_check_cwd
extern redirect_target, redirect_append, vfs_output_open, vfs_output_write, interrupted_text
extern page_alloc, page_free
extern console_write, console_write_cstr, write_u64, console_putc
extern console_cancel_begin, console_cancel_check, console_present_text, interrupted_line
extern console_cancel_suspend, console_cancel_restore
extern acpi_power_poll, ip_checkpoint_at, net_irq_rearm, ip_checkpoint_interval
global jobs_launch, jobs_launch_pipe, job_buffer, jobs_checkpoint, jobs_syscall, jobs_roots, jobs_roots_end
global command_jobs, command_fg, command_kill
global jobs_file_request, jobs_write_locked, jobs_invalidate_file
global jobs_invalidate_dir
global jobs_worker_stack
global jobs_cpu_checkpoint, jobs_pipe_read_buffer
global jobs_shutdown
global jobs_cancelled_copybacks

section .text

; rdi = image, rsi = size, edx = argc, rcx = name, r8d = background, r9 = argv.
jobs_launch:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     r12d, r8d
    call    prepare_job
    test    rax, rax
    jz      .done
    mov     rbx, rax
    cmp     byte [rbx + job.tinyc_output], 0
    je      .output
    test    r12d, r12d
    jnz     .tinyc_mode
    cmp     qword [rel redirect_target], 0
    je      .output
.tinyc_mode:
    lea     rdi, [rel tinyc_output_mode]
    call    console_write_cstr
    mov     rdi, rbx
    call    discard_prepared_job
    jmp     .done
.output:
    mov     rdi, rbx
    call    prepare_output
    test    rax, rax
    jz      .start
    mov     rdi, rbx
    call    discard_prepared_job
    jmp     .done
.start:
    call    jobs_start_scheduler
    mov     rdi, rbx
    call    assign_job_id
    mov     rdi, [rbx + job.process + sched_process.threads]
    call    scheduler_submit
    test    r12d, r12d
    jz      .foreground
    lea     rdi, [rel started_text]
    call    console_write_cstr
    mov     rdi, rbx
    call    show_job
    jmp     .done
.foreground:
    mov     rdi, rbx
    xor     esi, esi
    call    foreground_job
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; rdi/rsi = left/right launch descriptors (image, size, argc, argv).
jobs_launch_pipe:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rsi
    call    prepare_pipe_stage
    test    rax, rax
    jz      .done
    mov     r13, rax                   ; Producer.
    mov     rdi, rbx
    call    prepare_pipe_stage
    test    rax, rax
    jz      .release_producer
    mov     r12, rax                   ; Consumer.
    mov     al, [r12 + job.tinyc_output]
    or      al, [r13 + job.tinyc_output]
    jnz     .tinyc_mode
    call    page_alloc
    test    rax, rax
    jz      .out_of_memory
    lea     rbx, [rel foreground_pipe]
    mov     [rbx + sched_pipe.data], rax
    mov     rdi, r12
    call    prepare_output
    test    rax, rax
    jnz     .release_pipe
    mov     [rbx + sched_pipe.reader], r12
    mov     [rbx + sched_pipe.writer], r13
    mov     [r12 + job.process + sched_process.pipe], rbx
    mov     [r13 + job.process + sched_process.pipe], rbx
    mov     byte [r13 + job.process + sched_process.pipe_writer], 1
    mov     byte [r12 + job.pipeline], 1
    mov     byte [r13 + job.pipeline], 1
    mov     byte [r12 + job.foreground], 1
    call    jobs_start_scheduler
    mov     rdi, r13
    call    assign_job_id
    mov     rdi, r12
    call    assign_job_id
    mov     rdi, [r13 + job.process + sched_process.threads]
    mov     rsi, [r12 + job.process + sched_process.threads]
    call    scheduler_submit_pair
    mov     rdi, r12
    mov     rsi, r13
    call    foreground_job
    jmp     .done
.release_pipe:
    mov     rdi, [rbx + sched_pipe.data]
    mov     qword [rbx + sched_pipe.data], 0
    call    page_free
    jmp     .release_consumer
.tinyc_mode:
    lea     rdi, [rel tinyc_output_mode]
    call    console_write_cstr
    jmp     .release_consumer
.out_of_memory:
    lea     rdi, [rel oom_text]
    call    console_write_cstr
.release_consumer:
    mov     rdi, r12
    call    discard_prepared_job
.release_producer:
    mov     rdi, r13
    call    discard_prepared_job
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; Both executable images and all job pages are ready before opening the output.
prepare_output:
    mov     rax, [rel redirect_target]
    test    rax, rax
    jz      .done
    push    rbx
    mov     rbx, rdi
    mov     rdi, rax
    movzx   esi, byte [rel redirect_append]
    call    vfs_output_open
    test    rax, rax
    jnz     .error
    mov     byte [rbx + sched_process.redirected], 1
    pop     rbx
.done:
    ret
.error:
    mov     rdi, rax
    call    console_write_cstr
    mov     eax, 1
    pop     rbx
    ret

prepare_pipe_stage:
    mov     r9, [rdi + 24]
    mov     rcx, [r9]
    mov     edx, [rdi + 16]
    mov     rsi, [rdi + 8]
    mov     rdi, [rdi]
    jmp     prepare_job

assign_job_id:
    inc     qword [rel next_job]
    mov     rax, [rel next_job]
    mov     [rdi + job.id], rax
    ret

jobs_start_scheduler:
    lea     rdi, [rel job_threads]
    mov     esi, JOB_LIMIT * SCHED_JOB_THREADS
    lea     rdx, [rel jobs_service]
    jmp     scheduler_runtime_init

; Prepare and reserve a job without making its main thread runnable.
; rdi = image, rsi = size, edx = argc, rcx = name, r9 = argv.
prepare_job:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 48
    mov     [rsp], rdx
    mov     [rsp + 8], rcx
    mov     [rsp + 16], r9
    call    user_image_info
    test    rax, rax
    jnz     .invalid_image
    cmp     r9d, IMAGE_TERMINAL
    je      .terminal
    mov     [rsp + 24], r10            ; Entry offset, zero for flat images.
    mov     dword [rsp + 32], 0
    cmp     r9d, IMAGE_TINYC
    jne     .compiler
    mov     dword [rsp + 32], TINYC_JOB_BYTECODE
    jmp     .kind
.compiler:
    lea     rax, [rel tinyc_image]
    cmp     rdi, rax
    jne     .kind
    mov     dword [rsp + 32], TINYC_JOB_COMPILER
.kind:
    mov     r12, rdi
    mov     r13d, esi
    call    user_cpu_prepare
    test    eax, eax
    jz      .nx
    call    jobs_reap
%ifdef TEST_JOB_REUSE_RACE
    ; Force slot 8 to retire between the reaper and the launch scan.
    lea     rdi, [rel jobs + (JOB_LIMIT - 1) * job_size + job.process]
    cmp     dword [rdi + sched_process.live], 0
    je      .scan
    mov     rax, [rdi + sched_process.work_page]
    mov     dword [rax], 1
.await_retirement:
    pause
    cmp     dword [rdi + sched_process.live], 0
    jne     .await_retirement
.scan:
%endif
    lea     rbx, [rel jobs]
    xor     r14d, r14d
    xor     r8d, r8d
.find:
    cmp     qword [rbx + job.id], 0
    je      .slot
    cmp     qword [rbx + job.id], -1
    je      .advance
    cmp     dword [rbx + job.process + sched_process.live], 0
    jne     .advance
    cmp     dword [rbx + job.process + sched_process.io_refs], 0
    cmove   r8, rbx
.advance:
    add     rbx, job_size
    inc     r14d
    cmp     r14d, JOB_LIMIT
    jb      .find
    test    r8, r8
    jz      .busy
    mov     rbx, r8
    mov     rax, rbx
    lea     rdx, [rel jobs]
    sub     rax, rdx
    xor     edx, edx
    mov     ecx, job_size
    div     rcx
    mov     r14d, eax
.slot:
    ; An AP may have retired this job after the reaper scanned it.
    cmp     qword [rbx + job.pages], 0
    je      .clear_slot
    mov     rdi, rbx
    call    release_job_pages
.clear_slot:
    mov     rdi, rbx
    mov     ecx, job_size / 8
    xor     eax, eax
    rep     stosq
    mov     [rbx + job.process + sched_process.image_size], r13d
    mov     eax, [rsp + 32]
    mov     [rbx + job.tinyc_kind], al
    cmp     al, TINYC_JOB_COMPILER
    jne     .name
    mov     edi, [rsp]
    mov     rsi, [rsp + 16]
    call    tinyc_check_output
    mov     [rbx + job.tinyc_output], al
.name:
    mov     rsi, [rsp + 8]
    lea     rdi, [rbx + job.name]
.copy_name:
    lodsb
    stosb
    test    al, al
    jnz     .copy_name
    lea     rdi, [rbx + job.cwd]
    call    user_file_cwd
    mov     [rbx + job.cwd_volume], rdx
    mov     [rbx + job.cwd_cluster], ecx

    lea     rax, [rel jobs_roots]
    imul    edx, r14d, JOB_ROOT_BYTES
    add     rax, rdx
    mov     [rbx + job.root], rax
    lea     r15, [rbx + job.pages]
    xor     r14d, r14d
.alloc:
    call    page_alloc
    test    rax, rax
    jz      .release
    mov     [r15 + r14 * 8], rax
    mov     rdi, rax
    xor     eax, eax
    mov     ecx, PAGE_SIZE / 8
    rep     stosq
    inc     r14d
    cmp     r14d, 3                   ; Image, work page and the main stack.
    jb      .alloc

    mov     rdi, [r15]
    mov     rsi, r12
    mov     ecx, PAGE_SIZE
    cmp     r13d, ecx
    cmovb   ecx, r13d
    rep     movsb
    mov     rdi, [rbx + job.root]
    mov     rsi, [r15]
    call    user_address_space_init
    cmp     byte [rbx + job.tinyc_kind], 0
    je      .native_image
    mov     rdi, [rsp + 8]
    mov     esi, r13d
    mov     rdx, [r15]
    call    tinyc_map_job
    test    rax, rax
    jnz     .load_failed
    mov     eax, [rel tinyc_image + 12]
    mov     [rsp + 24], rax
    jmp     .versioned
.native_image:
    mov     rax, USER_IMAGE_BASE
    cmp     qword [rsp + 24], 0
    je      .mapped
    lea     rcx, [rdi + 3 * PAGE_SIZE]
    mov     qword [rcx], 0              ; No flat alias for a versioned job.
    mov     rdi, [rsp + 8]
    mov     esi, r13d
    mov     rdx, [r15]
    call    user_map_image
    test    rax, rax
    jnz     .load_failed
.versioned:
    mov     rax, USER_EXEC_BASE
    mov     rdi, [rbx + job.root]
.mapped:
    mov     [rbx + sched_process.image_base], rax
    mov     rax, [r15 + 8]
    mov     [rbx + job.process + sched_process.work_page], rax
    or      eax, 7
    bts     rax, 63
    mov     [rdi + 3 * PAGE_SIZE + 4 * 8], rax

    ; The main stack stays at slot 2. Slot 4 is the work page, then
    ; every additional stack has an unmapped page on either side.
    mov     rax, rdi
    lea     rdx, [rel jobs_roots]
    sub     rax, rdx
    shr     rax, PAGE_SHIFT + 2
    imul    ecx, eax, SCHED_JOB_THREADS * sched_thread_size
    lea     r12, [rel job_threads]
    add     r12, rcx
    imul    eax, SCHED_JOB_THREADS * JOB_STACK_BYTES
    lea     r13, [rel job_stacks + JOB_STACK_BYTES]
    add     r13, rax
    mov     [rbx + job.process + sched_process.threads], r12
    xor     r14d, r14d
    mov     ecx, SCHED_STACK_SLOT
.stack:
    mov     rdi, r12
    push    rcx
    mov     ecx, sched_thread_size / 8
    xor     eax, eax
    rep     stosq
    pop     rcx
    mov     rax, [rbx + job.root]
    mov     [r12 + sched_thread.root], rax
    mov     [r12 + sched_thread.process], rbx
    mov     [r12 + sched_thread.stack_top], r13
    mov     rdx, [r15 + r14 * 8 + 16]
    mov     [r12 + sched_thread.user_page], rdx
    test    rdx, rdx
    jz      .stack_bounds
    or      edx, 7
    bts     rdx, 63
    mov     [rax + 3 * PAGE_SIZE + rcx * 8], rdx
.stack_bounds:
    mov     rax, USER_IMAGE_BASE
    mov     edx, ecx
    shl     edx, PAGE_SHIFT
    add     rax, rdx
    mov     [r12 + sched_thread.stack_base], rax
    add     rax, PAGE_SIZE
    mov     [r12 + sched_thread.stack_limit], rax
    mov     ecx, 6
    lea     ecx, [rcx + r14 * 2]
    add     r12, sched_thread_size
    add     r13, JOB_STACK_BYTES
    inc     r14d
    cmp     r14d, SCHED_JOB_THREADS
    jb      .stack

    mov     r12, [rbx + job.process + sched_process.threads]
    mov     rdi, [r12 + sched_thread.user_page]
    mov     rsi, [rsp + 16]
    mov     edx, [rsp]
    cmp     byte [rbx + job.tinyc_kind], 0
    jne     .tinyc_stack
    call    user_stack_args
    jmp     .frame
.tinyc_stack:
    mov     rax, [rbx + job.root]
    mov     edi, [rax + 3 * PAGE_SIZE + (TINYC_STACK_SLOT + TINYC_STACK_PAGES - 1) * 8]
    and     edi, -PAGE_SIZE
    mov     rcx, USER_IMAGE_BASE + (TINYC_STACK_SLOT + TINYC_STACK_PAGES - 1) * PAGE_SIZE
    call    user_stack_args_at
    mov     rcx, USER_IMAGE_BASE + TINYC_STACK_SLOT * PAGE_SIZE
    mov     [r12 + sched_thread.stack_base], rcx
    add     rcx, TINYC_STACK_PAGES * PAGE_SIZE
    mov     [r12 + sched_thread.stack_limit], rcx
.frame:
    mov     rdi, r12
    mov     rsi, [rbx + sched_process.image_base]
    add     rsi, [rsp + 24]
    mov     rdx, rax
    call    scheduler_init_frame
    mov     rcx, [rsp]
    mov     [rax + SF_RDI], rcx
    mov     rcx, [rax + SF_RSP]
    mov     [rax + SF_RSI], rcx
    xor     ecx, ecx
    cmp     byte [rbx + job.tinyc_kind], TINYC_JOB_BYTECODE
    jne     .entry_mode
    mov     ecx, 1
.entry_mode:
    mov     [rax + SF_RDX], rcx
    mov     qword [r12 + sched_thread.id], 1
    mov     qword [rbx + job.process + sched_process.next_tid], 1

    mov     qword [rbx + job.id], -1
    mov     rax, rbx
    jmp     .done
.load_failed:
    mov     r12, rax
    mov     rdi, rbx
    call    release_job_pages
    mov     rax, r12
.invalid_image:
    mov     rdi, rax
    jmp     .error
.release:
    mov     rdi, rbx
    call    release_job_pages
    lea     rdi, [rel oom_text]
    jmp     .error
.terminal:
    lea     rdi, [rel terminal_text]
    jmp     .error
.nx:
    lea     rdi, [rel nx_text]
    jmp     .error
.busy:
    lea     rdi, [rel busy_text]
.error:
    call    console_write_cstr
    xor     eax, eax
.done:
    add     rsp, 48
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

discard_prepared_job:
    mov     qword [rdi + job.id], 0
    jmp     release_job_pages

; Only the BSP frees pages, after the scheduler has dropped all CPU references.
release_job_pages:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    lea     rdi, [rbx + job.fat_handle]
    call    fat_range_close
    mov     rdi, [rbx + job.root]
    add     rdi, 3 * PAGE_SIZE
    cmp     byte [rbx + job.tinyc_kind], 0
    jne     .tinyc
    call    user_unmap_image
    jmp     .clear
.tinyc:
    call    tinyc_unmap_job
.clear:
    mov     rdi, [rbx + job.root]
    xor     eax, eax
    mov     ecx, JOB_ROOT_BYTES / 8
    rep     stosq
    lea     r12, [rbx + job.pages]
    mov     r13d, JOB_PAGE_COUNT
.next:
    mov     rdi, [r12]
    test    rdi, rdi
    jz      .advance
    mov     qword [r12], 0
    call    page_free
.advance:
    add     r12, 8
    dec     r13d
    jnz     .next
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; rdi = worker slot under the scheduler lock. Install its first mapping
; before that slot becomes runnable. Keep existing mappings until teardown.
jobs_worker_stack:
    mov     rax, [rdi + sched_thread.user_page]
    test    rax, rax
    jnz     .done
    push    rbx
    mov     rbx, rdi
    call    page_alloc
    test    rax, rax
    jz      .restore
    mov     [rbx + sched_thread.user_page], rax
    mov     rdi, rax
    mov     ecx, PAGE_SIZE / 8
    xor     eax, eax
    rep     stosq
    mov     rax, [rbx + sched_thread.user_page]
    mov     rdx, [rbx + sched_thread.stack_base]
    mov     rcx, USER_IMAGE_BASE
    sub     rdx, rcx
    shr     rdx, PAGE_SHIFT
    mov     rdi, [rbx + sched_thread.root]
    mov     rcx, rax
    or      rcx, 7
    bts     rcx, 63
    mov     [rdi + 3 * PAGE_SIZE + rdx * 8], rcx
    shr     edx, 1
    mov     rcx, [rbx + sched_thread.process]
    mov     [rcx + job.pages + rdx * 8], rax
.restore:
    pop     rbx
.done:
    ret

jobs_checkpoint:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .inactive
    sub     rsp, 8
    call    scheduler_runtime_step
    call    scheduler_bsp_service
    call    jobs_io_step
    add     rsp, 8
    jmp     jobs_reap
.inactive:
    ret

; A shell network operation may have a filesystem transaction open. Its
; wait can give the BSP to user work while deferring other disk requests.
jobs_cpu_checkpoint:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .done
    sub     rsp, 8
    call    scheduler_runtime_step
    call    scheduler_bsp_service
    add     rsp, 8
.done:
    ret

jobs_reap:
    push    r12
    push    r13
    sub     rsp, 8
    lea     r12, [rel jobs]
    mov     r13d, JOB_LIMIT
.next:
    cmp     qword [r12 + job.id], -1
    je      .advance
    cmp     dword [r12 + job.process + sched_process.io_refs], 0
    jne     .advance
    cmp     qword [r12 + job.process + sched_process.open_owner], SCHED_OPEN_ABANDONED
    jne     .pages
    mov     rdi, r12
    call    jobs_clear_file
.pages:
    cmp     byte [r12 + job.pipeline], 0
    jne     .advance
    cmp     qword [r12 + job.pages], 0
    je      .advance
    cmp     dword [r12 + job.process + sched_process.live], 0
    jne     .advance
    mov     rdi, r12
    call    release_job_pages
.advance:
    add     r12, job_size
    dec     r13d
    jnz     .next
    add     rsp, 8
    pop     r13
    pop     r12
    ret

jobs_shutdown:
    cmp     byte [rel scheduler_runtime_active], 0
    je      .done
    push    r12
    push    r13
    sub     rsp, 8
    lea     r12, [rel jobs]
    mov     r13d, JOB_LIMIT
.next:
    cmp     dword [r12 + job.process + sched_process.live], 0
    je      .advance
    mov     rdi, r12
    call    scheduler_cancel_process
.wait:
    call    jobs_cpu_checkpoint
    cmp     dword [r12 + job.process + sched_process.live], 0
    je      .advance
    call    scheduler_bsp_idle_no_io
    jmp     .wait
.advance:
    add     r12, job_size
    dec     r13d
    jnz     .next
    call    jobs_reap
    add     rsp, 8
    pop     r13
    pop     r12
.done:
    ret

; Network and console services remain local to the BSP.
jobs_service:
    sub     rsp, 8
    mov     rax, rdi
    call    ip_checkpoint_at
    call    net_irq_rearm
    add     rsp, 8
    jmp     ip_checkpoint_interval

command_jobs:
    push    r12
    push    r13
    sub     rsp, 8
    call    jobs_reap
    lea     r12, [rel jobs]
    mov     r13d, JOB_LIMIT
.next:
    cmp     qword [r12 + job.id], 0
    je      .advance
    lea     rdi, [rel running_text]
    cmp     dword [r12 + job.process + sched_process.live], 0
    jne     .print
    lea     rdi, [rel done_text]
.print:
    call    console_write_cstr
    mov     rdi, r12
    call    show_job_name
    lea     rdi, [rel cpu_usage_text]
    call    console_write_cstr
    call    scheduler_lock
    xor     edi, edi
    xor     ecx, ecx
.count_word:
    mov     rax, [r12 + job.process + sched_process.cpu_mask + rcx * 8]
.count_cpu:
    test    rax, rax
    jz      .next_word
    inc     edi
    lea     rdx, [rax - 1]
    and     rax, rdx
    jmp     .count_cpu
.next_word:
    inc     ecx
    cmp     ecx, 4
    jne     .count_word
    call    scheduler_unlock
    call    write_u64
    mov     edi, 10
    call    console_putc
.advance:
    add     r12, job_size
    dec     r13d
    jnz     .next
    add     rsp, 8
    pop     r13
    pop     r12
    ret

; rdi = job.
show_job:
    sub     rsp, 8
    call    show_job_name
    mov     edi, 10
    add     rsp, 8
    jmp     console_putc

show_job_name:
    push    rbx
    mov     rbx, rdi
    mov     rdi, [rbx + job.id]
    call    write_u64
    mov     edi, ' '
    call    console_putc
    lea     rdi, [rbx + job.name]
    call    console_write_cstr
    pop     rbx
    ret

; rdi = numeric shell operand. Return the job or zero for invalid input.
find_job:
    xor     eax, eax
    xor     ecx, ecx
.parse:
    movzx   edx, byte [rdi]
    test    edx, edx
    jz      .lookup
    sub     edx, '0'
    cmp     edx, 9
    ja      .missing
    inc     ecx
    cmp     ecx, 18
    ja      .missing
    imul    rax, 10
    add     rax, rdx
    inc     rdi
    jmp     .parse
.lookup:
    test    rax, rax
    jz      .missing
    lea     rdx, [rel jobs]
    mov     ecx, JOB_LIMIT
.next:
    cmp     [rdx + job.id], rax
    je      .found
    add     rdx, job_size
    dec     ecx
    jnz     .next
.missing:
    xor     eax, eax
    ret
.found:
    mov     rax, rdx
    ret

command_kill:
    sub     rsp, 8
    call    find_job
    test    rax, rax
    jz      .missing
    mov     rdi, rax
    add     rsp, 8
    jmp     scheduler_cancel_process
.missing:
    add     rsp, 8
    jmp     missing_job

command_fg:
    sub     rsp, 8
    call    find_job
    add     rsp, 8
    test    rax, rax
    jz      missing_job
    mov     rdi, rax
    xor     esi, esi

; rdi = console owner, rsi = pipeline producer or zero.
foreground_job:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     rbx, rdi
    mov     r13, rsi
    xor     r14d, r14d                 ; Group cancellation requested.
    xor     r12d, r12d                 ; Shape of the currently displayed frame.
    call    scheduler_lock
    mov     byte [rbx + job.foreground], 1
    call    scheduler_unlock
    call    console_cancel_begin
    test    rax, rax
    jnz     .cancel
.wait:
    call    jobs_checkpoint
    call    flush_foreground
    mov     eax, [rbx + job.process + sched_process.live]
    or      eax, [rbx + job.process + sched_process.io_refs]
    test    r13, r13
    jz      .check_live
    or      eax, [r13 + job.process + sched_process.live]
    or      eax, [r13 + job.process + sched_process.io_refs]
.check_live:
    test    eax, eax
    jz      .finished
    test    r14d, r14d
    jnz     .idle
    call    acpi_power_poll
    test    eax, eax
    jz      .check_cancel
    cmp     byte [rbx + sched_process.redirected], 0
    jne     .cancel
    test    r13, r13
    jz      .suspend
    jmp     .cancel
.check_cancel:
    call    console_cancel_check
    test    rax, rax
    jnz     .cancel
.idle:
    call    scheduler_bsp_idle
    jmp     .wait
.cancel:
    mov     rdi, rbx
    test    r13, r13
    jz      .cancel_single
    mov     r14d, 1
    mov     rsi, r13
    call    scheduler_cancel_pair
    jmp     .wait
.cancel_single:
    mov     r14d, 1
    call    scheduler_cancel_process
    jmp     .wait
.finished:
    call    flush_foreground
    cmp     byte [rbx + sched_process.redirected], 0
    je      .status
    mov     byte [rbx + sched_process.redirected], 0
    mov     rdi, [rbx + job.output_error]
    test    rdi, rdi
    jz      .status
    call    console_write_cstr
    jmp     .retire
.status:
    test    r13, r13
    jz      .report_consumer
    test    r14d, r14d
    jnz     .interrupted
    mov     rax, [r13 + job.process + sched_process.threads]
    cmp     qword [rax + sched_thread.status], 0
    jne     .producer_error
    cmp     byte [rax + sched_thread.exit_reason], 0
    je      .report_consumer
.producer_error:
    lea     rdi, [rel producer_text]
    call    console_write_cstr
    mov     rdi, r13
    call    report_job_result
.report_consumer:
    mov     rdi, rbx
    call    report_job_result
    jmp     .retire
.interrupted:
    lea     rdi, [rel interrupted_line]
    call    console_write_cstr
.retire:
    test    r13, r13
    jz      .reap_single
    mov     rdi, rbx
    call    release_pipe_job
    mov     rdi, r13
    call    release_pipe_job
    lea     rdi, [rel foreground_pipe]
    mov     r13, [rdi + sched_pipe.data]
    xor     eax, eax
    mov     ecx, sched_pipe_size / 8
    rep     stosq
    mov     rdi, r13
    call    page_free
    jmp     .suspend
.reap_single:
    call    jobs_reap
    mov     qword [rbx + job.id], 0
.suspend:
    call    scheduler_lock
    mov     byte [rbx + job.foreground], 0
    call    scheduler_unlock
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

release_pipe_job:
    mov     qword [rdi + job.process + sched_process.pipe], 0
    mov     byte [rdi + job.pipeline], 0
    jmp     discard_prepared_job

report_job_result:
    cmp     byte [rdi + job.tinyc_diagnostic], 0
    je      .status
    push    rdi
    lea     rdi, [rdi + job.tinyc_diagnostic]
    call    console_write_cstr
    pop     rdi
.status:
    mov     rax, [rdi + job.process + sched_process.threads]
    mov     rdx, [rax + sched_thread.status]
    cmp     byte [rax + sched_thread.exit_reason], SCHED_EXIT_CANCEL
    je      .interrupted
    cmp     byte [rax + sched_thread.exit_reason], SCHED_EXIT_STACK
    je      .bad_stack
    lea     rdi, [rel exit_text]
    cmp     byte [rax + sched_thread.exit_reason], SCHED_EXIT_FAULT
    jne     .report
    lea     rdi, [rel fault_text]
    and     edx, 255
.report:
    push    rdx
    call    console_write_cstr
    pop     rdi
    sub     rsp, 8
    call    write_u64
    add     rsp, 8
    mov     edi, 10
    jmp     console_putc
.bad_stack:
    lea     rdi, [rel stack_text]
    jmp     console_write_cstr
.interrupted:
    lea     rdi, [rel interrupted_line]
    jmp     console_write_cstr

; Copy bounded output before dropping the queue lock for BSP console I/O.
flush_foreground:
    push    r13
    push    r14
    sub     rsp, 8
    call    scheduler_lock
    mov     r13d, [rbx + job.output_len]
    mov     r14d, [rbx + job.frame_shape]
    mov     qword [rbx + job.output_len], 0
    lea     rsi, [rbx + job.output]
    lea     rdi, [rel console_buffer]
    mov     ecx, r13d
    rep     movsb
    test    r14d, r14d
    jz      .refill
    mov     eax, r14d
    movzx   ecx, al
    shr     eax, 8
    imul    ecx, eax
    lea     rsi, [rbx + job.frame]
    lea     rdi, [rel frame_buffer]
    rep     movsb
.refill:
    test    r13d, r13d
    jz      .unlocked
    mov     rdi, rbx
    call    scheduler_refill_output_locked
.unlocked:
    call    scheduler_unlock
    test    r13d, r13d
    jz      .frame
    lea     rdi, [rel console_buffer]
    mov     esi, r13d
    call    console_write
    xor     r12d, r12d
.frame:
    test    r14d, r14d
    jz      .done
    lea     rdi, [rel frame_buffer]
    movzx   esi, r14b
    mov     edx, r14d
    shr     edx, 8
    xor     ecx, ecx
    cmp     r14d, r12d
    sete    cl
    call    console_present_text
    mov     r12d, r14d
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    ret

missing_job:
    lea     rdi, [rel missing_text]
    jmp     console_write_cstr

; BSP only. r8 = volume, r9 = file identity (zero on volume detach).
; Invalidate before overwriting or reusing backing storage. The logical
; handle stays open until the app closes it or observes a read error.
; Preserve registers other than r10 and r11.
jobs_invalidate_file:
    lea     r10, [rel jobs]
    lea     r11, [rel jobs + JOB_LIMIT * job_size]
.next:
    cmp     [r10 + job.file_volume], r8
    jne     .advance
    test    r9, r9
    jz      .invalidate
    cmp     [r10 + job.file_object], r9
    jne     .advance
.invalidate:
    mov     qword [r10 + job.file_volume], 0
.advance:
    add     r10, job_size
    cmp     r10, r11
    jb      .next
    test    r9, r9
    jz      jobs_invalidate_dir
    ret

; r8 = volume, r9d = directory inode or cluster (zero on detach).
jobs_invalidate_dir:
    lea     r10, [rel jobs]
    lea     r11, [rel jobs + JOB_LIMIT * job_size]
.next:
    cmp     [r10 + job.cwd_volume], r8
    jne     .advance
    test    r9d, r9d
    jz      .invalidate
    cmp     [r10 + job.cwd_cluster], r9d
    jne     .advance
.invalidate:
    mov     qword [r10 + job.cwd_volume], -1
.advance:
    add     r10, job_size
    cmp     r10, r11
    jb      .next
    ret

; Run on the BSP while the scheduler owns a pinned, blocked request.
; FAT keeps a private cursor. RAM and ext2 reopen for a positional read.
jobs_file_request:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     rbx, [rdi + sched_thread.process]
    mov     r12, rsi
    mov     r13, rdi
    mov     [rel io_thread], r13
    call    io_job_console
    cmp     qword [rbx + job.process + sched_process.open_owner], SCHED_OPEN_ABANDONED
    jne     .request
    mov     rdi, rbx
    call    jobs_clear_file
.request:
    cmp     byte [r13 + sched_thread.cancelled], 0
    jne     .invalid
    mov     rax, [r12 + SF_RAX]
    cmp     rax, USER_SYS_WRITE
    je      .output
    cmp     rax, USER_SYS_OPEN_READ
    je      .open
    cmp     rax, TINYC_SYS_PUBLISH
    je      .publish
    cmp     qword [r12 + SF_RDI], USER_FILE_HANDLE
    jne     .invalid
    cmp     byte [rbx + job.file_path], 0
    je      .invalid
    cmp     rax, USER_SYS_CLOSE
    je      .close
    cmp     qword [rbx + job.file_volume], 0
    je      .io_error

    mov     rsi, [r12 + SF_RDX]
    cmp     rsi, USER_READ_MAX
    ja      .invalid
    mov     rdx, [r12 + SF_RSI]
    mov     rdi, r13
    call    job_buffer.writable
    test    rax, rax
    jz      .invalid
    mov     r14, rax
    cmp     qword [rbx + job.fat_handle + fat_range.volume], 0
    jne     .fat_read
    lea     rdi, [rbx + job.file_path]
    mov     rsi, [rbx + job.file_offset]
    call    user_file_open_at
    cmp     rax, USER_FILE_HANDLE
    jne     .io_error
    cmp     [rbx + job.file_volume], rdx
    jne     .changed
    cmp     [rbx + job.file_object], rcx
    jne     .changed
    lea     rdi, [rel file_buffer]
    mov     esi, [r12 + SF_RDX]
    ; Reopening the shared RAM/ext2 reader must preserve EOF from OPEN,
    ; including when the job appends its output to this very file.
    mov     rax, [rbx + job.file_size]
    sub     rax, [rbx + job.file_offset]
    cmp     rsi, rax
    cmova   rsi, rax
    call    user_file_read
    mov     r15, rax
    call    user_file_close
    jmp     .copy
.fat_read:
    lea     rdi, [rel file_buffer]
    mov     esi, [r12 + SF_RDX]
    lea     rdx, [rbx + job.fat_handle]
    call    user_fat_read
    mov     r15, rax
.copy:
    test    r15, r15
    js      .io_error
%ifdef TEST_IO_CANCEL
    ; Hold the completed read and its process reference until the sibling
    ; cancels. The fixture can then assert that copy-back was skipped.
    mov     rax, [rbx + job.process + sched_process.work_page]
    cmp     dword [rax + IO_CANCEL_WORD], IO_CANCEL_ARMED
    jne     .probe_done
    mov     dword [rax + IO_CANCEL_WORD], IO_CANCEL_READY
.probe_wait:
    cmp     byte [r13 + sched_thread.cancelled], 0
    jne     .probe_done
    call    jobs_disk_poll
    jmp     .probe_wait
.probe_done:
%endif
    call    scheduler_lock
    cmp     byte [r13 + sched_thread.cancelled], 0
    jne     .cancelled_copy
    lea     rsi, [rel file_buffer]
    mov     rdi, r14
    mov     rcx, r15
    rep     movsb
    add     [rbx + job.file_offset], r15
    call    scheduler_unlock
    mov     rax, r15
    jmp     .done
.cancelled_copy:
    inc     qword [rel jobs_cancelled_copybacks]
    call    scheduler_unlock
    ; A cancelled FAT read has advanced the chain without delivering data.
    cmp     qword [rbx + job.fat_handle + fat_range.volume], 0
    jne     .io_error
    mov     rax, r15
    jmp     .done
.open:
    cmp     byte [rbx + job.file_path], 0
    jne     .invalid
    call    jobs_operand_path
    jc      .invalid
    mov     rsi, [r12 + SF_RDX]
    mov     [rbx + job.file_offset], rsi
    lea     rdx, [rbx + job.fat_handle]
    call    user_file_open_with_cursor
    cmp     rax, USER_FILE_HANDLE
    jne     .done
    mov     [rbx + job.file_volume], rdx
    mov     [rbx + job.file_object], rcx
    cmp     byte [rbx + job.tinyc_output], 0
    je      .open_size
    mov     [rbx + job.tinyc_source_volume], rdx
    mov     [rbx + job.tinyc_source_object], rcx
.open_size:
    mov     [rbx + job.file_size], r8
    lea     rdi, [rbx + job.file_path]
    call    user_file_absolute_path
    call    user_file_detach
    call    scheduler_lock
    cmp     byte [r13 + sched_thread.cancelled], 0
    jne     .cancelled_open
    mov     [rbx + job.process + sched_process.open_owner], r13
    call    scheduler_unlock
    mov     eax, USER_FILE_HANDLE
    jmp     .done
.cancelled_open:
    call    scheduler_unlock
    jmp     .io_error
.publish:
    call    tinyc_publish
    jmp     .done
.output:
    mov     rsi, [r12 + SF_RSI]
    xor     eax, eax
    test    rsi, rsi
    jz      .done
    mov     rdx, [r12 + SF_RDI]
    mov     rdi, r13
    call    job_io_buffer
    test    rax, rax
    jz      .invalid
    ; A sibling may still be writing to the shared work page.
    mov     rsi, rax
    lea     rdi, [rel file_buffer]
    mov     rcx, [r12 + SF_RSI]
    rep     movsb
    lea     rdi, [rel file_buffer]
    mov     rsi, [r12 + SF_RSI]
    call    vfs_output_write
    test    rax, rax
    jnz     .output_failed
    mov     rax, [r12 + SF_RSI]
    jmp     .done
.output_failed:
    lea     rdx, [rel interrupted_text]
    cmp     rax, rdx
    jne     .stop_output
    cmp     byte [r13 + sched_thread.cancelled], 0
    jne     .invalid                   ; An individually cancelled worker.
    lea     rax, [rel interrupted_line]
.stop_output:
    mov     [rbx + job.output_error], rax
    mov     rdi, rbx
    mov     rsi, [rbx + sched_process.pipe]
    test    rsi, rsi
    jz      .stop_writers
    mov     rsi, [rsi + sched_pipe.writer]
.stop_writers:
    call    scheduler_cancel_pair
    jmp     .invalid
.close:
    xor     eax, eax
.clear_handle:
    mov     r15, rax
    mov     rdi, rbx
    call    jobs_clear_file
    mov     rax, r15
    jmp     .done
.changed:
    call    user_file_close
.io_error:
    mov     rax, -1
    jmp     .clear_handle
.invalid:
    mov     rax, -1
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; rbx = job, r12 = syscall frame, r13 = thread. Return an absolute path
; in rdi, or carry on invalid memory, spelling, or a stale working directory.
jobs_operand_path:
    mov     rsi, [r12 + SF_RSI]
    lea     rax, [rsi - 1]
    cmp     rax, LINE_BUF_SIZE - 2
    ja      .bad
    mov     rdx, [r12 + SF_RDI]
    mov     rdi, r13
    call    job_io_buffer
    test    rax, rax
    jz      .bad
    ; Resolve and open on the BSP using a kernel-owned path snapshot.
    mov     rsi, rax
    lea     rdi, [rel request_path]
    mov     rcx, [r12 + SF_RSI]
    rep     movsb
    mov     byte [rdi], 0
    lea     rdi, [rel request_path]
    mov     rcx, [r12 + SF_RSI]
    xor     eax, eax
    repne   scasb
    je      .bad
    lea     rdi, [rel request_path]
    cmp     byte [rdi], '/'
    je      .absolute
    lea     rdi, [rbx + job.cwd]
    mov     rdx, [rbx + job.cwd_volume]
    mov     ecx, [rbx + job.cwd_cluster]
    call    user_file_check_cwd
    test    rax, rax
    jnz     .bad
    ; Resolve relative operands against the job's launch directory.
    lea     rsi, [rbx + job.cwd]
    lea     rdi, [rel absolute_request]
.cwd:
    lodsb
    test    al, al
    jz      .relative
    stosb
    jmp     .cwd
.relative:
    mov     al, '/'
    stosb
    mov     rax, rdi
    lea     rdx, [rel absolute_request]
    sub     rax, rdx
    mov     rcx, [r12 + SF_RSI]
    add     rax, rcx
    cmp     rax, LINE_BUF_SIZE
    jae     .bad
    lea     rsi, [rel request_path]
    inc     rcx
    rep     movsb
    lea     rdi, [rel absolute_request]
.absolute:
    clc
    ret
.bad:
    stc
    ret

; BSP only. Release the cursor outside the ready-queue lock.
jobs_clear_file:
    sub     rsp, 8
    call    scheduler_lock
    mov     qword [rdi + job.process + sched_process.open_owner], 0
    mov     byte [rdi + job.file_path], 0
    mov     qword [rdi + job.file_volume], 0
    call    scheduler_unlock
    lea     rdi, [rdi + job.fat_handle]
    add     rsp, 8
    jmp     fat_range_close

; rdi = thread, rsi = saved user frame. No console access off the BSP.
jobs_syscall:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     rbx, [rdi + sched_thread.process]
    mov     r12, rsi
    mov     rax, [r12 + SF_RAX]
    cmp     rax, USER_SYS_PRESENT_TEXT
    je      .present
    cmp     rax, TINYC_SYS_DIAGNOSTIC
    je      .diagnostic
    cmp     rax, USER_SYS_WORKERS_INIT
    je      .lanes
    jmp     .invalid
.diagnostic:
    call    tinyc_save_diagnostic
    jmp     .done
.lanes:
    cmp     [rbx + job.process + sched_process.threads], rdi
    jne     .invalid
    mov     byte [rbx + job.process + sched_process.legacy_open], 1
    mov     eax, [rel scheduler_parallelism]
    jmp     .done
.present:
    mov     r8, [r12 + SF_RSI]
    mov     r9, [r12 + SF_RDX]
    lea     rax, [r8 - 1]
    cmp     rax, USER_FRAME_WIDTH_MAX - 1
    ja      .invalid
    lea     rax, [r9 - 1]
    cmp     rax, USER_FRAME_HEIGHT_MAX - 1
    ja      .invalid
    mov     rsi, r8
    imul    rsi, r9
    mov     rdx, [r12 + SF_RDI]
    call    scheduler_lock
    call    job_buffer
    test    rax, rax
    jz      .invalid_frame
    mov     rdx, rax
    cmp     byte [rbx + job.foreground], 0
    je      .skip_frame
    lea     rdi, [rbx + job.frame]
    mov     rcx, rsi
    mov     rsi, rdx
.copy_frame:
    lodsb
    sub     al, 32
    cmp     al, 94
    ja      .bad_frame
    add     al, 32
    stosb
    dec     rcx
    jnz     .copy_frame
    shl     r9d, 8
    or      r9d, r8d
    mov     [rbx + job.frame_shape], r9d
.skip_frame:
    call    scheduler_unlock
    xor     eax, eax
    jmp     .done
.bad_frame:
    mov     dword [rbx + job.frame_shape], 0
.invalid_frame:
    call    scheduler_unlock
.invalid:
    mov     rax, -1
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; rdi = thread, rsi = saved frame. Queue lock held. Preserve rdi and the
; BSP's saved interrupt flags in r11. Copy the whole write or park it.
jobs_write_locked:
    push    rbx
    push    rdi
    push    r11
    mov     rbx, [rdi + sched_thread.process]
    mov     rdx, [rsi + SF_RDI]
    mov     rsi, [rsi + SF_RSI]
    xor     eax, eax
    test    rsi, rsi
    jz      .done
    call    job_buffer
    test    rax, rax
    jz      .invalid
    mov     edx, [rbx + job.output_len]
    mov     ecx, JOB_OUTPUT_BYTES
    sub     ecx, edx
    cmp     rcx, rsi
    jb      .full
    lea     rdi, [rbx + job.output + rdx]
    add     [rbx + job.output_len], esi
    mov     rcx, rsi
    xchg    rax, rsi
    rep     movsb
    jmp     .done
.full:
    mov     rax, SCHED_OUTPUT_FULL
    jmp     .done
.invalid:
    mov     rax, -1
.done:
    pop     r11
    pop     rdi
    pop     rbx
    ret

; Scheduled stdin accepts the caller's stack page or Tiny C's work page.
jobs_pipe_read_buffer:
    cmp     byte [rbx + job.tinyc_kind], 0
    jne     job_buffer.writable
    mov     rax, [rdi + sched_thread.stack_base]
    cmp     rdx, rax
    jb      job_buffer.invalid
    cmp     rdx, [rdi + sched_thread.stack_limit]
    ja      job_buffer.invalid
    jmp     job_buffer.stack

; rdi = thread, rbx = job, rdx = user pointer, rsi = length. Resolve the
; pinned physical pages even if the caller runs under a different CR3.
; The BSP file request and scheduler-locked paths use separate scratch
; pages for an image string spanning two pages. Preserve r8, r9 and r11.
job_io_buffer:
    lea     r10, [rel file_buffer]
    jmp     job_buffer.check
job_buffer:
    lea     r10, [rel locked_buffer]
.check:
    cmp     rsi, PAGE_SIZE
    ja      .invalid
    mov     rax, rdx
    sub     rax, [rbx + sched_process.image_base]
    mov     ecx, [rbx + sched_process.image_size]
    cmp     rax, rcx
    jae     .writable
    sub     ecx, eax
    cmp     rsi, rcx
    ja      .invalid
    shr     edx, PAGE_SHIFT             ; USER_IMAGE_BASE has zero low 32 bits.
    mov     rcx, [rbx + job.root]
    lea     rcx, [rcx + 3 * PAGE_SIZE + rdx*8]
    mov     edx, [rcx]
    and     edx, -PAGE_SIZE
    jz      .invalid
    and     eax, PAGE_SIZE - 1
    add     rax, rdx
    add     rdx, PAGE_SIZE
    sub     rdx, rax                    ; Bytes left on this page.
    cmp     rsi, rdx
    jbe     .done
    mov     ecx, [rcx + 8]
    and     ecx, -PAGE_SIZE
    jz      .invalid
    push    rdi
    push    rsi
    mov     rdi, r10
    mov     rsi, rax
    mov     rax, rcx
    mov     rcx, rdx
    rep     movsb
    mov     rsi, rax
    mov     rcx, [rsp]
    sub     rcx, rdx
    rep     movsb
    pop     rsi
    pop     rdi
    mov     rax, r10
    ret

; READ destinations must never point into the now multi-page code region.
.writable:
    cmp     byte [rbx + job.tinyc_kind], 0
    jne     .work
    mov     rax, [rdi + sched_thread.stack_base]
    cmp     rdx, rax
    jb      .work
    cmp     rdx, [rdi + sched_thread.stack_limit]
    jb      .stack
.work:
    mov     rax, USER_WORK_PAGE
    mov     r10, [rbx + sched_process.work_page]
    jmp     .page
.stack:
    mov     r10, [rdi + sched_thread.user_page]
.page:
    sub     rdx, rax
    mov     ecx, PAGE_SIZE
    sub     rcx, rdx
    jc      .invalid
    cmp     rsi, rcx
    ja      .invalid
    lea     rax, [r10 + rdx]
.done:
    ret
.invalid:
    xor     eax, eax
    ret

%include "jobs_tinyc.inc"

section .rodata
producer_text: db "Pipe producer: ", 0
started_text: db "Started job ", 0
running_text: db "Running job ", 0
done_text:    db "Done job ", 0
cpu_usage_text: db " | CPUs used: ", 0
missing_text: db "No such job.", 10, 0
exit_text:    db "Program exited with status ", 0
fault_text:   db "Program fault (CPU exception vector) ", 0
stack_text:   db "Program fault: invalid stack pointer.", 10, 0
oom_text:     db "Not enough memory to start a job.", 10, 0
terminal_text: db "This app requires the foreground terminal.", 10, 0
nx_text:      db "Running jobs requires NX support.", 10, 0
busy_text:    db "All job slots are in use.", 10, 0

section .bss
alignb 8
foreground_pipe: resb sched_pipe_size
alignb PAGE_SIZE
jobs_roots:    resb JOB_LIMIT * JOB_ROOT_BYTES
jobs_roots_end:
job_stacks:    resb JOB_LIMIT * SCHED_JOB_THREADS * JOB_STACK_BYTES
job_threads:   resb JOB_LIMIT * SCHED_JOB_THREADS * sched_thread_size
jobs:          resb JOB_LIMIT * job_size
next_job:      resq 1
console_buffer: resb JOB_OUTPUT_BYTES
frame_buffer:   resb JOB_FRAME_BYTES
request_path:   resb LINE_BUF_SIZE
locked_buffer:  resb PAGE_SIZE
file_buffer:    resb PAGE_SIZE         ; One validated read or write span.
absolute_request: resb LINE_BUF_SIZE
%include "jobs_io.inc"
alignb 8
jobs_cancelled_copybacks: resq 1
