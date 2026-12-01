bits 64
default rel
%include "user_abi.inc"

%define CHUNK_BYTES 251
%define CHUNKS 67
%define STREAM_BYTES (CHUNKS * CHUNK_BYTES)

    cmp     edi, 2
    jne     failure
    mov     rax, [rsi + 8]
    sub     rsp, USER_READ_MAX
    cmp     byte [rax], 's'
    je      send
    cmp     byte [rax], 'r'
    je      receive
    cmp     byte [rax], 'b'
    je      broken
    cmp     byte [rax], 'e'
    je      early
    cmp     byte [rax], 'i'
    je      spin
    cmp     byte [rax], 'g'
    je      background_reads
    cmp     byte [rax], 'f'
    je      fault
    cmp     byte [rax], 'w'
    jne     failure

    ; A visible marker lets the host cancel after either peer has parked.
    mov     r14b, [rax + 1]
    call    delay
    lea     rdi, [rel waiting]
    mov     esi, waiting_end - waiting
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     r14b, 'r'
    jne     spin
    mov     rdi, rsp
    mov     esi, USER_READ_MAX
    mov     eax, USER_SYS_READ_STDIN
    int     USER_SYSCALL_VECTOR
    jmp     failure

spin:
    pause
    jmp     spin
fault:
    cmp     byte [rax + 5], '-'
    jne     .trap
    lea     rdi, [rel waiting]
    mov     esi, waiting_end - waiting
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
.trap:
    ud2

send:
    cmp     byte [rax + 4], '-'
    jne     .validate
    call    delay
.validate:
    xor     edi, edi
    xor     esi, esi
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     failure
    mov     esi, 1                    ; Invalid pointer must not queue data.
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     failure
    mov     r15d, CHUNKS
    mov     ebx, 0x12345678
.chunk:
    mov     ecx, CHUNK_BYTES
    mov     rdi, rsp
.fill:
    call    next_byte
    stosb
    dec     ecx
    jnz     .fill
    mov     rdi, rsp
    mov     esi, CHUNK_BYTES
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, CHUNK_BYTES
    jne     failure
    dec     r15d
    jnz     .chunk
    jmp     success

receive:
    cmp     byte [rax + 7], '-'
    jne     .validate
    call    delay
.validate:
    xor     edi, edi
    xor     esi, esi
    mov     eax, USER_SYS_READ_STDIN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     failure
    mov     esi, 1                    ; Invalid pointer must not consume data.
    mov     eax, USER_SYS_READ_STDIN
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     failure
    mov     rdi, rsp
    mov     esi, USER_READ_MAX + 1
    mov     eax, USER_SYS_READ_STDIN
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    jne     failure
    mov     r15d, STREAM_BYTES
    mov     ebx, 0x12345678
.read:
    mov     rdi, rsp
    mov     esi, USER_READ_MAX
    mov     eax, USER_SYS_READ_STDIN
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    js      failure
    jz      .eof
    sub     r15, rax
    jc      failure
    mov     ecx, eax
    mov     rdi, rsp
.compare:
    call    next_byte
    scasb
    jne     failure
    dec     ecx
    jnz     .compare
    jmp     .read
.eof:
    test    r15, r15
    jnz     failure
    lea     rdi, [rel verified]
    mov     esi, verified_end - verified
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    jmp     success

broken:
    xor     r14d, r14d
.write:
    mov     rdi, rsp
    mov     esi, USER_READ_MAX
    mov     eax, USER_SYS_WRITE
    int     USER_SYSCALL_VECTOR
    cmp     rax, -1
    je      .closed
    cmp     rax, USER_READ_MAX
    jne     failure
    inc     r14d
    jmp     .write
.closed:
    cmp     r14d, 4096 / USER_READ_MAX
    jne     failure
    jmp     success

early:
    call    delay
    jmp     success

background_reads:
    lea     rdi, [rel sample_path]
    mov     esi, sample_path_end - sample_path
    xor     edx, edx
    mov     eax, USER_SYS_OPEN_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, USER_FILE_HANDLE
    jne     failure
    mov     r15d, 30
.next:
    call    delay
    mov     edi, USER_FILE_HANDLE
    mov     rsi, rsp
    mov     edx, 1
    mov     eax, USER_SYS_READ
    int     USER_SYSCALL_VECTOR
    cmp     rax, 1
    jne     failure
    dec     r15d
    jnz     .next
    mov     edi, USER_FILE_HANDLE
    mov     eax, USER_SYS_CLOSE
    int     USER_SYSCALL_VECTOR
    test    rax, rax
    jnz     failure
    jmp     success

delay:
    mov     eax, SCHED_SYS_TIME
    int     USER_SYSCALL_VECTOR
    lea     rdi, [rax + 50000000]
    mov     eax, SCHED_SYS_SLEEP
    int     USER_SYSCALL_VECTOR
    ret

next_byte:
    mov     eax, ebx
    shl     eax, 13
    xor     ebx, eax
    mov     eax, ebx
    shr     eax, 17
    xor     ebx, eax
    mov     eax, ebx
    shl     eax, 5
    xor     ebx, eax
    mov     eax, ebx
    ret

success:
    xor     edi, edi
    jmp     exit
failure:
    mov     edi, 1
exit:
    mov     eax, USER_SYS_EXIT
    int     USER_SYSCALL_VECTOR

verified: db "Pipe bytes verified.", 10
verified_end:
waiting: db "Pipe cancellation fixture ready.", 10
waiting_end:

sample_path: db "/ram/sample"
sample_path_end:
