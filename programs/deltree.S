// SPDX-License-Identifier: MIT
// DELTREE [/Y] [d:]path [...] (MS-DOS 6): deletes files, and directories
// with everything in them, hidden, system and read-only entries included.
// Asks about each name first unless /Y. A wildcard matches files and
// directories. The root, "." and "..", and a directory that holds some
// drive's current directory are refused before anything is touched.
// The walk needs no stack: one path grows and shrinks, and after every
// deletion the search starts again. What cannot be deleted is counted for
// its level and passed over next time, so the walk always ends.
// ERRORLEVEL 0 when everything named was deleted, 1 otherwise.
.include "lib.inc"
.equ PATH_MAX, 258              // "d:" plus the kernel's 255
.equ PBUF, 272
.equ TN_CUT, 126                // 60h returns no more
.equ MAX_DEPTH, 132             // more than a path can hold
.equ MAX_ARGS, 64
.equ LIST_SIZE, 131072
.equ FIND_ALL, 0x16             // hidden, system and directories too
.equ A_RO, 1
.equ A_DIR, 16
.equ A_SET, 0x27

main:
    enter
    mov x19, x0                 // cursor
    mov x20, #0                 // names
    address x21, name_space     // next free byte of the copies
    // Not next_arg: it ends an argument at a closing quote, so "My Dir"\x
    // would name two things. Here quotes only protect what is inside them.
1:
    ldrb w2, [x19]
    cbz w2, 4f
    cmp w2, #' '
    b.eq 11f
    cmp w2, #9
    b.eq 11f
    cmp w2, #13
    b.eq 11f
    cmp w2, #','
    b.eq 11f
    cmp w2, #';'
    b.eq 11f
    cmp w2, #'/'
    b.eq 2f
    mov x3, #0                  // length
    mov x4, #0                  // inside quotes
12:
    ldrb w2, [x19]
    cbz w2, 16f
    cmp w2, #'"'
    b.ne 13f
    eor x4, x4, #1
    add x19, x19, #1
    b 12b
13:
    cbnz x4, 15f
    cmp w2, #' '
    b.eq 16f
    cmp w2, #9
    b.eq 16f
    cmp w2, #13
    b.eq 16f
    cmp w2, #','
    b.eq 16f
    cmp w2, #';'
    b.eq 16f
    cmp w2, #'/'
    b.eq 16f
15:
    add x19, x19, #1
    cmp x3, #PATH_MAX
    b.hs too_long
    strb w2, [x21, x3]
    add x3, x3, #1
    b 12b
16:
    strb wzr, [x21, x3]
    cbz x3, 1b
    cmp x20, #MAX_ARGS
    b.hs too_many
    address x9, names
    str x21, [x9, x20, lsl #3]
    add x20, x20, #1
    add x21, x21, x3
    add x21, x21, #1
    b 1b
11:
    add x19, x19, #1
    b 1b
2:
    ldrb w0, [x19, #1]
    cmp w0, #'?'
    b.eq 21f
    bl toupper
    cmp w0, #'Y'
    b.ne bad_switch
21:
    mov x22, x0
    ldrb w2, [x19, #2]
    cbz w2, 22f
    cmp w2, #' '
    b.eq 22f
    cmp w2, #9
    b.eq 22f
    cmp w2, #13
    b.eq 22f
    cmp w2, #'/'
    b.ne bad_switch
22:
    add x19, x19, #2
    cmp w22, #'?'
    b.eq help
    address x9, assume_yes
    mov x10, #1
    str x10, [x9]
    b 1b
4:
    cbz x20, missing
    mov x21, #0
5:
    address x9, names
    ldr x0, [x9, x21, lsl #3]
    bl delete_argument
    add x21, x21, #1
    cmp x21, x20
    b.lo 5b
    address x9, failed
    ldr x0, [x9]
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
    say "Deletes files, and directories with everything in them.\r\n\r\n"
    say "DELTREE [/Y] [d:]path [[d:]path...]\r\n\r\n"
    say "  /Y  Do not ask for confirmation\r\n\r\n"
    say "Hidden, system and read-only files are deleted too.\r\n"
    mov x0, #0
    leave

set_failed:
    address x9, failed
    mov x10, #1
    str x10, [x9]
    ret

// x0 = one name from the command line.
delete_argument:
    enter
    mov x19, x0
    // Trailing backslashes go, except a root's.
    bl strlen
    mov x20, x0
1:
    cmp x20, #1
    b.ls 2f
    sub x2, x20, #1
    ldrb w3, [x19, x2]
    cmp w3, #'\\'
    b.ne 2f
    sub x4, x20, #2
    ldrb w4, [x19, x4]
    cmp w4, #':'
    b.eq 2f
    strb wzr, [x19, x2]
    mov x20, x2
    b 1b
2:
    mov x0, x19
    bl basename
    mov x21, x0                 // last component
    sub x22, x21, x19           // length of the directory part
    ldrb w2, [x21]
    cbz w2, bare
    cmp w2, #'.'
    b.ne 3f
    ldrb w2, [x21, #1]
    cbz w2, refuse_dots
    cmp w2, #'.'
    b.ne 3f
    ldrb w2, [x21, #2]
    cbz w2, refuse_dots
3:
    mov x0, x21
    bl has_wild
    cbnz x0, wild
    mov x0, x19
    bl get_attr
    cbnz x1, not_found
    mov x1, x0
    mov x0, x19
    bl delete_top
    leave
bare:                           // "\", "d:\" or "d:"
    cbz x22, not_found
    sub x2, x21, #1
    ldrb w2, [x2]
    cmp w2, #':'
    b.eq refuse_dots
    say "Cannot delete the root directory - "
    b name_and_fail
refuse_dots:
    say "Cannot delete the current or parent directory - "
    b name_and_fail
not_found:
    say "File not found - "
name_and_fail:
    mov x0, x19
    bl puts
    bl crlf
    bl set_failed
    leave
wild:
    // Collect the matches first: deleting would disturb the search.
    address x0, dta
    mov x1, #280
    dos 0x1a
    mov x0, x19
    mov x1, #FIND_ALL
    dos 0x4e
    cbnz x1, not_found
    address x23, list
    address x24, list + LIST_SIZE - PBUF - 1
    mov x25, #0                 // matches
4:
    address x26, dta + 24
    mov x0, x26
    bl is_dots
    cbnz x0, 6f
    mov x0, x26
    bl strlen
    add x0, x0, x22
    cmp x0, #PATH_MAX
    b.ls 5f
    say "Path too long - "
    mov x0, x26
    bl puts
    bl crlf
    bl set_failed
    b 6f
5:
    cmp x23, x24
    b.lo 51f
    say "Too many files\r\n"
    bl set_failed
    leave                       // delete nothing
51:
    mov x2, #0
52:
    cmp x2, x22
    b.hs 53f
    ldrb w3, [x19, x2]
    strb w3, [x23, x2]
    add x2, x2, #1
    b 52b
53:
    mov x0, x26
    add x1, x23, x22
    bl strcpy
    add x23, x0, #1
    add x25, x25, #1
6:
    dos 0x4f
    cbz x1, 4b
    cbz x25, not_found
    strb wzr, [x23]
    address x23, list
7:
    ldrb w2, [x23]
    cbz w2, 9f
    mov x0, x23
    bl get_attr
    cbnz x1, 8f
    mov x1, x0
    mov x0, x23
    bl delete_top
    b 81f
8:
    say "File not found - "
    mov x0, x23
    bl puts
    bl crlf
    bl set_failed
81:
    mov x0, x23
    bl strlen
    add x23, x23, x0
    add x23, x23, #1
    b 7b
9:
    leave

// x0 = an existing name, x1 = its attributes: checks, asks and deletes it.
delete_top:
    enter
    mov x19, x0
    mov x20, x1
    address x1, top_name
    dos 0x60
    cbnz x1, denied
    address x9, top_name
    ldrb w2, [x9, #2]
    cmp w2, #'/'                // a device
    b.eq no_file
    tbz x20, #4, 2f
    address x0, top_name
    bl strlen
    cmp x0, #3
    b.ls root
    address x0, top_name
    bl holds_cwd
    cbnz x0, current
2:
    address x9, assume_yes
    ldr x10, [x9]
    cbnz x10, 4f
3:
    tbz x20, #4, 31f
    say "Delete directory \""
    mov x0, x19
    bl puts
    say "\" and all its subdirectories? [yn]"
    b 32f
31:
    say "Delete file \""
    mov x0, x19
    bl puts
    say "\"? [yn]"
32:
    bl read_answer
    cbz x0, 3b
    cmp x0, #'Y'
    b.eq 4f
    bl set_failed               // it is still there
    leave
4:
    say "Deleting "
    mov x0, x19
    bl puts
    say "...\r\n"
    tbz x20, #4, 5f
    mov x0, x19
    bl delete_tree
    leave
5:
    mov x0, x19
    mov x1, x20
    bl delete_file
    cbz x0, 6f
    bl report
6:
    leave
root:
    say "Cannot delete the root directory - "
    b 9f
current:
    say "Cannot delete a current directory - "
    b 9f
no_file:
    say "File not found - "
    b 9f
denied:
    say "Access denied - "
9:
    mov x0, x19
    bl puts
    bl crlf
    bl set_failed
    leave

// x0 = file, x1 = its attributes. Returns x0 = 0, or x0 = the path (still
// there, as it was).
delete_file:
    enter
    mov x19, x0
    mov x20, x1
    tbz x20, #0, 1f             // 41h refuses read-only files
    mov x1, #0
    bl set_attr
1:
    mov x0, x19
    dos 0x41
    cbz x1, 2f
    tbz x20, #0, 11f
    mov x0, x19
    mov x1, #A_SET
    and x1, x20, x1
    bl set_attr
11:
    mov x0, x19
    leave
2:
    mov x0, #0
    leave

// x0 = the path that stayed.
report:
    enter
    mov x19, x0
    say "Cannot delete "
    mov x0, x19
    bl puts
    say " - Access denied\r\n"
    bl set_failed
    leave

// x0 = directory: deletes it and everything below. x19 = depth, x20 = end
// of the path, x21 = entries of this level still to pass over.
delete_tree:
    enter
    address x22, cur
    mov x1, x22
    bl strcpy
    mov x20, x0
    address x23, skip           // per level: entries that would not go
    address x24, ends           // per level: path length of the parent
    mov x19, #0
    str xzr, [x23]
    address x9, top_name        // the drive it really is on
    ldrb w28, [x9]
level:
    ldr x21, [x23, x19, lsl #3]
    sub x2, x20, x22
    add x2, x2, #2
    cmp x2, #PATH_MAX
    b.hi unlisted
    address x1, backslash_star
    mov x0, x1
    mov x1, x20
    ldurb w2, [x20, #-1]
    cmp w2, #'\\'
    b.ne 1f
    add x0, x0, #1
1:
    bl strcpy
    address x0, dta
    mov x1, #280
    dos 0x1a
    mov x0, x22
    mov x1, #FIND_ALL
    dos 0x4e
    strb wzr, [x20]
2:
    cbnz x1, search_ended
    address x25, dta + 24
    mov x0, x25
    bl is_dots
    cbnz x0, 3f
    cbz x21, entry
    sub x21, x21, #1
3:
    dos 0x4f
    b 2b
entry:
    // Append "\name" to the path.
    mov x0, x25
    bl strlen
    sub x2, x20, x22
    add x2, x2, x0
    add x2, x2, #1
    cmp x2, #PATH_MAX
    b.ls 1f
    say "Path too long - "
    mov x0, x22
    bl puts
    say "\\"
    mov x0, x25
    bl puts
    bl crlf
    bl set_failed
    b passed
1:
    mov x26, x20                // the parent's end
    ldurb w2, [x20, #-1]
    cmp w2, #'\\'
    b.eq 2f
    mov w2, #'\\'
    strb w2, [x20], #1
2:
    mov x0, x25
    mov x1, x20
    bl strcpy
    mov x25, x0                 // the child's end
    address x9, dta
    ldr x27, [x9]
    tbnz x27, #4, 3f
    mov x0, x22
    mov x1, x27
    bl delete_file
    mov x27, x0
    cbz x27, 21f
    bl report
    strb wzr, [x26]
    mov x20, x26
    b passed
21:
    strb wzr, [x26]
    mov x20, x26
    b level
3:
    // A joined drive under this directory is another drive's files.
    mov x0, x22
    address x1, sub_name
    dos 0x60
    cbz x1, 30f
    say "Path too long - "
    mov x0, x22
    bl puts
    bl crlf
    bl set_failed
    b 32f
30:
    address x9, sub_name
    ldrb w2, [x9]
    cmp w2, w28
    b.ne 31f
    cmp x19, #MAX_DEPTH - 1
    b.hs 31f
    sub x2, x26, x22
    add x19, x19, #1
    str x2, [x24, x19, lsl #3]
    str xzr, [x23, x19, lsl #3]
    mov x20, x25
    b level
31:
    mov x0, x22
    bl report
32:
    strb wzr, [x26]
    mov x20, x26
passed:
    ldr x2, [x23, x19, lsl #3]
    add x2, x2, #1
    str x2, [x23, x19, lsl #3]
    b level
unlisted:                       // nothing in it can be named: only if empty
    mov x0, x22
    dos 0x3a
    mov x27, x1
    cbz x27, pop
    b 2f
search_ended:
    cmp x0, #18                 // no more entries
    b.eq remove
    mov x27, #1                 // it stays
    sub x2, x20, x22            // listed by its parent but not openable:
    cmp x2, #250                // at this length, the path limit
    b.lo 1f
2:
    say "Path too long - "
    mov x0, x22
    bl puts
    bl crlf
    bl set_failed
    b pop
1:
    mov x0, x22
    bl report
    b pop
remove:
    mov x0, x22
    bl get_attr
    cmp x1, #0
    csel x25, x0, xzr, eq
    tst x25, #7
    b.eq 1f
    mov x0, x22
    mov x1, #0
    bl set_attr
1:
    mov x0, x22
    dos 0x3a
    mov x27, x1
    cbz x27, pop
    tst x25, #7
    b.eq 2f
    mov x0, x22
    mov x1, #A_SET
    and x1, x25, x1
    bl set_attr
2:
    // Something in it could not be deleted: that was reported already.
    ldr x2, [x23, x19, lsl #3]
    cbnz x2, 3f
    mov x0, x22
    bl report
3:
    bl set_failed
pop:
    cbz x19, 9f
    ldr x2, [x24, x19, lsl #3]
    add x20, x22, x2
    strb wzr, [x20]
    sub x19, x19, #1
    cbz x27, level
    b passed
9:
    leave

// x0 = name. Returns x0 = 1 for "." and "..".
is_dots:
    ldrb w1, [x0]
    cmp w1, #'.'
    b.ne 2f
    ldrb w1, [x0, #1]
    cbz w1, 1f
    cmp w1, #'.'
    b.ne 2f
    ldrb w1, [x0, #2]
    cbnz w1, 2f
1:
    mov x0, #1
    ret
2:
    mov x0, #0
    ret

// x0 = true name of a directory. Returns x0 = 1 if some drive's current
// directory is it or lies inside it. Both names may be cut at TN_CUT, so a
// long one errs towards refusing.
holds_cwd:
    enter
    mov x19, x0
    mov x20, #'A'
1:
    address x0, drive_dot
    strb w20, [x0]
    address x1, cwd_name
    dos 0x60
    cbnz x1, 4f
    address x0, cwd_name
    mov x2, #0
2:
    ldrb w3, [x19, x2]
    cbz w3, 3f
    ldrb w4, [x0, x2]
    cmp w3, w4
    b.ne 4f
    add x2, x2, #1
    b 2b
3:
    ldrb w4, [x0, x2]
    cbz w4, 5f
    cmp w4, #'\\'
    b.eq 5f
4:
    add x20, x20, #1
    cmp x20, #'Z'
    b.ls 1b
    mov x0, #0
    leave
5:
    mov x0, #1
    leave

// x0 = path: x1 = 0 and x0 = attributes, or x1 = 1.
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

// Reads Y or N: returns x0 = 'Y' or 'N', or 0 to ask again. Enter is passed
// over; the end of redirected input is No.
read_answer:
    enter
1:
    dos 0x01
    and w0, w0, #255
    cmp w0, #13
    b.eq 1b
    cmp w0, #10
    b.eq 1b
    bl toupper
    mov x19, x0
    bl crlf
    cmp x19, #26
    b.eq 3f
    cbz x19, 3f
    cmp x19, #'Y'
    b.eq 4f
    cmp x19, #'N'
    b.eq 4f
    mov x0, #0
    leave
3:
    mov x0, #'N'
    leave
4:
    mov x0, x19
    leave

.section .rodata
backslash_star: .asciz "\\*"
.section .data
drive_dot: .asciz "A:."
.section .bss
.balign 8
assume_yes: .skip 8
failed: .skip 8
names: .skip 8 * MAX_ARGS
name_space: .skip (PATH_MAX + 1) * (MAX_ARGS + 1)
skip: .skip 8 * MAX_DEPTH
ends: .skip 8 * MAX_DEPTH
cur: .skip PBUF
top_name: .skip 128
sub_name: .skip 128
cwd_name: .skip 128
.balign 8
dta: .skip 280
.balign 16
list: .skip LIST_SIZE
