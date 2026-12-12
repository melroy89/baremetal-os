; Multiboot 1 bootstrap, x86-64 long-mode transition, and CPU exception handlers.

%include "os_constants.inc"
%include "kernel_config.inc"
%include "user_abi.inc"
%include "scheduler.inc"
%include "uefi_handoff.inc"

extern _bss_start
extern _bss_end
extern kernel_main
extern console_putc
extern console_write_cstr
extern console_input_irq, acpi_power_irq
extern net_timer_irq, pci_irq10, pci_irq11
extern smp_ping_irq
extern smp_ping_drain_irq
extern smp_crc_irq
extern write_hex64_raw
extern user_syscall, user_fault, user_worker_irq, user_ap_irq_return
extern scheduler_syscall, scheduler_fault
extern scheduler_pit_irq, scheduler_lapic_irq, scheduler_wake_irq
extern scheduler_spurious_irq, scheduler_console_irq
extern msr_read_instruction, msr_write_instruction, cpu_pm_irq
extern jobs_roots, jobs_roots_end
%ifdef SCHEDULER_FIXTURE
extern scheduler_fixture_main
%endif

global _start
global gdt64_ptr
global idt64_ptr
global pml4_table
global g_mb_magic
global g_mb_info, g_uefi_rsdp, g_boot_native_uefi
global g_boot_tsc
global bsp_tss
global pci_irq_return, device_irq_return

; ============================================================================
; Multiboot 1 Header (must reside in first 8192 bytes of ELF file)
; ============================================================================
section .multiboot align=4
    dd MB_HEADER_MAGIC
%if CONFIG_FRAMEBUFFER_CONSOLE
    dd MB_HEADER_FLAGS | 4
    dd MB_HEADER_CHECKSUM - 4
    times 5 dd 0                        ; ELF provides the load addresses.
    dd 1, 0, 0, 0                      ; Prefer EGA text. EFI can supply GOP.
%else
    dd MB_HEADER_FLAGS
    dd MB_HEADER_CHECKSUM
%endif

; A separate entry descriptor lets the EFI loader validate its destination.
align 8
    dq UEFI_KHDR_MAGIC, uefi_entry64
    dd UEFI_HANDOFF_VERSION, 0

; ============================================================================
; 32-bit Protected Mode Bootstrap
; ============================================================================
section .text.boot
bits 32
default abs

_start:
    cli
    cld

    ; Preserve Multiboot magic (eax) and info ptr (ebx) across .bss zeroing
    mov     esi, eax
    mov     ebp, ebx

    ; Explicitly zero .bss so every Multiboot loader (QEMU, GRUB BIOS/UEFI) starts clean
    mov     edi, _bss_start
    mov     ecx, _bss_end
    sub     ecx, edi
    shr     ecx, 2
    xor     eax, eax
    rep     stosd

    ; Set up temporary 32-bit stack at top of BSP stack
    mov     esp, bsp_stack_top

    ; Save Multiboot 1 magic and info pointer
    mov     [g_mb_magic], esi
    mov     [g_mb_info], ebp

    ; Capture earliest possible RDTSC right at boot entry
    rdtsc
    mov     [g_boot_tsc], eax
    mov     [g_boot_tsc + 4], edx

    ; PML4[0] -> pdpt_table | Present | Writable (0x03)
    mov     eax, pdpt_table
    or      eax, 0x03
    mov     [pml4_table], eax

    ; PDPT[0..15] -> sixteen page directories, covering 16 GiB.
    mov     eax, pd_tables
    or      eax, 0x03
    xor     ecx, ecx
.pdpt:
    mov     [pdpt_table + ecx * 8], eax
    add     eax, 4096
    inc     ecx
    cmp     ecx, 16
    jb      .pdpt

    ; Fill 16 * 512 entries. Only the legacy top-of-4-GiB MMIO hole is UC.
    ; Entries 0..2031 (0x00000000..0xFDFFFFFF): flags 0x83 (P | RW | PS)
    ; Entries 2032..2047 (0xFE000000..0xFFFFFFFF): flags 0x9B (P | RW | PWT | PCD | PS)
    ;   -> Strong Uncacheable (UC) for Local APIC (0xFEE00000) & IOAPIC MMIO!
    mov     edi, pd_tables
    xor     ebx, ebx                    ; physical address = 0
    xor     ecx, ecx                    ; entry index = 0..2047
