; Boot archive and page-backed writable RAM files.
bits 64
default rel

%include "os_constants.inc"

%define TAR_BLOCK         512
%define TAR_NAME_SIZE     RAMFS_NAME_BYTES
%define TAR_SIZE          124
%define TAR_CHECKSUM      148
%define TAR_CHECKSUM_SIZE 8
%define TAR_TYPE          156
%define TAR_MAGIC         257
%define TAR_PREFIX        345

%define FILE_NEXT 0
%define FILE_SIZE 8                    ; uint32 byte count
%define FILE_MAP  12                   ; First virtual page, or zero for direct access
%define FILE_NAME 16
%define FILE_DATA RAMFS_FILE_DATA

%define INDEX_BUCKETS     2048
; The archive and its index pages use low physical addresses.
%define INDEX_HASH_NEXT   0
%define INDEX_HEADER      4
%define INDEX_FILE_SIZE   8
%define INDEX_ORDER_NEXT  12
%define INDEX_ORDER_LINK  16
%define INDEX_SHADOWED    20
%define INDEX_RECORD_SIZE 24
%define INDEX_PAGE_DATA   4
%define INDEX_PAGE_RECORDS ((PAGE_SIZE - INDEX_PAGE_DATA) / INDEX_RECORD_SIZE)

extern console_write_interruptible, console_cancel_commit
extern console_write_cstr
extern console_putc
extern str_eq
extern page_alloc, page_alloc_any
extern page_free
extern jobs_invalidate_file, pml4_table

%include "ramfs_pages.inc"

section .text
global ramfs_mount
global ramfs_ls, ramfs_visit
global ramfs_cat
global ramfs_write, ramfs_append
global ramfs_stage_append, ramfs_stage_commit, ramfs_stage_abort
global ramfs_touch
global ramfs_rm
global ramfs_lookup
global ramfs_not_found
global ramfs_filename_length

; rdi = Multiboot info. Publish the archive only after validating every entry.
ramfs_mount:
    lea     rax, [rel ramfs_pdpt + TABLE_RW]
    mov     [rel pml4_table + RAMFS_PML4_SLOT*8], rax
    push    rbx
    push    r12
    push    r13
    lea     rax, [rel no_archive]
    mov     [rel archive_error], rax
    mov     rax, LOW_PHYS_END - MBI_SIZE
    test    rdi, rdi
    jz      .done
    cmp     rdi, rax
    ja      .invalid
    test    dword [rdi + MBI_FLAGS], 1 << 3
    jz      .done

    cmp     dword [rdi + MBI_MODS_COUNT], 0
    je      .done
    mov     edi, [rdi + MBI_MODS_ADDR]
    mov     eax, HIGH_MMIO_BASE - MB_MODULE_SIZE
    test    edi, edi
    jz      .invalid
    cmp     edi, eax
    ja      .invalid
    mov     ebx, [rdi]
    mov     r12d, [rdi + 4]
    mov     eax, HIGH_MMIO_BASE
    test    ebx, ebx
    jz      .invalid
    cmp     r12, rax
    ja      .invalid
    cmp     rbx, r12
    jae     .invalid

    lea     rax, [rel archive_index_seed]
    mov     [rel archive_index_page], eax
    lea     rax, [rel archive_index_head]
    mov     [rel archive_index_tail_link], eax
    mov     r13, rbx
.scan:
    mov     rdi, r13
    mov     rsi, r12
    call    tar_entry
    test    rax, rax
    js      .discard_invalid
    jz      .mounted
    mov     rbx, rax
    mov     rdi, r13
    mov     rsi, rdx
    call    index_archive_entry
    test    rax, rax
    jz      .out_of_memory
    mov     r13, rbx
    jmp     .scan

.mounted:
    mov     byte [rel archive_mounted], 1
    jmp     .done
.discard_invalid:
    call    discard_archive_index
.invalid:
    lea     rax, [rel bad_archive]
    jmp     .unavailable
.out_of_memory:
    call    discard_archive_index
    lea     rax, [rel no_index_memory]
