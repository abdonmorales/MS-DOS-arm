// SPDX-License-Identifier: MIT

// ARM DOS kernel access: this program reads or edits kernel tables (list of
// lists, drive table, block drivers), so it runs at EL1 (ABI.md).
.globl __armdos_kernel_access
.set __armdos_kernel_access, 1
// DEFRAG [d:] [/F] [/U] [/S:order] [/B] [/SKIPHIGH] [/A] (MS-DOS 6): makes
// files contiguous (/U), packs them toward the start (/F, the default), and
// sorts directory entries (/S). /A only reports the fragmentation.
//
// A file moves in four steps, so that a power cut costs at worst lost
// clusters: its data is copied to free clusters; the new chain goes into
// every FAT; one sector write points the directory entry at it; the old
// chain is freed. Directories, hidden and system files, everything in
// \EFI\BOOT and bad clusters stay where they are.
.include "lib.inc"
.include "fatlib.inc"
.include "cds.inc"
.include "disktool.inc"
.include "diskchk.inc"
.equ OPT_FULL, 1
.equ OPT_UNFRAGMENT, 2
.equ OPT_ANALYSE, 4
.equ IMMOVABLE, 0x8000              // in IT_ATTR
.equ DONE, 0x4000                   // /F has placed or given up on it
.equ REC_SIZE, 8                    // sort record: u32 first slot, u32 slots

.equ EXIT_SYNTAX, 1
.equ EXIT_FULL, 2
.equ EXIT_BREAK, 3
.equ EXIT_GENERAL, 4
.equ EXIT_READ, 5
.equ EXIT_WRITE, 6
.equ EXIT_ERRORS, 7
.equ EXIT_MEMORY, 9

main:
    enter
    mov x19, x0
    mov x20, #0                 // options
    mov x21, #0                 // drive letter
    mov x2, #EXIT_MEMORY
    stg x2, dt_memory_code
    mov x2, #EXIT_WRITE
    stg x2, chk_write_code
    mov x2, #EXIT_READ
    stg x2, chk_read_code