.fill_pd:
    mov     eax, ebx
    cmp     ecx, HIGH_MMIO_BASE >> 21
    jb      .ram_flags
    cmp     ecx, LOW_PHYS_END >> 21
    jb      .mmio_flags
.ram_flags:
    or      eax, 0x83
    jmp     .store_pde
.mmio_flags:
    or      eax, 0x9B
.store_pde:
    mov     [edi], eax
    mov     edx, ecx
    shr     edx, 11
    mov     [edi + 4], edx             ; physical address bits 32..33
    add     edi, 8
    add     ebx, 0x00200000             ; +2 MiB
    inc     ecx
    cmp     ecx, 8192
    jb      .fill_pd

    ; Load CR3 with PML4 physical address
    mov     eax, pml4_table
    mov     cr3, eax

    ; Enable PAE (CR4.PAE = bit 5)
    mov     eax, cr4
    or      eax, (1 << 5)
    mov     cr4, eax

    ; Enable Long Mode in IA32_EFER MSR (0xC0000080, bit 8 = LME)
    mov     ecx, 0xC0000080
    rdmsr
    or      eax, (1 << 8)
    wrmsr

    ; Enable Paging (CR0.PG = bit 31, CR0.PE = bit 0)
    mov     eax, cr0
    or      eax, 0x80000001
    mov     cr0, eax

    ; Load 64-bit GDT and far jump into 64-bit Long Mode
    lgdt    [gdt64_ptr]
    jmp     0x08:long_mode_start

; ============================================================================
; 64-bit Long Mode Entry
; ============================================================================
section .text
bits 64
default rel

; RDI points to a persistent handoff below 4 GiB. Firmware has already exited.
uefi_entry64:
    cli
    cld
    mov     r12, rdi
    mov     eax, -HO_SIZEOF
    cmp     r12, rax
    ja      .bad
    mov     rax, HANDOFF_MAGIC
    cmp     [r12 + HO_MAGIC], rax
    jne     .bad
    cmp     dword [r12 + HO_VERSION], UEFI_HANDOFF_VERSION
    jne     .bad
    cmp     dword [r12 + HO_STRUCT_SIZE], HO_SIZEOF
    jne     .bad
    mov     rax, cr4
    test    eax, 1 << 12                ; Five-level firmware paging is unsupported.
    jnz     .bad
    lea     rdi, [rel _bss_start]
    lea     rcx, [rel _bss_end]
    sub     rcx, rdi
    shr     rcx, 3
    xor     eax, eax
    rep     stosq
    lea     rsp, [rel bsp_stack_top]
    mov     dword [rel g_mb_magic], MB_BOOTLOADER_MAGIC
    mov     rax, [r12 + HO_MBI_PTR]
    mov     [rel g_mb_info], eax
    mov     rax, [r12 + HO_RSDP]
    mov     [rel g_uefi_rsdp], rax
    mov     byte [rel g_boot_native_uefi], 1
    rdtsc
    mov     [rel g_boot_tsc], eax
    mov     [rel g_boot_tsc + 4], edx
    lea     rax, [rel pdpt_table + 3]
    mov     [rel pml4_table], rax
    lea     rdi, [rel pdpt_table]
    lea     rax, [rel pd_tables + 3]
    mov     ecx, 16
.pdpt:
    stosq
    add     rax, PAGE_SIZE
    loop    .pdpt
    lea     rdi, [rel pd_tables]
    xor     ecx, ecx
.pd:
    mov     rax, rcx
    shl     rax, 21
    or      rax, 0x83
    cmp     ecx, HIGH_MMIO_BASE >> 21
    jb      .store
    cmp     ecx, LOW_PHYS_END >> 21
    jae     .store
    or      al, 0x18
