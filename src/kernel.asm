; Kernel entry and built-in console commands.
bits 64
default rel

%include "os_constants.inc"
%include "build_id.inc"
%include "kernel_config.inc"

%define BOOT_LOG_CAPACITY 4
%define COMMAND_ARGS 1
%define COMMAND_DURING_IO 2
%define COMMAND_PROGRAM 4
%define COMMAND_SIZE 40
%define COMMAND_SINGLE_PATH 8

extern g_mb_magic
extern g_mb_info, g_boot_native_uefi
extern g_smp_total_cpus
extern g_smp_online_cpus
extern smp_stack_pages
extern serial_init
%if !CONFIG_SERIAL_ONLY
extern vga_clear
%endif
%if CONFIG_FRAMEBUFFER_CONSOLE
extern framebuffer_init
%endif
extern console_putc
extern console_clear, command_wrap
extern console_write_cstr
extern console_input_init, acpi_power_init, acpi_power_take
extern console_readline, console_cancel_end
extern mmio_init
extern timer_init
extern timer_ns
extern smp_init
extern memory_usable_bytes
extern memory_map_print
extern pages_managed
extern pages_free
extern str_eq
extern write_u64
extern qemu_shutdown
extern qemu_reboot, reboot_requested
extern cpu_pm_init
%if CONFIG_CPU_FREQUENCY
extern command_clock
%endif
%if CONFIG_CPU_BOOST
extern command_turbo
%endif
extern command_cpu
extern command_crc32, command_crc32range
extern command_lspci
extern command_disk
extern command_history
extern command_net, command_ping, command_tftp, command_http
extern dhcp_start, net_boot_probe
extern vfs_shutdown, net_shutdown
extern block_shutdown
extern ramfs_mount, ramfs_lookup
extern command_ls, command_cat, command_rm, command_cd, command_pwd
extern command_touch, command_cp, command_mkdir, command_mv, command_ln, command_readlink, command_stat, command_truncate
extern command_mount, command_umount
extern command_df
extern command_echo
extern launch_program_path, split_pipeline, launch_pipeline, copy_operand, user_file_open_at, redirect_target, background_operator
extern command_jobs, command_fg, command_kill
extern jobs_shutdown, jobs_drain_io

section .text
global kernel_main, prompt
global print_cpu_counts
global shell_program_lookup, shell_app_open

kernel_main:
    sub     rsp, 8
    call    serial_init
%if CONFIG_FRAMEBUFFER_CONSOLE
    call    framebuffer_init
%endif
%if !CONFIG_SERIAL_ONLY
    mov     edi, VGA_ATTR_GREY
    call    vga_clear
%endif

    cmp     dword [rel g_mb_magic], MB_BOOTLOADER_MAGIC
    jne     .bad_boot
    lea     rdi, [rel event_multiboot]
    cmp     byte [rel g_boot_native_uefi], 0
    je      .record_handoff
    lea     rdi, [rel event_native_uefi]
.record_handoff:
    call    record_boot_event
    call    timer_init
    call    mmio_init
    lea     rdi, [rel event_timer]
    call    record_boot_event
    call    cpu_pm_init
    mov     edi, [rel g_mb_info]
    call    smp_init
    ; Controller scratchpads come from the low page pool set up by smp_init.
%if CONFIG_USB_KEYBOARD || CONFIG_USB_ECM
    extern g_tsc_hz, xhci_init
    mov rax, [rel g_tsc_hz]
    xor edx, edx
    mov ecx, 1000000
    div rcx
    mov edi, eax
%if CONFIG_USB_KEYBOARD
    extern usb2ps2_init
    call usb2ps2_init
    extern usb_input_active
    test eax, eax
    setnz byte [rel usb_input_active]
%else
    call xhci_init
%endif
%endif
    mov     edi, [rel g_mb_info]
    call    ramfs_mount
    mov     eax, [rel g_smp_online_cpus]
    mov     [rel boot_cpus_started], eax
    mov     eax, [rel g_smp_total_cpus]
    mov     [rel boot_cpus_total], eax
    lea     rdi, [rel event_smp]
    call    record_boot_event
    call    console_input_init
    call    acpi_power_init
    lea     rdi, [rel event_console]
    call    record_boot_event

    ; The DHCP state machine starts only after the NIC and PIC are ready.
    ; Explicit network commands can report and retry initialization errors.
