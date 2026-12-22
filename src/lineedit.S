// SPDX-License-Identifier: MIT
// The console line editor, and what MS-DOS 5's DOSKEY added to it: command
// history and macros. DOS kept these in a resident program that hooked the
// line input of COMMAND (INT 2Fh, AX=4810h); here they are part of the
// kernel, and DOSKEY.EXE lists and changes them through E7h.
//
// Every line typed at the keyboard can be edited: Left, Right, Home, End,
// Ctrl-Left, Ctrl-Right, Ins, Del, Backspace, and Esc to clear it. The
// COMMAND prompt also has the history: Up, Down, PgUp, PgDn, F1 and F3 (the
// previous command as the template), F7, F8 and F9, and runs macros.
//
// The screen is changed with printable characters, BS and CR only, which the
// serial terminal, the framebuffer and the firmware console all have. None
// of these can move the cursor back over the right edge, so when a line that
// may have wrapped has to be edited, it is shown again on a row of its own
// that scrolls sideways (RL_WINDOW characters).
.equ RL_PLAIN, 0                // read_line's callers in DATE, TIME, CON reads
.equ RL_DOS, 1                  // 0Ah: ^Z is a character, only CR is echoed
.equ RL_PROMPT, 2               // COMMAND's prompt: history
.equ RL_EDGE, 79                // the least number of columns used
.equ RL_WINDOW, 78
.equ RL_KEY_WAIT, 20            // 1/20 s for the rest of a key's sequence
.equ HIST_MAX, 8192
.equ HIST_MIN, 256
.equ MACRO_MAX, 8192
.equ MACRO_LINE, 256            // "NAME=text" with its NUL
.equ MACRO_OUT, 1024            // an expanded macro

// Results of rl_key above the characters.
.equ KEY_UP, 0x100
.equ KEY_DOWN, 0x101
.equ KEY_RIGHT, 0x102
.equ KEY_LEFT, 0x103
.equ KEY_HOME, 0x104
.equ KEY_END, 0x105
.equ KEY_INS, 0x106
.equ KEY_DEL, 0x107
.equ KEY_PGUP, 0x108
.equ KEY_PGDN, 0x109
.equ KEY_F1, 0x10a
.equ KEY_F3, 0x10c
.equ KEY_F7, 0x110
.equ KEY_F8, 0x111
.equ KEY_F9, 0x112
.equ KEY_WORD_RIGHT, 0x120
.equ KEY_WORD_LEFT, 0x121
.equ KEY_REPORT, 0x122          // ESC[..R: its text is in rl_sequence
.equ KEY_NONE, 0x123

.section .text
// x0 = buffer, x1 = most characters (the buffer holds one more, the NUL).
// Returns x0 = length and x2 = 1 when standard input ended.
//
// Registers of the editor and its rl_ helpers: x19 buffer, x20 most
// characters, x21 length, x22 mode, x23 cursor, x24 column where the line
// starts, x25 first character shown (-1: the whole line is), x26 insert
// mode, x27 history position (offset in hist_text), x28 keyboard input.
read_line:
    mov x2, #RL_PLAIN
