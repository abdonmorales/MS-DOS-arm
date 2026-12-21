// SPDX-License-Identifier: MIT
// CHOICE [/C[:]choices] [/N] [/S] [/T[:]c,nn] [text] (MS-DOS 6): prints
// "text[Y,N]?", waits for one of the choices and ends with its position
// (1 for the first) as the ERRORLEVEL. /N hides the list, /S tells upper
// from lower case, /T takes choice c after nn seconds (0-99). Errors,
// including input that ends without a choice, are 255; Ctrl-C is 0.
// The tail is parsed here: next_arg would split "/T:Y,5" at the comma.
.include "lib.inc"
.equ DAY, 8640000               // hundredths of a second
.equ MAX_JUMP, 360000           // a larger step means the clock was set

main:
    enter
    mov x19, x0                 // cursor
    mov x20, #0                 // /N
    mov x21, #0                 // /S
    mov x22, #0                 // /T seen
parse:
    ldrb w2, [x19]
    cbz w2, parsed
    cmp w2, #' '
    b.eq 11f
    cmp w2, #9
    b.eq 11f
    cmp w2, #13
    b.eq 11f
    cmp w2, #'/'
    b.eq switch
    // The text: quoted, or up to the next switch.
    address x9, text_seen
    ldr x10, [x9]
    cbnz x10, bad_parameter
    mov x10, #1
    str x10, [x9]
    cmp w2, #'"'
    b.ne 4f
    add x19, x19, #1
    address x1, text
    mov x3, #0
2:
    ldrb w2, [x19]
    cbz w2, 3f
    add x19, x19, #1
    cmp w2, #'"'
    b.eq 3f
    cmp x3, #255
    b.hs too_long
    strb w2, [x1, x3]
    add x3, x3, #1
    b 2b
3:
    strb wzr, [x1, x3]
    b parse
4:
    address x1, text
    mov x3, #0
5:
    ldrb w2, [x19]
    cbz w2, 6f
    cmp w2, #'/'
    b.eq 6f
    add x19, x19, #1
    cmp x3, #255
    b.hs too_long
    strb w2, [x1, x3]
    add x3, x3, #1
    b 5b
6:
    strb wzr, [x1, x3]
    mov x0, x1
    bl rtrim
    b parse
11:
    add x19, x19, #1
    b parse
switch:
    // The switch ends at a blank, a '/' or a quote.
    add x19, x19, #1
    address x23, word
    mov x3, #0
7:
    ldrb w2, [x19]
    cbz w2, 8f
    cmp w2, #' '
    b.eq 8f
    cmp w2, #9
    b.eq 8f
    cmp w2, #13
    b.eq 8f
    cmp w2, #'/'
    b.eq 8f
    cmp w2, #'"'
    b.eq 8f
    add x19, x19, #1
    cmp x3, #255
    b.hs too_long
    strb w2, [x23, x3]
    add x3, x3, #1
    b 7b
