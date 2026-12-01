; Decode exactly one scalar within [rsi,rdi). Return eax scalar, ecx bytes.
decode:
    movzx eax, byte [rsi]
    mov ecx, 1
    cmp al, 0x80
    jb .ok
    cmp al, 0xc2
    jb .bad
    mov ecx, 2
    cmp al, 0xe0
    jb .two
    inc ecx
    cmp al, 0xf0
    jb .three
    inc ecx
    cmp al, 0xf4
    ja .bad
    and eax, 7
    jmp .tail
.three:
    and eax, 15
    jmp .tail
.two:
    and eax, 31
.tail:
    lea rdx, [rsi+rcx]
    cmp rdx, rdi
    ja .bad
    mov edx, 1
.next:
    shl eax, 6
    movzx edi, byte [rsi+rdx]
    sub edi, 128
    cmp edi, 63
    ja .bad
    or eax, edi
    inc edx
    cmp edx, ecx
    jb .next
    cmp ecx, 2
    je .ok
    cmp eax, 0x800
    jb .bad
    lea edx, [rax-0xd800]
    cmp edx, 0x7ff
    jbe .bad
    cmp ecx, 4
    jne .ok
    cmp eax, 0x10000
    jb .bad
    cmp eax, 0x10ffff
    ja .bad
.ok:
    clc
    ret
.bad:
    stc
    ret

; Display width for a scalar (tabs are handled at their current column).
cell_width:
    cmp eax, 127
    jbe .one
    push rcx
    lea rdi, [rel zero_width]
    mov ecx, ZERO_COUNT
    call in_ranges
    jc .zero
    lea rdi, [rel double_width]
    mov ecx, DOUBLE_COUNT
    call in_ranges
    mov eax, 1
    adc eax, 0
    pop rcx
    ret
.zero:
    xor eax, eax
    pop rcx
    ret
.one:
    mov eax, 1
    ret
in_ranges:
    xor edx, edx
.next:
    cmp edx, ecx
    jae .miss
    lea r8d, [rdx+rcx]
    shr r8d, 1
    cmp eax, [rdi+r8*8]
    jb .lower
    cmp eax, [rdi+r8*8+4]
    jbe .hit
    lea edx, [r8+1]
    jmp .next
.lower:
    mov ecx, r8d
    jmp .next
.hit:
    stc
    ret
.miss:
    clc
    ret
%include "apps/edit/widths.inc"

; C0/C1, directional controls and Unicode line separators must not reach
; the terminal as document instructions. Render each as one visible cell.
display_control:
    cmp eax, 32
    jb .yes
    cmp eax, 127
    jb .no
    cmp eax, 160
    jb .yes
    cmp eax, 0x61c
    je .yes
    lea edx, [rax-0x200e]
    cmp edx, 1
    jbe .yes
    lea edx, [rax-0x2028]
    cmp edx, 6
    jbe .yes
    lea edx, [rax-0x2066]
    cmp edx, 3
    jbe .yes
.no:
    clc
    ret
.yes:
    stc
    ret