.store:
    stosq
    inc     ecx
    cmp     ecx, PHYS_MAP_END >> 21
    jb      .pd
    lgdt    [rel gdt64_ptr]
    ; Reload CS as well as the data selectors after leaving firmware's GDT.
    push    qword 0x08
    lea     rax, [rel .own_gdt]
    push    rax
    retfq
.own_gdt:
    mov     rax, cr4
    btr     rax, 17                     ; No firmware PCID context survives.
    btr     rax, 7                      ; Flush firmware global translations.
    mov     cr4, rax
    lea     rax, [rel pml4_table]
    mov     cr3, rax
    jmp     long_mode_start
.bad:
    cli
    hlt
    jmp     .bad

long_mode_start:
    mov     ax, 0x10
    mov     ds, ax
    mov     es, ax
    mov     ss, ax
    mov     fs, ax
    mov     gs, ax

    lea     rsp, [rel bsp_stack_top]
    and     rsp, -16

    ; Clean RFLAGS (IF=0, DF=0)
    push    0
    popfq

    ; Install CPU exception and legacy input interrupt handlers.
    call    idt_setup_and_load
    call    tss_setup

    ; Enter the kernel with interrupts masked.
%ifdef SCHEDULER_FIXTURE
    call    scheduler_fixture_main
%else
    call    kernel_main
%endif

.halt_forever:
    cli
    hlt
    jmp     .halt_forever

; ----------------------------------------------------------------------------
; CPU exceptions, master PIC interrupts, and local APIC interrupts
; ----------------------------------------------------------------------------
idt_setup_and_load:
    lea     rdi, [rel idt64]
    lea     rsi, [rel isr_stub_table]
    xor     ecx, ecx
.fill:
    cmp     ecx, IDT_ENTRIES
    jae     .load
    mov     rax, [rsi + rcx*8]          ; handler address
    test    rax, rax
    jz      .next                     ; Unused gates stay zero in BSS.
    mov     [rdi + 0], ax               ; offset 15..0
    mov     word [rdi + 2], 0x08        ; 64-bit code selector
    mov     byte [rdi + 4], 0           ; IST = 0
    mov     byte [rdi + 5], 0x8E        ; Present | DPL=0 | Interrupt Gate
    shr     rax, 16
    mov     [rdi + 6], ax               ; offset 31..16
    shr     rax, 16
    mov     [rdi + 8], eax              ; offset 63..32
    mov     dword [rdi + 12], 0         ; reserved
.next:
    add     rdi, 16
    inc     ecx
    jmp     .fill
.load:
    mov     byte [rel idt64 + USER_SYSCALL_VECTOR * 16 + 5], 0xEE ; DPL=3 interrupt gate
%ifdef SCHEDULER_FIXTURE
    ; Let the fixture enter each PIC return path with an invalid user RSP.
    mov     byte [rel idt64 + (PIC_MASTER_VECTOR + 1) * 16 + 5], 0xEE
    mov     byte [rel idt64 + (PIC_SLAVE_VECTOR + 1) * 16 + 5], 0xEE
    mov     byte [rel idt64 + (PIC_SLAVE_VECTOR + 7) * 16 + 5], 0xEE
%endif
    lidt    [rel idt64_ptr]
    ret

tss_setup:
    lea     rax, [rel bsp_tss]
    mov     [rel gdt_tss + 2], ax
    shr     rax, 16
    mov     [rel gdt_tss + 4], al
    mov     [rel gdt_tss + 7], ah
    shr     rax, 16
    mov     [rel gdt_tss + 8], eax
    mov     word [rel bsp_tss + TSS_IO_MAP], TSS_SIZE ; No user I/O permissions.
    mov     ax, BSP_TSS_SELECTOR
    ltr     ax
    ret

; A withdrawn slave request can still leave the master's cascade in service.
pic_irq15:
    push    rax
    mov     al, PIC_READ_ISR
    out     PIC_SLAVE_CMD, al
    in      al, PIC_SLAVE_CMD
    test    al, 1 << 7
    jz      .cascade
    mov     al, PIC_SPECIFIC_EOI | 7
    out     PIC_SLAVE_CMD, al
.cascade:
    mov     al, PIC_SPECIFIC_EOI | 2
    out     PIC_MASTER_CMD, al
    pop     rax
    jmp     device_irq_return