%if CONFIG_DHCP_BOOT
    mov     byte [rel net_boot_probe], 1
    call    dhcp_start
    mov     byte [rel net_boot_probe], 0
%endif
    lea     rdi, [rel welcome]
    call    console_write_cstr
    lea     rdi, [rel startup_name]
    call    ramfs_lookup
    test    rax, rax
    jz      .prompt
    lea     rdi, [rel startup_path]
    call    command_source

.prompt:
    xor     eax, eax
    xchg    al, [rel reboot_requested]
    test    al, al
    jz      .power_check
    call    command_reboot
.power_check:
    call    acpi_power_take
    test    eax, eax
    jnz     .halt
    lea     rdi, [rel line_buffer]
    mov     esi, LINE_BUF_SIZE
    call    console_readline
    push    rax
    call    acpi_power_take
    test    eax, eax
    pop     rax
    jnz     .halt
    cmp     rax, -3
    je      .prompt
    cmp     rax, LINE_TOO_LONG
    je      .too_long
    test    rax, rax
    jns     .line_ready
.halt:
    call    command_halt
    jmp     .prompt
.line_ready:
    mov     rsi, rax
    lea     rdi, [rel line_buffer]
    call    shell_dispatch_line
    jmp     .prompt

.too_long:
    lea     rdi, [rel command_too_long]
    call    console_write_cstr
    jmp     .prompt

.bad_boot:
    lea     rdi, [rel bad_boot]
    call    console_write_cstr
    jmp     qemu_shutdown

; rdi = mutable, NUL-terminated line, rsi = length. Return pending Ctrl+C.
shell_dispatch_line:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    test    rsi, rsi
    jz      .command_done

    ; Trim padding before checking built-ins or explicit program paths.
    mov     r12, rdi
    lea     rcx, [rdi + rsi]
.trim_end:
    cmp     byte [rcx - 1], ' '
    jne     .trim_start
    dec     rcx
    mov     byte [rcx], 0
    cmp     rcx, r12
    je      .command_done
    jmp     .trim_end
.trim_start:
    cmp     byte [r12], ' '
    jne     .command
    inc     r12
    jmp     .trim_start
.command:
    mov     rdi, r12
    cmp     byte [rdi], '/'
    jne     .time_check
    inc     rdi
.time_check:
    cmp     dword [rdi], 'time'
    jne     .parse_operators
    cmp     byte [rdi + 4], 0
    je      .time_command
    cmp     byte [rdi + 4], ' '
    jne     .parse_operators
.time_command:
    mov     qword [rel redirect_target], 0
    mov     byte [rel background_operator], 0
    add     rdi, 4
.time_spaces:
    cmp     byte [rdi], ' '
    jne     .time_invoke
    inc     rdi
    jmp     .time_spaces
.time_invoke:
    ; time owns nested dispatch cleanup and returns its cancellation result.
    call    command_time
    jmp     .command_return
.parse_operators:
    mov     rdi, r12
    call    split_pipeline
    jc      .bad_pipe
    test    rax, rax
    jnz     .early_pipeline
    cmp     qword [rel redirect_target], 0
    jne     .early_program
    jmp     .plain_command
.early_pipeline:
    mov     r14, r12
    jmp     .pipeline
.early_program:
    mov     rdi, r12
    cmp     byte [rdi], '/'
    jne     .echo_check
    inc     rdi
.echo_check:
    cmp     dword [rdi], 'echo'
    jne     .stream_redirect
    cmp     byte [rdi + 4], 0
    je      .plain_command
    cmp     byte [rdi + 4], ' '
    je      .plain_command
.stream_redirect:
    mov     r14, r12
    jmp     .launch_path
.plain_command:
    mov     r14, r12                   ; Keep the leading slash for path lookup.
    cmp     byte [r12], '/'
    jne     .lookup
    inc     r12
.lookup:
    mov     rdi, r12
    call    shell_command_end
    mov     r13, rsi
    mov     r15b, al                   ; Restore this separator on a built-in miss.
    mov     byte [r13], 0
    mov     rdi, r12
    call    shell_command_lookup
    mov     rbx, rax
    test    rbx, rbx
    jz      .program_line
    test    byte [rbx + 16], COMMAND_PROGRAM
    jnz     .program_line
    cmp     r15b, '>'
    jne     .separator
    lea     rax, [rel command_echo]
    cmp     [rbx + 8], rax
    jne     .unknown
    mov     [r13], r15b
    jmp     .arguments
