; xHCI host controller and class dispatch. Adapted from llm.asm (MIT).
bits 64
default rel
%include "xhci.inc"
%include "kernel_config.inc"
extern page_alloc, page_free

%define MAXCTRL         2
%define MAXDEV          4

; ---- controller block layout (4 KiB aligned, one per controller) ----------
%define CB_DCBAA        0x00000
%define CB_ERST         0x00800
%define CB_CMD          0x01000
%define CB_EVT          0x02000
%define CB_INCTX        0x03000
%define CB_SPAD         0x04000         ; 1023 scratchpad page pointers
%define CB_DEV          0x06000         ; MAXDEV * DEV_STRIDE
%define DEV_STRIDE      0x6000
%define CB_STATE        (CB_DEV + MAXDEV * DEV_STRIDE)
%define CB_SIZE         (CB_STATE + 0x1000)

; Per-device DMA is controller-owned, identity-mapped and below 4 GiB.
%define DV_EP0          0x1000
%define DV_RING         0x2000
%define DV_BUF          0x4100
%define DV_REPORT       0x4800

; ---- controller state (relative to block base) ----------------------------
%define S_MMIO          (CB_STATE+0x00)
%define S_OP            (CB_STATE+0x08)
%define S_RT            (CB_STATE+0x10)
%define S_DB            (CB_STATE+0x18)
%define S_CSZ           (CB_STATE+0x20)
%define S_MAXSLOTS      (CB_STATE+0x24)
%define S_MAXPORTS      (CB_STATE+0x28)
%define S_NDEV          (CB_STATE+0x2C)
%define S_CMDR          (CB_STATE+0x30)         ; ring state (16)
%define S_ETRB          (CB_STATE+0x40)         ; last event TRB (16)
%define S_EVTIDX        (CB_STATE+0x50)
%define S_EVTCYC        (CB_STATE+0x54)
%define S_NSP           (CB_STATE+0x58)
%define S_DEVS          (CB_STATE+0x100)

; ring state
%define R_IDX           0
%define R_CYC           4
%define R_BASE          8

%define D_SLOT          0x00
%define D_SPEED         0x04
%define D_PORT          0x08
%define D_ROUTE         0x0C
%define D_EP0R          0x10
%define D_CTRL          0x20
%define D_DMA           0x28
%define D_CLASS         0x30
%define D_NEPS          0x38
%define D_RECOVERY_OP   0x3C
%define D_CLEAR_RETRIES 0x3D
%define D_RECOVER_EP0   0x3E
%define D_CLEAR_SETUP   0x40
%define D_RECOVER_EP    0x44
%define D_RECOVERY_TRB  0x48
%define D_EP            0x50
%define EP_SHIFT        5
%define EP_SIZE         (1 << EP_SHIFT)
%define EP_DCI          0
%define EP_LEN          4
%define EP_RING         8
%define EP_BUFFER       24
%define CLEAR_RETRY_LIMIT 2
%define RECOVERY_CLEAR_HALT 0xff

; PORTSC bits to keep when writing (RO/RWS), everything RW1C written as 0
%define PORTSC_KEEP     ((1<<0)|(1<<9)|(0xF<<10)|(7<<25))
%define PORTSC_CLRCHG   (0x7F<<17)

global xhci_init, xhci_poll
global xhci_control, xhci_configure, xhci_submit, xhci_recover
extern xhci_classes
extern pci_memory_bar

section .text

; ---------------------------------------------------------------------------
; delays: busy-wait on the TSC when the consumer passes its calibrated rate to
; xhci_init, else on port 0x80 reads (~1 us on real hardware, but a VM exit
; under a hypervisor, so several times longer there)
; ---------------------------------------------------------------------------
usb_udelay:                             ; ecx = us (>0); clobbers eax, ecx
    mov     eax, [rel g_tscmhz]
    test    eax, eax
    jz      .io
    imul    rcx, rax                    ; us * TSC cycles per us
    push    rdx
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    add     rcx, rax                    ; deadline
.w: pause
    rdtsc
    shl     rdx, 32
    or      rax, rdx
    cmp     rax, rcx
    jb      .w
    pop     rdx
    ret
.io:                                    ; no TSC rate known: port 0x80 read ~ 1 us on real hardware
    in      al, 0x80
    dec     ecx
    jnz     .io
    ret

usb_mdelay:                             ; ecx = ms (>0); clobbers eax, ecx, edx
    mov     edx, ecx
.m: mov     ecx, 1000
    call    usb_udelay
    dec     edx
    jnz     .m
    ret

; mmio_wait: rdi=addr esi=mask edx=value ecx=timeout ms -> eax 0 ok / 1 timeout
mmio_wait:
    imul    r8d, ecx, 10                ; units of 100 us
.l: mov     eax, [rdi]
    cmp     eax, -1                     ; inaccessible MMIO cannot confirm a handshake
    je      .failed
    and     eax, esi
    cmp     eax, edx
    je      .ok
    mov     ecx, 100
    call    usb_udelay
    dec     r8d
    jnz     .l
.failed:
    mov     eax, 1
    ret
.ok:
    xor     eax, eax
    ret

; ---------------------------------------------------------------------------
; PCI config (mechanism 1). edi = bus<<16|dev<<11|fn<<8, esi = offset
; ---------------------------------------------------------------------------
extern pci_config_read32, pci_config_write32, pci_config_write16
pcfg_rd:
    shr edi, 8
    jmp pci_config_read32
pcfg_wr:
    push r9
    shr edi, 8
    mov edx, r8d
    cmp esi, 4
    jne .dword
    call pci_config_write16
    jmp .done
.dword:
    call pci_config_write32
.done:
    pop r9
    ret

; TRB rings (256 TRBs, last one is a link). ring state: idx, cyc, base
; ---------------------------------------------------------------------------
ring_init:                              ; rdi=state, rsi=base (4 KiB)
    mov     [rdi + R_BASE], rsi
    mov     dword [rdi + R_IDX], 0
    mov     dword [rdi + R_CYC], 1
    push    rdi
    mov     rdi, rsi
    xor     eax, eax
    mov     ecx, 512
    rep     stosq
    pop     rdi
    ret

; ring_enq: rdi=state rsi=dw0/1 edx=dw2 ecx=dw3 (no cycle) -> rax = TRB addr
ring_enq:
    mov     r8, [rdi + R_BASE]
    mov     eax, [rdi + R_IDX]
    mov     r9d, eax
    shl     rax, 4
    add     r8, rax
    mov     [r8], rsi
    mov     [r8 + 8], edx
    or      ecx, [rdi + R_CYC]
    mov     [r8 + 12], ecx
    mov     rax, r8
    inc     r9d
    cmp     r9d, 255
    jb      .st
    mov     r10, [rdi + R_BASE]
    mov     [r10 + 255*16], r10
    mov     dword [r10 + 255*16 + 8], 0
    mov     ecx, (6 << 10) | 2          ; Link TRB, Toggle Cycle
    or      ecx, [rdi + R_CYC]
    mov     [r10 + 255*16 + 12], ecx
    xor     dword [rdi + R_CYC], 1
    xor     r9d, r9d
