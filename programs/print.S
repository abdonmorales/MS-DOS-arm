// SPDX-License-Identifier: MIT
// PRINT [/D:device] [/Q:n] [/B:size] [/S:n] [/U:n] [/M:n] [/T] [file...]
//       [/C] [/P] (MS-DOS 4.0 src/CMD/PRINT): background printing.
//
// The resident part of DOS's PRINT is the kernel's spooler (src/print.S,
// ARM DOS extension E4h); the first PRINT "installs" it with the list
// device and queue/buffer sizes. /P adds the files that follow (the
// default), /C removes them, /T empties the queue. Then the queue is shown.
// /S, /U and /M (time slice tuning for the 8088) are checked and accepted;
// the spooler sends a bounded chunk per timer tick or idle point instead.
.include "lib.inc"

.equ E4_QUERY, 0
.equ E4_INSTALL, 1
.equ E4_SUBMIT, 2
.equ E4_CANCEL, 3
.equ E4_CANCEL_ALL, 4
.equ E4_ENTRY, 5

main:
    enter
    mov x19, x0
    mov x1, x0                  // two copies: switches, then files
    address x1, line1
    bl strcpy
    mov x0, x19
    address x1, line2
    bl strcpy
    // Pass 1: the switches that only the first PRINT may give.
    address x20, device
    mov x21, #10                // /Q
    mov x22, #512               // /B
    mov x23, #0                 // 1: an install switch was given
    address x19, line1
