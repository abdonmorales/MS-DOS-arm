// SPDX-License-Identifier: MIT

// ARM DOS kernel access: this program reads or edits kernel tables (list of
// lists, drive table, block drivers), so it runs at EL1 (ABI.md).
.globl __armdos_kernel_access
.set __armdos_kernel_access, 1
// SCANDISK [d:] [/AUTOFIX] [/CHECKONLY] [/SURFACE] [/NOSAVE] [/NOSUMMARY]
// [/ALL] (MS-DOS 6.2): media descriptor, FAT copies, directory structure,
// lost clusters, on FAT32 the FSINFO free count, and with /SURFACE every
// data cluster. The structural part is diskchk.inc, shared with DEFRAG.
// Exit codes: 0 no problems, 1 syntax, 2 cannot run, 3 ended by the user,
// 254 problems found and all fixed, 255 problems left.
.include "lib.inc"
.include "fatlib.inc"
.include "cds.inc"
.include "disktool.inc"
.include "diskchk.inc"
.equ OPT_AUTOFIX, 1
.equ OPT_CHECKONLY, 2
.equ OPT_SURFACE, 4
.equ OPT_NOSAVE, 8
.equ OPT_NOSUMMARY, 16
.equ OPT_ALL, 32

main:
    enter
    mov x19, x0
    mov x20, #0                 // options
    mov x21, #0                 // drive letter
    mov x2, #2
    stg x2, dt_memory_code
1:
    mov x0, x19
    bl next_arg
    mov x19, x1
    mov x22, x0
    ldrb w2, [x22]
    cbz w2, 3f
    cmp w2, #'/'
    b.ne 2f
    add x0, x22, #1
    address x1, sw_help
    bl strcmpi
    cbz x0, usage
    address x23, switch_table
    mov x24, #1
11:
    ldrb w2, [x23]
    cbz w2, bad_switch
    add x0, x22, #1
    mov x1, x23
    bl strcmpi
    cbz x0, 13f
12:
    ldrb w2, [x23], #1
    cbnz w2, 12b
    lsl x24, x24, #1
    b 11b
13:
    orr x20, x20, x24
    b 1b
2:
    // A drive, "d:".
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
3:
    and x2, x20, #(OPT_AUTOFIX | OPT_CHECKONLY)
    cmp x2, #(OPT_AUTOFIX | OPT_CHECKONLY)
    b.eq bad_switch
    stg x20, options
    tbnz x20, #5, all_drives
    cbnz x21, 4f
    dos 0x19
    add x21, x0, #'A'
4:
    mov x0, x21
    bl scan_drive
    leave
all_drives:
    cbnz x21, bad_parameter
    mov x22, #0                 // worst exit code
    mov x21, #'A'
1:
    mov x0, x21
    bl usable_drive
    cbz x0, 2f
    mov x0, x21
    bl scan_drive
    cmp x0, x22
    csel x22, x0, x22, hi
    bl dt_free_all
    bl crlf
2:
    add x21, x21, #1
    cmp x21, #'Z'
    b.ls 1b
    mov x0, x22
    leave
usage:
    say "Checks a drive for errors and repairs them.\r\n\r\n"
    say "SCANDISK [d: | /ALL] [/AUTOFIX | /CHECKONLY] [/SURFACE] [/NOSAVE] [/NOSUMMARY]\r\n\r\n"
    say "  /ALL        Checks every local drive.\r\n"
    say "  /AUTOFIX    Fixes errors without asking.\r\n"
    say "  /CHECKONLY  Only reports; writes nothing.\r\n"
    say "  /SURFACE    Also reads every data cluster.\r\n"
    say "  /NOSAVE     Frees lost chains instead of making FILEnnnn.CHK files.\r\n"
    say "  /NOSUMMARY  Leaves out the summary.\r\n"
    mov x0, #0
    leave
bad_switch:
    say "Invalid switch\r\n"
    mov x0, #1
    leave
bad_parameter:
    say "Invalid parameter\r\n"
    mov x0, #1
    leave