.st:
    mov     [rdi + R_IDX], r9d
    ret

; ---------------------------------------------------------------------------
; event ring (rbx = controller block)
; ---------------------------------------------------------------------------
evt_next:                               ; -> eax 1 if event copied to S_ETRB
    mov     eax, [rbx + S_EVTIDX]
    mov     edx, eax
    shl     rax, 4
    lea     rcx, [rbx + CB_EVT]
    add     rcx, rax
    mov     eax, [rcx + 12]
    and     eax, 1
    cmp     eax, [rbx + S_EVTCYC]
    jne     .none
    mov     rax, [rcx]
    mov     [rbx + S_ETRB], rax
    mov     rax, [rcx + 8]
    mov     [rbx + S_ETRB + 8], rax
    inc     edx
    cmp     edx, 256
    jb      .nw
    xor     edx, edx
    xor     dword [rbx + S_EVTCYC], 1
.nw:
    mov     [rbx + S_EVTIDX], edx
    mov     eax, edx
    shl     rax, 4
    lea     rcx, [rbx + CB_EVT]
    add     rax, rcx
    or      rax, 8                      ; EHB
    mov     rcx, [rbx + S_RT]
    mov     [rcx + 0x38], eax
    mov     dword [rcx + 0x3C], 0
    mov     eax, 1
    ret
.none:
    xor     eax, eax
    ret

; wait_evt: edi = event type, esi = slot id (0 = any) -> eax 1 / 0 timeout
wait_evt:
    mov     r8d, edi
    mov     r9d, esi
    mov     r10d, 2000000
.lp:
    call    evt_next
    test    eax, eax
    jz      .idle
    mov     eax, [rbx + S_ETRB + 12]
    mov     edx, eax
    shr     eax, 10
    and     eax, 0x3F
    cmp     eax, r8d
    jne     .lp
    cmp     r8d, 33
    jne     .slot
    cmp     r11, [rbx + S_ETRB]         ; exact command TRB submitted
    jne     .lp
.slot:
    test    r9d, r9d
    jz      .ok
    shr     edx, 24
    cmp     edx, r9d
    jne     .lp
.ok:
    mov     eax, 1
    ret
.idle:
    mov     ecx, 1
    call    usb_udelay
    dec     r10d
    jnz     .lp
    xor     eax, eax
    ret

; cmd_submit: rsi=param edx=status ecx=control -> eax=completion code, edx=slot
cmd_submit:
    lea     rdi, [rbx + S_CMDR]
    call    ring_enq
    mov     r11, rax
    mov     rax, [rbx + S_DB]
    mov     dword [rax], 0
    mov     edi, 33
    xor     esi, esi
    call    wait_evt
    test    eax, eax
    jz      .to
    mov     eax, [rbx + S_ETRB + 8]
    mov     edx, [rbx + S_ETRB + 12]
    shr     eax, 24
    shr     edx, 24
    ret
.to:
    mov     eax, 0xFF
    xor     edx, edx
    ret

; ctrl_xfer: rdi=dev state, rsi=setup qword, rdx=buf, ecx=len, r8d=1 if IN
; -> eax 0 ok, else completion code; edx = bytes transferred on success
ctrl_xfer:
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12, rdi
    mov     r13, rdx
    mov     r14d, ecx
    mov     r15d, r8d
    lea     rdi, [r12 + D_EP0R]
    mov     edx, 8
    mov     ecx, (2 << 10) | (1 << 6)   ; Setup Stage, IDT
    test    r14d, r14d
    jz      .nd
    mov     eax, 2
    test    r15d, r15d
    jz      .t
    mov     eax, 3
.t: shl     eax, 16
    or      ecx, eax
.nd:
    call    ring_enq
    test    r14d, r14d
    jz      .status
    lea     rdi, [r12 + D_EP0R]
    mov     rsi, r13
    mov     edx, r14d
    mov     ecx, 3 << 10                ; Data Stage
    test    r15d, r15d
    jz      .d1
    or      ecx, (1 << 16) | (1 << 2)   ; IN, interrupt on short packet
.d1:
    call    ring_enq
    mov     r13, rax                    ; data TRB for residual accounting
.status:
    lea     rdi, [r12 + D_EP0R]
    xor     esi, esi
    xor     edx, edx
    mov     ecx, (4 << 10) | (1 << 5)   ; Status Stage, IOC
    test    r14d, r14d
    jz      .sin
    test    r15d, r15d
    jnz     .sdone                      ; IN data -> status OUT
.sin:
    or      ecx, 1 << 16
.sdone:
    call    ring_enq
    mov     r15, rax                    ; status TRB completes the request
    mov     rax, [rbx + S_DB]
    mov     edx, [r12 + D_SLOT]
    mov     dword [rax + rdx*4], 1
.wait:
    mov     edi, 32
    mov     esi, [r12 + D_SLOT]
    call    wait_evt
    test    eax, eax
    jz      .to
    mov     eax, [rbx + S_ETRB + 8]
    shr     eax, 24
    cmp     eax, 13
    jne     .status_event
    cmp     [rbx + S_ETRB], r13
    jne     .invalid
    mov     edx, [rbx + S_ETRB + 8]
    and     edx, 0x00ffffff
    sub     r14d, edx
    jc      .invalid
    jmp     .wait                       ; still require status-stage success
.status_event:
    cmp     eax, 1
    jne     .ret
    cmp     [rbx + S_ETRB], r15
    jne     .invalid
    mov     edx, r14d
    xor     eax, eax
    jmp     .ret
.invalid:
.to:
    mov     eax, 0xFF
.ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    ret

; arm_ep: rdi=ring state, rsi=buffer, edx=len, ecx=dci, r14=dev state
arm_ep:
    push    rcx
    mov     ecx, (1 << 10) | (1 << 5) | (1 << 2)   ; Normal, IOC, ISP
    call    ring_enq
    pop     rcx
    mov     rax, [rbx + S_DB]
    mov     edx, [r14 + D_SLOT]
    mov     [rax + rdx*4], ecx
    ret

; cfg_ep: edi=dci esi=mps edx=bInterval rcx=ring base r8=ring state
;         (uses rbx, r13d = speed) fills input context endpoint entry
cfg_ep:
    push    rdi
    push    rsi
    push    rdx
    push    rcx
    mov     rdi, r8
    mov     rsi, rcx
    call    ring_init
    pop     rcx
    pop     rdx
    pop     rsi
    pop     rdi
    mov     eax, [rbx + S_CSZ]
    mov     r9d, edi
    inc     r9d
    imul    r9, rax
    lea     r9, [rbx + CB_INCTX + r9]
