; FAT32 operations for the volume selected in rbp.
bits 64
default rel

%include "os_constants.inc"
%include "volume.inc"
%include "fat32_cursor.inc"

%define FAT_MIN_CLUSTERS 65525
%define FAT_LINK_MASK    0x0FFFFFFF
%define FAT_END          0x0FFFFFF8
%define FAT_END_MARKER   0x0FFFFFFF
%define FAT_ENTRY_SIZE   32
%define FAT_ATTR_READ_ONLY 0x01
%define FAT_ATTR_DIRECTORY 0x10
%define STORE_DIRECTORY 2

extern console_cancel_check, console_cancel_pending, interrupted_text
extern console_cancel_commit, console_write_interruptible
extern block_read
extern vfs_dir_busy, path_not_directory
extern block_write
extern jobs_invalidate_file, jobs_invalidate_dir
extern jobs_disk_poll
extern block_flush
extern console_write
extern console_write_cstr
extern console_putc

section .text
extern block_selected

global fat_mount, fat_geometry
global fat_list, fat_visit
global fat_cat
global fat_unmount
global fat_finish
global fat_write
global fat_touch
global fat_mkdir
global fat_copy_open, fat_copy_chunk, fat_copy_write
global fat_range_open, fat_range_seek, fat_range_read, fat_range_close
global fat_rm
global fat_find_dir
global fat_validate_root

fat_mount:
    cmp     byte [rbp + mount_volume.mounted], 0
    jne     .busy
    call    fat_geometry
    test    rax, rax
    jnz     .error
    mov     byte [rbp + mount_volume.mounted], 1
    mov     byte [rbp + mount_volume.pending_write], 0
    mov     byte [rbp + mount_volume.write_error], 0
    lea     rdi, [rel mounted_text]
    cmp     byte [rbp + mount_volume.read_only], 0
    je      .print
    lea     rdi, [rel fat_mounted_ro]
    jmp     .print
.busy:
    lea     rax, [rel already_mounted]
    jmp     .error
.error:
    mov     rdi, rax
.print:
    jmp     console_write_cstr

; Read the boot sector and validate geometry within the GPT range.
; Return an error in rax, with CF set only for a failed read.
fat_geometry:
    push    rbx
    mov     rax, [rbp + mount_volume.volume_base]
    mov     rdx, [rbp + mount_volume.partition_last]
    sub     rdx, rax
    inc     rdx
    mov     rbx, rdx
    mov     rdi, rax
    lea     rsi, [rel sector_buffer]
    call    block_read
    test    rax, rax
    jnz     .io

    lea     rdi, [rel sector_buffer]
    cmp     word [rdi + 510], 0xAA55
    jne     .invalid
    cmp     word [rdi + 11], BLOCK_SIZE
    jne     .invalid
    cmp     word [rdi + 17], 0         ; FAT32 has no fixed root table.
    jne     .invalid
    cmp     word [rdi + 19], 0
    jne     .invalid
    cmp     word [rdi + 22], 0
    jne     .invalid
    cmp     word [rdi + 42], 0
    jne     .invalid
    test    word [rdi + 40], 0x80      ; Require mirrored FATs.
    jnz     .invalid
    movzx   ecx, byte [rdi + 13]
    test    ecx, ecx
    jz      .invalid
    lea     eax, [rcx - 1]
    test    eax, ecx
    jnz     .invalid
    mov     [rbp + mount_volume.sectors_per_cluster], ecx
    movzx   eax, word [rdi + 14]
    test    eax, eax
    jz      .invalid
    mov     [rbp + mount_volume.reserved_sectors], eax
    mov     eax, [rdi + 32]
    cmp     rax, rbx
    ja      .invalid
    mov     [rbp + mount_volume.total_sectors], rax
    movzx   ecx, byte [rdi + 16]
    dec     ecx
    cmp     ecx, 1
    ja      .invalid
    inc     ecx
    mov     [rbp + mount_volume.fat_copies], ecx
    mov     eax, [rdi + 36]
    test    eax, eax
    jz      .invalid
    mov     [rbp + mount_volume.sectors_per_fat], eax
    imul    rax, rcx
    mov     ecx, [rbp + mount_volume.reserved_sectors]
    add     rax, rcx
    cmp     rax, [rbp + mount_volume.total_sectors]
    jae     .invalid
    mov     [rbp + mount_volume.data_start], rax
    mov     rcx, rax
    mov     rax, [rbp + mount_volume.total_sectors]
    sub     rax, rcx
    xor     edx, edx
    div     dword [rbp + mount_volume.sectors_per_cluster]
    cmp     eax, FAT_MIN_CLUSTERS
    jb      .invalid
    inc     eax
    cmp     eax, 0x0FFFFFF0
    jae     .invalid
    mov     [rbp + mount_volume.last_cluster], eax
    shr     eax, 7
    cmp     eax, [rbp + mount_volume.sectors_per_fat]
    jae     .invalid
    mov     eax, [rdi + 44]
    cmp     eax, 2
    jb      .invalid
    cmp     eax, [rbp + mount_volume.last_cluster]
    ja      .invalid
    mov     [rbp + mount_volume.root_cluster], eax
    movzx   eax, word [rdi + 48]
    mov     [rbp + mount_volume.fsinfo_lba], eax
    movzx   ecx, word [rdi + 50]
    cmp     ecx, 0xFFFF
    je      .no_backup_info
    add     ecx, eax
    jmp     .store_backup
.no_backup_info:
    xor     ecx, ecx
.store_backup:
    mov     [rbp + mount_volume.backup_fsinfo_lba], ecx
    xor     eax, eax
    jmp     .done
.invalid:
    lea     rax, [rel unsupported_volume]
    clc
    jmp     .done
.io:
    stc
.done:
    pop     rbx
    ret

fat_unmount:
    cmp     byte [rbp + mount_volume.mounted], 0
    je      print_unmounted
    sub     rsp, 8
    call    fat_finish
    add     rsp, 8
    test    rax, rax
    jnz     print_error
    lea     rdi, [rel unmounted_text]
    jmp     console_write_cstr

fat_finish:
    cmp     byte [rbp + mount_volume.pending_write], 0
    je      .clear
    sub     rsp, 8
    call    fat_flush
    add     rsp, 8
    test    rax, rax
    jnz     .done
.clear:
    mov     byte [rbp + mount_volume.mounted], 0
    mov     r8, rbp
    xor     r9d, r9d
    xor     eax, eax
    jmp     jobs_invalidate_file
.done:
    ret

fat_list:
    cmp     byte [rbp + mount_volume.mounted], 0
    je      print_unmounted
    mov     esi, edi
    mov     edi, 1
    sub     rsp, 8
    call    scan_directory
    add     rsp, 8
    test    rax, rax
    jnz     print_error
    ret

; edi = directory, rdx = callback(name, length, flags).
fat_visit:
    mov     esi, edi
    mov     edi, 3
    jmp     scan_directory

