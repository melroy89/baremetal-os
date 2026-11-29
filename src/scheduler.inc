; Single-CPU scheduler fixture interface.
%define SCHED_SYS_YIELD 10
%define SCHED_SYS_SLEEP 11             ; rdi = absolute deadline in nanoseconds
%define SCHED_SYS_TIME  12
%define SCHED_SYS_WAIT  13             ; rdi = work-page offset, esi = expected
%define SCHED_SYS_WAKE  14             ; rdi = work-page offset, wake all
%define SCHED_SYS_JOIN  15             ; rdi = thread ID in the caller's process
%define SCHED_SYS_CANCEL 16            ; rdi = thread ID in the caller's process
%define SCHED_CANCELLED 0x201

%define SCHED_READY       1
%define SCHED_RUNNING     2
%define SCHED_BLOCKED     3
%define SCHED_RETIRING    4
%define SCHED_RECLAIMABLE 5
%define SCHED_WAIT_SLEEP 1
%define SCHED_WAIT_WORD  2
%define SCHED_WAIT_JOIN  3

struc sched_process
    .work_page: resq 1
    .wait_refs: resq 1
    .closing:   resb 1
    alignb 8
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
    alignb 8
endstruc

; Fifteen GPRs followed by normalized vector/error and the hardware frame.
%define SF_RDI       (8 * 8)
%define SF_RSI       (9 * 8)
%define SF_RAX       (14 * 8)
%define SF_VECTOR    (15 * 8)
%define SF_RIP       (17 * 8)
%define SF_CS        (18 * 8)
%define SF_FLAGS     (19 * 8)
%define SF_RSP       (20 * 8)
%define SF_SS        (21 * 8)
%define SF_SIZE      (22 * 8)
