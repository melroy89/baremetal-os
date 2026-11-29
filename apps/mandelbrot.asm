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
%define ESCAPE      (4 * ONE * ONE)
%define ZOOM_FRAMES 32
%define ZOOM_X      -49152              ; -0.75 + 0.10i in Q16.
%define ZOOM_Y      6554

struc view
    .x:     resq 1
    .y:     resq 1
    .dx:    resq 1
    .dy:    resq 1
    .frame: resb WIDTH * HEIGHT
    alignb 4
    .generation: resd 1
    .row:        resd 1
    .remaining:  resd 1
    .managed:    resd 1
endstruc

    jmp     short start
    dq      USER_SCHED_MARKER
start:
    xor     r15d, r15d
    cmp     edi, 1
    je      .init
    cmp     edi, 2
    jne     .usage
    mov     rdi, [rsi + 8]
    lea     rsi, [rel once_option]
.argument:
    lodsb
    cmp     al, [rdi]
    jne     .usage
    inc     rdi
    test    al, al
    jnz     .argument
    mov     r15d, 1
.init:
    sub     rsp, view_size
    mov     dword [rsp + view.managed], 0
    mov     r12, rsp                 ; Local copy of the view, also the fallback buffer.
    mov     r13d, 1
    mov     eax, USER_SYS_WORKERS_INIT
    int     USER_SYSCALL_VECTOR
    test    eax, eax
    jle     .reset_view
    mov     r13d, eax
    mov     r12, USER_WORK_PAGE
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      .reset_view
    mov     dword [rsp + view.managed], 1
    mov     ebp, r13d
    mov     r13d, 1
.spawn:
    cmp     r13d, ebp
    jae     .reset_view
    mov     edi, persistent_worker - $$
    mov     rsi, r12
    mov     eax, SCHED_SYS_SPAWN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jle     .reset_view
    inc     r13d
    jmp     .spawn
.reset_view:
    xor     r14d, r14d
    mov     qword [rsp + view.x], X_START + (WIDTH / 2) * X_STEP
    mov     qword [rsp + view.y], 0
    mov     qword [rsp + view.dx], X_STEP
    mov     qword [rsp + view.dy], Y_STEP
.frame:
    cmp     r12, rsp
    je      .render
    mov     rdi, r12
    mov     rsi, rsp
    mov     ecx, view.frame / 8
    rep     movsq
    cmp     dword [rsp + view.managed], 0
    jne     .scheduled
    cmp     r13d, 1
    je      .render
    mov     edi, worker_entry - $$
    mov     eax, USER_SYS_WORKERS_START
    int     USER_SYSCALL_VECTOR
    test    eax, eax
    jz      .render
    cmp     eax, -2
    je      .failed
.local:
    mov     r12, rsp
    mov     r13d, 1
.render:
    xor     edi, edi                  ; Lane zero runs on the boot CPU.
    mov     esi, r13d
    mov     rdx, r12
    call    render_lane
    cmp     r13d, 1
    je      .display
    mov     eax, USER_SYS_WORKERS_JOIN
    int     USER_SYSCALL_VECTOR
    cmp     eax, -2
    je      .local
    test    eax, eax
    jnz     .failed
    jmp     .display
.scheduled:
    mov     dword [r12 + view.row], 0
    mov     [r12 + view.remaining], r13d
    lock inc dword [r12 + view.generation]
    mov     edi, view.generation
    mov     eax, SCHED_SYS_WAKE
    int     USER_SYSCALL_VECTOR
    call    render_rows
.wait_frame:
    mov     esi, [r12 + view.remaining]
    test    esi, esi
    jz      .display
    mov     edi, view.remaining
    mov     eax, SCHED_SYS_WAIT
    int     USER_SYSCALL_VECTOR
    jmp     .wait_frame
