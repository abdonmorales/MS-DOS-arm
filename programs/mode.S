// SPDX-License-Identifier: MIT
// MODE (MS-DOS 4.0 src/CMD/MODE): the serial, printer and console parts.
//
//   MODE COMn[:] baud[,parity[,data[,stop[,retry]]]]
//   MODE COMn[:] BAUD=b [PARITY=p] [DATA=d] [STOP=s] [RETRY=r]
//   MODE LPTn[:]=COMm[:]          MODE LPTn[:] [cols][,[lines][,retry]]
//   MODE LPTn[:] [COLS=c] [LINES=l] [RETRY=r]
//   MODE CON[:] [COLS=c] [LINES=n]   MODE CON[:] RATE=r DELAY=d
//   MODE CON[:] CP PREPARE=((cp[,cp...]) [file])  | CP SELECT=cp |
//               CP REFRESH | CP /STATUS
//   MODE [device] [/STATUS]
//
// The settings live in the kernel (ARM DOS extension E3h, ABI.md), as the
// BIOS data area and MODE's resident part kept them in DOS. COM1 is the
// console UART: in native mode on a PL011 its baud rate and line control
// are programmed. Code pages map onto COUNTRY.SYS through function 66h.
// The video modes (MONO, CO80, ...) have no display adapter here.
.include "lib.inc"

.equ E3_GET_COM, 0
.equ E3_SET_COM, 1
.equ E3_GET_LPT, 2
.equ E3_SET_LPT, 3
.equ E3_GET_CON, 4
.equ E3_SET_CON, 5

main:
    enter
    address x1, line
    bl strcpy
    address x0, line
    bl strupr
    address x0, line
    bl skip_blanks
    ldrb w2, [x0]
    cbz w2, status_all
    cmp w2, #'/'
    b.ne 1f
    bl is_status                // MODE /STATUS
    cbz x0, bad_rest_x19
    b status_all
1:
    // The device name runs to ':', '=', ',', '/' or a blank.
    address x1, devname
    mov x2, #0
2:
    ldrb w3, [x0]
    cbz w3, 4f
    cmp w3, #':'
    b.eq 3f
    cmp w3, #'='
    b.eq 4f
    cmp w3, #','
    b.eq 4f
    cmp w3, #'/'
    b.eq 4f
    cmp w3, #' '
    b.eq 4f
    cmp w3, #9
    b.eq 4f
    cmp x2, #15
    b.hs 21f
    strb w3, [x1, x2]
    add x2, x2, #1
21:
    add x0, x0, #1
    b 2b
3:
    add x0, x0, #1              // "COM1:"
