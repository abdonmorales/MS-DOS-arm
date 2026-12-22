// SPDX-License-Identifier: MIT
// DOSSHELL: the screen. Two 80x25 arrays of characters and attributes, what
// is wanted and what the terminal shows; present() sends only what differs.
// Only ESC[2J, ESC[row;colH and ESC[..m are used.
.equ COLS, 80
.equ ROWS, 25
.equ CELLS, COLS * ROWS
.equ OUT_SIZE, 4096

.equ A_TEXT, 0
.equ A_SEL, 1
.equ A_TITLE, 2             // an inactive title, the status line
.equ A_DIALOG, 3
.equ A_ERROR, 4
.equ A_FIELD, 5

// Line drawing: horizontal, vertical, the four corners, tees.
.equ L_H, 0
.equ L_V, 1
.equ L_TL, 2
.equ L_TR, 3
.equ L_BL, 4
.equ L_BR, 5

.section .text
// x0 = row, x1 = column, x2 = character, x3 = attribute. Off screen: nothing.
scr_put:
    cmp x0, #ROWS
    b.hs 1f
    cmp x1, #COLS
    b.hs 1f
    mov x4, #COLS
    madd x4, x0, x4, x1
    adrp x5, want_ch
    add x5, x5, :lo12:want_ch
    strb w2, [x5, x4]
    adrp x5, want_at
    add x5, x5, :lo12:want_at
    strb w3, [x5, x4]
1:
    ret

// x0 = row, x1 = column, x2 = width, x3 = character, x4 = attribute.
scr_fill:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
1:
    cbz x21, 2f
    mov x0, x19
    mov x1, x20
    mov x2, x22
    mov x3, x23
    bl scr_put
    add x20, x20, #1
    sub x21, x21, #1
    b 1b
2:
    leave

// x0 = row, x1 = column, x2 = width, x3 = string, x4 = attribute. Writes at
// most width characters; anything unprintable shows as '?'. Returns x0 =
// the cells written.
scr_text:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    mov x24, #0
1:
    cmp x24, x21
    b.hs 3f
    ldrb w2, [x22, x24]
    cbz w2, 3f
    sub w3, w2, #32
    cmp w3, #94                 // 20h..7Eh
    b.ls 2f
    mov w2, #'?'
2:
    mov x0, x19
    add x1, x20, x24
    mov x3, x23
    bl scr_put
    add x24, x24, #1
    b 1b
3:
    mov x0, x24
    leave

// As scr_text, padded with blanks to the width.
scr_padded:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x4
    bl scr_text
    mov x23, x0
    mov x0, x19
    add x1, x20, x23
    sub x2, x21, x23
    mov x3, #' '
    mov x4, x22
    bl scr_fill
    leave

// A name in a column: cut names end in '>'. Arguments as scr_padded.
scr_name:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x23, x4
    bl scr_padded
    mov x0, x22
    bl strlen
    cmp x0, x21
    b.ls 1f
    mov x0, x19
    add x1, x20, x21
    sub x1, x1, #1
    mov x2, #'>'
    mov x3, x23
    bl scr_put
1:
    leave

// x0 = L_*. Returns x0 = the character for this terminal.
line_char:
    address x1, line_table
    ldg x2, line_chars
    cbz x2, 1f
    add x1, x1, #6
1:
    ldrb w0, [x1, x0]
    ret

scr_clear:
    adrp x0, want_ch
    add x0, x0, :lo12:want_ch
    adrp x1, want_at
    add x1, x1, :lo12:want_at
    mov x2, #0
    mov w3, #' '
1:
    strb w3, [x0, x2]
    strb wzr, [x1, x2]
    add x2, x2, #1
    cmp x2, #CELLS
    b.lo 1b
    ret

// ---------------------------------------------------------------------------
// Output buffer.
out_flush:
    frame
    ldg x2, out_len
    cbz x2, 1f
    address x1, out_buffer
    mov x0, #1
    dos 0x40
1:
    stg xzr, out_len
    unframe

// x0 = byte.
out_byte:
    ldg x1, out_len
    cmp x1, #OUT_SIZE
    b.hs 1f
    address x2, out_buffer
    strb w0, [x2, x1]
    add x1, x1, #1
    stg x1, out_len
    ret