fat_cat:
    cmp     byte [rbp + mount_volume.mounted], 0
    je      print_unmounted
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     ebx, esi
    call    short_name
    jc      .bad_name
    mov     esi, ebx
    xor     edi, edi
    call    scan_directory
    test    rax, rax
    jnz     .error
    cmp     byte [rel slot_found], 0
    je      .missing
    test    byte [rel slot_attr], 0x10
    jnz     .is_directory
    mov     r12d, [rel slot_size]
    mov     r13d, [rel slot_cluster]
    mov     edi, r13d
    mov     esi, r12d
    call    check_chain
    test    rax, rax
    jnz     .error
    xor     r15d, r15d                 ; Last byte printed
    test    r12d, r12d
    jz      .done
.cluster:
    mov     edi, r13d
    call    cluster_lba
    test    rax, rax
    jz      .corrupt
    mov     r14, rax
    mov     ebx, [rbp + mount_volume.sectors_per_cluster]
.sector:
    mov     rdi, r14
    call    read_sector
    test    rax, rax
    jnz     .error
    mov     esi, BLOCK_SIZE
    cmp     r12d, esi
    cmovb   esi, r12d
    sub     r12d, esi
    lea     rdi, [rel sector_buffer]
    movzx   r15d, byte [rdi + rsi - 1]
    call    console_write_interruptible
    test    rax, rax
    jnz     .error
    test    r12d, r12d
    jz      .newline
    inc     r14
    dec     ebx
    jnz     .sector
    mov     edi, r13d
    call    get_link
    test    rax, rax
    jnz     .error
    mov     r13d, edx
    jmp     .cluster
.newline:
    cmp     r15b, 10
    je      .done
    mov     edi, 10
    call    console_putc
    jmp     .done
.is_directory:
    lea     rax, [rel name_is_directory]
    jmp     .error
.bad_name:
    lea     rax, [rel invalid_name]
    jmp     .error
.missing:
    lea     rax, [rel file_missing]
    jmp     .error
.corrupt:
    lea     rax, [rel invalid_chain]
.error:
    mov     rdi, rax
    call    console_write_cstr
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; esi = directory cluster (zero selects the root). edi = 1 lists entries.
; Otherwise find a unique name_buf match or the first free slot.
; edi = 2 also refuses live long-name slots whose names we cannot compare.
scan_directory:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    push    rdx                         ; Visitor in mode 3.
    mov     r15d, edi
    mov     qword [rel slot_lba], 0
    mov     dword [rel slot_dir_cluster], 0
    mov     byte [rel slot_found], 0
    mov     byte [rel pending_lfn], 0
    mov     r12d, esi
    test    r12d, r12d
    cmovz   r12d, [rbp + mount_volume.root_cluster]
    mov     edi, r12d
    call    validate_directory_chain
    test    rax, rax
    jnz     .done
.cluster:
    mov     edi, r12d
    call    cluster_lba
    test    rax, rax
    jz      .corrupt
    mov     r13, rax
    mov     r14d, [rbp + mount_volume.sectors_per_cluster]
.sector:
    mov     rdi, r13
    call    read_sector
    test    rax, rax
    jnz     .done
    xor     ebx, ebx
.entry:
    lea     rsi, [rel sector_buffer]
    add     rsi, rbx
    cmp     byte [rsi], 0
    je      .end_marker
    cmp     byte [rsi], 0xE5
    je      .deleted
    cmp     byte [rsi + 11], 0x0F
    je      .long_name
    mov     dl, [rel pending_lfn]
    mov     byte [rel pending_lfn], 0
    test    byte [rsi + 11], 0x08      ; Skip volume labels.
    jnz     .advance
    cmp     r15d, 1
    je      .list_entry
    cmp     r15d, 3
    je      .list_entry
    lea     rdi, [rel name_buf]
    xor     ecx, ecx
.compare:
    mov     al, [rsi + rcx]
    cmp     al, 'a'
    jb      .compare_byte
    cmp     al, 'z'
    ja      .compare_byte
    sub     al, 'a' - 'A'
.compare_byte:
    cmp     al, [rdi + rcx]
    jne     .advance
    inc     ecx
    cmp     ecx, 11
    jb      .compare
    cmp     byte [rel slot_found], 0
    jne     .duplicate
    mov     [rel slot_lfn], dl
    mov     byte [rel slot_found], 1
    mov     byte [rel slot_at_end], 0
    mov     [rel slot_lba], r13
    mov     [rel slot_offset], ebx
    lea     rsi, [rel sector_buffer]
    add     rsi, rbx
    call    entry_cluster
    mov     [rel slot_cluster], eax
    mov     eax, [rsi + 28]
    mov     [rel slot_size], eax
    mov     al, [rsi + 11]
    mov     [rel slot_attr], al
    jmp     .advance
.long_name:
    cmp     r15d, 2
    je      .unverified_name
    mov     byte [rel pending_lfn], 1
    jmp     .advance
.list_entry:
    cmp     byte [rsi], '.'
    je      .advance
    mov     rdi, rsi
    xor     esi, esi
    cmp     r15d, 3
    cmove   rsi, [rsp]
    call    emit_short_name
    test    rax, rax
    jnz     .done
    jmp     .advance
.deleted:
    mov     al, [rel pending_lfn]
    mov     byte [rel pending_lfn], 0
    test    al, al
    jnz     .advance
    cmp     qword [rel slot_lba], 0
    jne     .advance
    mov     byte [rel slot_at_end], 0
    mov     [rel slot_lba], r13
    mov     [rel slot_offset], ebx
.advance:
    add     ebx, FAT_ENTRY_SIZE
    cmp     ebx, BLOCK_SIZE
    jb      .entry
    inc     r13
    dec     r14d
    jnz     .sector
    mov     edi, r12d
    call    get_link
    test    rax, rax
    jnz     .done
    cmp     edx, FAT_END
    jae     .chain_end
    mov     r12d, edx
    jmp     .cluster
.chain_end:
    cmp     qword [rel slot_lba], 0
    jne     .success
    cmp     byte [rel pending_lfn], 0
    jne     .success
    mov     [rel slot_dir_cluster], r12d
    jmp     .success
.end_marker:
    cmp     qword [rel slot_lba], 0
    jne     .success
    cmp     byte [rel pending_lfn], 0
    jne     .success                  ; Do not attach an orphaned LFN to a new file.
    mov     byte [rel slot_at_end], 1
    mov     [rel slot_lba], r13
    mov     [rel slot_offset], ebx
    mov     [rel slot_dir_cluster], r12d
    mov     [rel slot_dir_left], r14d
.success:
    xor     eax, eax
    jmp     .done
.corrupt:
    lea     rax, [rel invalid_chain]
    jmp     .done
.unverified_name:
    lea     rax, [rel fat_rename_unverified]
    jmp     .done
.duplicate:
    lea     rax, [rel duplicate_name]
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; Fill the padded uppercase name. Require an ASCII 8.3 component.
short_name:
    lea     rdx, [rel name_buf]
    mov     rax, 0x2020202020202020
    mov     [rdx], rax
    mov     [rdx + 8], eax
    xor     ecx, ecx
    mov     r8d, 8
.next:
    mov     al, [rdi]
    test    al, al
    jz      .finish
    cmp     al, '.'
    je      .extension
    cmp     ecx, r8d
    jae     .bad
    cmp     al, 'a'
    jb      .validate
    cmp     al, 'z'
    ja      .validate
    and     al, 0xDF