%if CONFIG_USB_ECM
    cmp     edx, XHCI_BULK
    jne     .interrupt
    mov     eax, edi
    and     eax, 1
    shl     eax, 5                      ; type 2 (OUT) or 6 (IN)
    or      eax, (2 << 3) | (3 << 1)
    shl     esi, 16
    or      eax, esi
    mov     [r9 + 4], eax
    or      rcx, 1
    mov     [r9 + 8], rcx
    mov     dword [r9 + 16], 1024
    ret
.interrupt:
%endif
    mov     eax, edx
    test    eax, eax
    jnz     .iv
    mov     eax, 1
.iv:
    cmp     r13d, 3
    jae     .hs
    shl     eax, 3                      ; LS/FS: frames -> 125 us units
    bsr     eax, eax
    cmp     eax, 3
    jae     .c1
    mov     eax, 3
.c1:
    cmp     eax, 10
    jbe     .set
    mov     eax, 10
    jmp     .set
.hs:
    dec     eax
    cmp     eax, 15
    jbe     .set
    mov     eax, 15
.set:
    shl     eax, 16
    mov     [r9], eax
    mov     eax, esi
    shl     eax, 16
    or      eax, (7 << 3) | (3 << 1)    ; Interrupt IN, CErr=3
    mov     [r9 + 4], eax
    mov     rax, rcx
    or      rax, 1                      ; DCS
    mov     [r9 + 8], rax
    mov     eax, esi
    shl     eax, 16
    or      eax, esi
    mov     [r9 + 16], eax
    ret

; ---------------------------------------------------------------------------
; Startup calls are synchronous, before the class starts its interrupt pipes.
xhci_control:
    push    rbx
    mov     rbx, [rdi + D_CTRL]
    call    ctrl_xfer
    pop     rbx
    ret

xhci_configure:
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 24
    mov     r14, rdi
    mov     rbx, [r14 + D_CTRL]
    mov     r15, [r14 + D_DMA]
    mov     r13d, [r14 + D_SPEED]
    mov     [rsp], rsi
    mov     [rsp + 8], ecx
    lea     eax, [rdx - 1]
    cmp     eax, XHCI_MAX_EP - 1
    ja      .fail
    mov     [r14 + D_NEPS], edx

    lea     rdi, [rbx + CB_INCTX]
    xor     eax, eax
    mov     ecx, 512
    rep stosq
    xor     r12d, r12d
    mov     ebp, 1
    mov     dword [rsp + 12], 1        ; Add slot context and selected endpoints.
.endpoint:
    imul    eax, r12d, XHCI_EPT_SIZE
    add     rax, [rsp]
    mov     edi, [rax + XHCI_EPT_DCI]
    cmp     edi, 31
    ja      .fail
    mov     esi, [rax + XHCI_EPT_MPS]
    lea     edx, [rsi - 1]
%if CONFIG_USB_ECM
    cmp     dword [rax + XHCI_EPT_INTV], XHCI_BULK
    jne     .interrupt
    cmp     edi, 2
    jb      .fail
    cmp     edx, 1023
    ja      .fail
    jmp     .valid
.interrupt:
%endif
    cmp     edi, 3
    jb      .fail
    test    edi, 1
    jz      .fail
    cmp     edx, 63
    ja      .fail
.valid:
    bts     [rsp + 12], edi
    jc      .fail
    cmp     ebp, edi
    cmovb   ebp, edi
    mov     edx, [rax + XHCI_EPT_INTV]
    mov     r8d, r12d
    shl     r8d, EP_SHIFT
    add     r8, r14
    mov     [r8 + D_EP + EP_DCI], edi
    mov     [r8 + D_EP + EP_LEN], esi
    add     r8, D_EP + EP_RING
    mov     ecx, r12d
    shl     ecx, 12
    lea     rcx, [r15 + rcx + DV_RING]
    call    cfg_ep
    inc     r12d
    cmp     r12d, [r14 + D_NEPS]
    jb      .endpoint

    lea     rdi, [rbx + CB_INCTX]
    mov     edx, [rsp + 12]
    mov     [rdi + 4], edx
    mov     eax, [rbx + S_CSZ]
    add     rdi, rax
    mov     rsi, r15
    mov     ecx, 8
    rep movsd
    lea     rdi, [rbx + CB_INCTX]
    mov     eax, [rbx + S_CSZ]
    mov     ecx, [rdi + rax]
    and     ecx, 0x07FFFFFF
    shl     ebp, 27
    or      ecx, ebp
    mov     [rdi + rax], ecx

    lea     rsi, [rbx + CB_INCTX]
    xor     edx, edx
    mov     ecx, 12 << 10              ; Configure Endpoint.
    mov     eax, [r14 + D_SLOT]
    shl     eax, 24
    or      ecx, eax
    call    cmd_submit
    cmp     eax, 1
    jne     .fail

    mov     rdi, r14
    mov     esi, [rsp + 8]
    shl     esi, 16
    or      esi, 0x0900                ; SET_CONFIGURATION.
    xor     edx, edx
    xor     ecx, ecx
    xor     r8d, r8d
    call    ctrl_xfer
    test    eax, eax
    jz      .done
.fail:
    mov     eax, -1
.done:
    add     rsp, 24
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

%if CONFIG_USB_ECM
global xhci_bulk_submit
xhci_bulk_submit:
    cmp     esi, [rdi + D_NEPS]
    jae     xhci_submit.done
    mov     eax, esi
    shl     eax, EP_SHIFT
    mov     [rdi + rax + D_EP + EP_BUFFER], rdx
    mov     [rdi + rax + D_EP + EP_LEN], ecx
%endif
xhci_submit:
    cmp     esi, [rdi + D_NEPS]
    jae     .done
    push    rbx
    push    r14
    sub     rsp, 8
    mov     r14, rdi
    mov     rbx, [r14 + D_CTRL]
    call    submit_endpoint
    add     rsp, 8
    pop     r14
    pop     rbx
.done:
    ret

; esi = endpoint index, rbx/r14 = controller/device. The controller owns buffers.
submit_endpoint:
    mov     eax, esi
    shl     eax, EP_SHIFT
    lea     rdi, [r14 + rax + D_EP + EP_RING]
    mov     ecx, [r14 + rax + D_EP + EP_DCI]
    mov     edx, [r14 + rax + D_EP + EP_LEN]
%if CONFIG_USB_ECM
    mov     r8, [r14 + rax + D_EP + EP_BUFFER]
    test    r8, r8
    jz      .report
    mov     rsi, r8
    jmp     arm_ep
.report:
%endif
    shl     esi, 6
    add     rsi, [r14 + D_DMA]
    add     rsi, DV_REPORT
    jmp     arm_ep

; enum_dev: edi = root port, esi = speed, edx = route, ecx = TT, rbx = controller
; -> eax 0 registered as HID, 1 not a boot HID device, -1 error
; ---------------------------------------------------------------------------
enum_dev:
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r12d, edi
    mov     r13d, esi
%if CONFIG_USB_HUB
    mov     ebp, ecx
    shl     ebp, 8
    or      ebp, edx
