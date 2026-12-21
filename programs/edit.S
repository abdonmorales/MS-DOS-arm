// SPDX-License-Identifier: MIT
// EDIT [d:][path][file]: the full-screen text editor, in the style of the
// MS-DOS 5/6 EDIT. A menu bar (File, Edit, Search, Help), a blue text area
// and a status line, drawn with only ESC[2J, ESC[r;cH and ESC[..m colours,
// which every console path (serial, framebuffer, firmware) understands.
//
// The text is a gap buffer in one 48h block (at most 16 MiB), holding the
// file's bytes exactly: a line ends at LF, a CR just before that LF belongs
// to the ending, everything else (stray CR, NUL, ^Z, high bytes) is text.
// Saving writes a temporary file beside the original and only then renames
// it over, so a failed save keeps the old file.
//
// Runs protected (EL0); everything goes through DOS calls.
.include "lib.inc"

.equ CAP_MAX, 0x1000000         // the largest 48h block
.equ FILE_MAX, CAP_MAX - 0x1000
.equ PATH_MAX, 127
.equ FIFO_SIZE, 65536           // type-ahead kept by EDIT itself
.equ OUT_SIZE, 32768

// Key codes: bytes are themselves, these are the decoded sequences.
.equ K_UP, 0x100
.equ K_DOWN, 0x101
.equ K_RIGHT, 0x102
.equ K_LEFT, 0x103
.equ K_HOME, 0x104
.equ K_END, 0x105
.equ K_PGUP, 0x106
.equ K_PGDN, 0x107
.equ K_INS, 0x108
.equ K_DEL, 0x109
.equ K_TOP, 0x10a
.equ K_BOTTOM, 0x10b
.equ K_ALT, 0x110               // +0 File, 1 Edit, 2 Search, 3 Help
.equ K_F1, 0x121                // F1..F10 = K_F1 + 0..9
.equ K_F2, 0x122
.equ K_F3, 0x123
.equ K_F5, 0x125
.equ K_F10, 0x12a
.equ K_NONE, 0x1ff

// Commands: menu * 8 + item, as the menus list them.
.equ C_NEW, 0
.equ C_OPEN, 1
.equ C_SAVE, 2
.equ C_SAVE_AS, 3
.equ C_EXIT, 4
.equ C_CUT, 8
.equ C_COPY, 9
.equ C_PASTE, 10
.equ C_DELETE, 11
.equ C_FIND, 16
.equ C_REPEAT, 17
.equ C_REPLACE, 18
.equ C_KEYS, 24
.equ C_ABOUT, 25
.equ MENUS, 4

// Errors beyond the DOS codes.
.equ E_TOO_BIG, 201
.equ E_DEVICE, 203
.equ E_DIRECTORY, 204
.equ E_NAME, 205
.equ E_READONLY, 206
.equ E_DISK_FULL, 39

// Redraw state.
.equ R_NONE, 0
.equ R_LINE, 1
.equ R_ALL, 2

// Load / store a u64 variable.
.macro lv reg, sym
    adrp \reg, \sym
    ldr \reg, [\reg, :lo12:\sym]
.endm
.macro sv reg, sym, tmp=x9
    adrp \tmp, \sym
    str \reg, [\tmp, :lo12:\sym]
.endm
.macro setv sym, value
    mov x10, #\value
    sv x10, \sym
.endm
.macro out name
    address x0, \name
    bl out_str
.endm

// ---------------------------------------------------------------------------
// Start and end.

main:
    enter
    mov x19, x0
    mov x20, #0                 // the file argument