.validate:
    cmp     al, 'A'
    jb      .digit
    cmp     al, 'Z'
    jbe     .store
.digit:
    cmp     al, '0'
    jb      .punct
    cmp     al, '9'
    jbe     .store
.punct:
    lea     r9, [rel short_punctuation]
.check_punct:
    cmp     byte [r9], 0
    je      .bad
    cmp     al, [r9]
    je      .store
    inc     r9
    jmp     .check_punct
.store:
    mov     [rdx + rcx], al
    inc     ecx
    inc     rdi
    jmp     .next
.extension:
    test    ecx, ecx
    jz      .bad
    cmp     r8d, 8
    jne     .bad
    mov     r8d, 11
    mov     ecx, 8
    inc     rdi
    jmp     .next
.finish:
    test    ecx, ecx
    jz      .bad
    cmp     r8d, 11
    jne     .valid
    cmp     ecx, 8
    je      .bad
.valid:
    clc
    ret
.bad:
    stc
    ret

; rdi = directory entry, rsi = optional visitor.
emit_short_name:
    mov     dl, [rdi + 11]
    sub     rsp, 40
    mov     [rsp + 16], rsi
    mov     [rsp + 24], rdi
    mov     rsi, rdi
    mov     rdi, rsp
    mov     ecx, 8
.base:
    lodsb
    cmp     al, ' '
    je      .trim
    stosb
.trim:
    loop    .base
    cmp     byte [rsi], ' '
    je      .newline
    mov     al, '.'
    stosb
    mov     ecx, 3
.ext:
    lodsb
    cmp     al, ' '
    je      .end_ext
    stosb
.end_ext:
    loop    .ext
.newline:
    cmp     qword [rsp + 16], 0
    jne     .visit
    test    dl, 0x10
    jz      .end_line
    mov     al, '/'
    stosb
.end_line:
    mov     al, 10
    stosb
    mov     rsi, rdi
    sub     rsi, rsp
    mov     [rsp + 32], rsi
    mov     rcx, [rsp + 24]
    mov     edi, [rcx + 28]
    test    byte [rcx + 11], 0x10
    jz      .metadata
    mov     rdi, -1
.metadata:
    mov     esi, [rcx + 22]
    mov     edx, 1
    extern ls_prefix
    call    ls_prefix
    mov     rsi, [rsp + 32]
    mov     rdi, rsp
    call    console_write
    xor     eax, eax
    jmp     .done
.visit:
    ; Match the aliases the FAT32 operand parser can actually open.
    mov     byte [rdi], 0
    sub     rdi, rsp
    mov     [rsp + 13], dil
    mov     [rsp + 14], dl
    mov     rdi, rsp
    call    short_name
    jc      .unusable
    mov     rdi, rsp
    movzx   esi, byte [rsp + 13]
    movzx   edx, byte [rsp + 14]
    and     edx, 0x10
    shr     edx, 4                     ; FAT directory bit -> ENTRY_DIRECTORY.
    or      edx, ENTRY_FOLD_CASE
    call    [rsp + 16]
    jmp     .done
.unusable:
    xor     eax, eax
.done:
    add     rsp, 40
    ret

; Return zero for invalid clusters, otherwise the volume-relative LBA.
cluster_lba:
    cmp     edi, 2
    jb      .bad
    cmp     edi, [rbp + mount_volume.last_cluster]
    ja      .bad
    lea     eax, [rdi - 2]
    mov     ecx, [rbp + mount_volume.sectors_per_cluster]
    imul    rax, rcx
    add     rax, [rbp + mount_volume.data_start]
    ret
.bad:
    xor     eax, eax
    ret

; edi = cluster. Return link in edx, with zero/error in rax.
get_link:
    push    rbx
    mov     ebx, edi
    mov     edi, ebx
    call    cluster_lba
    test    rax, rax
    jz      .invalid
    mov     edi, ebx
    shr     edi, 7
    add     edi, [rbp + mount_volume.reserved_sectors]
    call    read_sector
    test    rax, rax
    jnz     .done
    and     ebx, 127
    lea     rcx, [rel sector_buffer]
    mov     edx, [rcx + rbx * 4]
    and     edx, FAT_LINK_MASK
    jmp     .done
.invalid:
    lea     rax, [rel invalid_chain]
.done:
    pop     rbx
    ret

; Update one FAT entry in every FAT, preserving its reserved high bits.
set_link:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     ebx, edi
    and     ebx, 127
    shr     edi, 7
    add     edi, [rbp + mount_volume.reserved_sectors]
    mov     r12d, edi
    mov     r13d, esi
    mov     r14d, [rbp + mount_volume.fat_copies]
    lea     r15, [rel sector_buffer]
.copy:
    mov     rdi, r12
    call    read_sector
    test    rax, rax
    jnz     .done
    mov     eax, [r15 + rbx * 4]
    and     eax, 0xF0000000
    or      eax, r13d
    mov     [r15 + rbx * 4], eax
    mov     rdi, r12
    call    write_sector
    test    rax, rax
    jnz     .done
    mov     eax, [rbp + mount_volume.sectors_per_fat]
    add     r12, rax
    dec     r14d
    jnz     .copy
    xor     eax, eax
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; edi = sector in the first FAT. Read the corresponding sector in each copy.
read_fat_pair:
    push    rbx
    mov     dword [rel cached_fat_lba], -1
    mov     ebx, edi
    lea     rsi, [rel fat_sector_pair]
    call    read_sector_into
    test    rax, rax
    jnz     .done
    cmp     dword [rbp + mount_volume.fat_copies], 2
    jne     .done
    mov     edi, ebx
    add     edi, [rbp + mount_volume.sectors_per_fat]
    lea     rsi, [rel fat_sector_pair + BLOCK_SIZE]
    call    read_sector_into
.done:
    pop     rbx
    ret

; rdi = relative sector. Reject addresses outside the volume.
read_sector:
    lea     rsi, [rel sector_buffer]
read_sector_into:
    call    console_cancel_check
    test    rax, rax
    jnz     .done
    cmp     rdi, [rbp + mount_volume.total_sectors]
    jae     bad_volume_sector
    add     rdi, [rbp + mount_volume.volume_base]
    mov     eax, [rbp + mount_volume.device]
    mov     [rel block_selected], eax
    jmp     block_read
.done:
    ret
write_sector:
    lea     rsi, [rel sector_buffer]
write_sector_from:
    mov     dword [rel cached_fat_lba], -1
    call    console_cancel_check
    test    rax, rax
    jnz     .done
    cmp     rdi, [rbp + mount_volume.total_sectors]
    jae     bad_volume_sector
    add     rdi, [rbp + mount_volume.volume_base]
    mov     eax, [rbp + mount_volume.device]
    mov     [rel block_selected], eax
    jmp     block_write
.done:
    ret
bad_volume_sector:
    lea     rax, [rel unsupported_volume]
    ret

; rdi = name, esi = parent cluster. Create an empty file only on a miss.
fat_touch:
    mov     ecx, esi
    xor     esi, esi
    xor     edx, edx
    mov     r8d, 1
    xor     r9d, r9d
    jmp     fat_store