// x0 = letter: a local, mounted FAT drive /ALL should look at?
usable_drive:
    enter
    sub x19, x0, #'A'
    bl cds_init
    ldg x9, cds_count
    cmp x19, x9
    b.hs 8f
    mov x0, x19
    bl cds_entry
    ldr x2, [x0, #DRV_ASSIGN]
    cbnz x2, 8f
    ldr x2, [x0, #DRV_FLAGS]
    cmp x2, #DF_VALID
    b.ne 8f
    add x2, x19, #1
    address x9, fl_drive
    str x2, [x9]
    bl fl_init
    cbnz x1, 8f
    flp x2, FL_TYPE
    cbz x2, 8f
    mov x0, #1
    leave
8:
    mov x0, #0
    leave

// x0 = drive letter. Returns x0 = exit code.
scan_drive:
    enter
    mov x19, x0
    address x9, drive_text
    strb w19, [x9]
    address x0, answers
    mov x1, #(8 * CL_COUNT)
    bl dt_zero
    ldg x20, options
    and x2, x20, #OPT_CHECKONLY
    stg x2, check_only
    and x2, x20, #OPT_NOSAVE
    stg x2, chk_nosave
    mov x0, x19
    bl dt_select
    cbnz x0, cannot
    bl dt_setup
    cbnz x0, cannot
    bl chk_setup
    say "ScanDisk is now checking drive "
    address x0, drive_text
    bl puts
    say "\r\n\r\n"
    // A quiet look first: the file list, to see whether any is open.
    mov x2, #1
    stg x2, chk_quiet
    bl chk_volume
    stg xzr, chk_quiet
    ldg x2, check_only
    cbnz x2, 2f
    mov x0, x19
    bl chk_files_open
    cbz x0, 1f
    say "Files are open on this drive: nothing will be changed.\r\n"
    mov x2, #1
    stg x2, check_only
    b 2f
1:
    bl dt_probe_write
    cbz x0, 2f
    address x0, dt_msg_protect
    bl puts
    say "Use /CHECKONLY to check it without changes.\r\n"
    mov x0, #2
    leave
2:
    // Media descriptor: asked here, written after the FATs are settled.
    say "Checking media descriptor ...\r\n"
    bl check_media
    mov x21, x0                 // media byte to restore, or 0
    say "Checking file allocation tables ...\r\n"
    bl check_copies
    cbz x21, 3f
    orr x1, x21, #0x0fffff00
    mov x0, #0
    bl dt_set
    bl chk_flush
3:
    say "Checking directory structure ...\r\n"
    bl chk_volume
    ldg x2, chk_problems
    ldg x3, extra_problems
    add x2, x2, x3
    stg x2, total_problems
    ldg x2, chk_left
    ldg x3, extra_left
    add x2, x2, x3
    stg x2, total_left
    // The rest counts into the same totals.
    stg xzr, chk_problems
    stg xzr, chk_left
    ldg x2, g_type
    cmp x2, #32
    b.ne 4f
    say "Checking free space count ...\r\n"
    bl check_fsinfo
4:
    ldg x2, options
    tbz x2, #2, 5f
    say "Checking the surface ...\r\n"
    bl check_surface
5:
    bl dt_sync
    ldg x2, total_problems
    ldg x3, chk_problems
    add x22, x2, x3
    ldg x2, total_left
    ldg x3, chk_left
    add x23, x2, x3
    stg xzr, extra_problems
    stg xzr, extra_left
    bl crlf
    cbnz x22, 6f
    say "ScanDisk found no problems on this drive.\r\n"
    b 8f
6:
    cbnz x23, 7f
    say "ScanDisk found problems and fixed them all.\r\n"
    b 8f
7:
    say "ScanDisk found problems that are NOT fixed.\r\n"
8:
    ldg x2, options
    tbnz x2, #4, 9f
    bl summary
9:
    mov x0, #0
    cbz x22, 10f
    mov x0, #254
    cbz x23, 10f
    mov x0, #255
10:
    leave
cannot:
    mov x0, #2
    leave

// x0 = problem class: asked once per class unless /AUTOFIX or /CHECKONLY.
chk_ask:
    enter
    mov x19, x0
    ldg x2, check_only
    cbnz x2, 8f
    ldg x2, options
    tbnz x2, #0, 7f
    address x20, answers
    ldr x21, [x20, x19, lsl #3]
    cbnz x21, 5f
    bl dt_sync                  // Ctrl-C may end us while we wait
1:
    say "(F)ix It, (D)on't Fix It, or e(X)it? "
    dos 0x01
    mov x22, x0
    bl crlf
    cmp x22, #26                // no more input
    b.eq 3f
    mov x0, x22
    bl toupper
    and x22, x0, #0xff
    mov x21, #1
    cmp x22, #'F'
    b.eq 4f
    mov x21, #2
    cmp x22, #'D'
    b.eq 4f
    cmp x22, #'X'
    b.ne 1b
3:
    say "ScanDisk ended before finishing.\r\n"
    bl dt_sync
    mov x0, #3
    b exit
4:
    str x21, [x20, x19, lsl #3]
5:
    cmp x21, #1
    b.ne 8f
    mov x0, #1
    leave
7:
    say "  (fixing)\r\n"
    mov x0, #1
    leave
8:
    mov x0, #0
    leave

// A problem found outside chk_volume, before it (which resets the counters):
// x0 = class, x1 = message. Returns x0 = 1 to fix.
extra_problem:
    enter
    mov x19, x0
    mov x20, x1
    stg xzr, chk_problems
    stg xzr, chk_left
    address x9, chk_path
    strb wzr, [x9]
    bl chk_problem
    mov x21, x0
    ldg x2, extra_problems
    ldg x3, chk_problems
    add x2, x2, x3
    stg x2, extra_problems
    ldg x2, extra_left
    ldg x3, chk_left
    add x2, x2, x3
    stg x2, extra_left
    mov x0, x21
    leave

// Returns x0 = the media byte to put back into FAT entry 0, or 0.
check_media:
    enter
    mov x0, #0
    mov x1, #1
    ldg x2, g_io
    bl dt_read
    cbnz x0, chk_read_failed
    ldg x9, g_io
    ldrb w19, [x9, #21]         // the BPB's media byte
    cmp w19, #0xf0
    b.eq 1f
    cmp w19, #0xf8
    b.hs 1f
    mov x0, #CL_NAME
    address x1, msg_bpb_media
    bl extra_problem
    b 8f
1:
    ldg x9, g_fat_raw
    ldrb w2, [x9]
    cmp w2, w19
    b.ne 2f
    ldrb w2, [x9, #1]
    ldg x3, g_type
    cmp x3, #12
    b.ne 11f
    orr w2, w2, #0xf0
11:
    cmp w2, #0xff
    b.eq 8f
2:
    mov x0, #CL_MEDIA
    address x1, msg_media
    bl extra_problem
    cbz x0, 8f
    mov x0, x19
    leave
8:
    mov x0, #0
    leave

// Compares the FAT copies; when they differ, the one the directory tree
// agrees with best (copy 1 on a tie) replaces the others.
check_copies:
    enter
    // Output redirected to this drive may have grown since dt_setup.
    bl dt_fat_reload
    cbnz x0, chk_read_failed
    ldg x19, g_nfats
    cmp x19, #2
    b.lo 99f
    ldg x20, g_fat_secs
    ldg x21, g_bps
    mul x22, x20, x21           // bytes of one FAT
    add x0, x22, #8
    bl dt_alloc
    mov x23, x0                 // second buffer
    mov x24, #0                 // bit n: copy n differs from copy 0
    mov x25, #1
1:
    cmp x25, x19
    b.hs 2f
    mov x0, x25
    mov x1, x23
    bl dt_fat_read
    cbnz x0, chk_read_failed
    ldg x0, g_fat_raw
    mov x1, x23
    mov x2, x22
    bl same_bytes
    cbnz x0, 11f
    mov x2, #1
    lsl x2, x2, x25
    orr x24, x24, x2
11:
    add x25, x25, #1
    b 1b
2:
    cbz x24, 99f
    // Score every distinct copy with a quiet check.
    mov x25, #0                 // candidate
    mov x26, #0                 // best
    mov x27, #-1                // its score
    orr x24, x24, #1
3:
    cmp x25, x19
    b.hs 4f
    lsr x2, x24, x25
    tbz x2, #0, 31f
    mov x0, x25
    ldg x1, g_fat_raw
    bl dt_fat_read
    cbnz x0, chk_read_failed
    bl dt_fat_decode
    mov x2, #1
    stg x2, chk_quiet
    bl chk_volume
    stg xzr, chk_quiet
    ldg x2, chk_problems
    ldg x3, chk_lost_clusters
    add x2, x2, x3
    cmp x2, x27
    b.hs 31f
    mov x27, x2
    mov x26, x25
31:
    add x25, x25, #1
    b 3b
4:
    say "The sounder copy of the FAT is number "
    add x0, x26, #1
    mov x1, #0
    bl put_dec
    bl crlf
    mov x0, #CL_COPIES
    address x1, msg_copies
    bl extra_problem
    mov x25, x0
    // Analyse the chosen copy; unfixed, the one DOS itself uses.
    mov x0, x26
    cmp x25, #0
    csel x0, x0, xzr, ne
    ldg x1, g_fat_raw
    bl dt_fat_read
    cbnz x0, chk_read_failed
    bl dt_fat_decode
    cbz x25, 99f
    mov x26, #0                 // copy
5:
    cmp x26, x19
    b.hs 6f
    mov x0, x26
    mov x1, x23
    bl dt_fat_read
    cbnz x0, chk_read_failed
    mov x27, #0                 // sector
51:
    cmp x27, x20
    b.hs 53f
    ldg x0, g_fat_raw
    madd x0, x27, x21, x0
    madd x1, x27, x21, x23
    mov x2, x21
    bl same_bytes
    cbnz x0, 52f
    ldg x9, g_fat_dirty
    mov w2, #1
    strb w2, [x9, x27]
52:
    add x27, x27, #1
    b 51b
53:
    add x26, x26, #1
    b 5b
6:
    bl chk_flush
99:
    leave

// x0, x1 = buffers, x2 = bytes: x0 = 1 if equal.
same_bytes:
1:
    cbz x2, 2f
    ldrb w3, [x0], #1
    ldrb w4, [x1], #1
    sub x2, x2, #1
    cmp w3, w4
    b.eq 1b
    mov x0, #0
    ret
2:
    mov x0, #1
    ret

// Returns x0 = clusters whose entry is x0.
count_value:
    ldg x9, g_fat
    ldg x10, g_maxc
    mov x11, #2
    mov x12, #0
1:
    cmp x11, x10
    b.hs 2f
    ldr w2, [x9, x11, lsl #2]
    cmp w2, w0
    cinc x12, x12, eq
    add x11, x11, #1
    b 1b
2:
    mov x0, x12
    ret

// FAT32 FSINFO: a free count that is set must be right. The kernel does not
// maintain it, so the repair is "unknown" (FFFFFFFFh).
check_fsinfo:
    enter
    mov x0, #0
    mov x1, #1
    ldg x2, g_io
    bl dt_read
    cbnz x0, chk_read_failed
    ldg x9, g_io
    ldrh w19, [x9, #48]
    cbz x19, 9f
    ldrh w2, [x9, #14]          // inside the reserved area
    cmp x19, x2
    b.hs 9f
    mov x0, x19
    mov x1, #1
    ldg x2, g_io
    bl dt_read
    cbnz x0, chk_read_failed
    ldg x9, g_io
    ldr w2, [x9]
    mov w3, #0x5252
    movk w3, #0x4161, lsl #16
    cmp w2, w3
    b.ne 9f
    ldr w2, [x9, #484]
    mov w3, #0x7272
    movk w3, #0x6141, lsl #16
    cmp w2, w3
    b.ne 9f
    ldr w20, [x9, #488]
    cmn w20, #1
    b.eq 9f
    mov x0, #0
    bl count_value
    cmp x0, x20
    b.eq 9f
    address x9, chk_path
    strb wzr, [x9]
    mov x0, #CL_FSINFO
    address x1, msg_fsinfo
    bl chk_problem
    cbz x0, 9f
    ldg x9, g_io
    mov w2, #-1
    str w2, [x9, #488]
    mov x0, x19
    mov x1, #1
    ldg x2, g_io
    bl dt_write
    cbnz x0, chk_write_failed
9:
    leave

// Reads every data cluster (64 sectors at a time, one by one on an error).
check_surface:
    enter
    mov x19, #2                 // cluster
    mov x24, #0                 // last percentage shown
    ldg x20, g_spc
    mov x2, #64
    udiv x21, x2, x20           // clusters per chunk
    cmp x21, #0
    cinc x21, x21, eq
1:
    ldg x22, g_maxc
    cmp x19, x22
    b.hs 9f
    sub x2, x22, x19
    cmp x2, x21
    csel x23, x2, x21, lo       // clusters now
    mov x0, x19
    bl dt_cluster_sector
    mul x1, x23, x20
    ldg x2, g_io
    bl dt_read
    cbz x0, 4f
    mov x25, #0
2:
    cmp x25, x23
    b.hs 4f
    add x0, x19, x25
    bl dt_cluster_sector
    mov x1, x20
    ldg x2, g_io
    bl dt_read
    cbz x0, 3f
    add x0, x19, x25
    bl bad_cluster
3:
    add x25, x25, #1
    b 2b
4:
    add x19, x19, x23
    sub x2, x19, #2
    mov x3, #100
    mul x2, x2, x3
    ldg x3, g_nclus
    udiv x2, x2, x3
    cmp x2, x24
    b.eq 1b
    mov x24, x2
    mov x0, x24
    mov x1, #3
    bl put_dec
    say "% complete\r"
    b 1b
9:
    say "100% complete\r\n"
    leave

// x0 = a cluster that cannot be read.
bad_cluster:
    enter
    mov x19, x0
    bl dt_get
    mov w2, #0xfff7
    movk w2, #0x0fff, lsl #16
    cmp w0, w2
    b.eq 9f                     // already marked
    mov x20, x0                 // its entry
    say "Cluster "
    mov x0, x19
    mov x1, #0
    bl put_dec
    say " cannot be read. "
    address x9, chk_path
    strb wzr, [x9]
    ldg x9, g_owner
    ldr w21, [x9, x19, lsl #2]
    cbnz w21, 2f
    cbnz x20, 3f
    // Free: keep it from being used.
    mov x0, #CL_SURFACE
    address x1, msg_bad_free
    bl chk_problem
    cbz x0, 9f
    mov x0, x19
    mov x1, #0xfff7
    movk x1, #0x0fff, lsl #16
    bl dt_set
    bl chk_flush
    b 9f
2:
    ldg x9, g_items
    sub x21, x21, #1
    mov x2, #IT_SIZE
    madd x22, x21, x2, x9
    ldg x2, chk_nitems
    cmp x21, x2
    b.hs 3f
    ldr w23, [x22, #IT_DIR]
    ldrh w24, [x22, #IT_ENT]
    ldrh w2, [x22, #IT_ATTR]
    cmp w2, #0x16               // the FAT32 root
    b.eq 3f
    cmp w2, #0x20
    b.ne 21f
    cbz w23, 22f
21:
    b 23f
22:
    // Root entry or recovered chain: the entry index says nothing for the
    // latter, so name it only when it starts where the item does.
    mov x0, #0
    bl chk_load
    mov x0, x24
    bl dt_ent
    bl dt_entry_cluster
    ldr w2, [x22, #IT_FIRST]
    cmp x0, x2
    b.ne 3f
23:
    mov x0, x23
    bl chk_load
    mov x0, x23
    mov x1, x24
    bl chk_set_path
3:
    mov x0, #CL_NAME            // cannot be repaired here
    address x1, msg_bad_used
    bl chk_problem
9:
    leave

summary:
    enter
    bl crlf
    ldg x19, g_cb
    ldg x0, g_nclus
    mul x0, x0, x19
    mov x1, #15
    bl put_dec_commas
    say " bytes total disk space\r\n"
    mov x0, #0xfff7
    movk x0, #0x0fff, lsl #16
    bl count_value
    cbz x0, 1f
    mul x0, x0, x19
    mov x1, #15
    bl put_dec_commas
    say " bytes in bad sectors\r\n"
1:
    ldg x0, chk_dir_clusters
    mul x0, x0, x19
    mov x1, #15
    bl put_dec_commas
    say " bytes in "
    ldg x0, chk_dirs
    mov x1, #0
    bl put_dec
    say " folders\r\n"
    ldg x0, chk_hidden_clusters
    mul x0, x0, x19
    mov x1, #15
    bl put_dec_commas
    say " bytes in "
    ldg x0, chk_hidden_files
    mov x1, #0
    bl put_dec
    say " hidden files\r\n"
    ldg x0, chk_user_clusters
    mul x0, x0, x19
    mov x1, #15
    bl put_dec_commas
    say " bytes in "
    ldg x0, chk_user_files
    mov x1, #0
    bl put_dec
    say " user files\r\n"
    mov x0, #0
    bl count_value
    mov x20, x0
    mul x0, x0, x19
    mov x1, #15
    bl put_dec_commas
    say " bytes available on disk\r\n\r\n"
    mov x0, x19
    mov x1, #15
    bl put_dec_commas
    say " bytes in each allocation unit\r\n"
    ldg x0, g_nclus
    mov x1, #15
    bl put_dec_commas
    say " total allocation units on disk\r\n"
    mov x0, x20
    mov x1, #15
    bl put_dec_commas
    say " available allocation units on disk\r\n"
    leave

.section .rodata
sw_help: .asciz "?"
switch_table:                   // in option bit order
    .asciz "AUTOFIX"
    .asciz "CHECKONLY"
    .asciz "SURFACE"
    .asciz "NOSAVE"
    .asciz "NOSUMMARY"
    .asciz "ALL"
    .byte 0
msg_media: .asciz "The media descriptor in the FAT is wrong"
msg_bpb_media: .asciz "The media descriptor in the boot record is invalid"
msg_copies: .asciz "The copies of the file allocation table differ"
msg_fsinfo: .asciz "The free space count of the drive is wrong"
msg_bad_free: .asciz "It is free (marked bad if fixed)"
msg_bad_used: .asciz "It holds data"
.section .data
drive_text: .asciz "A:"
.section .bss
.balign 8
options: .skip 8
check_only: .skip 8
answers: .skip 8 * CL_COUNT
total_problems: .skip 8
total_left: .skip 8
extra_problems: .skip 8
extra_left: .skip 8
