; Inject sector-level failures into a range, including partially written
; batches. Normal kernels still issue one real multi-sector request.
%macro fixture_range 1
global __wrap_%1_range
__wrap_%1_range:
    push    rbx
    push    r12
    push    r13
    mov     r12, rdi
    mov     r13, rsi
    mov     ebx, ecx
.next:
    mov     rdi, r12
    mov     rsi, r13
    call    __wrap_%1
    test    rax, rax
    jnz     .done
    inc     r12
    add     r13, 512
    dec     ebx
    jnz     .next
.done:
    pop     r13
    pop     r12
    pop     rbx
    ret
%endmacro