%endif
    mov     eax, [rbx + S_NDEV]
    cmp     eax, MAXDEV
    jae     .fail0
    imul    edx, eax, XHCI_DEV_SIZE
    lea     r14, [rbx + S_DEVS]
    add     r14, rdx
    imul    edx, eax, DEV_STRIDE
    lea     r15, [rbx + CB_DEV]
    add     r15, rdx
    mov     rdi, r14
    xor     eax, eax
    mov     ecx, XHCI_DEV_SIZE / 8
    rep     stosq
    mov     [r14 + D_CTRL], rbx
    mov     [r14 + D_DMA], r15
    ; Enable Slot
    xor     esi, esi
    xor     edx, edx
    mov     ecx, 9 << 10
    call    cmd_submit
    cmp     eax, 1
    jne     .fail0
    test    edx, edx
    jz      .fail0
    cmp     edx, [rbx + S_MAXSLOTS]
    ja      .fail0
    mov     [r14 + D_SLOT], edx
    mov     [r14 + D_SPEED], r13d
    mov     [r14 + D_PORT], r12d
    mov     rdi, r15                    ; zero output context
    xor     eax, eax
    mov     ecx, 512
    rep     stosq
    mov     edx, [r14 + D_SLOT]
    mov     [rbx + CB_DCBAA + rdx*8], r15
    lea     rdi, [r14 + D_EP0R]
    lea     rsi, [r15 + DV_EP0]
    call    ring_init
    ; input context: slot + EP0
    lea     rdi, [rbx + CB_INCTX]
    xor     eax, eax
    mov     ecx, 512
    rep     stosq
    lea     rdi, [rbx + CB_INCTX]
    mov     dword [rdi + 4], 3          ; add A0 | A1
    mov     eax, [rbx + S_CSZ]
    mov     ecx, r13d
    shl     ecx, 20
    or      ecx, 1 << 27
%if CONFIG_USB_HUB
    mov     [r14 + D_ROUTE], bpl
    or      cl, bpl
    shr     ebp, 8
    mov     [rdi + rax + 8], ebp       ; Transaction translator for FS/LS children.
%endif
    mov     [rdi + rax], ecx
    mov     ecx, r12d
    shl     ecx, 16
    mov     [rdi + rax + 4], ecx
    lea     rdx, [rdi + rax*2]
    mov     ecx, 8
    cmp     r13d, 3
    jne     .nh
    mov     ecx, 64
.nh:
    cmp     r13d, 4
    jb      .mok
    mov     ecx, 512
.mok:
    shl     ecx, 16
    or      ecx, (4 << 3) | (3 << 1)    ; Control, CErr=3
    mov     [rdx + 4], ecx
    lea     rax, [r15 + DV_EP0]
    or      rax, 1
    mov     [rdx + 8], rax
    mov     dword [rdx + 16], 8
    lea     rsi, [rbx + CB_INCTX]
    xor     edx, edx
    mov     ecx, 11 << 10               ; Address Device
    mov     eax, [r14 + D_SLOT]
    shl     eax, 24
    or      ecx, eax
    call    cmd_submit
    cmp     eax, 1
    jne     .fail
    mov     ecx, 5
    call    usb_mdelay
    ; device descriptor (first 8 bytes) -> bMaxPacketSize0
    mov     rdi, r14
    mov     rsi, 0x0008000001000680
    lea     rdx, [r15 + DV_BUF]
    mov     ecx, 8
    mov     r8d, 1
    call    ctrl_xfer
    test    eax, eax
    jnz     .fail
    cmp     edx, 8
    jb      .fail
%if CONFIG_USB_HUB
    mov     al, [r15 + DV_BUF + 4]
    mov     [r14 + D_PRIV], al          ; bDeviceClass until class probing
%endif
    cmp     r13d, 1                     ; full speed: fix EP0 max packet size
    jne     .cfg
    movzx   ebp, byte [r15 + DV_BUF + 7]
    cmp     ebp, 8
    je      .cfg
    lea     rdi, [rbx + CB_INCTX]
    xor     eax, eax
    mov     ecx, 512
    rep     stosq
    lea     rdx, [rbx + CB_INCTX]
    mov     dword [rdx + 4], 2          ; add A1
    mov     eax, [rbx + S_CSZ]
    lea     rsi, [r15 + rax]            ; output EP0 context
    lea     rdx, [rdx + rax*2]
    mov     rdi, rdx
    mov     ecx, 8
    rep     movsd
    and     dword [rdx + 4], 0xFFFF
    mov     ecx, ebp
    shl     ecx, 16
    or      [rdx + 4], ecx
    lea     rsi, [rbx + CB_INCTX]
    xor     edx, edx
    mov     ecx, 13 << 10               ; Evaluate Context
    mov     eax, [r14 + D_SLOT]
    shl     eax, 24
    or      ecx, eax
    call    cmd_submit
    cmp     eax, 1
    jne     .fail
.cfg:
    ; configuration descriptor: header, then full
    mov     rdi, r14
    mov     rsi, 0x0009000002000680
    lea     rdx, [r15 + DV_BUF]
    mov     ecx, 9
    mov     r8d, 1
    call    ctrl_xfer
    test    eax, eax
    jnz     .fail
    cmp     edx, 9
    jb      .fail
    cmp     word [r15 + DV_BUF], 0x0209
    jne     .fail
    movzx   ecx, word [r15 + DV_BUF + 2]
    cmp     ecx, 9
    jb      .fail
    cmp     ecx, 1024
    jbe     .tl
    mov     ecx, 1024
.tl:
    mov     rsi, 0x02000680
    mov     rax, rcx
    shl     rax, 48
    or      rsi, rax
    mov     rdi, r14
    lea     rdx, [r15 + DV_BUF]
    mov     r8d, 1
    call    ctrl_xfer
    test    eax, eax
    jnz     .fail
    cmp     edx, 9
    jb      .fail
    cmp     word [r15 + DV_BUF], 0x0209
    jne     .fail
    movzx   eax, word [r15 + DV_BUF + 2]
    cmp     edx, eax
    cmova   edx, eax
    cmp     edx, 9
    jb      .fail
%if CONFIG_USB_HUB
    cmp     byte [r14 + D_PRIV], 9
    jne     .classes
    cmp     byte [r14 + D_ROUTE], 0
    jne     .unclaimed
    cmp     dword [r14 + D_SPEED], 4
    jae     .unclaimed
    call    hub_scan
    cmp     eax, -1
    je      .fail
    jmp     .out
.classes:
%endif
    mov     r13d, edx
    lea     r12, [rel xhci_classes]
.probe:
    cmp     qword [r12 + XHCI_CLASS_PROBE], 0
    je      .unclaimed
    lea     rdi, [r14 + D_PRIV]
    xor     eax, eax
    mov     ecx, (XHCI_DEV_SIZE - D_PRIV) / 8
    rep stosq
    mov     rdi, r14
    lea     rsi, [r15 + DV_BUF]
    mov     edx, r13d
    call    [r12 + XHCI_CLASS_PROBE]
    test    eax, eax
    jz      .claimed
    js      .fail
    add     r12, XHCI_CLASS_SIZE
    jmp     .probe
