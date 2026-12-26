; Native UEFI loader for the generic Bare Metal OS kernel and optional RAM archive.
; PE layout, ELF loading and file helpers adapted from llm.asm (MIT).
; Firmware ABI: Microsoft x64, 32-byte shadow space, aligned calls.
bits 64
default rel
%include "os_constants.inc"
%include "uefi_handoff.inc"
%define ST_CONOUT 64
%define ST_BOOTSERVICES 96
%define ST_NUM_TABLES 104
%define ST_CONFIG_TABLE 112
%define CONOUT_OUTPUTSTRING 8
%define BS_ALLOCATE_PAGES 40
%define BS_FREE_PAGES 48
%define BS_GET_MEMORY_MAP 56
%define BS_ALLOCATE_POOL 64
%define BS_FREE_POOL 72
%define BS_HANDLE_PROTOCOL 152
%define BS_EXIT_BOOT_SERVICES 232
%define BS_SET_WATCHDOG 256
%define BS_LOCATE_PROTOCOL 320
%define LI_DEVICE_HANDLE 24
%define SFS_OPEN_VOLUME 8
%define FILE_OPEN 8
%define FILE_CLOSE 16
%define FILE_READ 32
%define FILE_GET_POSITION 48
%define FILE_SET_POSITION 56
%define MD_TYPE 0
%define MD_PHYS_START 8
%define MD_NUM_PAGES 24
%define ALLOC_MAX_ADDRESS 1
%define ALLOC_ADDRESS 2
%define EFI_LOADER_DATA 2
%define EFI_CONVENTIONAL 7
%define EFI_FILE_MODE_READ 1
%define EFI_LOAD_ERROR 0x8000000000000001
%define READ_SLICE (1 << 20)
%define KERNEL_MAX_FILE (16 << 20)
%define MAX_ALLOCATIONS 4              ; handoff, kernel, optional archive, trampoline
%define KERNEL_MIN_PADDR 0x100000
%define KERNEL_MAX_PADDR 0x1000000
%define IMAGE_BASE 0x10000000
%define SECT_ALIGN 0x1000
org 0
dos_header:
    db      'MZ'
    times 0x3C - ($ - $$) db 0
    dd      pe_header

pe_header:
    db      'PE', 0, 0
    dw      0x8664                      ; Machine: x86-64
    dw      3                           ; NumberOfSections
    dd      0, 0, 0                     ; TimeDateStamp, SymTab, NumSyms
    dw      opt_header_end - opt_header ; SizeOfOptionalHeader
    dw      0x0022                      ; EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE
opt_header:
    dw      0x020B                      ; PE32+
    db      0, 0
    dd      text_end - text_start       ; SizeOfCode
    dd      (data_end - data_start) + (reloc_end - reloc_start)
    dd      0                           ; SizeOfUninitializedData
    dd      efi_main                    ; AddressOfEntryPoint
    dd      text_start                  ; BaseOfCode
    dq      IMAGE_BASE
    dd      SECT_ALIGN                  ; SectionAlignment
    dd      SECT_ALIGN                  ; FileAlignment
    dw      0, 0, 0, 0, 0, 0
    dd      0                           ; Win32VersionValue
    dd      image_end                   ; SizeOfImage
    dd      text_start                  ; SizeOfHeaders
    dd      0                           ; CheckSum
    dw      10                          ; Subsystem: EFI_APPLICATION
    dw      0                           ; DllCharacteristics
    dq      0x100000, 0x1000, 0x100000, 0x1000
    dd      0                           ; LoaderFlags
    dd      16                          ; NumberOfRvaAndSizes
    dq      0, 0, 0, 0, 0               ; export, import, resource, exception, security
    dd      reloc_start, reloc_end - reloc_start ; [5] base relocations
    times 10 dq 0
