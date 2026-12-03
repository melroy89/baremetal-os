; Functional cache checks, including cross-mount keys and failed-write invalidation.
bits 64
default rel
%define BLOCK_SIZE 512
global _start
%macro load 3
    mov     ecx, %1
    mov     edi, %2
    call    map_sector_read
    test    rax, rax
    jnz     fail
    cmp     qword [rsi], %2
    jne     fail
    cmp     dword [rel reads], %3
    jne     fail
%endmacro
section .text
_start:
    mov     ebp, 0x1111
    load 0,10,1
    load 1,20,2
    load 2,30,3
    load 0,10,3
    load 1,20,3
    mov     ebp, 0x2222
    load 0,10,4
    mov     ebp, 0x1111
    load 0,10,5
    mov     edi, 9
    mov     ecx, 1
    call    map_cache_write           ; Exclusive end: sector 10 stays cached.
    load 0,10,5
    mov     ebp, 0x2222
    mov     edi, 10
    mov     ecx, 1
    call    map_cache_write           ; Another mount cannot invalidate this key.
    mov     ebp, 0x1111
    load 0,10,5
    mov     edi, 9
    mov     ecx, 2
    mov     eax, 1234
    call    map_cache_write
    cmp     eax, 1234
    jne     fail
    cmp     ecx, 2
    jne     fail
    cmp     edi, 9
    jne     fail
    load 0,10,6
    load 1,10,7
    load 2,10,8
    mov     edi, 10
    mov     ecx, 8
    call    map_cache_write           ; A partial/failed range invalidates every overlap.
    load 0,10,9
    load 1,10,10
    load 2,10,11
    mov     byte [rel fail_read], 1
    mov     edi, 99
    xor     ecx, ecx
    call    map_sector_read
    test    rax, rax
    jz      fail
    mov     byte [rel fail_read], 0
    load 0,99,13                    ; A failed fill must never become a hit.
    call    map_cache_reset
    load 0,99,14
    mov     ecx, 3
    call    map_sector_read
    test    rax, rax
    jz      fail
    cmp     dword [rel reads], 14
    jne     fail
    xor     edi, edi
    jmp     exit
read_sector:
    inc     dword [rel reads]
    cmp     byte [rel fail_read], 0
    jne     .error
    mov     [rsi], rdi
    add     rsi, 8                    ; The helper must return its buffer's start.
    mov     edi, 0xdead
    xor     eax, eax
    ret
.error:
    lea     rax, [rel corrupt_text]
    ret
fail:
    mov     edi, 1
exit:
    mov     eax, 60
    syscall
%include "ext2_map_cache.inc"
section .rodata
corrupt_text: db 'test error',0
section .bss
reads: resd 1
fail_read: resb 1