.unavailable:
    mov     [rel archive_error], rax
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; Index the validated header in rdi and its payload size in rsi.
; Return the record, or zero if its storage could not be allocated.
index_archive_entry:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    call    find_archived
    test    rax, rax
    jnz     .replace

    mov     r13, rdx
    call    allocate_index_record
    test    rax, rax
    jz      .done
    mov     ecx, [r13]
    mov     [rax + INDEX_HASH_NEXT], ecx
    mov     [r13], eax
    mov     byte [rax + INDEX_SHADOWED], 0
    jmp     .append

.replace:
    ; Move the existing name to the position of its final occurrence.
    mov     ecx, [rax + INDEX_ORDER_NEXT]
    test    ecx, ecx
    jz      .store
    mov     edx, [rax + INDEX_ORDER_LINK]
    mov     [rdx], ecx
    mov     [rcx + INDEX_ORDER_LINK], edx
.append:
    mov     ecx, [rel archive_index_tail_link]
    mov     [rax + INDEX_ORDER_LINK], ecx
    mov     [rcx], eax
    mov     dword [rax + INDEX_ORDER_NEXT], 0
    lea     rcx, [rax + INDEX_ORDER_NEXT]
    mov     [rel archive_index_tail_link], ecx
.store:
    mov     [rax + INDEX_HEADER], ebx
    mov     [rax + INDEX_FILE_SIZE], r12d
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

allocate_index_record:
    mov     ecx, [rel archive_index_used]
    mov     eax, [rel archive_index_page]
    cmp     ecx, INDEX_PAGE_RECORDS
    jb      .slot
    sub     rsp, 8
    call    page_alloc
    add     rsp, 8
    test    rax, rax
    jz      .done
    mov     ecx, [rel archive_index_page]
    mov     [rax], ecx
    mov     [rel archive_index_page], eax
    xor     ecx, ecx
.slot:
    lea     edx, [rcx + 1]
    mov     [rel archive_index_used], edx
    imul    ecx, INDEX_RECORD_SIZE
    lea     rax, [rax + rcx + INDEX_PAGE_DATA]
.done:
    ret

discard_archive_index:
    push    rbx
    lea     rbx, [rel archive_index_seed]
.free_page:
    mov     edi, [rel archive_index_page]
    cmp     rdi, rbx
    je      .clear
    mov     eax, [rdi]
    mov     [rel archive_index_page], eax
    call    page_free
    jmp     .free_page
.clear:
    mov     dword [rel archive_index_head], 0
    mov     dword [rel archive_index_used], 0
    lea     rdi, [rel archive_index_buckets]
    mov     ecx, INDEX_BUCKETS
    xor     eax, eax
    rep     stosd
    pop     rbx
    ret

; rdi = header, rsi = archive end. Return the next header in rax and file
; size in rdx, or rax = 0 at the end of the archive, -1 on invalid input.
tar_entry:
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    lea     rax, [rbx + TAR_BLOCK]
    cmp     rax, r12
    ja      .bad
    cmp     byte [rbx], 0
    je      .end_marker

    cmp     dword [rbx + TAR_MAGIC], 'usta'
    jne     .bad
    cmp     word [rbx + TAR_MAGIC + 4], 'r'
    jne     .bad
    cmp     word [rbx + TAR_MAGIC + 6], '00'
    jne     .bad
    cmp     byte [rbx + TAR_PREFIX], 0
    jne     .bad
    mov     al, [rbx + TAR_TYPE]
    test    al, al
    jz      .name
    cmp     al, '0'
    jne     .bad

.name:
    mov     rdi, rbx
    call    ramfs_filename_length
    test    eax, eax
    jz      .bad

    lea     rdi, [rbx + TAR_CHECKSUM]
    mov     ecx, TAR_CHECKSUM_SIZE
    call    tar_octal
    mov     r13, rax
    xor     ecx, ecx
    mov     edx, TAR_CHECKSUM_SIZE * ' '
.sum:
    movzx   eax, byte [rbx + rcx]
    add     edx, eax
    inc     ecx
    cmp     ecx, TAR_CHECKSUM
    jne     .sum_tail
    add     ecx, TAR_CHECKSUM_SIZE