opt_header_end:

    db      '.text', 0, 0, 0
    dd      text_end - text_start, text_start, data_start - text_start, text_start
    dd      0, 0
    dw      0, 0
    dd      0x60000020                  ; CODE | EXECUTE | READ

    db      '.data', 0, 0, 0
    dd      data_end - data_start, data_start, reloc_start - data_start, data_start
    dd      0, 0
    dw      0, 0
    dd      0xC0000040                  ; INITIALIZED_DATA | READ | WRITE

    db      '.reloc', 0, 0
    dd      reloc_end - reloc_start, reloc_start, image_end - reloc_start, reloc_start
    dd      0, 0
    dw      0, 0
    dd      0x42000040                  ; INITIALIZED_DATA | DISCARDABLE | READ

    align   SECT_ALIGN, db 0

; ============================================================================
; .text
; ============================================================================
text_start:

; Die on EFI error (RAX high bit set) with message %1
%macro DIE_IF_ERR 1
    test    rax, rax
    jns     %%ok
    mov     [rel g_last_status], rax
    lea     rcx, [rel %1]
    jmp     die
%%ok:
%endmacro

%macro DIE 1
    lea     rcx, [rel %1]
    jmp     die
%endmacro

%macro PRINT 1
    lea     rcx, [rel %1]
    call    print_str
%endmacro

efi_main:
    push    rbx
    push    rbp
    push    rsi
    push    rdi
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 0x58                   ; 8 pushes + 0x58 -> 16-byte aligned
    mov     [rel g_saved_rsp], rsp

    mov     [rel g_image], rcx
    mov     [rel g_st], rdx
    mov     rax, [rdx + ST_CONOUT]
    mov     [rel g_conout], rax
    mov     rax, [rdx + ST_BOOTSERVICES]
    mov     [rel g_bs], rax

    cld
    PRINT s_banner
    xor ecx, ecx
    xor edx, edx
    xor r8d, r8d
    xor r9d, r9d
    mov rax, [rel g_bs]
    call [rax + BS_SET_WATCHDOG]
    mov rcx, [rel g_image]
    lea rdx, [rel guid_loaded_image]
    lea r8, [rel g_loaded_image]
    mov rax, [rel g_bs]
    call [rax + BS_HANDLE_PROTOCOL]
    DIE_IF_ERR s_e_volume
    mov rax, [rel g_loaded_image]
    mov rcx, [rax + LI_DEVICE_HANDLE]
    lea rdx, [rel guid_sfs]
    lea r8, [rel g_sfs]
    mov rax, [rel g_bs]
    call [rax + BS_HANDLE_PROTOCOL]
    DIE_IF_ERR s_e_volume
    mov rcx, [rel g_sfs]
    lea rdx, [rel g_tmp_handle]
    call [rcx + SFS_OPEN_VOLUME]
    DIE_IF_ERR s_e_volume
    mov rax, [rel g_tmp_handle]
    mov [rel g_root], rax
    ; Persistent handoff storage must fit in Multiboot's 32-bit pointer fields.
    mov eax, HIGH_MMIO_BASE - 1
    mov [rel g_handoff], rax
    mov ecx, ALLOC_MAX_ADDRESS
    mov edx, EFI_LOADER_DATA
    mov r8d, HO_REGION_PAGES
    lea r9, [rel g_handoff]
    call allocate_pages
    DIE_IF_ERR s_e_handoff
    mov rdi, [rel g_handoff]
    mov ecx, HO_REGION_PAGES * 4096 / 8
    xor eax, eax
    rep stosq
    lea rcx, [rel guid_acpi20]
    call find_config_table
    test rax, rax
    jnz .rsdp
    lea rcx, [rel guid_acpi10]
    call find_config_table
.rsdp:
    mov [rel g_rsdp], rax
    call load_kernel
    call fill_handoff
    call load_initrd
    call setup_gop
    ; Reserve the real-mode AP trampoline while firmware is still active.
    mov qword [rel g_tmp_addr], TRAMP_BASE
    mov ecx, ALLOC_ADDRESS
    mov edx, EFI_LOADER_DATA
    mov r8d, 1
    lea r9, [rel g_tmp_addr]
    call allocate_pages
    DIE_IF_ERR s_e_tramp
    ; Close handles before taking the final memory-map snapshot.
    mov rcx, [rel g_root]
    mov qword [rel g_root], 0
    call [rcx + FILE_CLOSE]
    PRINT s_jump
    call get_mmap
    DIE_IF_ERR s_e_mmap
    mov r12d, 8
