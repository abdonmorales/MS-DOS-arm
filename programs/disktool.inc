// SPDX-License-Identifier: MIT
// Shared by the disk repair tools (UNDELETE, SCANDISK, DEFRAG): drive
// selection, the FAT held in memory with sector-wise write-back, directory
// sectors, long names. Include after lib.inc, fatlib.inc and cds.inc.
//
// Raw writes go through the kernel's sector cache (IOCTL 440Dh 0841h), so
// it sees the same bytes. What it keeps besides (the directory walk cache
// and the free-cluster hint) is dropped by IOCTL 0840h: dt_sync.

.equ DT_DIR_BYTES, 0x200000         // 65,536 entries, the FAT limit
.equ DT_EOC, 0x0fffffff             // values in the in-memory FAT
.equ DT_BAD, 0x0ffffff7
.equ DT_IOBYTES, 0x80000            // at least one cluster (128 x 4096)

.macro ldg reg, name
    adrp \reg, \name
    ldr \reg, [\reg, :lo12:\name]
.endm
.macro stg reg, name
    adrp x16, \name
    str \reg, [x16, :lo12:\name]
.endm

.section .text

// x0 = bytes. Returns zeroed memory, or ends the program.
dt_alloc:
    enter
    mov x19, x0
    dos 0x48
    cbnz x1, dt_no_memory
    mov x20, x0
    address x9, dt_allocs
    ldg x10, dt_nallocs
    str x20, [x9, x10, lsl #3]
    add x10, x10, #1
    stg x10, dt_nallocs
    mov x0, x20
    mov x1, x19
    bl dt_zero
    mov x0, x20
    leave
dt_no_memory:
    address x0, dt_msg_memory
    bl eputs
    ldg x0, dt_memory_code
    b exit

dt_free_all:
    enter
1:
    ldg x10, dt_nallocs
    cbz x10, 2f
    sub x10, x10, #1
    stg x10, dt_nallocs
    address x9, dt_allocs
    ldr x0, [x9, x10, lsl #3]
    dos 0x49
    b 1b
2:
    leave

// x0 = buffer, x1 = bytes.
dt_zero:
    cbz x1, 3f
1:
    cmp x1, #8
    b.lo 2f
    str xzr, [x0], #8
    sub x1, x1, #8
    cbnz x1, 1b
    ret
2:
    strb wzr, [x0], #1
    subs x1, x1, #1
    b.ne 2b
3:
    ret

// x0 = source, x1 = destination, x2 = bytes.
dt_copy:
1:
    cbz x2, 2f
    ldrb w3, [x0], #1
    strb w3, [x1], #1
    sub x2, x2, #1
    b 1b
2:
    ret

// x0 = drive letter ('A'..'Z'). Refuses what the tools cannot work on.
// Returns x0 = 0, or 1 after printing why.
dt_select:
    enter
    sub x19, x0, #'A'
    cmp x19, #26
    b.hs 8f
    bl cds_init
    ldg x9, cds_count
    cmp x19, x9
    b.hs 8f
    mov x0, x19
    bl cds_entry
    ldr x2, [x0, #DRV_ASSIGN]
    cbnz x2, 7f
    ldr x2, [x0, #DRV_FLAGS]
    tbnz x2, #1, 7f
    tbnz x2, #2, 7f
    tbz x2, #0, 8f
    add x2, x19, #1
    address x9, fl_drive
    str x2, [x9]
    bl fl_init
    cbnz x1, 6f
    flp x2, FL_TYPE
    cbz x2, 6f
    flp x2, FL_CLUSTERS
    cbz x2, 6f
    mov x0, #0
    leave
6:
    address x0, dt_msg_not_fat
    bl puts
    mov x0, #1
    leave
7:
    address x0, dt_msg_subst
    bl puts
    mov x0, #1
    leave
8:
    address x0, dt_msg_drive
    bl puts
    mov x0, #1
    leave

// Geometry, buffers and the first FAT of the selected drive.
// Returns x0 = 0, or 1 after printing why.
dt_setup:
    enter
.macro dtgeo field, name
    flp x2, \field
    stg x2, \name
.endm
    dtgeo FL_BPS, g_bps
    dtgeo FL_SPC, g_spc
    dtgeo FL_TYPE, g_type
    dtgeo FL_DATA, g_data
    dtgeo FL_CLUSTERS, g_nclus
    dtgeo FL_FAT_START, g_fat_start
    dtgeo FL_FAT_SECTORS, g_fat_secs
    dtgeo FL_FATS, g_nfats
    dtgeo FL_ROOT_START, g_root_start
    dtgeo FL_ROOT_ENTRIES, g_root_entries
    dtgeo FL_ROOT_CLUSTER, g_root_cluster
    dtgeo FL_TOTAL, g_total
    ldg x19, g_bps
    ldg x20, g_spc
    mul x2, x19, x20
    stg x2, g_cb
    ldg x21, g_nclus
    add x21, x21, #2
    stg x21, g_maxc
    ldg x2, g_root_entries
    lsl x2, x2, #5
    add x2, x2, x19
    sub x2, x2, #1
    udiv x2, x2, x19
    stg x2, g_root_secs
    ldg x22, g_fat_secs
    mul x22, x22, x19           // bytes of one FAT
    mov x2, #0xff0000
    cmp x22, x2
    b.hi dt_no_memory
    add x0, x22, #8
    bl dt_alloc
    stg x0, g_fat_raw
    lsl x0, x21, #2
    add x0, x0, #8
    bl dt_alloc
    stg x0, g_fat
    ldg x0, g_fat_secs
    bl dt_alloc
    stg x0, g_fat_dirty
    mov x0, #DT_DIR_BYTES
    add x0, x0, #8192
    bl dt_alloc
    stg x0, g_dir
    mov x0, #(8 * (DT_DIR_BYTES / 512 + 1))
    bl dt_alloc
    stg x0, g_dir_secs
    mov x0, #DT_IOBYTES
    bl dt_alloc
    stg x0, g_io
    bl dt_fat_reload
    cbnz x0, 1f
    mov x0, #0
    leave
1:
    address x0, dt_msg_read
    bl puts
    mov x0, #1
    leave

// Re-reads the first FAT (the one the kernel uses). Returns x0 = 0 / 1.
dt_fat_reload:
    enter
    mov x0, #0
    ldg x1, g_fat_raw
    bl dt_fat_read
    cbnz x0, 9f
    bl dt_fat_decode
    ldg x0, g_fat_dirty
    ldg x1, g_fat_secs
    bl dt_zero
    mov x0, #0
9:
    leave

// x0 = FAT copy, x1 = buffer. Returns x0 = 0 / 1.
dt_fat_read:
    enter
    mov x19, x0
    mov x20, x1
    ldg x21, g_fat_secs
    ldg x2, g_fat_start
    madd x19, x19, x21, x2
    mov x22, #0
1:
    cmp x22, x21
    b.hs 3f
    sub x23, x21, x22
    cmp x23, #64
    mov x2, #64
    csel x23, x2, x23, hi
    add x0, x19, x22
    mov x1, x23
    ldg x2, g_bps
    madd x2, x22, x2, x20
    bl fl_read
    cbnz x1, 2f
    add x22, x22, x23
    b 1b
2:
    mov x0, #1
    leave
3:
    mov x0, #0
    leave

// Decodes g_fat_raw into g_fat: 0 free, 2.. next cluster, DT_BAD, DT_EOC.
dt_fat_decode:
    ldg x9, g_fat_raw
    ldg x10, g_fat
    ldg x11, g_maxc
    ldg x12, g_type
    mov x13, #0
1:
    cmp x13, x11
    b.hs 9f
    cmp x12, #12
    b.eq 12f
    cmp x12, #16
    b.eq 16f
    ldr w0, [x9, x13, lsl #2]
    and w0, w0, #0x0fffffff
    mov w1, #0xfff7
    movk w1, #0x0fff, lsl #16
    b 3f
16:
    ldrh w0, [x9, x13, lsl #1]
    mov w1, #0xfff7
    b 3f
12:
    add x2, x13, x13, lsr #1
    ldrb w0, [x9, x2]
    add x2, x2, #1
    ldrb w1, [x9, x2]
    orr w0, w0, w1, lsl #8
    tbz x13, #0, 2f
    lsr w0, w0, #4
2:
    and w0, w0, #0xfff
    mov w1, #0xff7
3:
    cmp w0, w1
    b.lo 5f
    mov w2, #0xfff7
    movk w2, #0x0fff, lsl #16
    mov w3, #0xffff
    movk w3, #0x0fff, lsl #16
    csel w0, w2, w3, eq
5:
    str w0, [x10, x13, lsl #2]
    add x13, x13, #1
    b 1b
9:
    ret

// x0 = cluster. Returns x0 = its entry; DT_EOC outside the volume, so
// every chain walker stops.
dt_get:
    cmp x0, #2
    b.lo 1f
    ldg x9, g_maxc
    cmp x0, x9
    b.hs 1f
    ldg x9, g_fat
    ldr w0, [x9, x0, lsl #2]
    ret
1:
    mov x0, #0xffff
    movk x0, #0x0fff, lsl #16
    ret

// x0 = cluster, x1 = value: in memory; dt_flush writes it. Entries 0 and 1
// included (the media byte), nothing outside the FAT.
dt_set:
    ldg x9, g_maxc
    cmp x0, x9
    b.hs 9f
    ldg x9, g_fat
    str w1, [x9, x0, lsl #2]
    ldg x9, g_fat_raw
    ldg x10, g_type
    cmp x10, #12
    b.eq 12f
    cmp x10, #16
    b.eq 16f
    lsl x11, x0, #2
    ldr w2, [x9, x11]
    and w2, w2, #0xf0000000
    and w3, w1, #0x0fffffff
    orr w2, w2, w3
    str w2, [x9, x11]
    add x12, x11, #3
    b 5f
16:
    lsl x11, x0, #1
    strh w1, [x9, x11]
    add x12, x11, #1
    b 5f
12:
    add x11, x0, x0, lsr #1
    add x12, x11, #1
    ldrb w2, [x9, x11]
    ldrb w3, [x9, x12]
    orr w2, w2, w3, lsl #8
    and w4, w1, #0xfff
    tbz x0, #0, 1f
    and w2, w2, #0x000f
    orr w2, w2, w4, lsl #4
    b 2f
1:
    and w2, w2, #0xf000
    orr w2, w2, w4
2:
    strb w2, [x9, x11]
    lsr w2, w2, #8
    strb w2, [x9, x12]
5:
    ldg x13, g_bps
    ldg x14, g_fat_dirty
    mov w15, #1
    udiv x11, x11, x13
    strb w15, [x14, x11]
    udiv x12, x12, x13
    strb w15, [x14, x12]
9:
    ret

// Writes the changed FAT sectors to every copy. Returns x0 = 0 / 1.
dt_flush:
    enter
    ldg x19, g_nfats
    ldg x20, g_fat_secs
    ldg x21, g_bps
    ldg x22, g_fat_raw
    ldg x23, g_fat_dirty
    mov x24, #0                 // copy
1:
    cmp x24, x19
    b.hs 4f
    mov x25, #0
2:
    cmp x25, x20
    b.hs 3f
    ldrb w2, [x23, x25]
    cbz w2, 21f
    ldg x0, g_fat_start
    madd x0, x24, x20, x0
    add x0, x0, x25
    mov x1, #1
    madd x2, x25, x21, x22
    bl dt_write
    cbnz x0, 9f
21:
    add x25, x25, #1
    b 2b
3:
    add x24, x24, #1
    b 1b
4:
    mov x0, x23
    mov x1, x20
    bl dt_zero
    mov x0, #0
9:
    leave

// x0 = sector, x1 = count, x2 = buffer. Returns x0 = 0 / 1.
dt_write:
    frame
    mov x9, #1
    stg x9, g_wrote
    bl fl_write
    mov x0, x1
    unframe
dt_read:
    frame
    bl fl_read
    mov x0, x1
    unframe

// Makes the kernel forget what it derived from the old FAT and directories.
dt_sync:
    frame
    ldg x9, g_wrote
    cbz x9, 1f
    stg xzr, g_wrote
    address x0, fl_drive
    ldr x0, [x0]
    mov x1, #0x0d
    mov x2, #0x0840
    dos 0x44
1:
    unframe

// Before the first change: writes a FAT sector back unchanged. Returns
// x0 = 0, or 1 when the drive refuses writes (read-only media).
dt_probe_write:
    enter
    ldg x0, g_fat_start
    mov x1, #1
    ldg x2, g_io
    bl dt_read
    cbnz x0, 9f
    ldg x0, g_fat_start
    mov x1, #1
    ldg x2, g_io
    bl fl_write
    mov x0, x1
9:
    leave

// x0 = cluster: its first sector.
dt_cluster_sector:
    sub x0, x0, #2
    ldg x1, g_spc
    mul x0, x0, x1
    ldg x1, g_data
    add x0, x0, x1
    ret

// ---------------------------------------------------------------------------
// Directories. x0 = first cluster (0 = root), x1 = most clusters to follow
// (-1: the whole chain). Loads it into g_dir. Returns x0 = entries, x1 = 0,
// or x1 = 1 on a read error.
dt_dir_load:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, #0                 // sectors
    ldg x22, g_bps
    mov x23, #DT_DIR_BYTES
    udiv x23, x23, x22          // most sectors
    ldg x24, g_dir_secs
    ldg x25, g_dir
    cbnz x19, 3f
    ldg x2, g_type
    cmp x2, #32
    b.ne 1f
    ldg x19, g_root_cluster
    b 3f
1:
    ldg x26, g_root_secs
    cmp x26, x23
    csel x26, x23, x26, hi
    ldg x27, g_root_start
2:
    cmp x21, x26
    b.hs 7f
    add x2, x27, x21
    str x2, [x24, x21, lsl #3]
    mov x0, x2
    mov x1, #1
    madd x2, x21, x22, x25
    bl dt_read
    cbnz x0, 9f
    add x21, x21, #1
    b 2b
3:
    cmp x19, #2
    b.lo 6f
    ldg x2, g_maxc
    cmp x19, x2
    b.hs 6f
    cbz x20, 6f
    sub x20, x20, #1
    ldg x26, g_spc
    add x2, x21, x26
    cmp x2, x23
    b.hi 6f
    mov x0, x19
    bl dt_cluster_sector
    mov x27, x0
    mov x1, x26
    madd x2, x21, x22, x25
    bl dt_read
    cbnz x0, 9f
    mov x2, #0
4:
    add x3, x27, x2
    str x3, [x24, x21, lsl #3]
    add x21, x21, #1
    add x2, x2, #1
    cmp x2, x26
    b.lo 4b
    mov x0, x19
    bl dt_get
    mov x19, x0
    b 3b
6:
    mul x0, x21, x22
    lsr x0, x0, #5
    b 8f
7:
    ldg x0, g_root_entries
8:
    stg x0, g_dir_entries
    stg x21, g_dir_nsecs
    mov x1, #0
    leave
9:
    stg xzr, g_dir_entries
    stg xzr, g_dir_nsecs
    mov x0, #0
    mov x1, #1
    leave

// x0 = entry index: its address in g_dir.
dt_ent:
    ldg x9, g_dir
    add x0, x9, x0, lsl #5
    ret

// x0 = entry index of the loaded directory: writes its sector. x0 = 0 / 1.
dt_dir_write:
    enter
    ldg x19, g_bps
    lsl x0, x0, #5
    udiv x20, x0, x19
    ldg x2, g_dir_nsecs
    mov x0, #1
    cmp x20, x2
    b.hs 1f
    ldg x2, g_dir_secs
    ldr x0, [x2, x20, lsl #3]
    mov x1, #1
    ldg x2, g_dir
    madd x2, x20, x19, x2
    bl dt_write
1:
    leave

// x0 = entry. Returns x0 = first cluster.
dt_entry_cluster:
    ldrh w1, [x0, #26]
    ldg x2, g_type
    cmp x2, #32
    b.ne 1f
    ldrh w2, [x0, #20]
    orr w1, w1, w2, lsl #16
    and w1, w1, #0x0fffffff
1:
    mov x0, x1
    ret
// x0 = entry, x1 = cluster.
dt_entry_set_cluster:
    strh w1, [x0, #26]
    ldg x2, g_type
    cmp x2, #32
    b.ne 1f
    lsr w1, w1, #16
    strh w1, [x0, #20]
1:
    ret

// x0 = 11-byte name. Returns x0 = the checksum long-name slots carry.
dt_checksum:
    mov x1, #0
    mov x2, #0
1:
    ldrb w3, [x0, x2]
    and w4, w1, #1
    lsr w1, w1, #1
    orr w1, w1, w4, lsl #7
    add w1, w1, w3
    and w1, w1, #0xff
    add x2, x2, #1
    cmp x2, #11
    b.lo 1b
    mov x0, x1
    ret

// x0 = entry, x1 = output (13 bytes): "NAME.EXT".
dt_short_name:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    mov x20, x1
    bl fl_entry_name
    ldrb w2, [x19]
    cmp w2, #0x05               // stands for a leading E5h
    b.ne 1f
    mov w2, #0xe5
    strb w2, [x20]
1:
    ldp x19, x20, [sp], #16
    unframe

// Copies the 13 characters of long-name slot x0 to x1 + 0..12 (non-ASCII
// as '_'). Returns x0 = 1 when the name ends inside this slot.
dt_lfn_piece:
    address x2, fl_lfn_offsets
    mov x3, #0
1:
    ldrb w4, [x2, x3]
    ldrb w5, [x0, x4]
    add x4, x4, #1
    ldrb w6, [x0, x4]
    orr w5, w5, w6, lsl #8
    mov w6, #0xffff
    cmp w5, w6
    b.eq 3f
    cbz w5, 3f
    cmp w5, #0x7f
    b.lo 2f
    mov w5, #'_'
2:
    strb w5, [x1, x3]
    add x3, x3, #1
    cmp x3, #13
    b.lo 1b
    mov x0, #0
    ret
3:
    strb wzr, [x1, x3]
    mov x0, #1
    ret

// x0 = index of a short entry in the loaded directory, x1 = 264-byte name
// buffer. Returns x0 = the long-name slots that belong to it (0: none, the
// buffer is then empty).
dt_lfn_group:
    enter
    mov x19, x0
    mov x20, x1
    strb wzr, [x20]
    bl dt_ent
    bl dt_checksum
    mov x21, x0
    mov x22, #1                 // ordinal
1:
    cmp x22, #20
    b.hi 8f
    subs x0, x19, x22
    b.lt 8f
    bl dt_ent
    mov x23, x0
    ldrb w2, [x23]
    cmp w2, #0xe5
    b.eq 8f
    cbz w2, 8f
    ldrb w3, [x23, #11]
    and w3, w3, #0x3f
    cmp w3, #0x0f
    b.ne 8f
    and w3, w2, #0x1f
    cmp x3, x22
    b.ne 8f
    ldrb w3, [x23, #13]
    cmp x3, x21
    b.ne 8f
    mov x0, x23
    sub x2, x22, #1
    mov x3, #13
    madd x1, x2, x3, x20
    bl dt_lfn_piece
    ldrb w2, [x23]
    tbnz w2, #6, 2f
    add x22, x22, #1
    b 1b
2:
    mov x2, #13
    mul x2, x22, x2
    strb wzr, [x20, x2]         // a full last slot has no NUL of its own
    mov x0, x22
    leave
8:
    strb wzr, [x20]
    mov x0, #0
    leave

// x0 = index, x1 = 264-byte buffer: the entry's long name, else 8.3.
dt_name:
    enter
    mov x19, x0
    mov x20, x1
    bl dt_lfn_group
    cbnz x0, 1f
    mov x0, x19
    bl dt_ent
    mov x1, x20
    bl dt_short_name
1:
    leave

// x0 = index, x1 = name: does this live entry answer to it? x0 = 1 / 0.
dt_matches:
    enter
    mov x19, x0
    mov x20, x1
    bl dt_ent
    address x1, dt_tmp_short
    bl dt_short_name
    address x0, dt_tmp_short
    mov x1, x20
    bl strcmpi
    cbz x0, 1f
    mov x0, x19
    address x1, dt_tmp_long
    bl dt_lfn_group
    cbz x0, 2f
    address x0, dt_tmp_long
    mov x1, x20
    bl strcmpi
    cbz x0, 1f
2:
    mov x0, #0
    leave
1:
    mov x0, #1
    leave

// x0 = entry. Returns x0 = 1 for a live file or directory entry (not free,
// deleted, a long-name slot or the volume label).
dt_is_live:
    ldrb w1, [x0]
    cbz w1, 1f
    cmp w1, #0xe5
    b.eq 1f
    ldrb w1, [x0, #11]
    tbnz w1, #3, 1f
    mov x0, #1
    ret
1:
    mov x0, #0
    ret

// x0 = name. Returns x0 = the live entry of the loaded directory with that
// long or 8.3 name, or -1.
dt_find:
    enter
    mov x19, x0
    mov x20, #0
    ldg x21, g_dir_entries
1:
    cmp x20, x21
    b.hs 8f
    mov x0, x20
    bl dt_ent
    ldrb w2, [x0]
    cbz w2, 8f
    bl dt_is_live
    cbz x0, 2f
    mov x0, x20
    mov x1, x19
    bl dt_matches
    cbnz x0, 7f
2:
    add x20, x20, #1
    b 1b
7:
    mov x0, x20
    leave
8:
    mov x0, #-1
    leave

// ---------------------------------------------------------------------------
.section .rodata
dt_msg_memory: .asciz "Insufficient memory\r\n"
dt_msg_drive: .asciz "Invalid drive specification\r\n"
dt_msg_subst: .asciz "Cannot use a SUBSTed, ASSIGNed or JOINed drive\r\n"
dt_msg_not_fat: .asciz "The drive is not ready or does not hold a FAT volume\r\n"
dt_msg_read: .asciz "Disk read error\r\n"
dt_msg_write: .asciz "Disk write error\r\n"
dt_msg_protect: .asciz "Write protect error: the drive cannot be written\r\n"
.section .data
.balign 8
dt_memory_code: .quad 1
.section .bss
.balign 8
dt_nallocs: .skip 8
dt_allocs: .skip 8 * 32
g_bps: .skip 8
g_spc: .skip 8
g_cb: .skip 8
g_type: .skip 8
g_data: .skip 8
g_nclus: .skip 8
g_maxc: .skip 8
g_fat_start: .skip 8
g_fat_secs: .skip 8
g_nfats: .skip 8
g_root_start: .skip 8
g_root_secs: .skip 8
g_root_entries: .skip 8
g_root_cluster: .skip 8
g_total: .skip 8
g_fat_raw: .skip 8
g_fat: .skip 8
g_fat_dirty: .skip 8
g_dir: .skip 8
g_dir_secs: .skip 8
g_dir_nsecs: .skip 8
g_dir_entries: .skip 8
g_io: .skip 8
g_wrote: .skip 8
dt_tmp_short: .skip 16
dt_tmp_long: .skip 272
.section .text