%ifndef SCHEDULER_FIXTURE
syscall_gate:
    SCHED_JUMP_MANAGED scheduler_syscall
    jmp     user_syscall

pit_gate:
    SCHED_JUMP_MANAGED scheduler_pit_irq
    jmp     net_timer_irq

console_irq_gate:
    SCHED_JUMP_MANAGED scheduler_console_irq
    jmp     console_input_irq
%endif

pci_irq_return:
device_irq_return:
%ifdef SCHEDULER_FIXTURE
    jmp     scheduler_spurious_irq
%else
    SCHED_JUMP_MANAGED scheduler_spurious_irq
    iretq
%endif

; A spurious local APIC interrupt does not require an EOI.
apic_spurious_irq:
%ifdef SCHEDULER_FIXTURE
    jmp     scheduler_spurious_irq
%else
    SCHED_JUMP_MANAGED scheduler_spurious_irq
    jmp     user_ap_irq_return
%endif

; Common CPU exception reporter (prints vector + RIP + error code to COM1 & halts)
isr_common:
    ; Stack: [rsp] = vec, [rsp+8] = err, [rsp+16] = rip, [rsp+24] = cs, [rsp+32] = rflags
    cld
    test    byte [rsp + 24], 3
    jz      .panic
    cmp     dword [rsp], 2              ; NMI
    je      .panic
    cmp     dword [rsp], 8              ; Double fault
    je      .panic
    cmp     dword [rsp], 18             ; Machine check
%ifdef SCHEDULER_FIXTURE
    jne     scheduler_fault
%else
    je      .panic
    SCHED_JUMP_MANAGED scheduler_fault
    mov     edi, [rsp]
    jmp     user_fault
%endif
.panic:
    mov     r12, [rsp + 0]              ; vec
    mov     r13, [rsp + 8]              ; err
    mov     r14, [rsp + 16]             ; rip
    and     rsp, -16
    lea     rdi, [rel msg_exc_hdr]
    call    console_write_cstr
    mov     rdi, r12
    call    write_hex64_raw
    lea     rdi, [rel msg_exc_rip]
    call    console_write_cstr
    mov     rdi, r14
    call    write_hex64_raw
    lea     rdi, [rel msg_exc_err]
    call    console_write_cstr
    mov     rdi, r13
    call    write_hex64_raw
    lea     rdi, [rel msg_exc_cr2]
    call    console_write_cstr
    mov     rdi, cr2
    call    write_hex64_raw
    mov     edi, 10
    call    console_putc
.hang:
    cli
    hlt
    jmp     .hang

%macro ISR_NOERR 1
isr_stub_%1:
    push    qword 0
    push    qword %1
    jmp     isr_common
%endmacro

%macro ISR_ERR 1
isr_stub_%1:
    push    qword %1
    jmp     isr_common
%endmacro

ISR_NOERR 0
ISR_NOERR 1
ISR_NOERR 2
ISR_NOERR 3
ISR_NOERR 4
ISR_NOERR 5
ISR_NOERR 6
ISR_NOERR 7
ISR_ERR   8
ISR_NOERR 9
ISR_ERR   10
ISR_ERR   11
ISR_ERR   12
isr_stub_13:
    ; Hardware frame: error, RIP, CS, RFLAGS. Check CPL and exact fault RIP.
    test    byte [rsp + 16], 3
    jnz     .normal
    push    rax
    lea     rax, [rel msr_read_instruction]
    cmp     [rsp + 16], rax
    je      .recover
    lea     rax, [rel msr_write_instruction]
    cmp     [rsp + 16], rax
    jne     .restore
.recover:
    pop     rax
    add     qword [rsp + 8], 2
    or      qword [rsp + 24], 1       ; Return failure in CF.
    add     rsp, 8
    iretq
.restore:
    pop     rax
.normal:
    push    qword 13
    jmp     isr_common