; rdi = name, rsi = bytes, rdx = count, ecx = parent cluster (zero for root).
fat_mkdir:
    mov     ecx, esi
    lea     rsi, [rel new_dot_entries]
    mov     edx, 2 * FAT_ENTRY_SIZE
    mov     r8d, STORE_DIRECTORY
    xor     r9d, r9d
    jmp     fat_store

fat_write:
    xor     r9d, r9d
    jmp     fat_write_mode
fat_copy_write:
    mov     r9, rsi                  ; Sector reader callback.
fat_write_mode:
    xor     r8d, r8d
fat_store:
    cmp     byte [rbp + mount_volume.read_only], 0
    jne     print_fat_readonly
    cmp     byte [rbp + mount_volume.write_error], 0
    jne     print_write_blocked
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 32
    mov     [rsp], r8d                ; Create only, with no success message.
    mov     [rsp + 8], r9            ; Optional source reader.
    cmp     rdx, 0x7FFFFFFF
    ja      .large
    mov     r12, rsi
    mov     r13d, edx
    mov     ebx, ecx
    call    short_name
    jc      .name
    mov     [rel new_size], r13d
    cmp     dword [rsp], STORE_DIRECTORY
    jne     .scan
    mov     dword [rel new_size], 0
    mov     [rel new_parent], ebx
.scan:
    xor     edi, edi
    mov     esi, ebx
    call    scan_directory
    test    rax, rax
    jnz     .error
    cmp     qword [rel slot_lba], 0
    jne     .slot_ready
    cmp     dword [rel slot_dir_cluster], 0
    je      .directory_full
.slot_ready:
    mov     dword [rel old_head], 0
    cmp     byte [rel slot_found], 0
    je      .verify
    cmp     dword [rsp], STORE_DIRECTORY
    je      .exists
    cmp     dword [rsp], 0
    jne     .touch_existing
    lea     rax, [rel fat_copy_chunk]
    cmp     [rsp + 8], rax
    jne     .verify_slot
    cmp     rbp, [rel copy_volume]
    jne     .verify_slot
    mov     rax, [rel slot_lba]
    cmp     rax, [rel copy_entry_lba]
    jne     .verify_slot
    mov     eax, [rel slot_offset]
    cmp     eax, [rel copy_entry_offset]
    je      .same_file
.verify_slot:
    call    verify_file_slot
    test    rax, rax
    jnz     .error
    mov     eax, [rel slot_cluster]
    mov     [rel old_head], eax
.verify:
    call    verify_mutation_tree
    test    rax, rax
    jnz     .error

    call    console_cancel_commit
    test    rax, rax
    jnz     .error
    call    fat_read_stamp
    mov     [rsp + 16], rax
    ; FSInfo may change, but the unpublished chain can still be freed.
    call    prepare_mutation
    test    rax, rax
    jnz     .write_error
    xor     r14d, r14d                 ; Last allocated cluster
    mov     dword [rel new_head], 0
    mov     dword [rel alloc_cursor], 2
    test    r13d, r13d
    jz      .persist
.cluster:
    mov     edi, 1                  ; Cancellation is safe during this scan.
    call    find_free
    test    rax, rax
    jnz     .allocation_error
    test    edx, edx
    jz      .no_space
    mov     r15d, edx                  ; Newly reserved cluster
    mov     edi, r15d
    mov     esi, FAT_END_MARKER
    call    set_link
    test    rax, rax
    jnz     .write_error
    test    r14d, r14d
    jnz     .append
    mov     [rel new_head], r15d
    cmp     dword [rsp], STORE_DIRECTORY
    jne     .write_cluster
    mov     edi, r15d
    mov     rsi, [rsp + 16]
    call    init_dot_entries
    jmp     .write_cluster
.append:
    mov     edi, r14d
    mov     esi, r15d
    call    set_link
    test    rax, rax
    jnz     .write_error
.write_cluster:
    mov     r14d, r15d
    mov     edi, r15d
    call    cluster_lba
    mov     r15, rax
    mov     ebx, [rbp + mount_volume.sectors_per_cluster]
.sector:
    call    console_cancel_pending
    test    rax, rax
    jnz     .source_error
    lea     rdi, [rel sector_buffer]
    cmp     qword [rsp + 8], 0
    je      .from_memory
    test    r13d, r13d
    jz      .pad
    call    [rsp + 8]
    test    rax, rax
    jnz     .source_error
    lea     rdi, [rel sector_buffer]
    mov     edx, BLOCK_SIZE
    cmp     r13d, edx
    cmovb   edx, r13d
    add     rdi, rdx
    jmp     .consume
.from_memory:
    mov     rsi, r12
    mov     ecx, BLOCK_SIZE
    cmp     r13d, ecx
    cmovb   ecx, r13d
    mov     edx, ecx
    rep     movsb
    add     r12, rdx
    jmp     .consume
.pad:
    xor     edx, edx
.consume:
    sub     r13d, edx
    mov     ecx, BLOCK_SIZE
    sub     ecx, edx
    xor     eax, eax
    rep     stosb
    mov     rdi, r15
    call    write_sector
    test    rax, rax
    jnz     .write_error
    inc     r15
    dec     ebx
    jnz     .sector
    test    r13d, r13d
    jnz     .cluster

.persist:
    call    console_cancel_pending
    test    rax, rax
    jnz     .source_error
    xor     esi, esi
    cmp     dword [rsp], STORE_DIRECTORY
    sete    sil
    mov     rdx, [rsp + 16]
    call    fat_publish_store
    test    rax, rax
    jz      .saved
    cmp     byte [rbp + mount_volume.write_error], 0
    jne     .error
    jmp     .source_error
.saved:
    cmp     dword [rsp], STORE_DIRECTORY
    je      .directory_saved
    cmp     dword [rsp], 0
    jne     .done
    lea     rdi, [rel fat_saved]
    jmp     .print
.directory_saved:
    lea     rdi, [rel directory_saved]
    jmp     .print
.exists:
    lea     rax, [rel directory_exists]
    jmp     .error

.allocation_error:
    lea     rdx, [rel interrupted_text]
    cmp     rax, rdx
    je      .source_error
    jmp     .write_error
.no_space:
    lea     rax, [rel volume_full]
.source_error:
    mov     r12, rax
    mov     edi, [rel new_head]
    call    free_chain
    test    rax, rax
    jnz     .write_error
    call    fat_flush
    test    rax, rax
    jnz     .write_error
    mov     byte [rbp + mount_volume.pending_write], 0
    mov     rax, r12
    jmp     .error
.same_file:
    lea     rax, [rel same_copy_file]
    jmp     .error
.write_error:
    mov     byte [rbp + mount_volume.write_error], 1
.error:
    mov     rdi, rax
.print:
    call    console_write_cstr
    jmp     .done
.name:
    lea     rax, [rel invalid_name]
    jmp     .error
.large:
    lea     rax, [rel file_large]
    jmp     .error
.directory_full:
    lea     rax, [rel root_full]
    jmp     .error
.touch_existing:
    test    byte [rel slot_attr], 0x10
    jz      .done
    lea     rax, [rel name_is_directory]
    jmp     .error
