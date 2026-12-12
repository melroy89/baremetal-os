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

; Versioned executables use the same read-only layout for ordinary jobs
; and terminal applications. The entry and thread offsets include the header.
%define USER_EXEC_MAGIC     'BMEXEC01'
%define USER_EXEC_BASE      (USER_IMAGE_BASE + 0x10000)
%define USER_EXEC_SLOT      ((USER_EXEC_BASE - USER_IMAGE_BASE) / 4096)
%define USER_EXEC_MAX       65536
%define USER_EXEC_HEADER    16
%define USER_EXEC_JOB       0
%define USER_EXEC_TERMINAL  1
%macro USER_EXEC 2                       ; flags, entry label
    org USER_EXEC_BASE
    dq USER_EXEC_MAGIC
    dd %1, %2 - $$
%endmacro

; Original terminal-only format. Entry follows the eight-byte signature.
%define USER_TUI_MAGIC 'BMTEXT01'
%define USER_TUI_BASE USER_EXEC_BASE
%define USER_TUI_MAX USER_EXEC_MAX
%define USER_HEAP_BASE (USER_IMAGE_BASE + 0x40000000)
%define USER_SYS_GROW 19          ; Map one zeroed page, return address or -1.
%define USER_SYS_KEY 20           ; Wait for one decoded key.
%define USER_SYS_CURSOR 21        ; edi = column 0..79, esi = row 0..23.
%define USER_SYS_REPLACE 22       ; rdi/rsi = path/bytes, rdx/rcx = heap payload/bytes.
                                 ; 0 saved, -2 read-only, -3 capacity, -1 other error.
%define USER_SYS_OPEN_TEXT 23     ; Like OPEN_READ, returns -3 for missing file.
%define USER_SYS_ROW 24           ; UTF-8 pointer/bytes, 78 ASCII cells in rdx, row in ecx.

; Decoded terminal input: ordinary bytes, navigation keys, or KEY_ALT + ASCII.
%define KEY_PAGE_UP     0x100
%define KEY_PAGE_DOWN   0x101
%define KEY_UP          0x102
%define KEY_DOWN        0x103
%define KEY_LEFT        0x104
%define KEY_RIGHT       0x105
%define KEY_HOME        0x106
%define KEY_END         0x107
%define KEY_DELETE      0x108
%define KEY_ALT         0x200
%define KEY_TERMINAL_BREAK 28     ; Ctrl+backslash is handled by the kernel.