read_line_mode:
    stp x29, x30, [sp, #-96]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    mov x19, x0
    mov x20, x1
    mov x22, x2
    address x9, rl_overstrike
    ldr x9, [x9]
    eor x26, x9, #1
    address x9, hist_used
    ldr x27, [x9]
    bl stdin_is_keyboard
    mov x28, x0
rl_restart:
    mov x21, #0
    mov x23, #0
    mov x25, #-1
    address x9, con_column
    ldr x24, [x9]
rl_next:
    bl rl_key
    cmp w0, #26
    b.eq rl_eof
    cmp w0, #3
    b.eq rl_cancel
    cmp w0, #13
    b.eq rl_done
    cmp w0, #10
    b.eq rl_done
    cmp w0, #8
    b.eq rl_backspace
    cmp w0, #127
    b.eq rl_backspace
    cmp w0, #27
    b.eq rl_clear
    cmp w0, #KEY_UP
    b.hs rl_special
    cmp w0, #32
    b.lo rl_next
    cmp w0, #126
    b.hi rl_next
    bl rl_insert
    b rl_next

rl_special:
    cmp w0, #KEY_REPORT
    b.eq rl_report
    bl rl_shows_eof             // a line with ^Z only grows and shrinks
    cbnz x1, rl_next
    cmp w0, #KEY_LEFT
    b.eq rl_left
    cmp w0, #KEY_RIGHT
    b.eq rl_right
    cmp w0, #KEY_HOME
    b.eq rl_home
    cmp w0, #KEY_END
    b.eq rl_end
    cmp w0, #KEY_WORD_LEFT
    b.eq rl_word_left
    cmp w0, #KEY_WORD_RIGHT
    b.eq rl_word_right
    cmp w0, #KEY_DEL
    b.eq rl_delete
    cmp w0, #KEY_INS
    b.eq rl_toggle
    cmp x22, #RL_PROMPT
    b.ne rl_next
    cmp w0, #KEY_UP
    b.eq rl_up
    cmp w0, #KEY_DOWN
    b.eq rl_down
    cmp w0, #KEY_PGUP
    b.eq rl_oldest
    cmp w0, #KEY_PGDN
    b.eq rl_newest
    cmp w0, #KEY_F1
    b.eq rl_f1
    cmp w0, #KEY_F3
    b.eq rl_f3
    cmp w0, #KEY_F7
    b.eq rl_f7
    cmp w0, #KEY_F8
    b.eq rl_f8
    cmp w0, #KEY_F9
    b.eq rl_f9
    b rl_next

rl_eof:
    cmp x22, #RL_DOS
    b.eq 1f
    mov x2, #1
    b rl_finish
1:                              // 0Ah keeps ^Z as a character and shows it
    cmp x23, x21
    b.ne rl_next
    cmp x21, x20
    b.hs rl_next
    mov w0, #26
    strb w0, [x19, x21]
    add x21, x21, #1
    mov x23, x21
    address x0, ctrl_z_mark
    bl puts
    b rl_next
rl_cancel:                      // ^C discards the line, as COMMAND does
    mov x0, x21
    bl rl_move
    address x0, ctrl_c_mark
    bl puts
    address x9, hist_used
    ldr x27, [x9]
    cmp x22, #RL_PROMPT
    b.ne rl_restart
    address x0, newline
    bl puts
    mov x21, #0
    mov x23, #0
    bl rl_reprompt
    b rl_next
rl_done:
    mov x2, #0
rl_finish:
    str x2, [sp, #-16]!
    strb wzr, [x19, x21]
    address x0, newline
    cmp x22, #RL_DOS            // 0Ah echoes only the carriage return
    b.ne 1f
    address x0, carriage_return
1:
    bl puts
    mov x0, x21
    ldr x2, [sp], #16
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #96
    ret

rl_backspace:
    cbz x23, rl_next
    sub x0, x23, #1
    b rl_remove
rl_delete:
    cmp x23, x21
    b.hs rl_next
    mov x0, x23
rl_remove:                      // x0 = the character to remove
    mov x9, x0
1:
    add x10, x9, #1
    cmp x10, x21
    b.hs 2f
    ldrb w11, [x19, x10]
    strb w11, [x19, x9]
    mov x9, x10
    b 1b
2:
    mov x1, x21
    mov x2, x23
    sub x21, x21, #1
    mov x23, x0
    bl rl_update
    b rl_next
rl_clear:
    cbz x28, rl_next            // a file's Esc is ignored
    address x9, hist_used
    ldr x27, [x9]
    address x0, rl_empty
    mov x1, #0
    bl rl_replace
    b rl_next
rl_toggle:
    eor x26, x26, #1
    b rl_next
rl_left:
    cbz x23, rl_next
    sub x0, x23, #1
    b rl_go
rl_right:
    cmp x23, x21
    b.hs rl_next
    add x0, x23, #1
    b rl_go
rl_home:
    mov x0, #0
    b rl_go
rl_end:
    mov x0, x21
rl_go:
    bl rl_move
    b rl_next
rl_word_left:
    mov x0, x23
1:                              // blanks, then the word before them
    cbz x0, rl_go
    sub x9, x0, #1
    ldrb w10, [x19, x9]
    cmp w10, #' '
    b.ne 2f
    mov x0, x9
    b 1b
2:
    cbz x0, rl_go
    sub x9, x0, #1
    ldrb w10, [x19, x9]
    cmp w10, #' '
    b.eq rl_go
    mov x0, x9
    b 2b
rl_word_right:
    mov x0, x23
1:                              // the rest of the word, then the blanks
    cmp x0, x21
    b.hs rl_go
    ldrb w10, [x19, x0]
    cmp w10, #' '
    b.eq 2f
    add x0, x0, #1
    b 1b
2:
    cmp x0, x21
    b.hs rl_go
    ldrb w10, [x19, x0]
    cmp w10, #' '
    b.ne rl_go
    add x0, x0, #1
    b 2b
rl_report:                      // a terminal's answer is input, as in DOS
    address x0, rl_sequence
    str x0, [sp, #-16]!
1:
    ldr x9, [sp]
    ldrb w0, [x9], #1
    str x9, [sp]
    cbz w0, 2f
    bl rl_insert
    b 1b
2:
    add sp, sp, #16
    b rl_next

rl_up:
    cbz x27, rl_next
    mov x0, x27
    bl hist_before
    mov x27, x0
    b rl_recall
rl_down:
    address x9, hist_used
    ldr x9, [x9]
    cmp x27, x9
    b.hs rl_next
    mov x0, x27
    bl hist_after
    mov x27, x0
    b rl_recall
rl_oldest:
    mov x27, #0
    b rl_recall
rl_newest:
    address x9, hist_used
    ldr x0, [x9]
    cbz x0, rl_next
    bl hist_before
    mov x27, x0
rl_recall:                      // the end of the history is an empty line
    mov x0, x27
    bl hist_entry
    bl rl_replace
    b rl_next
rl_f1:                          // the next character of the previous command
    bl hist_last
    cmp x23, x1
    b.hs rl_next
    ldrb w0, [x0, x23]
    cmp x23, x21
    b.lo rl_right
    bl rl_insert
    b rl_next
rl_f3:                          // the rest of it
    mov x0, x21
    bl rl_move
1:
    bl hist_last
    cmp x23, x1
    b.hs rl_next
    cmp x21, x20
    b.hs rl_next
    ldrb w0, [x0, x23]
    bl rl_insert
    b 1b
rl_f7:
    address x0, newline
    bl puts
    str xzr, [sp, #-16]!        // offset, line number
    str xzr, [sp, #8]
1:
    ldr x0, [sp]
    address x9, hist_used
    ldr x9, [x9]
    cmp x0, x9
    b.hs 2f
    ldr x0, [sp, #8]
    add x0, x0, #1
    str x0, [sp, #8]
    mov x1, #1
    bl print_number_width
    address x0, rl_colon
    bl puts
    ldr x0, [sp]
    bl hist_entry
    bl puts
    address x0, newline
    bl puts
    ldr x0, [sp]
    bl hist_after
    str x0, [sp]
    b 1b
2:
    add sp, sp, #16
    bl rl_reprompt
    b rl_next
rl_f8:                          // the previous command that starts like this
    address x9, hist_used
    ldr x9, [x9]
    cbz x9, rl_next
    cmp x27, x9
    csel x10, x27, x9, lo
    stp x10, x9, [sp, #-16]!    // where the search is, how far it can go
1:
    ldr x0, [sp]
    cbnz x0, 2f
    address x9, hist_used       // from the oldest on to the newest
    ldr x0, [x9]
2:
    bl hist_before
    str x0, [sp]
    bl hist_entry
    cmp x1, x23
    b.lo 4f
    mov x9, #0
3:
    cmp x9, x23
    b.hs 5f
    ldrb w10, [x0, x9]
    ldrb w11, [x19, x9]
    add x9, x9, #1
    cmp w10, w11
    b.eq 3b
4:                              // once around at most
    bl hist_entry_size
    ldr x9, [sp, #8]
    subs x9, x9, x0
    str x9, [sp, #8]
    b.gt 1b
    add sp, sp, #16
    b rl_next
5:
    ldr x27, [sp], #16
    str x23, [sp, #-16]!        // the cursor stays, for the next F8
    bl rl_replace
    ldr x0, [sp], #16
    b rl_go
rl_f9:                          // a command by its number in F7's list
    address x0, newline
    bl puts
    address x0, rl_number_prompt
    bl puts
    stp xzr, xzr, [sp, #-16]!   // number, digits
1:
    bl rl_key
    ldp x9, x10, [sp]
    cmp w0, #13
    b.eq 4f
    cmp w0, #10
    b.eq 4f
    cmp w0, #3
    b.eq 3f
    cmp w0, #26
    b.eq 3f
    cmp w0, #27
    b.eq 3f
    cmp w0, #8
    b.eq 2f
    cmp w0, #127
    b.eq 2f
    sub w11, w0, #'0'
    cmp w11, #9
    b.hi 1b
    cmp x10, #5
    b.hs 1b
    mov x12, #10
    madd x9, x9, x12, x11
    add x10, x10, #1
    stp x9, x10, [sp]
    bl stdout_putc
    b 1b
2:
    cbz x10, 1b
    mov x12, #10
    udiv x9, x9, x12
    sub x10, x10, #1
    stp x9, x10, [sp]
    address x0, erase_char
    bl puts
    b 1b
3:
    str xzr, [sp]
4:
    ldr x0, [sp], #16
    str x0, [sp, #-16]!
    address x0, newline
    bl puts
    bl rl_reprompt
    ldr x0, [sp], #16
    cbz x0, rl_next
    sub x0, x0, #1
    bl hist_by_index
    cbnz x1, rl_next
    mov x27, x0
    b rl_recall

// The prompt again, on a new row, with the line and its cursor.
rl_reprompt:
    frame
    bl shell_prompt
    mov x25, #-1
    address x9, con_column
    ldr x24, [x9]
    mov x0, #0
    mov x1, #0
    mov x2, #0
    bl rl_update
    unframe

// w0 = character to type at the cursor.
rl_insert:
    frame
    cmp x23, x21
    b.lo 1f
    cmp x21, x20
    b.hs 9f
    strb w0, [x19, x21]
    add x21, x21, #1
    mov x23, x21
    tbz x25, #63, 3f
    bl stdout_putc              // at the end: the terminal wraps the line
    unframe
1:
    cbnz x26, 2f
    strb w0, [x19, x23]
    mov x0, x23
    mov x1, x21
    mov x2, x23
    add x23, x23, #1
    bl rl_update
    unframe
2:
    cmp x21, x20
    b.hs 9f
    mov x9, x21
21:
    sub x10, x9, #1
    ldrb w11, [x19, x10]
    strb w11, [x19, x9]
    mov x9, x10
    cmp x9, x23
    b.hi 21b
    strb w0, [x19, x23]
    mov x0, x23
    mov x1, x21
    mov x2, x23
    add x21, x21, #1
    add x23, x23, #1
    bl rl_update
    unframe
3:
    bl rl_draw
9:
    unframe

// x0 = text, x1 = length: the line becomes it, with the cursor at its end.
rl_replace:
    frame
    cmp x1, x20
    csel x1, x20, x1, hi
    mov x9, #0
1:
    cmp x9, x1
    b.hs 2f
    ldrb w10, [x0, x9]
    strb w10, [x19, x9]
    add x9, x9, #1
    b 1b
2:
    mov x2, x23
    mov x9, x21
    mov x21, x1
    mov x23, x1
    mov x1, x9
    mov x0, #0
    bl rl_update
    unframe

// x0 = new cursor.
rl_move:
    frame
    cmp x0, x23
    b.eq 9f
    mov x2, x23
    mov x23, x0
    mov x0, x21
    bl rl_fits
    cbz x0, 3f
    cmp x23, x2
    b.lo 2f
    mov x0, x2
    mov x1, x23
    bl rl_print
    unframe
2:
    sub x0, x2, x23
    bl rl_back
    unframe
3:
    bl rl_draw
9:
    unframe

// The line changed from character x0 on; it was x1 characters long, with
// the cursor at x2. Shows the new line and cursor.
rl_update:
    frame
    stp x0, x1, [sp, #-32]!
    str x2, [sp, #16]
    cmp x1, x21
    csel x0, x1, x21, hi
    bl rl_fits
    cbz x0, 3f
    ldp x9, x10, [sp]
    ldr x2, [sp, #16]
    sub x0, x2, x9
    bl rl_back
    ldr x0, [sp]
    mov x1, x21
    bl rl_print
    ldr x9, [sp, #8]
    subs x9, x9, x21            // blank what the old line had more
    csel x9, xzr, x9, lo
    str x9, [sp, #8]
    mov x0, x9
    bl rl_blanks
    ldr x9, [sp, #8]
    sub x0, x21, x23
    add x0, x0, x9
    bl rl_back
    b 4f
3:
    bl rl_draw
4:
    add sp, sp, #32
    unframe

// x0 = longest length to show. Returns x0 = 1 when it fits on the prompt's
// row; otherwise 0, with the line moved to a row of its own. Keeps x2.
rl_fits:
    tbz x25, #63, 2f
    add x9, x24, x0
    cmp x9, #RL_EDGE
    b.hs 1f
    mov x0, #1
    ret
1:
    frame
    str x2, [sp, #-16]!
    address x0, newline
    bl puts
    mov x25, #0
    ldr x2, [sp], #16
    mov x0, #0
    unframe
2:
    mov x0, #0
    ret

// The whole row of a line that scrolls sideways.
rl_draw:
    frame
    cmp x23, x25
    csel x25, x23, x25, lo
    sub x9, x23, x25
    cmp x9, #RL_WINDOW
    b.lo 1f
    sub x25, x23, #(RL_WINDOW - 1)
1:
    mov x0, #13
    bl stdout_putc
    add x1, x25, #RL_WINDOW
    cmp x1, x21
    csel x1, x21, x1, hi
    str x1, [sp, #-16]!
    mov x0, x25
    bl rl_print
    ldr x9, [sp]
    sub x9, x9, x25
    mov x0, #RL_WINDOW
    sub x0, x0, x9
    bl rl_blanks
    add sp, sp, #16
    sub x9, x23, x25
    mov x0, #RL_WINDOW
    sub x0, x0, x9
    bl rl_back
    unframe

// Prints characters x0 to x1 (not included) of the line.
rl_print:
    frame
    stp x0, x1, [sp, #-16]!
1:
    ldp x9, x1, [sp]
    cmp x9, x1
    b.hs 2f
    ldrb w0, [x19, x9]
    add x9, x9, #1
    str x9, [sp]
    bl stdout_putc
    b 1b
2:
    add sp, sp, #16
    unframe
// x0 = how many blanks, or steps back.
rl_blanks:
    mov w1, #' '
    b rl_repeat
rl_back:
    mov w1, #8
rl_repeat:
    frame
    stp x0, x1, [sp, #-16]!
1:
    ldp x9, x0, [sp]
    cmp x9, #0
    b.le 2f
    sub x9, x9, #1
    str x9, [sp]
    bl stdout_putc
    b 1b
2:
    add sp, sp, #16
    unframe

// Returns x1 = 1 when the line holds a ^Z (only 0Ah stores one; it is shown
// as two characters). Keeps x0.
rl_shows_eof:
    mov x1, #0
    mov x9, #0
1:
    cmp x9, x21
    b.hs 2f
    ldrb w10, [x19, x9]
    add x9, x9, #1
    cmp w10, #26
    b.ne 1b
    mov x1, #1
2:
    ret

// Returns x0 = 1 when standard input is the keyboard (CON, or AUX after
// CTTY AUX), as read_key decides.
stdin_is_keyboard:
    address x0, con_direct
    ldr x0, [x0]
    cbnz x0, 1f
    address x0, handles
    ldr x0, [x0]
    cbz x0, 1f
    address x1, dev_objects
    cmp x0, x1
    b.eq 1f
    add x1, x1, #(DEV_AUX * DEV_OBJ_SIZE)
    cmp x0, x1
    b.eq 1f
    mov x0, #0
    ret
1:
    mov x0, #1
    ret

// Returns x0 = a character, or a KEY_ value for a special key's sequence.
// An Esc with nothing right behind it is the Esc key. x28 = the keyboard.
rl_key:
    frame
    stp x19, x20, [sp, #-16]!
    bl read_key
    and x0, x0, #255
    cbz x28, 9f
    cmp w0, #27
    b.ne 9f
    bl rl_peek
    cmp w0, #'O'
    b.eq rl_key_ss3
    cmp w0, #'['
    b.eq rl_key_csi
    mov x0, #27
9:
    ldp x19, x20, [sp], #16
    unframe
rl_key_ss3:
    bl rl_take
    bl rl_peek
    cbz x0, 8f
    bl rl_take
    cmp w0, #'P'                // F1-F4
    b.lo 1f
    cmp w0, #'S'
    b.hi 8f
    add x0, x0, #(KEY_F1 - 'P')
    b 9b
1:                              // cursor keys in application mode
    mov x20, #0
    b rl_key_letter
8:
    mov x0, #KEY_NONE
    b 9b
rl_key_csi:
    address x19, rl_sequence
    mov x20, #0
1:
    bl rl_take
    cmp x20, #15
    b.hs 8b
    strb w0, [x19, x20]
    add x20, x20, #1
    strb wzr, [x19, x20]
    cmp x20, #1
    b.eq 2f                     // the '[' itself
    cmp w0, #0x40
    b.hs 3f
2:
    bl rl_peek
    cmp w0, #32                 // Enter or ^C is a key of its own
    b.hs 1b
    mov x0, #KEY_REPORT         // it stops short: typed text after all
    b 9b
3:
    // x9 = first number, x20 = second.
    add x19, x19, #1
    mov x9, #0
    mov x20, #0
4:
    ldrb w10, [x19], #1
    sub w11, w10, #'0'
    cmp w11, #9
    b.hi 5f
    mov x12, #10
    madd x9, x9, x12, x11
    b 4b
5:
    cmp w10, #';'
    b.ne 7f
6:
    ldrb w10, [x19], #1
    sub w11, w10, #'0'
    cmp w11, #9
    b.hi 7f
    mov x12, #10
    madd x20, x20, x12, x11
    b 6b
7:
    cmp w0, #'~'
    b.eq rl_key_tilde
    cmp w0, #'R'
    b.ne rl_key_letter
    mov x0, #KEY_REPORT
    b 9b
rl_key_tilde:
    cmp x9, #24
    b.hi 8b
    adr x10, rl_tilde_keys
    ldrb w0, [x10, x9]
    add x0, x0, #KEY_UP
    b 9b
rl_key_letter:                  // x20 = 5: with Ctrl
    cmp w0, #'A'
    b.lo 8b
    cmp w0, #'H'
    b.hi 8b
    adr x10, rl_letter_keys
    sub w0, w0, #'A'
    ldrb w0, [x10, x0]
    add x0, x0, #KEY_UP
    cmp x20, #5
    b.ne 9b
    cmp x0, #KEY_RIGHT
    mov x9, #KEY_WORD_RIGHT
    csel x0, x9, x0, eq
    cmp x0, #KEY_LEFT
    mov x9, #KEY_WORD_LEFT
    csel x0, x9, x0, eq
    b 9b
.balign 4
rl_letter_keys:                 // A-H, as KEY_ - KEY_UP
    .byte 0, 1, 2, 3, 0x23, 5, 0x23, 4
rl_tilde_keys:                  // ESC[0~ to ESC[24~
    .byte 0x23, 4, 6, 7, 5, 8, 9, 4, 5, 0x23, 0x23, 10, 11, 12, 13, 14
    .byte 0x23, 15, 16, 17, 18, 19, 0x23, 20, 21
.balign 4

// Returns x0 = the next key if one comes within 1/RL_KEY_WAIT s, else 0. It
// stays to be read (rl_take).
rl_peek:
    frame
    stp x19, x20, [sp, #-16]!
    mrs x19, cntfrq_el0
    mov x9, #RL_KEY_WAIT
    udiv x19, x19, x9
    isb
    mrs x20, cntvct_el0
1:
    bl poll_key
    cbnz x0, 2f
    yield
    isb
    mrs x9, cntvct_el0
    sub x9, x9, x20
    cmp x9, x19
    b.lo 1b
2:
    ldp x19, x20, [sp], #16
    unframe
rl_take:
    address x9, pending_key
    ldr x0, [x9]
    str xzr, [x9]
    ret

// ---------------------------------------------------------------------------
// History: NUL-terminated commands, the oldest first. A position is an
// offset in hist_text; hist_used is the end.

// x0 = position (not 0). Returns x0 = the entry before it.
hist_before:
    address x9, hist_text
    sub x0, x0, #1              // its NUL
1:
    cbz x0, 2f
    sub x10, x0, #1
    ldrb w11, [x9, x10]
    cbz w11, 2f
    mov x0, x10
    b 1b
2:
    ret
// x0 = position (not the end). Returns x0 = the entry after it.
hist_after:
    address x9, hist_text
1:
    ldrb w10, [x9, x0]
    add x0, x0, #1
    cbnz w10, 1b
    ret
// x0 = position. Returns x0 = its text and x1 = its length ("" at the end).
hist_entry:
    address x9, hist_used
    ldr x9, [x9]
    cmp x0, x9
    b.hs 2f
    address x9, hist_text
    add x0, x9, x0
    mov x1, #0
1:
    ldrb w10, [x0, x1]
    cbz w10, 3f
    add x1, x1, #1
    b 1b
2:
    address x0, rl_empty
    mov x1, #0
3:
    ret
// x1 = length from hist_entry. Returns x0 = the bytes it takes.
hist_entry_size:
    add x0, x1, #1
    ret
// The newest entry, as hist_entry returns it.
hist_last:
    address x0, hist_used
    ldr x0, [x0]
    cbz x0, hist_entry
    frame
    bl hist_before
    bl hist_entry
    unframe
// x0 = index, 0 the oldest. Returns x0 = position, x1 = 1 past the end.
hist_by_index:
    frame
    mov x12, x0
    address x13, hist_used
    ldr x13, [x13]
    mov x0, #0
1:
    cmp x0, x13
    b.hs 2f
    cbz x12, 3f
    sub x12, x12, #1
    bl hist_after
    b 1b
2:
    mov x1, #1
    unframe
3:
    mov x1, #0
    unframe

// x0 = command: added to the history, unless it is empty or the newest
// entry already.
hist_add:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x19, x0
    mov x20, #0
1:
    ldrb w9, [x19, x20]
    add x20, x20, #1            // with the NUL
    cbnz w9, 1b
    cmp x20, #1
    b.eq 9f
    bl hist_last
    mov x9, #0
2:
    ldrb w10, [x0, x9]
    ldrb w11, [x19, x9]
    add x9, x9, #1
    cmp w10, w11
    b.ne 3f
    cbnz w10, 2b
    b 9f
3:
    address x9, hist_limit
    ldr x9, [x9]
    subs x0, x9, x20
    b.lo 9f
    bl hist_shrink
    address x21, hist_used
    ldr x9, [x21]
    address x10, hist_text
    add x10, x10, x9
    add x9, x9, x20
    str x9, [x21]
4:
    ldrb w11, [x19], #1
    strb w11, [x10], #1
    cbnz w11, 4b
9:
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe
// Drops the oldest entries until at most x0 bytes are used.
hist_shrink:
    frame
    mov x12, x0
    address x13, hist_used
    ldr x14, [x13]
    mov x0, #0
1:
    sub x9, x14, x0
    cmp x9, x12
    b.ls 2f
    bl hist_after
    b 1b
2:
    str x9, [x13]
    address x10, hist_text
    add x11, x10, x0
3:
    cbz x9, 4f
    ldrb w12, [x11], #1
    strb w12, [x10], #1
    sub x9, x9, #1
    b 3b
4:
    unframe

// ---------------------------------------------------------------------------
// Macros: NUL-terminated "NAME=text" strings in macro_text, in the order
// they were defined.

// x0 = name, ended by a blank or NUL, or with x1 = 1 also by '=' (at the
// prompt "PATH=A:\" is not the macro PATH). Returns x0 = the macro, 0 if none.
macro_find:
    address x9, macro_text
    address x10, macro_used
    ldr x10, [x10]
    add x10, x9, x10
1:
    cmp x9, x10
    b.hs 8f
    mov x11, #0
2:
    ldrb w12, [x0, x11]
    ldrb w13, [x9, x11]
    add x11, x11, #1
    cmp w12, #'a'
    b.lo 21f
    cmp w12, #'z'
    b.hi 21f
    sub w12, w12, #32
21:
    cmp w13, #'='
    b.eq 3f
    cmp w12, w13
    b.eq 2b
    b 4f
3:
    cbz w12, 7f
    cmp w12, #' '
    b.eq 7f
    cmp w12, #9
    b.eq 7f
    cmp w12, #'='
    b.ne 4f
    cbnz x1, 7f
4:
    ldrb w12, [x9], #1
    cbnz w12, 4b
    b 1b
7:
    mov x0, x9
    ret
8:
    mov x0, #0
    ret

// x0 = a line typed at the prompt: run it, or the commands of the macro it
// names. A blank first keeps a macro from being used, as in DOSKEY.
shell_run_typed:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    mov x1, #0
    bl macro_find
    cbz x0, 3f
    mov x1, x19
    bl macro_expand
    cbnz x0, 4f
    address x19, macro_out
1:                              // each command, up to an empty string
    ldrb w9, [x19]
    cmp w9, #1
    b.eq 5f
    address x0, command_buffer
2:
    ldrb w9, [x19], #1
    strb w9, [x0], #1
    cbnz w9, 2b
    address x0, command_buffer
    bl shell_execute
    address x9, shell_exit_requested
    ldr x9, [x9]
    cbz x9, 1b
    b 5f
3:
    mov x0, x19
    bl shell_execute
    b 5f
4:
    address x0, macro_long_message
    bl puts
5:
    ldp x19, x20, [sp], #16
    unframe

// x0 = macro, x1 = the line that names it. Fills macro_out with its
// commands, NUL-terminated, and a byte 1 after the last. Returns x0 = 1 when
// a command is longer than a line can be.
macro_expand:
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    address x22, macro_out
    add x23, x22, #MACRO_OUT - 2
    mov x24, x22                // start of the current command
1:
    ldrb w9, [x0], #1
    cmp w9, #'='
    b.ne 1b
    mov x19, x0                 // the text
2:                              // the arguments: after the name
    ldrb w9, [x1]
    cbz w9, 4f
    cmp w9, #' '
    b.eq 3f
    cmp w9, #9
    b.eq 3f
    add x1, x1, #1
    b 2b
3:
    add x1, x1, #1
    ldrb w9, [x1]
    cmp w9, #' '
    b.eq 3b
    cmp w9, #9
    b.eq 3b
4:
    mov x20, x1
macro_next:
    ldrb w0, [x19], #1
    cbz w0, macro_end
    cmp w0, #'$'
    b.ne macro_char
    ldrb w9, [x19]
    cbz w9, macro_char          // a '$' at the end is itself
    add x19, x19, #1
    cmp w9, #'$'
    b.eq macro_char
    cmp w9, #'*'
    b.eq macro_all
    sub w10, w9, #'1'
    cmp w10, #8
    b.ls macro_argument
    orr w10, w9, #0x20
    cmp w10, #'t'
    b.eq macro_split
    mov w0, #'>'
    cmp w10, #'g'
    b.eq macro_char
    mov w0, #'<'
    cmp w10, #'l'
    b.eq macro_char
    mov w0, #'|'
    cmp w10, #'b'
    b.eq macro_char
    sub x19, x19, #1            // not a code: both characters are kept
    mov w0, #'$'
macro_char:
    bl macro_emit
    b macro_next
macro_all:
    mov x21, x20
1:
    ldrb w0, [x21], #1
    cbz w0, macro_next
    bl macro_emit
    b 1b
macro_argument:                 // w10 = argument, 0 the first
    mov x21, x20
1:
    ldrb w9, [x21]              // blanks before it
    cbz w9, macro_next
    cmp w9, #' '
    b.eq 11f
    cmp w9, #9
    b.ne 2f
11:
    add x21, x21, #1
    b 1b
2:
    mov w11, #0                 // inside quotes
3:
    ldrb w0, [x21]
    cbz w0, macro_next
    cmp w0, #'"'
    b.ne 4f
    eor w11, w11, #1
4:
    cbnz w11, 5f
    cmp w0, #' '
    b.eq 6f
    cmp w0, #9
    b.eq 6f
5:
    add x21, x21, #1
    cbnz w10, 3b
    bl macro_emit
    b 3b
6:
    cbz w10, macro_next
    sub w10, w10, #1
    b 1b
macro_split:
    cmp x22, x23
    b.hs macro_too_long
    strb wzr, [x22], #1
    mov x24, x22
    b macro_next
macro_end:
    strb wzr, [x22], #1
    mov w9, #1
    strb w9, [x22]
    mov x0, #0
macro_expand_return:
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x29, x30, [sp], #64
    ret
// w0 = character. Leaves macro_expand when there is no room. Keeps x10, x11.
macro_emit:
    cmp x22, x23
    b.hs macro_too_long
    sub x9, x22, x24
    cmp x9, #255
    b.hs macro_too_long
    strb w0, [x22], #1
    ret
macro_too_long:
    mov x0, #1
    b macro_expand_return

// ---------------------------------------------------------------------------
// E7h: x0 = subfunction.
// 0 query: x0 = 1 while typing replaces text (overstrike), x2 = size of the
//   history buffer, x3 = bytes used, x4 = bytes of macros, x5 = most of them.
// 1 mode: x1 = 0 insert, 1 overstrike.
// 2 reset: forgets the history and the macros.
// 3 size: x1 = bytes of history to keep (256-8192); the oldest go first.
// 4 history: x1 = index, 0 the oldest, x2 = 256-byte buffer. x0 = length;
//   error 18 past the end.
// 5 macro: x1 = index, x2 = 256-byte buffer for "NAME=text". x0 = length;
//   error 18 past the end.
// 6 define: x1 = "NAME=text" of at most 255 characters; no text removes the
//   macro. Error 2: no such macro to remove; 8: no room; 87: not a macro.
doskey_services:
    cmp x0, #6
    b.hi doskey_bad_function
    adr x9, doskey_table
    ldrsw x10, [x9, x0, lsl #2]
    add x10, x9, x10
    br x10
.balign 4
doskey_table:
    .word doskey_query - doskey_table
    .word doskey_mode - doskey_table
    .word doskey_reset - doskey_table
    .word doskey_size - doskey_table
    .word doskey_history - doskey_table
    .word doskey_macro - doskey_table
    .word doskey_define - doskey_table
doskey_bad_function:
    mov x0, #1
    mov x1, #1
    ret
doskey_bad_value:
    mov x0, #87
    mov x1, #1
    ret
doskey_no_more:
    mov x0, #18
    mov x1, #1
    ret
doskey_query:
    address x9, rl_overstrike
    ldr x0, [x9]
    address x9, hist_limit
    ldr x2, [x9]
    address x9, hist_used
    ldr x3, [x9]
    address x9, macro_used
    ldr x4, [x9]
    mov x5, #MACRO_MAX
    mov x1, #0
    ret
doskey_mode:
    cmp x1, #1
    b.hi doskey_bad_value
    address x9, rl_overstrike
    str x1, [x9]
    b doskey_ok
doskey_reset:
    address x9, hist_used
    str xzr, [x9]
    address x9, macro_used
    str xzr, [x9]
doskey_ok:
    mov x0, #0
    mov x1, #0
    ret
doskey_size:
    cmp x1, #HIST_MIN
    b.lo doskey_bad_value
    cmp x1, #HIST_MAX
    b.hi doskey_bad_value
    frame
    address x9, hist_limit
    str x1, [x9]
    mov x0, x1
    bl hist_shrink
    mov x0, #0
    mov x1, #0
    unframe
doskey_history:
    address x9, hist_text
    address x10, hist_used
    b doskey_string
doskey_macro:
    address x9, macro_text
    address x10, macro_used
doskey_string:                  // the x1th string of x9, [x10] bytes in all
    ldr x10, [x10]
    add x10, x9, x10
1:
    cmp x9, x10
    b.hs doskey_no_more
    cbz x1, 3f
    sub x1, x1, #1
2:
    ldrb w11, [x9], #1
    cbnz w11, 2b
    b 1b
3:
    mov x0, #0
4:
    ldrb w11, [x9, x0]
    strb w11, [x2, x0]
    cbz w11, 5f
    add x0, x0, #1
    b 4b
5:
    mov x1, #0
    ret
doskey_define:
    stp x29, x30, [sp, #-32]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    mov x19, x1
    // The name: at least one character, no blanks or control characters.
    mov x9, #0
1:
    ldrb w10, [x19, x9]
    cmp w10, #'='
    b.eq 2f
    cmp w10, #' '
    b.ls doskey_define_bad
    add x9, x9, #1
    b 1b
2:
    cbz x9, doskey_define_bad
    add x10, x9, #1
    ldrb w20, [x19, x10]        // 0: remove it
3:
    ldrb w11, [x19, x10]
    cbz w11, 4f
    add x10, x10, #1
    cmp x10, #MACRO_LINE
    b.lo 3b
    b doskey_define_bad
4:
    add x10, x10, #1
    cbnz w20, 41f
    mov x10, #0                 // bytes the new one takes
41:
    mov x20, x10
    mov x0, x19
    mov x1, #1
    bl macro_find
    address x13, macro_used
    ldr x14, [x13]
    mov x15, #0                 // bytes of the old one
    cbz x0, 6f
5:
    ldrb w11, [x0, x15]
    add x15, x15, #1
    cbnz w11, 5b
    b 7f
6:
    cbz x20, doskey_define_none
7:
    sub x9, x14, x15
    add x9, x9, x20
    cmp x9, #MACRO_MAX
    b.hi doskey_define_full
    str x9, [x13]
    address x9, macro_text
    cbz x15, 9f
    add x10, x9, x14            // close the old one's gap
    add x11, x0, x15
8:
    cmp x11, x10
    b.hs 9f
    ldrb w12, [x11], #1
    strb w12, [x0], #1
    b 8b
9:
    cbz x20, 12f
    add x9, x9, x14
    sub x9, x9, x15
    mov w13, #1                 // in the name, stored in upper case
10:
    ldrb w12, [x19], #1
    cmp w12, #'='
    csel w13, wzr, w13, eq
    cbz w13, 11f
    cmp w12, #'a'
    b.lo 11f
    cmp w12, #'z'
    b.hi 11f
    sub w12, w12, #32
11:
    strb w12, [x9], #1
    cbnz w12, 10b
12:
    mov x0, #0
    mov x1, #0
    b doskey_define_return
doskey_define_none:
    mov x0, #2
    b doskey_define_error
doskey_define_full:
    mov x0, #8
    b doskey_define_error
doskey_define_bad:
    mov x0, #87
doskey_define_error:
    mov x1, #1
doskey_define_return:
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #32
    ret

// w0 = a byte the console shows: keeps con_column, the cursor's column (at
// least 80 columns are assumed to follow). Changes x9-x12 only.
con_track:
    address x9, con_escape      // 0 text, 1 after ESC, 2 in ESC[..
    ldr x10, [x9]
    address x11, con_column
    ldr x12, [x11]
    cbnz x10, 3f
    and w10, w0, #255
    cmp w10, #32
    b.lo 1f
    add x12, x12, #1
    str x12, [x11]
    ret
1:
    cmp w10, #13
    b.eq 2f
    cmp w10, #9
    b.eq 10f
    cmp w10, #27
    b.eq 4f
    cmp w10, #8
    b.ne 9f
    cbz x12, 9f
    sub x12, x12, #1
    str x12, [x11]
    ret
2:
    str xzr, [x11]
    ret
10:
    orr x12, x12, #7            // the next tab stop
    add x12, x12, #1
    str x12, [x11]
    ret
4:
    mov x10, #1
    str x10, [x9]
9:
    ret
3:
    cmp x10, #2
    b.eq 5f
    and w10, w0, #255
    cmp w10, #'['
    mov x10, #2
    csel x10, x10, xzr, eq
    str x10, [x9]
    str xzr, [x9, #8]           // the last number
    ret
5:
    and w10, w0, #255
    sub w12, w10, #'0'
    cmp w12, #9
    b.hi 6f
    ldr x10, [x9, #8]
    add x10, x10, x10, lsl #2
    add x10, x12, x10, lsl #1
    and x10, x10, #0xffff
    str x10, [x9, #8]
    ret
6:
    cmp w10, #';'
    b.ne 7f
    str xzr, [x9, #8]
    mov x12, #1                 // a second number follows: a column
    str x12, [x9, #16]
    ret
7:
    cmp w10, #0x40
    b.lo 9b
    str xzr, [x9]
    ldr x12, [x9, #16]          // ESC[row;columnH, or ESC[H
    str xzr, [x9, #16]
    cmp w10, #'J'
    b.eq 2b
    cmp w10, #'H'
    b.eq 8f
    cmp w10, #'f'
    b.ne 9b
8:
    cbz x12, 2b
    ldr x12, [x9, #8]
    cmp x12, #0
    csinc x12, x12, xzr, ne     // 0 means 1
    sub x12, x12, #1
    str x12, [x11]
    ret

.section .rodata
rl_colon: .asciz ": "
rl_number_prompt: .asciz "Line number: "
rl_empty: .byte 0
macro_long_message: .asciz "Macro expands to more than 255 characters\r\n"
.section .data
.balign 8
hist_limit: .quad HIST_MAX
.section .bss
.balign 16
con_column: .skip 8
con_escape: .skip 24            // state, last number, 1 after a ';'
rl_overstrike: .skip 8
hist_used: .skip 8
macro_used: .skip 8
rl_sequence: .skip 16
hist_text: .skip HIST_MAX
macro_text: .skip MACRO_MAX
macro_out: .skip MACRO_OUT
.section .text