.done:
    add     rsp, 32
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; esi = nonzero for a directory. Return an error without printing it.
fat_publish_store:
    push    rbx
    push    r14
    sub     rsp, 8
    push    rdx
    mov     [rsp + 8], esi
    xor     r14d, r14d
    cmp     qword [rel slot_lba], 0
    jne     .end_marker
    ; Directory growth can link a new cluster so it must run to completion.
    inc     r14d
    call    extend_directory
    test    rax, rax
    jnz     .io_error
    cmp     qword [rel slot_lba], 0
    je      .no_space
.end_marker:
    call    preserve_end_marker
    test    rax, rax
    jnz     .io_error
    call    fat_flush
    test    rax, rax
    jnz     .io_error
    mov     rdi, [rel slot_lba]
    call    read_sector
    test    rax, rax
    jnz     .io_error
    lea     rbx, [rel sector_buffer]
    mov     eax, [rel slot_offset]
    add     rbx, rax
    cmp     byte [rel slot_at_end], 0
    je      .build_entry
    cmp     eax, BLOCK_SIZE - FAT_ENTRY_SIZE
    jae     .build_entry
    mov     byte [rbx + FAT_ENTRY_SIZE], 0
.build_entry:
    cmp     byte [rel slot_found], 0
    jne     .replace_entry
    mov     rdi, rbx
    mov     ecx, FAT_ENTRY_SIZE / 8
    xor     eax, eax
    rep     stosq
    mov     rdi, rbx
    lea     rsi, [rel name_buf]
    mov     ecx, 11
    rep     movsb
    mov     rdi, rbx
    mov     rsi, [rsp]
    call    fat_stamp_new
    xor     eax, eax
    jmp     .set_attributes
.replace_entry:
    mov     rsi, [rsp]
    test    rsi, rsi
    jz      .keep_stamp
    mov     rdi, rbx
    call    fat_stamp_write
.keep_stamp:
    ; Keep the stored name, case flags, and creation timestamp.
    mov     al, [rel slot_attr]
    and     al, 0x06                 ; Keep hidden and system on replacement.
.set_attributes:
    or      al, 0x20                 ; Mark new or modified files for archiving.
    cmp     dword [rsp + 8], 0
    je      .store_attributes
    mov     al, FAT_ATTR_DIRECTORY
.store_attributes:
    mov     [rbx + 11], al
    mov     eax, [rel new_head]
    mov     [rbx + 26], ax
    shr     eax, 16
    mov     [rbx + 20], ax
    mov     eax, [rel new_size]
    mov     [rbx + 28], eax
    test    r14d, r14d
    jnz     .publish
    call    console_cancel_pending
    test    rax, rax
    jnz     .done
.publish:
    call    fat_slot_key
    mov     r8, rbp
    mov     r9, rcx
    call    jobs_invalidate_file
    mov     rdi, [rel slot_lba]
    call    write_sector
    test    rax, rax
    jnz     .io_error
    call    fat_flush               ; Publish before reclaiming the old chain.
    test    rax, rax
    jnz     .io_error
    mov     edi, [rel old_head]
    call    free_chain
    test    rax, rax
    jnz     .io_error
    call    fat_flush
    test    rax, rax
    jnz     .io_error
    mov     byte [rbp + mount_volume.pending_write], 0
    jmp     .done
.no_space:
    lea     rax, [rel volume_full]
    jmp     .done
.io_error:
    mov     byte [rbp + mount_volume.write_error], 1
.done:
    add     rsp, 16
    pop     r14
    pop     rbx
    ret

; rdi = name, esi = parent cluster. Return the child in edx or an error in rax.
fat_find_dir:
    push    rbx
    mov     ebx, esi
    call    short_name
    jc      .name
    mov     esi, ebx
    xor     edi, edi
    call    scan_directory
    test    rax, rax
    jnz     .done
    cmp     byte [rel slot_found], 1
    jne     .missing
    test    byte [rel slot_attr], 0x10
    jz      .missing
    mov     ebx, [rel slot_cluster]
    mov     edi, ebx
    call    validate_directory_chain
    mov     edx, ebx
    jmp     .done
.name:
    lea     rax, [rel invalid_name]
    jmp     .done
.missing:
    lea     rax, [rel directory_missing]
    jmp     .done
.done:
    pop     rbx
    ret

fat_validate_root:
    mov     edi, [rbp + mount_volume.root_cluster]

; Validate each mirrored link and detect cycles with Brent's algorithm.
validate_directory_chain:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     ebx, edi
    mov     r12d, edi                 ; Cycle detection checkpoint
    mov     r13d, 1                   ; Steps until the next checkpoint
    mov     r14d, 1                   ; Checkpoint interval
    mov     dword [rel cached_fat_lba], -1
.chain:
    cmp     ebx, 2
    jb      .bad
    cmp     ebx, [rbp + mount_volume.last_cluster]
    ja      .bad
    mov     edi, ebx
    call    cached_fat_link
    test    rax, rax
    jnz     .done
    cmp     edx, FAT_END
    jae     .done
    cmp     edx, r12d
    je      .bad
    mov     ebx, edx
    dec     r13d
    jnz     .chain
    mov     r12d, edx
    shl     r14d, 1
    mov     r13d, r14d
    jmp     .chain
.bad:
    lea     rax, [rel invalid_chain]
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; rdi = name, esi = parent cluster, edx = require a directory.
fat_rm:
    cmp     byte [rbp + mount_volume.read_only], 0
    jne     print_fat_readonly
    cmp     byte [rbp + mount_volume.write_error], 0
    jne     print_write_blocked
    push    rbx
    push    r12
    sub     rsp, 8
    mov     r12d, edx
    mov     ebx, esi
    call    short_name
    jc      .name
    mov     esi, ebx
    xor     edi, edi
    call    scan_directory
    test    rax, rax
    jnz     .error
    cmp     byte [rel slot_found], 1
    jne     .missing
    test    byte [rel slot_attr], FAT_ATTR_DIRECTORY
    jnz     .directory
    test    r12d, r12d
    jnz     .not_directory
    call    verify_file_slot
    test    rax, rax
    jnz     .error
.guards:
    cmp     byte [rel slot_lfn], 0
    jne     .long_name
    call    verify_mutation_tree
    test    rax, rax
    jnz     .error
    test    byte [rel slot_attr], FAT_ATTR_DIRECTORY
    jz      .prepare
    mov     edi, [rel slot_cluster]
    mov     esi, ebx
    call    verify_empty_directory
    test    rax, rax
    jnz     .error
.prepare:
    call    prepare_mutation
    test    rax, rax
    jnz     .write_error
    mov     rdi, [rel slot_lba]
    call    read_sector
    test    rax, rax
    jnz     .write_error
    lea     rbx, [rel sector_buffer]
    mov     eax, [rel slot_offset]
    mov     byte [rbx + rax], 0xE5
    test    byte [rel slot_attr], FAT_ATTR_DIRECTORY
    jz      .invalidate_file
    mov     r8, rbp
    mov     r9d, [rel slot_cluster]
    call    jobs_invalidate_dir
.invalidate_file:
    call    fat_slot_key
    mov     r8, rbp
    mov     r9, rcx
    call    jobs_invalidate_file
    mov     rdi, [rel slot_lba]
    call    write_sector
    test    rax, rax
    jnz     .write_error
    call    fat_flush
    test    rax, rax
    jnz     .write_error
    mov     edi, [rel slot_cluster]
    test    edi, edi
    jz      .done
    call    free_chain
    test    rax, rax
    jnz     .write_error
    call    fat_flush
    test    rax, rax
    jnz     .write_error
