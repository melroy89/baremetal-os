; rdi = data, rsi = length in bytes. Return the checksum in eax.
crc32_buffer:
    xor     edx, edx
; rdi = data, rsi = length, edx = checksum of preceding bytes.
crc32_update:
    mov     eax, edx
    not     eax
    lea     rdx, [rel crc32_table]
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
%assign byte_value 0
%rep 256
    %assign remainder byte_value
    %rep 8
        %if remainder & 1
            %assign remainder (remainder >> 1) ^ 0xEDB88320
        %else
            %assign remainder remainder >> 1
        %endif
    %endrep
    dd remainder
    %assign byte_value byte_value + 1
%endrep

section .text
