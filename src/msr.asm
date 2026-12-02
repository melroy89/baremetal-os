; Fault-contained MSR access. Recovery is restricted to these exact instructions
; in ring 0; unrelated #GPs retain the normal exception path. No shared probe flag.
bits 64
default rel
global msr_read_safe, msr_write_safe, msr_read_instruction, msr_write_instruction
section .text
; ecx = MSR. Return rax = value and CF=0, or rax=0 and CF=1.
msr_read_safe:
    clc
msr_read_instruction:
    rdmsr
    jc      .failed
    shl     rdx, 32
    or      rax, rdx
    clc
    ret
.failed:
    xor     eax, eax
    stc
    ret
; ecx = MSR, rdi = value. Return CF on failure.
msr_write_safe:
    mov     rax, rdi
    mov     rdx, rdi
    shr     rdx, 32
    clc
msr_write_instruction:
    wrmsr
    ret
