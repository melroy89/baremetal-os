; Flat x86-64 program. Entry registers are rdi = argc and rsi = argv.
; argv[0] is the executable path and argv[argc] is null.
; Set rax to the syscall number and use int 0x80. Only rax changes on return.
%define USER_IMAGE_BASE      0x8000000000
%define USER_SYSCALL_VECTOR  0x80
; Optional flat-binary marker after a short jump over the marker.
%define USER_SCHED_MARKER    "BMSCHED1"

; rdi = buffer, rsi = byte count. Return bytes written or -1.
%define USER_SYS_WRITE       1
; edi = exit status. Return to the shell.
%define USER_SYS_EXIT        2
; rdi = path bytes, rsi = length without NUL, rdx = initial byte offset.
; Return the sole handle, USER_OFFSET_ERROR, or -1 for other errors.
%define USER_SYS_OPEN_READ   3
; rdi = handle, rsi = stack buffer, rdx = count up to USER_READ_MAX.
; Return bytes read, 0 at EOF, or -1 on error. An I/O error closes the file.
%define USER_SYS_READ        4
; rdi = handle. Return 0 on success or -1.
%define USER_SYS_CLOSE       5

; Init maps a shared, writable work page and returns the lane count (1–4),
; or -1 if it cannot be mapped. Lane zero is the original program.
%define USER_SYS_WORKERS_INIT  6
%define USER_WORK_PAGE         (USER_IMAGE_BASE + 0x4000)
; rdi = entry offset in the image. Return 0, -1 on rejection or -2 if a
; dispatched worker could not be stopped. A worker starts with
; rdi = lane index, rsi = lane count, rdx = USER_WORK_PAGE. Exit is its only call.
%define USER_SYS_WORKERS_START 7
; Return 0 for a completed batch, -1 on failure or -2 if a wake was missed
; and the safely withdrawn batch can be retried locally.
%define USER_SYS_WORKERS_JOIN  8
; rdi = packed printable ASCII, esi = width, edx = height. Return 0 or -1.
%define USER_SYS_PRESENT_TEXT  9
%define USER_FRAME_WIDTH_MAX   79
%define USER_FRAME_HEIGHT_MAX  23

; Scheduler calls. Older kernels return -1 for these calls.
%define SCHED_SYS_YIELD 10
%define SCHED_SYS_SLEEP 11             ; rdi = absolute deadline in nanoseconds
%define SCHED_SYS_TIME  12             ; Return monotonic nanoseconds.
%define SCHED_SYS_WAIT  13             ; rdi = work-page offset, esi = expected
%define SCHED_SYS_WAKE  14             ; rdi = work-page offset, wake all
%define SCHED_SYS_JOIN  15             ; rdi = thread ID in the caller's process
%define SCHED_SYS_CANCEL 16            ; rdi = thread ID in the caller's process
%define SCHED_SYS_SPAWN 17             ; rdi = image entry offset, rsi = argument
; rdi = writable stack buffer, rsi = count up to USER_READ_MAX.
; Return bytes read, 0 at EOF, or -1 on error.
%define USER_SYS_READ_STDIN   18

%define USER_FILE_HANDLE     1
%define USER_READ_MAX        512
%define USER_OFFSET_ERROR    -2
