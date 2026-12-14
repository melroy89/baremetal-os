; Intel PCH Ethernet (I217/I218/I219), polled.
; Adapted from Alexey Fateev's llm.asm at 5ab2a40 (MIT). The PHY/reset
; sequence and PCI IDs follow FreeBSD's sys/dev/e1000 as noted below.
; The FreeBSD notice:
;   Copyright (c) 2001-2020, Intel Corporation
;   All rights reserved.
;
;   Redistribution and use in source and binary forms, with or without
;   modification, are permitted provided that the following conditions are met:
;
;   1. Redistributions of source code must retain the above copyright notice,
;   this list of conditions and the following disclaimer.
;
;   2. Redistributions in binary form must reproduce the above copyright
;   notice, this list of conditions and the following disclaimer in the
;   documentation and/or other materials provided with the distribution.
;
;   3. Neither the name of the Intel Corporation nor the names of its
;   contributors may be used to endorse or promote products derived from
;   this software without specific prior written permission.
;
;   THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
;   AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
;   IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
;   ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT OWNER OR CONTRIBUTORS BE
;   LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
;   CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
;   SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
;   INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
;   CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
;   ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
;   POSSIBILITY OF SUCH DAMAGE.
; ============================================================================

%define CTRL        0x0000
%define STATUS      0x0008
%define STRAP       0x000C              ; read-only; written with a config read to order it (see reset)
%define CTRL_EXT    0x0018
%define MDIC        0x0020
%define FEXTNVM3    0x003C
%define ICR         0x00C0
%define IMC         0x00D8
%define RCTL        0x0100
%define TCTL        0x0400
%define TIPG        0x0410
%define EXTCNF_CTRL 0x0F00
%define KABGTXD     0x3004
%define RDBAL       0x2800
%define RDBAH       0x2804
%define RDLEN       0x2808
%define RDH         0x2810
%define RDT         0x2818
%define RXDCTL      0x2828
%define TDBAL       0x3800
%define TDBAH       0x3804
%define TDLEN       0x3808
%define TDH         0x3810
%define TDT         0x3818
%define MTA         0x5200
%define RAL0        0x5400
%define RAH0        0x5404
%define H2ME        0x5B50
%define FWSM        0x5B54
%define FEXTNVM11   0x5BBC

; bits
%define CTRL_LRST       (1 << 3)
%define CTRL_SLU        (1 << 6)
%define CTRL_FRCSPD     (1 << 11)
%define CTRL_FRCDPLX    (1 << 12)
%define CTRL_LANPHYPC_OVR (1 << 16)
%define CTRL_LANPHYPC_VAL (1 << 17)
%define CTRL_RST        (1 << 26)
%define CTRL_VME        (1 << 30)
%define CTRL_PHY_RST    (1 << 31)
%define CTRL_EXT_LPCD   (1 << 2)
%define CTRL_EXT_FORCE_SMBUS (1 << 11)
%define MDIC_OP_READ    (1 << 27)
%define MDIC_OP_WRITE   (1 << 26)
%define MDIC_READY      (1 << 28)
%define MDIC_ERROR      (1 << 30)
%define EXTCNF_SWFLAG   (1 << 5)
%define FWSM_RSPCIPHY   (1 << 6)
%define FWSM_ULP_CFG_DONE (1 << 10)
%define FWSM_FW_VALID   (1 << 15)
%define H2ME_ULP        (1 << 11)
%define H2ME_ENFORCE    (1 << 12)
%define FEXTNVM11_MULR  (1 << 13)       ; DISABLE_MULR_FIX
%define KABGTXD_BGSQLBIAS 0x00050000
%define RCTL_EN         (1 << 1)
%define RCTL_BAM        (1 << 15)
%define RCTL_SECRC      (1 << 26)
%define TCTL_EN         (1 << 1)
%define TCTL_PSP        (1 << 3)
%define TCTL_RTLC       (1 << 24)       ; retransmit on late collision
%define TCTL_CT         (0x0F << 4)     ; collision threshold 15
%define TCTL_COLD       (63 << 12)      ; collision distance 63
%define TIPG_VAL        0x00602008      ; IPGT 8 (copper), IPGR1 8, IPGR2 6
%define PCI_DESC_RING_STATUS 0xE4
%define FLUSH_DESC_REQUIRED  0x100

