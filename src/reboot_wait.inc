%ifndef REBOOT_POLL_LIMIT
%define REBOOT_POLL_LIMIT 50000000
%endif

%ifnmacro reboot_read_tsc 0
%macro reboot_read_tsc 0
    lfence
    rdtsc
    shl     rdx, 32
    or      rax, rdx
%endmacro
%endif

; rdi = trusted TSC Hz, or zero. A reset that takes effect never returns here.
reboot_wait:
    mov     r8d, REBOOT_POLL_LIMIT
    test    rdi, rdi
    jz      .fallback
    lea     rax, [rdi + 9]              ; Round up to a tenth of a second.
    xor     edx, edx
    mov     ecx, 10
    div     rcx
    mov     r9, rax
    reboot_read_tsc
    mov     r10, rax
    mov     r11, rax
.wait:
    pause
    reboot_read_tsc
    cmp     rax, r11
    jb      .fallback
    mov     r11, rax
    sub     rax, r10
    cmp     rax, r9
    jae     .done
    dec     r8d
    jnz     .wait
.done:
    ret
.fallback:
    pause
    dec     r8d
    jnz     .fallback
    ret
