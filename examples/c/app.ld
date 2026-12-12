OUTPUT_FORMAT(binary)
SECTIONS
{
    . = image_base;
    .image : { *(.entry) *(.text*) *(.rodata*) }
    .writable : { *(.data*) *(.bss*) *(COMMON) }
    /DISCARD/ : { *(.comment) *(.note*) *(.eh_frame*) }
    ASSERT(SIZEOF(.writable) == 0, "Use stack storage for writable data")
    ASSERT(SIZEOF(.image) <= 65536, "Program exceeds 64 KiB")
}