.done:
    mov     byte [rbp + mount_volume.pending_write], 0
    add     rsp, 8
    pop     r12
    pop     rbx
    ret
.directory:
    test    byte [rel slot_attr], FAT_ATTR_READ_ONLY
    jnz     .read_only
    test    byte [rel slot_attr], 0xC0 ; Reserved attribute bits.
    jnz     .bad_directory
    cmp     dword [rel slot_size], 0
    jne     .bad_directory
    mov     edi, [rel slot_cluster]
    cmp     edi, [rbp + mount_volume.root_cluster]
    je      .bad_directory
    call    vfs_dir_busy
    test    eax, eax
    jz      .guards
    lea     rax, [rel directory_busy]
    jmp     .error
.read_only:
    lea     rax, [rel file_read_only]
    jmp     .error
.bad_directory:
    lea     rax, [rel invalid_directory]
    jmp     .error
.not_directory:
    lea     rax, [rel path_not_directory]
    jmp     .error
.name:
    lea     rax, [rel invalid_name]
    jmp     .error
.missing:
    lea     rax, [rel file_missing]
    jmp     .error
.long_name:
    lea     rax, [rel lfn_remove]
    jmp     .error
.write_error:
    mov     byte [rbp + mount_volume.write_error], 1
.error:
    add     rsp, 8
    pop     r12
    pop     rbx
    jmp     print_error

; edi = child head, esi = parent head (zero for the root).
; verify_mutation_tree has already checked ownership and every mirrored
; link, including any continuation beyond an end-of-directory marker.
verify_empty_directory:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12d, edi
    mov     r15d, esi
    test    r15d, r15d
    cmovz   r15d, [rbp + mount_volume.root_cluster]
    call    cluster_lba
    mov     r13, rax
    mov     r14d, [rbp + mount_volume.sectors_per_cluster]
    mov     rdi, r13
    call    read_sector
    test    rax, rax
    jnz     .done
    lea     rsi, [rel sector_buffer]
    mov     rax, '.       '
    cmp     [rsi], rax
    jne     .invalid
    cmp     dword [rsi + 8], (FAT_ATTR_DIRECTORY << 24) | 0x202020
    jne     .invalid
    cmp     dword [rsi + 28], 0
    jne     .invalid
    call    entry_cluster
    cmp     eax, r12d
    jne     .invalid
    add     rsi, FAT_ENTRY_SIZE
    mov     rax, '..      '
    cmp     [rsi], rax
    jne     .invalid
    cmp     dword [rsi + 8], (FAT_ATTR_DIRECTORY << 24) | 0x202020
    jne     .invalid
    cmp     dword [rsi + 28], 0
    jne     .invalid
    call    entry_cluster
    cmp     eax, r15d
    je      .first_entries
    test    eax, eax                  ; Root may be encoded as cluster zero.
    jnz     .invalid
    cmp     r15d, [rbp + mount_volume.root_cluster]
    jne     .invalid
.first_entries:
    mov     ebx, 2 * FAT_ENTRY_SIZE
.entry:
    lea     rsi, [rel sector_buffer]
    mov     al, [rsi + rbx]
    test    al, al
    jz      .empty
    cmp     al, 0xE5
    jne     .not_empty
    add     ebx, FAT_ENTRY_SIZE
    cmp     ebx, BLOCK_SIZE
    jb      .entry
    inc     r13
    dec     r14d
    jnz     .sector
    mov     edi, r12d
    call    get_link
    test    rax, rax
    jnz     .done
    cmp     edx, FAT_END
    jae     .empty
    mov     r12d, edx
    mov     edi, edx
    call    cluster_lba
    mov     r13, rax
    mov     r14d, [rbp + mount_volume.sectors_per_cluster]
.sector:
    mov     rdi, r13
    call    read_sector
    test    rax, rax
    jnz     .done
    xor     ebx, ebx
    jmp     .entry
.invalid:
    lea     rax, [rel invalid_directory]
    jmp     .done
.not_empty:
    lea     rax, [rel directory_not_empty]
    jmp     .done
.empty:
    xor     eax, eax
.done:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

verify_file_slot:
    test    byte [rel slot_attr], 0x10
    jnz     .directory
    test    byte [rel slot_attr], FAT_ATTR_READ_ONLY
    jnz     .read_only
    mov     edi, [rel slot_cluster]
    mov     esi, [rel slot_size]
    jmp     check_chain
.directory:
    lea     rax, [rel name_is_directory]
    ret
.read_only:
    lea     rax, [rel file_read_only]
    ret

; The common writer pads the rest of the new cluster with zeros.
init_dot_entries:
    push    rdi
    lea     rdi, [rel new_dot_entries]
    call    fat_stamp_new
    add     rdi, FAT_ENTRY_SIZE
    call    fat_stamp_new
    pop     rdi
    lea     rdx, [rel new_dot_entries]
    mov     eax, edi
    mov     [rdx + 26], ax
    shr     eax, 16
    mov     [rdx + 20], ax
    mov     eax, [rel new_parent]
    mov     [rdx + FAT_ENTRY_SIZE + 26], ax
    shr     eax, 16
    mov     [rdx + FAT_ENTRY_SIZE + 20], ax
    ret

; Return date in bits 0..15, time in 16..31, fine time in 32..39.
; Zero denotes an unavailable or unrepresentable sample.
extern rtc_read_calendar
fat_read_stamp:
    sub     rsp, 8
    mov     rdi, rsp
    call    rtc_read_calendar
    jc      .invalid
    movzx   eax, word [rsp]
    sub     eax, 1980
    cmp     eax, 127
    ja      .invalid
    shl     eax, 9
    movzx   edx, byte [rsp + 2]
    shl     edx, 5
    or      eax, edx
    or      al, [rsp + 3]
    movzx   edx, byte [rsp + 4]
    shl     edx, 11
    movzx   ecx, byte [rsp + 5]
    shl     ecx, 5
    or      edx, ecx
    movzx   ecx, byte [rsp + 6]
    shr     ecx, 1
    or      edx, ecx
    shl     edx, 16
    or      eax, edx
    test    byte [rsp + 6], 1
    jz      .done
    mov     edx, 100
    shl     rdx, 32
    or      rax, rdx
    jmp     .done
.invalid:
    xor     eax, eax
.done:
    add     rsp, 8
    ret

fat_stamp_new:
    test    rsi, rsi
    jnz     .create
    mov     esi, 0x21
.create:
    mov     rax, rsi
    mov     [rdi + 16], ax
    shr     rax, 16
    mov     [rdi + 14], ax
    shr     eax, 16
    mov     [rdi + 13], al
fat_stamp_write:
    mov     rax, rsi
    mov     [rdi + 18], ax
    mov     [rdi + 24], ax
    shr     rax, 16
    mov     [rdi + 22], ax
    ret

prepare_mutation:

    sub     rsp, 8
    call    fat_flush
    test    rax, rax
    jnz     .done
    mov     byte [rbp + mount_volume.pending_write], 1
    mov     edi, [rbp + mount_volume.fsinfo_lba]
    call    invalidate_fsinfo
    test    rax, rax
    jnz     .done
    mov     edi, [rbp + mount_volume.backup_fsinfo_lba]
    call    invalidate_fsinfo
