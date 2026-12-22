// SPDX-License-Identifier: MIT
// DOSSHELL: dialogs and menus. Every dialog is drawn over the main screen,
// which is drawn afresh under it each time.
.equ DIALOG_W, 66
.equ FORM_ROWS, 10
.equ FT_TEXT, 0             // a line of text
.equ FT_FIELD, 1            // value: a 260-byte string; aux: longest length
.equ FT_CHECK, 2            // value: a byte 0/1; aux: the letter
.equ FT_RADIO, 3            // value: a byte; aux: letter | choice << 8

.section .text
// x0 = width, x1 = height, x2 = title, x3 = attribute: an empty framed box in
// the middle. Returns x0 = its top row, x1 = its left column.
draw_box:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x0, #ROWS
    sub x0, x0, x20
    lsr x23, x0, #1             // top
    mov x0, #COLS
    sub x0, x0, x19
    lsr x24, x0, #1             // left
    mov x25, #0
1:
    add x0, x23, x25
    mov x1, x24
    mov x2, x19
    mov x3, #' '
    mov x4, x22
    bl scr_fill
    add x25, x25, #1
    cmp x25, x20
    b.lo 1b
    // Sides.
    mov x25, #1
2:
    mov x0, #L_V
    bl line_char
    mov x2, x0
    add x0, x23, x25
    mov x1, x24
    mov x3, x22
    bl scr_put
    mov x0, #L_V
    bl line_char
    mov x2, x0
    add x0, x23, x25
    add x1, x24, x19
    sub x1, x1, #1
    mov x3, x22
    bl scr_put
    add x25, x25, #1
    add x0, x25, #1
    cmp x0, x20
    b.lo 2b
    // Top and bottom.
    mov x0, #L_H
    bl line_char
    mov x25, x0
    mov x0, x23
    add x1, x24, #1
    sub x2, x19, #2
    mov x3, x25
    mov x4, x22
    bl scr_fill
    add x0, x23, x20
    sub x0, x0, #1
    add x1, x24, #1
    sub x2, x19, #2
    mov x3, x25
    mov x4, x22
    bl scr_fill
    mov x0, #L_TL
    mov x1, x23
    mov x2, x24
    bl 8f
    mov x0, #L_TR
    mov x1, x23
    add x2, x24, x19
    sub x2, x2, #1
    bl 8f
    mov x0, #L_BL
    add x1, x23, x20
    sub x1, x1, #1
    mov x2, x24
    bl 8f
    mov x0, #L_BR
    add x1, x23, x20
    sub x1, x1, #1
    add x2, x24, x19
    sub x2, x2, #1
    bl 8f
    // The title, in the top edge.
    mov x0, x21
    bl strlen
    mov x1, #COLS
    sub x1, x1, x0
    lsr x1, x1, #1
    mov x2, x0
    mov x0, x23
    mov x3, x21
    mov x4, x22
    bl scr_text
    mov x0, x23
    mov x1, x24
    leave