.ebs_try:
    mov rcx, [rel g_image]
    mov rdx, [rel g_mmap_key]
    mov rax, [rel g_bs]
    call [rax + BS_EXIT_BOOT_SERVICES]
    test rax, rax
    jz .ebs_ok
    dec r12d
    jz .dead
    ; Only GetMemoryMap and ExitBootServices follow a stale key.
    call get_mmap
    test rax, rax
    jnz .dead
    jmp .ebs_try
.dead:
    cli
    hlt
    jmp .dead
.ebs_ok:
    cli
    call convert_mmap
    mov rdi, [rel g_handoff]
    jmp [rel g_kentry]

die:
    mov rbx, rcx
    mov rsp, [rel g_saved_rsp]
    PRINT s_err
    mov rcx, rbx
    call print_str
    PRINT s_crlf
    ; Only reached before the first ExitBootServices attempt.
    call close_file
    mov rcx, [rel g_root]
    test rcx, rcx
    jz .pool
    call [rcx + FILE_CLOSE]
.pool:
    mov rcx, [rel g_kbuf]
    test rcx, rcx
    jz .pages
    mov rax, [rel g_bs]
    call [rax + BS_FREE_POOL]
.pages:
    mov rbx, [rel g_alloc_count]
    lea rsi, [rel g_allocations]
.release:
    test ebx, ebx
    jz .return
    dec ebx
    mov rcx, [rsi + rbx*8]
    mov rdx, [rsi + rbx*8 + MAX_ALLOCATIONS*8]
    mov rax, [rel g_bs]
    call [rax + BS_FREE_PAGES]
    jmp .release
.return:
    mov rax, EFI_LOAD_ERROR
    mov rsp, [rel g_saved_rsp]
    add rsp, 0x58
    pop r15
    pop r14
    pop r13
    pop r12
    pop rdi
    pop rsi
    pop rbp
    pop rbx
    ret

; Record only successful reservations. Firmware may try another boot option
; at the same physical addresses if this image fails to load.
allocate_pages:
    mov rax, EFI_LOAD_ERROR
    cmp qword [rel g_alloc_count], MAX_ALLOCATIONS
    jae .done
    sub rsp, 0x38
    mov [rsp + 0x20], r8
    mov [rsp + 0x28], r9
    mov rax, [rel g_bs]
    call [rax + BS_ALLOCATE_PAGES]
    test rax, rax
    js .out
    mov rcx, [rel g_alloc_count]
    lea rdx, [rel g_allocations]
    mov r8, [rsp + 0x28]
    mov r8, [r8]
    mov [rdx + rcx*8], r8
    mov r8, [rsp + 0x20]
    mov [rdx + rcx*8 + MAX_ALLOCATIONS*8], r8
    inc qword [rel g_alloc_count]
.out:
    add rsp, 0x38
.done:
    ret

; Load the generic kernel ELF64 at its fixed physical address.
; physical range of its PT_LOAD segments, copy/zero them, locate uefi_entry64.
; ----------------------------------------------------------------------------
load_kernel:
    push    rbx
    push    rsi
    push    rdi
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 0x20                   ; 7 pushes -> aligned after sub 0x20

    lea     rcx, [rel p_kernel]
    call    open_file
    test    rax, rax
    jnz     .opened
    DIE     s_e_kernel_open
