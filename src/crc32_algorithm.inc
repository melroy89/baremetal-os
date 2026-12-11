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
    xor     eax, [rdx + r8 * 4 + 3072]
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
%assign slice 1
%rep 4
    %assign byte_value 0
    %rep 256
        %assign remainder byte_value
        %rep (8 * slice)
            %if remainder & 1
                %assign remainder (remainder >> 1) ^ 0xEDB88320
            %else
                %assign remainder remainder >> 1
            %endif
        %endrep
        dd remainder
        %assign byte_value byte_value + 1
    %endrep
    %assign slice slice + 1
%endrep

section .text