1:
    mov x0, x19
    bl next_arg
    mov x19, x1
    mov x24, x0
    ldrb w2, [x24]
    cbz w2, 5f
    cmp w2, #'/'
    b.ne 1b
    ldrb w0, [x24, #1]
    bl toupper
    mov w25, w0
    ldrb w2, [x24, #2]
    cmp w25, #'P'
    b.eq 2f
    cmp w25, #'C'
    b.eq 2f
    cmp w25, #'T'
    b.eq 2f
    cmp w2, #':'
    b.ne bad_switch
    cbnz x23, 21f
    mov x27, x24                // the first install switch
21:
    mov x23, #1
    cmp w25, #'D'
    b.ne 3f
    ldrb w3, [x24, #3]
    cbz w3, bad_switch
    add x0, x24, #3
    bl strlen
    cmp x0, #63                 // device: 72-byte buffer
    b.hi bad_switch
    add x0, x24, #3
    mov x1, x20
    bl strcpy
    b 1b
2:
    cbnz w2, bad_switch
    b 1b
3:
    add x0, x24, #3
    bl parse_dec
    cbnz x1, bad_switch
    ldrb w3, [x2]
    cbnz w3, bad_switch
    cmp w25, #'Q'
    b.ne 31f
    cmp x0, #4
    b.lo out_of_range
    cmp x0, #32
    b.hi out_of_range
    mov x21, x0
    b 1b
31:
    cmp w25, #'B'
    b.ne 32f
    cmp x0, #512
    b.lo out_of_range
    cmp x0, #16384
    b.hi out_of_range
    mov x22, x0
    b 1b
32:
    cmp w25, #'S'
    b.eq 33f
    cmp w25, #'U'
    b.eq 33f
    cmp w25, #'M'
    b.ne bad_switch
33:
    cmp x0, #1
    b.lo out_of_range
    cmp x0, #255
    b.hi out_of_range
    b 1b
5:
    mov x0, #E4_QUERY
    mov x1, #0
    dos 0xe4
    cbnz x0, already
    // Install: ask for the list device unless /D gave it.
    ldrb w2, [x20]
    cbnz w2, 6f
    say "Name of list device [PRN]: "
    address x0, input
    mov w2, #64
    strb w2, [x0]
    dos 0x0a
    bl crlf
    address x9, input
    ldrb w2, [x9, #1]
    add x10, x9, #2
    strb wzr, [x10, x2]
    mov x0, x10
    bl skip_blanks
    bl rtrim_copy
    ldrb w2, [x20]
    cbnz w2, 6f
    address x0, name_prn
    mov x1, x20
    bl strcpy
6:
    mov x0, x20
    bl strupr
    mov x0, x20                 // "LPT1:" names LPT1
    bl strlen
    cbz x0, 61f
    sub x0, x0, #1
    ldrb w2, [x20, x0]
    cmp w2, #':'
    b.ne 61f
    strb wzr, [x20, x0]
61:
    mov x0, #E4_INSTALL
    mov x1, x20
    mov x2, x21
    mov x3, x22
    dos 0xe4
    cbz x1, 7f
    say "List output is not assigned to a device\r\n"
    mov x0, #1
    leave
7:
    say "Resident part of PRINT installed\r\n"
    b files
already:
    cbz x23, files
    say "Invalid switch - "
    mov x0, x27
    bl puts
    bl crlf
    mov x0, #1
    leave

bad_switch:
    say "Invalid switch - "
    mov x0, x24
    bl puts
    bl crlf
    mov x0, #1
    leave
out_of_range:
    say "Parameter value not in allowed range - "
    mov x0, x24
    bl puts
    bl crlf
    mov x0, #1
    leave

// Pass 2: files, /P, /C and /T in order.
files:
    address x19, line2
    mov x25, #'P'
    mov x26, #0                 // exit code
1:
    mov x0, x19
    bl next_arg
    mov x19, x1
    mov x24, x0
    ldrb w2, [x24]
    cbz w2, show
    cmp w2, #'/'
    b.ne 3f
    ldrb w0, [x24, #1]
    bl toupper
    cmp w0, #'P'
    b.eq 2f
    cmp w0, #'C'
    b.eq 2f
    cmp w0, #'T'
    b.ne 1b
    mov x0, #E4_CANCEL_ALL
    dos 0xe4
    b 1b
2:
    mov x25, x0
    b 1b
3:
    mov x0, x24
    bl strupr
    cmp x25, #'C'
    b.eq 4f
    mov x0, x24
    bl queue_files
    cbz x0, 1b
    mov x26, #1
    cmp x0, #2                  // queue full: no more files
    b.ne 1b
    b show
4:
    mov x0, x24
    address x1, truename
    dos 0x60
    cbnz x1, 5f
    mov x0, #E4_CANCEL
    address x1, truename
    dos 0xe4
    cbz x1, 1b
5:
    say "File not in PRINT queue\r\n"
    mov x26, #1
    b 1b

// The queue, as DOS's PRINT shows it after every command.
show:
    mov x0, #E4_QUERY
    mov x1, #1
    dos 0xe4
    mov x20, x2
    cbz x3, 1f
    say "Errors on list device indicate that it\r\nmay be off-line. Please check it.\r\n"
1:
    cbnz x20, 2f
    say "PRINT queue is empty\r\n"
    b 9f
2:
    mov x21, #0
3:
    mov x0, #E4_ENTRY
    mov x1, x21
    address x2, entry
    dos 0xe4
    cbnz x1, 9f
    cbnz x21, 4f
    say "\r\n\r\n  "
    address x0, entry
    bl puts
    say " is currently being printed\r\n"
    b 5f
4:
    say "  "
    address x0, entry
    bl puts
    say " is in queue\r\n"
5:
    add x21, x21, #1
    b 3b
9:
    mov x0, x26
    leave

// x0 = file specification (upper case, wildcards allowed): queues every
// file it names. Returns x0 = 0, 1 after an error, 2 when the queue is full.
queue_files:
    enter
    mov x19, x0
    mov x22, #0                 // files found
    mov x0, x19
    address x1, truename
    dos 0x60
    cbnz x1, not_found
    // The directory part of the true name, with its '\'.
    address x0, truename
    bl basename
    address x9, truename
    sub x20, x0, x9             // directory length
    address x0, dta
    mov x1, #280
    dos 0x1a
    mov x0, x19
    mov x1, #0                  // ordinary files only
    dos 0x4e
1:
    cbnz x1, 8f
    add x22, x22, #1
    address x0, dta + 24
    bl strlen
    add x0, x0, x20
    cmp x0, #63
    b.hi too_long
    address x0, dta + 24
    address x1, truename
    add x1, x1, x20
    bl strcpy
    mov x0, #E4_SUBMIT
    address x1, truename
    dos 0xe4
    cbz x1, 2f
    cmp x0, #8
    b.eq queue_full
    cmp x0, #5
    b.eq denied
    bl print_error
    mov x0, #1
    leave
2:
    dos 0x4f
    b 1b
8:
    cbz x22, not_found
    mov x0, #0
    leave
not_found:
    say "File not found - "
    mov x0, x19
    bl puts
    bl crlf
    mov x0, #1
    leave
too_long:
    say "Pathname too long\r\n"
    mov x0, #1
    leave
queue_full:
    say "PRINT queue is full\r\n"
    mov x0, #2
    leave
denied:
    say "Access denied\r\n"
    mov x0, #1
    leave

// x0 = typed device name: copied into `device` without trailing blanks.
rtrim_copy:
    frame
    address x1, device
    bl strcpy
    address x0, device
    bl rtrim
    unframe

.section .rodata
name_prn: .asciz "PRN"

.section .bss
.balign 8
line1: .skip 256
line2: .skip 256
device: .skip 72
input: .skip 72
truename: .skip 128
entry: .skip 64
dta: .skip 288
