bits 64
default rel

%include "user_abi.inc"

%define WIDTH       72
%define HEIGHT      23                ; Leave two VGA rows for the exit status and prompt.
%define ITERATIONS  64
%define FRACTION    16
%define ONE         (1 << FRACTION)
%define X_START     (-(9 * ONE / 4))
%define X_STEP      ((3 * ONE + WIDTH / 2) / WIDTH)
%define Y_STEP      (3 * ONE / 32)
%define Y_START     (-(HEIGHT / 2) * Y_STEP)
%define ESCAPE      (4 * ONE * ONE)

    sub     rsp, WIDTH + 1
    mov     byte [rsp + WIDTH], 10
    mov     r14d, HEIGHT
    mov     r15, Y_START
    lea     r12, [rel shades]
.row:
    xor     ebx, ebx
    mov     r13, X_START
.pixel:
    mov     rdi, r13
    mov     rsi, r15
    call    pixel_shade
    mov     [rsp + rbx], al
    add     r13, X_STEP
    inc     ebx
    cmp     ebx, WIDTH
    jb      .pixel

    mov     rdi, rsp
    mov     esi, WIDTH + 1
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    mov     edi, 1
    cmp     rax, WIDTH + 1
    jne     .exit
    add     r15, Y_STEP
    dec     r14d
    jnz     .row
    xor     edi, edi
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

; rdi:rsi is c, r8:r9 is z, both in signed Q16 fixed point.
pixel_shade:
    xor     r8d, r8d
    xor     r9d, r9d
    xor     ecx, ecx
    mov     r11, ESCAPE
.iterate:
    mov     rax, r8
    imul    rax, rax
    mov     rdx, r9
    imul    rdx, rdx
    lea     r10, [rax + rdx]
    cmp     r10, r11
    ja      .escaped
    cmp     ecx, ITERATIONS
    je      .inside

    ; z = z² + c. The products have twice as many fractional bits.
    sub     rax, rdx
    sar     rax, FRACTION
    add     rax, rdi
    imul    r9, r8
    ; Round the imaginary product toward zero to preserve mirror symmetry.
    mov     r10, r9
    sar     r10, 63
    and     r10d, ONE / 2 - 1
    add     r9, r10
    sar     r9, FRACTION - 1
    add     r9, rsi
    mov     r8, rax
    inc     ecx
    jmp     .iterate
.escaped:
    shr     ecx, 1
    mov     eax, shade_count - 1
    cmp     ecx, eax
    cmova   ecx, eax
    mov     al, [r12 + rcx]
    ret
.inside:
    mov     al, '@'
    ret

shades: db " .:-=+*#%"
shade_count equ $ - shades
