// SPDX-License-Identifier: MIT
// DOSKEY [/REINSTALL] [/BUFSIZE=size] [/MACROS | /HISTORY]
//        [/INSERT | /OVERSTRIKE] [macroname=[text]] (MS-DOS 5): lists and
// changes the command history and the macros. The line editor, the history
// and the macros themselves are in the kernel (src/lineedit.S), which this
// program reaches through E7h; nothing stays resident. ERRORLEVEL 0, or 1
// after an error.
.include "lib.inc"

main:
    enter
    mov x19, x0                 // cursor
    mov x20, #0                 // anything done
    mov x21, #0                 // /MACROS
    mov x22, #0                 // /HISTORY
    mov x23, #-1                // /INSERT 0, /OVERSTRIKE 1
    mov x24, #0                 // /BUFSIZE
    mov x25, #0                 // /REINSTALL
parse:
    ldrb w2, [x19]
    cbz w2, run
    cmp w2, #' '
    b.eq 1f
    cmp w2, #9
    b.eq 1f
    cmp w2, #13
    b.eq 1f
    cmp w2, #'/'
    b.eq switch
    b macro
1:
    add x19, x19, #1
    b parse
switch:                         // ends at a blank, '=', ':' or '/'
    add x19, x19, #1
    address x0, word
    mov x3, #0
1:
    ldrb w2, [x19]
    cmp w2, #' '
    b.ls 2f
    cmp w2, #'='
    b.eq 2f
    cmp w2, #':'
    b.eq 2f
    cmp w2, #'/'
    b.eq 2f
    cmp x3, #15
    b.hs bad_switch
    strb w2, [x0, x3]
    add x3, x3, #1
    add x19, x19, #1
    b 1b
2:
    strb wzr, [x0, x3]
    bl strupr
    address x26, switches
3:                              // number, name
    ldrb w27, [x26], #1
    cbz w27, bad_switch
    address x0, word
    mov x1, x26
    bl strcmp
    cbz x0, 5f
4:
    ldrb w2, [x26], #1
    cbnz w2, 4b
    b 3b
5:
    mov x20, #1
    cmp w27, #6
    b.eq help
    cmp w27, #5
    b.eq opt_bufsize
    ldrb w2, [x19]              // the others take no value
    cmp w2, #'='
    b.eq bad_switch
    cmp w2, #':'
    b.eq bad_switch
    cmp w27, #1
    b.ne 6f
    mov x25, #1
    b parse
6:
    cmp w27, #2
    b.ne 7f
    mov x21, #1
    b parse
7:
    cmp w27, #3
    b.ne 8f
    mov x22, #1
    b parse
8:
    sub w23, w27, #7            // 7 /INSERT, 8 /OVERSTRIKE
    b parse
opt_bufsize:
    ldrb w2, [x19]
    cmp w2, #'='
    b.eq 1f
    cmp w2, #':'
    b.ne bad_size
1:
    add x0, x19, #1
    bl parse_dec
    cbnz x1, bad_size
    mov x24, x0
    mov x19, x2
    cbz x24, bad_size
    ldrb w2, [x19]
    cmp w2, #' '
    b.ls parse
    cmp w2, #'/'
    b.eq parse
    b bad_size

// The rest of the line is the macro, as it was typed.
macro:
    mov x20, #1
    mov x0, x19
    bl rtrim_line
    // Blanks around the '=' are not part of the name or the text.
    address x26, definition
    mov x3, #0
1:
    ldrb w2, [x19], #1
    cbz w2, bad_macro
    cmp w2, #'='
    b.eq 3f
    cmp w2, #' '
    b.eq 2f
    cmp w2, #9
    b.eq 2f
    cmp x3, #250
    b.hs too_long
    strb w2, [x26, x3]
    add x3, x3, #1
    b 1b
2:
    ldrb w2, [x19], #1
    cmp w2, #' '
    b.eq 2b
    cmp w2, #9
    b.eq 2b
    cmp w2, #'='
    b.ne bad_macro
3:
    cbz x3, bad_macro
    mov w2, #'='
    strb w2, [x26, x3]
    add x3, x3, #1
4:
    ldrb w2, [x19]
    cmp w2, #' '
    b.eq 5f
    cmp w2, #9
    b.ne 6f
5:
    add x19, x19, #1
    b 4b
6:
    ldrb w2, [x19], #1
    cmp x3, #256
    b.hs too_long
    strb w2, [x26, x3]
    add x3, x3, #1
    cbnz w2, 6b
    address x9, have_macro
    mov x10, #1
    str x10, [x9]

