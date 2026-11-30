%define FAT_BITMAP_SHIFT (PAGE_SHIFT + 3)
%define FAT_BITMAP_BITS (1 << FAT_BITMAP_SHIFT)
%define FAT_BITMAP_PAGES (1 << (28 - FAT_BITMAP_SHIFT))
%define FAT_RANGE_TABLE_SHIFT (PAGE_SHIFT - 3)
%define FAT_RANGE_TABLE_ENTRIES (1 << FAT_RANGE_TABLE_SHIFT)
%define FAT_RANGE_TABLES (FAT_BITMAP_PAGES / FAT_RANGE_TABLE_ENTRIES)
%define FAT_RANGE_INLINE_BITMAPS 8

struc fat_bitmap_ref
    .page:  resq 1
    .index: resd 1
    alignb 8
endstruc

struc fat_range
    .volume:       resq 1
    .next_sector:  resq 1
    .sectors_left: resd 1
    .next_cluster: resd 1
    .last_bitmap:  resq 1
    .last_index:   resd 1
    alignb 8
    .inline:       resb FAT_RANGE_INLINE_BITMAPS * fat_bitmap_ref_size
    .tables:       resq FAT_RANGE_TABLES
endstruc

struc user_fat_handle
    .range:  resb fat_range_size
    .offset: resq 1
    .size:   resq 1
    .cached: resb 1
    .sector: resb BLOCK_SIZE
    alignb 8
endstruc