.opened:
    mov     r12, rax
    mov     rcx, r12
    call    file_size
    mov     r13, rax
    cmp     r13, 64
    jb      .bad
    cmp     r13, KERNEL_MAX_FILE
    ja      .bad

    mov     ecx, EFI_LOADER_DATA
    mov     rdx, r13
    lea     r8, [rel g_tmp_u64]
    mov     rax, [rel g_bs]
    call    [rax + BS_ALLOCATE_POOL]
    DIE_IF_ERR s_e_oom
    mov     rax, [rel g_tmp_u64]
    mov     [rel g_kbuf], rax

    mov     rcx, r12
    mov     rdx, [rel g_kbuf]
    mov     r8, r13
    call    file_read
    DIE_IF_ERR s_e_kernel_read
    call    close_file

    mov     rsi, [rel g_kbuf]
    cmp     dword [rsi], 0x464C457F     ; "\x7FELF"
    jne     .bad
    cmp     byte [rsi + 5], 1           ; Little endian
    jne     .bad
    cmp     word [rsi + 16], 2          ; ET_EXEC, fixed physical addresses
    jne     .bad
    cmp     byte [rsi + 4], 2           ; ELFCLASS64
    jne     .bad
    cmp     word [rsi + 18], 0x3E       ; EM_X86_64
    jne     .bad
    movzx   eax, word [rsi + 54]        ; e_phentsize
    cmp     eax, 56
    jb      .bad
    mov     [rel g_phentsize], rax
    movzx   eax, word [rsi + 56]        ; e_phnum
    test    eax, eax
    jz      .bad
    mov     [rel g_phnum], rax
    imul    rax, [rel g_phentsize]
    add     rax, [rsi + 32]             ; phoff + phnum*phentsize
    jc      .bad
    cmp     rax, r13
    ja      .bad

    ; Pass 1: physical span of PT_LOAD segments, with bounds checks
    mov     r14, -1                     ; min paddr
    xor     r15d, r15d                  ; max paddr + memsz
    mov     rbx, [rsi + 32]
    add     rbx, rsi                    ; phdr cursor
    mov     rdi, [rel g_phnum]
.p1:
    cmp     dword [rbx], 1              ; PT_LOAD
    jne     .p1_next
    mov     rax, [rbx + 40]             ; memsz
    test    rax, rax
    jz      .p1_next
    mov     rcx, [rbx + 32]             ; filesz
    cmp     rcx, rax
    ja      .bad
    mov     rdx, [rbx + 8]              ; offset
    add     rdx, rcx
    jc      .bad
    cmp     rdx, r13
    ja      .bad
    mov     rdx, [rbx + 24]             ; paddr
    cmp     rdx, [rbx + 16]
    jne     .bad
    cmp     rdx, r14
    jae     .p1_min
    mov     r14, rdx
.p1_min:
    add     rdx, rax
    jc      .bad
    cmp     rdx, r15
    jbe     .p1_next
    mov     r15, rdx
.p1_next:
    add     rbx, [rel g_phentsize]
    dec     rdi
    jnz     .p1

    test    r15, r15
    jz      .bad
    and     r14, -4096
    add     r15, 4095
    and     r15, -4096
    cmp     r14, KERNEL_MIN_PADDR
    jb      .bad
    cmp     r15, KERNEL_MAX_PADDR
    ja      .bad
    mov     [rel g_kmin], r14
    mov     [rel g_kmax], r15

    ; Claim exactly [kmin, kmax) — the kernel is not relocatable
    mov     [rel g_tmp_addr], r14
    mov     ecx, ALLOC_ADDRESS
    mov     edx, EFI_LOADER_DATA
    mov     r8, r15
    sub     r8, r14
    shr     r8, 12
    lea     r9, [rel g_tmp_addr]
    call    allocate_pages
    DIE_IF_ERR s_e_kernel_range

    ; Zero the whole span (covers .bss), then copy file-backed bytes
    mov     rdi, r14
    mov     rcx, r15
    sub     rcx, r14
    xor     eax, eax
    rep     stosb

    mov     rsi, [rel g_kbuf]
    mov     rbx, [rsi + 32]
    add     rbx, rsi
    mov     r12, [rel g_phnum]
.p2:
    cmp     dword [rbx], 1
    jne     .p2_next
    mov     rcx, [rbx + 32]             ; filesz
    test    rcx, rcx
    jz      .p2_next
    mov     rdi, [rbx + 24]             ; paddr
    push    rsi
    add     rsi, [rbx + 8]              ; file offset
    rep     movsb
    pop     rsi
.p2_next:
    add     rbx, [rel g_phentsize]
    dec     r12
    jnz     .p2

    ; Locate the UEFI kernel header in the first 8 KiB of the image
    mov     rbx, r14
    lea     rdx, [r14 + 8192 - 24]
    cmp     rdx, r15
    jbe     .scan_lim_ok
    lea     rdx, [r15 - 24]