; per-device flags (see i219_ids)
%define F_SPT   2       ; Sunrise Point and later (every I219): FEXTNVM11 fix, ring flush before reset
%define F_ULP   4       ; may be in ULP: I218 (not LM2 / V2) and later; not I217

%define I219_CTRL_EXT_DRV_LOAD (1 << 28)
%define I219_PCI_NO_DMA ((1 << 10) | 2)
%define I219_PCI_DMA    (I219_PCI_NO_DMA | 4)
%define I219_BAR_SIZE   0x6000

section .text
i219_init:
    sub     rsp, 8
    mov     qword [rsp], 1
    lea     rdi, [rel i219_probe]
    mov     rsi, rsp
    xor     edx, edx
    cmp     byte [rel net_boot_probe], 0
    sete    dl
    call    pci_driver_walk
    mov     rax, [rsp]
    add     rsp, 8
    ret

; PCI visitor. Keep looking after a failed matching controller.
i219_probe:
    xor     eax, eax
    cmp     si, 0x8086
    jne     .done
    shr     esi, 16
    lea     rcx, [rel i219_ids]
.match:
    movzx   r8d, word [rcx]
    test    r8d, r8d
    jz      .done
    cmp     r8d, esi
    je      .found
    add     rcx, 4
    jmp     .match
.found:
    push    rbx
    push    r12
    push    r13
    push    r14
    push    r15
    sub     rsp, 16
    mov     r12, rdx                   ; First saved diagnostic.
    movzx   r13d, word [rcx + 2]       ; PCH generation flags.
    mov     r15d, edi                  ; PCI BDF.
    mov     esi, PCI_CMD
    call    i219_cfg_rd
    mov     [rsp], ax
    and     eax, ~6
    or      eax, 1 << 10
    mov     edx, eax
    call    i219_pci_command

    call    i219_pci_wake
    mov     edi, r15d
    xor     esi, esi
    call    pci_memory_bar
    lea     rbx, [rel i219_bad_bar]
    test    rax, rax
    jz      .disable
    cmp     rdx, I219_BAR_SIZE
    jb      .disable
    mov     r14, rax
    mov     edx, I219_PCI_NO_DMA
    call    i219_pci_command
    cmp     dword [r14 + STATUS], -1
    lea     rbx, [rel i219_no_response]
    je      .disable

    ; Keep the firmware MAC as a fallback if the MAC reset loses it.
    mov     eax, [r14 + RAL0]
    mov     [rsp + 8], eax
    mov     ax, [r14 + RAH0]
    mov     [rsp + 12], ax
    mov     dword [r14 + IMC], -1
    mov     eax, [r14 + ICR]
    mov     dword [r14 + RCTL], 0
    mov     dword [r14 + TCTL], TCTL_PSP
    mov     eax, [r14 + STATUS]
    mov     edi, 10
    call    i219_mdelay

    test    r13d, F_SPT
    jz      .phy
    or      dword [r14 + FEXTNVM11], FEXTNVM11_MULR
    call    i219_flush_rings
.phy:
    call    i219_pch_phy_wake
    call    i219_swflag_get
    test    eax, eax
    lea     rbx, [rel i219_phy_busy]
    jnz     .stop
    call    i219_cfg_order
    mov     eax, [r14 + CTRL]
    and     eax, ~CTRL_PHY_RST
    or      eax, CTRL_RST
    mov     [r14 + CTRL], eax
    mov     edi, 20
    call    i219_mdelay
    call    i219_cfg_order
    mov     ecx, 100
    mov     edi, 1
.reset_wait:
    test    dword [r14 + CTRL], CTRL_RST
    jz      .reset_done
    call    i219_mdelay
    dec     ecx
    jnz     .reset_wait
    call    i219_swflag_put
    lea     rbx, [rel i219_reset_timeout]
    jmp     .stop
.reset_done:
    call    i219_swflag_put
    or      dword [r14 + KABGTXD], KABGTXD_BGSQLBIAS
    and     dword [r14 + CTRL_EXT], ~CTRL_EXT_FORCE_SMBUS
    mov     dword [r14 + IMC], -1
    mov     eax, [r14 + ICR]
    mov     eax, [r14 + CTRL]
    and     eax, ~(CTRL_LRST | CTRL_FRCSPD | CTRL_FRCDPLX | CTRL_PHY_RST | CTRL_VME | CTRL_LANPHYPC_OVR)
    or      eax, CTRL_SLU
    mov     [r14 + CTRL], eax
    mov     edi, 20
    call    i219_mdelay

    mov     eax, [r14 + RAL0]
    movzx   ecx, word [r14 + RAH0]
    call    i219_valid_mac
    jnc     .mac
    mov     eax, [rsp + 8]
    movzx   ecx, word [rsp + 12]
    call    i219_valid_mac
    lea     rbx, [rel i219_bad_mac]
    jc      .stop