.claimed:
    mov     [r14 + D_CLASS], r12
    inc     dword [rbx + S_NDEV]
    xor     eax, eax
    jmp     .out
.unclaimed:
    call    disable_slot
    cmp     eax, 1
    jne     .teardown_failed
    mov     eax, 1
    jmp     .out
.fail:
    call    disable_slot
    cmp     eax, 1
    je      .fail0
.teardown_failed:
    mov     eax, -2                     ; stop enumerating before DMA storage is reused
    jmp     .out
.fail0:
    mov     eax, -1
.out:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    ret

%if CONFIG_USB_HUB
%include "xhci_hub.inc"
%endif

; disable_slot: r14 = dev state (slot may be 0)
disable_slot:
    mov     edx, [r14 + D_SLOT]
    test    edx, edx
    jz      .unused
    xor     esi, esi
    xor     edx, edx
    mov     ecx, 10 << 10
    mov     eax, [r14 + D_SLOT]
    shl     eax, 24
    or      ecx, eax
    call    cmd_submit
    cmp     eax, 1
    jne     .r
    mov     edx, [r14 + D_SLOT]
    mov     qword [rbx + CB_DCBAA + rdx*8], 0
.unused:
    mov     eax, 1
.r: ret

; ---------------------------------------------------------------------------
; ctrl_bringup: rbx = controller block, edi = PCI bdf -> eax = HID dev count
; ---------------------------------------------------------------------------
ctrl_bringup:
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    mov     r15d, edi
    ; zero state, DCBAA, ERST/SPAD, event ring
    lea     rdi, [rbx + CB_STATE]
    xor     eax, eax
    mov     ecx, 512
    rep     stosq
    mov     rdi, rbx
    mov     ecx, 0x1000 / 8
    rep     stosq
    lea     rdi, [rbx + CB_EVT]
    mov     ecx, 512
    rep     stosq
    ; ---- PCI: Intel port routing, BAR, decode ----
    mov     edi, r15d
    xor     esi, esi
    call    pcfg_rd
    cmp     ax, 0x8086
    jne     .noint
    shr     eax, 16
    cmp     ax, 0x1E31
    je      .intel
    cmp     ax, 0x8D31                 ; X99 / C610
    je      .intel
    cmp     ax, 0x8C31
    je      .intel
    cmp     ax, 0x9C31
    je      .intel
    cmp     ax, 0x8CB1
    je      .intel
    cmp     ax, 0x9CB1
    jne     .noint
.intel:
    mov     edi, r15d
    mov     esi, 0xDC                   ; USB3 port routing mask
    call    pcfg_rd
    mov     r8d, eax
    mov     edi, r15d
    mov     esi, 0xD8                   ; USB3 SuperSpeed enable
    call    pcfg_wr
    mov     edi, r15d
    mov     esi, 0xD4                   ; USB2 port routing mask
    call    pcfg_rd
    mov     r8d, eax
    mov     edi, r15d
    mov     esi, 0xD0                   ; XUSB2PR: route USB2 ports to xHCI
    call    pcfg_wr
.noint:
    mov     edi, r15d
    mov     esi, 4
    call    pcfg_rd
    mov     r12d, eax                   ; command register
    mov     r8d, r12d
    and     r8d, ~7
    mov     edi, r15d
    mov     esi, 4
    call    pcfg_wr
    mov     edi, r15d
    shr     edi, 8
    xor     esi, esi
    call    pci_memory_bar
    mov     r13, rax
    lea     rbp, [rax + rdx]            ; Exclusive end of this BAR.
    mov     r8d, r12d
    test    rax, rax
    jz      .restore_command
    cmp     rdx, 0x20
    jb      .short_bar
    or      r8d, 6                      ; memory space + bus master
    jmp     .restore_command
.short_bar:
    xor     r13d, r13d
.restore_command:
    mov     edi, r15d
    mov     esi, 4
    call    pcfg_wr
    test    r13, r13
    jz      .bad
    mov     [rbx + S_MMIO], r13
    ; ---- capability registers ----
    movzx   eax, byte [r13]
    cmp     eax, 0x20
    jb      .bad
    lea     rax, [r13 + rax]
    mov     [rbx + S_OP], rax
    mov     eax, [r13 + 4]              ; HCSPARAMS1
    mov     ecx, eax
    and     ecx, 0xFF
    mov     [rbx + S_MAXSLOTS], ecx
    shr     eax, 24
    mov     [rbx + S_MAXPORTS], eax
    shl     eax, 4
    add     rax, [rbx + S_OP]
    add     rax, 0x400                  ; End of port register sets.
    cmp     rax, rbp
    ja      .bad
    mov     eax, [r13 + 8]              ; HCSPARAMS2: scratchpad count
    mov     ecx, eax
    shr     ecx, 21
    and     ecx, 0x1F
    shl     ecx, 5
    shr     eax, 27
    or      ecx, eax
    mov     r14d, ecx                   ; scratchpad buffers
    mov     eax, [r13 + 0x10]           ; HCCPARAMS1
    mov     r12d, eax
    mov     ecx, 32
    test    eax, 4
    jz      .csz
    mov     ecx, 64
.csz:
    mov     [rbx + S_CSZ], ecx
    mov     eax, [r13 + 0x14]
    and     eax, ~3
    lea     rax, [r13 + rax]
    mov     [rbx + S_DB], rax
    mov     ecx, [rbx + S_MAXSLOTS]
    lea     rax, [rax + rcx*4 + 4]      ; Doorbells 0..MaxSlots.
    cmp     rax, rbp
    ja      .bad
    mov     eax, [r13 + 0x18]
    and     eax, ~0x1F
    lea     rax, [r13 + rax]
    mov     [rbx + S_RT], rax
    add     rax, 0x40                   ; Interrupter zero only.
    cmp     rax, rbp
    ja      .bad
    ; ---- BIOS -> OS handoff (USB Legacy Support capability) ----
    mov     eax, r12d
    shr     eax, 16
    jz      .nohand
    lea     rdx, [r13 + rax*4]
.xc:
    lea     rax, [rdx + 4]
    cmp     rax, rbp
    ja      .bad
    mov     eax, [rdx]
    cmp     al, 1
    jne     .xn
    lea     rax, [rdx + 8]
    cmp     rax, rbp
    ja      .bad
    or      dword [rdx], 1 << 24        ; OS owned semaphore
    mov     rdi, rdx
    mov     esi, 1 << 16
    xor     edx, edx
    mov     ecx, 1000
    call    mmio_wait                   ; BIOS owned bit clears
    test    eax, eax
    jnz     .bad                        ; firmware still owns this controller
    mov     rdx, rdi
    mov     eax, [rdx + 4]              ; USBLEGCTLSTS: SMI off, ack events
    and     eax, (1 << 3) | (0xFF << 5) | (7 << 17)
    or      eax, 7 << 29
    mov     [rdx + 4], eax
    jmp     .nohand
