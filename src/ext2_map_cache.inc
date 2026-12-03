; One indirect-pointer sector per tree level. Keys include the mount object;
; all ext2 writes invalidate overlapping entries before submitting I/O.
%define MAP_CACHE_LEVELS 3
section .text
; rdi = relative sector, ecx = level (0..2). Return rax = error or zero,
; rsi = private cached sector. Preserve all nonvolatile registers.
map_sector_read:
    cmp     ecx, MAP_CACHE_LEVELS
    jae     .invalid
    push    rbx
    push    r12
    push    r13
    mov     ebx, ecx
    mov     r12, rdi
    mov     r13d, ebx
    shl     r13d, 9
    lea     rax, [rel map_cache_bytes]
    add     r13, rax
    lea     rax, [rel map_cache_volume]
    cmp     [rax + rbx * 8], rbp
    jne     .read
    lea     rax, [rel map_cache_sector]
    cmp     [rax + rbx * 8], r12
    jne     .read
    xor     eax, eax
    jmp     .done
.read:
    lea     rax, [rel map_cache_volume]
    mov     qword [rax + rbx * 8], 0
    mov     rsi, r13
    call    read_sector
    test    rax, rax
    jnz     .done
    lea     rax, [rel map_cache_sector]
    mov     [rax + rbx * 8], r12
    lea     rax, [rel map_cache_volume]
    mov     [rax + rbx * 8], rbp
    xor     eax, eax
.done:
    mov     rsi, r13
    pop     r13
    pop     r12
    pop     rbx
    ret
.invalid:
    lea     rax, [rel corrupt_text]
    ret

map_cache_reset:
    mov     qword [rel map_cache_volume], 0
    mov     qword [rel map_cache_volume + 8], 0
    mov     qword [rel map_cache_volume + 16], 0
    ret

; rdi = relative starting sector, ecx = count, rbp = mount. Preserve registers.
map_cache_write:
    push    rax
    push    rdx
    push    rcx
    xor     eax, eax
.next:
    lea     rdx, [rel map_cache_volume]
    cmp     [rdx + rax * 8], rbp
    jne     .advance
    lea     rdx, [rel map_cache_sector]
    mov     rdx, [rdx + rax * 8]
    sub     rdx, rdi
    jc      .advance
    cmp     rdx, rcx
    jae     .advance
    lea     rdx, [rel map_cache_volume]
    mov     qword [rdx + rax * 8], 0
.advance:
    inc     eax
    cmp     eax, MAP_CACHE_LEVELS
    jb      .next
    pop     rcx
    pop     rdx
    pop     rax
    ret

section .bss
alignb 8
map_cache_volume: resq MAP_CACHE_LEVELS
map_cache_sector: resq MAP_CACHE_LEVELS
map_cache_bytes: resb MAP_CACHE_LEVELS * BLOCK_SIZE
section .text