.mac:
    mov     [rel nic_mac], eax
    mov     [rel nic_mac + 4], cx
    xor     ecx, ecx
.multicast:
    mov     dword [r14 + MTA + rcx * 4], 0
    inc     ecx
    cmp     ecx, 32
    jb      .multicast
    mov     rbx, r14
    call    intel_prepare_rings
    test    rax, rax
    jz      .enable
    mov     rbx, rax
    jmp     .stop
.enable:
    mov     dword [r14 + TIPG], TIPG_VAL
    or      dword [r14 + CTRL_EXT], I219_CTRL_EXT_DRV_LOAD
    mfence
    mov     edx, I219_PCI_DMA
    call    i219_pci_command
    mov     dword [r14 + TCTL], TCTL_EN | TCTL_PSP | TCTL_RTLC | TCTL_CT | TCTL_COLD
    mov     dword [r14 + RCTL], RCTL_EN | RCTL_BAM | RCTL_SECRC
    mov     [rel nic_bdf], r15d
    mov     [rel nic_mmio], r14
    mov     qword [r12], 0
    mov     eax, 1
    jmp     .return
.stop:
    mov     dword [r14 + IMC], -1
    mov     dword [r14 + RCTL], 0
    mov     dword [r14 + TCTL], 0
    mov     eax, [r14 + STATUS]
.disable:
    movzx   edx, word [rsp]
    and     edx, ~4                    ; Do not restore firmware DMA.
    call    i219_pci_command
    cmp     qword [r12], 1
    jne     .failed
    mov     [r12], rbx
.failed:
    xor     eax, eax
.return:
    add     rsp, 16
    pop     r15
    pop     r14
    pop     r13
    pop     r12
    pop     rbx
.done:
    ret

i219_release_control:
    and     dword [rax + CTRL_EXT], ~I219_CTRL_EXT_DRV_LOAD
    ret

i219_pci_command:
    mov     edi, r15d
    mov     esi, PCI_CMD
    jmp     pci_config_write16

; Walk the conventional PCI capability chain and restore D0 when needed.
i219_pci_wake:
    push    rbx
    mov     esi, PCI_CMD
    call    i219_cfg_rd
    test    eax, 1 << 20               ; Status.Capabilities List.
    jz      .done
    mov     esi, 0x34
    call    i219_cfg_rd
    mov     ebx, 48
.next:
    movzx   esi, al
    and     esi, 0xFC
    cmp     esi, 0x40
    jb      .done
    call    i219_cfg_rd
    cmp     al, 1
    je      .pm
    shr     eax, 8
    dec     ebx
    jnz     .next
    jmp     .done
.pm:
    cmp     esi, 0xF8
    ja      .done
    add     esi, 4
    call    i219_cfg_rd
    test    eax, 3
    jz      .done
    movzx   edx, ax
    and     edx, ~0x8003               ; Do not acknowledge PME_Status.
    mov     edi, r15d
    call    pci_config_write16
    mov     edi, 10
    call    i219_mdelay
    mov     esi, PCI_CMD
    call    i219_cfg_rd
    mov     edx, eax
    and     edx, ~6
    or      edx, 1 << 10
    call    i219_pci_command
.done:
    pop     rbx
    ret