.sum_tail:
    cmp     ecx, TAR_BLOCK
    jb      .sum
    cmp     rdx, r13
    jne     .bad

    lea     rdi, [rbx + TAR_SIZE]
    mov     ecx, 12
    call    tar_octal
    test    rax, rax
    js      .bad
    mov     rdx, rax
    add     rax, TAR_BLOCK - 1
    and     rax, -TAR_BLOCK
    lea     rax, [rbx + rax + TAR_BLOCK]
    cmp     rax, r12
    ja      .bad
    jmp     .return

.end_marker:
    lea     rax, [rbx + 2 * TAR_BLOCK]
    cmp     rax, r12
    ja      .bad
    xor     eax, eax
    mov     rdi, rbx
    mov     ecx, 2 * TAR_BLOCK / 8
    repe    scasq
    je      .return

.bad:
    mov     rax, -1
.return:
    pop     r13
    pop     r12
    pop     rbx
    ret

; Parse a fixed-width, ASCII octal tar field. Widths are at most 12 bytes.
tar_octal:
    xor     eax, eax
.leading_space:
    cmp     byte [rdi], ' '
    jne     .first_digit
    inc     rdi
    dec     ecx
    jnz     .leading_space
    jmp     .bad
.first_digit:
    cmp     byte [rdi], '0'
    jb      .bad
    cmp     byte [rdi], '7'
    ja      .bad
.digits:
    movzx   edx, byte [rdi]
    sub     edx, '0'
    cmp     edx, 7
    ja      .padding
    lea     rax, [rax * 8 + rdx]
    inc     rdi
    dec     ecx
    jnz     .digits
    ret
.padding:
    cmp     byte [rdi], 0
    je      .advance
    cmp     byte [rdi], ' '
    jne     .bad
.advance:
    inc     rdi
    dec     ecx
    jnz     .padding
    ret
.bad:
    mov     rax, -1
    ret

; Return the name length, or zero for an invalid flat filename.
ramfs_filename_length:
    xor     eax, eax
    cmp     byte [rdi], 0
    je      .bad
    cmp     byte [rdi], ' '
    je      .bad
.next:
    cmp     eax, TAR_NAME_SIZE
    jae     .bad
    mov     dl, [rdi + rax]
    test    dl, dl
    jz      .end
    cmp     dl, ' '
    jb      .bad
    cmp     dl, '~'
    ja      .bad
    cmp     dl, '/'
    je      .bad
    inc     eax
    jmp     .next
.end:
    cmp     byte [rdi + rax - 1], ' '
    jne     .done
.bad:
    xor     eax, eax
.done:
    ret

; Return the writable record in rax. rdx points to its incoming link,
; or to the last link in the list when the name does not exist.
find_writable:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    lea     rbx, [rel writable_head]
.next:
    mov     r13, [rbx]
    test    r13, r13
    jz      .done
    mov     rdi, r12
    lea     rsi, [r13 + FILE_NAME]
    call    str_eq
    test    eax, eax
    jnz     .done
    lea     rbx, [r13 + FILE_NEXT]
    jmp     .next
.done:
    mov     rax, r13
    mov     rdx, rbx
    pop     r13
    pop     r12
    pop     rbx
    ret

; Return the indexed record in rax and the bucket address in rdx.
find_archived:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     eax, 2166136261              ; FNV-1a offset basis
.hash:
    movzx   ecx, byte [rdi]
    test    ecx, ecx
    jz      .bucket
    xor     eax, ecx
    imul    eax, 16777619
    inc     rdi
    jmp     .hash
.bucket:
    and     eax, INDEX_BUCKETS - 1
    lea     rbx, [rel archive_index_buckets]
    lea     rbx, [rbx + rax * 4]
    mov     r13d, [rbx]
.next:
    test    r13, r13
    jz      .done
    mov     rdi, r12
    mov     esi, [r13 + INDEX_HEADER]
    call    str_eq
    test    eax, eax
    jnz     .done
    mov     r13d, [r13 + INDEX_HASH_NEXT]
    jmp     .next
.done:
    mov     rax, r13
    mov     rdx, rbx
    pop     r13
    pop     r12
    pop     rbx
    ret

ramfs_ls:
    cmp     byte [rel archive_mounted], 0
    jne     .list
    cmp     qword [rel writable_head], 0
    je      ramfs_unavailable