run:
    cbz x25, 1f
    mov x0, #2
    dos 0xe7
    cbnz x1, not_there
1:
    cbz x24, 2f
    mov x1, x24
    mov x0, #3
    dos 0xe7
    cbnz x1, bad_size
2:
    tbnz x23, #63, 3f
    mov x1, x23
    mov x0, #1
    dos 0xe7
    cbnz x1, not_there
3:
    address x9, have_macro
    ldr x9, [x9]
    cbz x9, 4f
    address x1, definition
    mov x0, #6
    dos 0xe7
    cbz x1, 4f
    cmp x0, #8
    b.eq no_room
    cmp x0, #2                  // removing one that is not there
    b.ne bad_macro
    say "Macro not found\r\n"
    mov x0, #1
    leave
4:
    cbz x21, 5f
    mov x0, #5
    bl list
5:
    cbz x22, 6f
    mov x0, #4
    bl list
6:
    cbnz x20, 7f
    mov x0, #0
    dos 0xe7
    cbnz x1, not_there
    say "DOSKEY is part of the ARM DOS kernel and always installed.\r\n"
    say "DOSKEY /? lists its switches and keys.\r\n"
7:
    mov x0, #0
    leave

// x0 = E7h subfunction: prints every string it returns.
list:
    enter
    mov x19, x0
    mov x20, #0
1:
    mov x0, x19
    mov x1, x20
    address x2, line
    dos 0xe7
    cbnz x1, 2f
    address x0, line
    bl puts
    bl crlf
    add x20, x20, #1
    b 1b
2:
    leave

// x0 = text: ends it before a CR and blanks at its end.
rtrim_line:
    mov x1, x0
    mov x3, x0                  // after the last character to keep
1:
    ldrb w2, [x1], #1
    cbz w2, 2f
    cmp w2, #13
    b.eq 2f
    cmp w2, #' '
    b.ls 1b
    mov x3, x1
    b 1b
2:
    strb wzr, [x3]
    ret

help:
    say "Edits command lines, recalls commands and creates macros.\r\n\r\n"
    say "DOSKEY [/REINSTALL] [/BUFSIZE=size] [/MACROS] [/HISTORY]\r\n"
    say "       [/INSERT | /OVERSTRIKE] [macroname=[text]]\r\n\r\n"
    say "  /REINSTALL     Forgets the command history and all macros\r\n"
    say "  /BUFSIZE=size  Bytes of history to keep, 256 to 8192 (default 8192)\r\n"
    say "  /MACROS, /M    Lists the macros\r\n"
    say "  /HISTORY, /H   Lists the commands in memory\r\n"
    say "  /INSERT        New text is inserted in the old text (default)\r\n"
    say "  /OVERSTRIKE    New text replaces the old text\r\n"
    say "  macroname=text Creates a macro; no text removes it\r\n\r\n"
    say "UP and DOWN recall commands, PGUP and PGDN the oldest and newest; ESC clears\r\n"
    say "the line; F7 lists the history, F8 searches it, F9 selects a command by number;\r\n"
    say "F1 and F3 copy one character or the rest of the previous command.\r\n\r\n"
    say "In macros: $T separates commands, $1-$9 are the arguments, $* is all of them,\r\n"
    say "$G is >, $L is <, $B is | and $$ is $.\r\n"
    mov x0, #0
    leave
bad_switch:
    say "Invalid switch\r\n"
    mov x0, #1
    leave
bad_size:
    say "Invalid history size: 256 to 8192 bytes\r\n"
    mov x0, #1
    leave
bad_macro:
    say "Invalid macro definition\r\n"
    mov x0, #1
    leave
too_long:
    say "Macro definition too long\r\n"
    mov x0, #1
    leave
no_room:
    say "Insufficient memory to store macro. Remove some macros first.\r\n"
    mov x0, #1
    leave
not_there:
    say "This version of ARM DOS has no DOSKEY support\r\n"
    mov x0, #1
    leave

.section .rodata
switches:
    .byte 1
    .asciz "REINSTALL"
    .byte 2
    .asciz "MACROS"
    .byte 2
    .asciz "M"
    .byte 3
    .asciz "HISTORY"
    .byte 3
    .asciz "H"
    .byte 5
    .asciz "BUFSIZE"
    .byte 6
    .asciz "?"
    .byte 7
    .asciz "INSERT"
    .byte 8
    .asciz "OVERSTRIKE"
    .byte 0
.section .bss
.balign 8
have_macro: .skip 8
word: .skip 16
definition: .skip 264
line: .skip 256