.scan_lim_ok:
    mov     rax, UEFI_KHDR_MAGIC
.hscan:
    cmp     rbx, rdx
    ja      .no_hdr
    cmp     [rbx], rax
    je      .hfound
    add     rbx, 4
    jmp     .hscan
.no_hdr:
    DIE     s_e_kernel_hdr
.hfound:
    cmp     dword [rbx + 16], UEFI_HANDOFF_VERSION
    jne     .no_hdr
    mov     rax, [rbx + 8]
    cmp     rax, r14
    jb      .no_hdr
    cmp     rax, r15
    jae     .no_hdr
    mov     [rel g_kentry], rax

    add     rsp, 0x20
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rdi
    pop     rsi
    pop     rbx
    ret
.bad:
    DIE     s_e_kernel_bad

; Optional generic boot archive; a missing file is allowed, other errors are not.
load_initrd:
    push r12
    sub rsp, 0x20
    lea rcx, [rel p_initrd]
    call open_file
    test rax, rax
    jnz .open
    mov rax, 0x800000000000000e       ; EFI_NOT_FOUND
    cmp [rel g_last_open_status], rax
    jne .bad
    jmp .done
.open:
    mov r12, rax
    mov rcx, r12
    call file_size
    test rax, rax
    jz .bad
    cmp rax, 64 << 20
    ja .bad
    mov [rel g_initrd_size], rax
    lea r8, [rax + 4095]
    shr r8, 12
    mov eax, HIGH_MMIO_BASE - 1
    mov [rel g_tmp_addr], rax
    mov ecx, ALLOC_MAX_ADDRESS
    mov edx, EFI_LOADER_DATA
    lea r9, [rel g_tmp_addr]
    call allocate_pages
    DIE_IF_ERR s_e_initrd
    mov rcx, r12
    mov rdx, [rel g_tmp_addr]
    mov r8, [rel g_initrd_size]
    call file_read
    DIE_IF_ERR s_e_initrd
    call close_file
    mov rdx, [rel g_handoff]
    lea rax, [rdx + HO_OFF_MODULE]
    mov [rdx + HO_OFF_MBI + MBI_MODS_ADDR], eax
    mov dword [rdx + HO_OFF_MBI + MBI_MODS_COUNT], 1
    or dword [rdx + HO_OFF_MBI + MBI_FLAGS], 8
    mov rcx, [rel g_tmp_addr]
    mov [rax], ecx
    add rcx, [rel g_initrd_size]
    mov [rax + 4], ecx
.done:
    add rsp, 0x20
    pop r12
    ret
.bad:
    DIE s_e_initrd

fill_handoff:
    mov rdx, [rel g_handoff]
    mov rax, HANDOFF_MAGIC
    mov [rdx + HO_MAGIC], rax
    mov dword [rdx + HO_VERSION], UEFI_HANDOFF_VERSION
    mov dword [rdx + HO_STRUCT_SIZE], HO_SIZEOF
    lea rax, [rdx + HO_OFF_MBI]
    mov [rdx + HO_MBI_PTR], rax
    mov rax, [rel g_rsdp]
    mov [rdx + HO_RSDP], rax
    mov dword [rdx + HO_OFF_MBI + MBI_FLAGS], 0x1040
    ; Advertise a non-text display even without GOP, so the kernel uses serial.
    mov byte [rdx + HO_OFF_MBI + 109], 0
    lea rax, [rdx + HO_OFF_MB_MMAP]
    mov [rdx + HO_OFF_MBI + MBI_MMAP_ADDR], eax
    ret

