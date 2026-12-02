; Generic native UEFI handoff. No firmware services remain at kernel entry.
%define UEFI_KHDR_MAGIC 0x3149464555534f42 ; "BOSUEFI1"
%define HANDOFF_MAGIC   0x31464f48534f4d42 ; "BMOSHOF1"
%define UEFI_HANDOFF_VERSION 1
%define HO_MAGIC       0
%define HO_VERSION     8
%define HO_STRUCT_SIZE 12
%define HO_MBI_PTR     16
%define HO_RSDP        24
%define HO_SIZEOF      32
%define HO_OFF_MBI     0x100
%define HO_OFF_MODULE  0x200
%define HO_OFF_UEFI_MMAP 0x1000
%define HO_UEFI_MMAP_CAP 0x10000
%define HO_OFF_MB_MMAP 0x11000
%define HO_MB_MMAP_CAP 0xc000
%define HO_REGION_PAGES 32