; i219_flush_rings follows FreeBSD em_flush_desc_rings with owned DMA
; buffers. Both firmware rings are replaced before enabling bus mastering.
i219_flush_rings:
    mov     esi, PCI_DESC_RING_STATUS
    call    i219_cfg_rd
    test    eax, FLUSH_DESC_REQUIRED
    jz      .done
    cmp     dword [r14 + TDLEN], 0
    je      .done
    lea     rdi, [rel i219_flush_tx]
    lea     rax, [rel i219_flush_data]
    mov     [rdi], rax
    mov     dword [rdi + 8], 512 | (2 << 24)
    mov     dword [rdi + 12], 0
    mov     [r14 + TDBAL], edi
    mov     dword [r14 + TDBAH], 0
    mov     dword [r14 + TDLEN], RING_BYTES
    mov     dword [r14 + TDH], 0
    mov     dword [r14 + TDT], 0
    lea     rax, [rel i219_flush_rx]
    mov     [r14 + RDBAL], eax
    mov     dword [r14 + RDBAH], 0
    mov     dword [r14 + RDLEN], RING_BYTES
    mov     dword [r14 + RDH], 0
    mov     dword [r14 + RDT], 0
    mfence
    mov     edx, I219_PCI_DMA
    call    i219_pci_command
    mov     dword [r14 + TCTL], TCTL_PSP | TCTL_EN
    mov     dword [r14 + TDT], 1
    mov     edi, 250
    call    i219_udelay
    mov     esi, PCI_DESC_RING_STATUS
    call    i219_cfg_rd
    test    eax, FLUSH_DESC_REQUIRED
    jz      .quiesce
    mov     edi, 150
    call    i219_udelay
    mov     eax, [r14 + RXDCTL]
    and     eax, 0xFFFFC000
    or      eax, 0x1F | (1 << 8) | (1 << 24)
    mov     [r14 + RXDCTL], eax
    mov     dword [r14 + RCTL], RCTL_EN
    call    i219_udelay
.quiesce:
    mov     dword [r14 + RCTL], 0
    mov     dword [r14 + TCTL], TCTL_PSP
    mov     eax, [r14 + STATUS]
    mov     edx, I219_PCI_NO_DMA
    call    i219_pci_command
.done:
    ret

; PHY helpers use r14 for MMIO, r13d for family flags, and r15d for BDF.
i219_mdelay:
    push    rdi
    imul    edi, 1000
    call    i219_udelay
    pop     rdi
    ret

i219_udelay:
    push    rax
    push    rcx
    push    rdx
    push    rdi
    sub     rsp, 8
    imul    rdi, 1000
    call    timer_ns
    add     rdi, rax
.wait:
    pause
    call    timer_ns
    cmp     rax, rdi
    jb      .wait
    add     rsp, 8
    pop     rdi
    pop     rdx
    pop     rcx
    pop     rax
    ret

i219_cfg_rd:
    push    rdx
    mov     edi, r15d
    call    pci_config_read32
    pop     rdx
    ret

i219_cfg_order:
    push    rsi
    xor     esi, esi
    call    i219_cfg_rd
    mov     [r14 + STRAP], eax
    pop     rsi
    ret

i219_mdic_rd:
    push    rcx
    push    rdx
    mov     eax, edi
    and     eax, 0x1F
    shl     eax, 16
    mov     edx, esi
    and     edx, 0x1F
    shl     edx, 21
    or      eax, edx
    or      eax, MDIC_OP_READ
    jmp     i219_mdic_go
i219_mdic_wr:                                ; edx = value; eax 0 or -1
    push    rcx
    push    rdx
    movzx   eax, dx
    mov     ecx, edi
    and     ecx, 0x1F
    shl     ecx, 16
    or      eax, ecx
    mov     ecx, esi
    and     ecx, 0x1F
    shl     ecx, 21
    or      eax, ecx
    or      eax, MDIC_OP_WRITE
i219_mdic_go:
    mov     [r14 + MDIC], eax
    mov     edx, 2000                   ; 2000 x 50 us = 100 ms
.p: push    rdi
    mov     edi, 50
    call    i219_udelay
    pop     rdi
    mov     eax, [r14 + MDIC]
    test    eax, MDIC_READY
    jnz     .done
    dec     edx
    jnz     .p
    mov     eax, -1
    jmp     .ret
.done:
    test    eax, MDIC_ERROR
    jz      .ok
    mov     eax, -1
    jmp     .ret
.ok:movzx   eax, ax
.ret:
    push    rdi                         ; 100 us between MDIC transactions, so the next one cannot
    mov     edi, 100                    ; return this one's data (FreeBSD does this on 82579 only;
    call    i219_udelay                      ; the longer gap here is harmless)
    pop     rdi
    pop     rdx
    pop     rcx
    ret