.done:
    add     rsp, 8
    ret

; rsi = directory entry. Return its first cluster in eax.
entry_cluster:
    movzx   eax, word [rsi + 20]
    shl     eax, 16
    mov     ax, [rsi + 26]
    and     eax, FAT_LINK_MASK
    ret

; edi = validated cluster. Return the mirrored link in edx, or error in rax.
cached_fat_link:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     ebx, edi
    mov     r12d, edi
    shr     r12d, 7
    add     r12d, [rbp + mount_volume.reserved_sectors]
    cmp     r12d, [rel cached_fat_lba]
    jne     .load
    cmp     rbp, [rel cached_fat_volume]
    je      .cached
.load:
    mov     edi, r12d
    call    read_fat_pair
    test    rax, rax
    jnz     .done
    mov     [rel cached_fat_lba], r12d
    mov     [rel cached_fat_volume], rbp
.cached:
    xor     eax, eax
    and     ebx, 127
    lea     rcx, [rel fat_sector_pair]
    mov     edx, [rcx + rbx * 4]
    and     edx, FAT_LINK_MASK
    cmp     dword [rbp + mount_volume.fat_copies], 2
    jne     .done
    mov     esi, [rcx + rbx * 4 + BLOCK_SIZE]
    and     esi, FAT_LINK_MASK
    cmp     edx, esi
    je      .done
    lea     rax, [rel fat_mismatch]
.done:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; Validate exactly as many clusters as the recorded file uses. This also
; prevents a cyclic or out-of-range old chain from being reclaimed.
check_chain:
    lea     rdx, [rel get_link]
    jmp     check_chain_with

check_copy_chain:
    ; Copies already require matching mirrored links, so validate the length
    ; and both mirrors in one pass using the FAT sector cache.
    mov     dword [rel cached_fat_lba], -1
    mov     byte [rel fat_read_link_count], 0
    lea     rdx, [rel fat_read_link]
check_chain_with:
    push    rbx
    push    r12
    push    r13
    push    r14
    sub     rsp, 8
    mov     ebx, edi
    mov     r12d, esi
    mov     r13d, [rbp + mount_volume.sectors_per_cluster]
    mov     r14, rdx
    shl     r13d, 9
    test    r12d, r12d
    jnz     .next
    test    ebx, ebx
    jz      .ok
    jmp     .bad
.next:
    cmp     ebx, 2
    jb      .bad
    cmp     ebx, [rbp + mount_volume.last_cluster]
    ja      .bad
    mov     edi, ebx
    call    r14
    test    rax, rax
    jnz     .done
    cmp     r12d, r13d
    jbe     .last
    cmp     edx, FAT_END
    jae     .bad
    sub     r12d, r13d
    mov     ebx, edx
    jmp     .next
.last:
    cmp     edx, FAT_END
    jb      .bad
.ok:
    mov     edx, ebx                   ; Last cluster, or zero for an empty file.
    xor     eax, eax
    jmp     .done
.bad:
    lea     rax, [rel invalid_chain]
.done:
    add     rsp, 8
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

; Read-only walks may span the entire chain. Poll every 64 links to avoid
; reading the console I/O ports on every cached FAT lookup.
fat_read_link:
    inc     byte [rel fat_read_link_count]
    test    byte [rel fat_read_link_count], 63
    jnz     cached_fat_link
    sub     rsp, 8
    call    jobs_disk_poll
    call    console_cancel_check
    add     rsp, 8
    test    rax, rax
    jz      cached_fat_link
    ret

free_chain:
    push    rbx
    push    r12
    sub     rsp, 8
    mov     ebx, edi
    test    ebx, ebx
    jz      .done
.next:
    mov     edi, ebx
    call    get_link
    test    rax, rax
    jnz     .return
    mov     r12d, edx
    mov     edi, ebx
    xor     esi, esi
    call    set_link
    test    rax, rax
    jnz     .return
    mov     ebx, r12d
    cmp     ebx, FAT_END
    jb      .next
.done:
    xor     eax, eax
.return:
    add     rsp, 8
    pop     r12
    pop     rbx
    ret

; A cluster is free only when every FAT marks it free. edi allows cancellation.
find_free:
    push    rbx
    push    r12
    mov     r12d, edi
    mov     ebx, [rel alloc_cursor]
.sector:
    test    r12d, r12d
    jz      .range
    call    console_cancel_pending
    test    rax, rax
    jnz     .done
.range:
    cmp     ebx, [rbp + mount_volume.last_cluster]
    ja      .full
    mov     edi, ebx
    shr     edi, 7
    add     edi, [rbp + mount_volume.reserved_sectors]
    call    read_fat_pair
    test    rax, rax
    jnz     .done
    lea     rcx, [rel fat_sector_pair]
    mov     r8, rcx
    cmp     dword [rbp + mount_volume.fat_copies], 2
    jne     .next
    lea     r8, [rcx + BLOCK_SIZE]
.next:
    mov     edx, ebx
    and     edx, 127
    mov     esi, [rcx + rdx * 4]
    or      esi, [r8 + rdx * 4]
    test    esi, FAT_LINK_MASK
    jz      .found
    inc     ebx
    cmp     ebx, [rbp + mount_volume.last_cluster]
    ja      .full
    test    ebx, 127
    jnz     .next
    jmp     .sector
.found:
    mov     edx, ebx
    inc     ebx
    mov     [rel alloc_cursor], ebx
    jmp     .done
.full:
    xor     eax, eax
    xor     edx, edx
.done:
    pop     r12
    pop     rbx
    ret

; Mark optional free-count/allocation hints unknown without relying on them.
invalidate_fsinfo:
    test    edi, edi
    jz      .skip
    cmp     edi, [rbp + mount_volume.reserved_sectors]
    jae     .skip
    push    rbx
    mov     ebx, edi
    call    read_sector
    test    rax, rax
    jnz     .done
    lea     rcx, [rel sector_buffer]
    cmp     dword [rcx], 0x41615252
    jne     .done
    cmp     dword [rcx + 484], 0x61417272
    jne     .done
    cmp     dword [rcx + 508], 0xAA550000
    jne     .done
    mov     qword [rcx + 488], -1
    mov     edi, ebx
    call    write_sector
.done:
    pop     rbx
    ret
.skip:
    xor     eax, eax
    ret

; Append a zeroed cluster to the verified directory tail. Keep it
; unreachable until its end-of-directory marker is durable.
; Return success with slot_lba still zero when the disk is full.
extend_directory:
    push    rbx
    push    r12
    push    r13
    xor     edi, edi                 ; Directory growth is committed.
    call    find_free
    test    rax, rax
    jnz     .done
    test    edx, edx
    jz      .done
    mov     ebx, edx
    mov     edi, ebx
    mov     esi, FAT_END_MARKER
    call    set_link
    test    rax, rax
    jnz     .done
    mov     edi, ebx
    call    cluster_lba
    mov     r12, rax
    mov     r13d, [rbp + mount_volume.sectors_per_cluster]
    lea     rdi, [rel sector_buffer]
    xor     eax, eax
    mov     ecx, BLOCK_SIZE / 8
    rep     stosq
