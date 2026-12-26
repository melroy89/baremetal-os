; Class drivers available to the xHCI controller.
bits 64
%include "kernel_config.inc"

global xhci_classes

section .rodata
align 8
xhci_classes:
%if CONFIG_USB_KEYBOARD
    extern hid_probe, hid_start, hid_complete, hid_room
    dq hid_probe, hid_start, hid_complete, hid_room
%endif
%if CONFIG_USB_ECM
    extern ecm_probe, ecm_start, ecm_complete, ecm_room
    dq ecm_probe, ecm_start, ecm_complete, ecm_room
%endif
    dq 0, 0, 0, 0

section .note.GNU-stack noalloc noexec nowrite progbits