; ---------------------------------------------------------------------------
; SWFLAG (EXTCNF_CTRL bit 5): the software / firmware semaphore for the PHY
; (FreeBSD e1000_acquire_swflag_ich8lan: up to 100 ms to see it free, then up to 1 s to be granted it)
; eax = 0 held, -1 not
; ---------------------------------------------------------------------------
i219_swflag_get:
    push    rcx
    push    rdi
    mov     edi, 1
    mov     ecx, 100                    ; up to 100 ms for someone else to let go
.w1:mov     eax, [r14 + EXTCNF_CTRL]
    test    eax, EXTCNF_SWFLAG
    jz      .take
    call    i219_mdelay
    dec     ecx
    jnz     .w1
    jmp     .no
.take:
    or      eax, EXTCNF_SWFLAG
    mov     [r14 + EXTCNF_CTRL], eax
    mov     ecx, 1000                   ; up to 1 s for the hardware to grant it
.w2:mov     eax, [r14 + EXTCNF_CTRL]
    test    eax, EXTCNF_SWFLAG
    jnz     .yes
    call    i219_mdelay
    dec     ecx
    jnz     .w2
    and     dword [r14 + EXTCNF_CTRL], ~EXTCNF_SWFLAG
.no:mov     eax, -1
    jmp     .r
.yes:
    xor     eax, eax
.r: pop     rdi
    pop     rcx
    ret

i219_swflag_put:
    push    rax
    mov     eax, [r14 + EXTCNF_CTRL]
    test    eax, EXTCNF_SWFLAG
    jz      .r
    and     eax, ~EXTCNF_SWFLAG
    mov     [r14 + EXTCNF_CTRL], eax
.r: pop     rax
    ret

; Test both PHY ID words with SWFLAG held.
i219_phy_ok:
    push    rcx
    push    rsi
    push    rdi
    mov     ecx, 2
.try:
    mov     esi, 2
    mov     edi, 2
    call    i219_mdic_rd
    cmp     eax, 0xFFFF
    jae     .next
    mov     edi, 3
    call    i219_mdic_rd
    cmp     eax, 0xFFFF
    jb      .found
.next:
    dec     ecx
    jnz     .try
    xor     eax, eax
    jmp     .done
.found:
    mov     eax, 1
.done:
    pop     rdi
    pop     rsi
    pop     rcx
    ret

i219_lanphypc_toggle:                         ; FreeBSD e1000_toggle_lanphypc_pch_lpt (LPT and later)
    push    rax
    push    rcx
    push    rdi
    mov     eax, [r14 + FEXTNVM3]       ; PHY config counter: 50 ms
    and     eax, ~0x0C000000
    or      eax, 0x08000000
    mov     [r14 + FEXTNVM3], eax
    mov     eax, [r14 + CTRL]
    or      eax, CTRL_LANPHYPC_OVR
    and     eax, ~CTRL_LANPHYPC_VAL
    mov     [r14 + CTRL], eax
    mov     ecx, [r14 + STATUS]         ; flush
    mov     edi, 1
    call    i219_mdelay
    and     eax, ~CTRL_LANPHYPC_OVR
    mov     [r14 + CTRL], eax
    mov     ecx, [r14 + STATUS]
    mov     ecx, 21
    mov     edi, 5
.w: call    i219_mdelay
    test    dword [r14 + CTRL_EXT], CTRL_EXT_LPCD
    jnz     .d
    dec     ecx
    jnz     .w
.d: mov     edi, 30
    call    i219_mdelay
    pop     rdi
    pop     rcx
    pop     rax
    ret

i219_smbus_unforce:                          ; ME absent: SMBus mode off in the PHY, then the MAC
    push    rax                         ; (SWFLAG held; FreeBSD e1000_phy_is_accessible_pchlan)
    push    rdx
    push    rsi
    push    rdi
    mov     esi, 1                      ; CV_SMB_CTRL = PHY page 769 register 23, address 1
    mov     edi, 0x1F                   ; page select: page << 5
    mov     edx, 769 << 5
    call    i219_mdic_wr
    mov     edi, 23
    call    i219_mdic_rd
    cmp     eax, -1
    je      .mac
    mov     edx, eax
    and     edx, ~1                     ; CV_SMB_CTRL_FORCE_SMBUS
    call    i219_mdic_wr
.mac:
    and     dword [r14 + CTRL_EXT], ~CTRL_EXT_FORCE_SMBUS
    pop     rdi
    pop     rsi
    pop     rdx
    pop     rax
    ret