.zero_sector:
    mov     rdi, r12
    call    write_sector
    test    rax, rax
    jnz     .done
    inc     r12
    dec     r13d
    jnz     .zero_sector
    call    fat_flush
    test    rax, rax
    jnz     .done
    mov     edi, [rel slot_dir_cluster]
    mov     esi, ebx
    call    set_link
    test    rax, rax
    jnz     .done
    mov     edi, ebx
    call    cluster_lba
    mov     [rel slot_lba], rax
    mov     dword [rel slot_offset], 0
    mov     byte [rel slot_at_end], 1
    xor     eax, eax
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; When reusing an end marker in the last slot of a sector, preserve the
; marker in the following sector if there is one.
preserve_end_marker:
    cmp     byte [rel slot_at_end], 0
    je      .skip
    cmp     dword [rel slot_offset], BLOCK_SIZE - FAT_ENTRY_SIZE
    jne     .skip
    push    rbx
    mov     rbx, [rel slot_lba]
    inc     rbx
    cmp     dword [rel slot_dir_left], 1
    jne     .read
    mov     edi, [rel slot_dir_cluster]
    call    get_link
    test    rax, rax
    jnz     .done
    cmp     edx, FAT_END
    jae     .done
    mov     edi, edx
    call    cluster_lba
    test    rax, rax
    jz      .bad
    mov     rbx, rax
.read:
    mov     rdi, rbx
    call    read_sector
    test    rax, rax
    jnz     .done
    mov     byte [rel sector_buffer], 0
    mov     rdi, rbx
    call    write_sector
    jmp     .done
.bad:
    lea     rax, [rel invalid_chain]
.done:
    pop     rbx
    ret
.skip:
    xor     eax, eax
    ret

print_unmounted:
    lea     rdi, [rel no_mount]
    jmp     console_write_cstr
print_fat_readonly:
    lea     rdi, [rel fat_readonly]
    jmp     console_write_cstr

print_write_blocked:
    lea     rdi, [rel blocked_text]
    jmp     console_write_cstr
print_error:
    mov     rdi, rax
    jmp     console_write_cstr

section .rodata
short_punctuation:  db "!#$%&'()-@^_`{}~", 0
fat_mounted_ro: db "FAT32 mounted read-only.", 10, 0
mounted_text:       db "FAT32 mounted.", 10, 0
unmounted_text:     db "FAT32 unmounted.", 10, 0
already_mounted:    db "Unmount the current FAT32 volume first.", 10, 0
no_mount:           db "No FAT32 volume mounted.", 10, 0
unsupported_volume: db "Unsupported or invalid FAT32 volume.", 10, 0
invalid_name:       db "Use a short FAT name (8.3).", 10, 0
global file_missing
file_missing:       db "Disk file not found.", 10, 0
invalid_chain:      db "Invalid or unsupported FAT32 cluster chain.", 10, 0
file_read_only:     db "Disk file is read-only.", 10, 0
name_is_directory:  db "Disk name refers to a directory.", 10, 0
directory_missing:   db "FAT32 directory not found.", 10, 0
directory_busy:      db "FAT32 directory is in use.", 10, 0
directory_not_empty: db "FAT32 directory is not empty.", 10, 0
invalid_directory:   db "Invalid FAT32 directory metadata.", 10, 0
duplicate_name:     db "Duplicate FAT32 short name.", 10, 0
lfn_remove:         db "Cannot remove a FAT32 file with long-name entries.", 10, 0
root_full:          db "FAT32 directory is full.", 10, 0
volume_full:        db "FAT32 volume is full.", 10, 0
same_copy_file:     db "Source and destination are the same file.", 10, 0
file_large:         db "File is too large for this FAT32 writer.", 10, 0
global fat_saved
fat_saved:          db "Disk file saved.", 10, 0
directory_saved:    db "Directory created.", 10, 0
directory_exists:   db "File or directory already exists.", 10, 0
global fat_readonly
fat_readonly: db "FAT32 is read-only.", 10, 0
blocked_text:       db "FAT32 writes stopped after an I/O error.", 10, 0

section .data
%macro dot_entry 1
    db %1, FAT_ATTR_DIRECTORY, 0, 0
    dw 0, 0x21, 0x21, 0, 0, 0x21, 0
    dd 0
%endmacro
new_dot_entries:
    dot_entry ".          "
    dot_entry "..         "

section .bss
alignb 8
new_parent:           resd 1
alignb 8
copy_volume:          resq 1
copy_entry_lba:       resq 1
copy_next_sector:     resq 1
cached_fat_volume:    resq 1
copy_entry_offset:    resd 1
copy_cluster:         resd 1
copy_sectors_left:    resd 1
slot_lba:             resq 1
slot_offset:         resd 1
slot_dir_cluster:    resd 1
slot_dir_left:       resd 1
slot_size:           resd 1
slot_cluster:        resd 1
new_size:            resd 1
new_head:            resd 1
old_head:            resd 1
cached_fat_lba:      resd 1
alloc_cursor:        resd 1
fat_read_link_count: resb 1
slot_found:          resb 1
slot_at_end:         resb 1
slot_attr:           resb 1
slot_lfn:            resb 1
pending_lfn:         resb 1
name_buf:            resb 11
alignb 16
fat_sector_pair:      resb 2 * BLOCK_SIZE
sector_buffer:       resb BLOCK_SIZE

%include "fat32_check.inc"
%include "fat32_copy.inc"
%include "fat32_stream.inc"
%include "fat32_output.inc"
%include "fat32_move.inc"

section .text
fat_flush:
    mov     eax, [rbp + mount_volume.device]
    mov     [rel block_selected], eax
    jmp     block_flush

; rbp = mount. Return total/free/available bytes in rdx/rcx/r8, error in rax.
section .text
global fat_space
fat_space:
    push    rbx
    push    r12
    mov     ebx, 2
    xor     r12d, r12d
.sector:
    mov     edi, ebx
    shr     edi, 7
    add     edi, [rbp + mount_volume.reserved_sectors]
    call    read_fat_pair               ; Polls Ctrl+C before each sector read.
    test    rax, rax
    jnz     .done
    lea     rdi, [rel fat_sector_pair]
    mov     rsi, rdi
    cmp     dword [rbp + mount_volume.fat_copies], 2
    jne     .cluster
    add     rsi, BLOCK_SIZE
.cluster:
    mov     ecx, ebx
    and     ecx, 127
    mov     eax, [rdi + rcx * 4]
    or      eax, [rsi + rcx * 4]
    test    eax, FAT_LINK_MASK
    jnz     .next
    inc     r12d
.next:
    inc     ebx
    cmp     ebx, [rbp + mount_volume.last_cluster]
    ja      .counts
    test    bl, 127
    jnz     .cluster
    jmp     .sector
.counts:
    lea     edx, [rbx - 2]
    mov     eax, [rbp + mount_volume.sectors_per_cluster]
    shl     eax, 9
    imul    rdx, rax
    mov     rcx, r12
    imul    rcx, rax
    mov     r8, rcx
    xor     eax, eax
.done:
    pop     r12
    pop     rbx
    ret