.separator:
    test    r15b, r15b
    jz      .arguments
.skip_space:
    inc     r13
    cmp     byte [r13], ' '
    je      .skip_space
.arguments:
    cmp     byte [r13], 0
    je      .invoke
    test    byte [rbx + 16], COMMAND_ARGS
    je      .unknown
.invoke:
    cmp     byte [rel background_operator], 0
    jne     .bad_pipe
    test    byte [rbx + 16], COMMAND_DURING_IO
    jnz     .handler
    call    shell_drain_io
    test    rax, rax
    jnz     .command_done
.handler:
    mov     rdi, r13
    test    byte [rbx + 16], COMMAND_SINGLE_PATH
    jz      .call_handler
    cmp     byte [rdi], 0
    je      .call_handler
    call    copy_operand
    jc      .bad_operand
    cmp     byte [rsi], 0
    jne     .bad_operand
.call_handler:
    call    [rbx + 8]
.command_done:
    call    console_cancel_end
.command_return:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

.program_line:
    mov     [r13], r15b
    ; Restore the command separator before decoding native app arguments.
    mov     rdi, r14
    call    split_pipeline
    jc      .bad_pipe
    test    rax, rax
    jnz     .pipeline
.launch_path:
    call    shell_drain_io
    test    rax, rax
    jnz     .command_done
    mov     rdi, r14
    call    launch_program_path
    jmp     .command_done

.pipeline:
    mov     r13, rax
    call    shell_drain_io
    test    rax, rax
    jnz     .command_done
    mov     rdi, r14
    mov     rsi, r13
    call    launch_pipeline
    jmp     .command_done

.bad_operand:
    lea     rdi, [rel operand_usage]
    call    console_write_cstr
    jmp     .command_done
.bad_pipe:
    lea     rdi, [rel bad_pipe_text]
    call    console_write_cstr
    jmp     .command_done

.unknown:
    lea     rdi, [rel unknown]
    call    console_write_cstr
    jmp     .command_done

%include "source.inc"
%include "shell_workspace.inc"

; Return the first command separator in al and its address in rsi.
shell_command_end:
    mov     rsi, rdi
.next:
    mov     al, [rsi]
    test    al, al
    jz      .done
    cmp     al, ' '
    je      .done
    cmp     al, '>'
    je      .done
    inc     rsi
    jmp     .next
.done:
    ret

; Return the command table entry for a NUL-terminated name, or zero.
shell_command_lookup:
    sub     rsp, 8
    mov     rdx, rdi
    lea     rcx, [rel commands]
.next:
    mov     rsi, [rcx]
    test    rsi, rsi
    jz      .missing
    mov     rdi, rdx
    call    str_eq
    test    eax, eax
    jnz     .found
    add     rcx, COMMAND_SIZE
    jmp     .next
.found:
    mov     rax, rcx
    add     rsp, 8
    ret
.missing:
    xor     eax, eax
    add     rsp, 8
    ret

; Return the embedded program address and size, or zero for a missing name.
shell_program_lookup:
    cmp     byte [rdi], '/'
    jne     .lookup
    inc     rdi
.lookup:
    sub     rsp, 8
    call    shell_command_lookup
    add     rsp, 8
    test    rax, rax
    jz      .done
    mov     rdx, [rax + 24]
    test    rdx, rdx
    jnz     .descriptor
    test    byte [rax + 16], COMMAND_PROGRAM
    jz      .missing
    mov     rdx, [rax + 8]
.descriptor:
    mov     rax, rdx
    mov     rdx, [rax + 8]
    mov     rax, [rax]
.done:
    ret
.missing:
    xor     eax, eax
    ret

command_help:
    lea     rdi, [rel help_text]
    jmp     console_write_cstr