ISR_ERR   14
ISR_NOERR 15
ISR_NOERR 16
ISR_ERR   17
ISR_NOERR 18
ISR_NOERR 19
ISR_NOERR 20
ISR_ERR   21
ISR_NOERR 22
ISR_NOERR 23
ISR_NOERR 24
ISR_NOERR 25
ISR_NOERR 26
ISR_NOERR 27
ISR_NOERR 28
ISR_ERR   29
ISR_ERR   30
ISR_NOERR 31

; ============================================================================
; The CPU updates the GDT when loading the task register.
; ============================================================================
section .data
align 16
gdt64:
    dq 0x0000000000000000               ; 0x00: Null descriptor
    dq 0x00AF9A000000FFFF               ; 0x08: 64-bit Code (L=1, P=1, DPL=0, RX)
    dq 0x00CF92000000FFFF               ; 0x10: 64-bit Data (P=1, DPL=0, RW)
    dq 0x00AFFA000000FFFF               ; 0x18: 64-bit user code
    dq 0x00CFF2000000FFFF               ; 0x20: User data
gdt_tss:
    dw TSS_SIZE - 1, 0
    db 0, 0x89, 0, 0                    ; Present, available 64-bit TSS
    dq 0
gdt64_end:

section .rodata
align 8
gdt64_ptr:
    dw gdt64_end - gdt64 - 1
    dq gdt64

align 8
idt64_ptr:
    dw IDT_ENTRIES * 16 - 1
    dq idt64

align 8
isr_stub_table:
%assign i 0
%rep 32
    dq isr_stub_%+i
%assign i i+1
%endrep
%ifdef SCHEDULER_FIXTURE
    dq scheduler_pit_irq
%else
    dq pit_gate
%endif
%rep 7
%ifdef SCHEDULER_FIXTURE
    dq scheduler_console_irq
%else
    dq console_irq_gate
%endif
%endrep
    dq 0, acpi_power_irq, pci_irq10, pci_irq11
    times PIC_SLAVE_VECTOR + 7 - ($ - isr_stub_table) / 8 dq 0
    dq pic_irq15
    times APIC_DRAIN_VECTOR - ($ - isr_stub_table) / 8 dq 0
    dq smp_ping_drain_irq
    times APIC_PING_VECTOR - ($ - isr_stub_table) / 8 dq 0
    dq smp_ping_irq
    times APIC_CRC_VECTOR - ($ - isr_stub_table) / 8 dq 0
    dq smp_crc_irq
    times APIC_USER_VECTOR - ($ - isr_stub_table) / 8 dq 0
    dq user_worker_irq
    times APIC_SCHED_VECTOR - ($ - isr_stub_table) / 8 dq 0
    dq scheduler_lapic_irq
    dq scheduler_wake_irq
    dq cpu_pm_irq
    times USER_SYSCALL_VECTOR - ($ - isr_stub_table) / 8 dq 0
%ifdef SCHEDULER_FIXTURE
    dq scheduler_syscall
%else
    dq syscall_gate
%endif
    times APIC_SPURIOUS_VECTOR - ($ - isr_stub_table) / 8 dq 0
    dq apic_spurious_irq
IDT_ENTRIES equ ($ - isr_stub_table) / 8

msg_exc_hdr:    db 10, "[PANIC] CPU Exception vec=0x", 0
msg_exc_rip:    db " RIP=0x", 0
msg_exc_err:    db " ERR=0x", 0
msg_exc_cr2:    db " CR2=0x", 0

; ============================================================================
; Uninitialized Data (.bss — zero bytes on disk)
; ============================================================================
section .bss
alignb 4096
pml4_table:     resb 4096
pdpt_table:     resb 4096
pd_tables:      resb 16 * 4096          ; 16 GiB identity map

alignb 16
idt64:          resb IDT_ENTRIES * 16
bsp_tss:        resb TSS_SIZE

alignb 16
bsp_stack:      resb BSP_STACK_SIZE
bsp_stack_top:

alignb 8
g_boot_tsc:     resq 1
g_uefi_rsdp:    resq 1
g_boot_native_uefi: resb 1
alignb 4
g_mb_magic:     resd 1
g_mb_info:      resd 1

%include "mmio.inc"
%if CONFIG_FRAMEBUFFER_CONSOLE
%include "framebuffer_mapping.inc"
%endif