4:
    strb wzr, [x1, x2]
    bl skip_blanks
    mov x19, x0                 // the rest
    bl find_status
    mov x20, x0                 // 1: /STATUS given
    address x0, devname
    address x1, name_prn
    bl strcmp
    cbz x0, lpt_prn
    address x21, devname
    ldrb w2, [x21, #3]
    sub w22, w2, #'1'           // port number
    ldrb w2, [x21, #4]
    cbnz w2, 5f
    mov x0, x21
    address x1, name_com
    bl prefix3
    cbz x0, 6f
    cmp w22, #3
    b.hi bad_device
    b com_command
6:
    mov x0, x21
    address x1, name_lpt
    bl prefix3
    cbz x0, 5f
    cmp w22, #2
    b.hi bad_device
    b lpt_command
5:
    address x0, devname
    address x1, name_con
    bl strcmp
    cbz x0, con_command
    // Video modes need a display adapter.
    address x22, video_modes
7:
    ldrb w2, [x22]
    cbz w2, bad_device
    address x0, devname
    mov x1, x22
    bl strcmp
    cbz x0, no_video
8:
    ldrb w2, [x22], #1
    cbnz w2, 8b
    b 7b
lpt_prn:
    mov x22, #0
    b lpt_command

no_video:
    say "Function not supported on this computer - "
    address x0, devname
    bl puts
    bl crlf
    mov x0, #1
    leave
bad_device:
    say "Illegal device name - "
    address x0, devname
    bl puts
    bl crlf
    mov x0, #1
    leave
// x19 = the offending text: up to the next blank.
bad_rest_x19:
    mov x0, x19
bad_param:
    mov x19, x0
    say "Invalid parameter - "
    mov x1, x19
1:
    ldrb w2, [x1]
    cbz w2, 2f
    cmp w2, #' '
    b.eq 2f
    add x1, x1, #1
    b 1b
2:
    strb wzr, [x1]
    mov x0, x19
    bl puts
    bl crlf
    mov x0, #1
    leave
fail:
    mov x0, #1
    leave
done:
    mov x0, #0
    leave

// ---------------------------------------------------------------------------
// MODE (no parameters) or MODE /STATUS: every device.
status_all:
    bl con_status
    mov x19, #0
1:
    mov x0, x19
    bl lpt_status
    add x19, x19, #1
    cmp x19, #3
    b.lo 1b
    mov x19, #0
2:
    mov x0, x19
    bl com_status
    add x19, x19, #1
    cmp x19, #4
    b.lo 2b
    b done

// ---------------------------------------------------------------------------
// COMn. x19 = rest, x20 = /STATUS, x22 = port.
com_command:
    ldrb w2, [x19]
    cbz w2, 1f
    cbz x20, 2f
1:
    mov x0, x22
    bl com_status
    b done
2:
    // DOS's defaults for what is left out: even parity, 7 data bits,
    // 1 stop bit (2 at 110 baud), no retry.
    address x23, record
    str wzr, [x23]
    mov w2, #'E'
    strb w2, [x23, #4]
    mov w2, #7
    strb w2, [x23, #5]
    mov w2, #0
    strb w2, [x23, #6]          // 0: not given yet
    mov w2, #'N'
    strb w2, [x23, #7]
    mov x0, x19
    bl has_equal
    cbnz x0, com_keywords
    // Positional: baud[,parity[,data[,stop[,retry]]]]
    mov x0, x19
    bl next_field
    mov x24, x1
    ldrb w2, [x0]
    cbz w2, no_baud
    bl parse_baud
    cbz x0, bad_baud
    str w0, [x23]
    mov x0, x24
    bl next_field
    mov x24, x1
    bl set_parity
    cbnz x1, bad_param
    mov x0, x24
    bl next_field
    mov x24, x1
    bl set_data
    cbnz x1, bad_param
    mov x0, x24
    bl next_field
    mov x24, x1
    bl set_stop
    cbnz x1, bad_param
    mov x0, x24
    bl next_field
    mov x24, x1
    bl set_retry
    cbnz x1, bad_param
    ldrb w2, [x24]              // nothing after five fields
    mov x0, x24
    cbnz w2, bad_param
    b com_apply
com_keywords:
    mov x24, x19
1:
    mov x0, x24
    bl next_word
    mov x24, x1
    mov x25, x0
    ldrb w2, [x25]
    cbz w2, com_apply
    mov x0, x25
    address x1, kw_baud
    bl keyword
    cbz x0, 2f
    bl parse_baud
    cbz x0, bad_baud
    str w0, [x23]
    b 1b
2:
    mov x0, x25
    address x1, kw_parity
    bl keyword
    cbz x0, 3f
    bl set_parity
    cbnz x1, bad_param
    b 1b
3:
    mov x0, x25
    address x1, kw_data
    bl keyword
    cbz x0, 4f
    bl set_data
    cbnz x1, bad_param
    b 1b
4:
    mov x0, x25
    address x1, kw_stop
    bl keyword
    cbz x0, 5f
    bl set_stop
    cbnz x1, bad_param
    b 1b
5:
    mov x0, x25
    address x1, kw_retry
    bl keyword
    cbz x0, 6f
    bl set_retry
    cbnz x1, bad_param
    b 1b
6:
    mov x0, x25
    b bad_param
com_apply:
    ldr w2, [x23]
    cbz w2, no_baud
    ldrb w3, [x23, #6]
    cbnz w3, 1f
    mov w3, #1
    cmp w2, #110
    b.ne 11f
    mov w3, #2
11:
    strb w3, [x23, #6]
1:
    mov x0, #E3_SET_COM
    mov x1, x22
    mov x2, x23
    dos 0xe3
    cbnz x1, bad_rest_x19
    say "COM"
    add x0, x22, #'1'
    bl putc
    say ": "
    ldr w0, [x23]
    mov x1, #0
    bl put_dec
    mov x0, #','
    bl putc
    ldrb w0, [x23, #4]
    orr w0, w0, #0x20
    bl putc
    mov x0, #','
    bl putc
    ldrb w0, [x23, #5]
    mov x1, #0
    bl put_dec
    mov x0, #','
    bl putc
    ldrb w0, [x23, #6]
    bl put_stop
    mov x0, #','
    bl putc
    ldrb w0, [x23, #7]
    cmp w0, #'N'
    mov w1, #'-'
    orr w0, w0, #0x20
    csel w0, w1, w0, eq
    bl putc
    bl crlf
    b done
no_baud:
    say "Baud rate required\r\n"
    b fail
bad_baud:
    say "Invalid baud rate specified\r\n"
    b fail

// x0 = stop bits code (1, 2, 3 = 1.5).
put_stop:
    frame
    cmp w0, #3
    b.eq 1f
    mov x1, #0
    bl put_dec
    unframe
1:
    say "1.5"
    unframe

// x0 = field. Returns x0 = baud, or 0 if not a rate MODE knows. The first
// two digits are enough, as in DOS ("96" is 9600, "19" is 19200).
parse_baud:
    frame
    bl parse_dec
    cbnz x1, 8f
    ldrb w3, [x2]
    cbnz w3, 8f
    address x9, baud_table
1:
    ldr w10, [x9], #8
    cbz w10, 8f
    ldur w11, [x9, #-4]
    cmp x0, x10
    b.eq 2f
    cmp x0, x11
    b.ne 1b
2:
    ldur w0, [x9, #-4]
    unframe
8:
    mov x0, #0
    unframe

// x0 = field: the parity letter into record (empty keeps it).
// Returns x1 = 0, or 1 with x0 = the field.
set_parity:
    ldrb w2, [x0]
    cbz w2, 9f
    ldrb w3, [x0, #1]
    cbnz w3, 8f
    address x9, parities
1:
    ldrb w3, [x9], #1
    cbz w3, 8f
    cmp w3, w2
    b.ne 1b
    address x9, record
    strb w2, [x9, #4]
9:
    mov x1, #0
    ret
8:
    mov x1, #1
    ret

set_data:
    ldrb w2, [x0]
    cbz w2, 9f
    ldrb w3, [x0, #1]
    cbnz w3, 8f
    sub w3, w2, #'5'
    cmp w3, #3
    b.hi 8f
    sub w2, w2, #'0'
    address x9, record
    strb w2, [x9, #5]
9:
    mov x1, #0
    ret
8:
    mov x1, #1
    ret

set_stop:
    ldrb w2, [x0]
    cbz w2, 9f
    ldrb w3, [x0, #1]
    cbz w3, 2f
    cmp w2, #'1'                // "1.5"
    b.ne 8f
    cmp w3, #'.'
    b.ne 8f
    ldrb w3, [x0, #2]
    cmp w3, #'5'
    b.ne 8f
    ldrb w3, [x0, #3]
    cbnz w3, 8f
    mov w2, #3
    b 3f
2:
    sub w2, w2, #'0'
    cmp w2, #1
    b.lo 8f
    cmp w2, #2
    b.hi 8f
3:
    address x9, record
    strb w2, [x9, #6]
9:
    mov x1, #0
    ret
8:
    mov x1, #1
    ret

// Retry: P (DOS 3: retry on busy, as B), E, B, R or N. x2 = offset in
// record of the retry byte is 7 for COM and 3 for LPT: set_retry and
// set_lpt_retry.
set_retry:
    mov x4, #7
    b retry_common
set_lpt_retry:
    mov x4, #3
retry_common:
    ldrb w2, [x0]
    cbz w2, 9f
    ldrb w3, [x0, #1]
    cbz w3, 1f
    // "NONE"
    ldr w3, [x0]
    ldr w5, =0x454e4f4e
    cmp w3, w5
    b.ne 8f
    ldrb w3, [x0, #4]
    cbnz w3, 8f
    mov w2, #'N'
    b 2f
1:
    cmp w2, #'P'
    b.ne 11f
    mov w2, #'B'
11:
    address x9, retries
12:
    ldrb w3, [x9], #1
    cbz w3, 8f
    cmp w3, w2
    b.ne 12b
2:
    address x9, record
    strb w2, [x9, x4]
9:
    mov x1, #0
    ret
8:
    mov x1, #1
    ret
.ltorg

// x0 = port: "Status for device COMn:".
com_status:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    say "\r\nStatus for device COM"
    add x0, x19, #'1'
    bl putc
    say ":\r\n-----------------------\r\n"
    mov x0, #E3_GET_COM
    mov x1, x19
    address x2, record
    dos 0xe3
    address x20, record
    say "BAUD="
    ldr w0, [x20]
    mov x1, #0
    bl put_dec
    say "\r\nPARITY="
    ldrb w0, [x20, #4]
    bl putc
    say "\r\nDATA="
    ldrb w0, [x20, #5]
    mov x1, #0
    bl put_dec
    say "\r\nSTOP="
    ldrb w0, [x20, #6]
    bl put_stop
    bl crlf
    ldrb w0, [x20, #7]
    bl put_retry
    ldp x19, x20, [sp], #16
    unframe

// w0 = retry letter: "RETRY=NONE" or "RETRY=B".
put_retry:
    frame
    str x19, [sp, #-16]!
    mov x19, x0
    say "RETRY="
    cmp w19, #'N'
    b.ne 1f
    say "NONE\r\n"
    b 2f
1:
    mov x0, x19
    bl putc
    bl crlf
2:
    ldr x19, [sp], #16
    unframe

// ---------------------------------------------------------------------------
// LPTn. x19 = rest, x20 = /STATUS, x22 = port.
lpt_command:
    ldrb w2, [x19]
    cbz x20, 1f
    mov x0, x22
    bl lpt_status
    b done
1:
    address x23, record
    mov x0, #E3_GET_LPT
    mov x1, x22
    mov x2, x23
    dos 0xe3
    ldrb w2, [x19]
    cmp w2, #'='
    b.eq lpt_redirect
    strb wzr, [x23]             // any other setting ends rerouting
    mov x26, #0                 // bit 0 columns, 1 lines given
    cbnz w2, 2f
    mov w2, #80                 // MODE LPTn: the defaults
    strb w2, [x23, #1]
    mov w2, #6
    strb w2, [x23, #2]
    mov w2, #'N'
    strb w2, [x23, #3]
    mov x26, #1
    b lpt_apply
2:
    mov x0, x19
    bl has_equal
    cbnz x0, lpt_keywords
    mov x0, x19
    bl next_field
    mov x24, x1
    bl set_cols
    cbnz x1, bad_param
    mov x0, x24
    bl next_field
    mov x24, x1
    bl set_lpi
    cbnz x1, bad_param
    mov x0, x24
    bl next_field
    mov x24, x1
    bl set_lpt_retry
    cbnz x1, bad_param
    ldrb w2, [x24]
    mov x0, x24
    cbnz w2, bad_param
    b lpt_apply
lpt_keywords:
    mov x24, x19
1:
    mov x0, x24
    bl next_word
    mov x24, x1
    mov x25, x0
    ldrb w2, [x25]
    cbz w2, lpt_apply
    mov x0, x25
    address x1, kw_cols
    bl keyword
    cbz x0, 2f
    bl set_cols
    cbnz x1, bad_param
    b 1b
2:
    mov x0, x25
    address x1, kw_lines
    bl keyword
    cbz x0, 3f
    bl set_lpi
    cbnz x1, bad_param
    b 1b
3:
    mov x0, x25
    address x1, kw_retry
    bl keyword
    cbz x0, 4f
    bl set_lpt_retry
    cbnz x1, bad_param
    b 1b
4:
    mov x0, x25
    b bad_param
lpt_apply:
    mov x0, #E3_SET_LPT
    mov x1, x22
    mov x2, x23
    dos 0xe3
    cbnz x1, bad_rest_x19
    say "LPT"
    add x0, x22, #'1'
    bl putc
    say ": not rerouted\r\n"
    tbz x26, #0, 1f
    say "LPT"
    add x0, x22, #'1'
    bl putc
    say ": set for "
    ldrb w0, [x23, #1]
    mov x1, #0
    bl put_dec
    bl crlf
1:
    tbz x26, #1, 2f
    say "Printer lines per inch set\r\n"
2:
    ldrb w2, [x23, #3]
    cmp w2, #'N'
    b.ne 3f
    say "No retry on parallel printer time-out\r\n"
    b done
3:
    say "Infinite retry on parallel printer time-out\r\n"
    b done

// LPTn=COMm[:]
lpt_redirect:
    add x0, x19, #1
    bl skip_blanks
    mov x24, x0
    address x1, name_com
    bl prefix3
    cbz x0, must_com
    ldrb w2, [x24, #3]
    sub w25, w2, #'0'
    cmp w25, #1
    b.lo must_com
    cmp w25, #4
    b.hi must_com
    add x0, x24, #4
    ldrb w2, [x0]
    cmp w2, #':'
    b.ne 1f
    add x0, x0, #1
1:
    bl skip_blanks
    ldrb w2, [x0]
    cbnz w2, must_com
    strb w25, [x23]
    mov x0, #E3_SET_LPT
    mov x1, x22
    mov x2, x23
    dos 0xe3
    cbnz x1, bad_rest_x19
    say "LPT"
    add x0, x22, #'1'
    bl putc
    say ": rerouted to COM"
    add x0, x25, #'0'
    bl putc
    say ":\r\n"
    b done
must_com:
    say "Must specify COM1, COM2, COM3 or COM4\r\n"
    b fail

set_cols:
    frame
    ldrb w2, [x0]
    cbz w2, 9f
    mov x9, x0
    bl parse_dec
    cbnz x1, 8f
    ldrb w3, [x2]
    cbnz w3, 8f
    cmp x0, #80
    b.eq 1f
    cmp x0, #132
    b.ne 8f
1:
    address x9, record
    strb w0, [x9, #1]
    orr x26, x26, #1
9:
    mov x1, #0
    unframe
8:
    mov x0, x9
    mov x1, #1
    unframe

set_lpi:
    frame
    ldrb w2, [x0]
    cbz w2, 9f
    mov x9, x0
    bl parse_dec
    cbnz x1, 8f
    ldrb w3, [x2]
    cbnz w3, 8f
    cmp x0, #6
    b.eq 1f
    cmp x0, #8
    b.ne 8f
1:
    address x9, record
    strb w0, [x9, #2]
    orr x26, x26, #2
9:
    mov x1, #0
    unframe
8:
    mov x0, x9
    mov x1, #1
    unframe

// x0 = port.
lpt_status:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    say "\r\nStatus for device LPT"
    add x0, x19, #'1'
    bl putc
    say ":\r\n-----------------------\r\n"
    mov x0, #E3_GET_LPT
    mov x1, x19
    address x2, record
    dos 0xe3
    address x20, record
    say "LPT"
    add x0, x19, #'1'
    bl putc
    ldrb w2, [x20]
    cbnz w2, 1f
    say ": not rerouted\r\n"
    b 2f
1:
    say ": rerouted to COM"
    ldrb w0, [x20]
    add w0, w0, #'0'
    bl putc
    say ":\r\n"
2:
    say "COLUMNS="
    ldrb w0, [x20, #1]
    mov x1, #0
    bl put_dec
    say "\r\nLINES="
    ldrb w0, [x20, #2]
    mov x1, #0
    bl put_dec
    bl crlf
    ldrb w0, [x20, #3]
    bl put_retry
    ldp x19, x20, [sp], #16
    unframe

// ---------------------------------------------------------------------------
// CON. x19 = rest, x20 = /STATUS.
con_command:
    address x23, con_record
    mov x0, #E3_GET_CON
    mov x2, x23
    dos 0xe3
    mov x0, x19
    address x1, kw_cp
    bl word_is
    cbnz x0, cp_command
    mov x0, x19
    address x1, kw_codepage
    bl word_is
    cbnz x0, cp_command
    ldrb w2, [x19]
    cbz w2, 1f
    cbz x20, 2f
1:
    bl con_status
    b done
2:
    mov x24, x19
    mov x26, #0                 // rate, delay given
    mov x27, #0
3:
    mov x0, x24
    bl next_word
    mov x24, x1
    mov x25, x0
    ldrb w2, [x25]
    cbz w2, con_apply
    mov x0, x25
    address x1, kw_cols
    bl keyword
    cbnz x0, con_cols
    mov x0, x25
    address x1, kw_lines
    bl keyword
    cbnz x0, con_lines
    mov x0, x25
    address x1, kw_rate
    bl keyword
    cbnz x0, con_rate
    mov x0, x25
    address x1, kw_delay
    bl keyword
    cbnz x0, con_delay
    mov x0, x25
    b bad_param
con_cols:
    bl number_only
    cbnz x1, bad_param_x25
    cmp x0, #40
    b.eq 1f
    cmp x0, #80
    b.ne bad_param_x25
1:
    strh w0, [x23]
    b 3b
con_lines:
    bl number_only
    cbnz x1, bad_param_x25
    cmp x0, #25
    b.eq 1f
    cmp x0, #43
    b.eq 1f
    cmp x0, #50
    b.ne bad_param_x25
1:
    strh w0, [x23, #2]
    b 3b
con_rate:
    bl number_only
    cbnz x1, bad_param_x25
    sub x2, x0, #1
    cmp x2, #31
    b.hi bad_param_x25
    mov x26, x0
    b 3b
con_delay:
    bl number_only
    cbnz x1, bad_param_x25
    sub x2, x0, #1
    cmp x2, #3
    b.hi bad_param_x25
    mov x27, x0
    b 3b
bad_param_x25:
    mov x0, x25
    b bad_param
con_apply:
    // RATE and DELAY go together (typematic rate; a serial terminal has no
    // keyboard controller, so they are only recorded).
    cmp x26, #0
    cset x2, ne
    cmp x27, #0
    cset x3, ne
    cmp x2, x3
    b.ne 1f
    cbz x26, 2f
    strh w26, [x23, #4]
    strh w27, [x23, #6]
2:
    mov x0, #E3_SET_CON
    mov x2, x23
    dos 0xe3
    cbnz x1, bad_rest_x19
    b done
1:
    say "RATE and DELAY must be specified together\r\n"
    b fail

// "Status for device CON:" and its code pages.
con_status:
    frame
    stp x19, x20, [sp, #-16]!
    say "\r\nStatus for device CON:\r\n----------------------\r\n"
    address x19, con_record
    mov x0, #E3_GET_CON
    mov x2, x19
    dos 0xe3
    say "COLUMNS="
    ldrh w0, [x19]
    mov x1, #0
    bl put_dec
    say "\r\nLINES="
    ldrh w0, [x19, #2]
    mov x1, #0
    bl put_dec
    bl crlf
    ldrh w2, [x19, #4]
    cbz w2, 1f
    say "RATE="
    ldrh w0, [x19, #4]
    mov x1, #0
    bl put_dec
    say "\r\nDELAY="
    ldrh w0, [x19, #6]
    mov x1, #0
    bl put_dec
    bl crlf
1:
    bl crlf
    bl cp_status
    ldp x19, x20, [sp], #16
    unframe

// CON CP ...: x0 = after "CP".
cp_command:
    bl skip_blanks
    mov x24, x0
    ldrb w2, [x24]
    cbz w2, 1f
    cmp w2, #'/'
    b.ne 2f
    bl is_status
    cbz x0, bad_rest_x24
1:
    bl cp_status
    b done
2:
    mov x0, x24
    address x1, kw_prepare
    bl keyword
    cbnz x0, cp_prepare
    mov x0, x24
    address x1, kw_prep
    bl keyword
    cbnz x0, cp_prepare
    mov x0, x24
    address x1, kw_select
    bl keyword
    cbnz x0, cp_select
    mov x0, x24
    address x1, kw_sel
    bl keyword
    cbnz x0, cp_select
    mov x0, x24
    address x1, kw_refresh
    bl word_is
    cbnz x0, cp_refresh
    mov x0, x24
    address x1, kw_ref
    bl word_is
    cbnz x0, cp_refresh
bad_rest_x24:
    mov x0, x24
    b bad_param

// PREPARE=((cp[,cp...]) [file]): the code pages COUNTRY.SYS supplies are
// prepared; the font file of a display adapter has no meaning here.
cp_prepare:
    mov x25, x0
    mov x26, #0                 // count
1:
    ldrb w2, [x25]
    cbz w2, 4f
    cmp w2, #')'
    b.eq 4f
    sub w3, w2, #'0'
    cmp w3, #9
    b.ls 2f
    add x25, x25, #1
    b 1b
2:
    mov x0, x25
    bl parse_dec
    mov x25, x2
    address x9, known_pages
3:
    ldrh w10, [x9], #2
    cbz w10, bad_rest_x24
    cmp w10, w0
    b.ne 3b
    cmp x26, #4
    b.hs bad_rest_x24
    add x9, x23, #10
    strh w0, [x9, x26, lsl #1]
    add x26, x26, #1
    b 1b
4:
    cbz x26, bad_rest_x24
    strh w26, [x23, #8]
    mov x0, #E3_SET_CON
    mov x2, x23
    dos 0xe3
    say "MODE Prepare code page function completed\r\n"
    b done

// SELECT=cp: the hardware page (437) or a prepared one, through 66h.
cp_select:
    bl number_only
    cbnz x1, bad_rest_x24
    mov x25, x0
    cmp x25, #437
    b.eq 2f
    ldrh w9, [x23, #8]
    mov x10, #0
1:
    cmp x10, x9
    b.hs cp_not_prepared
    add x11, x23, #10
    ldrh w11, [x11, x10, lsl #1]
    add x10, x10, #1
    cmp x11, x25
    b.ne 1b
2:
    mov x0, #2
    mov x1, x25
    dos 0x66
    cbnz x1, 3f
    say "MODE Select code page function completed\r\n"
    b done
3:
    say "Failure to access code page Font File\r\n"
    b fail
cp_not_prepared:
    say "Code page not prepared\r\n"
    b fail

cp_refresh:
    mov x0, #1
    dos 0x66
    mov x1, x2
    mov x0, #2
    dos 0x66
    cbnz x1, 1f
    say "MODE Refresh code page function completed\r\n"
    b done
1:
    say "Unable to perform REFRESH operation\r\n"
    b fail

cp_status:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x0, #E3_GET_CON
    address x2, con_record
    dos 0xe3
    mov x0, #1
    dos 0x66
    mov x19, x2
    say "Active code page for device CON is "
    mov x0, x19
    mov x1, #0
    bl put_dec
    say "\r\nHardware code pages:\r\n  code page 437\r\nPrepared code pages:\r\n"
    address x20, con_record
    ldrh w21, [x20, #8]
    mov x22, #0
    cbnz w21, 1f
    say "  Code page not prepared\r\n"
    b 2f
1:
    cmp x22, x21
    b.hs 2f
    say "  code page "
    add x9, x20, #10
    ldrh w0, [x9, x22, lsl #1]
    mov x1, #0
    bl put_dec
    bl crlf
    add x22, x22, #1
    b 1b
2:
    say "MODE Status code page function completed\r\n"
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

// ---------------------------------------------------------------------------
// Parsing helpers (the line is upper case).

// x0 = text. Returns x0 = 1 if it is /STATUS or /STA (then a blank or end).
is_status:
    ldrb w2, [x0]
    cmp w2, #'/'
    b.ne 8f
    add x0, x0, #1
    address x1, kw_status
    mov x3, #0
1:
    ldrb w2, [x0, x3]
    ldrb w4, [x1, x3]
    cbz w2, 3f
    cmp w2, #' '
    b.eq 3f
    cbz w4, 8f
    cmp w2, w4
    b.ne 8f
    add x3, x3, #1
    b 1b
3:
    cmp x3, #3
    b.lo 8f
    mov x0, #1
    ret
8:
    mov x0, #0
    ret

// x0 = rest. Removes a trailing /STATUS (and blanks before it) from the
// text. Returns x0 = 1 if there was one.
find_status:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
1:
    ldrb w2, [x19]
    cbz w2, 8f
    cmp w2, #'/'
    b.eq 2f
    add x19, x19, #1
    b 1b
2:
    mov x0, x19
    bl is_status
    cbz x0, 9f
3:
    strb wzr, [x19]             // cut it, then the blanks before it
    sub x19, x19, #1
    ldrb w2, [x19]
    cmp w2, #' '
    b.eq 3b
    mov x0, #1
    b 9f
8:
    mov x0, #0
9:
    ldp x19, x20, [sp], #16
    unframe

// x0, x1 = strings: x0 = 1 when the first 3 characters of x0 equal x1's.
prefix3:
    ldrb w2, [x0]
    ldrb w3, [x1]
    cmp w2, w3
    b.ne 8f
    ldrb w2, [x0, #1]
    ldrb w3, [x1, #1]
    cmp w2, w3
    b.ne 8f
    ldrb w2, [x0, #2]
    ldrb w3, [x1, #2]
    cmp w2, w3
    b.ne 8f
    mov x0, #1
    ret
8:
    mov x0, #0
    ret

// x0 = text. Returns x0 = 1 if it holds '='.
has_equal:
    ldrb w2, [x0], #1
    cbz w2, 1f
    cmp w2, #'='
    b.ne has_equal
    mov x0, #1
    ret
1:
    mov x0, #0
    ret

// x0 = text, x1 = keyword: if the text is "KEYWORD=value" (blanks allowed
// around '='), x0 = the value (in place), else x0 = 0.
keyword:
    ldrb w2, [x0]
    ldrb w3, [x1]
    cbz w3, 1f
    cmp w2, w3
    b.ne 8f
    add x0, x0, #1
    add x1, x1, #1
    b keyword
1:
    ldrb w2, [x0]
    cmp w2, #' '
    b.ne 2f
    add x0, x0, #1
    b 1b
2:
    cmp w2, #'='
    b.ne 8f
    add x0, x0, #1
3:
    ldrb w2, [x0]
    cmp w2, #' '
    b.ne 4f
    add x0, x0, #1
    b 3b
4:
    ret
8:
    mov x0, #0
    ret

// x0 = text, x1 = word: x0 = the text after the word if the text starts
// with it followed by a blank or the end, else 0.
word_is:
    ldrb w2, [x0]
    ldrb w3, [x1]
    cbz w3, 1f
    cmp w2, w3
    b.ne 8f
    add x0, x0, #1
    add x1, x1, #1
    b word_is
1:
    cbz w2, 2f
    cmp w2, #' '
    b.ne 8f
2:
    ret
8:
    mov x0, #0
    ret

// x0 = value text: a whole decimal number. x0 = value, x1 = 0 ok / 1 bad.
number_only:
    frame
    bl parse_dec
    cbnz x1, 1f
    ldrb w3, [x2]
    cmp w3, #0
    cset x1, ne
1:
    unframe

// x0 = cursor. Splits off one comma-separated field (blanks trimmed):
// x0 = field (NUL-terminated in place), x1 = after it.
next_field:
    frame
    bl skip_blanks
    mov x1, x0
1:
    ldrb w2, [x1]
    cbz w2, 3f
    cmp w2, #','
    b.eq 2f
    cmp w2, #' '
    b.eq 21f
    add x1, x1, #1
    b 1b
21:
    strb wzr, [x1], #1          // a blank: the field may still end in ','
    stp x0, x1, [sp, #-16]!
    mov x0, x1
    bl skip_blanks
    mov x1, x0
    ldp x0, x9, [sp], #16
    ldrb w2, [x1]
    cmp w2, #','
    b.ne 3f
2:
    strb wzr, [x1], #1
3:
    unframe

// x0 = cursor. Splits off one blank-separated word, joining "KEY = value":
// x0 = word, x1 = after it.
next_word:
    frame
    bl skip_blanks
    mov x1, x0
1:
    ldrb w2, [x1]
    cbz w2, 3f
    cmp w2, #' '
    b.eq 2f
    cmp w2, #'='
    b.ne 11f
    add x1, x1, #1              // after '=' blanks belong to the word
12:
    ldrb w2, [x1]
    cmp w2, #' '
    b.ne 1b
    add x1, x1, #1
    b 12b
11:
    add x1, x1, #1
    b 1b
2:
    // "KEY =value": a blank before '=' stays inside the word.
    mov x3, x1
21:
    ldrb w2, [x3]
    cmp w2, #' '
    b.ne 22f
    add x3, x3, #1
    b 21b
22:
    cmp w2, #'='
    b.ne 23f
    mov x1, x3
    b 1b
23:
    strb wzr, [x1], #1
3:
    unframe

.section .rodata
name_prn: .asciz "PRN"
name_com: .asciz "COM"
name_lpt: .asciz "LPT"
name_con: .asciz "CON"
video_modes:
    .asciz "MONO"
    .asciz "CO80"
    .asciz "CO40"
    .asciz "BW80"
    .asciz "BW40"
    .asciz "80"
    .asciz "40"
    .byte 0
kw_baud: .asciz "BAUD"
kw_parity: .asciz "PARITY"
kw_data: .asciz "DATA"
kw_stop: .asciz "STOP"
kw_retry: .asciz "RETRY"
kw_cols: .asciz "COLS"
kw_lines: .asciz "LINES"
kw_rate: .asciz "RATE"
kw_delay: .asciz "DELAY"
kw_cp: .asciz "CP"
kw_codepage: .asciz "CODEPAGE"
kw_prepare: .asciz "PREPARE"
kw_prep: .asciz "PREP"
kw_select: .asciz "SELECT"
kw_sel: .asciz "SEL"
kw_refresh: .asciz "REFRESH"
kw_ref: .asciz "REF"
kw_status: .asciz "STATUS"
parities: .asciz "NOEMS"
retries: .asciz "NEBR"
.balign 2
known_pages: .short 437, 850, 860, 862, 863, 864, 865, 0  // COUNTRY.SYS
.balign 4
// Pairs: what may be typed (two-digit DOS abbreviation), the rate.
baud_table:
    .word 11, 110, 110, 110, 15, 150, 150, 150, 30, 300, 300, 300
    .word 60, 600, 600, 600, 12, 1200, 1200, 1200, 24, 2400, 2400, 2400
    .word 48, 4800, 4800, 4800, 96, 9600, 9600, 9600, 19, 19200, 19200, 19200
    .word 38, 38400, 38400, 38400, 57, 57600, 57600, 57600
    .word 115, 115200, 115200, 115200, 0, 0

.section .bss
.balign 8
line: .skip 256
devname: .skip 16
record: .skip 16
con_record: .skip 32