1:
    frame
    str x0, [sp, #-16]!
    bl out_flush
    ldr x0, [sp], #16
    bl out_byte
    unframe

// x0 = string.
out_string:
    enter
    mov x19, x0
1:
    ldrb w0, [x19], #1
    cbz w0, 2f
    bl out_byte
    b 1b
2:
    leave

// x0 = a number below 100.
out_number:
    enter
    mov x19, x0
    mov x1, #10
    udiv x20, x19, x1
    msub x21, x20, x1, x19
    cbz x20, 1f
    add x0, x20, #'0'
    bl out_byte
1:
    add x0, x21, #'0'
    bl out_byte
    leave

// x0 = cell index: move the terminal's cursor there.
out_goto:
    enter
    mov x1, #COLS
    udiv x19, x0, x1
    msub x20, x19, x1, x0
    mov x0, #27
    bl out_byte
    mov x0, #'['
    bl out_byte
    add x0, x19, #1
    bl out_number
    mov x0, #';'
    bl out_byte
    add x0, x20, #1
    bl out_number
    mov x0, #'H'
    bl out_byte
    leave

// x0 = attribute.
out_attribute:
    frame
    address x1, attribute_table
    ldrsw x2, [x1, x0, lsl #2]
    add x0, x1, x2
    bl out_string
    unframe

// Brings the terminal up to date and leaves the cursor at cursor_at.
present:
    enter
    seti in_present, 1
    ldg x0, screen_dirty
    cbz x0, 2f
    stg xzr, screen_dirty
    cstr x0, "\033[0m\033[2J"
    bl out_string
    address x0, have_ch         // nothing on the terminal is known
    mov x1, #0
1:
    strb wzr, [x0, x1]
    add x1, x1, #1
    cmp x1, #CELLS
    b.lo 1b
2:
    mov x19, #0                 // cell
    mov x20, #-1                // where the terminal's cursor is
    mov x21, #-1                // its attribute
3:
    address x0, want_ch
    ldrb w22, [x0, x19]
    address x0, want_at
    ldrb w23, [x0, x19]
    address x0, have_ch
    ldrb w1, [x0, x19]
    address x0, have_at
    ldrb w2, [x0, x19]
    cmp w1, w22
    b.ne 4f
    cmp w2, w23
    b.eq 6f
4:
    cmp x19, x20
    b.eq 5f
    mov x0, x19
    bl out_goto
5:
    cmp x23, x21
    b.eq 51f
    mov x21, x23
    mov x0, x23
    bl out_attribute
51:
    mov x0, x22
    bl out_byte
    address x0, have_ch
    strb w22, [x0, x19]
    address x0, have_at
    strb w23, [x0, x19]
    add x20, x19, #1
    mov x1, #COLS
    udiv x2, x20, x1
    msub x2, x2, x1, x20
    cbnz x2, 6f
    mov x20, #-1                // after column 80 it is not certain
6:
    add x19, x19, #1
    cmp x19, #CELLS - 1         // never row 25, column 80: it would scroll
    b.lo 3b
    ldg x0, cursor_at
    cmp x0, #CELLS - 1
    mov x1, #CELLS - COLS
    csel x0, x0, x1, lo
    bl out_goto
    bl out_flush
    stg xzr, in_present
    leave

// x0 = row, x1 = column.
cursor_set:
    mov x2, #COLS
    madd x0, x0, x2, x1
    stg x0, cursor_at
    ret

// Normal colours and a clear screen, for another program or for leaving.
screen_reset:
    frame
    cstr x0, "\033[0m\033[2J\033[1;1H"
    bl puts
    seti screen_dirty, 1
    unframe

// ---------------------------------------------------------------------------
// Text formatting.
// x0 = destination, x1 = source: returns x0 = the destination's NUL.
append:
    ldrb w2, [x1], #1
    strb w2, [x0]
    cbz w2, 1f
    add x0, x0, #1
    b append
1:
    ret

// x0 = destination, x1 = value. Returns x0 = the NUL.
append_number:
    enter
    mov x19, x0
    mov x0, x1
    address x1, number_buffer
    bl utoa
    mov x1, x0
    mov x0, x19
    bl append
    leave

// The same with thousands separators.
append_commas:
    enter
    mov x19, x0
    mov x0, x1
    address x1, number_buffer
    bl utoa
    mov x20, x0
    bl strlen
    mov x21, x0                 // digits left
1:
    ldrb w1, [x20], #1
    cbz w1, 3f
    strb w1, [x19], #1
    subs x21, x21, #1
    b.eq 1b
    mov x2, #3
    udiv x3, x21, x2
    msub x3, x3, x2, x21
    cbnz x3, 1b
    mov w1, #','
    strb w1, [x19], #1
    b 1b
3:
    strb wzr, [x19]
    mov x0, x19
    leave

// x0 = destination, x1 = two digits' value.
append_two:
    mov x2, #100
    udiv x3, x1, x2
    msub x1, x3, x2, x1
    mov x2, #10
    udiv x3, x1, x2
    msub x1, x3, x2, x1
    add w3, w3, #'0'
    add w1, w1, #'0'
    strb w3, [x0], #1
    strb w1, [x0], #1
    strb wzr, [x0]
    ret

.section .rodata
line_table:
    .ascii "-|++++"
    .byte 0xc4, 0xb3, 0xda, 0xbf, 0xc0, 0xd9
.balign 4
attribute_table:
    .word at_text - attribute_table
    .word at_sel - attribute_table
    .word at_title - attribute_table
    .word at_title - attribute_table
    .word at_error - attribute_table
    .word at_field - attribute_table
at_text: .asciz "\033[0;30;47m"
at_sel: .asciz "\033[0;1;37;44m"
at_title: .asciz "\033[0;30;46m"
at_error: .asciz "\033[0;1;37;41m"
at_field: .asciz "\033[0;1;37;40m"

buffer want_ch, CELLS
buffer want_at, CELLS
buffer have_ch, CELLS
buffer have_at, CELLS
buffer out_buffer, OUT_SIZE
buffer number_buffer, 32
var out_len
var cursor_at
