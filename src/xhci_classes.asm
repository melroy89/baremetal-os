; Class drivers available to the xHCI controller.
bits 64

extern hid_probe, hid_start, hid_complete, hid_room
global xhci_classes

section .rodata
align 8
xhci_classes:
    dq hid_probe, hid_start, hid_complete, hid_room
    dq 0, 0, 0, 0

section .note.GNU-stack noalloc noexec nowrite progbits