i219_pch_phy_wake:                            ; FreeBSD e1000_disable_ulp_lpt_lp (ME branch) and
    push    rax                         ; e1000_init_phy_workarounds_pchlan
    push    rbx
    push    rcx
    push    rdi
    mov     ebx, [r14 + FWSM]
    test    r13d, F_ULP
    jz      .phy
    test    ebx, FWSM_FW_VALID
    jz      .phy
    mov     eax, [r14 + H2ME]
    and     eax, ~H2ME_ULP
    or      eax, H2ME_ENFORCE
    mov     [r14 + H2ME], eax
    xor     ecx, ecx
    mov     edi, 10
.ulp:
    test    dword [r14 + FWSM], FWSM_ULP_CFG_DONE
    jz      .ulpd
    call    i219_mdelay
    inc     ecx
    cmp     ecx, 250
    jb      .ulp
.ulpd:
    and     dword [r14 + H2ME], ~H2ME_ENFORCE
.phy:
    call    i219_swflag_get
    test    eax, eax
    jnz     .out0
    call    i219_phy_ok
    test    eax, eax
    jnz     .ok
    or      dword [r14 + CTRL_EXT], CTRL_EXT_FORCE_SMBUS
    mov     edi, 50
    call    i219_mdelay
    call    i219_phy_ok
    test    eax, eax
    jnz     .ok
    mov     ecx, 31                     ; PHY reset blocked by the ME? (RSPCIPHY clear)
    mov     edi, 10
.blk:
    test    dword [r14 + FWSM], FWSM_RSPCIPHY
    jnz     .tog
    call    i219_mdelay
    dec     ecx
    jnz     .blk
    jmp     .out
.tog:
    call    i219_lanphypc_toggle
    call    i219_phy_ok
    test    eax, eax
    jnz     .ok
    and     dword [r14 + CTRL_EXT], ~CTRL_EXT_FORCE_SMBUS
    call    i219_phy_ok
    test    eax, eax
    jnz     .ok
    jmp     .out
.ok:
    test    ebx, FWSM_FW_VALID
    jnz     .out
    call    i219_smbus_unforce
.out:
    call    i219_swflag_put
.out0:
    pop     rdi
    pop     rcx
    pop     rbx
    pop     rax
    ret

; eax:ecx = first four and last two MAC bytes respectively.
i219_valid_mac:
    test    al, 1
    jnz     .invalid
    mov     edx, eax
    or      edx, ecx
    jz      .invalid
    clc
    ret
.invalid:
    stc
    ret

section .rodata
i219_driver: db "Driver: Intel I217/I218/I219", 10, 0
i219_bad_bar: db "Intel PCH Ethernet BAR0 is outside the mapped PCI MMIO range.", 10, 0
i219_no_response: db "Intel PCH Ethernet registers did not respond.", 10, 0
i219_phy_busy: db "Intel PCH Ethernet PHY semaphore is busy.", 10, 0
i219_reset_timeout: db "Intel PCH Ethernet reset timed out.", 10, 0
i219_bad_mac: db "Intel PCH Ethernet has no valid station MAC.", 10, 0