1:
    mov x0, x19
    bl next_arg
    mov x19, x1
    ldrb w2, [x0]
    cbz w2, 3f
    cmp w2, #'/'
    b.ne 2f
    ldrb w2, [x0, #1]
    cmp w2, #'?'
    b.ne bad_switch
    ldrb w2, [x0, #2]
    cbnz w2, bad_switch
    say "Full-screen text editor.\r\n\r\nEDIT [d:][path][file]\r\n\r\nF10 or Esc opens the menus; F1 lists the keys.\r\n"
    mov x0, #0
    leave
2:
    cbnz x20, too_many
    mov x20, x0
    b 1b
3:
    // The keyboard and the screen must be the console.
    mov x0, #0
    bl is_console
    cbz x0, not_console
    mov x0, #1
    bl is_console
    cbz x0, not_console
    cbz x20, 4f
    mov x0, x20
    bl strlen
    cmp x0, #PATH_MAX
    b.hi name_long
4:
    address x0, dta
    mov x1, #280
    dos 0x1a
    mov x0, #1
    bl load_new                 // an empty buffer
    cbnz x0, no_memory
    cbz x20, 5f
    mov x0, x20
    bl load_file
    cbnz x0, load_failed
5:
    bl screen_size
    // BREAK off while editing: ^C is a key, not an interrupt. Output to the
    // console still checks for it, so a 23h handler takes it there.
    mov x0, #0
    dos 0x33
    sv x2, old_break
    mov x0, #1
    mov x1, #0
    dos 0x33
    mov x0, #0x23
    address x1, ctrl_c_handler
    dos 0x25
    setv redraw, R_ALL
    out esc_clear
main_loop:
    bl input_settles
    cbnz x0, 1f
    bl render
1:
    bl get_key
    bl handle_key
    b main_loop

bad_switch:
    say "Invalid switch\r\n"
    b fail_exit
too_many:
    say "Too many parameters\r\n"
    b fail_exit
not_console:
    say "EDIT needs the console: it cannot be redirected\r\n"
    b fail_exit
name_long:
    say "File name too long\r\n"
    b fail_exit
no_memory:
    say "Insufficient memory\r\n"
    b fail_exit
load_failed:
    mov x19, x0
    bl error_text
    bl puts
    say " - "
    mov x0, x20
    bl puts
    bl crlf
fail_exit:
    mov x0, #1
    leave

// x0 = handle. Returns x0 = 1 if it is a character device other than NUL.
is_console:
    frame
    mov x1, #0
    dos 0x44
    cbnz x1, 1f
    tbz x2, #7, 1f
    tbnz x2, #2, 1f
    mov x0, #1
    unframe
1:
    mov x0, #0
    unframe

// Vector 23h: note the ^C and go on.
ctrl_c_handler:
    mov x2, #1
    sv x2, ctrl_c_flag, x1
    mov x0, #0
    ret

// Restores the console and BREAK and ends EDIT.
quit:
    out esc_reset
    out esc_clear
    out esc_home
    bl out_flush
    mov x0, #1
    lv x1, old_break
    dos 0x33
    mov x0, #0
    b exit

screen_size:
    frame
    setv rows, 25
    setv cols, 80
    mov x0, #0
    dos 0xe2
    cbnz x1, 2f
    cbz x0, 2f
    cmp x2, #40
    b.lo 1f
    mov x4, #132
    cmp x2, x4
    csel x2, x2, x4, ls
    sv x2, cols
1:
    cmp x3, #10
    b.lo 2f
    mov x4, #60
    cmp x3, x4
    csel x3, x3, x4, ls
    sv x3, rows
2:
    lv x0, rows
    sub x0, x0, #3              // menu bar, title, status
    sv x0, height
    unframe

// ---------------------------------------------------------------------------
// The gap buffer. Offsets are into the text, without the gap.

// x0 = offset (< length). Returns w0 = the byte. Clobbers only x16, x17.
getc:
    lv x17, gap_start
    cmp x0, x17
    b.lo 1f
    lv x16, gap_end
    sub x16, x16, x17
    add x0, x0, x16
1:
    lv x16, buffer
    ldrb w0, [x16, x0]
    ret

// Returns x0 = the text length. Clobbers only x0, x16, x17.
length:
    lv x0, capacity
    lv x16, gap_end
    sub x0, x0, x16
    lv x16, gap_start
    add x0, x0, x16
    ret

// x0 = offset: moves the gap there. Clobbers x1-x5.
move_gap:
    lv x1, gap_start
    lv x2, gap_end
    lv x3, buffer
1:
    cmp x0, x1
    b.hs 2f
    sub x1, x1, #1
    sub x2, x2, #1
    ldrb w4, [x3, x1]
    strb w4, [x3, x2]
    b 1b
2:
    cmp x0, x1
    b.ls 3f
    ldrb w4, [x3, x2]
    strb w4, [x3, x1]
    add x1, x1, #1
    add x2, x2, #1
    b 2b
3:
    sv x1, gap_start
    sv x2, gap_end
    ret

// x0 = bytes about to be inserted. Returns x0 = 1 once the gap holds them,
// 0 when the text cannot grow that far (nothing changes then).
ensure_room:
    enter
    mov x19, x0
    lv x1, gap_end
    lv x2, gap_start
    sub x1, x1, x2
    cmp x1, x19
    b.hs 8f
    bl length
    add x20, x0, x19            // needed
    mov x1, #CAP_MAX
    cmp x20, x1
    b.hi 9f
    lv x21, capacity
    lsl x21, x21, #1
    add x2, x20, #0x10000
    cmp x21, x2
    csel x21, x21, x2, hi
    cmp x21, x1
    csel x21, x21, x1, lo
    mov x0, x21
    dos 0x48
    cbz x1, 1f
    add x21, x20, #0xfff        // short of memory: just what is needed
    and x21, x21, #0xfffffffffffff000
    mov x0, x21
    dos 0x48
    cbnz x1, 9f
1:
    mov x22, x0                 // the new block
    lv x23, buffer
    lv x24, gap_start
    mov x2, #0
2:
    cmp x2, x24
    b.hs 3f
    ldrb w3, [x23, x2]
    strb w3, [x22, x2]
    add x2, x2, #1
    b 2b
3:
    lv x2, gap_end
    lv x4, capacity
    sub x5, x4, x2
    sub x5, x21, x5             // the new gap end
    mov x6, x5
4:
    cmp x2, x4
    b.hs 5f
    ldrb w3, [x23, x2]
    strb w3, [x22, x6]
    add x2, x2, #1
    add x6, x6, #1
    b 4b
5:
    sv x22, buffer
    sv x21, capacity
    sv x5, gap_end
    mov x0, x23
    dos 0x49
8:
    mov x0, #1
    leave
9:
    mov x0, #0
    leave

// x0 = offset, x1 = bytes, x2 = count. Returns x0 = 1, or 0 for no room.
insert_text:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x0, x21
    bl ensure_room
    cbz x0, 9f
    mov x0, x19
    bl move_gap
    lv x1, gap_start
    lv x3, buffer
    mov x2, #0
1:
    cmp x2, x21
    b.hs 2f
    ldrb w4, [x20, x2]
    strb w4, [x3, x1]
    add x1, x1, #1
    add x2, x2, #1
    b 1b
2:
    sv x1, gap_start
    setv modified, 1
    mov x0, #1
9:
    leave

// x0 = offset, x1 = count.
delete_text:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x1
    bl move_gap
    lv x1, gap_end
    add x1, x1, x19
    sv x1, gap_end
    setv modified, 1
    ldp x19, x20, [sp], #16
    unframe

// x0 = offset. Returns x0 = the start of its line.
line_start:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
1:
    cbz x19, 2f
    sub x0, x19, #1
    bl getc
    cmp w0, #10
    b.eq 2f
    sub x19, x19, #1
    b 1b
2:
    mov x0, x19
    ldp x19, x20, [sp], #16
    unframe

// x0 = offset. Returns x0 = the next LF at or after it, or the length.
line_lf:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    bl length
    mov x20, x0
1:
    cmp x19, x20
    b.hs 2f
    mov x0, x19
    bl getc
    cmp w0, #10
    b.eq 2f
    add x19, x19, #1
    b 1b
2:
    mov x0, x19
    ldp x19, x20, [sp], #16
    unframe

// x0 = line start. Returns x0 = the end of its text (before CR LF or LF).
content_end:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    bl line_lf
    mov x20, x0
    bl length
    cmp x20, x0
    b.hs 1f                     // no LF: a trailing CR is text
    cmp x20, x19
    b.ls 1f
    sub x0, x20, #1
    bl getc
    cmp w0, #13
    b.ne 1f
    sub x20, x20, #1
1:
    mov x0, x20
    ldp x19, x20, [sp], #16
    unframe

// x0 = line start. Returns x0 = the next line's start, or -1 at the last.
next_line:
    frame
    stp x19, x20, [sp, #-16]!
    bl line_lf
    mov x19, x0
    bl length
    cmp x19, x0
    add x19, x19, #1
    csinv x0, x19, xzr, lo
    ldp x19, x20, [sp], #16
    unframe

// x0 = line start (not the first). Returns x0 = the previous line's start.
prev_line:
    frame
    sub x0, x0, #1
    bl line_start
    unframe

// x0 = line start, x1 = offset in it. Returns x0 = its column (tabs to 8).
column_of:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x19, x0
    mov x20, x1
    mov x21, #0
1:
    cmp x19, x20
    b.hs 3f
    mov x0, x19
    bl getc
    cmp w0, #9
    b.ne 2f
    orr x21, x21, #7
2:
    add x21, x21, #1
    add x19, x19, #1
    b 1b
3:
    mov x0, x21
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

// x0 = line start, x1 = column. Returns x0 = the offset shown there.
offset_at:
    enter
    mov x19, x0
    mov x20, x1
    bl content_end
    mov x21, x0
    mov x22, #0                 // column
1:
    cmp x19, x21
    b.hs 4f
    mov x0, x19
    bl getc
    add x23, x22, #1
    cmp w0, #9
    b.ne 2f
    orr x23, x22, #7
    add x23, x23, #1
2:
    cmp x23, x20
    b.hi 4f
    mov x22, x23
    add x19, x19, #1
    b 1b
4:
    mov x0, x19
    leave

// ---------------------------------------------------------------------------
// The cursor: cursor (offset), cursor_ls (its line's start), cursor_line.

// x0 = new offset (the text as it is now).
set_cursor:
    enter
    mov x19, x0
    lv x20, cursor
    lv x21, cursor_line
    cmp x19, x20
    b.lo 3f
1:
    cmp x20, x19
    b.hs 5f
    mov x0, x20
    bl getc
    cmp w0, #10
    cinc x21, x21, eq
    add x20, x20, #1
    b 1b
3:
    cmp x20, x19
    b.ls 5f
    sub x20, x20, #1
    mov x0, x20
    bl getc
    cmp w0, #10
    b.ne 3b
    sub x21, x21, #1
    b 3b
5:
    sv x21, cursor_line
    sv x19, cursor
    mov x0, x19
    bl line_start
    mov x22, x0
    sv x22, cursor_ls
    // Never between a CR and its LF.
    cmp x19, x22
    b.ls 9f
    bl length
    cmp x19, x0
    b.hs 9f
    mov x0, x19
    bl getc
    cmp w0, #10
    b.ne 9f
    sub x0, x19, #1
    bl getc
    cmp w0, #13
    b.ne 9f
    sub x19, x19, #1
    sv x19, cursor
9:
    leave

// Remembers the cursor's column for Up and Down.
keep_column:
    frame
    lv x0, cursor_ls
    lv x1, cursor
    bl column_of
    sv x0, want_column
    unframe

// x0 = lines to move (signed), at the remembered column.
move_lines:
    enter
    mov x19, x0
    lv x20, cursor_ls
    lv x21, cursor_line
    tbnz x19, #63, 3f
1:
    cbz x19, 6f
    mov x0, x20
    bl next_line
    cmn x0, #1
    b.eq 6f
    mov x20, x0
    add x21, x21, #1
    sub x19, x19, #1
    b 1b
3:
    cbz x19, 6f
    cbz x20, 6f
    mov x0, x20
    bl prev_line
    mov x20, x0
    sub x21, x21, #1
    add x19, x19, #1
    b 3b
6:
    mov x0, x20
    lv x1, want_column
    bl offset_at
    sv x0, cursor
    sv x20, cursor_ls
    sv x21, cursor_line
    leave

// The current line changed on screen.
dirty_line:
    lv x0, redraw
    cbnz x0, 1f
    setv redraw, R_LINE
    lv x0, cursor_line
    sv x0, redraw_line
    ret
1:
    cmp x0, #R_LINE
    b.ne 2f
    lv x0, redraw_line
    lv x1, cursor_line
    cmp x0, x1
    b.eq 2f
    setv redraw, R_ALL
2:
    ret

dirty_all:
    setv redraw, R_ALL
    ret

// ---------------------------------------------------------------------------
// Editing.

// w0 = a character typed.
type_char:
    enter
    mov w19, w0
    bl drop_mark
    lv x20, cursor
    lv x0, overtype
    cbz x0, 1f
    lv x0, cursor_ls
    bl content_end
    cmp x20, x0
    b.hs 1f
    mov x0, #1                  // room first: the old character stays
    bl ensure_room
    cbz x0, 8f
    mov x0, x20
    mov x1, #1
    bl delete_text
1:
    address x1, typed
    strb w19, [x1]
    mov x0, x20
    mov x2, #1
    bl insert_text
    cbz x0, 8f
    add x0, x20, #1
    bl set_cursor
    bl keep_column
    bl dirty_line
    leave
8:
    bl memory_box
    leave

new_line:
    enter
    bl drop_mark
    lv x19, cursor
    address x1, crlf_bytes
    mov x2, #2
    lv x0, unix_lines
    cbz x0, 1f
    add x1, x1, #1
    mov x2, #1
1:
    mov x20, x2
    mov x0, x19
    bl insert_text
    cbz x0, 8f
    add x0, x19, x20
    bl set_cursor
    bl keep_column
    bl dirty_all
    leave
8:
    bl memory_box
    leave

// Del: the selection, the character, or the line ending under the cursor.
delete_forward:
    enter
    lv x0, mark_on
    cbz x0, 1f
    bl delete_selection
    leave
1:
    lv x19, cursor
    bl length
    cmp x19, x0
    b.hs 9f
    lv x0, cursor_ls
    bl content_end
    mov x20, #1
    cmp x19, x0
    b.lo 3f
    mov x0, x19                 // the ending: CR LF or LF
    bl line_lf
    sub x20, x0, x19
    add x20, x20, #1
    bl dirty_all
    b 4f
3:
    bl dirty_line
4:
    mov x0, x19
    mov x1, x20
    bl delete_text
    mov x0, x19
    bl set_cursor               // a stray CR may now be part of the ending
    bl keep_column
9:
    leave

backspace:
    enter
    lv x0, mark_on
    cbz x0, 1f
    bl delete_selection
    leave
1:
    lv x19, cursor
    cbz x19, 9f
    lv x20, cursor_ls
    cmp x19, x20
    b.ls 3f
    sub x19, x19, #1
    mov x0, x19
    bl set_cursor
    bl dirty_line
    mov x20, #1
    b 4f
3:
    // Join: remove the previous line's ending.
    sub x19, x20, #1            // its LF
    mov x20, #1
    cbz x19, 31f
    sub x0, x19, #1
    bl getc
    cmp w0, #13
    b.ne 31f
    sub x19, x19, #1
    mov x20, #2
31:
    mov x0, x19
    bl set_cursor
    bl dirty_all
4:
    mov x0, x19
    mov x1, x20
    bl delete_text
    mov x0, x19
    bl set_cursor
    bl keep_column
9:
    leave

// Returns x0 = start, x1 = end of the selection, or of the current line
// (with its ending) when nothing is marked.
selection:
    enter
    lv x19, cursor
    lv x0, mark_on
    cbz x0, 2f
    lv x20, mark
    cmp x19, x20
    csel x0, x19, x20, lo
    csel x1, x20, x19, lo
    leave
2:
    lv x19, cursor_ls
    mov x0, x19
    bl line_lf
    mov x20, x0
    bl length
    cmp x20, x0
    cinc x20, x20, lo
    mov x0, x19
    mov x1, x20
    leave

drop_mark:
    lv x0, mark_on
    cbz x0, 1f
    setv mark_on, 0
    setv redraw, R_ALL
1:
    ret

// x0 = start, x1 = end. Returns x0 = 1 when the clipboard holds the range.
clip_set:
    enter
    mov x19, x0
    subs x20, x1, x0
    b.eq 9f                     // nothing: the clipboard is kept
    mov x0, x20
    dos 0x48
    cbnz x1, 8f
    mov x21, x0
    mov x22, #0
1:
    cmp x22, x20
    b.hs 2f
    add x0, x19, x22
    bl getc
    strb w0, [x21, x22]
    add x22, x22, #1
    b 1b
2:
    lv x0, clip
    cbz x0, 3f
    dos 0x49
3:
    sv x21, clip
    sv x20, clip_size
    mov x0, #1
    leave
8:
    bl memory_box
9:
    mov x0, #0
    leave

do_copy:
    enter
    bl selection
    bl clip_set
    bl drop_mark
    leave

do_cut:
    enter
    bl selection
    mov x19, x0
    mov x20, x1
    bl clip_set
    cbz x0, 9f                  // not copied: nothing is deleted
    mov x0, x19
    mov x1, x20
    bl delete_range
9:
    bl drop_mark
    leave

delete_selection:
    enter
    bl selection
    bl delete_range
    bl drop_mark
    leave

// x0 = start, x1 = end.
delete_range:
    enter
    mov x19, x0
    subs x20, x1, x0
    b.eq 9f
    bl set_cursor               // counts lines on the text before deleting
    mov x0, x19
    mov x1, x20
    bl delete_text
    mov x0, x19
    bl set_cursor
    bl keep_column
    bl dirty_all
9:
    leave

do_paste:
    enter
    bl drop_mark
    lv x20, clip_size
    cbz x20, 9f
    lv x19, cursor
    mov x0, x19
    lv x1, clip
    mov x2, x20
    bl insert_text
    cbz x0, 8f
    add x0, x19, x20
    bl set_cursor
    bl keep_column
    bl dirty_all
9:
    leave
8:
    bl memory_box
    leave

toggle_mark:
    lv x0, mark_on
    eor x0, x0, #1
    sv x0, mark_on
    lv x0, cursor
    sv x0, mark
    setv redraw, R_ALL
    ret

// ---------------------------------------------------------------------------
// Keys in the text.

// x0 = key.
handle_key:
    enter
    mov x19, x0
    cmp x19, #K_UP
    b.eq key_up
    cmp x19, #K_DOWN
    b.eq key_down
    cmp x19, #K_LEFT
    b.eq key_left
    cmp x19, #K_RIGHT
    b.eq key_right
    cmp x19, #K_HOME
    b.eq key_home
    cmp x19, #K_END
    b.eq key_end
    cmp x19, #K_PGUP
    b.eq key_pgup
    cmp x19, #K_PGDN
    b.eq key_pgdn
    cmp x19, #20                // ^T: top of the file
    b.eq key_top
    cmp x19, #K_TOP
    b.eq key_top
    cmp x19, #2                 // ^B: bottom of the file
    b.eq key_bottom
    cmp x19, #K_BOTTOM
    b.eq key_bottom
    cmp x19, #K_INS
    b.eq 10f
    cmp x19, #K_DEL
    b.eq 11f
    cmp x19, #8
    b.eq 12f
    cmp x19, #13
    b.eq 13f
    cmp x19, #10
    b.eq 13f
    cmp x19, #9
    b.eq 14f
    mov x20, #C_COPY
    cmp x19, #3                 // ^C
    b.eq 20f
    cmp x19, #15                // ^O
    b.eq 20f
    mov x20, #C_CUT
    cmp x19, #24                // ^X
    b.eq 20f
    mov x20, #C_PASTE
    cmp x19, #22                // ^V
    b.eq 20f
    mov x20, #C_EXIT
    cmp x19, #17                // ^Q
    b.eq 20f
    mov x20, #C_FIND
    cmp x19, #6                 // ^F
    b.eq 20f
    mov x20, #C_SAVE
    cmp x19, #K_F2
    b.eq 20f
    mov x20, #C_REPEAT
    cmp x19, #K_F3
    b.eq 20f
    mov x20, #C_KEYS
    cmp x19, #K_F1
    b.eq 20f
    cmp x19, #K_F5
    b.eq 15f
    mov x20, #0
    cmp x19, #27
    b.eq 21f
    cmp x19, #K_F10
    b.eq 21f
    sub x20, x19, #K_ALT
    cmp x20, #MENUS
    b.lo 21f
    cmp x19, #32
    b.lo 9f
    cmp x19, #127
    b.eq 9f
    cmp x19, #255
    b.hi 9f
14:
    mov x0, x19
    bl type_char
    leave
10:
    lv x0, overtype
    eor x0, x0, #1
    sv x0, overtype
    leave
11:
    bl delete_forward
    leave
12:
    bl backspace
    leave
13:
    bl new_line
    leave
15:
    bl toggle_mark
    leave
20:
    mov x0, x20
    bl command
    leave
21:
    mov x0, x20
    bl menu_run
    tbnz x0, #63, 9f
    bl command
9:
    leave

key_up:
    mov x0, #-1
    bl move_lines
    b moved
key_down:
    mov x0, #1
    bl move_lines
    b moved
key_left:
    lv x19, cursor
    cbz x19, moved
    sub x0, x19, #1
    lv x1, cursor_ls
    cmp x19, x1
    b.hi 1f
    // To the end of the line above (before its CR LF).
    sub x0, x1, #1
    cbz x0, 1f
    sub x19, x0, #1
    mov x20, x0
    mov x0, x19
    bl getc
    cmp w0, #13
    csel x0, x19, x20, eq
1:
    bl set_cursor
    bl keep_column
    b moved
key_right:
    lv x19, cursor
    lv x0, cursor_ls
    bl content_end
    cmp x19, x0
    b.hs 1f
    add x0, x19, #1
    b 2f
1:
    lv x0, cursor_ls
    bl next_line
    cmn x0, #1
    b.eq moved
2:
    bl set_cursor
    bl keep_column
    b moved
key_home:
    lv x0, cursor_ls
    bl set_cursor
    bl keep_column
    b moved
key_end:
    lv x0, cursor_ls
    bl content_end
    bl set_cursor
    bl keep_column
    b moved
key_top:
    mov x0, #0
    bl set_cursor
    bl keep_column
    b moved
key_bottom:
    bl length
    bl set_cursor
    bl keep_column
    b moved
key_pgup:
    lv x19, height
    sub x19, x19, #1
    lv x0, top_line
    subs x0, x0, x19
    csel x0, x0, xzr, hs
    sv x0, top_line
    neg x0, x19
    bl move_lines
    bl dirty_all
    b moved
key_pgdn:
    lv x19, height
    sub x19, x19, #1
    lv x20, cursor_line
    mov x0, x19
    bl move_lines
    lv x0, cursor_line          // the view moves as far as the cursor did
    sub x0, x0, x20
    lv x1, top_line
    add x1, x1, x0
    sv x1, top_line
    bl dirty_all
moved:
    lv x0, mark_on
    cbz x0, 1f
    bl dirty_all
1:
    leave

// ---------------------------------------------------------------------------
// Commands (menus and shortcuts).

// x0 = command.
command:
    enter
    mov x19, x0
    cmp x19, #C_NEW
    b.eq 1f
    cmp x19, #C_OPEN
    b.eq 2f
    cmp x19, #C_SAVE
    b.eq 3f
    cmp x19, #C_SAVE_AS
    b.eq 4f
    cmp x19, #C_EXIT
    b.eq 5f
    cmp x19, #C_CUT
    b.eq 6f
    cmp x19, #C_COPY
    b.eq 7f
    cmp x19, #C_PASTE
    b.eq 8f
    cmp x19, #C_DELETE
    b.eq 10f
    cmp x19, #C_FIND
    b.eq 11f
    cmp x19, #C_REPEAT
    b.eq 12f
    cmp x19, #C_REPLACE
    b.eq 13f
    cmp x19, #C_KEYS
    b.eq 14f
    cmp x19, #C_ABOUT
    b.eq 15f
    leave
1:
    bl may_discard
    cbz x0, 9f
    mov x0, #0
    bl load_new
    cbz x0, 9f
    bl memory_box
    leave
2:
    bl open_file
    leave
3:
    bl save
    leave
4:
    bl save_as
    leave
5:
    bl may_discard
    cbz x0, 9f
    b quit
6:
    bl do_cut
    leave
7:
    bl do_copy
    leave
8:
    bl do_paste
    leave
10:
    bl delete_forward
    leave
11:
    bl do_find
    leave
12:
    bl repeat_find
    leave
13:
    bl do_replace
    leave
14:
    address x0, help_text
    bl info_box
    leave
15:
    address x0, about_text
    bl info_box
9:
    leave

// Before the text is thrown away. Returns x0 = 1 to go on, 0 to stay.
may_discard:
    enter
    lv x0, modified
    cbz x0, 8f
    address x0, save_question
    bl draw_box
1:
    bl get_key
    cmp x0, #27
    b.eq 7f
    cmp x0, #255
    b.hi 1b
    bl toupper
    cmp w0, #'Y'
    b.eq 2f
    cmp w0, #'N'
    b.ne 1b
    bl dirty_all
8:
    mov x0, #1
    leave
2:
    bl dirty_all
    bl save                     // 0 when it failed or was cancelled
    leave
7:
    bl dirty_all
    mov x0, #0
    leave

open_file:
    enter
    bl may_discard
    cbz x0, 9f
    address x0, prompt_path
    strb wzr, [x0]
    address x0, open_title
    address x1, prompt_path
    bl prompt
    cbz x0, 9f
    bl trim_path
    cbz x0, 9f
    mov x19, x0
    bl load_file
    cbz x0, 9f
    mov x1, x19
    bl error_box
9:
    leave

// Returns x0 = the path typed, without leading blanks, or 0 if empty.
trim_path:
    frame
    address x0, prompt_path
    bl rtrim
    address x0, prompt_path
    bl skip_blanks
    ldrb w1, [x0]
    cmp w1, #0
    csel x0, xzr, x0, eq
    unframe

// Returns x0 = 1 when the text was saved.
save:
    enter
    address x19, file_name
    ldrb w0, [x19]
    cbz w0, 1f
    mov x0, x19
    bl save_to
    cbz x0, 9f
    mov x1, x19
    bl error_box
    mov x0, #0
    leave
9:
    mov x0, #1
    leave
1:
    bl save_as
    leave

// Returns x0 = 1 when the text was saved.
save_as:
    enter
    address x0, file_name
    address x1, prompt_path
    bl strcpy
    address x0, save_title
    address x1, prompt_path
    bl prompt
    cbz x0, 8f
    bl trim_path
    cbz x0, 8f
    mov x19, x0
    // Another existing file is only replaced after asking.
    address x1, file_name
    bl strcmpi
    cbz x0, 3f
    mov x0, x19
    bl check_path
    cbnz x0, 3f
    address x0, overwrite_question
    bl draw_box
1:
    bl get_key
    cmp x0, #27
    b.eq 7f
    cmp x0, #255
    b.hi 1b
    bl toupper
    cmp w0, #'N'
    b.eq 7f
    cmp w0, #'Y'
    b.ne 1b
3:
    bl dirty_all
    mov x0, x19
    bl save_to
    cbz x0, 4f
    mov x1, x19
    bl error_box
    b 8f
4:
    mov x0, x19
    address x1, file_name
    bl strcpy
    mov x0, #1
    leave
7:
    bl dirty_all
8:
    mov x0, #0
    leave

// ---------------------------------------------------------------------------
// Files.

// x0 = path. Returns x0 = 0 for an ordinary file (x1 = attributes), 2 if it
// does not exist, else the error.
check_path:
    enter
    mov x19, x0
    ldrb w0, [x19]
    cbz w0, 6f
    mov x0, x19
    bl strlen
    add x1, x19, x0
    ldurb w2, [x1, #-1]
    cmp w2, #'\\'
    b.eq 6f
    cmp w2, #':'
    b.eq 6f
    mov x0, x19
    bl has_wild
    cbnz x0, 5f
    mov x0, x19
    mov x1, #0
    bl fopen
    cbnz x1, 2f
    mov x20, x0
    mov x1, #0
    dos 0x44                    // a device opens from any directory
    mov x21, x2
    mov x22, x1
    mov x0, x20
    bl fclose
    cbnz x22, 1f
    tbnz x21, #7, 4f
1:
    mov x20, #0
    b 3f
2:
    mov x20, x0                 // why it did not open
3:
    mov x0, x19
    mov x1, #0
    dos 0x43
    cbnz x1, 31f
    tbnz x0, #4, 6f
    mov x1, x0
    mov x0, x20
    leave
31:
    cbnz x20, 32f
    mov x20, x0
32:
    mov x0, x20
    mov x1, #0
    leave
4:
    mov x0, #E_DEVICE
    leave
5:
    mov x0, #E_NAME
    leave
6:
    mov x0, #E_DIRECTORY
    leave

// x0 = 1 at startup. Empties the text (no name). Returns x0 = 0, or 8 when
// there is no memory (the text is then unchanged).
load_new:
    enter
    mov x0, #0x10000
    dos 0x48
    cbnz x1, 9f
    mov x1, #0
    mov x2, #0x10000
    bl adopt_buffer
    address x0, file_name
    strb wzr, [x0]
    mov x0, #0
    leave
9:
    mov x0, #8
    leave

// x0 = new block, x1 = text bytes at its start, x2 = its size. Frees the
// old text and resets the view.
adopt_buffer:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    lv x0, buffer
    cbz x0, 1f
    dos 0x49
1:
    sv x19, buffer
    sv x20, gap_start
    sv x21, gap_end
    sv x21, capacity
    setv cursor, 0
    setv cursor_ls, 0
    setv cursor_line, 0
    setv want_column, 0
    setv top_line, 0
    setv left_column, 0
    setv modified, 0
    setv mark_on, 0
    setv redraw, R_ALL
    // The prevailing line ending; CR LF unless bare LFs outnumber it.
    mov x22, #0                 // CR LF minus LF
    mov x23, #0
    mov w25, #0                 // previous byte
2:
    cmp x23, x20
    b.hs 4f
    ldrb w24, [x19, x23]
    cmp w24, #10
    b.ne 3f
    cmp w25, #13
    cset x0, eq
    cset x1, ne
    add x22, x22, x0
    sub x22, x22, x1
3:
    mov w25, w24
    add x23, x23, #1
    b 2b
4:
    lsr x22, x22, #63
    sv x22, unix_lines
    leave

// x0 = path (at most PATH_MAX). Loads it, or starts empty when it does not
// exist. Returns x0 = 0, or the error with the text unchanged.
load_file:
    enter
    mov x19, x0
    bl strlen
    cmp x0, #PATH_MAX
    b.hi 7f
    mov x0, x19
    bl check_path
    cmp x0, #2
    b.eq 6f
    cbnz x0, 9f
    mov x0, x19
    mov x1, #0
    bl fopen
    cbnz x1, 9f
    mov x20, x0                 // handle
    mov x0, x20
    mov x1, #0
    mov x2, #2
    bl fseek
    cbnz x1, 8f
    mov x21, x0                 // size
    mov x1, #CAP_MAX
    sub x1, x1, #(CAP_MAX - FILE_MAX)
    cmp x21, x1
    b.hi 4f
    mov x0, x20
    mov x1, #0
    mov x2, #0
    bl fseek
    cbnz x1, 8f
    mov x22, #0x1ffff           // room to type in, whole granules
    add x22, x22, x21
    and x22, x22, #0xffffffffffff0000
    mov x0, #CAP_MAX
    cmp x22, x0
    csel x22, x22, x0, lo
    mov x0, x22
    dos 0x48
    cbnz x1, 5f
    mov x23, x0                 // the block
    mov x24, #0                 // bytes read
1:
    cmp x24, x21
    b.hs 2f
    sub x2, x21, x24
    mov x3, #0x8000
    cmp x2, x3
    csel x2, x2, x3, lo
    mov x0, x20
    add x1, x23, x24
    bl fread
    cbnz x1, 3f
    cbz x0, 31f
    add x24, x24, x0
    b 1b
2:
    mov x0, x20
    bl fclose
    mov x0, x23
    mov x1, x21
    mov x2, x22
    bl adopt_buffer
    b 61f
31:
    mov x0, #30                 // read fault: the file came up short
3:
    mov x25, x0
    mov x0, x23
    dos 0x49
    mov x0, x25
    b 8f
4:
    mov x0, #E_TOO_BIG
    b 8f
5:
    mov x0, #8
8:
    mov x25, x0
    mov x0, x20
    bl fclose
    mov x0, x25
    leave
6:
    mov x0, #1
    bl load_new
    cbnz x0, 9f
61:
    mov x0, x19
    address x1, file_name
    bl strcpy
    mov x0, #0
9:
    leave
7:
    mov x0, #E_NAME
    leave

// x0 = the path: copies its directory part ("", "d:", "...\") to x1.
// Returns x0 = the NUL after it.
copy_directory:
    enter
    mov x19, x0
    mov x20, x1
    bl basename
    mov x21, x0
1:
    cmp x19, x21
    b.hs 2f
    ldrb w0, [x19], #1
    strb w0, [x20], #1
    b 1b
2:
    strb wzr, [x20]
    mov x0, x20
    leave

// x0 = path. Writes the text there through a temporary file beside it.
// Returns x0 = 0, or the error; the old file is then as it was.
save_to:
    enter
    mov x19, x0
    bl strlen
    cmp x0, #PATH_MAX
    b.hi save_bad_name
    mov x20, #0                 // the old file's attributes
    mov x21, #0                 // it exists
    mov x0, x19
    bl check_path
    cmp x0, #2
    b.eq 2f
    cbnz x0, save_return
    mov x21, #1
    mov x20, x1
    mov x0, #E_READONLY
    tbnz x20, #0, save_return
    // Its name as the directory has it (long name, upper and lower case).
    mov x0, x19
    mov x1, #0x06
    dos 0x4e
    cbnz x1, 2f
    mov x0, x19
    address x1, real_name
    bl copy_directory
    mov x1, x0
    address x0, (dta+24)
    bl strcpy
    b 3f
2:
    mov x0, x19
    address x1, real_name
    bl strcpy
3:
    // A temporary file in the same directory.
    mov x0, x19
    address x1, temp_name
    bl copy_directory
    mov x22, x0
    mov x1, x0
    address x0, temp_pattern
    bl strcpy
    mov x23, #0
4:
    add x0, x22, #5             // the three digits
    mov x1, x23
    bl put_digits
    address x0, temp_name
    mov x1, #0
    dos 0x5b
    cbz x1, 5f
    cmp x0, #80
    b.ne save_return
    add x23, x23, #1
    cmp x23, #1000
    b.lo 4b
    b save_return
5:
    mov x24, x0                 // handle
    lv x1, buffer
    lv x2, gap_start
    bl write_all
    cbnz x0, 6f
    mov x0, x24
    lv x2, gap_end
    lv x1, buffer
    add x1, x1, x2
    lv x3, capacity
    sub x2, x3, x2
    bl write_all
    cbnz x0, 6f
    mov x0, x24
    dos 0x68                    // to the disk, so that errors show now
    cbnz x1, 51f
    mov x0, x24
    bl fclose
    cbnz x1, 52f
    b 8f
51:
    cmp x0, #5
    b.ne 6f
    mov x0, #E_DISK_FULL
    b 6f
52:
    cmp x0, #5
    b.ne 7f
    mov x0, #E_DISK_FULL
    b 7f
6:
    mov x25, x0
    mov x0, x24
    bl fclose
    mov x0, x25
7:
    mov x25, x0
    address x0, temp_name
    dos 0x41
    mov x0, x25
    b save_return
8:
    cbz x21, 10f
    // Move the old file aside, the new one in, then drop the old one.
    mov x0, x19
    address x1, backup_name
    bl copy_directory
    mov x22, x0
    mov x1, x0
    address x0, backup_pattern
    bl strcpy
    mov x23, #0
81:
    add x0, x22, #5
    mov x1, x23
    bl put_digits
    address x0, backup_name
    mov x1, #0
    dos 0x43
    cbnz x1, 82f
    add x23, x23, #1
    cmp x23, #1000
    b.lo 81b
    mov x0, #80
    b 7b
82:
    address x0, real_name
    address x1, backup_name
    dos 0x56
    cbnz x1, 7b
    address x0, temp_name
    address x1, real_name
    dos 0x56
    cbz x1, 9f
    mov x25, x0
    address x0, backup_name
    address x1, real_name
    dos 0x56
    cbnz x1, 83f
    mov x0, x25
    b 7b
83:
    // Neither name could be restored: both copies stay on the disk.
    address x1, backup_name
    address x0, stranded_text
    bl message2_box
    mov x0, x25
    b save_return
9:
    address x0, backup_name
    dos 0x41
    address x0, real_name
    mov x1, #1
    mov x2, #0x27
    and x2, x20, x2
    orr x2, x2, #0x20
    dos 0x43
    b 11f
10:
    address x0, temp_name
    address x1, real_name
    dos 0x56
    cbnz x1, 7b
11:
    setv modified, 0
    bl dirty_all
    mov x0, #0
save_return:
    leave
save_bad_name:
    mov x0, #E_NAME
    leave

// x0 = handle, x1 = data, x2 = count. Returns x0 = 0 or the error.
write_all:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
1:
    cbz x21, 2f
    mov x22, #0x8000
    cmp x21, x22
    csel x22, x21, x22, lo
    mov x0, x19
    mov x1, x20
    mov x2, x22
    bl fwrite
    cbnz x1, 3f
    cmp x0, x22
    b.lo 4f
    add x20, x20, x22
    sub x21, x21, x22
    b 1b
2:
    mov x0, #0
    leave
3:
    cmp x0, #5                  // the kernel's answer to a full volume too
    b.ne 5f
4:
    mov x0, #E_DISK_FULL
5:
    leave

// x0 = where, x1 = value (< 1000): three digits.
put_digits:
    mov x2, #100
    udiv x3, x1, x2
    msub x1, x3, x2, x1
    add w3, w3, #'0'
    strb w3, [x0]
    mov x2, #10
    udiv x3, x1, x2
    msub x1, x3, x2, x1
    add w3, w3, #'0'
    strb w3, [x0, #1]
    add w1, w1, #'0'
    strb w1, [x0, #2]
    ret

// x0 = error. Returns x0 = its message.
error_text:
    address x1, error_table
1:
    ldrb w2, [x1], #1
    cbz w2, 3f
    cmp w2, w0
    b.eq 3f
2:
    ldrb w2, [x1], #1
    cbnz w2, 2b
    b 1b
3:
    mov x0, x1                  // after the 0 code: the general message
    ret

// ---------------------------------------------------------------------------
// Search.

// x0 = first offset, x1 = limit for a match's start. Returns x0 = the first
// match of find_text (ASCII case ignored), or -1.
search:
    enter
    mov x19, x0
    mov x20, x1
    address x21, find_text
    mov x0, x21
    bl strlen
    mov x22, x0
    cbz x22, 8f
    bl length
    subs x23, x0, x22           // the last possible start
    b.lo 8f
    add x23, x23, #1
    cmp x20, x23
    csel x20, x20, x23, lo
1:
    cmp x19, x20
    b.hs 8f
    mov x24, #0
2:
    cmp x24, x22
    b.hs 7f
    add x0, x19, x24
    bl getc
    bl toupper
    mov w25, w0
    ldrb w0, [x21, x24]
    bl toupper
    cmp w0, w25
    b.ne 3f
    add x24, x24, #1
    b 2b
3:
    add x19, x19, #1
    b 1b
7:
    mov x0, x19
    leave
8:
    mov x0, #-1
    leave

// x0 = where to start: finds the next match, wrapping, and goes there.
find_from:
    enter
    mov x19, x0
    mov x1, #-1
    lsr x1, x1, #1
    bl search
    cmn x0, #1
    b.ne 1f
    mov x0, #0
    mov x1, x19
    bl search
    cmn x0, #1
    b.ne 1f
    address x0, not_found_text
    address x1, find_text
    bl message2_box
    leave
1:
    bl set_cursor
    bl keep_column
    bl dirty_all
    leave

// Returns x0 = 1 once find_text holds what was typed.
ask_find:
    frame
    address x0, find_text
    address x1, prompt_path
    bl strcpy
    address x0, find_title
    address x1, prompt_path
    bl prompt
    cbz x0, 1f
    address x0, prompt_path
    ldrb w1, [x0]
    cbz w1, 2f
    address x1, find_text
    bl strcpy
    mov x0, #1
1:
    unframe
2:
    mov x0, #0
    unframe

do_find:
    enter
    bl drop_mark
    bl ask_find
    cbz x0, 9f
    lv x0, cursor
    bl find_from
9:
    leave

repeat_find:
    enter
    bl drop_mark
    address x0, find_text
    ldrb w0, [x0]
    cbnz w0, 1f
    bl do_find
    leave
1:
    lv x0, cursor
    add x0, x0, #1
    bl find_from
    leave

// Replace, from the top of the file: Y this one, N not this one, A all the
// rest, Esc stop.
do_replace:
    enter
    bl drop_mark
    bl ask_find
    cbz x0, 9f
    address x0, replace_text
    address x1, prompt_path
    bl strcpy
    address x0, replace_title
    address x1, prompt_path
    bl prompt
    cbz x0, 9f
    address x0, prompt_path
    address x1, replace_text
    bl strcpy
    address x0, find_text
    bl strlen
    mov x19, x0                 // old length
    address x0, replace_text
    bl strlen
    mov x20, x0                 // new length
    mov x21, #0                 // where to look
    mov x22, #0                 // replaced
    mov x23, #0                 // 1 = all without asking
    mov x24, #0                 // matches seen
    mov x25, #0                 // the last one replaced
1:
    mov x0, x21
    mov x1, #-1
    lsr x1, x1, #1
    bl search
    cmn x0, #1
    b.eq 7f
    mov x26, x0
    add x24, x24, #1
    cbnz x23, 4f
    bl set_cursor
    mov x0, x26                 // show the match
    add x1, x26, x19
    sv x1, mark
    setv mark_on, 1
    setv redraw, R_ALL
    address x0, replace_question
    sv x0, status_message
    bl render
2:
    bl get_key
    cmp x0, #27
    b.eq 7f
    cmp x0, #255
    b.hi 2b
    bl toupper
    cmp w0, #'N'
    b.eq 3f
    cmp w0, #'Y'
    b.eq 4f
    cmp w0, #'A'
    b.ne 2b
    mov x23, #1
    mov x0, #0                  // edits below stay after the cursor
    bl set_cursor
    b 4f
3:
    add x21, x26, #1
    b 1b
4:
    mov x0, x20
    bl ensure_room
    cbz x0, 8f
    mov x0, x26
    mov x1, x19
    bl delete_text
    mov x0, x26
    address x1, replace_text
    mov x2, x20
    bl insert_text
    add x22, x22, #1
    add x21, x26, x20
    mov x25, x21
    b 1b
7:
    setv mark_on, 0
    sv xzr, status_message
    bl dirty_all
    cbz x22, 71f
    lv x0, cursor               // interactive: already at the last match
    cbz x23, 72f
    mov x0, x25
72:
    bl set_cursor
    bl keep_column
    mov x0, x22
    address x1, number_buffer
    bl utoa
    address x1, replaced_text
    bl message2_box
    leave
71:
    cbnz x24, 9f
    address x0, not_found_text
    address x1, find_text
    bl message2_box
    leave
8:
    setv mark_on, 0
    sv xzr, status_message
    bl set_cursor_start
    bl memory_box
9:
    leave

set_cursor_start:
    frame
    mov x0, #0
    bl set_cursor
    bl keep_column
    unframe

// ---------------------------------------------------------------------------
// Keyboard. 06h is used throughout: it never raises Ctrl-C.

// Moves every waiting byte into EDIT's own queue.
drain_input:
    frame
    stp x19, x20, [sp, #-16]!
1:
    lv x19, fifo_head
    lv x20, fifo_tail
    add x0, x19, #1
    and x0, x0, #(FIFO_SIZE - 1)
    cmp x0, x20
    b.eq 2f
    mov x0, #255
    dos 0x06
    cbnz x2, 2f
    address x1, fifo
    strb w0, [x1, x19]
    add x19, x19, #1
    and x19, x19, #(FIFO_SIZE - 1)
    sv x19, fifo_head
    b 1b
2:
    ldp x19, x20, [sp], #16
    unframe

input_pending:
    frame
    bl drain_input
    lv x0, fifo_head
    lv x1, fifo_tail
    cmp x0, x1
    cset x0, ne
    lv x1, ctrl_c_flag
    orr x0, x0, x1
    unframe

// Returns x0 = 1 if input waits or arrives within a few milliseconds. No
// redraw starts inside a paste: the console driver keeps only 255 bytes, so
// bytes would be lost while the screen is written.
input_settles:
    enter
    mrs x0, cntfrq_el0
    mov x1, #125                // 8 ms
    udiv x19, x0, x1
    isb
    mrs x20, cntvct_el0
1:
    bl input_pending
    cbnz x0, 2f
    yield
    isb
    mrs x1, cntvct_el0
    sub x1, x1, x20
    cmp x1, x19
    b.lo 1b
2:
    leave

// x0 = milliseconds to wait, or -1 for as long as it takes. Returns x0 =
// the next byte, or -1.
get_byte:
    enter
    mov x19, x0
    mov x21, #0
    tbnz x19, #63, 1f
    mrs x0, cntfrq_el0
    mov x1, #1000
    udiv x0, x0, x1
    mul x19, x19, x0
    isb
    mrs x20, cntvct_el0
    add x19, x20, x19           // the deadline
    mov x21, #1
1:
    lv x0, pushed_back
    cbz x0, 2f
    sv xzr, pushed_back
    sub x0, x0, #1
    leave
2:
    lv x1, fifo_head
    lv x2, fifo_tail
    cmp x1, x2
    b.eq 3f
    address x1, fifo
    ldrb w0, [x1, x2]
    add x2, x2, #1
    and x2, x2, #(FIFO_SIZE - 1)
    sv x2, fifo_tail
    leave
3:
    bl drain_input
    lv x1, fifo_head
    lv x2, fifo_tail
    cmp x1, x2
    b.ne 2b
    cbz x21, 4f
    isb
    mrs x0, cntvct_el0
    cmp x0, x19
    b.hs 6f
    b 5f
4:
    // A ^C the kernel took during a write: it echoed "^C" over the screen.
    lv x0, ctrl_c_flag
    cbz x0, 5f
    sv xzr, ctrl_c_flag
    setv redraw, R_ALL
    mov x0, #3
    leave
5:
    yield
    b 1b
6:
    mov x0, #-1
    leave

// w0 = byte, read again by the next get_byte.
unget:
    add x0, x0, #1
    sv x0, pushed_back
    ret

// Returns x0 = the next key: a byte or a K_ code.
get_key:
    enter
1:
    mov x0, #-1
    bl get_byte
    mov x19, x0
    lv x20, after_cr
    cmp x19, #13
    cset x1, eq
    sv x1, after_cr
    cmp x19, #10
    b.ne 2f
    cbnz x20, 1b                // CR LF counts once
2:
    cmp x19, #27
    b.ne 8f
    mov x0, #50                 // a lone Esc, or the start of a sequence?
    bl get_byte
    tbnz x0, #63, escape
    mov x19, x0
    cmp x19, #'['
    b.eq csi
    cmp x19, #'O'
    b.eq ss3
    cmp x19, #32
    b.lo 3f                     // Esc, then a control key
    orr x0, x19, #32            // Alt+letter arrives as Esc, letter
    mov x1, #K_ALT
    cmp x0, #'f'
    b.eq 4f
    add x1, x1, #1
    cmp x0, #'e'
    b.eq 4f
    add x1, x1, #1
    cmp x0, #'s'
    b.eq 4f
    add x1, x1, #1
    cmp x0, #'h'
    b.eq 4f
    b 1b
3:
    mov x0, x19
    bl unget
escape:
    mov x0, #27
    leave
4:
    mov x0, x1
    leave
8:
    mov x0, x19
    leave

// ESC [ parameters final.
csi:
    mov x21, #0                 // first parameter
    mov x22, #0                 // second (the modifier)
    mov x23, #0                 // which one
    mov x24, #0                 // bytes seen
1:
    mov x0, #500
    bl get_byte
    tbnz x0, #63, csi_ignore
    cmp x0, #32
    b.lo 2f
    cmp x0, #'['                // Linux console F keys: ESC [ [ A
    b.ne 3f
    cbnz x24, 3f
    mov x0, #500
    bl get_byte
    b csi_ignore
2:
    bl unget                    // not part of it
    b csi_ignore
3:
    add x24, x24, #1
    cmp x0, #'@'
    b.hs 5f
    cmp x0, #';'
    b.ne 4f
    add x23, x23, #1
    b 1b
4:
    sub x1, x0, #'0'
    cmp x1, #9
    b.hi 1b
    cmp x23, #1
    b.hi 1b
    mov x2, #10
    cbnz x23, 41f
    cmp x21, #1000
    b.hs 1b
    madd x21, x21, x2, x1
    b 1b
41:
    cmp x22, #1000
    b.hs 1b
    madd x22, x22, x2, x1
    b 1b
5:
    cmp x0, #'~'
    b.eq 7f
    // Ctrl+Home and Ctrl+End (xterm's ESC [ 1 ; 5 H / F).
    mov x1, #K_TOP
    cmp x22, #5
    b.ne 6f
    cmp x0, #'H'
    b.eq 9f
    mov x1, #K_BOTTOM
    cmp x0, #'F'
    b.eq 9f
6:
    mov x1, #K_UP
    cmp x0, #'A'
    b.eq 9f
    mov x1, #K_DOWN
    cmp x0, #'B'
    b.eq 9f
    mov x1, #K_RIGHT
    cmp x0, #'C'
    b.eq 9f
    mov x1, #K_LEFT
    cmp x0, #'D'
    b.eq 9f
    mov x1, #K_HOME
    cmp x0, #'H'
    b.eq 9f
    mov x1, #K_END
    cmp x0, #'F'
    b.eq 9f
    b csi_ignore
7:
    mov x1, #K_HOME
    cmp x21, #1
    b.eq 71f
    cmp x21, #7
    b.ne 72f
71:
    cmp x22, #5
    b.ne 9f
    mov x1, #K_TOP
    b 9f
72:
    mov x1, #K_END
    cmp x21, #4
    b.eq 73f
    cmp x21, #8
    b.ne 74f
73:
    cmp x22, #5
    b.ne 9f
    mov x1, #K_BOTTOM
    b 9f
74:
    mov x1, #K_INS
    cmp x21, #2
    b.eq 9f
    mov x1, #K_DEL
    cmp x21, #3
    b.eq 9f
    mov x1, #K_PGUP
    cmp x21, #5
    b.eq 9f
    mov x1, #K_PGDN
    cmp x21, #6
    b.eq 9f
    // F1-F5: 11-15; F6-F10: 17-21.
    sub x2, x21, #11
    add x1, x2, #K_F1
    cmp x2, #4
    b.ls 9f
    sub x2, x21, #17
    add x1, x2, #(K_F1 + 5)
    cmp x2, #4
    b.ls 9f
csi_ignore:
    mov x1, #K_NONE
9:
    mov x0, x1
    leave

// ESC O final: F1-F4 and the cursor keys of application mode.
ss3:
    mov x0, #500
    bl get_byte
    tbnz x0, #63, csi_ignore
    sub x1, x0, #'P'
    cmp x1, #3
    b.hi 1f
    add x0, x1, #K_F1
    leave
1:
    cmp x0, #32
    b.hs ss3_letters
    bl unget
    b csi_ignore
ss3_letters:
    mov x1, #K_UP
    cmp x0, #'A'
    b.eq 2f
    mov x1, #K_DOWN
    cmp x0, #'B'
    b.eq 2f
    mov x1, #K_RIGHT
    cmp x0, #'C'
    b.eq 2f
    mov x1, #K_LEFT
    cmp x0, #'D'
    b.eq 2f
    mov x1, #K_HOME
    cmp x0, #'H'
    b.eq 2f
    mov x1, #K_END
    cmp x0, #'F'
    b.eq 2f
    b csi_ignore
2:
    mov x0, x1
    leave

// ---------------------------------------------------------------------------
// Output is collected and written with one call.

// w0 = byte. Clobbers only x16, x17 (and x0-x18 when the buffer fills).
out_byte:
    lv x16, out_length
    cmp x16, #OUT_SIZE
    b.hs 1f
    address x17, out_buffer
    strb w0, [x17, x16]
    add x16, x16, #1
    sv x16, out_length, x17
    ret
1:
    frame
    str x19, [sp, #-16]!
    mov w19, w0
    bl out_flush
    mov w0, w19
    bl out_byte
    ldr x19, [sp], #16
    unframe

out_flush:
    frame
    lv x2, out_length
    cbz x2, 1f
    sv xzr, out_length
    mov x0, #1
    address x1, out_buffer
    dos 0x40
1:
    unframe

// x0 = string.
out_str:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
1:
    ldrb w0, [x19], #1
    cbz w0, 2f
    bl out_byte
    b 1b
2:
    ldp x19, x20, [sp], #16
    unframe

// x0 = count of spaces.
out_spaces:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
1:
    cmp x19, #0
    b.le 2f
    mov w0, #' '
    bl out_byte
    sub x19, x19, #1
    b 1b
2:
    ldp x19, x20, [sp], #16
    unframe

// x0 = string, x1 = width: the string, cut or padded with spaces to fit.
out_field:
    enter
    mov x19, x0
    mov x20, x1
1:
    cmp x20, #0
    b.le 3f
    ldrb w0, [x19]
    cbz w0, 2f
    add x19, x19, #1
    bl glyph
    bl out_byte
    sub x20, x20, #1
    b 1b
2:
    mov x0, x20
    bl out_spaces
3:
    leave

// w0 = a byte of text. Returns what to show: controls never reach the
// screen (0x9B would be a control sequence introducer on some terminals).
glyph:
    cmp w0, #32
    b.lo 1f
    cmp w0, #127
    b.eq 1f
    cmp w0, #0x9b
    b.eq 1f
    ret
1:
    mov w0, #'.'
    ret

// x0 = row, x1 = column (1-based).
out_goto:
    enter
    mov x19, x0
    mov x20, x1
    out esc_open
    mov x0, x19
    address x1, number_buffer
    bl utoa
    bl out_str
    mov w0, #';'
    bl out_byte
    mov x0, x20
    address x1, number_buffer
    bl utoa
    bl out_str
    mov w0, #'H'
    bl out_byte
    leave

// ---------------------------------------------------------------------------
// The screen.

// Draws what changed and puts the cursor back.
render:
    enter
    // Keep the cursor in view.
    lv x19, cursor_line
    lv x20, top_line
    lv x21, height
    cmp x19, x20
    b.hs 1f
    mov x20, x19
    bl dirty_all
1:
    add x0, x20, x21
    cmp x19, x0
    b.lo 2f
    sub x20, x19, x21
    add x20, x20, #1
    bl dirty_all
2:
    sv x20, top_line
    lv x0, cursor_ls
    lv x1, cursor
    bl column_of
    mov x22, x0                 // the cursor's column
    lv x23, left_column
    lv x24, cols
    cmp x22, x23
    b.hs 3f
    subs x23, x22, #16
    csel x23, x23, xzr, hs
    cmp x22, x24
    csel x23, xzr, x23, lo
    bl dirty_all
3:
    add x0, x23, x24
    cmp x22, x0
    b.lo 4f
    sub x23, x22, x24
    add x23, x23, #17
    bl dirty_all
4:
    sv x23, left_column
    lv x25, redraw
    setv redraw, R_NONE
    cmp x25, #R_ALL
    b.ne 6f
    bl draw_menu_bar
    bl draw_title
    // The first line shown: walk back from the cursor's.
    lv x26, cursor_ls
    sub x27, x19, x20
5:
    cbz x27, 51f
    mov x0, x26
    bl prev_line
    mov x26, x0
    sub x27, x27, #1
    b 5b
51:
    mov x27, #0                 // screen row
52:
    cmp x27, x21
    b.hs 7f
    mov x0, x27
    mov x1, x26
    bl draw_text_row
    cmn x26, #1
    b.eq 53f
    mov x0, x26
    bl next_line
    mov x26, x0
53:
    add x27, x27, #1
    b 52b
6:
    cmp x25, #R_LINE
    b.ne 7f
    sub x0, x19, x20
    lv x1, cursor_ls
    bl draw_text_row
7:
    bl draw_status
    sub x0, x19, x20
    add x0, x0, #3
    sub x1, x22, x23
    add x1, x1, #1
    bl out_goto
    bl out_flush
    leave

draw_menu_bar:
    enter
    mov x0, #1
    mov x1, #1
    bl out_goto
    out colour_bar
    mov x19, #0                 // menu
    mov x20, #0                 // columns used
1:
    cmp x19, #MENUS
    b.hs 3f
    mov x0, #2
    bl out_spaces
    add x20, x20, #2
    lv x0, menu_open
    cmp x0, x19
    b.ne 11f
    out colour_chosen
11:
    mov x0, x19
    bl menu_title
    mov x21, x0
    ldrb w0, [x21], #1          // the hot letter
    lv x1, menu_open
    cmp x1, x19
    b.eq 12f
    mov w22, w0
    out colour_hot
    mov w0, w22
    bl out_byte
    out colour_bar
    b 13f
12:
    bl out_byte
13:
    mov x0, x21
    bl out_str
    mov x0, x21
    bl strlen
    add x20, x20, x0
    add x20, x20, #1
    out colour_bar
    add x19, x19, #1
    b 1b
3:
    lv x0, cols
    sub x0, x0, x20
    bl out_spaces
    leave

// x0 = menu: returns its title (first letter, then the rest).
menu_title:
    address x1, menu_titles
1:
    cbz x0, 3f
2:
    ldrb w2, [x1], #1
    cbnz w2, 2b
    sub x0, x0, #1
    b 1b
3:
    mov x0, x1
    ret

draw_title:
    enter
    mov x0, #2
    mov x1, #1
    bl out_goto
    out colour_title
    address x19, file_name
    ldrb w0, [x19]
    cbnz w0, 1f
    address x19, untitled
1:
    mov x0, x19
    bl strlen
    mov x20, x0
    lv x21, cols
    sub x22, x21, #2
    cmp x20, x22
    b.ls 2f
    sub x0, x20, x22            // a long path: show its end
    add x19, x19, x0
    mov x20, x22
2:
    sub x22, x21, x20
    lsr x22, x22, #1
    mov x0, x22
    bl out_spaces
    mov x0, x19
    mov x1, x20
    bl out_field
    sub x0, x21, x22
    sub x0, x0, x20
    bl out_spaces
    leave

// x0 = text row (0-based), x1 = the line's start, or -1 past the end.
draw_text_row:
    enter
    mov x19, x1
    add x0, x0, #3
    mov x1, #1
    bl out_goto
    out colour_text
    lv x20, left_column
    lv x21, cols
    add x21, x21, x20           // the column after the last shown
    mov x22, #0                 // column
    mov x26, #0                 // showing the mark colour
    cmn x19, #1
    b.eq 8f
    mov x0, x19
    bl content_end
    mov x23, x0
    // The marked range (empty when nothing is marked).
    mov x24, #0
    mov x25, #0
    lv x0, mark_on
    cbz x0, 1f
    bl selection
    mov x24, x0
    mov x25, x1
1:
    cmp x19, x23
    b.hs 8f
    cmp x22, x21
    b.hs 9f
    cmp x19, x24
    cset w0, hs
    cmp x19, x25
    cset w1, lo
    and w0, w0, w1
    cmp x0, x26
    b.eq 2f
    mov x26, x0
    address x1, colour_text
    address x2, colour_mark
    cmp x26, #0
    csel x0, x2, x1, ne
    bl out_str
2:
    mov x0, x19
    bl getc
    mov w27, w0
    add x19, x19, #1
    add x28, x22, #1            // the column after this character
    cmp w27, #9
    b.ne 3f
    orr x28, x22, #7
    add x28, x28, #1
    mov w27, #' '
3:
    mov w0, w27
    bl glyph
    mov w27, w0
4:
    cmp x22, x20
    b.lo 5f
    cmp x22, x21
    b.hs 5f
    mov w0, w27
    bl out_byte
5:
    add x22, x22, #1
    cmp x22, x28
    b.lo 4b
    b 1b
8:
    cbz x26, 81f
    out colour_text
81:
    cmp x22, x20
    csel x22, x22, x20, hs
    subs x0, x21, x22
    b.ls 9f
    bl out_spaces
9:
    leave

// The status line: hints or a question; modified mark, mode, line:column.
// The last cell of the screen is never written (it would scroll).
draw_status:
    enter
    lv x0, rows
    mov x1, #1
    bl out_goto
    out colour_title
    // Right side, built backwards: "* INS  12:34 ".
    address x19, status_right
    mov x0, x19
    mov w1, #' '
    lv x2, modified
    cbz x2, 1f
    mov w1, #'*'
1:
    strb w1, [x0], #1
    mov x1, x0
    address x0, mode_insert
    lv x2, overtype
    cbz x2, 2f
    address x0, mode_overtype
2:
    bl strcpy
    mov x1, x0
    address x0, mode_mark
    lv x2, mark_on
    cbnz x2, 3f
    address x0, mode_blank
3:
    bl strcpy
    mov x20, x0
    lv x0, cursor_line
    add x0, x0, #1
    address x1, number_buffer
    bl utoa
    mov x1, x20
    bl strcpy
    mov x20, x0
    mov w1, #':'
    strb w1, [x20], #1
    lv x0, cursor_ls
    lv x1, cursor
    bl column_of
    add x0, x0, #1
    address x1, number_buffer
    bl utoa
    mov x1, x20
    bl strcpy
    mov w1, #' '
    strb w1, [x0], #1
    strb wzr, [x0]
    sub x20, x0, x19            // its width
    lv x21, cols
    sub x21, x21, #1
    sub x22, x21, x20           // room for the left side
    lv x0, status_message
    cbnz x0, 4f
    address x0, status_hints
4:
    mov x1, x22
    bl out_field
    mov x0, x19
    mov x1, x20
    bl out_field
    leave

// ---------------------------------------------------------------------------
// Menus.

// x0 = menu. Returns x0 = a command, or -1.
menu_run:
    enter
    mov x19, x0                 // menu
    mov x20, #0                 // item
1:
    sv x19, menu_open
    setv redraw, R_ALL
    bl render
    mov x0, x19
    mov x1, x20
    bl draw_menu
    mov x21, x0                 // items
    bl get_key
    cmp x0, #27
    b.eq 8f
    cmp x0, #K_F10
    b.eq 8f
    cmp x0, #K_LEFT
    b.eq 2f
    cmp x0, #K_RIGHT
    b.eq 3f
    cmp x0, #K_UP
    b.eq 4f
    cmp x0, #K_DOWN
    b.eq 5f
    cmp x0, #13
    b.eq 7f
    sub x1, x0, #K_ALT
    cmp x1, #MENUS
    b.lo 61f
    cmp x0, #255
    b.hi 1b
    bl toupper
    mov w22, w0
    mov x23, #0                 // an item's hot letter?
6:
    cmp x23, x21
    b.hs 62f
    mov x0, x19
    mov x1, x23
    bl menu_item
    ldrb w2, [x0], #1           // where the hot letter is
    ldrb w0, [x0, x2]
    bl toupper
    cmp w0, w22
    b.eq 63f
    add x23, x23, #1
    b 6b
62:
    mov x1, #0                  // else a menu's
    cmp w22, #'F'
    b.eq 61f
    mov x1, #1
    cmp w22, #'E'
    b.eq 61f
    mov x1, #2
    cmp w22, #'S'
    b.eq 61f
    mov x1, #3
    cmp w22, #'H'
    b.ne 1b
61:
    mov x19, x1
    mov x20, #0
    b 1b
63:
    mov x20, x23
    b 7f
2:
    add x19, x19, #(MENUS - 1)
    and x19, x19, #(MENUS - 1)
    mov x20, #0
    b 1b
3:
    add x19, x19, #1
    and x19, x19, #(MENUS - 1)
    mov x20, #0
    b 1b
4:
    cbnz x20, 41f
    mov x20, x21
41:
    sub x20, x20, #1
    b 1b
5:
    add x20, x20, #1
    cmp x20, x21
    csel x20, x20, xzr, lo
    b 1b
7:
    setv menu_open, -1
    setv redraw, R_ALL
    add x0, x20, x19, lsl #3
    leave
8:
    setv menu_open, -1
    setv redraw, R_ALL
    mov x0, #-1
    leave

// x0 = menu, x1 = item. Returns x0 = the item (hot index byte, text), or 0
// past the last.
menu_item:
    address x2, menu_items
1:
    cbz x0, 3f
2:
    ldrb w3, [x2], #1
    cmp w3, #0xff
    b.eq 21f
22:
    ldrb w3, [x2], #1
    cbnz w3, 22b
    b 2b
21:
    sub x0, x0, #1
    b 1b
3:
    ldrb w3, [x2]
    cmp w3, #0xff
    b.eq 6f
    cbz x1, 5f
    add x2, x2, #1
4:
    ldrb w3, [x2], #1
    cbnz w3, 4b
    sub x1, x1, #1
    b 3b
5:
    mov x0, x2
    ret
6:
    mov x0, #0
    ret

// x0 = menu, x1 = chosen item: draws the drop-down and puts the cursor on
// the item. Returns x0 = the number of items.
draw_menu:
    enter
    mov x19, x0
    mov x20, x1
    // Its column: under the title on the bar.
    mov x21, #1
    mov x22, #0
1:
    cmp x22, x19
    b.hs 2f
    mov x0, x22
    bl menu_title
    bl strlen
    add x21, x21, x0            // letters
    add x21, x21, #2
    add x22, x22, #1
    b 1b
2:
    add x21, x21, #1
    mov x0, #2
    mov x1, x21
    bl out_goto
    out colour_bar
    address x0, menu_border
    bl out_str
    mov x22, #0
3:
    mov x0, x19
    mov x1, x22
    bl menu_item
    cbz x0, 5f
    mov x23, x0
    add x0, x22, #3
    mov x1, x21
    bl out_goto
    out colour_bar
    mov w0, #'|'
    bl out_byte
    cmp x22, x20
    b.ne 31f
    out colour_chosen
31:
    mov w0, #' '
    bl out_byte
    ldrb w24, [x23], #1         // hot index
    mov x25, #0
32:
    ldrb w26, [x23, x25]
    cbz w26, 35f
    cmp x25, x24
    b.ne 33f
    cmp x22, x20
    b.eq 33f
    out colour_hot
    mov w0, w26
    bl out_byte
    out colour_bar
    b 34f
33:
    mov w0, w26
    bl out_byte
34:
    add x25, x25, #1
    b 32b
35:
    mov x0, #19
    sub x0, x0, x25
    bl out_spaces
    out colour_bar
    mov w0, #'|'
    bl out_byte
    add x22, x22, #1
    b 3b
5:
    add x0, x22, #3
    mov x1, x21
    bl out_goto
    out colour_bar
    address x0, menu_border
    bl out_str
    add x0, x20, #3
    add x1, x21, #2
    bl out_goto
    bl out_flush
    mov x0, x22
    leave

// ---------------------------------------------------------------------------
// Boxes. Lines are packed NUL-terminated strings; a byte 1 ends them.

// x0 = the lines. Draws the screen and the box; returns x0 = the row and
// x1 = the column of the first line's text, x2 = the text width.
draw_box:
    enter
    mov x19, x0
    setv redraw, R_ALL
    bl render
    // Width and number of lines.
    mov x20, #0                 // widest
    mov x21, #0                 // lines
    mov x22, x19
1:
    ldrb w0, [x22]
    cmp w0, #1
    b.eq 3f
    mov x0, x22
    bl strlen
    cmp x0, x20
    csel x20, x0, x20, hi
    add x22, x22, x0
    add x22, x22, #1
    add x21, x21, #1
    b 1b
3:
    lv x0, cols
    sub x0, x0, #6
    cmp x20, x0
    csel x20, x20, x0, lo
    lv x23, rows
    sub x23, x23, x21
    sub x23, x23, #2
    asr x23, x23, #1
    add x23, x23, #1            // the top border's row
    cmp x23, #1
    csinc x23, x23, xzr, gt
    lv x24, cols
    sub x24, x24, x20
    sub x24, x24, #4
    lsr x24, x24, #1
    add x24, x24, #1            // the left column
    out colour_box
    mov x0, x23
    mov x1, x24
    bl out_goto
    mov x0, x20
    bl box_border
    mov x25, #0
    mov x22, x19
4:
    cmp x25, x21
    b.hs 5f
    add x0, x23, x25
    add x0, x0, #1
    lv x1, rows
    cmp x0, x1
    b.hs 5f                     // never past the screen
    mov x1, x24
    bl out_goto
    mov w0, #'|'
    bl out_byte
    mov w0, #' '
    bl out_byte
    mov x0, x22
    mov x1, x20
    bl out_field
    mov w0, #' '
    bl out_byte
    mov w0, #'|'
    bl out_byte
    mov x0, x22
    bl strlen
    add x22, x22, x0
    add x22, x22, #1
    add x25, x25, #1
    b 4b
5:
    add x0, x23, x25
    add x0, x0, #1
    lv x1, rows
    cmp x0, x1
    b.hs 6f
    mov x1, x24
    bl out_goto
    mov x0, x20
    bl box_border
6:
    bl out_flush
    add x0, x23, #1
    add x1, x24, #2
    mov x2, x20
    leave

// x0 = text width.
box_border:
    enter
    add x19, x0, #2
    mov w0, #'+'
    bl out_byte
1:
    mov w0, #'-'
    bl out_byte
    subs x19, x19, #1
    b.ne 1b
    mov w0, #'+'
    bl out_byte
    leave

// x0 = lines: shows them until Enter or Esc.
info_box:
    enter
    bl draw_box
1:
    bl get_key
    cmp x0, #13
    b.eq 2f
    cmp x0, #27
    b.ne 1b
2:
    bl dirty_all
    leave

// x0 = message, x1 = a second line: a box with both.
message2_box:
    enter
    mov x19, x1
    address x1, box_buffer
    bl strcpy                   // messages are short
    add x1, x0, #1
    mov x0, x19
    mov x20, #0
1:
    ldrb w2, [x0], #1
    cbz w2, 2f
    cmp x20, #200
    b.hs 2f
    strb w2, [x1], #1
    add x20, x20, #1
    b 1b
2:
    strb wzr, [x1], #1
    strb wzr, [x1], #1
    address x0, press_text
    bl strcpy
    mov w1, #1
    strb w1, [x0, #1]
    address x0, box_buffer
    bl info_box
    leave

// x0 = error, x1 = the file it is about.
error_box:
    enter
    mov x19, x1
    bl error_text
    mov x1, x19
    bl message2_box
    leave

memory_box:
    frame
    mov x0, #8
    bl error_text
    address x1, memory_hint
    bl message2_box
    unframe

// x0 = title, x1 = a buffer of PATH_MAX + 1 bytes, already holding the
// initial text. Returns x0 = 1 for Enter, 0 for Esc.
prompt:
    enter
    mov x19, x0
    mov x20, x1
    // The box: title, field, hint.
    address x1, box_buffer
    bl strcpy
    add x1, x0, #1
    mov x2, #60                 // the field's blank line sets the width
1:
    mov w3, #' '
    strb w3, [x1], #1
    subs x2, x2, #1
    b.ne 1b
    strb wzr, [x1], #1
    address x0, prompt_hint
    bl strcpy
    mov w1, #1
    strb w1, [x0, #1]
    address x0, box_buffer
    bl draw_box
    add x21, x0, #1             // the field's row
    mov x22, x1                 // column
    mov x23, x2                 // width
    mov x0, x20
    bl strlen
    mov x24, x0                 // length
2:
    mov x0, x21
    mov x1, x22
    bl out_goto
    out colour_field
    sub x25, x23, #1            // the end of the text, with room to type
    subs x26, x24, x25
    csel x26, x26, xzr, hi
    add x0, x20, x26
    mov x1, x23
    bl out_field
    mov x0, x21
    sub x1, x24, x26
    add x1, x1, x22
    bl out_goto
    bl out_flush
    bl get_key
    cmp x0, #13
    b.eq 6f
    cmp x0, #27
    b.eq 7f
    cmp x0, #8
    b.eq 4f
    cmp x0, #9
    b.eq 3f
    cmp x0, #32
    b.lo 2b
    cmp x0, #255
    b.hi 2b
    cmp x0, #127
    b.eq 2b
3:
    cmp x24, #PATH_MAX
    b.hs 2b
    strb w0, [x20, x24]
    add x24, x24, #1
    strb wzr, [x20, x24]
    b 2b
4:
    cbz x24, 2b
    sub x24, x24, #1
    strb wzr, [x20, x24]
    b 2b
6:
    bl dirty_all
    mov x0, #1
    leave
7:
    bl dirty_all
    mov x0, #0
    leave

// ---------------------------------------------------------------------------
.section .rodata
esc_open:      .asciz "\033["
esc_clear:     .asciz "\033[2J"
esc_home:      .asciz "\033[1;1H"
esc_reset:     .asciz "\033[0m"
colour_text:   .asciz "\033[0;37;44m"
colour_mark:   .asciz "\033[0;30;47m"
colour_bar:    .asciz "\033[0;30;47m"
colour_box:    .asciz "\033[0;30;47m"
colour_hot:    .asciz "\033[0;31;47m"
colour_chosen: .asciz "\033[0;37;40m"
colour_field:  .asciz "\033[0;37;40m"
colour_title:  .asciz "\033[0;30;46m"
crlf_bytes:    .ascii "\r\n"
temp_pattern:  .asciz "EDIT$000.TMP"
backup_pattern: .asciz "EDIT$000.BAK"
untitled:      .asciz "Untitled"
status_hints:  .asciz " F1=Help  F10/Esc=Menu  F2=Save  F5=Mark"
mode_insert:   .asciz " INS"
mode_overtype: .asciz " OVR"
mode_mark:     .asciz " MARK  "
mode_blank:    .asciz "  "

menu_titles:
    .asciz "File"
    .asciz "Edit"
    .asciz "Search"
    .asciz "Help"
menu_border: .asciz "+--------------------+"
// Per item: the hot letter's index, the text. 0xFF ends a menu.
menu_items:
    .byte 0
    .asciz "New"
    .byte 0
    .asciz "Open..."
    .byte 0
    .asciz "Save"
    .byte 5
    .asciz "Save As..."
    .byte 1
    .asciz "Exit"
    .byte 0xff
    .byte 2
    .asciz "Cut       Ctrl+X"
    .byte 0
    .asciz "Copy      Ctrl+O"
    .byte 0
    .asciz "Paste     Ctrl+V"
    .byte 0
    .asciz "Delete       Del"
    .byte 0xff
    .byte 0
    .asciz "Find..."
    .byte 0
    .asciz "Repeat Last  F3"
    .byte 2
    .asciz "Replace..."
    .byte 0xff
    .byte 0
    .asciz "Keys          F1"
    .byte 0
    .asciz "About..."
    .byte 0xff

open_title:    .asciz "Open file:"
save_title:    .asciz "Save as:"
find_title:    .asciz "Find:"
replace_title: .asciz "Replace with:"
prompt_hint:   .asciz "Enter=OK   Esc=Cancel"
press_text:    .asciz "Press Enter or Esc"
save_question:
    .asciz "The text has changed. Save it?"
    .asciz ""
    .asciz "Y=Yes   N=No   Esc=Cancel"
    .byte 1
overwrite_question:
    .asciz "That file exists. Replace it?"
    .asciz ""
    .asciz "Y=Yes   N=No"
    .byte 1
replace_question: .asciz " Replace?  Y=Yes  N=No  A=All  Esc=Stop"
not_found_text: .asciz "Text not found:"
replaced_text:  .asciz "occurrences replaced"
memory_hint:    .asciz "The text cannot grow any further."
stranded_text:  .asciz "Not saved. The old file is now named:"
about_text:
    .asciz "ARM DOS EDIT"
    .asciz ""
    .asciz "A full-screen text editor."
    .asciz ""
    .asciz "Press Enter or Esc"
    .byte 1
help_text:
    .asciz "Arrows Home End PgUp PgDn   Move"
    .asciz "Ctrl+T  Ctrl+B              Top, bottom of the file"
    .asciz "Ins                         Insert / overtype"
    .asciz "Del  Backspace              Delete (joins lines)"
    .asciz "F5, then move               Mark a block (F5 ends)"
    .asciz "Ctrl+X                      Cut block or line"
    .asciz "Ctrl+O  (Ctrl+C)            Copy block or line"
    .asciz "Ctrl+V                      Paste"
    .asciz "Ctrl+F  F3                  Find, find again"
    .asciz "F2                          Save"
    .asciz "Ctrl+Q                      Quit"
    .asciz "F10  Esc  Alt+letter        Menus"
    .asciz ""
    .asciz "Press Enter or Esc"
    .byte 1

// A code byte and its message; code 0 ends with the general one.
error_table:
    .byte 2
    .asciz "File not found"
    .byte 3
    .asciz "Path not found"
    .byte 4
    .asciz "Too many open files"
    .byte 5
    .asciz "Access denied"
    .byte 8
    .asciz "Insufficient memory"
    .byte 15
    .asciz "Invalid drive"
    .byte 19
    .asciz "The disk is write-protected"
    .byte 32
    .asciz "Sharing violation"
    .byte E_DISK_FULL
    .asciz "Disk full or write error"
    .byte 80
    .asciz "File exists"
    .byte E_TOO_BIG
    .asciz "File too large to edit"
    .byte E_DEVICE
    .asciz "That is a device, not a file"
    .byte E_DIRECTORY
    .asciz "That is a directory"
    .byte E_NAME
    .asciz "Invalid file name"
    .byte E_READONLY
    .asciz "The file is read-only"
    .byte 0
    .asciz "File or device error"

.section .data
.balign 8
menu_open: .quad -1

.section .bss
.balign 8
buffer: .skip 8
capacity: .skip 8
gap_start: .skip 8
gap_end: .skip 8
modified: .skip 8
unix_lines: .skip 8
cursor: .skip 8
cursor_ls: .skip 8
cursor_line: .skip 8
want_column: .skip 8
top_line: .skip 8
left_column: .skip 8
overtype: .skip 8
mark_on: .skip 8
mark: .skip 8
clip: .skip 8
clip_size: .skip 8
redraw: .skip 8
redraw_line: .skip 8
status_message: .skip 8
rows: .skip 8
cols: .skip 8
height: .skip 8
old_break: .skip 8
ctrl_c_flag: .skip 8
fifo_head: .skip 8
fifo_tail: .skip 8
pushed_back: .skip 8
after_cr: .skip 8
out_length: .skip 8
typed: .skip 8
number_buffer: .skip 24
status_right: .skip 80
file_name: .skip PATH_MAX + 1
prompt_path: .skip PATH_MAX + 1
find_text: .skip PATH_MAX + 1
replace_text: .skip PATH_MAX + 1
real_name: .skip 520
temp_name: .skip 160
backup_name: .skip 160
box_buffer: .skip 512
dta: .skip 280
fifo: .skip FIFO_SIZE
out_buffer: .skip OUT_SIZE