1:
    mov x0, x19
    bl next_arg
    mov x19, x1
    mov x22, x0
    ldrb w2, [x22]
    cbz w2, 4f
    cmp w2, #'/'
    b.ne 3f
    add x22, x22, #1
    ldrb w0, [x22]
    cmp w0, #'?'
    b.eq usage
    // /S:order or /Sorder
    bl toupper
    cmp w0, #'S'
    b.ne 2f
    ldrb w0, [x22, #1]
    bl toupper
    cmp w0, #'K'                // SKIPHIGH
    b.eq 2f
    add x22, x22, #1
    ldrb w0, [x22]
    cmp w0, #':'
    b.ne 11f
    add x22, x22, #1
    ldrb w0, [x22]
11:
    bl toupper
    cmp w0, #'N'
    b.eq 12f
    cmp w0, #'E'
    b.eq 12f
    cmp w0, #'D'
    b.eq 12f
    cmp w0, #'S'
    b.ne bad_switch
12:
    and x2, x0, #0xff
    stg x2, sort_key
    ldrb w2, [x22, #1]
    cbz w2, 1b
    cmp w2, #'-'
    b.ne bad_switch
    ldrb w2, [x22, #2]
    cbnz w2, bad_switch
    mov x2, #1
    stg x2, sort_reverse
    b 1b
2:
    mov x23, #OPT_FULL
    mov x0, x22
    address x1, sw_f
    bl strcmpi
    cbz x0, 21f
    mov x23, #OPT_UNFRAGMENT
    mov x0, x22
    address x1, sw_u
    bl strcmpi
    cbz x0, 21f
    mov x23, #OPT_ANALYSE
    mov x0, x22
    address x1, sw_a
    bl strcmpi
    cbz x0, 21f
    mov x0, x22
    address x1, sw_b
    bl strcmpi
    cbz x0, 1b
    mov x0, x22
    address x1, sw_skiphigh
    bl strcmpi
    cbz x0, 1b
    b bad_switch
21:
    orr x20, x20, x23
    b 1b
3:
    cbnz x21, bad_parameter
    ldrb w3, [x22, #1]
    cmp w3, #':'
    b.ne bad_parameter
    ldrb w3, [x22, #2]
    cbnz w3, bad_parameter
    ldrb w0, [x22]
    bl toupper
    and x21, x0, #0xff
    b 1b
4:
    and x2, x20, #(OPT_FULL | OPT_UNFRAGMENT)
    cmp x2, #(OPT_FULL | OPT_UNFRAGMENT)
    b.eq bad_switch
    cbnz x2, 41f
    orr x20, x20, #OPT_FULL
41:
    stg x20, options
    cbnz x21, 5f
    dos 0x19
    add x21, x0, #'A'
5:
    address x9, drive_text
    strb w21, [x9]
    mov x0, x21
    bl dt_select
    cbnz x0, general
    bl dt_setup
    cbnz x0, read_error
    bl chk_setup
    say "Analyzing drive "
    address x0, drive_text
    bl puts
    say " ...\r\n"
    bl check_disk
    mov x22, x0
    ldg x20, options
    tbnz x20, #2, 51f
    // Open files first: one being written looks like a lost chain.
    mov x0, x21
    bl chk_files_open
    cbnz x0, files_open
51:
    cbnz x22, errors
    tbnz x20, #2, 6f
    bl dt_probe_write
    cbnz x0, protected
6:
    bl mark_immovable
    say "Before: "
    bl report_fragmentation
    tbnz x20, #2, 9f
    // Ctrl-C is noted and acted on between files.
    mov x0, #0x23
    address x1, ctrl_c_handler
    dos 0x25
    ldg x0, g_maxc
    lsl x0, x0, #2
    bl dt_alloc
    stg x0, dest
    tbnz x20, #0, 7f
    bl unfragment
    b 8f
7:
    bl optimize
    bl unfragment               // whatever packing could not place whole
8:
    ldg x2, sort_key
    cbz x2, 81f
    bl sort_directories
81:
    bl dt_sync
    say "After:  "
    bl report_fragmentation
    ldg x2, no_room
    cbz x2, 82f
    say "Some files could not be moved: not enough free space.\r\n"
    ldg x0, free_count
    cbnz x0, 82f
    mov x0, #EXIT_FULL
    leave
82:
    say "Defragmentation complete.\r\n"
9:
    mov x0, #0
    leave
usage:
    say "Reorganizes the files on a drive.\r\n\r\n"
    say "DEFRAG [d:] [/F | /U] [/S:order] [/B] [/SKIPHIGH] [/A]\r\n\r\n"
    say "  /F         Full: files contiguous and packed, free space at the end (default).\r\n"
    say "  /U         Only unfragments files; holes may remain.\r\n"
    say "  /S:order   Sorts directories by N name, E extension, D date, S size;\r\n"
    say "             a '-' after the letter reverses the order.\r\n"
    say "  /B         Accepted and ignored (no restart).\r\n"
    say "  /SKIPHIGH  Accepted.\r\n"
    say "  /A         Only analyses; writes nothing.\r\n"
    mov x0, #0
    leave
bad_switch:
    say "Invalid switch\r\n"
    mov x0, #EXIT_SYNTAX
    leave
bad_parameter:
    say "Invalid parameter\r\n"
    mov x0, #EXIT_SYNTAX
    leave
general:
    mov x0, #EXIT_GENERAL
    leave
read_error:
    mov x0, #EXIT_READ
    leave
errors:
    say "The drive has errors. Run SCANDISK first.\r\n"
    mov x0, #EXIT_ERRORS
    leave
files_open:
    say "Files are open on this drive. Close them and run DEFRAG again.\r\n"
    mov x0, #EXIT_GENERAL
    leave
protected:
    address x0, dt_msg_protect
    bl puts
    mov x0, #EXIT_WRITE
    leave

ctrl_c_handler:
    mov x0, #1
    stg x0, break_flag
    mov x0, #0                  // carry on
    ret

chk_ask:                        // the check here only looks
    mov x0, #0
    ret

// Between two moves: ends here if Ctrl-C was pressed.
check_break:
    frame
    ldg x2, break_flag
    cbz x2, 1f
    bl dt_sync
    say "\r\nDEFRAG stopped. Every file is intact.\r\n"
    mov x0, #EXIT_BREAK
    b exit
1:
    unframe

// The structural check, and the FAT copies. Returns x0 = 0 if clean.
check_disk:
    enter
    mov x2, #1
    stg x2, chk_quiet
    bl chk_volume
    ldg x2, chk_problems
    ldg x3, chk_minor
    subs x19, x2, x3
    b.ne 9f
    // Every copy must say what the first says.
    ldg x20, g_fat_secs
    ldg x2, g_bps
    mul x20, x20, x2            // bytes of one FAT
    add x0, x20, #8
    bl dt_alloc
    mov x21, x0
    mov x22, #1
1:
    ldg x2, g_nfats
    cmp x22, x2
    b.hs 8f
    mov x0, x22
    mov x1, x21
    bl dt_fat_read
    cbnz x0, chk_read_failed
    ldg x9, g_fat_raw
    mov x2, #0
2:
    cmp x2, x20
    b.hs 3f
    ldrb w3, [x9, x2]
    ldrb w4, [x21, x2]
    cmp w3, w4
    b.ne 9f
    add x2, x2, #1
    b 2b
3:
    add x22, x22, #1
    b 1b
8:
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// x0 = item index: its record.
item:
    ldg x9, g_items
    add x0, x9, x0, lsl #4
    ret

mark_immovable:
    enter
    mov x19, #0
1:
    ldg x2, chk_nitems
    cmp x19, x2
    b.hs 9f
    mov x0, x19
    bl item
    mov x20, x0
    ldrh w21, [x20, #IT_ATTR]
    mov w2, #0x16               // hidden, system, directory
    tst w21, w2
    b.ne 7f
    ldr w0, [x20, #IT_DIR]
    bl chk_queue
    add x0, x0, #Q_PATH
    address x1, boot_path
    bl strcmpi
    cbz x0, 7f
    b 8f
7:
    orr w21, w21, #IMMOVABLE
    strh w21, [x20, #IT_ATTR]
8:
    add x19, x19, #1
    b 1b
9:
    leave

// x0 = item: x0 = 1 if its clusters are not consecutive.
is_fragmented:
    ldg x9, g_items
    add x9, x9, x0, lsl #4
    ldr w10, [x9, #IT_FIRST]
    ldr w11, [x9, #IT_LEN]
    ldg x9, g_fat
    mov x12, #1
1:
    cmp x12, x11
    b.hs 2f
    ldr w13, [x9, x10, lsl #2]
    add x10, x10, #1
    cmp x13, x10
    b.ne 3f
    add x12, x12, #1
    b 1b
2:
    mov x0, #0
    ret
3:
    mov x0, #1
    ret

report_fragmentation:
    enter
    mov x19, #0                 // item
    mov x20, #0                 // files
    mov x21, #0                 // fragmented
1:
    ldg x2, chk_nitems
    cmp x19, x2
    b.hs 3f
    mov x0, x19
    bl item
    ldrh w2, [x0, #IT_ATTR]
    tbnz w2, #4, 2f
    add x20, x20, #1
    mov x0, x19
    bl is_fragmented
    add x21, x21, x0
2:
    add x19, x19, #1
    b 1b
3:
    mov x0, x21
    mov x1, #0
    bl put_dec
    say " of "
    mov x0, x20
    mov x1, #0
    bl put_dec
    say " files fragmented ("
    mov x0, #0
    cbz x20, 4f
    mov x2, #100
    mul x0, x21, x2
    udiv x0, x0, x20
4:
    mov x1, #0
    bl put_dec
    say "%)\r\n"
    leave

// ---------------------------------------------------------------------------
// Moving. dest[] holds one free cluster per cluster of the item.

// x0 = item. Copies it to dest[], then switches over.
move_item:
    enter
    mov x19, x0
    bl check_break
    mov x0, x19
    bl item
    mov x20, x0
    ldr w21, [x20, #IT_FIRST]   // old first
    ldr w22, [x20, #IT_LEN]
    ldg x23, dest
    ldg x24, g_spc
    // 1. The data, in runs that are consecutive on both sides.
    mov x25, x21                // source cluster
    mov x26, #0                 // done
    ldg x2, g_cb
    mov x28, #DT_IOBYTES
    udiv x28, x28, x2           // clusters per buffer
1:
    cmp x26, x22
    b.hs 4f
    mov x27, #1                 // run
    mov x0, x25
    bl dt_get
2:
    add x2, x26, x27
    cmp x2, x22
    b.hs 3f
    cmp x27, x28
    b.hs 3f
    add x3, x25, x27
    cmp x0, x3
    b.ne 3f
    ldr w3, [x23, x26, lsl #2]
    add x3, x3, x27
    ldr w4, [x23, x2, lsl #2]
    cmp x3, x4
    b.ne 3f
    add x27, x27, #1
    bl dt_get                   // the next link
    b 2b
3:
    str x0, [sp, #-16]!         // where the chain goes on
    mov x0, x25
    bl dt_cluster_sector
    mul x1, x27, x24
    ldg x2, g_io
    bl dt_read
    cbnz x0, chk_read_failed
    ldr w0, [x23, x26, lsl #2]
    bl dt_cluster_sector
    mul x1, x27, x24
    ldg x2, g_io
    bl dt_write
    cbnz x0, chk_write_failed
    ldr x25, [sp], #16
    add x26, x26, x27
    b 1b
4:
    // 2. The new chain, in every copy.
    mov x26, #0
5:
    cmp x26, x22
    b.hs 6f
    ldr w0, [x23, x26, lsl #2]
    mov x1, #0xffff
    movk x1, #0x0fff, lsl #16
    add x2, x26, #1
    cmp x2, x22
    b.hs 51f
    ldr w1, [x23, x2, lsl #2]
51:
    bl dt_set
    ldg x9, g_owner
    ldr w2, [x23, x26, lsl #2]
    add x3, x19, #1
    str w3, [x9, x2, lsl #2]
    add x26, x26, #1
    b 5b
6:
    bl chk_flush
    // 3. The directory entry: one sector.
    ldr w0, [x20, #IT_DIR]
    bl chk_load
    ldrh w0, [x20, #IT_ENT]
    bl dt_ent
    mov x26, x0
    bl dt_entry_cluster
    cmp x0, x21
    b.ne moved_entry
    mov x0, x26
    ldr w1, [x23]
    bl dt_entry_set_cluster
    ldrh w0, [x20, #IT_ENT]
    bl chk_write_entry
    ldr w2, [x23]
    str w2, [x20, #IT_FIRST]
    // 4. The old chain.
    mov x25, x21
    mov x26, #0
7:
    cmp x26, x22
    b.hs 8f
    mov x0, x25
    bl dt_get
    mov x27, x0
    mov x0, x25
    mov x1, #0
    bl dt_set
    ldg x9, g_owner
    str wzr, [x9, x25, lsl #2]
    mov x25, x27
    add x26, x26, #1
    b 7b
8:
    bl chk_flush
    leave
moved_entry:
    bl dt_sync
    say "\r\nA directory changed while defragmenting. Stopped.\r\n"
    mov x0, #EXIT_GENERAL
    b exit

// x0 = cluster: 1 if free.
free_cluster:
    ldg x9, g_fat
    ldr w1, [x9, x0, lsl #2]
    cmp w1, #0
    cset x0, eq
    ret

// Free clusters in all; also kept in free_count.
count_free:
    ldg x9, g_fat
    ldg x10, g_maxc
    mov x11, #2
    mov x0, #0
1:
    cmp x11, x10
    b.hs 2f
    ldr w2, [x9, x11, lsl #2]
    cmp w2, #0
    cinc x0, x0, eq
    add x11, x11, #1
    b 1b
2:
    stg x0, free_count
    ret

// x0 = clusters: the lowest run of free clusters that long, or 0.
find_run:
    ldg x9, g_fat
    ldg x10, g_maxc
    mov x11, #2
    mov x12, #0                 // run
1:
    cmp x11, x10
    b.hs 3f
    ldr w2, [x9, x11, lsl #2]
    add x12, x12, #1
    cmp w2, #0
    csel x12, x12, xzr, eq
    add x11, x11, #1
    cmp x12, x0
    b.lo 1b
    sub x0, x11, x0
    ret
3:
    mov x0, #0
    ret

// x0 = first cluster, x1 = count: dest[] = that run.
dest_run:
    ldg x9, dest
    mov x2, #0
1:
    cmp x2, x1
    b.hs 2f
    add x3, x0, x2
    str w3, [x9, x2, lsl #2]
    add x2, x2, #1
    b 1b
2:
    ret

// /U: every fragmented movable file that fits into one free run.
unfragment:
    enter
    mov x22, #0                 // passes
1:
    mov x20, #0                 // moved in this pass
    mov x21, #0                 // left fragmented
    mov x19, #0
2:
    ldg x2, chk_nitems
    cmp x19, x2
    b.hs 5f
    mov x0, x19
    bl item
    mov x23, x0
    ldrh w2, [x23, #IT_ATTR]
    tst w2, #IMMOVABLE
    b.ne 4f
    mov x0, x19
    bl is_fragmented
    cbz x0, 4f
    ldr w0, [x23, #IT_LEN]
    bl find_run
    cbz x0, 3f
    ldr w1, [x23, #IT_LEN]
    bl dest_run
    mov x0, x19
    bl move_item
    add x20, x20, #1
    mov x0, x19
    bl progress_items
    b 4f
3:
    add x21, x21, #1
4:
    add x19, x19, #1
    b 2b
5:
    add x22, x22, #1
    cbz x20, 6f
    cbz x21, 6f
    cmp x22, #4
    b.lo 1b
6:
    bl count_free
    cmp x21, #0
    cset x2, ne
    stg x2, no_room
    bl end_progress
    leave

progress_items:
    frame
    add x0, x0, #1
    mov x2, #100
    mul x0, x0, x2
    ldg x2, chk_nitems
    udiv x0, x0, x2
    bl progress
    unframe

// x0 = percentage, on one line.
progress:
    enter
    mov x19, x0
    say "\r"
    mov x0, x19
    mov x1, #3
    bl put_dec
    say "% done"
    mov x2, #1
    stg x2, progress_shown
    leave
end_progress:
    frame
    ldg x2, progress_shown
    cbz x2, 1f
    stg xzr, progress_shown
    bl crlf
1:
    unframe

// ---------------------------------------------------------------------------
// /F: files one after another from the start of the disk, around whatever
// cannot move. Whatever is in the way goes to the far end first.

// x0 = cluster: 1 if nothing may ever be moved there.
is_obstacle:
    ldg x9, g_fat
    ldr w1, [x9, x0, lsl #2]
    mov w2, #0xfff7
    movk w2, #0x0fff, lsl #16
    cmp w1, w2
    b.eq 1f
    ldg x9, g_owner
    ldr w1, [x9, x0, lsl #2]
    cbz w1, 2f
    ldg x9, g_items
    sub x1, x1, #1
    add x9, x9, x1, lsl #4
    ldrh w1, [x9, #IT_ATTR]
    tst w1, #IMMOVABLE
    b.ne 1f
2:
    mov x0, #0
    ret
1:
    mov x0, #1
    ret

optimize:
    enter
    bl sort_items_by_position   // order[] and order_count
    mov x19, #2                 // cursor: everything below is final
    mov x27, #0                 // clusters placed
    mov x28, #0                 // clusters to place
    ldg x20, order
    ldg x21, order_count
    mov x22, #0
1:
    cmp x22, x21
    b.hs 2f
    ldr w0, [x20, x22, lsl #2]
    bl item
    ldr w2, [x0, #IT_LEN]
    add x28, x28, x2
    add x22, x22, #1
    b 1b
2:
    mov x26, #0                 // first order[] entry that may be open
3:
    bl check_break
    ldg x23, g_maxc
    cmp x19, x23
    b.hs 9f
    mov x0, x19
    bl is_obstacle
    cbz x0, 4f
    add x19, x19, #1
    b 3b
4:
    // Room up to the next obstacle.
    mov x24, x19
41:
    cmp x24, x23
    b.hs 42f
    mov x0, x24
    bl is_obstacle
    cbnz x0, 42f
    add x24, x24, #1
    b 41b
42:
    sub x24, x24, x19           // extent
    // The first file not yet placed that fits.
    mov x22, x26
    mov x25, #-1
    mov x23, #0                 // any left at all
5:
    cmp x22, x21
    b.hs 6f
    ldr w0, [x20, x22, lsl #2]
    bl item
    ldrh w2, [x0, #IT_ATTR]
    tst w2, #DONE
    b.ne 51f
    mov x23, #1
    ldr w2, [x0, #IT_LEN]
    cmp x2, x24
    b.hi 52f
    ldr w25, [x20, x22, lsl #2]
    b 6f
51:
    cmp x22, x26
    b.ne 52f
    add x26, x26, #1
52:
    add x22, x22, #1
    b 5b
6:
    tbz x25, #63, 7f
    cbz x23, 9f
    add x19, x19, x24           // nothing fits: a hole stays
    b 3b
7:
    // Place item x25 at the cursor.
    mov x0, x25
    bl item
    mov x22, x0
    ldrh w2, [x22, #IT_ATTR]
    orr w2, w2, #DONE
    strh w2, [x22, #IT_ATTR]
    ldr w24, [x22, #IT_LEN]
    ldr w2, [x22, #IT_FIRST]
    cmp x2, x19
    b.ne 71f
    mov x0, x25
    bl is_fragmented
    cbz x0, 8f                  // already there
71:
    mov x0, x19
    add x1, x19, x24
    bl clear_window
    cbnz x0, 72f
    mov x0, x19
    mov x1, x24
    bl dest_run
    mov x0, x25
    bl move_item
    b 8f
72:
    mov x2, #1
    stg x2, no_room
    b 3b                        // it stays where it is
8:
    add x19, x19, x24
    add x27, x27, x24
    mov x2, #100
    mul x0, x27, x2
    udiv x0, x0, x28
    mov x2, #100
    cmp x0, x2
    csel x0, x2, x0, hi
    bl progress
    b 3b
9:
    bl end_progress
    bl count_free
    leave

// x0 = start, x1 = end of a window without obstacles: moves every file with
// clusters in it elsewhere. Returns x0 = 0, or 1 if there is no room.
clear_window:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x19                // cluster
1:
    cmp x21, x20
    b.hs 8f
    ldg x9, g_owner
    ldr w22, [x9, x21, lsl #2]
    cbz w22, 7f
    sub x22, x22, #1            // item
    mov x0, x19
    mov x1, x20
    mov x2, x22
    bl evacuate
    cbnz x0, 9f
7:
    add x21, x21, #1
    b 1b
8:
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// x0, x1 = window, x2 = item: moves it to free space outside the window,
// as far toward the end as possible, in one piece if there is one.
// Returns x0 = 0 / 1 (no room).
evacuate:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x21
    bl item
    ldr w22, [x0, #IT_LEN]
    ldg x23, g_maxc
    // The highest run.
    sub x24, x23, #1            // cluster
    mov x25, #0                 // run
1:
    cmp x24, #2
    b.lo 3f
    cmp x24, x19
    b.lo 11f
    cmp x24, x20
    b.lo 12f
11:
    mov x0, x24
    bl free_cluster
    cbz x0, 12f
    add x25, x25, #1
    cmp x25, x22
    b.hs 2f
    b 13f
12:
    mov x25, #0
13:
    sub x24, x24, #1
    b 1b
2:
    mov x0, x24
    mov x1, x22
    bl dest_run
    b 7f
3:
    // Scattered, for now: it is placed again later.
    sub x24, x23, #1
    mov x25, #0                 // found
    ldg x26, dest
4:
    cmp x25, x22
    b.hs 7f
    cmp x24, #2
    b.lo 9f
    cmp x24, x19
    b.lo 41f
    cmp x24, x20
    b.lo 42f
41:
    mov x0, x24
    bl free_cluster
    cbz x0, 42f
    str w24, [x26, x25, lsl #2]
    add x25, x25, #1
42:
    sub x24, x24, #1
    b 4b
7:
    mov x0, x21
    bl move_item
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// order[] = the movable files, by their first cluster.
sort_items_by_position:
    enter
    ldg x0, chk_nitems
    lsl x0, x0, #2
    add x0, x0, #4
    bl dt_alloc
    stg x0, order
    mov x19, x0
    // Walking the clusters gives them in order.
    mov x20, #2
    mov x21, #0
1:
    ldg x2, g_maxc
    cmp x20, x2
    b.hs 3f
    ldg x9, g_owner
    ldr w22, [x9, x20, lsl #2]
    cbz w22, 2f
    sub x22, x22, #1
    mov x0, x22
    bl item
    ldr w2, [x0, #IT_FIRST]
    cmp x2, x20
    b.ne 2f
    ldrh w2, [x0, #IT_ATTR]
    tst w2, #IMMOVABLE
    b.ne 2f
    str w22, [x19, x21, lsl #2]
    add x21, x21, #1
2:
    add x20, x20, #1
    b 1b
3:
    stg x21, order_count
    leave

// ---------------------------------------------------------------------------
// /S. A directory is never left without an entry: when more than one sector
// changes, the sorted entries are first written a second time after the
// last one (they appear with one sector write), then over the originals.
// A power cut can leave entries twice, which SCANDISK removes.

sort_directories:
    enter
    mov x0, #(DT_DIR_BYTES / 32 * REC_SIZE)
    bl dt_alloc
    stg x0, records
    mov x0, #DT_DIR_BYTES
    add x0, x0, #8192
    bl dt_alloc
    stg x0, sorted
    say "Sorting directories ...\r\n"
    mov x19, #0
1:
    ldg x2, chk_nqueue
    cmp x19, x2
    b.hs 2f
    bl check_break
    mov x0, x19
    bl sort_directory
    add x19, x19, #1
    b 1b
2:
    leave

// x0 = queue index.
sort_directory:
    enter
    mov x19, x0
    bl chk_load
    ldg x20, sorted
    ldg x21, records
    ldg x22, g_dir_entries      // the directory's capacity
    // Collect: "." ".." and the label stay first; the rest are records of
    // long-name slots plus entry.
    mov x23, #0                 // slot
    mov x24, #0                 // records
    mov x25, #0                 // slots in sorted[]
1:
    cmp x23, x22
    b.hs 3f
    mov x0, x23
    bl dt_ent
    mov x26, x0
    ldrb w2, [x26]
    cbz w2, 3f
    cmp w2, #0xe5
    b.eq 2f
    ldrb w3, [x26, #11]
    and w4, w3, #0x3f
    cmp w4, #0x0f
    b.eq 2f
    tbnz w3, #3, 11f            // volume label
    cmp w2, #'.'
    b.eq 11f
    mov x0, x23
    address x1, chk_name
    bl dt_lfn_group
    sub x2, x23, x0
    add x3, x0, #1
    add x4, x21, x24, lsl #3
    stp w2, w3, [x4]
    add x24, x24, #1
    b 2f
11:
    mov x0, x26
    add x1, x20, x25, lsl #5
    mov x2, #32
    bl dt_copy
    add x25, x25, #1
2:
    add x23, x23, #1
    b 1b
3:
    mov x27, x23                // end: slots before the terminator
    mov x0, x24
    bl shell_sort
    mov x26, #0
4:
    cmp x26, x24
    b.hs 5f
    add x4, x21, x26, lsl #3
    ldp w2, w3, [x4]
    mov x0, x2
    lsl x28, x3, #5
    bl dt_ent
    add x1, x20, x25, lsl #5
    mov x2, x28
    bl dt_copy
    add x25, x25, x28, lsr #5
    add x26, x26, #1
    b 4b
5:
    // x25 slots wanted, x27 in use now. Where do they differ?
    ldg x9, g_dir
    lsl x0, x25, #5
    add x0, x0, x20
    lsl x1, x27, #5
    lsl x2, x25, #5
    sub x1, x1, x2
    bl dt_zero                  // sorted[] ends where the old one did
    ldg x9, g_dir
    mov x23, #-1                // first difference
    mov x24, #0                 // last
    mov x2, #0
    lsl x3, x27, #5
6:
    cmp x2, x3
    b.hs 7f
    ldr x4, [x9, x2]
    ldr x5, [x20, x2]
    cmp x4, x5
    b.eq 62f
    lsr x6, x2, #5
    cmn x23, #1
    csel x23, x6, x23, eq
    mov x24, x6
62:
    add x2, x2, #8
    b 6b
7:
    cmn x23, #1
    b.eq 99f                    // sorted already
    ldg x26, g_bps
    lsr x26, x26, #5            // slots per sector
    udiv x2, x23, x26
    udiv x3, x24, x26
    cmp x2, x3
    b.ne 8f
    // One sector: one write.
    mov x0, x20
    ldg x1, g_dir
    lsl x2, x27, #5
    bl dt_copy
    mov x0, x23
    bl chk_write_entry
    b 99f
8:
    // Room for the second copy of sorted[x23 .. x25)?
    sub x28, x25, x23           // slots to duplicate
    add x2, x27, x28
    ldg x22, g_dir_entries
    cmp x2, x22
    b.ls 82f
    mov x0, x19
    mov x1, x2
    bl grow_directory
    cbnz x0, 89f
    b 82f
89:
    say "Not sorted (no room to do it safely): "
    mov x0, x19
    mov x1, #-1
    bl chk_set_path
    address x0, chk_path
    bl puts
    bl crlf
    b 99f
82:
    // Phase 1: the copy, the sector with the old end last.
    cbz x28, 84f                // only trailing deleted slots to drop
    lsl x0, x23, #5
    add x0, x0, x20
    ldg x1, g_dir
    add x1, x1, x27, lsl #5
    lsl x2, x28, #5
    bl dt_copy
    add x22, x27, x28
    sub x22, x22, #1            // its last slot
    udiv x22, x22, x26
    udiv x24, x27, x26          // the sector of the old end
83:
    mul x0, x22, x26
    bl chk_write_entry
    cmp x22, x24
    b.ls 84f
    sub x22, x22, #1
    b 83b
84:
    // Phase 2: sorted[] over the originals, front to back; the sector with
    // the new end comes last and takes the copy out of sight.
    mov x0, x20
    ldg x1, g_dir
    lsl x2, x27, #5
    bl dt_copy
    ldg x9, g_dir
    add x0, x9, x27, lsl #5
    lsl x1, x28, #5
    bl dt_zero
    udiv x22, x23, x26          // first changed sector
    udiv x24, x25, x26          // the new end's sector
    add x2, x27, x28
    sub x2, x2, #1
    udiv x28, x2, x26           // last sector written in phase 1
85:
    cmp x22, x24
    b.hi 86f
    cmp x22, x28
    b.hi 86f
    mul x0, x22, x26
    bl chk_write_entry
    add x22, x22, #1
    b 85b
86:
    // Phase 3: clear what is left of the copy.
    cmp x22, x28
    b.hi 87f
    mul x0, x22, x26
    bl chk_write_entry
    add x22, x22, #1
    b 86b
87:
    mov x0, x19
    bl shrink_directory
99:
    bl dt_sync
    leave

// x0 = queue index, x1 = slots needed: appends zeroed clusters to the
// directory and reloads it. Returns x0 = 0, or 1 if that is impossible.
grow_directory:
    enter
    mov x19, x0
    mov x20, x1
    stg xzr, grown
    bl chk_queue
    mov x21, x0
    ldr w22, [x21, #Q_CLUSTER]  // first cluster
    ldr w23, [x21, #Q_LEN]
    cbnz x19, 1f
    ldg x2, g_type
    cmp x2, #32
    b.ne 9f                     // the fixed root cannot grow
    ldg x22, g_root_cluster
1:
    mov x2, #0x10000
    cmp x20, x2
    b.hi 9f
    // Its last cluster.
    mov x24, x22
    sub x25, x23, #1
2:
    cbz x25, 3f
    mov x0, x24
    bl dt_get
    mov x24, x0
    sub x25, x25, #1
    b 2b
3:
    stg x24, grown_tail
    stg x23, grown_length
4:
    ldg x2, g_cb
    lsr x2, x2, #5
    mul x2, x2, x23             // slots now
    cmp x2, x20
    b.hs 8f
    mov x25, #2
5:
    ldg x2, g_maxc
    cmp x25, x2
    b.hs 7f
    mov x0, x25
    bl free_cluster
    cbnz x0, 6f
    add x25, x25, #1
    b 5b
6:
    ldg x0, g_io
    ldg x1, g_cb
    bl dt_zero
    mov x0, x25
    bl dt_cluster_sector
    ldg x1, g_spc
    ldg x2, g_io
    bl dt_write
    cbnz x0, chk_write_failed
    mov x0, x25
    mov x1, #0xffff
    movk x1, #0x0fff, lsl #16
    bl dt_set
    bl chk_flush                // an end first, then the link to it
    mov x0, x24
    mov x1, x25
    bl dt_set
    bl chk_flush
    mov x24, x25
    add x23, x23, #1
    mov x2, #1
    stg x2, grown
    str w23, [x21, #Q_LEN]
    b 4b
7:
    mov x0, x19
    bl shrink_directory
    mov x0, #1
    leave
8:
    mov x0, x19
    bl chk_load
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// x0 = queue index: takes back what grow_directory added.
shrink_directory:
    enter
    mov x19, x0
    ldg x2, grown
    cbz x2, 9f
    stg xzr, grown
    ldg x20, grown_tail
    mov x0, x20
    bl dt_get
    mov x21, x0                 // the first added cluster
    mov x0, x20
    bl chk_cut
1:
    ldg x2, g_maxc
    cmp x21, x2
    b.hs 2f
    mov x0, x21
    bl dt_get
    mov x22, x0
    mov x0, x21
    mov x1, #0
    bl dt_set
    mov x21, x22
    b 1b
2:
    bl chk_flush
    mov x0, x19
    bl chk_queue
    ldg x2, grown_length
    str w2, [x0, #Q_LEN]
9:
    leave

// Sorts records[0 .. x0) in place.
shell_sort:
    enter
    mov x19, x0
    ldg x20, records
    mov x21, #1                 // gap
1:
    add x2, x21, x21, lsl #1
    add x2, x2, #1
    cmp x2, x19
    b.hs 2f
    mov x21, x2
    b 1b
2:
    cbz x21, 9f
    mov x22, x21                // i
3:
    cmp x22, x19
    b.hs 6f
    ldr x23, [x20, x22, lsl #3] // the record being placed
    mov x24, x22                // j
4:
    cmp x24, x21
    b.lo 5f
    sub x25, x24, x21
    ldr x26, [x20, x25, lsl #3]
    mov x0, x26
    mov x1, x23
    bl compare_records
    cmp x0, #0
    b.le 5f
    str x26, [x20, x24, lsl #3]
    mov x24, x25
    b 4b
5:
    str x23, [x20, x24, lsl #3]
    add x22, x22, #1
    b 3b
6:
    mov x2, #3
    udiv x21, x21, x2
    b 2b
9:
    leave

// x0, x1 = records. Returns x0 < 0, 0 or > 0, the sort order.
compare_records:
    enter
    // The 8.3 entry is the last slot of each.
    add x2, x0, x0, lsr #32
    and x2, x2, #0xffffffff
    sub x2, x2, #1
    add x3, x1, x1, lsr #32
    and x3, x3, #0xffffffff
    sub x3, x3, #1
    ldg x9, g_dir
    add x19, x9, x2, lsl #5
    add x20, x9, x3, lsl #5
    ldg x21, sort_key
    mov x22, #0                 // result
    cmp x21, #'E'
    b.ne 1f
    add x0, x19, #8
    add x1, x20, #8
    mov x2, #3
    bl compare_bytes
    mov x22, x0
    b 3f
1:
    cmp x21, #'D'
    b.ne 2f
    ldrh w2, [x19, #24]
    ldrh w3, [x19, #22]
    orr x2, x3, x2, lsl #16
    ldrh w4, [x20, #24]
    ldrh w5, [x20, #22]
    orr x4, x5, x4, lsl #16
    cmp x2, x4
    cset x22, hi
    csinv x22, x22, xzr, hs
    b 3f
2:
    cmp x21, #'S'
    b.ne 3f
    ldr w2, [x19, #28]
    ldr w4, [x20, #28]
    cmp x2, x4
    cset x22, hi
    csinv x22, x22, xzr, hs
3:
    cbnz x22, 4f
    mov x0, x19                 // ties, and order N: by name
    mov x1, x20
    mov x2, #11
    bl compare_bytes
    mov x22, x0
4:
    ldg x2, sort_reverse
    cbz x2, 5f
    neg x22, x22
5:
    mov x0, x22
    leave

compare_bytes:
1:
    ldrb w3, [x0], #1
    ldrb w4, [x1], #1
    cmp w3, w4
    b.ne 2f
    subs x2, x2, #1
    b.ne 1b
    mov x0, #0
    ret
2:
    mov x0, #1
    b.hi 3f
    mov x0, #-1
3:
    ret

.section .rodata
sw_f: .asciz "F"
sw_u: .asciz "U"
sw_a: .asciz "A"
sw_b: .asciz "B"
sw_skiphigh: .asciz "SKIPHIGH"
boot_path: .asciz "\\EFI\\BOOT\\"
.section .data
drive_text: .asciz "A:"
.section .bss
.balign 8
options: .skip 8
sort_key: .skip 8
sort_reverse: .skip 8
break_flag: .skip 8
dest: .skip 8
order: .skip 8
order_count: .skip 8
no_room: .skip 8
free_count: .skip 8
progress_shown: .skip 8
records: .skip 8
sorted: .skip 8
grown: .skip 8
grown_tail: .skip 8
grown_length: .skip 8