command_info:
    sub     rsp, 8
    lea     rdi, [rel info_text]
    call    console_write_cstr
    mov     edi, [rel g_smp_online_cpus]
    mov     esi, [rel g_smp_total_cpus]
    call    print_cpu_counts
    lea     rdi, [rel ap_stack_text]
    call    console_write_cstr
    call    smp_stack_pages
    mov     edi, eax
    call    write_u64
    mov     edi, 10
    call    console_putc
    lea     rdi, [rel memory_text]
    call    console_write_cstr
    mov     edi, [rel g_mb_info]
    call    memory_usable_bytes
    shr     rax, 20
    mov     rdi, rax
    call    write_u64
    lea     rdi, [rel mib_text]
    add     rsp, 8
    jmp     console_write_cstr

; Print started and detected CPU counts passed in edi and esi.
print_cpu_counts:
    push    rbx
    mov     ebx, edi
    push    rsi
    sub     rsp, 8
    lea     rdi, [rel cpu_count_text]
    call    console_write_cstr
    mov     edi, ebx
    call    write_u64
    mov     edi, '/'
    call    console_putc
    mov     edi, [rsp + 8]
    call    write_u64
    mov     edi, 10
    add     rsp, 16
    pop     rbx
    jmp     console_putc

command_memmap:
    mov     edi, [rel g_mb_info]
    jmp     memory_map_print

command_mem:
    sub     rsp, 8
    lea     rdi, [rel pages_text]
    call    console_write_cstr
    mov     rdi, [rel pages_managed]
    call    write_u64
    lea     rdi, [rel pages_managed_text]
    call    console_write_cstr
    mov     rdi, [rel pages_managed]
    sub     rdi, [rel pages_free]
    call    write_u64
    lea     rdi, [rel pages_used_text]
    call    console_write_cstr
    mov     rdi, [rel pages_free]
    call    write_u64
    lea     rdi, [rel pages_free_text]
    add     rsp, 8
    jmp     console_write_cstr

command_version:
    lea     rdi, [rel version_text]
    jmp     console_write_cstr

command_reboot:
    sub     rsp, 8
    call    jobs_drain_io
    call    vfs_shutdown
    test    rax, rax
    jnz     power_error
    call    jobs_shutdown
    lea     rdi, [rel reboot_text]
    call    console_write_cstr
    call    net_shutdown
    call    block_shutdown
    call    qemu_reboot
    lea     rdi, [rel reboot_failed]
    add     rsp, 8
    jmp     console_write_cstr

record_boot_event:
    mov     eax, [rel boot_log_count]
    cmp     eax, BOOT_LOG_CAPACITY
    jae     .done
    lea     rdx, [rel boot_log]
    mov     [rdx + rax * 8], rdi
    inc     dword [rel boot_log_count]
.done:
    ret

command_log:
    push    rbx
    push    r12
    sub     rsp, 8
    lea     rdi, [rel log_text]
    call    console_write_cstr
    lea     r12, [rel boot_log]
    xor     ebx, ebx
.next:
    cmp     ebx, [rel boot_log_count]
    jae     .counts
    mov     rdi, [r12 + rbx * 8]
    call    console_write_cstr
    inc     ebx
    jmp     .next
.counts:
    mov     edi, [rel boot_cpus_started]
    mov     esi, [rel boot_cpus_total]
    add     rsp, 8
    pop     r12
    pop     rbx
    jmp     print_cpu_counts

command_uptime:
    sub     rsp, 8
    lea     rdi, [rel uptime_text]
    call    console_write_cstr
    call    timer_ns
    xor     edx, edx
    mov     ecx, 1000000
    div     rcx
    mov     rdi, rax
    call    write_u64
    lea     rdi, [rel milliseconds_text]
    add     rsp, 8
    jmp     console_write_cstr

command_halt:
    sub     rsp, 8
    call    jobs_drain_io
    call    vfs_shutdown
    test    rax, rax
    jnz     power_error
    call    jobs_shutdown
    lea     rdi, [rel poweroff_text]
    call    console_write_cstr
    call    net_shutdown
    call    block_shutdown
    jmp     qemu_shutdown

power_error:
    mov     rdi, rax
    add     rsp, 8
    jmp     console_write_cstr

section .rodata
bad_pipe_text: db "Usage: PROGRAM [ARGS] [| PROGRAM [ARGS]] [> FILE | >> FILE]", 10, 0
welcome:           db "Bare Metal OS | x86-64", 10, "Type help for commands.", 10, 0
startup_path:      db "/ram/"
startup_name:      db "startup.sh", 0
prompt:            db CONSOLE_PROMPT, 0
operand_usage: db "Expected one path; quote names containing spaces.", 10, 0
unknown:           db "Unknown command. Type help.", 10, 0
command_too_long:  db "Command too long.", 10, 0
bad_boot:          db "Invalid Multiboot bootloader magic.", 10, 0

