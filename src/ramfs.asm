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
%define FILE_SIZE 8
%define FILE_NAME 16
%define FILE_DATA RAMFS_FILE_DATA

%define INDEX_BUCKETS     2048
; Archive addresses, file sizes, and allocator pages fit below 4 GiB.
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
extern jobs_invalidate_file

section .text
global ramfs_mount
global ramfs_ls, ramfs_visit
global ramfs_cat
global ramfs_write, ramfs_reserve_write, ramfs_publish_write, ramfs_append
global ramfs_touch
global ramfs_rm
global ramfs_lookup
global ramfs_not_found
global ramfs_filename_length

; rdi = Multiboot info. Publish the archive only after validating every entry.
ramfs_mount:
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
    mov     rdi, [rbx + FILE_SIZE]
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
; and ecx = 1 if writable or 0 if archived.
ramfs_lookup:
    push    r12
    mov     r12, rdi
    call    find_writable
    test    rax, rax
    jz      .archive
    mov     rdx, [rax + FILE_SIZE]
    add     rax, FILE_DATA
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

; One page holds metadata and the file data. Replacing a file
; reuses its page. The boot archive stays available underneath the copy.
; rdi = flat file name, rsi = bytes, rdx = length. Return zero on success.
ramfs_write:
    push    r12
    push    r13
    push    r14
    mov     r12, rdi
    mov     r13, rsi
    mov     r14, rdx
    cmp     r14, RAMFS_FILE_MAX
    ja      .too_long
    call    console_cancel_commit
    test    rax, rax
    jnz     .error
    mov     rdi, r12
    call    ramfs_reserve_write
    jc      .error
    mov     rdi, rax
    mov     rsi, r13
    mov     rcx, rdx
    mov     rdx, r14
    call    ramfs_publish_write
    xor     eax, eax
    jmp     .done
.too_long:
    lea     rax, [rel file_too_long]
.error:
    mov     rdi, rax
    call    console_write_cstr
    mov     eax, 1
.done:
    pop     r14
    pop     r13
    pop     r12
    ret

; rdi = flat name. Return the data page in rax and a publication link in rdx.
; A zero link means an existing writable file. A new page stays unlinked until
; publication, and the caller must free it on failure. CF returns an error.
ramfs_reserve_write:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    call    ramfs_filename_length
    test    eax, eax
    jz      .bad_name
    mov     ebx, eax
    mov     rdi, r12
    call    find_writable
    test    rax, rax
    jnz     .existing
    mov     r13, rdx
    call    page_alloc_any
    test    rax, rax
    jz      .out_of_memory
    mov     qword [rax + FILE_NEXT], 0
    lea     rdi, [rax + FILE_NAME]
    mov     rsi, r12
    lea     ecx, [rbx + 1]
    rep     movsb
    mov     rdx, r13
    jmp     .success
.existing:
    xor     edx, edx
.success:
    clc
    jmp     .done
.bad_name:
    lea     rax, [rel invalid_name]
    jmp     .error
.out_of_memory:
    lea     rax, [rel ramfs_no_free_pages]
.error:
    stc
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret

; rdi = reserved page, rsi = bytes, rdx = validated size, rcx = publication link.
; No allocation or cancellation after the caller chooses to publish.
ramfs_publish_write:
    mov     r8d, RAM_MOUNT
    lea     r9, [rdi + FILE_DATA]
    sub     rsp, 8
    call    jobs_invalidate_file
    add     rsp, 8
    mov     rax, rdi
    mov     r8, rcx
    add     rdi, FILE_DATA
    mov     rcx, rdx
    rep     movsb
    mov     [rax + FILE_SIZE], rdx
    test    r8, r8
    jz      .done
    mov     [r8], rax
    lea     rdi, [rax + FILE_NAME]
    sub     rsp, 8
    call    find_archived
    add     rsp, 8
    test    rax, rax
    jz      .done
    mov     byte [rax + INDEX_SHADOWED], 1
.done:
    ret

; Append to a published writable file. Keep the prefix that fits its page.
ramfs_append:
    lea     r8, [rdi - FILE_DATA]      ; Writable record behind the data pointer.
    mov     rax, [r8 + FILE_SIZE]
    add     rdi, rax
    mov     ecx, RAMFS_FILE_MAX
    sub     rcx, rax
    cmp     rcx, rdx
    cmova   rcx, rdx
    lea     rax, [rax + rcx]           ; Preserve the capacity comparison.
    rep     movsb
    mov     [r8 + FILE_SIZE], rax
    lea     rax, [rel file_too_long]
    jb      .full
    xor     eax, eax
.full:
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
    mov     rdi, rax
    call    page_free
    mov     [rbx], r13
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
file_too_long: db "Text is too long for a RAM file.", 10, 0
global ramfs_no_free_pages
ramfs_no_free_pages: db "No free pages for a RAM file.", 10, 0

section .bss
alignb 8
archive_error: resq 1
writable_head: resq 1
archive_index_head: resd 1
archive_index_tail_link: resd 1
archive_index_page: resd 1
archive_index_buckets: resd INDEX_BUCKETS
; Keep small archives usable even when the bootloader supplies no memory map.
archive_index_seed: resb PAGE_SIZE
archive_index_used: resd 1
archive_mounted: resb 1