setup_gop:
    sub rsp, 0x28
    lea rcx, [rel guid_gop]
    xor edx, edx
    lea r8, [rel g_gop]
    mov rax, [rel g_bs]
    call [rax + BS_LOCATE_PROTOCOL]
    test rax, rax
    js .done
    mov rax, [rel g_gop]
    mov rax, [rax + 24]              ; GOP.Mode
    test rax, rax
    jz .done
    mov r8, [rax + 8]               ; GOP.Mode.Info
    test r8, r8
    jz .done
    mov ecx, [r8 + 12]              ; RGB or BGR 32-bit pixel layout
    cmp ecx, 1
    ja .done
    mov rdx, [rel g_handoff]
    add rdx, HO_OFF_MBI
    mov r9, [rax + 24]
    mov [rdx + 88], r9
    mov r9d, [r8 + 32]
    shl r9, 2
    mov r10d, -1
    cmp r9, r10
    ja .done
    mov [rdx + 96], r9d
    mov r9d, [r8 + 4]
    mov [rdx + 100], r9d
    mov r10d, [r8 + 8]
    mov [rdx + 104], r10d
    mov r9d, [rdx + 96]
    mov r10d, [r8 + 8]
    imul r9, r10
    cmp r9, [rax + 32]              ; visible rows fit GOP framebuffer allocation
    ja .done
    mov byte [rdx + 108], 32
    mov byte [rdx + 109], 1
    mov word [rdx + 112], 0x0800
    mov word [rdx + 114], 0x0808
    mov word [rdx + 116], 0x0810
    test ecx, ecx
    jz .done
    mov byte [rdx + 112], 16
    mov byte [rdx + 116], 0
.done:
    add rsp, 0x28
    ret
convert_mmap:
    mov     rdx, [rel g_handoff]
    lea     rsi, [rdx + HO_OFF_UEFI_MMAP]
    mov     rbx, rsi
    add     rbx, [rel g_mmap_size]
    lea     rdi, [rdx + HO_OFF_MB_MMAP]
    lea     r11, [rdi + HO_MB_MMAP_CAP - 24]
    xor     r10d, r10d                  ; previous MB entry (0 = none)
.lp:
    cmp     rsi, rbx
    jae     .done
    mov     eax, [rsi + MD_TYPE]
    mov     ecx, 1
    cmp     eax, 3
    je      .typed
    cmp     eax, 4
    je      .typed
    cmp     eax, EFI_CONVENTIONAL
    je      .typed
    mov     ecx, 3
    cmp     eax, 9
    je      .typed
    mov     ecx, 4
    cmp     eax, 10
    je      .typed
    mov     ecx, 5
    cmp     eax, 8
    je      .typed
    mov     ecx, 2
.typed:
    mov     r8, [rsi + MD_PHYS_START]
    mov     r9, [rsi + MD_NUM_PAGES]
    shl     r9, 12
    test    r10, r10
    jz      .emit
    cmp     [r10 + 20], ecx
    jne     .emit
    mov     rax, [r10 + 4]
    add     rax, [r10 + 12]
    cmp     rax, r8
    jne     .emit
    add     [r10 + 12], r9              ; merge
    jmp     .next
.emit:
    cmp     rdi, r11
    ja      efi_main.dead               ; fail closed on a malformed handoff
    mov     dword [rdi], 20
    mov     [rdi + 4], r8
    mov     [rdi + 12], r9
    mov     [rdi + 20], ecx
    mov     r10, rdi
    add     rdi, 24
.next:
    add     rsi, [rel g_desc_size]
    jmp     .lp
.done:
    mov     rdx, [rel g_handoff]
    lea     rax, [rdx + HO_OFF_MB_MMAP]
    sub     rdi, rax
    mov     [rdx + HO_OFF_MBI + MBI_MMAP_LENGTH], edi
    ret

; ----------------------------------------------------------------------------
; get_mmap -> rax status; fills raw map at handoff + HO_OFF_UEFI_MMAP
; ----------------------------------------------------------------------------
get_mmap:
    sub     rsp, 0x38
    mov     qword [rel g_mmap_size], HO_UEFI_MMAP_CAP
    lea     rcx, [rel g_mmap_size]
    mov     rdx, [rel g_handoff]
    add     rdx, HO_OFF_UEFI_MMAP
    lea     r8, [rel g_mmap_key]
    lea     r9, [rel g_desc_size]
    lea     rax, [rel g_desc_ver]
    mov     [rsp + 0x20], rax
    mov     rax, [rel g_bs]
    call    [rax + BS_GET_MEMORY_MAP]
    test    rax, rax
    js      .ret
    cmp     qword [rel g_mmap_size], HO_UEFI_MMAP_CAP
    ja      .bad
    cmp     qword [rel g_desc_size], HO_UEFI_MMAP_CAP
    ja      .bad
    cmp     qword [rel g_desc_size], 40
    jb      .bad
    mov     rax, [rel g_mmap_size]
    xor     edx, edx
    div     qword [rel g_desc_size]
    test    rdx, rdx
    jnz     .bad
    cmp     rax, HO_MB_MMAP_CAP / 24
    ja      .bad
    xor     eax, eax
    jmp     .ret