%macro help_row 2
    %strlen %%label_length %1
    db %1
    times 10 - %%label_length db ' '
    db ' ', %2, 10
%endmacro

help_text:
    help_row "help",     "Show console commands"
    help_row "info",     "Show CPU and usable memory information"
    help_row "cpu",      "Show boot CPU capabilities and processors started"
%if CONFIG_CPU_FREQUENCY
    help_row "clock",    "Show TSC and sampled effective CPU frequency"
%endif
%if CONFIG_CPU_BOOST
    help_row "turbo",    "Show boost permission; turbo on|off changes all online cores"
%endif
    help_row "cpu ping", "Check which secondary CPUs respond"
    help_row "mem",      "Show pages managed, used and free by the kernel"
    help_row "memmap",   "Show the Multiboot memory map"
    help_row "lspci",    "List PCI devices (--all checks every function)"
    help_row "disk list", "List disks and identify filesystems on GPT partitions"
    help_row "disk",     "Inspect a disk or check and repair FAT32"
    help_row "net",      "Configure IPv4 or inspect Ethernet frames"
    help_row "ping HOST", "Send an IPv4 echo request"
    help_row "http get", "Download an HTTP URL to /ram or a mounted disk"
    help_row "tftp",     "Transfer files to or from /ram and mounted disks"
    help_row "ls [PATH]", "List a directory or show mounts at /"
    help_row "cd PATH", "Change the current directory"
    help_row "pwd", "Print the current directory"
    help_row "df", "Show disk filesystem space"
    help_row "mount",    "List volumes or autodetect FAT32 and ext2 on diskNpM"
    db "           Options -o ro and -t fat32 or -t ext2", 10
    help_row "umount",   "Unmount the volume at /NAME"
    help_row "cat PATH", "Print a file"
    help_row "time",     "Measure elapsed time (time COMMAND)"
    help_row "source",   "Run commands from a file (source PATH)"
    help_row "crc32 FILE", "Show a file's CRC-32 checksum"
    help_row "crc32range", "Checksum a file byte range"
    help_row "echo",     "Print text, overwrite (>) or append (>>) to a file"
    help_row "cp SRC DST", "Copy a file"
    help_row "mv SRC DST", "Rename or move a disk entry"
    help_row "ln", "Create an ext2 hard or symbolic link"
    help_row "readlink", "Print an ext2 symbolic link target"
    help_row "truncate", "Set the length of an ext2 regular file"
    help_row "stat PATH", "Show ext2 inode metadata"
    help_row "touch PATH", "Create an empty file if it does not exist"
    help_row "mkdir PATH", "Create a FAT32 or ext2 directory"
    help_row "rm PATH",  "Remove a file or an empty directory"
    help_row "wc",       "Count lines, words and bytes in a file or pipe"
%if CONFIG_TINY_C
    help_row "tinyc",   "Compile and run C source or save a Tiny C executable"
%endif
    help_row "grep",     "Print lines containing literal text"
    help_row "uptime",   "Show time since boot"
    help_row "log",      "Show boot milestones"
    help_row "history",  "Show recent console commands"
    help_row "jobs",     "List background jobs started with PATH &"
    help_row "fg ID",    "Bring a job to the foreground"
    help_row "kill ID",  "Cancel a job and its threads"
    help_row "version",  "Show the kernel version and build identifier"
    help_row "wrap",     "Word wrapping on|off for display output"
    help_row "clear",    "Clear the console"
    help_row "reboot",   "Restart the machine"
    help_row "halt",     "Power off the machine (also quit or exit)"
    db 0