.xn:
    movzx   eax, ah
    test    eax, eax
    jz      .nohand
    lea     rdx, [rdx + rax*4]
    jmp     .xc
.nohand:
    mov     rdi, [rbx + S_OP]
    call    halt_before_reset
    test    eax, eax
    jnz     .bad
    mov     rdi, [rbx + S_OP]
    mov     dword [rdi], 2              ; HCRST
    mov     ecx, 2
    call    usb_mdelay
    mov     rdi, [rbx + S_OP]
    mov     esi, 2
    xor     edx, edx
    mov     ecx, 1000
    call    mmio_wait
    test    eax, eax
    jnz     .bad
    mov     rdi, [rbx + S_OP]
    add     rdi, 4
    mov     esi, 1 << 11                ; CNR
    xor     edx, edx
    mov     ecx, 1000
    call    mmio_wait
    test    eax, eax
    jnz     .bad
    ; DMA scratchpads and transfer rings use 4 KiB pages.
    mov     rdi, [rbx + S_OP]
    test    dword [rdi + 8], 1
    jz      .bad
    ; ---- program structures ----
    mov     rdi, [rbx + S_OP]
    mov     eax, [rbx + S_MAXSLOTS]
    mov     [rdi + 0x38], eax           ; CONFIG
    call    allocate_scratchpads
    test    eax, eax
    jnz     .bad
    mov     rdi, [rbx + S_OP]
    lea     rax, [rbx + CB_DCBAA]
    mov     [rdi + 0x30], eax
    mov     dword [rdi + 0x34], 0
    lea     rdi, [rbx + S_CMDR]
    lea     rsi, [rbx + CB_CMD]
    call    ring_init
    mov     rdi, [rbx + S_OP]
    lea     rax, [rbx + CB_CMD]
    or      eax, 1                      ; RCS
    mov     [rdi + 0x18], eax
    mov     dword [rdi + 0x1C], 0
    ; event ring
    mov     dword [rbx + S_EVTIDX], 0
    mov     dword [rbx + S_EVTCYC], 1
    lea     rax, [rbx + CB_EVT]
    mov     [rbx + CB_ERST], rax
    mov     dword [rbx + CB_ERST + 8], 256
    mov     rcx, [rbx + S_RT]
    mov     dword [rcx + 0x28], 1       ; ERSTSZ
    mov     [rcx + 0x38], eax           ; ERDP
    mov     dword [rcx + 0x3C], 0
    lea     rax, [rbx + CB_ERST]
    mov     [rcx + 0x30], eax           ; ERSTBA (last)
    mov     dword [rcx + 0x34], 0
    ; run
    mov     rdi, [rbx + S_OP]
    mov     dword [rdi], 1              ; RS, interrupts stay off (polled)
    mov     rdi, [rbx + S_OP]
    add     rdi, 4
    mov     esi, 1
    xor     edx, edx
    mov     ecx, 200
    call    mmio_wait
    test    eax, eax
    jnz     .stop
    ; ---- ports: power, settle, reset, enumerate ----
    mov     r12d, 1
.pp:
    cmp     r12d, [rbx + S_MAXPORTS]
    ja      .ppd
    mov     eax, r12d
    call    port_addr
    mov     ecx, [rax]
    test    ecx, 0x200
    jnz     .ppn
    and     ecx, PORTSC_KEEP
    or      ecx, 0x200
    mov     [rax], ecx
.ppn:
    inc     r12d
    jmp     .pp
.ppd:
    mov     ecx, 300
    call    usb_mdelay
    mov     r12d, 1
.sc:
    cmp     r12d, [rbx + S_MAXPORTS]
    ja      .scd
    mov     eax, r12d
    call    port_addr
    mov     r13, rax
    mov     ecx, [r13]
    test    ecx, 1                      ; CCS
    jz      .scn
    test    ecx, 2                      ; already enabled (USB3)
    jnz     .en
    and     ecx, PORTSC_KEEP
    or      ecx, 0x10                   ; PR
    mov     [r13], ecx
    mov     rdi, r13
    mov     esi, 1 << 21                ; PRC
    mov     edx, 1 << 21
    mov     ecx, 500
    call    mmio_wait
    test    eax, eax
    jnz     .scn
    mov     ecx, [r13]
    and     ecx, PORTSC_KEEP
    or      ecx, PORTSC_CLRCHG
    mov     [r13], ecx
    mov     ecx, 10
    call    usb_mdelay
    mov     ecx, [r13]
    test    ecx, 2
    jz      .scn
.en:
    mov     ecx, [r13]
    shr     ecx, 10
    and     ecx, 0xF
    jz      .scn
    mov     edi, r12d
    mov     esi, ecx
%if CONFIG_USB_HUB
    xor     edx, edx
    xor     ecx, ecx
%endif
    call    enum_dev
    cmp     eax, -2
    je      .scd                        ; retain failed slot until controller halt
.scn:
    inc     r12d
    jmp     .sc
.scd:
    ; Start each claimed class after all ports have been scanned.
    xor     r12d, r12d
.start:
    cmp     r12d, [rbx + S_NDEV]
    jae     .ard
    imul    eax, r12d, XHCI_DEV_SIZE
    lea     rdi, [rbx + S_DEVS + rax]
    mov     rax, [rdi + D_CLASS]
%if CONFIG_USB_HUB
    test    rax, rax                    ; Hub slots have no interrupt pipes.
    jz      .skip
%endif
    call    [rax + XHCI_CLASS_START]
.skip:
    inc     r12d
    jmp     .start
.ard:
    mov     eax, [rbx + S_NDEV]
    test    eax, eax
    jnz     .ret
.stop:
    mov     rdi, [rbx + S_OP]
    and     dword [rdi], ~1
    add     rdi, 4
    mov     esi, 1
    mov     edx, 1
    mov     ecx, 200
    call    mmio_wait
    test    eax, eax
    jnz     .owned
    call    release_scratchpads
    jmp     .bad
.owned:
    mov     eax, -1                     ; reserve all memory still owned by hardware
    jmp     .ret
.bad:
    xor     eax, eax
.ret:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    ret

; HCSPARAMS2 supplies a ten-bit count in r14d. Use low DMA pages only.
allocate_scratchpads:
    test    r14d, r14d
    jz      .ok
    push    r12
    xor     r12d, r12d
.next:
    call    page_alloc
    test    rax, rax
    jz      .rollback
    mov     [rbx + CB_SPAD + r12*8], rax
    mov     rdi, rax
    xor     eax, eax
    mov     ecx, 512
    rep stosq
    inc     r12d
    mov     [rbx + S_NSP], r12d
    cmp     r12d, r14d
    jb      .next
    lea     rax, [rbx + CB_SPAD]
    mov     [rbx + CB_DCBAA], rax
    pop     r12
.ok:
    xor     eax, eax
    ret