8:
    strb wzr, [x23, x3]
    ldrb w0, [x23]
    bl toupper
    ldrb w2, [x23, #1]
    cmp w0, #'?'
    b.eq help
    cmp w0, #'C'
    b.eq opt_c
    cmp w0, #'T'
    b.eq opt_t
    cbnz w2, bad_switch
    cmp w0, #'N'
    b.ne 9f
    mov x20, #1
    b parse
9:
    cmp w0, #'S'
    b.ne bad_switch
    mov x21, #1
    b parse
opt_c:
    add x0, x23, #1
    cmp w2, #':'
    b.ne 1f
    add x0, x0, #1
1:
    ldrb w2, [x0]
    cbz w2, bad_switch
    address x1, choices
    bl strcpy
    b parse
opt_t:
    add x0, x23, #1
    cmp w2, #':'
    b.ne 1f
    add x0, x0, #1
1:
    ldrb w2, [x0]
    cbz w2, bad_timeout
    address x9, default_key
    strb w2, [x9]
    ldrb w2, [x0, #1]
    cmp w2, #','
    b.ne bad_timeout
    add x0, x0, #2
    mov x23, x0
    bl parse_dec
    cbnz x1, bad_timeout
    ldrb w3, [x2]
    cbnz w3, bad_timeout
    sub x3, x2, x23             // at most two digits
    cmp x3, #2
    b.hi bad_timeout
    address x9, seconds
    str x0, [x9]
    mov x22, #1
    b parse

parsed:
    address x23, choices
    ldrb w2, [x23]
    cbnz w2, 1f
    address x0, yes_no
    mov x1, x23
    bl strcpy
1:
    cbnz x21, 2f
    mov x0, x23
    bl strupr
2:
    // The default must be one of the choices.
    mov x24, #0                 // default's ERRORLEVEL
    cbz x22, 4f
    address x9, default_key
    ldrb w0, [x9]
    bl lookup
    mov x24, x0
    cbz x24, bad_default
4:
    address x0, text
    bl puts
    cbnz x20, 7f
    mov x0, #'['
    bl putc
    mov x25, #0
5:
    ldrb w0, [x23, x25]
    cbz w0, 6f
    cbz x25, 51f
    mov x0, #','
    bl putc
51:
    ldrb w0, [x23, x25]
    bl putc
    add x25, x25, #1
    b 5b
6:
    address x0, prompt_end
    bl puts
7:
    // Is standard input the keyboard (a device other than NUL)?
    mov x0, #0
    mov x1, #0
    dos 0x44
    mov x26, #1                 // 26 (^Z) is the end of a file
    cbnz x1, 8f
    tbz x2, #7, 8f
    tbnz x2, #2, 8f
    mov x26, #0
8:
    cbnz x22, timed
untimed:
    dos 0x08
    and w0, w0, #255
    cmp w0, #3
    b.eq interrupted
    cmp w0, #26
    b.ne 1f
    cbnz x26, no_input
1:
    bl try_key
    b untimed
timed:
    address x9, seconds
    ldr x27, [x9]
    mov x10, #100
    mul x27, x27, x10           // hundredths to wait
    mov x28, #0                 // hundredths waited
    bl now
    mov x25, x0
1:
    cmp x28, x27
    b.hs expired
    mov x0, #255
    dos 0x06
    cbnz x2, 2f
    and w0, w0, #255
    cmp w0, #3
    b.eq interrupted
    cmp w0, #26
    b.ne 11f
    cbnz x26, 2f                // end of the file: wait for the time out
11:
    bl try_key
2:
    bl now
    subs x1, x0, x25
    mov x25, x0
    b.ge 3f
    ldr x2, =DAY                // passed midnight
    add x1, x1, x2
3:
    ldr x2, =MAX_JUMP
    cmp x1, x2
    b.hi 1b
    add x28, x28, x1
    b 1b
expired:
    mov x0, x24
    sub x1, x24, #1
    ldrb w0, [x23, x1]
    bl putc
    bl crlf
    mov x0, x24
    leave
interrupted:
    say "^C\r\n"
    mov x0, #0
    leave
no_input:
    bl crlf
    mov x0, #255
    leave

// w0 = key: a choice ends the program, anything else beeps.
try_key:
    enter
    mov x19, x0
    bl lookup
    mov x20, x0
    cbnz x0, 1f
    mov x0, #7
    bl putc
    leave
1:
    address x9, choices
    sub x1, x20, #1
    ldrb w0, [x9, x1]
    bl putc
    bl crlf
    mov x0, x20
    bl exit

// w0 = key. Returns x0 = its position among the choices, or 0.
lookup:
    frame
    and w0, w0, #255
    cbz w0, 3f
    cbnz x21, 1f                // x21 = /S
    bl toupper
1:
    address x2, choices
    mov x3, #0
2:
    ldrb w4, [x2, x3]
    cbz w4, 3f
    add x3, x3, #1
    cmp w4, w0
    b.ne 2b
    mov x0, x3
    unframe
3:
    mov x0, #0
    unframe

// Returns x0 = the time of day in hundredths of a second.
now:
    frame
    dos 0x2c
    mov x9, #60
    madd x0, x0, x9, x2
    madd x0, x0, x9, x3
    mov x9, #100
    madd x0, x0, x9, x4
    unframe

help:
    say "Waits for the user to choose one of a set of choices.\r\n\r\n"
    say "CHOICE [/C[:]choices] [/N] [/S] [/T[:]c,nn] [text]\r\n\r\n"
    say "  /C[:]choices  The allowed keys (default YN)\r\n"
    say "  /N            Do not show the choices and ? after the text\r\n"
    say "  /S            Upper and lower case are different keys\r\n"
    say "  /T[:]c,nn     Choose c after nn seconds (0-99)\r\n"
    say "  text          Prompt to show (quote it if it has a /)\r\n\r\n"
    say "ERRORLEVEL is the position of the chosen key, 255 on an error,\r\n"
    say "0 after Ctrl-C.\r\n"
    mov x0, #0
    leave
bad_switch:
    say "Invalid switch on command line\r\n"
    mov x0, #255
    leave
bad_parameter:
    say "Too many parameters\r\n"
    mov x0, #255
    leave
bad_timeout:
    say "Incorrect timeout syntax. Expected form /T:c,nn or /Tc,nn\r\n"
    mov x0, #255
    leave
bad_default:
    say "Timeout default not in specified (or default) choices\r\n"
    mov x0, #255
    leave
too_long:
    say "Command line too long\r\n"
    mov x0, #255
    leave

.section .rodata
yes_no: .asciz "YN"
prompt_end: .asciz "]?"
.section .bss
.balign 8
seconds: .skip 8
text_seen: .skip 8
default_key: .skip 8
text: .skip 256
word: .skip 256
choices: .skip 256