info_text:         db "Architecture: x86-64", 10, 0
cpu_count_text:    db "CPUs started: ", 0
ap_stack_text:     db "Secondary CPU stack pages: ", 0
memory_text:       db "Usable memory: ", 0
mib_text:          db " MiB", 10, 0
pages_text:        db "4 KiB pages: ", 0
pages_managed_text: db " managed, ", 0
pages_used_text:   db " used, ", 0
pages_free_text:   db " free", 10, 0
uptime_text:       db "Uptime: ", 0
milliseconds_text: db " ms", 10, 0
poweroff_text:     db "Powering off...", 10, 0
reboot_text:       db "Rebooting...", 10, 0
reboot_failed:     db "Reboot failed. Devices have already been shut down.", 10, 0
version_text:      db "Bare Metal OS 2.11.0 (x86-64)", 10, "Build: ", BUILD_ID, 10, 0
log_text:          db "Boot log", 10, 0
event_native_uefi: db "Native UEFI handoff accepted.", 10, 0
event_multiboot:   db "Multiboot handoff accepted.", 10, 0
event_timer:       db "Timer initialized.", 10, 0
event_smp:         db "CPU startup complete.", 10, 0
event_console:     db "Console input ready.", 10, 0

help_name:         db "help", 0
info_name:         db "info", 0
%if CONFIG_CPU_FREQUENCY
clock_name:        db "clock", 0
%endif
%if CONFIG_CPU_BOOST
turbo_name:        db "turbo", 0
%endif
cpu_name:          db "cpu", 0
mem_name:          db "mem", 0
memmap_name:       db "memmap", 0
lspci_name:        db "lspci", 0
disk_name:         db "disk", 0
df_name:           db "df", 0
net_name:          db "net", 0
ping_name:         db "ping", 0
http_name:         db "http", 0
tftp_name:         db "tftp", 0
ls_name:           db "ls", 0
cd_name:           db "cd", 0
pwd_name:          db "pwd", 0
mount_name:        db "mount", 0
umount_name:       db "umount", 0
cat_name:          db "cat", 0
time_name: db "time", 0
source_name:       db "source", 0
crc32_name:        db "crc32", 0
crc32range_name:   db "crc32range", 0
echo_name:         db "echo", 0
wc_name:           db "wc", 0
grep_name:         db "grep", 0
rm_name:           db "rm", 0
cp_name:           db "cp", 0
mv_name:           db "mv", 0
ln_name:           db "ln", 0
readlink_name:     db "readlink", 0
stat_name:         db "stat", 0
truncate_name:     db "truncate", 0
touch_name:        db "touch", 0
mkdir_name:        db "mkdir", 0
uptime_name:       db "uptime", 0
log_name:          db "log", 0
history_name:      db "history", 0
version_name:      db "version", 0
wrap_name:         db "wrap", 0
clear_name:        db "clear", 0
reboot_name:       db "reboot", 0
halt_name:         db "halt", 0
jobs_name:         db "jobs", 0
fg_name:           db "fg", 0
kill_name:         db "kill", 0
quit_name:         db "quit", 0
exit_name:         db "exit", 0

echo_image: incbin "stream-echo"
echo_image_end:
cat_image: incbin "stream-cat"
cat_image_end:
crc32_image: incbin "stream-crc32"
crc32_image_end:

wc_image:
    incbin "wc"
wc_image_end:
grep_image:
    incbin "grep"
grep_image_end:

global tinyc_image, tinyc_image_end
tinyc_image:
%if CONFIG_TINY_C
    incbin "tinyc"
%endif
tinyc_image_end:

align 8
%if CONFIG_TINY_C
tinyc_name: db "tinyc", 0
align 8
tinyc_program: dq tinyc_image, tinyc_image_end - tinyc_image
%endif
echo_program: dq echo_image, echo_image_end - echo_image
cat_program: dq cat_image, cat_image_end - cat_image
crc32_program: dq crc32_image, crc32_image_end - crc32_image
wc_program: dq wc_image, wc_image_end - wc_image
grep_program: dq grep_image, grep_image_end - grep_image

commands:
    ; Name, handler/descriptor, flags, stream descriptor, completion profile.
    ; Only handlers independent
    ; of VFS and block state may execute while a file request is suspended.
    dq help_name, command_help, COMMAND_DURING_IO, 0, 0
    dq info_name, command_info, COMMAND_DURING_IO, 0, 0
    dq cpu_name, command_cpu, 1, 0, 0
%if CONFIG_CPU_FREQUENCY
    dq clock_name, command_clock, 0, 0, 0
%endif
%if CONFIG_CPU_BOOST
    dq turbo_name, command_turbo, COMMAND_ARGS, 0, 0
