; Native fixture for the production snapshot, decoder and epoch wrapper.
bits 64
default rel
global _start, rtc_test_cmos, timer_ns
extern rtc_century, rtc_legacy_probe, rtc_absent, rtc_read_calendar, rtc_unix_seconds
section .text
rtc_test_cmos:
    movzx   eax, al
    push    rdx
    lea     rdx, [rel bank]
    cmp     byte [unstable], 0
    je      .read
    cmp     al, 2
    jne     .read
    xor     byte [rdx + 2], 1       ; successive snapshots disagree
.read:
    mov     al, [rdx + rax]
    pop     rdx
    ret
timer_ns:
    add     qword [ticks], 1000000
    mov     rax, [ticks]
    ret
%macro sample 2
    lea     rdi, [calendar]
    call    rtc_read_calendar
    jc      fail
    cmp     word [calendar], %1
    jne     fail
    cmp     byte [calendar + 4], %2
    jne     fail
%endmacro
_start:
    sample 2000, 0                 ; leap day, BCD midnight
    mov     byte [bank+4], 0x92
    sample 2000, 12
    mov     byte [bank+0x32], 0x21
    call    rtc_read_calendar
    jnc     fail                   ; 2100-02-29
    mov     byte [bank+7], 0x28
    sample 2100, 12
    mov     byte [bank+11], 6      ; binary, 24-hour
    mov     byte [bank+0x32], 20
    mov     byte [bank+9], 38
    mov     byte [bank+8], 1
    mov     byte [bank+7], 19
    mov     byte [bank+4], 3
    mov     byte [bank+2], 14
    mov     byte [bank], 7
    call    rtc_unix_seconds
    jc      fail
    cmp     eax, 0x7fffffff
    jne     fail
    inc     byte [bank]
    call    rtc_unix_seconds
    jnc     fail
    mov     byte [bank+0x32], 19
    mov     byte [bank+9], 80
    mov     byte [bank+7], 1
    sample 1980, 3
    mov     byte [bank+0x32], 21
    mov     byte [bank+9], 7
    mov     byte [bank+8], 12
    mov     byte [bank+7], 31
    sample 2107, 3
    mov     byte [unstable], 1
    call    rtc_read_calendar
    jnc     fail
    mov     byte [unstable], 0
    mov     byte [bank+0x32], 0xff ; unimplemented legacy century
    mov     byte [bank+9], 84
    sample 1984, 3
    mov     byte [bank+0x32], 0
    sample 1984, 3
    mov     byte [rtc_legacy_probe], 0
    call    rtc_read_calendar      ; advertised but unreadable century
    jnc     fail
    mov     byte [rtc_century], 0
    mov     byte [bank+9], 69
    sample 2069, 3
    inc     byte [bank+9]
    sample 1970, 3
    mov     byte [bank+10], 0x80   ; continuous update in progress
    call    rtc_read_calendar
    jnc     fail
    mov     byte [bank+10], 0
    mov     byte [rtc_absent], 1
    call    rtc_read_calendar
    jnc     fail
    xor     edi, edi
    jmp     exit
fail:
    mov     edi, 1
exit:
    mov     eax, 60
    syscall
section .data
bank: db 0,0,0,0,0x12,0,0,0x29,2,0,0,0,0,0x80
    times 0x32-($-bank) db 0
    db 0x20
section .bss
ticks: resq 1
unstable: resb 1
calendar: resb 8