.list:
    xor     edx, edx
; rdx = optional callback(name, length, flags).
ramfs_visit:
    push    rbx
    push    r12
    mov     r12, rdx
    mov     ebx, [rel archive_index_head]
.archive_entry:
    test    rbx, rbx
    jz      .writable
    cmp     byte [rbx + INDEX_SHADOWED], 0
    jne     .next_archive
    test    r12, r12
    jnz     .archive_name
    mov     edi, [rbx + INDEX_HEADER]
    add     rdi, 136                    ; tar modification time
    mov     ecx, 12
    call    tar_octal
    mov     rsi, rax
    mov     edi, [rbx + INDEX_FILE_SIZE]
    xor     edx, edx
    extern ls_prefix
    call    ls_prefix
.archive_name:
    mov     edi, [rbx + INDEX_HEADER]
    call    .emit
    test    rax, rax
    jnz     .done
.next_archive:
    mov     ebx, [rbx + INDEX_ORDER_NEXT]
    jmp     .archive_entry
.writable:
    mov     rbx, [rel writable_head]
.writable_entry:
    test    rbx, rbx
    jz      .success
    test    r12, r12
    jnz     .writable_name
    mov     edi, [rbx + FILE_SIZE]
    mov     rsi, -1
    xor     edx, edx
    call    ls_prefix
.writable_name:
    lea     rdi, [rbx + FILE_NAME]
    call    .emit
    test    rax, rax
    jnz     .done
    mov     rbx, [rbx + FILE_NEXT]
    jmp     .writable_entry
.success:
    xor     eax, eax
.done:
    pop     r12
    pop     rbx
    ret
.emit:
    test    r12, r12
    jz      print_filename
    xor     esi, esi
.length:
    cmp     byte [rdi + rsi], 0
    je      .visit
    inc     esi
    jmp     .length
.visit:
    xor     edx, edx
    jmp     r12

print_filename:
    sub     rsp, 8
    call    console_write_cstr
    mov     edi, 10
    call    console_putc
    xor     eax, eax
    add     rsp, 8
    ret

ramfs_cat:
    cmp     byte [rdi], 0
    je      .usage
    sub     rsp, 8
    call    ramfs_lookup
    add     rsp, 8
    test    rax, rax
    jz      ramfs_not_found
    mov     rdi, rax
    mov     rsi, rdx
    jmp     print_file
.usage:
    lea     rdi, [rel cat_usage]
    jmp     console_write_cstr

; Look up a filename in rdi, preferring the writable copy.
; Return its data pointer in rax (zero on a miss), size in rdx,
; ecx = 1 if writable or 0 if archived, and the stable file identity in r8.
ramfs_lookup:
    push    r12
    mov     r12, rdi
    call    find_writable
    test    rax, rax
    jz      .archive
    mov     r8, rax
    mov     edx, [rax + FILE_SIZE]
    mov     rdi, rax
    call    file_data
    mov     ecx, 1
    jmp     .done
.archive:
    mov     rdi, r12
    call    find_archived
    xor     ecx, ecx
    test    rax, rax
    jz      .done
    mov     edx, [rax + INDEX_FILE_SIZE]
    mov     eax, [rax + INDEX_HEADER]
    add     rax, TAR_BLOCK
    mov     r8, rax
.done:
    pop     r12
    ret

ramfs_touch:
    push    rbx
    mov     rbx, rdi
    call    ramfs_lookup
    mov     rdi, rbx
    pop     rbx
    test    rax, rax
    jnz     .done
    xor     esi, esi
    xor     edx, edx
    jmp     ramfs_write
.done:
    ret

; rdi = flat file name, rsi = bytes, rdx = length. Return zero on success.
ramfs_write:
    push    rdi
    push    rsi
    push    rdx
    call    console_cancel_commit
    pop     rdx
    pop     rsi
    pop     rdi
    test    rax, rax
    jnz     .error
    xor     ecx, ecx
    sub     rsp, 8
    call    ramfs_replace
    add     rsp, 8
    test    rax, rax
    jz      .done
.error:
    mov     rdi, rax
    sub     rsp, 8
    call    console_write_cstr
    add     rsp, 8
    mov     eax, 1
