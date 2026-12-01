; Disk filesystem usage. Only the foreground shell owns these buffers.
section .text
global command_df
extern ext_space, fat_space, ext_lookup_entry, fat_lookup_entry, format_u64

command_df:
    push    rbp
    push    rbx
    push    r12
    mov     byte [rel df_human], 0
    xor     ebx, ebx                    ; After --, the next word is a path.
    call    console_cancel_begin
    test    rax, rax
    jnz     .error
.arg:
    cmp     byte [rdi], 0
    je      .all
    call    copy_operand
    jc      .usage
    test    ebx, ebx
    jnz     .path
    cmp     byte [rdi], '-'
    jne     .path
    cmp     byte [rdi + 1], 0
    je      .usage
    cmp     byte [rdi + 2], 0
    jne     .usage
    cmp     word [rdi], '--'
    je      .end_options
    cmp     word [rdi], '-h'
    jne     .usage
    mov     byte [rel df_human], 1
    jmp     .next
.end_options:
    inc     ebx
.next:
    mov     rdi, rsi
    jmp     .arg
.path:
    cmp     byte [rsi], 0
    jne     .usage
    mov     esi, PATH_EXIST
    call    resolve_path
    test    rax, rax
    jnz     .error
    call    work_location
    test    rax, rax
    jz      .root
    cmp     rax, RAM_MOUNT
    je      .ram
    mov     rbp, rax
    call    df_heading
    call    df_row
    jmp     .done
.all:
    lea     rbp, [rel mounts]
    mov     r12d, VOLUME_MOUNT_COUNT
    xor     ebx, ebx
.mount:
    cmp     byte [rbp + mount_volume.mounted], 0
    je      .advance
    test    ebx, ebx
    jnz     .show
    call    df_heading
.show:
    inc     ebx
    call    df_row
    test    rax, rax                     ; Stop listing on Ctrl+C.
    jnz     .done
.advance:
    add     rbp, mount_volume_size
    dec     r12d
    jnz     .mount
    test    ebx, ebx
    jnz     .done
    lea     rax, [rel df_empty]
    jmp     .error
.root:
    lea     rax, [rel df_virtual]
    jmp     .error
.ram:
    lea     rax, [rel df_shared]
    jmp     .error
.usage:
    lea     rax, [rel df_usage]
.error:
    call    print_error
.done:
    pop     r12
    pop     rbx
    pop     rbp
    ret

df_heading:
    lea     rdi, [rel df_kib_heading]
    cmp     byte [rel df_human], 0
    je      console_write_cstr
    lea     rdi, [rel df_h_heading]
    jmp     console_write_cstr

df_row:
    push    r12
    push    r13
    push    r14
    lea     rdi, [rel df_buffer]
    mov     al, '/'
    stosb
    lea     rsi, [rbp + mount_volume.name]
.name:
    lodsb
    test    al, al
    jz      .pad
    stosb
    jmp     .name
.pad:
    mov     al, ' '
    stosb
    lea     rdx, [rel df_buffer + VOLUME_MOUNT_NAME_SIZE + 1]
    cmp     rdi, rdx
    jb      .pad
    cmp     byte [rbp + mount_volume.type], FS_EXT2
    je      .ext
    mov     eax, 'FAT3'
    stosd
    mov     al, '2'
    stosb
    mov     r12, rdi
    call    fat_space
    jmp     .result
.ext:
    mov     eax, 'ext2'
    stosd
    mov     al, ' '
    stosb
    mov     r12, rdi
    call    ext_space
.result:
    test    rax, rax
    jnz     .error
    mov     r13, rdx
    sub     r13, rcx                    ; Used = usable capacity - all free.
    mov     r14, r8                     ; Available excludes ext2 reserve.
    mov     rax, rdx
    mov     rdi, r12
    call    df_size
    mov     rax, r13
    call    df_size
    mov     rax, r14
    call    df_size
    add     r14, r13
    jz      .undefined
    imul    rax, r13, 100
    lea     rax, [rax + r14 - 1]
    xor     edx, edx
    div     r14
    mov     ecx, 4
    call    df_number
    mov     al, '%'
    stosb
    jmp     .print
.undefined:
    mov     eax, '    '
    stosd
    mov     al, '-'
    stosb
.print:
    mov     ax, 10
    stosw
    lea     rdi, [rel df_buffer]
    call    console_write_cstr
    xor     eax, eax
    jmp     .done
.error:
    mov     r13, rax
    mov     byte [r12], 0
    lea     rdi, [rel df_buffer]
    call    console_write_cstr
    mov     edi, ' '
    call    console_putc
    mov     rdi, r13
    call    console_write_cstr
    lea     rax, [rel interrupted_text]
    cmp     rax, r13
    sete    al
    movzx   eax, al
.done:
    pop     r14
    pop     r13
    pop     r12
    ret

; Append one right-aligned 12-character size field to rdi.
df_size:
    mov     ecx, 12
    cmp     byte [rel df_human], 0
    jne     .human
    add     rax, 1023
    shr     rax, 10
    jmp     df_number
.human:
    cmp     rax, 1024
    jae     .scaled
    dec     ecx
    call    df_number
    mov     al, 'B'
    stosb
    ret
.scaled:
    lea     r11, [rel df_units]
    mov     r9d, 1024
.unit:
    mov     rdx, r9
    shl     rdx, 10
    cmp     rax, rdx
    jb      .round
    add     r11, 4
    mov     r9, rdx
    jmp     .unit
.round:
    imul    rax, 10
    mov     rdx, r9
    shr     rdx, 1
    add     rax, rdx
    xor     edx, edx
    div     r9
    xor     edx, edx
    mov     ecx, 10
    div     rcx
    push    rdx
    mov     ecx, 7
    call    df_number
    pop     rdx
    mov     al, '.'
    stosb
    lea     eax, [rdx + '0']
    stosb
    mov     eax, [r11]
    stosw
    shr     eax, 16
    stosb
    ret

; Write a decimal field backwards, leaving rdi at the end.
df_number:
    mov     r10, rdi
    lea     rsi, [rdi + rcx]
    mov     rdi, rax
    call    format_u64
    mov     rcx, rsi
    sub     rcx, r10
    mov     rdi, r10
    mov     al, ' '
    rep     stosb
    add     rdi, rdx
    ret

section .rodata
%macro df_header 1
    db "Mounted on"
    times VOLUME_MOUNT_NAME_SIZE + 1 - 10 db ' '
    db "Type ", %1, " Use%", 10, 0
%endmacro
df_kib_heading: df_header "   Size(KiB)   Used(KiB)  Avail(KiB)"
df_h_heading:   df_header "        Size        Used       Avail"
df_units:       db "KiB",0,"MiB",0,"GiB",0,"TiB",0
df_empty:       db "No disk filesystems mounted.",10,0
df_virtual:     db "The virtual root has no disk capacity.",10,0
df_shared:      db "/ram shares kernel memory. Use mem for page counts.",10,0
df_usage:       db "Usage: df [-h] [--] [PATH]",10,0

section .bss
df_human:       resb 1
df_buffer:      resb VOLUME_MOUNT_NAME_SIZE + 64