8:  // x0 = L_*, x1 = row, x2 = column
    stp x29, x30, [sp, #-32]!
    stp x1, x2, [sp, #16]
    bl line_char
    mov x2, x0
    ldp x0, x1, [sp, #16]
    mov x3, x22
    bl scr_put
    ldp x29, x30, [sp], #32
    ret

// x0 = row, x1 = column, x2 = width, x3 = string, x4 = attribute: a long
// string shows its end, where the file name is.
scr_tail:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x0, x3
    bl strlen
    subs x0, x0, x21
    b.ls 1f
    add x22, x22, x0
1:
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    mov x4, x23
    bl scr_text
    leave

// x0 = title, x1 = first line, x2 = second line (or 0), x3 = 0 a notice,
// 1 Enter or Esc, 2 yes, no or Esc; bit 8: an error. Returns x0 = 1 yes,
// 0 no, 2 Esc in a yes/no question.
message_box:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    and x22, x3, #255
    mov x23, #A_DIALOG
    mov x24, #A_ERROR
    tst x3, #256
    csel x23, x24, x23, ne
1:
    bl render
    mov x0, #DIALOG_W
    mov x1, #7
    mov x2, x19
    mov x3, x23
    bl draw_box
    mov x24, x0
    mov x25, x1
    add x0, x24, #2
    add x1, x25, #3
    mov x2, #DIALOG_W - 6
    mov x3, x20
    mov x4, x23
    bl scr_tail
    cbz x21, 2f
    add x0, x24, #3
    add x1, x25, #3
    mov x2, #DIALOG_W - 6
    mov x3, x21
    mov x4, x23
    bl scr_tail
2:
    cstr x3, "Press Enter to continue"
    cmp x22, #1
    b.lo 3f
    cstr x3, "Enter = Yes   Esc = Cancel"
    b.eq 3f
    cstr x3, "Y = Yes   N = No   Esc = Cancel"
3:
    add x0, x24, #5
    add x1, x25, #3
    mov x2, #DIALOG_W - 6
    mov x4, x23
    bl scr_text
    add x0, x24, #5
    add x1, x25, #2
    bl cursor_set
    bl present
    bl getkey
    cmp x0, #K_ENTER
    b.eq 5f
    cmp x0, #K_ESC
    b.eq 6f
    cbz x22, 1b
    cmp x0, #256
    b.hs 1b
    bl toupper
    cmp w0, #'Y'
    b.eq 5f
    cmp w0, #'N'
    b.ne 1b
    mov x0, #0
    leave
5:
    mov x0, #1
    leave
6:
    mov x0, #0
    mov x1, #2
    cmp x22, #2
    csel x0, x1, x0, eq
    leave

// x0 = DOS error code, x1 = what it happened to.
show_error:
    enter
    mov x19, x1
    and x20, x0, #0xffff
    address x0, error_path
    mov x2, #0
1:
    ldrb w3, [x19, x2]
    strb w3, [x0, x2]
    cbz w3, 2f
    add x2, x2, #1
    cmp x2, #PATH_MAX
    b.lo 1b
    strb wzr, [x0, x2]
2:
    address x1, error_table
3:
    ldrb w2, [x1], #1
    cbz w2, 5f
    cmp x2, x20
    b.eq 6f
4:
    ldrb w2, [x1], #1
    cbnz w2, 4b
    b 3b
5:
    address x1, number_text
    address x0, number_text
    cstr x1, "DOS error "
    bl append
    mov x1, x20
    bl append_number
    address x1, number_text
6:
    mov x2, x1
    address x1, error_path
    cstr x0, "Error"
    mov x3, #256
    bl message_box
    leave

// x0 = text: a plain notice about something that is not a DOS error.
show_notice:
    frame
    mov x1, x0
    cstr x0, "Error"
    mov x2, #0
    mov x3, #256
    bl message_box
    unframe

// x0 = title, x1 = lines separated by '\n'. Enter or Esc closes.
info_box:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, #1                 // lines
    mov x0, x1
1:
    ldrb w2, [x0], #1
    cbz w2, 2f
    cmp w2, #10
    cinc x21, x21, eq
    b 1b
2:
    cmp x21, #19
    mov x0, #19
    csel x21, x0, x21, hi
3:
    bl render
    mov x0, #DIALOG_W
    add x1, x21, #4
    mov x2, x19
    mov x3, #A_DIALOG
    bl draw_box
    mov x22, x0                 // row
    mov x23, x1
    mov x24, x20                // text
    mov x25, #0                 // line
4:
    cmp x25, x21
    b.hs 7f
    address x0, line_buffer
    mov x1, #0
5:
    ldrb w2, [x24]
    cbz w2, 6f
    add x24, x24, #1
    cmp w2, #10
    b.eq 6f
    cmp x1, #DIALOG_W - 4
    b.hs 5b
    strb w2, [x0, x1]
    add x1, x1, #1
    b 5b
6:
    strb wzr, [x0, x1]
    add x0, x22, x25
    add x0, x0, #1
    add x1, x23, #2
    mov x2, #DIALOG_W - 4
    address x3, line_buffer
    mov x4, #A_DIALOG
    bl scr_text
    add x25, x25, #1
    b 4b
7:
    add x0, x22, x21
    add x0, x0, #2
    add x1, x23, #2
    mov x2, #DIALOG_W - 4
    cstr x3, "Press Enter or Esc"
    mov x4, #A_DIALOG
    bl scr_text
    add x0, x22, x21
    add x0, x0, #2
    add x1, x23, #1
    bl cursor_set
    bl present
    bl getkey
    cmp x0, #K_ENTER
    b.eq 8f
    cmp x0, #K_ESC
    b.ne 3b
8:
    leave

// ---------------------------------------------------------------------------
// A form: rows of text, fields, check boxes and radio buttons.
// x0 = title.
form_begin:
    stg x0, form_title
    stg xzr, form_count
    ret

// x0 = FT_*, x1 = label, x2 = value, x3 = aux.
form_add:
    ldg x4, form_count
    cmp x4, #FORM_ROWS
    b.hs 1f
    address x5, form_type
    str x0, [x5, x4, lsl #3]
    address x5, form_label
    str x1, [x5, x4, lsl #3]
    address x5, form_value
    str x2, [x5, x4, lsl #3]
    address x5, form_aux
    str x3, [x5, x4, lsl #3]
    add x4, x4, #1
    stg x4, form_count
1:
    ret

// x0 = row. Returns x0 = type, x1 = label, x2 = value, x3 = aux.
form_row:
    mov x4, x0
    address x5, form_type
    ldr x0, [x5, x4, lsl #3]
    address x5, form_label
    ldr x1, [x5, x4, lsl #3]
    address x5, form_value
    ldr x2, [x5, x4, lsl #3]
    address x5, form_aux
    ldr x3, [x5, x4, lsl #3]
    ret

// x0 = step (1 or -1), x1 = the current row. Returns x0 = the next row that
// takes keys (the same one if there is none).
form_move:
    enter
    mov x20, x0
    mov x19, x1
    ldg x21, form_count
    mov x22, x21
1:
    cbz x22, 2f
    sub x22, x22, #1
    add x19, x19, x20
    cmp x19, x21
    csel x19, xzr, x19, ge
    sub x0, x21, #1
    cmp x19, #0
    csel x19, x0, x19, lt
    mov x0, x19
    bl form_row
    cbz x0, 1b
    cmp x0, #FT_FIELD
    b.ne 2f
    mov x0, x2                  // a field is entered at its end
    bl strlen
    stg x0, field_at
2:
    mov x0, x19
    leave

// Returns x0 = 1 accepted (Enter), 0 cancelled (Esc).
form_run:
    enter
    mov x0, #1
    mov x1, #-1
    bl form_move
    cmp x0, #0
    csel x19, xzr, x0, lt
1:
    bl form_draw                // x19 = current row
    bl present
    bl getkey
    mov x20, x0
    cmp x20, #K_ENTER
    b.eq 80f
    cmp x20, #K_ESC
    b.eq 81f
    mov x0, #1
    cmp x20, #K_DOWN
    b.eq 2f
    cmp x20, #K_TAB
    b.eq 2f
    mov x0, #-1
    cmp x20, #K_UP
    b.eq 2f
    cmp x20, #K_BTAB
    b.ne 3f
2:
    mov x1, x19
    bl form_move
    mov x19, x0
    b 1b
3:
    mov x0, x19
    bl form_row
    mov x21, x0                 // type
    mov x22, x2                 // value
    mov x23, x3                 // aux
    cmp x21, #FT_FIELD
    b.eq 20f
    // Not a field: the letters of check boxes and radio buttons work.
    cmp x20, #' '
    b.eq 5f
    cmp x21, #FT_RADIO
    b.ne 4f
    cmp x20, #K_LEFT
    b.eq 41f
    cmp x20, #K_RIGHT
    b.ne 4f
    mov x0, #1
    b 2b
41:
    mov x0, #-1
    b 2b
4:
    cmp x20, #256
    b.hs 1b
    mov x0, x20
    bl toupper
    mov x20, x0
    mov x24, #0
42:
    ldg x0, form_count
    cmp x24, x0
    b.hs 1b
    mov x0, x24
    bl form_row
    cmp x0, #FT_CHECK
    b.lo 43f
    mov x25, x0
    and x0, x3, #255
    bl toupper
    cmp x0, x20
    b.ne 43f
    mov x0, x24                 // that row, and its box
    bl form_row
    mov x19, x24
    mov x21, x0
    mov x22, x2
    mov x23, x3
    b 5f
43:
    add x24, x24, #1
    b 42b
5:
    cmp x21, #FT_CHECK
    b.ne 6f
    ldrb w0, [x22]
    eor w0, w0, #1
    strb w0, [x22]
    b 1b
6:
    lsr x0, x23, #8
    strb w0, [x22]
    b 1b
20:                             // typing into a field
    mov x0, x22
    bl strlen
    mov x24, x0                 // length
    ldg x25, field_at
    cmp x25, x24
    csel x25, x24, x25, hi
    cmp x20, #K_LEFT
    b.ne 21f
    cbz x25, 29f
    sub x25, x25, #1
    b 29f
21:
    cmp x20, #K_RIGHT
    b.ne 22f
    cmp x25, x24
    cinc x25, x25, lo
    b 29f
22:
    cmp x20, #K_HOME
    csel x25, xzr, x25, eq
    b.eq 29f
    cmp x20, #K_END
    csel x25, x24, x25, eq
    b.eq 29f
    cmp x20, #8
    b.ne 23f
    cbz x25, 29f
    sub x25, x25, #1
    b 24f
23:
    cmp x20, #K_DEL
    b.ne 26f
    cmp x25, x24
    b.hs 29f
24:
    add x0, x22, x25            // close up over the character
    add x1, x0, #1
    sub x2, x24, x25
    bl move_memory
    b 29f
26:
    cmp x20, #32
    b.lo 29f
    cmp x20, #256
    b.hs 29f
    cmp x24, x23
    b.hs 29f
    add x0, x22, x25
    add x0, x0, #1
    add x1, x22, x25
    sub x2, x24, x25
    add x2, x2, #1
    bl move_memory
    strb w20, [x22, x25]
    add x25, x25, #1
29:
    stg x25, field_at
    b 1b
80:
    mov x0, #1
    leave
81:
    mov x0, #0
    leave

// x19 = the current row.
form_draw:
    enter
    bl render
    ldg x20, form_count
    mov x0, #DIALOG_W
    add x1, x20, #5
    ldg x2, form_title
    mov x3, #A_DIALOG
    bl draw_box
    add x21, x0, #2             // first row
    add x22, x1, #3             // left
    mov x23, #0
1:
    cmp x23, x20
    b.hs 9f
    mov x0, x23
    bl form_row
    mov x24, x0                 // type
    mov x25, x1                 // label
    mov x26, x2                 // value
    mov x27, x3                 // aux
    cmp x24, #FT_TEXT
    b.ne 2f
    add x0, x21, x23
    mov x1, x22
    mov x2, #DIALOG_W - 6
    mov x3, x25
    mov x4, #A_DIALOG
    bl scr_tail
    b 8f
2:
    cmp x24, #FT_FIELD
    b.ne 4f
    add x0, x21, x23
    mov x1, x22
    mov x2, #24
    mov x3, x25
    mov x4, #A_DIALOG
    bl scr_text
    add x28, x22, x0
    add x28, x28, #1            // field column
    add x24, x22, #DIALOG_W - 6
    sub x24, x24, x28           // field width
    mov x0, x26
    bl strlen
    mov x25, #0                 // first character shown
    cmp x23, x19
    b.ne 3f
    ldg x1, field_at
    cmp x1, x0
    csel x1, x0, x1, hi
    stg x1, field_at
    sub x2, x1, x24
    add x2, x2, #1
    cmp x2, #0
    csel x25, x2, xzr, gt
    add x0, x21, x23
    add x1, x28, x1
    sub x1, x1, x25
    bl cursor_set
3:
    add x0, x21, x23
    mov x1, x28
    mov x2, x24
    add x3, x26, x25
    mov x4, #A_FIELD
    bl scr_padded
    b 8f
4:
    // "[x] label" or "(*) label"
    address x0, line_buffer
    ldrb w1, [x26]
    cmp x24, #FT_RADIO
    b.eq 5f
    cstr x2, "[ ] "
    cbz w1, 6f
    cstr x2, "[X] "
    b 6f
5:
    cstr x2, "( ) "
    lsr x3, x27, #8
    cmp w1, w3
    b.ne 6f
    cstr x2, "(*) "
6:
    mov x1, x2
    bl append
    mov x1, x25
    bl append
    add x0, x21, x23
    add x1, x22, #2
    mov x2, #DIALOG_W - 8
    address x3, line_buffer
    mov x4, #A_DIALOG
    bl scr_text
    cmp x23, x19
    b.ne 8f
    add x0, x21, x23
    add x1, x22, #3
    bl cursor_set
    add x0, x21, x23
    mov x1, x22
    mov x2, #'>'
    mov x3, #A_DIALOG
    bl scr_put
8:
    add x23, x23, #1
    b 1b
9:
    add x0, x21, x20
    add x0, x0, #1
    mov x1, x22
    mov x2, #DIALOG_W - 6
    cstr x3, "Enter = OK   Esc = Cancel"
    mov x4, #A_DIALOG
    bl scr_text
    leave

// x0 = title, x1 = a line of information (or 0), x2 = the field's label,
// x3 = the field (260 bytes, its current text), x4 = longest length.
// Returns x0 = 1 accepted.
input_box:
    enter
    mov x19, x1
    mov x20, x2
    mov x21, x3
    mov x22, x4
    bl form_begin
    cbz x19, 1f
    mov x0, #FT_TEXT
    mov x1, x19
    bl form_add
1:
    mov x0, #FT_FIELD
    mov x1, x20
    mov x2, x21
    mov x3, x22
    bl form_add
    bl form_run
    leave

// ---------------------------------------------------------------------------
// Menus. The bar holds File (for files or for programs), Options, View,
// Tree (not for programs) and Help.
.equ MENU_FILE, 0
.equ MENU_PROGRAMS, 5

// x0 = position on the bar. Returns x0 = the menu there, or -1.
menu_at:
    ldg x1, focus
    address x2, bar_files
    cmp x1, #F_PROGS
    b.ne 1f
    address x2, bar_progs
1:
    cmp x0, #5
    b.hs 2f
    ldrsb x0, [x2, x0]
    ret
2:
    mov x0, #-1
    ret

// x0 = menu. Returns x0 = its data: title, then (command, letter, label)...
menu_data:
    address x1, menu_table
    ldrsw x2, [x1, x0, lsl #2]
    add x0, x1, x2
    ret

// x0 = string. Returns x0 = the byte after its NUL.
past_string:
    ldrb w1, [x0], #1
    cbnz w1, past_string
    ret

menu_bar_draw:
    enter
    mov x0, #1
    mov x1, #0
    mov x2, #COLS
    mov x3, #' '
    mov x4, #A_TITLE
    bl scr_fill
    mov x19, #0                 // position
    mov x20, #2                 // column
1:
    mov x0, x19
    bl menu_at
    tbnz x0, #63, 9f
    bl menu_data
    mov x21, x0
    bl strlen
    mov x22, x0
    mov x23, #A_TITLE
    ldg x1, menu_state
    cbz x1, 2f
    ldg x1, menu_position
    cmp x1, x19
    b.ne 2f
    mov x23, #A_SEL
    mov x0, #1
    mov x1, x20
    bl cursor_set
2:
    mov x0, #1
    mov x1, x20
    mov x2, x22
    mov x3, x21
    mov x4, x23
    bl scr_text
    add x20, x20, x22
    add x20, x20, #2
    add x19, x19, #1
    b 1b
9:
    leave

// The open menu. x0 = its data, x1 = column, x2 = chosen item.
menu_drop_draw:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    bl past_string
    mov x22, x0                 // items
    mov x23, #0                 // count
1:
    ldrb w1, [x0]
    cbz w1, 2f
    add x0, x0, #2
    bl past_string
    add x23, x23, #1
    b 1b
2:
    mov x24, #0
3:
    cmp x24, x23
    b.hs 9f
    mov x25, #A_DIALOG
    mov x0, #A_SEL
    cmp x24, x21
    csel x25, x0, x25, eq
    b.ne 4f
    add x0, x24, #2
    add x1, x20, #1
    bl cursor_set
4:
    add x0, x24, #2
    mov x1, x20
    mov x2, #30
    mov x3, #' '
    mov x4, x25
    bl scr_fill
    add x0, x24, #2
    add x1, x20, #1
    mov x2, #28
    add x3, x22, #2
    mov x4, x25
    bl scr_text
    add x0, x22, #2
    bl past_string
    mov x22, x0
    add x24, x24, #1
    b 3b
9:
    leave

// F10. Returns x0 = the command chosen, 0 for none.
menu_run:
    enter
    seti menu_state, 1
    stg xzr, menu_position
    mov x19, #0                 // chosen item
1:
    bl render
    ldg x0, menu_position
    bl menu_at
    bl menu_data
    mov x20, x0                 // this menu
    bl past_string
    mov x21, x0                 // its items
    mov x22, #0                 // how many
2:
    ldrb w1, [x0]
    cbz w1, 3f
    add x0, x0, #2
    bl past_string
    add x22, x22, #1
    b 2b
3:
    ldg x1, menu_state
    cmp x1, #2
    b.ne 5f
    // Its column: that of its name on the bar.
    mov x23, #2
    mov x24, #0
4:
    ldg x0, menu_position
    cmp x24, x0
    b.hs 41f
    mov x0, x24
    bl menu_at
    bl menu_data
    bl strlen
    add x23, x23, x0
    add x23, x23, #2
    add x24, x24, #1
    b 4b
41:
    mov x0, x20
    mov x1, x23
    mov x2, x19
    bl menu_drop_draw
5:
    bl present
    bl getkey
    mov x23, x0
    ldg x24, menu_state
    cmp x23, #K_ESC
    b.ne 6f
    cmp x24, #2
    b.ne 90f
    seti menu_state, 1
    b 1b
6:
    cmp x23, #K_F10
    b.eq 90f
    cmp x23, #K_LEFT
    b.eq 7f
    cmp x23, #K_RIGHT
    b.ne 8f
    ldg x0, menu_position
    add x0, x0, #1
    mov x24, x0
    bl menu_at
    tbz x0, #63, 61f
    mov x24, #0
61:
    stg x24, menu_position
    mov x19, #0
    b 1b
7:
    ldg x24, menu_position
    cbnz x24, 71f
    mov x24, #5                 // round to the last
72:
    sub x24, x24, #1
    mov x0, x24
    bl menu_at
    tbnz x0, #63, 72b
    b 61b
71:
    sub x24, x24, #1
    b 61b
8:
    cmp x24, #2
    b.eq 10f
    // On the bar: Enter, Down or a menu's first letter opens.
    cmp x23, #K_ENTER
    b.eq 9f
    cmp x23, #K_DOWN
    b.eq 9f
    cmp x23, #256
    b.hs 1b
    mov x0, x23
    bl toupper
    mov x23, x0
    mov x24, #0
81:
    mov x0, x24
    bl menu_at
    tbnz x0, #63, 1b
    bl menu_data
    ldrb w0, [x0]
    bl toupper
    cmp x0, x23
    b.eq 82f
    add x24, x24, #1
    b 81b
82:
    stg x24, menu_position
9:
    seti menu_state, 2
    mov x19, #0
    b 1b
10:
    cmp x23, #K_UP
    b.ne 11f
    cbnz x19, 101f
    mov x19, x22
101:
    sub x19, x19, #1
    b 1b
11:
    cmp x23, #K_DOWN
    b.ne 12f
    add x19, x19, #1
    cmp x19, x22
    csel x19, xzr, x19, hs
    b 1b
12:
    // Find the item: the chosen one for Enter, else by its letter.
    cmp x23, #K_ENTER
    b.eq 13f
    cmp x23, #256
    b.hs 1b
    mov x0, x23
    bl toupper
    mov x23, x0
13:
    mov x24, #0
    mov x25, x21
14:
    cmp x24, x22
    b.hs 1b
    cmp x23, #K_ENTER
    b.ne 15f
    cmp x24, x19
    b.eq 16f
    b 17f
15:
    ldrb w0, [x25, #1]
    bl toupper
    cmp x0, x23
    b.eq 16f
17:
    add x0, x25, #2
    bl past_string
    mov x25, x0
    add x24, x24, #1
    b 14b
16:
    ldrb w19, [x25]
    stg xzr, menu_state
    mov x0, x19
    leave
90:
    stg xzr, menu_state
    mov x0, #0
    leave

// ---------------------------------------------------------------------------
cmd_help_keys:
    frame
    cstr x0, "Help - Keys"
    address x1, help_text
    bl info_box
    unframe
cmd_about:
    frame
    cstr x0, "Help - About"
    address x1, about_text
    bl info_box
    unframe

.section .rodata
bar_files: .byte 0, 1, 2, 3, 4
bar_progs: .byte 5, 1, 2, 4, -1
.balign 4
menu_table:
    .word menu_file - menu_table
    .word menu_options - menu_table
    .word menu_view - menu_table
    .word menu_tree - menu_table
    .word menu_help - menu_table
    .word menu_programs - menu_table
.macro item command, letter, label
    .byte \command
    .ascii "\letter"
    .asciz "\label"
.endm
menu_file:
    .asciz "File"
    item CMD_OPEN, "o", "Open              Enter"
    item CMD_RUN, "r", "Run..."
    item CMD_PRINT, "p", "Print"
    item CMD_VIEW, "v", "View File Contents   F9"
    item CMD_MOVE, "m", "Move...              F7"
    item CMD_COPY, "c", "Copy...              F8"
    item CMD_DELETE, "d", "Delete...           Del"
    item CMD_RENAME, "n", "Rename..."
    item CMD_ATTRIB, "g", "Change Attributes..."
    item CMD_MKDIR, "e", "Create Directory..."
    item CMD_SELALL, "s", "Select All"
    item CMD_DESEL, "l", "Deselect All"
    item CMD_EXIT, "x", "Exit                 F3"
    .byte 0
menu_options:
    .asciz "Options"
    item CMD_CONFIRM, "c", "Confirmation..."
    item CMD_DISPLAY, "f", "File Display Options..."
    item CMD_INFO, "i", "Show Information..."
    .byte 0
menu_view:
    .asciz "View"
    item CMD_VSINGLE, "s", "Single File List"
    item CMD_VBOTH, "f", "Program/File Lists"
    item CMD_VPROGS, "l", "Program List"
    item CMD_REFRESH, "r", "Refresh              F5"
    .byte 0
menu_tree:
    .asciz "Tree"
    item CMD_EXPAND, "x", "Expand One Level      +"
    item CMD_BRANCH, "b", "Expand Branch         *"
    item CMD_COLLAPSE, "c", "Collapse Branch       -"
    .byte 0
menu_help:
    .asciz "Help"
    item CMD_KEYS, "k", "Keys...              F1"
    item CMD_ABOUT, "a", "About..."
    .byte 0
menu_programs:
    .asciz "File"
    item CMD_PNEW, "n", "New..."
    item CMD_POPEN, "o", "Open              Enter"
    item CMD_PDELETE, "d", "Delete...           Del"
    item CMD_PPROPS, "p", "Properties..."
    item CMD_RUN, "r", "Run..."
    item CMD_EXIT, "x", "Exit                 F3"
    .byte 0
help_text:
    .ascii "Keys\n"
    .ascii "Tab, Shift+Tab   next or previous area\n"
    .ascii "Arrows, PgUp, PgDn, Home, End   move; a letter jumps\n"
    .ascii "Enter            open the file, program or drive\n"
    .ascii "Space            select or deselect a file\n"
    .ascii "+  *  -          expand, expand the branch, collapse\n"
    .ascii "F1 help   F3 exit   F5 refresh   F10 menus\n"
    .ascii "F7 move   F8 copy   Del delete   F9 view file\n"
    .asciz "Shift+F9         command prompt"
about_text:
    .ascii "ARM DOS Shell\n"
    .ascii "A file manager and program launcher for ARM DOS.\n"
    .asciz "Original work, MIT licence."

buffer line_buffer, 600
buffer error_path, PATHBUF
buffer number_text, 40
buffer form_type, FORM_ROWS * 8
buffer form_label, FORM_ROWS * 8
buffer form_value, FORM_ROWS * 8
buffer form_aux, FORM_ROWS * 8
var form_title
var form_count
var field_at
var menu_state
var menu_position
.section .rodata
error_table:
    .byte 1
    .asciz "Invalid function"
    .byte 2
    .asciz "File not found"
    .byte 3
    .asciz "Path not found"
    .byte 4
    .asciz "Too many open files"
    .byte 5
    .asciz "Access denied"
    .byte 6
    .asciz "Invalid handle"
    .byte 8
    .asciz "Insufficient memory"
    .byte 11
    .asciz "Invalid format"
    .byte 13
    .asciz "Invalid data"
    .byte 15
    .asciz "Invalid drive specification"
    .byte 16
    .asciz "Attempt to remove the current directory"
    .byte 17
    .asciz "Not same device"
    .byte 18
    .asciz "No more files"
    .byte 19
    .asciz "Write protect error"
    .byte 21
    .asciz "Drive not ready"
    .byte 23
    .asciz "Data error"
    .byte 25
    .asciz "Seek error"
    .byte 27
    .asciz "Sector not found"
    .byte 29
    .asciz "Write fault"
    .byte 30
    .asciz "Read fault"
    .byte 31
    .asciz "General failure"
    .byte 32
    .asciz "Sharing violation"
    .byte 33
    .asciz "Lock violation"
    .byte 34
    .asciz "Invalid disk change"
    .byte 39
    .asciz "Insufficient disk space"
    .byte 80
    .asciz "File exists"
    .byte 82
    .asciz "Cannot make directory entry"
    .byte 87
    .asciz "Invalid parameter (the command line is too long)"
    .byte 0
.section .text