.done:
    ret

new_record:
    call    page_alloc_any
    test    rax, rax
    jz      .out
    mov     qword [rax + FILE_SIZE], 0 ; Size and virtual page number.
.out:
    ret

; rdi = name. Either copy rdx bytes from rsi, or adopt the unlinked
; record in rcx. All fallible allocation precedes replacing a live file.
ramfs_replace:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    mov     r15, rcx
    cmp     r14, RAMFS_FILE_MAX
    ja      .large
    call    ramfs_filename_length
    test    eax, eax
    jz      .bad_name
    inc     eax
    mov     [rsp], eax
    mov     rdi, r12
    call    find_writable
    mov     rbx, rax                    ; Old physical record or zero.
    mov     rbp, rdx                    ; Incoming list link.
    test    r15, r15
    jnz     .publish
    mov     r15, rbx
    test    rbx, rbx
    jnz     .reserve
    call    new_record
    test    rax, rax
    jz      .oom
    mov     r15, rax
.reserve:
    mov     rdi, r15
    mov     esi, r14d
    call    file_resize
    test    rax, rax
    jnz     .failed
    mov     rdi, r15
    call    file_data
    mov     rdi, rax
    mov     rsi, r13
    mov     ecx, r14d
    rep     movsb
    mov     [r15 + FILE_SIZE], r14d
.publish:
    test    rbx, rbx
    jz      .new
    mov     r8d, RAM_MOUNT
    mov     r9, rbx
    call    jobs_invalidate_file
    cmp     rbx, r15
    je      .success
    mov     rax, [rbx + FILE_NEXT]
    mov     [r15 + FILE_NEXT], rax
    mov     rdi, rbx
    call    file_free
    jmp     .link
.new:
    mov     qword [r15 + FILE_NEXT], 0
    mov     rdi, r12
    call    find_archived
    test    rax, rax
    jz      .link
    mov     byte [rax + INDEX_SHADOWED], 1
.link:
    mov     rsi, r12
    lea     rdi, [r15 + FILE_NAME]
    mov     ecx, [rsp]
    rep     movsb
    mov     [rbp], r15
.success:
    xor     eax, eax
    jmp     .done
.failed:
    test    rbx, rbx
    jnz     .done
    mov     rdi, r15
    call    page_free                  ; Growth already rolled back.
.oom:
    lea     rax, [rel ramfs_no_free_pages]
    jmp     .done
.large:
    lea     rax, [rel file_too_long]
    jmp     .done
.bad_name:
    lea     rax, [rel invalid_name]
.done:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; rdi = physical record, rsi = bytes, rdx = length. The previous prefix
; remains readable through handles opened before the append.
ramfs_append:
    mov     eax, [rdi + FILE_SIZE]
    mov     ecx, RAMFS_FILE_MAX
    sub     ecx, eax
    cmp     rdx, rcx
    ja      .large
    push    rbx
    push    r12
    push    r13
    mov     rbx, rdi
    mov     r12, rsi
    lea     r13d, [rax + rdx]
    mov     esi, r13d
    call    file_resize
    test    rax, rax
    jnz     .done
    mov     rdi, rbx
    call    file_data
    mov     edx, [rbx + FILE_SIZE]
    lea     rdi, [rax + rdx]
    mov     rsi, r12
    mov     ecx, r13d
    sub     ecx, edx
    rep     movsb
    mov     [rbx + FILE_SIZE], r13d
    xor     eax, eax
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret
.large:
    lea     rax, [rel file_too_long]
    ret

; One foreground transfer. A small replacement can still succeed when
; the old file owns the last free page. Promote the scratch record only
; when it overflows, and transfer ownership at commit without a second copy.
; rdi = bytes, esi = length.
ramfs_stage_append:
    mov     edx, esi
    mov     rsi, rdi
    mov     rdi, [rel staged_record]
    test    rdi, rdi
    jnz     ramfs_append
    lea     rdi, [rel staged_small]
    mov     eax, [rdi + FILE_SIZE]
    add     rax, rdx
    cmp     rax, PAGE_SIZE - FILE_DATA
    jbe     ramfs_append
    push    rsi
    push    rdx
    sub     rsp, 8
    call    new_record
    add     rsp, 8
    pop     rdx
    pop     rsi
    test    rax, rax
    jz      .oom
    mov     [rel staged_record], rax
    push    rsi
    lea     rsi, [rel staged_small]
    mov     rdi, rax
    mov     ecx, PAGE_SIZE / 8
    rep     movsq
    pop     rsi
    mov     rdi, rax
    jmp     ramfs_append