.rollback:
    call    release_scratchpads
    pop     r12
    mov     eax, -1
    ret

release_scratchpads:
    sub     rsp, 8
.next:
    mov     eax, [rbx + S_NSP]
    test    eax, eax
    jz      .done
    dec     eax
    mov     [rbx + S_NSP], eax
    mov     rdi, [rbx + CB_SPAD + rax*8]
    call    page_free
    jmp     .next
.done:
    mov     qword [rbx + CB_DCBAA], 0
    add     rsp, 8
    ret

; xHCI 5.4.1/5.4.2: CNR must clear before writing USBCMD, and
; Run/Stop=0 alone does not establish that in-flight transactions stopped.
halt_before_reset:
    add     rdi, 4                      ; USBSTS
    mov     esi, 1 << 11
    xor     edx, edx
    mov     ecx, 1000
    call    mmio_wait
    test    eax, eax
    jnz     .return
    and     dword [rdi - 4], ~1         ; clear Run/Stop
    mov     esi, 1                      ; HCHalted
    mov     edx, 1
    mov     ecx, 200
    jmp     mmio_wait
.return:
    ret

port_addr:                              ; eax = port (1-based) -> rax = PORTSC addr
    dec     eax
    shl     eax, 4
    add     rax, [rbx + S_OP]
    add     rax, 0x400
    ret

; ---------------------------------------------------------------------------
; xhci_init: scan PCI for xHCI (class 0C/03/30), bring up each
; ---------------------------------------------------------------------------
xhci_init:
    mov     [rel g_tscmhz], edi         ; TSC cycles per us (0 = unknown: port 0x80 delays)
    push    rbx
    push    rbp
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 8
    cld
    mov     dword [rel g_nctrl], 0
    xor     r12d, r12d                  ; bus
.bus:
    xor     r13d, r13d                  ; device
.dev:
    xor     r14d, r14d                  ; function
.fn:
    mov     r15d, r12d
    shl     r15d, 16
    mov     eax, r13d
    shl     eax, 11
    or      r15d, eax
    mov     eax, r14d
    shl     eax, 8
    or      r15d, eax
    mov     edi, r15d
    xor     esi, esi
    call    pcfg_rd
    cmp     ax, 0xFFFF
    jne     .present
    test    r14d, r14d
    jz      .nextdev
    jmp     .nextfn
.present:
    mov     edi, r15d
    mov     esi, 8
    call    pcfg_rd
    shr     eax, 8
    cmp     eax, 0x0C0330
    jne     .notx
    mov     eax, [rel g_nctrl]
    cmp     eax, MAXCTRL
    jae     .done
    imul    rax, rax, CB_SIZE
    lea     rbx, [rel g_cb]
    add     rbx, rax
    mov     edi, r15d
    call    ctrl_bringup
    test    eax, eax
    jz      .notx
    inc     dword [rel g_nctrl]
.notx:
    test    r14d, r14d
    jnz     .nextfn
    mov     edi, r15d
    mov     esi, 0x0C
    call    pcfg_rd
    test    eax, 0x00800000
    jz      .nextdev
.nextfn:
    inc     r14d
    cmp     r14d, 8
    jb      .fn
.nextdev:
    inc     r13d
    cmp     r13d, 32
    jb      .dev
    inc     r12d
    cmp     r12d, 256
    jb      .bus
.done:
    xor     r12d, r12d
    xor     eax, eax
.cnt:
    cmp     r12d, [rel g_nctrl]
    jae     .ret
    imul    rdx, r12, CB_SIZE
    lea     rcx, [rel g_cb]
    add     eax, [rcx + rdx + S_NDEV]
    inc     r12d
    jmp     .cnt
.ret:
    add     rsp, 8
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbp
    pop     rbx
    ret

; ---------------------------------------------------------------------------
; Drain events with a bounded budget and dispatch to the owning class.
; ---------------------------------------------------------------------------
xhci_poll:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    cld
    mov     al, 1
    xchg    [rel g_busy], al
    test    al, al
    jnz     .out
    xor     r12d, r12d
.cl:
    cmp     r12d, [rel g_nctrl]
    jae     .done
    imul    rax, r12, CB_SIZE
    lea     rbx, [rel g_cb]
    add     rbx, rax
    cmp     dword [rbx + S_NDEV], 0
    je      .nc
    mov     r13d, 16
.ev:
    ; Preserve backpressure before removing the next hardware completion.
    lea     r14, [rel xhci_classes]
.room:
    cmp     qword [r14 + XHCI_CLASS_PROBE], 0
    je      .event
    call    [r14 + XHCI_CLASS_ROOM]
    test    eax, eax
    jz      .done
    add     r14, XHCI_CLASS_SIZE
    jmp     .room
.event:
    call    evt_next
    test    eax, eax
    jz      .nc
    mov     eax, [rbx + S_ETRB + 12]
    shr     eax, 10
    and     eax, 0x3F
    cmp     eax, 33
    jne     .transfer
    call    recovery_complete
    jmp     .evn
.transfer:
    cmp     eax, 32
    jne     .evn
    call    handle_xfer
.evn:
    dec     r13d
    jnz     .ev
.nc:
    inc     r12d
    jmp     .cl
.done:
    mov     byte [rel g_busy], 0
.out:
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
    ret

handle_xfer:                            ; rbx = controller, event in S_ETRB.
    mov     eax, [rbx + S_ETRB + 12]
    mov     edx, eax
    shr     edx, 24
    shr     eax, 16
    and     eax, 0x1F
    mov     r8d, eax                   ; Endpoint ID (DCI).
    lea     r14, [rbx + S_DEVS]
    mov     r9d, [rbx + S_NDEV]
.find:
    test    r9d, r9d
    jz      .out
    cmp     edx, [r14 + D_SLOT]
    je      .device
    add     r14, XHCI_DEV_SIZE
    dec     r9d
    jmp     .find
.device:
    mov     edx, [rbx + S_ETRB + 8]
    shr     edx, 24                    ; Completion code.
    cmp     r8d, 1
    je      control_complete
    xor     esi, esi
    lea     r9, [r14 + D_EP]
.endpoint:
    cmp     esi, [r14 + D_NEPS]
    jae     .out
    cmp     r8d, [r9 + EP_DCI]
    je      .deliver
    inc     esi
    add     r9, EP_SIZE
    jmp     .endpoint
.deliver:
    xor     ecx, ecx
    cmp     edx, 1
    je      .length
    cmp     edx, 13
    jne     .dispatch
.length:
    mov     ecx, [r9 + EP_LEN]
    mov     eax, [rbx + S_ETRB + 8]
    and     eax, 0xFFFFFF
    sub     ecx, eax
    jae     .dispatch
    xor     ecx, ecx
.dispatch:
%if CONFIG_USB_ECM
    mov     r8, [r9 + EP_BUFFER]
    test    r8, r8
    jnz     .complete
%endif
    mov     r8d, esi
    shl     r8d, 6
    add     r8, [r14 + D_DMA]
    add     r8, DV_REPORT