%endif
    dq mem_name, command_mem, COMMAND_DURING_IO, 0, 0
    dq memmap_name, command_memmap, COMMAND_DURING_IO, 0, 0
    dq lspci_name, command_lspci, 1, 0, 0
    dq disk_name, command_disk, 1, 0, complete_disk
    dq df_name, command_df, COMMAND_ARGS, 0, complete_df
    dq net_name, command_net, 1, 0, complete_net
    dq ping_name, command_ping, 1, 0, 0
    dq http_name, command_http, COMMAND_ARGS, 0, complete_http
    dq tftp_name, command_tftp, 1, 0, complete_tftp
    dq ls_name, command_ls, 1 | COMMAND_SINGLE_PATH, 0, complete_ls
    dq cd_name, command_cd, 1 | COMMAND_SINGLE_PATH, 0, complete_directory
    dq pwd_name, command_pwd, 0, 0, 0
    dq mount_name, command_mount, 1, 0, complete_partition
    dq umount_name, command_umount, 1 | COMMAND_SINGLE_PATH, 0, complete_mounts
    dq cat_name, command_cat, 1 | COMMAND_SINGLE_PATH, cat_program, complete_file
    ; Source owns its interruptible drain. A nested call rejects before I/O.
    dq time_name, command_time, COMMAND_ARGS | COMMAND_DURING_IO, 0, complete_time
    dq source_name, command_source, COMMAND_ARGS | COMMAND_DURING_IO, 0, complete_file
    dq crc32_name, command_crc32, 1 | COMMAND_SINGLE_PATH, crc32_program, complete_file
    dq crc32range_name, command_crc32range, 1, 0, complete_range
    dq echo_name, command_echo, 1, echo_program, complete_echo
    dq wc_name, wc_program, COMMAND_PROGRAM, 0, complete_wc
    dq grep_name, grep_program, COMMAND_PROGRAM, 0, complete_grep
%if CONFIG_TINY_C
    dq tinyc_name, tinyc_program, COMMAND_PROGRAM, 0, 0
%endif
    dq cp_name, command_cp, 1, 0, complete_two
    dq mv_name, command_mv, 1, 0, complete_two
    dq ln_name, command_ln, 1, 0, complete_link
    dq readlink_name, command_readlink, 1 | COMMAND_SINGLE_PATH, 0, complete_ext_path
    dq stat_name, command_stat, 1 | COMMAND_SINGLE_PATH, 0, complete_ext_path
    dq truncate_name, command_truncate, 1, 0, complete_truncate
    dq touch_name, command_touch, 1 | COMMAND_SINGLE_PATH, 0, complete_file
    dq mkdir_name, command_mkdir, 1 | COMMAND_SINGLE_PATH, 0, complete_directory
    dq rm_name, command_rm, 1 | COMMAND_SINGLE_PATH, 0, complete_file
    dq uptime_name, command_uptime, COMMAND_DURING_IO, 0, 0
    dq log_name, command_log, COMMAND_DURING_IO, 0, 0
    dq history_name, command_history, COMMAND_DURING_IO, 0, 0
    dq jobs_name, command_jobs, COMMAND_DURING_IO, 0, 0
    dq fg_name, command_fg, COMMAND_ARGS | COMMAND_DURING_IO, 0, 0
    dq kill_name, command_kill, COMMAND_ARGS | COMMAND_DURING_IO, 0, 0
    dq version_name, command_version, COMMAND_DURING_IO, 0, 0
    dq wrap_name, command_wrap, COMMAND_ARGS | COMMAND_DURING_IO, 0, 0
    dq clear_name, console_clear, COMMAND_DURING_IO, 0, 0
    dq reboot_name, command_reboot, COMMAND_DURING_IO, 0, 0
    dq halt_name, command_halt, COMMAND_DURING_IO, 0, 0
    dq quit_name, command_halt, COMMAND_DURING_IO, 0, 0
    dq exit_name, command_halt, COMMAND_DURING_IO, 0, 0
    dq 0

section .bss
alignb 8
boot_log:          resq BOOT_LOG_CAPACITY
boot_log_count:    resd 1
boot_cpus_started: resd 1
boot_cpus_total:   resd 1
line_buffer:       resb LINE_BUF_SIZE
%include "completion.inc"
