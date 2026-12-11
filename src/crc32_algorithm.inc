; rdi = data, rsi = length in bytes. Return the checksum in eax.
crc32_buffer:
    xor     edx, edx
; rdi = data, rsi = length, edx = checksum of preceding bytes.
crc32_update:
    mov     eax, edx
    not     eax
    lea     rdx, [rel crc32_table]
    ; Fold four bytes with tables for four reflected positions.
    cmp     rsi, 4
    jb      .tail
.chunk:
    xor     eax, [rdi]
    movzx   r8d, al
    movzx   ecx, ah
    shr     eax, 16
    movzx   r9d, al
    shr     eax, 8
    mov     eax, [rdx + rax * 4]
    xor     eax, [rdx + r9 * 4 + 1024]
    xor     eax, [rdx + rcx * 4 + 2048]
%ifdef CRC32_COMPACT_TABLE
    ; A table entry is linear in its index. Split the fourth byte into
    ; two nibble lookups to fit the embedded program in one code page.
    mov     r10d, r8d
    and     r8d, 0x0F
    shr     r10d, 4
    xor     eax, [rdx + r8 * 4 + 3072]
    xor     eax, [rdx + r10 * 4 + 3072 + 64]
%else
    xor     eax, [rdx + r8 * 4 + 3072]
%endif
    add     rdi, 4
    sub     rsi, 4
    cmp     rsi, 4
    jae     .chunk
.tail:
    test    rsi, rsi
    jz      .done
.next:
    movzx   ecx, byte [rdi]
    xor     cl, al
    shr     eax, 8
    xor     eax, [rdx + rcx * 4]
    inc     rdi
    dec     rsi
    jnz     .next
.done:
    not     eax
    ret

section .rodata
align 4
crc32_table:
%macro crc32_slice 3
    %assign index 0
    %rep %2
        %assign remainder (index << %3)
        %rep (8 * %1)
            %if remainder & 1
                %assign remainder (remainder >> 1) ^ 0xEDB88320
            %else
                %assign remainder remainder >> 1
            %endif
        %endrep
        dd remainder
        %assign index index + 1
    %endrep
%endmacro
crc32_slice 1, 256, 0
crc32_slice 2, 256, 0
crc32_slice 3, 256, 0
%ifdef CRC32_COMPACT_TABLE
    crc32_slice 4, 16, 0
    crc32_slice 4, 16, 4
%else
    crc32_slice 4, 256, 0
%endif
%unmacro crc32_slice 3

section .text