.display:
    lea     rdi, [r12 + view.frame]
    test    r15d, r15d
    jnz     .print_once
    mov     esi, WIDTH
    mov     edx, HEIGHT
    mov     eax, USER_SYS_PRESENT_TEXT
    int     USER_SYSCALL_VECTOR
    test    eax, eax
    jnz     .failed
    inc     r14d
    cmp     r14d, ZOOM_FRAMES
    je      .reset_view
    mov     rax, ZOOM_X
    sub     rax, [rsp + view.x]
    sar     rax, 3
    add     [rsp + view.x], rax
    mov     rax, ZOOM_Y
    sub     rax, [rsp + view.y]
    sar     rax, 3
    add     [rsp + view.y], rax
    imul    rax, [rsp + view.dx], 15
    shr     rax, 4
    mov     [rsp + view.dx], rax
    imul    rax, [rsp + view.dy], 15
    shr     rax, 4
    mov     [rsp + view.dy], rax
    jmp     .frame
.print_once:
    mov     rbx, rdi
    mov     ebp, HEIGHT
.print_row:
    mov     rdi, rbx
    mov     esi, WIDTH
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     eax, WIDTH
    jne     .failed
    lea     rdi, [rel newline]
    mov     esi, 1
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     eax, 1
    jne     .failed
    add     rbx, WIDTH
    dec     ebp
    jnz     .print_row
    xor     edi, edi
    jmp     .exit
.usage:
    lea     rdi, [rel usage]
    mov     esi, usage_len
    mov     ebx, 2
    jmp     .error
.failed:
    lea     rdi, [rel failed]
    mov     esi, failed_len
    mov     ebx, 1
.error:
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    mov     edi, ebx
.exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

worker_entry:
    call    render_lane
    xor     edi, edi
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

persistent_worker:
    mov     r12, rdi
    xor     r13d, r13d
.wait:
    mov     esi, [r12 + view.generation]
    cmp     esi, r13d
    jne     .render
    mov     edi, view.generation
    mov     eax, SCHED_SYS_WAIT
    int     USER_SYSCALL_VECTOR
    jmp     .wait
.render:
    mov     r13d, esi
    call    render_rows
    jmp     .wait

; The main thread and its workers claim independent rows from the shared view.
render_rows:
.claim:
    mov     edi, 1
    lock xadd [r12 + view.row], edi
    cmp     edi, HEIGHT
    jae     .complete
    mov     esi, HEIGHT
    mov     rdx, r12
    call    render_lane
    jmp     .claim
.complete:
    lock dec dword [r12 + view.remaining]
    jnz     .done
    mov     edi, view.remaining
    mov     eax, SCHED_SYS_WAKE
    int     USER_SYSCALL_VECTOR
.done:
    ret

; edi = lane index, esi = lane count, rdx = view and packed frame.
render_lane:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rdx
    mov     r13d, esi
    mov     r14d, edi
    imul    r15, [r12 + view.dx], WIDTH / 2
    neg     r15
    add     r15, [r12 + view.x]
.row:
    mov     eax, r14d
    sub     eax, HEIGHT / 2
    cdqe
    imul    rax, [r12 + view.dy]
    add     rax, [r12 + view.y]
    mov     rsi, rax
    mov     rdi, r15
    imul    ebx, r14d, WIDTH
    lea     rbx, [r12 + rbx + view.frame]
    mov     ebp, WIDTH
.column:
    call    pixel_shade
    mov     [rbx], al
    inc     rbx
    add     rdi, [r12 + view.dx]
    dec     ebp
    jnz     .column
    add     r14d, r13d
    cmp     r14d, HEIGHT
    jb      .row
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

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
    lea     rdx, [rel shades]
    mov     al, [rdx + rcx]
    ret
.inside:
    mov     al, '@'
    ret

shades: db " .:-=+*#%"
shade_count equ $ - shades
newline:     db 10
once_option: db "--once", 0
usage:       db "Usage: mandelbrot [--once]", 10
usage_len   equ $ - usage
failed:      db "Mandelbrot could not complete a frame.", 10
failed_len  equ $ - failed
