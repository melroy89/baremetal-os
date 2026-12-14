; Ring 3 scheduler interface.
%define SCHED_CANCELLED 0x201
%define IMAGE_JOB        1
%define IMAGE_TERMINAL   2
%define IMAGE_TINYC      3
%define SCHED_STACK_SLOT 2
%define SCHED_JOB_THREADS 4

%define SCHED_READY       1
%define SCHED_RUNNING     2
%define SCHED_BLOCKED     3
%define SCHED_RETIRING    4
%define SCHED_RECLAIMABLE 5
%define SCHED_WAIT_SLEEP 1
%define SCHED_WAIT_WORD  2
%define SCHED_WAIT_JOIN  3
%define SCHED_WAIT_LEGACY 4
%define SCHED_WAIT_IO     5
%define SCHED_WAIT_IO_ACTIVE 6
%define SCHED_WAIT_OUTPUT    7
%define SCHED_WAIT_PIPE_READ 8
%define SCHED_WAIT_PIPE_WRITE 9
%define SCHED_PIPE_PENDING  -2
%define SCHED_OUTPUT_FULL   -2       ; Internal write result, never returned to user mode.
%define SCHED_OPEN_ABANDONED -1
%define SCHED_EXIT_FAULT  1
%define SCHED_EXIT_STACK  2
%define SCHED_EXIT_CANCEL 3

struc sched_process
    .work_page: resq 1
    .wait_refs: resq 1
    .threads:   resq 1
    .image_base: resq 1
    .image_size: resd 1
    .live:      resd 1
    .io_refs:   resd 1
    .next_tid:  resq 1
    .cpu_mask:  resq 4
    .legacy_live: resd 1
    .legacy_failed: resb 1
    .legacy_open: resb 1
    .legacy_started: resb 1
    .closing:   resb 1
    .output_cursor: resb 1
    alignb 8
    .pipe:       resq 1
    .pipe_writer: resb 1
    .redirected: resb 1
    alignb 8
    .open_owner: resq 1               ; Requester until dispatch, or SCHED_OPEN_ABANDONED.
endstruc

struc sched_pipe
    .data:        resq 1
    .reader:      resq 1
    .writer:      resq 1
    .read_wait:   resq 1
    .write_wait:  resq 1
    .read_pos:    resd 1
    .used:        resd 1
endstruc

struc sched_segments
    .ds:      resw 1
    .es:      resw 1
    .fs:      resw 1
    .gs:      resw 1
    .fs_base: resq 1
    .gs_base: resq 1
endstruc

struc sched_thread
    .root:        resq 1
    .stack_top:   resq 1
    .saved_rsp:   resq 1
    .stack_base:  resq 1               ; Guards the user IRET stack pointer.
    .stack_limit: resq 1
    .user_page:   resq 1
    .next:        resq 1
    .wait_key:    resq 1
    .process:     resq 1
    .id:          resq 1
    .joiner:      resq 1
    .status:      resq 1
    .segments:    resb sched_segments_size
    .cpu_mask:    resq 4
    .preemptions: resd 1
    .state:       resd 1
    .wait_kind:   resb 1
    .joined:       resb 1
    .cancelled:    resb 1
    .legacy_worker: resb 1
    .exit_reason:  resb 1
    alignb 8
endstruc

; Fifteen GPRs followed by normalized vector/error and the hardware frame.
%define SF_RDI       (8 * 8)
%define SF_RSI       (9 * 8)
%define SF_RAX       (14 * 8)
%define SF_RDX       (11 * 8)
%define SF_RCX       (12 * 8)
%define SF_VECTOR    (15 * 8)
%define SF_RIP       (17 * 8)
%define SF_CS        (18 * 8)
%define SF_FLAGS     (19 * 8)
%define SF_RSP       (20 * 8)
%define SF_SS        (21 * 8)
%define SF_SIZE      (22 * 8)

; Keep IRQ and syscall routing compatible with the legacy user roots.
%macro SCHED_JUMP_MANAGED 1
    push    rax
    mov     rax, cr3
    cmp     rax, jobs_roots
    jb      %%legacy
    cmp     rax, jobs_roots_end
    jae     %%legacy
    pop     rax
    jmp     %1
%%legacy:
    pop     rax
%endmacro