align 4
; device id, flags. Every id is an E1000_DEV_ID_PCH_* define of FreeBSD's e1000_hw.h, with the
; same family split as FreeBSD's e1000_set_mac_type; the names match the PCI ID database.
i219_ids:
    ; Lynx Point (8 series): I217, I218
    dw 0x153A, 0                         ; I217-LM
    dw 0x153B, 0                         ; I217-V
    dw 0x155A, F_ULP                     ; I218-LM (LPT-LP)
    dw 0x1559, F_ULP                     ; I218-V (LPT-LP)
    dw 0x15A0, 0                         ; I218-LM2
    dw 0x15A1, 0                         ; I218-V2
    dw 0x15A2, F_ULP                     ; I218-LM3 (Wildcat Point)
    dw 0x15A3, F_ULP                     ; I218-V3
    ; I219: Sunrise Point (100/200 series), Lewisburg
    dw 0x156F, F_SPT | F_ULP             ; I219-LM
    dw 0x1570, F_SPT | F_ULP             ; I219-V
    dw 0x15B7, F_SPT | F_ULP             ; I219-LM2
    dw 0x15B8, F_SPT | F_ULP             ; I219-V2
    dw 0x15B9, F_SPT | F_ULP             ; I219-LM3 (Lewisburg)
    dw 0x15D7, F_SPT | F_ULP             ; I219-LM4
    dw 0x15D8, F_SPT | F_ULP             ; I219-V4
    dw 0x15E3, F_SPT | F_ULP             ; I219-LM5
    dw 0x15D6, F_SPT | F_ULP             ; I219-V5
    ; Cannon Point (300 series: Q370 / B360 / H370 / Z390, e.g. ThinkCentre M920)
    dw 0x15BD, F_SPT | F_ULP             ; I219-LM6
    dw 0x15BE, F_SPT | F_ULP             ; I219-V6
    dw 0x15BB, F_SPT | F_ULP             ; I219-LM7
    dw 0x15BC, F_SPT | F_ULP             ; I219-V7
    ; Ice Point, Comet Point (400 series), Tiger Point (500 series)
    dw 0x15DF, F_SPT | F_ULP             ; I219-LM8
    dw 0x15E0, F_SPT | F_ULP             ; I219-V8
    dw 0x15E1, F_SPT | F_ULP             ; I219-LM9
    dw 0x15E2, F_SPT | F_ULP             ; I219-V9
    dw 0x0D4E, F_SPT | F_ULP             ; I219-LM10
    dw 0x0D4F, F_SPT | F_ULP             ; I219-V10
    dw 0x0D4C, F_SPT | F_ULP             ; I219-LM11
    dw 0x0D4D, F_SPT | F_ULP             ; I219-V11
    dw 0x0D53, F_SPT | F_ULP             ; I219-LM12
    dw 0x0D55, F_SPT | F_ULP             ; I219-V12
    dw 0x15FB, F_SPT | F_ULP             ; I219-LM13
    dw 0x15FC, F_SPT | F_ULP             ; I219-V13
    dw 0x15F9, F_SPT | F_ULP             ; I219-LM14
    dw 0x15FA, F_SPT | F_ULP             ; I219-V14
    dw 0x15F4, F_SPT | F_ULP             ; I219-LM15
    dw 0x15F5, F_SPT | F_ULP             ; I219-V15
    ; Alder Point (600/700 series), Meteor Lake, Lunar Lake, Raptor Point, Arrow Lake, Panther Point
    dw 0x1A1E, F_SPT | F_ULP             ; I219-LM16
    dw 0x1A1F, F_SPT | F_ULP             ; I219-V16
    dw 0x1A1C, F_SPT | F_ULP             ; I219-LM17
    dw 0x1A1D, F_SPT | F_ULP             ; I219-V17
    dw 0x550A, F_SPT | F_ULP             ; I219-LM18
    dw 0x550B, F_SPT | F_ULP             ; I219-V18
    dw 0x550C, F_SPT | F_ULP             ; I219-LM19
    dw 0x550D, F_SPT | F_ULP             ; I219-V19
    dw 0x550E, F_SPT | F_ULP             ; I219-LM20
    dw 0x550F, F_SPT | F_ULP             ; I219-V20
    dw 0x5510, F_SPT | F_ULP             ; I219-LM21
    dw 0x5511, F_SPT | F_ULP             ; I219-V21
    dw 0x0DC7, F_SPT | F_ULP             ; I219-LM22
    dw 0x0DC8, F_SPT | F_ULP             ; I219-V22
    dw 0x0DC5, F_SPT | F_ULP             ; I219-LM23
    dw 0x0DC6, F_SPT | F_ULP             ; I219-V23
    dw 0x57A0, F_SPT | F_ULP             ; I219-LM24
    dw 0x57A1, F_SPT | F_ULP             ; I219-V24
    dw 0x57B3, F_SPT | F_ULP             ; I219-LM25
    dw 0x57B4, F_SPT | F_ULP             ; I219-V25
    dw 0x57B5, F_SPT | F_ULP             ; I219-LM26
    dw 0x57B6, F_SPT | F_ULP             ; I219-V26
    dw 0x57B7, F_SPT | F_ULP             ; I219-LM27
    dw 0x57B8, F_SPT | F_ULP             ; I219-V27
    dw 0x57B9, F_SPT | F_ULP             ; I219-LM29
    dw 0x57BA, F_SPT | F_ULP             ; I219-V29
    dw 0, 0

section .bss
alignb 128
i219_flush_tx: resb RING_BYTES
i219_flush_rx: resb RING_BYTES
i219_flush_data: resb 512
