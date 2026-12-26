; Internal xHCI class interface. The device pointer is opaque to class drivers
; except for D_PRIV, the zero-initialized class-owned bytes in each device.
;
; The controller calls probe(dev, descriptors, length) after enumeration.
; Probe returns zero to claim, one to decline or -1 on failed configuration.
; The controller calls start(dev) after enumeration and
; complete(dev, endpoint index, completion code, bytes, buffer) for transfers.
; room() returns nonzero when the driver can accept another completion.
;
; xhci_control(dev, setup, DMA buffer, length, direction): startup only.
; xhci_configure(dev, endpoint table, count, configuration): startup only.
; A positive interval selects interrupt-IN. XHCI_BULK selects bulk IN/OUT.
; xhci_bulk_submit(dev, index, aligned buffer, length) submits one transfer.
; Each driver must wait for completion before reusing a buffer or endpoint.
; xhci_submit(dev, endpoint index): arm a transfer into the controller buffer.
; xhci_recover(dev, endpoint index, clear_halt): enqueue asynchronous recovery.
%define XHCI_MAX_EP     2
%define XHCI_BULK       -1
%define XHCI_EPT_DCI    0
%define XHCI_EPT_MPS    4
%define XHCI_EPT_INTV   8
%define XHCI_EPT_SIZE   12

%define XHCI_CLASS_PROBE    0
%define XHCI_CLASS_START    8
%define XHCI_CLASS_COMPLETE 16
%define XHCI_CLASS_ROOM     24
%define XHCI_CLASS_SIZE     32

%define D_PRIV          0xC0
%define XHCI_DEV_SIZE   0x100
