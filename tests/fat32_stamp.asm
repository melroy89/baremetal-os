; The first three FAT mutations receive leap-day noon plus 57 seconds.
; Samples four through six fail. Sample seven witnesses the next open.
bits 64
default rel
global __wrap_rtc_read_calendar
section .text
__wrap_rtc_read_calendar:
    inc     byte [samples]
    cmp     byte [samples], 7
    je      .valid
    cmp     byte [samples], 3
    ja      .invalid
.valid:
    mov     word [rdi], 2040
    mov     byte [rdi + 2], 2
    mov     byte [rdi + 3], 29
    mov     byte [rdi + 4], 12
    mov     byte [rdi + 5], 34
    mov     byte [rdi + 6], 57
    clc
    ret
.invalid:
    stc
    ret
section .bss
samples: resb 1