.bad:
    mov     rax, EFI_LOAD_ERROR
.ret:
    add     rsp, 0x38
    ret

find_config_table:
    mov     rdx, [rel g_st]
    mov     r8, [rdx + ST_NUM_TABLES]
    mov     r9, [rdx + ST_CONFIG_TABLE]
    mov     r10, [rcx]
    mov     r11, [rcx + 8]
.lp:
    test    r8, r8
    jz      .none
    cmp     [r9], r10
    jne     .next
    cmp     [r9 + 8], r11
    jne     .next
    mov     rax, [r9 + 16]
    ret
.next:
    add     r9, 24
    dec     r8
    jmp     .lp
.none:
    xor     eax, eax
    ret

; ----------------------------------------------------------------------------
; File helpers (EFI_FILE_PROTOCOL)
; ----------------------------------------------------------------------------
; open_file(rcx = UCS-2 path) -> rax = EFI_FILE* or 0
open_file:
    sub     rsp, 0x38
    mov     r8, rcx
    mov     rcx, [rel g_root]
    lea     rdx, [rel g_tmp_handle]
    mov     r9d, EFI_FILE_MODE_READ
    mov     qword [rsp + 0x20], 0
    call    [rcx + FILE_OPEN]
    mov     [rel g_last_open_status], rax
    test    rax, rax
    js      .fail
    mov     rax, [rel g_tmp_handle]
    mov     [rel g_file], rax
    jmp     .ret
.fail:
    xor     eax, eax
.ret:
    add     rsp, 0x38
    ret

close_file:
    mov rcx, [rel g_file]
    test rcx, rcx
    jz .done
    mov qword [rel g_file], 0
    jmp [rcx + FILE_CLOSE]
.done:
    ret

; file_size(rcx = file) -> rax = size (position reset to 0)
file_size:
    push    rbx
    sub     rsp, 0x20
    mov     rbx, rcx
    mov     rdx, -1                     ; end of file
    call    [rbx + FILE_SET_POSITION]
    test    rax, rax
    js      .bad
    mov     rcx, rbx
    lea     rdx, [rel g_tmp_u64]
    call    [rbx + FILE_GET_POSITION]
    test    rax, rax
    js      .bad
    mov     rcx, rbx
    xor     edx, edx
    call    [rbx + FILE_SET_POSITION]
    test    rax, rax
    js      .bad
    mov     rax, [rel g_tmp_u64]
    jmp     .size_done
.bad:
    xor     eax, eax
.size_done:
    add     rsp, 0x20
    pop     rbx
    ret

; file_read(rcx = file, rdx = buf, r8 = size) -> rax status
; Reads in READ_SLICE pieces; prints a dot per slice when g_progress != 0.
file_read:
    push    rbx
    push    rsi
    push    rdi
    push    r12
    sub     rsp, 0x28
    mov     rbx, rcx
    mov     rsi, rdx
    mov     rdi, r8
.lp:
    test    rdi, rdi
    jz      .ok
    mov     r12, READ_SLICE
    cmp     rdi, r12
    jae     .slice
    mov     r12, rdi
.slice:
    mov     [rel g_tmp_u64], r12
    mov     rcx, rbx
    lea     rdx, [rel g_tmp_u64]
    mov     r8, rsi
    call    [rbx + FILE_READ]
    test    rax, rax
    js      .ret
    cmp     [rel g_tmp_u64], r12
    jne     .short
    add     rsi, r12
    sub     rdi, r12
    jmp     .lp
.short:
    mov     rax, EFI_LOAD_ERROR
    jmp     .ret
.ok:
    xor     eax, eax
