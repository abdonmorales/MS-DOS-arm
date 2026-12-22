// SPDX-License-Identifier: MIT

// ARM DOS kernel access: this program reads or edits kernel tables (list of
// lists, drive table, block drivers), so it runs at EL1 (ABI.md).
.globl __armdos_kernel_access
.set __armdos_kernel_access, 1
// UNDELETE [d:][path][file] [/LIST] [/ALL] [/DT] (MS-DOS 6): brings back
// deleted directory entries by the "DOS method". DEL only marks the first
// byte of each slot with E5h and frees the FAT chain, so the first cluster
// and the size survive; the file is assumed to have been contiguous, and is
// recovered only when every cluster of that run is still free. A long name
// whose slots survive comes back with it, and its checksum gives back the
// lost first character of the 8.3 name.
.include "lib.inc"
.include "fatlib.inc"
.include "cds.inc"
.include "disktool.inc"
.equ OPT_LIST, 1
.equ OPT_ALL, 2

main:
    enter
    mov x19, x0
    mov x20, #0                 // options
    address x0, spec
    strb wzr, [x0]
1:
    mov x0, x19
    bl next_arg
    mov x19, x1
    mov x21, x0
    ldrb w2, [x21]
    cbz w2, 3f
    cmp w2, #'/'
    b.ne 2f
    add x0, x21, #1
    address x1, sw_help
    bl strcmpi
    cbz x0, usage
    mov x22, #OPT_LIST
    add x0, x21, #1
    address x1, sw_list
    bl strcmpi
    cbz x0, 11f
    mov x22, #OPT_ALL
    add x0, x21, #1
    address x1, sw_all
    bl strcmpi
    cbz x0, 11f
    add x0, x21, #1
    address x1, sw_dt
    bl strcmpi
    cbnz x0, bad_switch
    say "Delete Sentry and Delete Tracker are not provided: only the DOS method is available.\r\n"
    b 1b
11:
    orr x20, x20, x22
    b 1b
2:
    address x0, spec
    ldrb w2, [x0]
    cbnz w2, too_many
    mov x0, x21
    bl strlen
    cmp x0, #120
    b.hi bad_path
    mov x0, x21
    address x1, spec
    bl strcpy
    b 1b
3:
    stg x20, options
    bl split_spec
    address x0, spec
    bl path_drive_letter
    mov w0, w0
    bl toupper
    and x21, x0, #0xff
    bl dt_select
    cbnz x0, failed
    address x0, dir_text
    address x1, canon
    dos 0x60
    cbnz x1, bad_path
    address x2, canon
    ldrb w3, [x2]
    cmp x3, x21
    b.ne joined
    bl dt_setup
    cbnz x0, failed
    bl resolve_directory
    cbnz x0, failed
    say "\r\nDirectory: "
    address x0, canon
    bl puts
    say "\r\nFile specification: "
    address x0, pattern
    bl puts
    say "\r\n\r\n"
    bl scan_deleted
    mov x19, x0
    ldg x0, nfound
    cbnz x0, 4f
    say "No deleted entries found\r\n"
    b 5f
4:
    mov x1, #0
    bl put_dec
    say " deleted entries found"
    ldg x0, options
    tbnz x0, #0, 41f
    say ", "
    ldg x0, restored
    mov x1, #0
    bl put_dec
    say " undeleted"
41:
    bl crlf
5:
    mov x0, x19
    leave
usage:
    say "Recovers files that have been deleted.\r\n\r\n"
    say "UNDELETE [d:][path][filename] [/LIST] [/ALL] [/DT]\r\n\r\n"
    say "  /LIST  Lists the deleted files without recovering them.\r\n"
    say "  /ALL   Recovers without asking, choosing the missing first character.\r\n"
    say "  /DT    Delete Tracker is not provided; the DOS method is used.\r\n"
    mov x0, #0
    leave
bad_switch:
    say "Invalid switch\r\n"
    mov x0, #1
    leave
too_many:
    say "Too many parameters\r\n"
    mov x0, #1
    leave
bad_path:
    say "Path not found\r\n"
    mov x0, #1
    leave
joined:
    say "Cannot use a SUBSTed, ASSIGNed or JOINed drive\r\n"
failed:
    mov x0, #1
    leave

// Splits `spec` into `dir_text` (for TRUENAME) and `pattern`.
split_spec:
    enter
    address x19, spec
    mov x20, #0                 // length of the directory part
    mov x21, #0
1:
    ldrb w2, [x19, x21]
    cbz w2, 3f
    add x21, x21, #1
    cmp w2, #'\\'
    b.eq 2f
    cmp w2, #'/'
    b.eq 2f
    cmp w2, #':'
    b.ne 1b
2:
    mov x20, x21
    b 1b
3:
    // The whole specification names a directory: every file in it.
    cbz x21, 4f
    mov x0, x19
    bl has_wild
    cbnz x0, 4f
    mov x0, x19
    mov x1, #0
    dos 0x43
    cbnz x1, 4f
    tbz x0, #4, 4f
    mov x20, x21
4:
    add x0, x19, x20
    address x1, pattern
    bl strcpy
    address x0, pattern
    ldrb w2, [x0]
    cbnz w2, 5f
    address x0, star
    address x1, pattern
    bl strcpy
5:
    address x22, dir_text
    mov x0, x19
    mov x1, x22
    mov x2, x20
    bl dt_copy
    strb wzr, [x22, x20]
    // "" -> ".", "d:" and "x\" -> "d:." and "x\.".
    cbz x20, 6f
    sub x2, x20, #1
    ldrb w3, [x22, x2]
    cmp w3, #':'
    b.eq 6f
    cmp w3, #'\\'
    b.eq 6f
    cmp w3, #'/'
    b.ne 7f
6:
    mov w2, #'.'
    strb w2, [x22, x20]
    add x20, x20, #1
    strb wzr, [x22, x20]
7:
    leave

// Walks `canon` ("A:\DIR\SUB") on the raw volume; loads the directory and
// keeps its cluster in dir_cluster. Returns x0 = 0 / 1.
resolve_directory:
    enter
    mov x19, #0                 // cluster
    address x20, canon
    add x20, x20, #2
    mov x23, #0                 // depth
1:
    mov x0, x19
    mov x1, #-1
    bl dt_dir_load
    cbnz x1, 8f
2:
    ldrb w2, [x20]
    cmp w2, #'\\'
    b.ne 3f
    add x20, x20, #1
    b 2b
3:
    cbz w2, 7f
    mov x21, x20
4:
    ldrb w2, [x20]
    cbz w2, 5f
    cmp w2, #'\\'
    b.eq 5f
    add x20, x20, #1
    b 4b
5:
    ldrb w22, [x20]
    strb wzr, [x20]
    mov x0, x21
    bl dt_find
    strb w22, [x20]
    tbnz x0, #63, 9f
    bl dt_ent
    ldrb w2, [x0, #11]
    tbz w2, #4, 9f
    bl dt_entry_cluster
    mov x19, x0
    add x23, x23, #1
    cmp x23, #64
    b.hi 9f
    b 1b
7:
    stg x19, dir_cluster
    mov x0, #0
    leave
8:
    address x0, dt_msg_read
    bl puts
    mov x0, #1
    leave
9:
    say "Path not found\r\n"
    mov x0, #1
    leave

// Lists (and unless /LIST, recovers) the deleted entries of the loaded
// directory that match. Returns x0 = exit code.
scan_deleted:
    enter
    mov x19, #0                 // index
1:
    ldg x2, g_dir_entries
    cmp x19, x2
    b.hs 8f
    mov x0, x19
    bl dt_ent
    mov x20, x0
    ldrb w2, [x20]
    cbz w2, 8f
    cmp w2, #0xe5
    b.ne 7f
    ldrb w2, [x20, #11]
    tbnz w2, #3, 7f             // long-name slot or volume label
    address x1, saved
    mov x0, x20
    mov x2, #32
    bl dt_copy
    mov x0, x19
    bl deleted_long_name
    bl build_names
    bl matches_pattern
    cbz x0, 7f
    ldg x2, nfound
    add x2, x2, #1
    stg x2, nfound
    bl entry_state
    stg x0, state
    bl list_entry
    ldg x0, options
    tbnz x0, #0, 7f
    mov x0, x19
    bl undelete_entry
    cbnz x0, 9f
7:
    add x19, x19, #1
    b 1b
8:
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// x0 = index of the deleted short entry (copied in `saved`). Collects the
// long name from the deleted slots before it. Sets lfn_slots (0: none
// usable), lfn_name and first_char (the recovered 8.3 first byte, 0 none).
deleted_long_name:
    enter
    mov x19, x0
    mov x20, #0                 // slots taken
    mov x23, #0                 // their checksum
    address x21, lfn_name
    strb wzr, [x21]
    stg xzr, lfn_slots
    stg xzr, first_char
1:
    cmp x20, #20
    b.hs 3f
    sub x0, x19, x20
    subs x0, x0, #1
    b.lt 3f
    bl dt_ent
    mov x22, x0
    ldrb w2, [x22]
    cmp w2, #0xe5
    b.ne 3f
    ldrb w2, [x22, #11]
    and w2, w2, #0x3f
    cmp w2, #0x0f
    b.ne 3f
    ldrb w2, [x22, #13]
    cbz x20, 2f
    cmp x2, x23
    b.ne 3f
2:
    mov x23, x2
    mov x0, x22
    mov x2, #13
    madd x1, x20, x2, x21
    bl dt_lfn_piece
    add x20, x20, #1
    cbz x0, 1b
    b 4f
3:
    cbz x20, 9f
4:
    mov x2, #13
    mul x2, x20, x2
    strb wzr, [x21, x2]
    ldrb w2, [x21]
    cbz w2, 9f
    // The checksum determines the first byte of the 8.3 name exactly.
    address x24, saved
    mov x25, #1
5:
    address x1, probe_name
    mov x0, x24
    mov x2, #11
    bl dt_copy
    address x0, probe_name
    strb w25, [x0]
    bl dt_checksum
    cmp x0, x23
    b.eq 6f
    add x25, x25, #1
    cmp x25, #256
    b.lo 5b
    b 9f
6:
    // It must be the one the long name's short alias would start with.
7:
    ldrb w0, [x21], #1
    cmp w0, #' '
    b.eq 7b
    cmp w0, #'.'
    b.eq 7b
    bl toupper
    mov x26, x0
    bl valid_short_char
    cbnz x0, 71f
    mov x26, #'_'
71:
    cmp x25, x26
    b.ne 9f
    stg x25, first_char
    stg x20, lfn_slots
9:
    leave

// w0 = character. Returns x0 = 1 if an 8.3 name may start with it.
valid_short_char:
    sub w1, w0, #'A'
    cmp w1, #26
    b.lo 2f
    sub w1, w0, #'0'
    cmp w1, #10
    b.lo 2f
    address x1, short_specials
1:
    ldrb w2, [x1], #1
    cbz w2, 3f
    cmp w2, w0, uxtb
    b.ne 1b
2:
    mov x0, #1
    ret
3:
    mov x0, #0
    ret

// short_text from `saved` with first_char (or '?').
build_names:
    frame
    address x0, saved
    address x1, short_text
    bl dt_short_name
    ldg x2, first_char
    mov x3, #'?'
    cmp x2, #0
    csel x2, x3, x2, eq
    address x1, short_text
    strb w2, [x1]
    unframe

matches_pattern:
    frame
    ldg x2, lfn_slots
    cbz x2, 1f
    address x0, lfn_name
    mov x1, #0
    bl match_name
    cbnz x0, 2f
1:
    address x0, short_text
    ldg x2, first_char
    cmp x2, #0
    cset x1, eq                 // unknown first character matches any
    bl match_name
2:
    unframe

// x0 = name, x1 = 1 if its first character is unknown. DOS rules: "*.*"
// is everything, and "X.*" also matches "X".
match_name:
    enter
    mov x19, x0
    mov x20, x1
    address x0, pattern
    address x1, star
    bl strcmp
    cbz x0, 7f
    address x0, pattern
    mov x1, x19
    mov x2, x20
    bl glob
    cbnz x0, 8f
    // Names without an extension get the dot the pattern expects.
    mov x0, x19
1:
    ldrb w2, [x0], #1
    cmp w2, #'.'
    b.eq 6f
    cbnz w2, 1b
    mov x0, x19
    address x1, dotted
    bl strcpy
    mov w2, #'.'
    strb w2, [x0]
    strb wzr, [x0, #1]
    address x0, pattern
    address x1, dotted
    mov x2, x20
    bl glob
    b 8f
6:
    mov x0, #0                  // it has a dot: the first try was final
    b 8f
7:
    mov x0, #1
8:
    leave

// x0 = pattern, x1 = name, x2 = 1: the name's first character is unknown.
// Returns x0 = 1 on a match, ignoring case.
glob:
    mov x3, #0                  // last '*' in the pattern
    mov x4, #0                  // where it was tried in the name
    mov x5, x1                  // start of the name
1:
    ldrb w6, [x1]
    ldrb w7, [x0]
    cbz w6, 7f
    cmp w7, #'*'
    b.ne 2f
    add x0, x0, #1
    mov x3, x0
    mov x4, x1
    b 1b
2:
    cmp w7, #'?'
    b.eq 4f
    cbz x2, 21f
    cmp x1, x5
    b.ne 21f
    cbnz w7, 4f
21:
    sub w8, w6, #'a'
    cmp w8, #26
    b.hs 22f
    sub w6, w6, #32
22:
    sub w8, w7, #'a'
    cmp w8, #26
    b.hs 23f
    sub w7, w7, #32
23:
    cmp w6, w7
    b.ne 5f
4:
    add x0, x0, #1
    add x1, x1, #1
    b 1b
5:
    cbz x3, 8f
    mov x0, x3
    add x4, x4, #1
    mov x1, x4
    b 1b
7:
    ldrb w7, [x0], #1
    cmp w7, #'*'
    b.eq 7b
    cmp w7, #0
    cset x0, eq
    ret
8:
    mov x0, #0
    ret

// State of the entry in `saved`: 0 recoverable, 1 some clusters lost,
// 2 destroyed, 3 a directory. Sets first_cluster and need (clusters).
entry_state:
    enter
    address x19, saved
    mov x0, x19
    bl dt_entry_cluster
    mov x20, x0
    stg x20, first_cluster
    ldr w21, [x19, #28]
    ldg x2, g_cb
    add x22, x21, x2
    sub x22, x22, #1
    udiv x22, x22, x2
    stg x22, need
    ldrb w2, [x19, #11]
    tbnz w2, #4, 7f
    cbz x22, 5f                 // empty file
    ldg x23, g_maxc
    cmp x20, #2
    b.lo 6f
    cmp x20, x23
    b.hs 6f
    mov x0, x20
    bl dt_get
    cbnz x0, 6f
    mov x24, #1
1:
    cmp x24, x22
    b.hs 5f
    add x0, x20, x24
    cmp x0, x23
    b.hs 4f
    bl dt_get
    cbnz x0, 4f
    add x24, x24, #1
    b 1b
4:
    mov x0, #1
    leave
5:
    mov x0, #0
    leave
6:
    mov x0, #2
    leave
7:
    mov x0, #3
    leave

list_entry:
    enter
    address x19, saved
    // "?ILE    TXT" in columns.
    address x0, short_text
    ldrb w20, [x0]
    mov x0, x20
    bl putc
    mov x21, #1
1:
    ldrb w0, [x19, x21]
    bl putc
    cmp x21, #7
    b.ne 2f
    mov x0, #' '
    bl putc
2:
    add x21, x21, #1
    cmp x21, #11
    b.lo 1b
    ldrb w2, [x19, #11]
    tbz w2, #4, 3f
    say "     <DIR>   "
    b 4f
3:
    ldr w0, [x19, #28]
    mov x1, #13
    bl put_dec_commas
4:
    mov x0, #2
    bl spaces
    ldrh w21, [x19, #24]        // date
    ubfx x0, x21, #5, #4
    mov x1, #2
    bl put_dec
    mov x0, #'-'
    bl putc
    and x0, x21, #31
    mov x1, #2
    bl put_dec0
    mov x0, #'-'
    bl putc
    lsr x0, x21, #9
    add x0, x0, #1980
    mov x1, #100
    udiv x2, x0, x1
    msub x0, x2, x1, x0
    mov x1, #2
    bl put_dec0
    mov x0, #2
    bl spaces
    ldrh w21, [x19, #22]        // time
    lsr x22, x21, #11
    mov x23, #'a'
    cmp x22, #12
    b.lo 41f
    mov x23, #'p'
    sub x22, x22, #12
41:
    mov x2, #12
    cmp x22, #0
    csel x22, x2, x22, eq
    mov x0, x22
    mov x1, #2
    bl put_dec
    mov x0, #':'
    bl putc
    ubfx x0, x21, #5, #6
    mov x1, #2
    bl put_dec0
    mov x0, x23
    bl putc
    mov x0, #2
    bl spaces
    ldg x0, state
    cbz x0, 51f
    cmp x0, #1
    b.eq 52f
    cmp x0, #2
    b.eq 53f
    say "directory"
    b 6f
51:
    say "can be recovered"
    b 6f
52:
    say "some clusters lost"
    b 6f
53:
    say "destroyed"
6:
    ldg x0, lfn_slots
    cbz x0, 7f
    say "  "
    address x0, lfn_name
    bl puts
7:
    bl crlf
    leave

// x0 = index of the entry just listed. Returns x0 = 1 on a disk error.
undelete_entry:
    enter
    mov x19, x0
    ldg x2, state
    cmp x2, #3
    b.ne 1f
    say "  Deleted directories cannot be undeleted; skipped.\r\n"
    b 8f
1:
    cbz x2, 2f
    say "  The file cannot be fully recovered; skipped.\r\n"
    b 8f
2:
    ldg x2, options
    tbnz x2, #1, 3f
    address x0, q_undelete
    bl ask_yn
    cbz x0, 8f
3:
    // Long name: usable if nothing else answers to it.
    ldg x20, lfn_slots
    cbz x20, 4f
    address x0, lfn_name
    bl dt_find
    tbnz x0, #63, 4f
    say "  A file with the long name already exists; only the 8.3 name is restored.\r\n"
    mov x20, #0
4:
    // First character: the one the long name gives back, else ask.
    ldg x21, first_char
    cbz x21, 5f
    mov x0, x21
    bl name_is_free
    cbnz x0, 6f
    say "  The 8.3 name is taken; another first character is needed.\r\n"
5:
    ldg x2, options
    tbnz x2, #1, 55f
    say "  Please type the first character of "
    address x0, short_text
    bl puts
    say " (Enter skips): "
    dos 0x01
    mov x21, x0
    bl crlf
    cmp x21, #13
    b.eq 8f
    cmp x21, #27
    b.eq 8f
    cmp x21, #26                // end of input
    b.eq 8f
    mov x0, x21
    bl toupper
    and x21, x0, #0xff
    bl valid_short_char
    cbnz x0, 51f
    say "  Invalid character\r\n"
    b 5b
51:
    mov x0, x21
    bl name_is_free
    cbnz x0, 6f
    say "  Duplicate file name\r\n"
    b 5b
55:
    address x22, auto_chars
56:
    ldrb w21, [x22], #1
    cbz w21, 57f
    mov x0, x21
    bl name_is_free
    cbz x0, 56b
    b 6f
57:
    say "  No free name is left; skipped.\r\n"
    b 8f
6:
    bl restore                  // x19 index, x20 slots, x21 first character
    cbnz x0, 9f
8:
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// x0 = first character. Returns x0 = 1 if no live entry has that 8.3 name.
name_is_free:
    enter
    mov x19, x0
    address x0, short_text
    address x1, wanted
    bl strcpy
    address x0, wanted
    strb w19, [x0]
    bl dt_find
    lsr x0, x0, #63
    leave

// Writes the chain, then the entry (x19 index, x20 long-name slots, x21
// first character). Nothing is printed between re-reading the FAT and
// writing it, so output redirected to this drive cannot be overwritten.
restore:
    enter
    ldg x2, probed
    cbnz x2, 1f
    bl dt_probe_write
    cbnz x0, protected
    mov x2, #1
    stg x2, probed
1:
    bl dt_fat_reload
    cbnz x0, read_fail
    ldg x0, dir_cluster
    mov x1, #-1
    bl dt_dir_load
    cbnz x1, read_fail
    mov x0, x19
    bl dt_ent
    mov x22, x0
    address x1, saved
    mov x2, #0
2:
    ldrb w3, [x22, x2]
    ldrb w4, [x1, x2]
    cmp w3, w4
    b.ne changed
    add x2, x2, #1
    cmp x2, #32
    b.lo 2b
    bl entry_state
    cbnz x0, changed
    ldg x23, first_cluster
    ldg x24, need
    cbz x24, 4f
    mov x25, #0
3:
    add x0, x23, x25
    add x1, x0, #1
    add x2, x25, #1
    cmp x2, x24
    mov x3, #0xffff
    movk x3, #0x0fff, lsl #16
    csel x1, x3, x1, eq
    bl dt_set
    add x25, x25, #1
    cmp x25, x24
    b.lo 3b
    bl dt_flush
    cbnz x0, write_fail
4:
    mov x0, x19
    bl dt_ent
    mov x22, x0
    cbnz x24, 41f
    mov x1, #0                  // an empty file owns no cluster
    bl dt_entry_set_cluster
41:
    mov w2, #0x05
    cmp x21, #0xe5
    csel w2, w2, w21, eq
    strb w2, [x22]
    mov x0, x19
    bl dt_dir_write
    cbnz x0, write_fail
    cbz x20, 7f
    mov x0, x22
    bl dt_checksum
    mov x23, x0
    mov x24, #1
5:
    sub x0, x19, x24
    bl dt_ent
    mov w2, w24
    cmp x24, x20
    b.ne 6f
    orr w2, w2, #0x40
6:
    strb w2, [x0]
    strb w23, [x0, #13]
    sub x0, x19, x24
    bl dt_dir_write
    cbnz x0, write_fail
    add x24, x24, #1
    cmp x24, x20
    b.ls 5b
7:
    bl dt_sync
    ldg x2, restored
    add x2, x2, #1
    stg x2, restored
    say "  File successfully undeleted: "
    cbz x20, 71f
    address x0, lfn_name
    bl puts
    b 72f
71:
    address x0, short_text
    strb w21, [x0]
    bl puts
72:
    bl crlf
    mov x0, #0
    leave
changed:
    say "  The directory changed; skipped.\r\n"
    mov x0, #0
    leave
protected:
    address x0, dt_msg_protect
    bl puts
    mov x0, #1
    leave
read_fail:
    bl dt_sync
    address x0, dt_msg_read
    bl puts
    mov x0, #1
    leave
write_fail:
    bl dt_sync
    address x0, dt_msg_write
    bl puts
    mov x0, #1
    leave

.section .rodata
sw_help: .asciz "?"
sw_list: .asciz "LIST"
sw_all: .asciz "ALL"
sw_dt: .asciz "DT"
star: .asciz "*.*"
q_undelete: .asciz "Undelete (Y/N)? "
short_specials: .asciz "!#$%&'()-@^_`{}~"
auto_chars: .asciz "#%&0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
.section .bss
.balign 8
options: .skip 8
nfound: .skip 8
restored: .skip 8
probed: .skip 8
dir_cluster: .skip 8
lfn_slots: .skip 8
first_char: .skip 8
first_cluster: .skip 8
need: .skip 8
state: .skip 8
saved: .skip 32
probe_name: .skip 16
short_text: .skip 16
wanted: .skip 16
spec: .skip 128
dir_text: .skip 136
pattern: .skip 128
canon: .skip 136
lfn_name: .skip 272
dotted: .skip 280
