; Flat x86-64 program. Entry registers are rdi = argc and rsi = argv.
; argv[0] is the executable path and argv[argc] is null.
; Set rax to the syscall number and use int 0x80. Only rax changes on return.
%define USER_IMAGE_BASE      0x8000000000
%define USER_SYSCALL_VECTOR  0x80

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

%define USER_FILE_HANDLE     1
%define USER_READ_MAX        512
%define USER_OFFSET_ERROR    -2