.ret:
    add     rsp, 0x28
    pop     r12
    pop     rdi
    pop     rsi
    pop     rbx
    ret

; ----------------------------------------------------------------------------
; Console helpers (ConOut->OutputString, UCS-2)
; ----------------------------------------------------------------------------
print_str:                              ; rcx = UCS-2 string
    sub     rsp, 0x28
    mov     rdx, rcx
    mov     rcx, [rel g_conout]
    call    [rcx + CONOUT_OUTPUTSTRING]
    add     rsp, 0x28
    ret

text_end:
    align SECT_ALIGN, db 0
data_start:
guid_loaded_image: dd 0x5b1b31a1
    dw 0x9562, 0x11d2
    db 0x8e,0x3f,0,0xa0,0xc9,0x69,0x72,0x3b
guid_sfs: dd 0x964e5b22
    dw 0x6459,0x11d2
    db 0x8e,0x39,0,0xa0,0xc9,0x69,0x72,0x3b
guid_acpi20: dd 0x8868e871
    dw 0xe4f1,0x11d3
    db 0xbc,0x22,0,0x80,0xc7,0x3c,0x88,0x81
guid_acpi10: dd 0xeb9d2d30
    dw 0x2d88,0x11d3
    db 0x9a,0x16,0,0x90,0x27,0x3f,0xc1,0x4d
guid_gop: dd 0x9042a9de
    dw 0x23dc,0x4a38
    db 0x96,0xfb,0x7a,0xde,0xd0,0x80,0x51,0x6a
p_kernel: dw __utf16__('\BOOT\KERNEL.ELF'), 0
p_initrd: dw __utf16__('\BOOT\RAMFS.TAR'), 0
s_banner: dw __utf16__(`Bare Metal OS native UEFI loader\r\n`), 0
s_jump: dw __utf16__(`UEFI: leaving firmware and entering kernel\r\n`), 0
s_err: dw __utf16__(`UEFI loader error: `), 0
s_crlf: dw 13,10,0
s_e_volume: dw __utf16__('boot filesystem unavailable'),0
s_e_handoff: dw __utf16__('cannot allocate low handoff memory'),0
s_e_kernel_open: dw __utf16__('BOOT/KERNEL.ELF not found'),0
s_e_kernel_read: dw __utf16__('kernel read failed'),0
s_e_kernel_bad: dw __utf16__('invalid kernel ELF64'),0
s_e_kernel_range: dw __utf16__('kernel physical range is unavailable'),0
s_e_kernel_hdr: dw __utf16__('kernel has no valid native UEFI entry'),0
s_e_oom: dw __utf16__('kernel buffer allocation failed'),0
s_e_mmap: dw __utf16__('firmware memory map is invalid or too large'),0
s_e_initrd: dw __utf16__('RAM archive read or allocation failed'),0
s_e_tramp: dw __utf16__('AP trampoline memory is unavailable'),0
align 8
g_saved_rsp: dq 0
g_image: dq 0
g_st: dq 0
g_bs: dq 0
g_conout: dq 0
g_loaded_image: dq 0
g_sfs: dq 0
g_root: dq 0
g_file: dq 0
g_alloc_count: dq 0
g_allocations: times MAX_ALLOCATIONS*2 dq 0
g_rsdp: dq 0
g_handoff: dq 0
g_last_status: dq 0
g_last_open_status: dq 0
g_tmp_handle: dq 0
g_tmp_u64: dq 0
g_tmp_addr: dq 0
g_kbuf: dq 0
g_phnum: dq 0
g_phentsize: dq 0
g_kmin: dq 0
g_kmax: dq 0
g_kentry: dq 0
g_mmap_size: dq 0
g_mmap_key: dq 0
g_desc_size: dq 0
g_desc_ver: dq 0
g_gop: dq 0
g_initrd_size: dq 0
data_end:
    align SECT_ALIGN, db 0
reloc_start:
    dd      text_start                  ; PageRVA
    dd      12                          ; SizeOfBlock
    dw      0, 0                        ; IMAGE_REL_BASED_ABSOLUTE padding
reloc_end:
    align   SECT_ALIGN, db 0
image_end:
