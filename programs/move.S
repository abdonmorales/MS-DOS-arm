// SPDX-License-Identifier: MIT
// MOVE [/Y | /-Y] [d:][path]file1[,...] destination (MS-DOS 6): moves files,
// or renames a directory. On one drive a file is renamed (56h); to another
// drive it is copied with its date, time and attributes, every write and the
// close are checked, and only then is the source deleted. A destination file
// is renamed aside first and deleted only once its replacement is complete,
// so a failure (or naming one file twice) loses nothing. Overwriting is
// confirmed unless /Y, or COPYCMD holds /Y; /-Y always asks. DOS 6.22 did
// not ask inside batch files: a program here cannot know that, so it asks.
// ERRORLEVEL 0 when everything asked for was moved, 1 otherwise.
.include "lib.inc"
.equ PATH_MAX, 258              // "d:" plus the kernel's 255
.equ PBUF, 264
.equ TN_CUT, 126                // 60h returns no more: longer may be cut
.equ MAX_ITEMS, 64
.equ LIST_SIZE, 262144
.equ BUF_SIZE, 65536
.equ A_RO, 1
.equ A_HS, 6
.equ A_DIR, 16
.equ A_SET, 0x27                // what 43h can set

main:
    enter
    mov x19, x0                 // cursor
    address x20, item_space     // next free byte of the copies
    mov x21, #0                 // items
    mov x22, #0                 // /Y or /-Y: 1 or -1
    mov x25, #0                 // commas seen, one bit per item
parse:
    ldrb w2, [x19]
    cbz w2, parsed
    cmp w2, #' '
    b.eq 1f
    cmp w2, #9
    b.eq 1f
    cmp w2, #13
    b.eq 1f
    cmp w2, #';'
    b.eq 1f
    cmp w2, #'/'
    b.eq switch
    cmp w2, #','
    b.ne item
    // A comma belongs to the item before it.
    cbz x21, syntax
    sub x3, x21, #1
    mov x4, #1
    lsl x4, x4, x3
    tst x25, x4
    b.ne syntax
    orr x25, x25, x4
1:
    add x19, x19, #1
    b parse
item:
    cmp x21, #MAX_ITEMS - 1
    b.hs too_many
    address x9, items
    str x20, [x9, x21, lsl #3]
    add x21, x21, #1
    // Quotes protect what is inside them ("My Dir"\x is one name).
    mov x3, #0
    mov x4, #0                  // inside quotes
3:
    ldrb w2, [x19]
    cbz w2, 5f
    cmp w2, #'"'
    b.ne 31f
    eor x4, x4, #1
    add x19, x19, #1
    b 3b
31:
    cbnz x4, 4f
    cmp w2, #' '
    b.eq 5f
    cmp w2, #9
    b.eq 5f
    cmp w2, #13
    b.eq 5f
    cmp w2, #','
    b.eq 5f
    cmp w2, #';'
    b.eq 5f
    cmp w2, #'/'
    b.eq 5f
4:
    add x19, x19, #1
    cmp x3, #PATH_MAX
    b.hs too_long
    strb w2, [x20, x3]
    add x3, x3, #1
    b 3b
5:
    strb wzr, [x20, x3]
    cbz x3, syntax
    add x20, x20, x3
    add x20, x20, #1
    b parse
switch:
    add x19, x19, #1
    address x23, word
    mov x3, #0
1:
    ldrb w2, [x19]
    cbz w2, 2f
    cmp w2, #' '
    b.eq 2f
    cmp w2, #9
    b.eq 2f
    cmp w2, #13
    b.eq 2f
    cmp w2, #'/'
    b.eq 2f
    cmp w2, #','
    b.eq 2f
    add x19, x19, #1
    cmp x3, #7
    b.hs bad_switch
    strb w2, [x23, x3]
    add x3, x3, #1
    b 1b
2:
    strb wzr, [x23, x3]
    mov x0, x23
    address x1, sw_help
    bl strcmpi
    cbz x0, help
    mov x0, x23
    address x1, sw_yes
    bl strcmpi
    cbnz x0, 3f
    mov x22, #1
    b parse
3:
    mov x0, x23
    address x1, sw_no
    bl strcmpi
    cbnz x0, bad_switch
    mov x22, #-1
    b parse
parsed:
    cmp x21, #2
    b.lo missing
    // Every source but the last is followed by a comma; the list's last
    // item and the destination are not.
    sub x2, x21, #2
    mov x3, #1
    lsl x3, x3, x2
    sub x3, x3, #1
    cmp x25, x3
    b.ne syntax
    sub x21, x21, #1            // sources
    address x9, nsources
    str x21, [x9]
    // /Y, /-Y, or else COPYCMD.
    cmp x22, #0
    b.gt 2f
    b.lt 3f
    address x0, copycmd
    bl getenv
    cbz x0, 3f
    mov x23, x0
    address x1, copy_no
    mov x2, #1
    bl strstr
    cbnz x0, 3f
    mov x0, x23
    address x1, copy_yes
    mov x2, #1
    bl strstr
    cbz x0, 3f
2:
    address x9, yes_all
    mov x10, #1
    str x10, [x9]
3:
    address x9, items
    ldr x24, [x9, x21, lsl #3]  // destination
    mov x0, x24
    bl has_wild
    cbnz x0, bad_destination
    // A trailing '\' says "directory"; strip it unless it is a root.
    address x9, trailing
    str xzr, [x9]
    mov x0, x24
    bl strip_slash
    address x9, trailing
    str x0, [x9]
    // One source that is a directory: rename it.
    cmp x21, #1
    b.ne files
    address x9, items
    ldr x23, [x9]
    mov x0, x23
    bl has_wild
    cbnz x0, files
    mov x0, x23
    bl strip_slash
    mov x0, x23
    bl get_attr
    cbnz x1, files
    tbz x0, #4, files
    tst x0, #A_HS
    b.ne files
    mov x0, x23
    mov x1, x24
    bl move_directory
    leave
files:
    mov x0, #0x23               // gone again when the program ends
    address x1, on_break
    dos 0x25
    bl collect
    address x9, matches
    ldr x26, [x9]
    cbz x26, finish
    // More than one file needs a directory.
    mov x27, #0                 // destination is a directory
    mov x28, #0                 // several
    cmp x26, #1
    b.hi 1f
    cmp x21, #1
    b.eq 2f
1:
    mov x28, #1
2:
    mov x0, x24
    bl is_device
    cbnz x0, bad_destination
    mov x0, x24
    bl dir_state
    cmp x0, #1
    b.eq 5f
    cmp x0, #2
    b.ne 3f
    cbnz x28, many_to_one       // an existing file
    address x9, trailing
    ldr x10, [x9]
    cbnz x10, bad_destination
    b 6f
3:
    address x9, trailing        // missing
    ldr x10, [x9]
    orr x10, x10, x28
    cbz x10, 6f
4:
    say "Make directory \""
    mov x0, x24
    bl puts
    say "\"? [yn]"
    mov x0, #0
    bl read_answer
    cbz x0, 4b
    cmp x0, #'Y'
    b.ne not_moved
    mov x0, x24
    dos 0x39
    cbz x1, 5f
    say "Unable to create directory - "
    mov x0, x24
    bl puts
    bl crlf
    mov x0, #1
    leave
5:
    mov x27, #1
6:
    address x23, list
7:
    ldrb w2, [x23]
    cbz w2, finish
    mov x0, x23
    address x1, spath
    bl strcpy
    cbz x27, 8f
    mov x0, x23
    bl basename
    mov x1, x0
    mov x0, x24
    address x2, dpath
    bl join_bounded
    cbnz x0, 9f
    mov x0, x23
    address x1, msg_too_long
    bl report_source
    b 91f
8:
    mov x0, x24
    address x1, dpath
    bl strcpy
9:
    bl move_file
    address x9, critical
    str xzr, [x9]
    address x9, broken          // Ctrl-C: stop between files
    ldr x10, [x9]
    cbz x10, 91f
    bl set_failed
    b finish
91:
    mov x0, x23
    bl strlen
    add x23, x23, x0
    add x23, x23, #1
    b 7b
finish:
    address x9, failed
    ldr x0, [x9]
    leave
not_moved:
    mov x0, #1
    leave
many_to_one:
    say "Cannot move multiple files to a single file\r\n"
    mov x0, #1
    leave
bad_destination:
    say "Invalid destination - "
    mov x0, x24
    bl puts
    bl crlf
    mov x0, #1
    leave
syntax:
    say "Invalid parameter\r\n"
    mov x0, #1
    leave
missing:
    say "Required parameter missing\r\n"
    mov x0, #1
    leave
too_many:
    say "Too many parameters\r\n"
    mov x0, #1
    leave
too_long:
    say "Path too long\r\n"
    mov x0, #1
    leave
bad_switch:
    say "Invalid switch\r\n"
    mov x0, #1
    leave
help:
    say "Moves files and renames directories.\r\n\r\n"
    say "MOVE [/Y | /-Y] [d:][path]file1[,...] destination\r\n\r\n"
    say "  destination  A directory, or a new name for one file or directory\r\n"
    say "  /Y           Overwrite existing files without asking\r\n"
    say "  /-Y          Ask before overwriting, whatever COPYCMD says\r\n"
    mov x0, #0
    leave

set_failed:
    address x9, failed
    mov x10, #1
    str x10, [x9]
    ret

// Lists the files of every source in `list` (NUL-separated, an empty name
// ends it) before anything moves, so a search never sees its own results.
collect:
    enter
    address x19, list
    address x20, list + LIST_SIZE - PBUF - 1
    mov x21, #0                 // source number
1:
    address x9, nsources
    ldr x10, [x9]
    cmp x21, x10
    b.hs 9f
    address x9, items
    ldr x22, [x9, x21, lsl #3]
    add x21, x21, #1
    mov x0, x22
    bl is_device
    cbnz x0, not_found
    mov x0, x22
    bl has_wild
    mov x23, x0
    cbnz x23, 2f
    mov x0, x22
    bl get_attr
    cbnz x1, not_found
    tst x0, #A_HS
    b.ne not_found
    tbz x0, #4, 2f
    mov x0, x22
    address x1, msg_is_dir
    bl report_source
    b 1b
2:
    address x0, dta
    mov x1, #280
    dos 0x1a
    mov x0, x22
    mov x1, #0
    dos 0x4e
    cbz x1, 3f
    cbnz x23, not_found
    // An explicit name the search does not match (an 8.3 alias).
    mov x0, x22
    mov x1, x19
    bl strcpy
    b 6f
3:
    mov x0, x22
    bl basename
    sub x24, x0, x22            // length of the directory part
    address x2, spath
    mov x3, #0
4:
    cmp x3, x24
    b.hs 5f
    ldrb w4, [x22, x3]
    strb w4, [x2, x3]
    add x3, x3, #1
    b 4b
5:
    strb wzr, [x2, x3]
52:                             // spath holds the directory part
    address x0, dta + 24
    bl strlen
    add x0, x0, x24
    cmp x0, #PATH_MAX
    b.ls 51f
    address x0, dta + 24
    address x1, msg_too_long
    bl report_source
    b 7f
51:
    cmp x19, x20
    b.hs list_full
    address x0, spath
    mov x1, x19
    bl strcpy
    mov x1, x0
    address x0, dta + 24
    bl strcpy
6:
    cmp x19, x20
    b.hs list_full
    mov x0, x19
    bl strlen
    add x19, x19, x0
    add x19, x19, #1
    address x9, matches
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    cbz x23, 1b
7:
    dos 0x4f
    cbz x1, 52b
    b 1b
not_found:
    say "File not found - "
    mov x0, x22
    bl puts
    bl crlf
    bl set_failed
    b 1b
list_full:
    say "Too many files\r\n"
    bl set_failed
    address x9, matches         // move nothing
    str xzr, [x9]
    leave
9:
    strb wzr, [x19]
    leave

// spath -> dpath, one file. Prints the outcome.
move_file:
    enter
    mov x19, #0                 // the old destination is renamed aside
    mov x22, #0                 // the destination existed
    address x20, spath
    address x21, dpath
    mov x0, x20
    address x1, sname
    bl truename
    cbnz x1, 90f
    mov x0, x21
    address x1, dname
    bl truename
    cbnz x1, 90f
    address x9, dname
    ldrb w2, [x9, #2]
    mov x0, #5
    cmp w2, #'/'                // a device
    b.eq 90f
    address x0, sname
    address x1, dname
    bl strcmp
    cbnz x0, 1f
    address x0, sname
    bl strlen
    cmp x0, #TN_CUT
    b.hs 1f
    b 91f
1:
    mov x0, x20
    bl get_attr
    cbnz x1, 90f
    mov x23, x0                 // source attributes
    mov x0, x21
    bl get_attr
    cbnz x1, 3f                 // no destination yet
    mov x22, #1
    mov x2, #(A_DIR | A_RO | A_HS)
    tst x0, x2
    mov x0, #5
    b.ne 90f
    // Keep the old file's own spelling. A name the search does not match
    // is an 8.3 alias of a longer one.
    bl adopt_name
    mov x25, x0
    address x9, yes_all
    ldr x10, [x9]
    cbnz x10, 2f
11:
    say "Overwrite "
    mov x0, x21
    bl put_path
    say " (Yes/No/All)?"
    mov x0, #1
    bl read_answer
    cbz x0, 11b
    cmp x0, #'N'
    b.eq 99f
    cmp x0, #'A'
    b.ne 2f
    address x9, yes_all
    mov x10, #1
    str x10, [x9]
2:
    bl hold_break
    bl set_aside
    cbnz x0, 90f
    mov x19, #1
    // Was that the source under another name?
    mov x0, x20
    bl get_attr
    cbz x1, 3f
    cbnz x25, 21f
    // It was, and dpath is only its alias: spath has the better name.
    address x0, apath
    mov x1, x20
    dos 0x56
    cbz x1, 91f
21:
    bl restore
    b 91f
3:
    bl hold_break
    // 56h refuses a read-only file: lift the attribute around it.
    tbz x23, #0, 4f
    mov x0, x20
    mov x1, #(A_SET & ~A_RO)
    and x1, x23, x1
    bl set_attr
    cbnz x1, 80f
4:
    mov x0, x20
    mov x1, x21
    dos 0x56
    cbnz x1, 5f
    tbz x23, #0, 8f
    mov x0, x21
    mov x1, #A_SET
    and x1, x23, x1
    bl set_attr
    b 8f
5:
    mov x24, x0
    tbz x23, #0, 51f
    mov x0, x20
    mov x1, #A_SET
    and x1, x23, x1
    bl set_attr
51:
    mov x0, x24
    cmp x0, #2                  // the source exists, so it is the
    b.ne 52f                    // destination's directory that does not
    mov x0, #3
    b 80f
52:
    cmp x0, #17                 // another drive
    b.ne 80f
    mov x0, x23
    bl copy_delete
    cbnz x0, 80f
8:
    cbz x19, 81f
    address x0, apath
    dos 0x41
81:
    bl put_pair
    say " [ok]\r\n"
    leave
80: // x0 = error; put the old destination back
    mov x24, x0
    cbz x19, 82f
    bl restore
82:
    mov x0, x24
90: // x0 = DOS error
    mov x24, x0
    address x9, broken          // Ctrl-C: said already
    ldr x10, [x9]
    cbnz x10, 99f
    bl put_pair
    say " ["
    mov x0, x24
    bl put_message
    say "]\r\n"
    bl set_failed
    leave
91:
    bl put_pair
    say " [Cannot move a file onto itself]\r\n"
    bl set_failed
    leave
99:
    bl set_failed
    leave

// Replaces the last component of dpath with the name the directory holds.
// Returns x0 = 1, or 0 when a search does not match the name.
adopt_name:
    enter
    address x0, dta
    mov x1, #280
    dos 0x1a
    address x0, dpath
    mov x1, #0
    dos 0x4e
    cbnz x1, 2f
    address x19, dpath
    mov x0, x19
    bl basename
    mov x20, x0
    bl strlen
    mov x21, x0
    address x0, dta + 24
    bl strlen
    cmp x0, x21
    b.ne 1f
    address x0, dta + 24
    mov x1, x20
    bl strcpy
1:
    mov x0, #1
    leave
2:
    mov x0, #0
    leave

// Renames dpath to an unused name in its directory, kept in apath.
// Returns x0 = 0, or a DOS error.
set_aside:
    enter
    address x19, dpath
    mov x0, x19
    bl basename
    sub x20, x0, x19            // directory part
    mov x21, #0
    mov x0, #3                  // too long for a temporary name
    add x2, x20, #8
    cmp x2, #PATH_MAX
    b.hi 9f
    address x22, apath
    mov x3, #0
1:
    cmp x3, x20
    b.hs 2f
    ldrb w4, [x19, x3]
    strb w4, [x22, x3]
    add x3, x3, #1
    b 1b
2:
    add x23, x22, x20
3:
    address x0, temp_name
    mov x1, x23
    bl strcpy
    mov x2, #10
    udiv x3, x21, x2
    msub x4, x3, x2, x21
    add w3, w3, #'0'
    add w4, w4, #'0'
    strb w3, [x23, #2]
    strb w4, [x23, #3]
    mov x0, x22
    bl get_attr
    cbz x1, 4f                  // taken
    mov x0, x19
    mov x1, x22
    dos 0x56
    cbnz x1, 9f
    mov x0, #0
    leave
4:
    add x21, x21, #1
    cmp x21, #100
    b.lo 3b
    mov x0, #5
9:
    leave

// Gives the file in apath its name back (dpath).
restore:
    frame
    address x0, apath
    address x1, dpath
    dos 0x56
    cbz x1, 1f
    say "The old file is kept as "
    address x0, apath
    bl puts
    bl crlf
1:
    unframe

// Copies spath to dpath (which must not exist) and deletes spath. x0 =
// source attributes. Returns x0 = 0, or a DOS error with nothing changed.
copy_delete:
    enter
    mov x19, x0
    mov x24, #0                 // error
    mov x25, #0                 // bytes
    address x0, spath
    mov x1, #0
    bl fopen
    cbnz x1, 90f
    mov x20, x0
    address x0, dpath
    mov x1, #0
    dos 0x5b
    cbz x1, 1f
    mov x24, x0
    mov x0, x20
    bl fclose
    b 91f
1:
    mov x21, x0
2:
    address x9, broken
    ldr x10, [x9]
    cbnz x10, 6f
    mov x0, x20
    address x1, buffer
    mov x2, #BUF_SIZE
    bl fread
    cbnz x1, 7f
    cbz x0, 3f
    mov x22, x0
    add x25, x25, x0
    mov x2, x0
    mov x0, x21
    address x1, buffer
    bl fwrite
    cbnz x1, 21f
    cmp x0, x22
    b.eq 2b
    mov x0, #39                 // disk full
    b 7f
21: // The kernel reports a full disk as error 5: ask how much is free.
    mov x23, x0
    address x9, dname           // the drive it is really on
    ldrb w0, [x9]
    sub x0, x0, #'A' - 1
    dos 0x36
    mov x3, x0
    mov x0, x23
    cbnz x1, 7f
    mul x3, x3, x2
    cmp x3, x22
    b.hs 7f
    mov x0, #39
    b 7f
3:
    mov x0, x20                 // the copy keeps the date and time
    mov x1, #0
    dos 0x57
    cbnz x1, 7f
    mov x0, x21
    mov x1, #1
    dos 0x57
    cbnz x1, 7f
    mov x0, x21
    dos 0x68
    cbnz x1, 7f
    mov x0, x21
    bl fclose
    cbnz x1, 71f
    mov x0, x20
    bl fclose
    // The whole file must be there before the source goes.
    address x0, dpath
    mov x1, #0
    bl fopen
    cbnz x1, 72f
    mov x21, x0
    mov x1, #0
    mov x2, #2
    bl fseek
    mov x22, x0
    mov x23, x1
    mov x0, x21
    bl fclose
    mov x0, #29                 // write fault
    cbnz x23, 72f
    cmp x22, x25
    b.ne 72f
    address x0, dpath
    mov x1, #A_SET
    and x1, x19, x1
    bl set_attr
    cbnz x1, 72f
    tbz x19, #0, 4f
    address x0, spath
    mov x1, #(A_SET & ~A_RO)
    and x1, x19, x1
    bl set_attr
    cbnz x1, 72f
4:
    address x0, spath
    dos 0x41
    cbz x1, 95f
    mov x24, x0                 // the source stays, so the copy goes
    address x0, spath
    mov x1, #A_SET
    and x1, x19, x1
    bl set_attr
    b 8f
6:
    mov x0, #5
7: // failed with both files open
    mov x24, x0
    mov x0, x21
    bl fclose
71:
    mov x22, x24
    cbnz x22, 73f
    mov x24, x0
73:
    mov x0, x20
    bl fclose
    b 8f
72: // failed with both closed
    mov x24, x0
8:
    address x0, dpath
    mov x1, #0
    bl set_attr
    address x0, dpath
    dos 0x41
    b 91f
90:
    mov x24, x0
91:
    cbnz x24, 95f
    mov x24, #5
95:
    mov x0, x24
    leave

// Vector 23h. While a file is in between (one name aside, a copy half
// written) Ctrl-C is only noted; otherwise it ends the program as usual.
on_break:
    address x1, critical
    ldr x2, [x1]
    cbz x2, 1f
    address x1, broken
    mov x2, #1
    str x2, [x1]
    mov x0, #0
    ret
1:
    mov x0, #1
    ret

hold_break:
    address x9, critical
    mov x10, #1
    str x10, [x9]
    ret

// x0 = source directory, x1 = destination. Returns x0 = ERRORLEVEL.
move_directory:
    enter
    mov x19, x0
    mov x20, x1
    mov x0, x19
    address x1, spath
    bl strcpy
    mov x0, x20
    address x1, dpath
    bl strcpy
    mov x0, x19
    address x1, sname
    bl truename
    cbnz x1, denied_pair
    mov x0, x19
    bl basename
    ldrb w2, [x0]
    cbz w2, no_rename           // a root
    cmp w2, #'.'
    b.ne 1f
    ldrb w2, [x0, #1]
    cbz w2, no_rename
    cmp w2, #'.'
    b.ne 1f
    ldrb w2, [x0, #2]
    cbz w2, no_rename
1:
    address x0, sname
    bl strlen
    cmp x0, #3
    b.ls no_rename
    address x0, sname
    bl holds_cwd
    cbnz x0, current
    mov x0, x20
    bl is_device
    cbnz x0, denied_pair
    mov x0, x20
    address x1, dname
    bl truename
    cbnz x1, denied_pair
    address x0, sname
    address x1, dname
    bl strcmp
    cbz x0, rename              // the same name: only its case may change
    mov x0, x20
    bl dir_state
    cmp x0, #2
    b.eq onto_file
    cmp x0, #1
    b.ne check_below
    // Into an existing directory.
    mov x0, x19
    bl basename
    mov x1, x0
    mov x0, x20
    address x2, dpath
    bl join_bounded
    cbz x0, long_pair
    address x0, dpath
    address x1, dname
    bl truename
    cbnz x1, denied_pair
    address x0, dpath
    bl dir_state
    cbnz x0, exists
check_below:
    address x0, dname
    address x1, sname
    bl is_within
    cbnz x0, below
rename:
    address x0, spath
    address x1, dpath
    dos 0x56
    cbnz x1, 1f
    bl put_pair
    say " [ok]\r\n"
    mov x0, #0
    leave
1:
    cmp x0, #17
    b.eq other_drive
    mov x19, x0
    bl put_pair
    say " ["
    mov x0, x19
    bl put_message
    say "]\r\n"
    mov x0, #1
    leave
other_drive:
    address x21, msg_drive
    b refuse
no_rename:
    address x21, msg_no_rename
    b refuse
current:
    address x21, msg_current
    b refuse
onto_file:
    address x21, msg_onto_file
    b refuse
exists:
    address x21, msg_exists
    b refuse
below:
    address x21, msg_below
    b refuse
long_pair:
    address x21, msg_too_long
    b refuse
denied_pair:
    address x21, msg_denied
refuse:
    bl put_pair
    say " ["
    mov x0, x21
    bl puts
    say "]\r\n"
    mov x0, #1
    leave

// x0 = true name of a directory. Returns x0 = 1 if some drive's current
// directory is it or lies inside it.
holds_cwd:
    enter
    mov x19, x0
    mov x20, #'A'
1:
    address x0, drive_dot
    strb w20, [x0]
    address x1, cwd_name
    bl truename
    cbnz x1, 2f
    address x0, cwd_name
    mov x1, x19
    bl is_within
    cbnz x0, 9f
2:
    add x20, x20, #1
    cmp x20, #'Z'
    b.ls 1b
    mov x0, #0
9:
    leave

// x0, x1 = true names. Returns x0 = 1 if x0 is x1 or lies inside it.
is_within:
    mov x2, #0
1:
    ldrb w3, [x1, x2]
    cbz w3, 2f
    ldrb w4, [x0, x2]
    cmp w3, w4
    b.ne 4f
    add x2, x2, #1
    b 1b
2:
    ldrb w4, [x0, x2]
    cbz w4, 3f
    cmp w4, #'\\'
    b.ne 4f
3:
    mov x0, #1
    ret
4:
    mov x0, #0
    ret

// x0 = path, x1 = 128 bytes. x1 = 0, or 1 with a DOS error in x0.
truename:
    frame
    dos 0x60
    unframe

// x0 = path. Returns x0 = 1 if it names a character device.
is_device:
    frame
    address x1, cwd_name
    dos 0x60
    cbnz x1, 1f
    address x9, cwd_name
    ldrb w2, [x9, #2]
    cmp w2, #'/'
    cset x0, eq
    unframe
1:
    mov x0, #0
    unframe

// x0 = path: x1 = 0 and x0 = attributes, or x1 = 1 and x0 = the error.
get_attr:
    frame
    mov x1, #0
    dos 0x43
    unframe

// x0 = path, x1 = attributes.
set_attr:
    frame
    mov x2, x1
    mov x1, #1
    dos 0x43
    unframe

// x0 = destination. Returns 1 a directory, 2 a file, 0 nothing there.
dir_state:
    enter
    mov x19, x0
    bl strlen
    cbz x0, 3f
    add x1, x19, x0
    ldurb w2, [x1, #-1]
    cmp w2, #':'
    b.eq 1f
    cmp w2, #'\\'
    b.eq 1f
    mov x0, x19
    bl get_attr
    cbnz x1, 3f
    tbz x0, #4, 2f
1:  // "d:" and roots: the drive must exist
    mov x0, x19
    address x1, cwd_name
    dos 0x60
    cbnz x1, 3f
    mov x0, #1
    leave
2:
    mov x0, #2
    leave
3:
    mov x0, #0
    leave

// x0 = path: strips trailing backslashes, keeping "\" and "d:\". Returns
// x0 = 1 if there was one (or the path is only a root).
strip_slash:
    enter
    mov x19, x0
    mov x20, #0
    bl strlen
    mov x21, x0
1:
    cbz x21, 9f
    sub x2, x21, #1
    ldrb w3, [x19, x2]
    cmp w3, #'\\'
    b.ne 9f
    mov x20, #1
    cbz x2, 9f
    sub x4, x2, #1
    ldrb w4, [x19, x4]
    cmp w4, #':'
    b.eq 9f
    strb wzr, [x19, x2]
    mov x21, x2
    b 1b
9:
    mov x0, x20
    leave

// x0 = directory, x1 = name, x2 = output (PBUF). Returns x0 = 0 if the
// result would be longer than a path may be.
join_bounded:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl strlen
    mov x22, x0
    mov x0, x20
    bl strlen
    add x0, x0, x22
    add x0, x0, #1
    cmp x0, #PATH_MAX
    b.hi 1f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl join_path
    mov x0, #1
    leave
1:
    mov x0, #0
    leave

// x0 = path: prints it in full and in lower case ("a:\dir\name"), or as it
// is when that would be too long.
put_path:
    enter
    mov x19, x0
    address x20, shown
    ldrb w2, [x19]
    cbz w2, 1f
    ldrb w3, [x19, #1]
    cmp w3, #':'
    b.ne 1f
    add x19, x19, #2
    b 2f
1:
    dos 0x19
    add w2, w0, #'a'
2:
    strb w2, [x20]
    mov w3, #':'
    strb w3, [x20, #1]
    add x21, x20, #2            // next byte
    ldrb w3, [x19]
    cmp w3, #'\\'
    b.eq 5f
    mov w3, #'\\'
    strb w3, [x21], #1
    ldrb w2, [x20]
    orr w2, w2, #0x20
    sub w2, w2, #'a' - 1
    mov x0, x21
    mov x1, #256
    sxtw x2, w2
    dos 0x47
    cbnz x1, 5f
    ldrb w2, [x21]
    cbz w2, 5f
    mov x0, x21
    bl strlen
    add x21, x21, x0
    mov w3, #'\\'
    strb w3, [x21], #1
5:
    mov x0, x19
    bl strlen
    sub x2, x21, x20
    add x2, x2, x0
    cmp x2, #510
    b.hs 10f
    mov x0, x19
    mov x1, x21
    bl strcpy
    mov x19, x20
    mov x1, x20
8:
    ldrb w2, [x1]
    cbz w2, 9f
    sub w3, w2, #'A'
    cmp w3, #26
    b.hs 81f
    add w2, w2, #32
    strb w2, [x1]
81:
    add x1, x1, #1
    b 8b
9:
    mov x0, x19
    bl puts
    leave
10: // too long to qualify
    mov x0, x19
    bl puts
    leave

// "spath => dpath"
put_pair:
    frame
    address x0, spath
    bl put_path
    say " => "
    address x0, dpath
    bl put_path
    unframe

// x0 = DOS error.
put_message:
    frame
    cmp x0, #39
    b.ne 1f
    say "Insufficient disk space"
    unframe
1:
    cmp x0, #3
    b.ne 2f
    say "Path not found"
    unframe
2:
    cmp x0, #2
    b.ne 3f
    say "File not found"
    unframe
3:
    cmp x0, #5
    b.ne 4f
    say "Access denied"
    unframe
4:
    say "File/device error"
    unframe

// x0 = name, x1 = why it was not moved.
report_source:
    enter
    mov x19, x1
    bl puts
    say " ["
    mov x0, x19
    bl puts
    say "]\r\n"
    bl set_failed
    leave

// x0 = 1 to accept All. Reads a key: 'Y', 'N' or 'A', or 0 to ask again.
// Enter is passed over; the end of redirected input is No.
read_answer:
    enter
    mov x19, x0
1:
    dos 0x01
    and w0, w0, #255
    cmp w0, #13
    b.eq 1b
    cmp w0, #10
    b.eq 1b
    bl toupper
    mov x20, x0
    bl crlf
    cmp x20, #26
    b.eq 3f
    cbz x20, 3f
    cmp x20, #'Y'
    b.eq 4f
    cmp x20, #'N'
    b.eq 4f
    cbz x19, 2f
    cmp x20, #'A'
    b.eq 4f
2:
    mov x0, #0
    leave
3:
    mov x0, #'N'
    leave
4:
    mov x0, x20
    leave

.section .rodata
sw_help: .asciz "?"
sw_yes: .asciz "Y"
sw_no: .asciz "-Y"
copycmd: .asciz "COPYCMD"
copy_yes: .asciz "/Y"
copy_no: .asciz "/-Y"
temp_name: .asciz "~M00.$$$"
msg_too_long: .asciz "Path too long"
msg_is_dir: .asciz "Cannot move a directory with other files"
msg_denied: .asciz "Access denied"
msg_drive: .asciz "Cannot move a directory to another drive"
msg_no_rename: .asciz "Cannot move this directory"
msg_current: .asciz "Cannot move a current directory"
msg_onto_file: .asciz "Cannot move a directory onto a file"
msg_exists: .asciz "The destination already exists"
msg_below: .asciz "Cannot move a directory into itself"
.section .data
drive_dot: .asciz "A:."
.section .bss
.balign 8
nsources: .skip 8
matches: .skip 8
yes_all: .skip 8
failed: .skip 8
critical: .skip 8
broken: .skip 8
trailing: .skip 8
items: .skip 8 * MAX_ITEMS
item_space: .skip 16384
word: .skip 16
spath: .skip PBUF
dpath: .skip PBUF
apath: .skip PBUF
sname: .skip 128
dname: .skip 128
cwd_name: .skip 128
shown: .skip 520
.balign 8
dta: .skip 280
.balign 16
buffer: .skip BUF_SIZE
list: .skip LIST_SIZE