.complete:
    mov     rdi, r14
    mov     rax, [r14 + D_CLASS]
    jmp     [rax + XHCI_CLASS_COMPLETE]
.out:
    ret

; Only the matching status TRB can advance a pending CLEAR_FEATURE request.
control_complete:
    cmp     byte [r14 + D_RECOVERY_OP], RECOVERY_CLEAR_HALT
    jne     .out
    mov     rax, [rbx + S_ETRB]
    cmp     rax, [r14 + D_RECOVERY_TRB]
    jne     .setup
    cmp     edx, 1
    jne     .failed
    jmp     reset_endpoint
.setup:
    mov     ecx, [r14 + D_CLEAR_SETUP]
    cmp     rax, rcx
    jne     .out
    cmp     edx, 1                     ; Setup success is not status success.
    je      .out
.failed:
    cmp     edx, 4                     ; USB Transaction Error.
    jne     .abandon
    cmp     byte [r14 + D_CLEAR_RETRIES], 0
    je      .abandon
    dec     byte [r14 + D_CLEAR_RETRIES]
    mov     byte [r14 + D_RECOVER_EP0], 1
    jmp     reset_endpoint
.abandon:
    mov     byte [r14 + D_RECOVERY_OP], 0
    mov     qword [r14 + D_RECOVERY_TRB], 0
.out:
    ret

; The class chooses whether the device-side halt has to be cleared first.
; Both paths are asynchronous. Only one recovery may own a device at once.
xhci_recover:
    cmp     esi, [rdi + D_NEPS]
    jae     .done
    cmp     qword [rdi + D_RECOVERY_TRB], 0
    jne     .done
    push    rbx
    push    r14
    sub     rsp, 8
    mov     r14, rdi
    mov     rbx, [rdi + D_CTRL]
    mov     [r14 + D_RECOVER_EP], esi
    mov     byte [r14 + D_RECOVER_EP0], 0
    test    edx, edx
    jz      .reset
    mov     byte [r14 + D_CLEAR_RETRIES], CLEAR_RETRY_LIMIT
    call    clear_endpoint_halt
    jmp     .return
.reset:
    call    reset_endpoint
.return:
    add     rsp, 8
    pop     r14
    pop     rbx
.done:
    ret

reset_endpoint:
    xor     esi, esi
    mov     ecx, 14                    ; Reset Endpoint.
    jmp     queue_recovery

; CLEAR_FEATURE(ENDPOINT_HALT): endpoint-recipient OUT setup followed by
; an IN status stage. Leave the interrupt endpoint idle until both sides
; have recovered. The normal poller consumes the completion.
clear_endpoint_halt:
    mov     eax, [r14 + D_RECOVER_EP]
    shl     eax, EP_SHIFT
    mov     esi, [r14 + rax + D_EP + EP_DCI]
    shr     esi, 1
    jnc     .out_endpoint
    or      esi, 0x80
.out_endpoint:
    shl     rsi, 32                     ; wIndex
    or      rsi, 0x0102                 ; bRequest=1, bmRequestType=2
    lea     rdi, [r14 + D_EP0R]
    mov     edx, 8
    mov     ecx, (2 << 10) | (1 << 6)   ; immediate setup, no data
    call    ring_enq
    mov     [r14 + D_CLEAR_SETUP], eax
    xor     esi, esi
    xor     edx, edx
    mov     ecx, (4 << 10) | (1 << 16) | (1 << 5)
    call    ring_enq
    mov     [r14 + D_RECOVERY_TRB], rax
    mov     byte [r14 + D_RECOVERY_OP], RECOVERY_CLEAR_HALT
    mov     rax, [rbx + S_DB]
    mov     edx, [r14 + D_SLOT]
    mov     dword [rax + rdx*4], 1
    ret

; Runtime commands progress only when their completion reaches the normal
; event dispatcher. Each device has at most one outstanding recovery TRB.
queue_recovery:
    mov     [r14 + D_RECOVERY_OP], cl
    shl     ecx, 10
    mov     eax, [r14 + D_SLOT]
    shl     eax, 24
    or      ecx, eax
    mov     eax, [r14 + D_RECOVER_EP]
    shl     eax, EP_SHIFT
    mov     eax, [r14 + rax + D_EP + EP_DCI]
    cmp     byte [r14 + D_RECOVER_EP0], 0
    je      .endpoint
    mov     eax, 1
.endpoint:
    shl     eax, 16
    or      ecx, eax
    xor     edx, edx
    lea     rdi, [rbx + S_CMDR]
    call    ring_enq
    mov     [r14 + D_RECOVERY_TRB], rax
    mov     rax, [rbx + S_DB]
    mov     dword [rax], 0
    ret

recovery_complete:
    mov     rsi, [rbx + S_ETRB]
    test    rsi, rsi
    jz      .done
    xor     edi, edi
.find:
    cmp     edi, [rbx + S_NDEV]
    jae     .done
    mov     eax, edi
    imul    eax, eax, XHCI_DEV_SIZE
    lea     r14, [rbx + S_DEVS + rax]
    cmp     [r14 + D_RECOVERY_TRB], rsi
    je      .found
    inc     edi
    jmp     .find
.found:
    mov     qword [r14 + D_RECOVERY_TRB], 0
    movzx   ecx, byte [r14 + D_RECOVERY_OP]
    cmp     byte [rbx + S_ETRB + 11], 1
    je      .success
    cmp     ecx, 14
    jne     .abandon
    mov     ecx, 15                     ; Stop Endpoint if reset failed
    xor     esi, esi
    jmp     queue_recovery
.success:
    cmp     ecx, 16
    je      .rearm
    mov     edx, [r14 + D_RECOVER_EP]
    shl     edx, EP_SHIFT
    lea     rdx, [r14 + rdx + D_EP + EP_RING]
    cmp     byte [r14 + D_RECOVER_EP0], 0
    je      .dequeue
    lea     rdx, [r14 + D_EP0R]
.dequeue:
    mov     eax, [rdx + R_IDX]
    shl     rax, 4
    add     rax, [rdx + R_BASE]
    mov     esi, [rdx + R_CYC]
    or      rsi, rax
    mov     ecx, 16                     ; Set TR Dequeue Pointer
    jmp     queue_recovery
.rearm:
    cmp     byte [r14 + D_RECOVER_EP0], 0
    je      .rearm_endpoint
    mov     byte [r14 + D_RECOVER_EP0], 0
    jmp     clear_endpoint_halt
.rearm_endpoint:
    mov     byte [r14 + D_RECOVERY_OP], 0
    mov     esi, [r14 + D_RECOVER_EP]
    jmp     submit_endpoint
.abandon:
    mov     byte [r14 + D_RECOVERY_OP], 0
.done:
    ret

section .bss
alignb 4096
g_cb:           resb CB_SIZE * MAXCTRL
alignb 8
g_nctrl:        resd 1
g_tscmhz:       resd 1
g_busy:         resb 1