.oom:
    lea     rax, [rel ramfs_no_free_pages]
    ret

ramfs_stage_commit:
    mov     rcx, [rel staged_record]
    lea     rsi, [rel staged_small + FILE_DATA]
    mov     edx, [rel staged_small + FILE_SIZE]
    sub     rsp, 8
    call    ramfs_replace
    add     rsp, 8
    test    rax, rax
    jnz     .done
    mov     [rel staged_record], rax
.done:
    ret

ramfs_stage_abort:
    xor     eax, eax
    mov     [rel staged_small + FILE_SIZE], eax
    mov     rdi, [rel staged_record]
    mov     [rel staged_record], rax
    test    rdi, rdi
    jnz     file_free
    ret

ramfs_rm:
    cmp     byte [rdi], 0
    je      .usage
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    call    find_writable
    test    rax, rax
    jz      .archive
    mov     rbx, rdx
    mov     r13, [rax + FILE_NEXT]
    mov     r8d, RAM_MOUNT
    mov     r9, rax
    call    jobs_invalidate_file
    mov     [rbx], r13
    mov     rdi, rax
    call    file_free
    mov     rdi, r12
    call    find_archived
    test    rax, rax
    jz      .done
    mov     byte [rax + INDEX_SHADOWED], 0
    jmp     .done
.archive:
    mov     rdi, r12
    call    find_archived
    test    rax, rax
    jz      .missing
    lea     rdi, [rel read_only]
    call    console_write_cstr
    jmp     .done
.missing:
    call    ramfs_not_found
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret
.usage:
    lea     rdi, [rel rm_usage]
    jmp     console_write_cstr

print_file:
    test    rsi, rsi
    jz      .done
    push    rbx
    xor     ebx, ebx
    cmp     byte [rdi + rsi - 1], 10
    setne   bl
    call    console_write_interruptible
    mov     edx, ebx
    pop     rbx
    test    rax, rax
    jnz     .interrupted
    test    edx, edx
    jz      .done
    mov     edi, 10
    jmp     console_putc
.done:
    ret

.interrupted:
    mov     rdi, rax
    jmp     console_write_cstr

ramfs_not_found:
    cmp     byte [rel archive_mounted], 0
    jne     .missing
    cmp     qword [rel writable_head], 0
    je      ramfs_unavailable
.missing:
    lea     rdi, [rel missing_file]
    jmp     console_write_cstr

ramfs_unavailable:
    mov     rdi, [rel archive_error]
    jmp     console_write_cstr

section .rodata
no_archive:   db "No RAM filesystem loaded.", 10, 0
bad_archive:  db "Invalid RAM filesystem archive.", 10, 0
no_index_memory: db "No free pages for the RAM filesystem index.", 10, 0
missing_file: db "File not found.", 10, 0
cat_usage:    db "Usage: cat FILE", 10, 0
rm_usage:     db "Usage: rm FILE", 10, 0
read_only:    db "Archive file is read-only.", 10, 0
invalid_name: db "Invalid RAM filename.", 10, 0
file_too_long: db "RAM file exceeds 64 MiB.", 10, 0
global ramfs_no_free_pages
ramfs_no_free_pages: db "No free pages for a RAM file.", 10, 0

section .bss
alignb 8
archive_error: resq 1
writable_head: resq 1
staged_record: resq 1
staged_small:  resb PAGE_SIZE
archive_index_head: resd 1
archive_index_tail_link: resd 1
archive_index_page: resd 1
archive_index_buckets: resd INDEX_BUCKETS
; Keep small archives usable even when the bootloader supplies no memory map.
archive_index_seed: resb PAGE_SIZE
archive_index_used: resd 1
archive_mounted: resb 1
