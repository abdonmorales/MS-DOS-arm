// SPDX-License-Identifier: MIT
// ARM DOS extension E4h: the PRINT background spooler (MS-DOS 4.0
// src/CMD/PRINT, PRINT_R.ASM's resident part). DOS's PRINT stayed resident
// and printed from its timer and idle (INT 28h) hooks; here the engine is in
// the kernel and PRINT.EXE only queues and cancels files through E4h.
//
// The queue holds up to 32 full paths (63 characters each); entry 0 is the
// file being printed. The engine has two entry points:
//
// - print_spool_poll, for the timer tick: sends at most PRINT_CHUNK
//   buffered bytes and returns. It never touches the file system, keeps
//   AAPCS64 callee-saved registers, has its own reentrancy guard and
//   returns at once when there is nothing to print. From the tick it only
//   writes the serial UART's registers itself (uart_raw_putc, never waiting
//   for room): only when the list device is PRN rerouted to COM1 (MODE
//   LPT1=COM1) in native mode. Any other list device (a DEVICE= driver such
//   as PRINTER.SYS, CON, AUX...) may not be safe to enter from an
//   interrupt, so then the tick leaves the work to the next idle point.
// - print_spool_idle: called where DOS is idle and the file system is not in
//   use (the console input wait loop and the entry of every DOS call made
//   through dos_call). It opens, reads (in /B-sized chunks) and closes the
//   queued files, then sends a chunk through the list device's normal
//   write path.
//
// Output: tabs are expanded to 8 columns, ^Z ends a file and a form feed
// follows each file, as in DOS. A list device that takes no byte (LPT1
// redirected to a COM port without hardware) holds printing at that byte
// and sets the error flag that PRINT reports ("Errors on list device...").
.equ PRINT_MAX_QUEUE, 32
.equ PRINT_PATH, 64
.equ PRINT_MAX_BUFFER, 16384
.equ PRINT_CHUNK, 64
.equ PRINT_MSG_SIZE, 256
// print_state layout.
.equ PS_INSTALLED, 0
.equ PS_DEVICE, 8
.equ PS_QUEUE_MAX, 16
.equ PS_BUFSIZE, 24
.equ PS_COUNT, 32
.equ PS_FILE, 40
.equ PS_BUF_POS, 48
.equ PS_BUF_LEN, 56
.equ PS_MSG_POS, 64
.equ PS_MSG_LEN, 72
.equ PS_COL, 80
.equ PS_TABS, 88
.equ PS_EOF, 96
.equ PS_ERROR, 104
.equ PS_GUARD, 112
.equ PS_SIZE, 128

.section .text
// E4h: x0 = subfunction.
// 0 query: x1 = 1 to clear the error flag after reading it. x0 = 1
//   installed, x2 = files queued, x3 = error flag, x4 = queue size.
// 1 install: x1 = list device name, x2 = queue size (4-32), x3 = buffer
//   size (512-16384).
// 2 submit: x1 = full path.
// 3 cancel: x1 = full path, wildcards allowed in its last component;
//   x0 = files removed.
// 4 cancel all: x0 = files removed.
// 5 entry: x1 = index, x2 = 64-byte buffer for its path (error 18 past the
//   end).
print_services:
    cmp x0, #5
    b.hi print_bad_function
    adr x9, print_service_table
    ldrsw x10, [x9, x0, lsl #2]
    add x10, x9, x10
    br x10
.balign 4
print_service_table:
    .word print_query - print_service_table
    .word print_install - print_service_table
    .word print_submit - print_service_table
    .word print_cancel - print_service_table
    .word print_cancel_all - print_service_table
    .word print_entry - print_service_table

print_bad_function:
    mov x0, #1
    mov x1, #1
    ret

print_query:
    address x9, print_state
    ldr x0, [x9, #PS_INSTALLED]
    ldr x2, [x9, #PS_COUNT]
    ldr x3, [x9, #PS_ERROR]
    cbz x1, 1f
    str xzr, [x9, #PS_ERROR]
1:
    ldr x4, [x9, #PS_QUEUE_MAX]
    mov x1, #0
    ret

print_install:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x19, x1
    mov x20, x2
    mov x21, x3
    address x22, print_state
    ldr x9, [x22, #PS_INSTALLED]
    mov x0, #5
    cbnz x9, 9f
    mov x0, #87
    cmp x20, #4
    b.lo 9f
    cmp x20, #PRINT_MAX_QUEUE
    b.hi 9f
    cmp x21, #512
    b.lo 9f
    cmp x21, #PRINT_MAX_BUFFER
    b.hi 9f
    mov x0, x19
    bl dev_lookup
    cbz x0, 8f
    ldr x9, [x0, #DEV_ID]
    cmp x9, #DEV_CLOCK          // CLOCK$ is no list device
    b.eq 8f
    str x0, [x22, #PS_DEVICE]
    str x20, [x22, #PS_QUEUE_MAX]
    str x21, [x22, #PS_BUFSIZE]
    mov x0, #1
    str x0, [x22, #PS_INSTALLED]
    mov x0, #0
    mov x1, #0
    b 10f
8:
    mov x0, #2                  // not a device
9:
    mov x1, #1
10:
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

// The file must open now (as DOS's PRINT checked it); it is opened again
// when its turn comes.
print_submit:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x1
    address x20, print_state
    ldr x9, [x20, #PS_INSTALLED]
    mov x0, #1
    cbz x9, 9f
    mov x0, x19
    bl dev_lookup
    mov x9, x0
    mov x0, #2
    cbnz x9, 9f                 // devices cannot be printed
    // The true name now, so a relative path means the caller's directory.
    mov x0, x19
    address x1, print_scratch
    bl dos_truename
    cbnz x1, 9f
    address x19, print_scratch
    mov x0, x19
    bl strlen_k
    mov x9, x0
    mov x0, #12
    cmp x9, #(PRINT_PATH - 1)
    b.hi 9f
    ldr x9, [x20, #PS_COUNT]
    ldr x10, [x20, #PS_QUEUE_MAX]
    mov x0, #8                  // queue full
    cmp x9, x10
    b.hs 9f
    mov x0, x19
    mov x1, #0
    bl dos_open
    cbnz x1, 9f
    bl dos_close
    address x1, print_paths
    ldr x9, [x20, #PS_COUNT]
    add x1, x1, x9, lsl #6
    mov x0, x19
    bl copy_cstring
    ldr x9, [x20, #PS_COUNT]
    add x9, x9, #1
    str x9, [x20, #PS_COUNT]
    mov x0, #0
    mov x1, #0
    b 10f
9:
    mov x1, #1
10:
    ldp x19, x20, [sp], #16
    unframe

print_entry:
    address x9, print_state
    ldr x10, [x9, #PS_COUNT]
    cmp x1, x10
    b.hs 1f
    address x0, print_paths
    add x0, x0, x1, lsl #6
    mov x1, x2
    frame
    bl copy_cstring
    ldp x29, x30, [sp], #16
    mov x0, #0
    mov x1, #0
    ret
1:
    mov x0, #18
    mov x1, #1
    ret

print_cancel_all:
    frame
    stp x19, x20, [sp, #-16]!
    address x20, print_state
    ldr x19, [x20, #PS_COUNT]
    cbz x19, 1f
    mov w9, #1
    str w9, [x20, #PS_GUARD]
    bl print_drop_current
    str xzr, [x20, #PS_COUNT]
    address x0, print_all_canceled
    bl print_message
    str wzr, [x20, #PS_GUARD]
1:
    mov x0, x19
    mov x1, #0
    ldp x19, x20, [sp], #16
    unframe

// Removes every queued path matching x1: the directories equal, the last
// components matching as DOS wildcards. Cancelling the file being printed
// tells the printer.
print_cancel:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    stp x23, x24, [sp, #-16]!
    mov x0, x1
    address x1, print_scratch
    bl dos_truename
    cbnz x1, 8f
    address x19, print_scratch
    address x20, print_state
    mov w9, #1
    str w9, [x20, #PS_GUARD]
    mov x21, #0                 // index
    mov x22, #0                 // removed
1:
    ldr x9, [x20, #PS_COUNT]
    cmp x21, x9
    b.hs 6f
    address x23, print_paths
    add x23, x23, x21, lsl #6
    mov x0, x19
    mov x1, x23
    bl print_path_match
    cbz x0, 5f
    add x22, x22, #1
    cbnz x21, 3f
    // The current file: close it, and if it had started, say so on the
    // printer.
    ldr x24, [x20, #PS_FILE]
    bl print_drop_current
    cbz x24, 3f
    address x0, print_canceled_head
    bl print_message
    mov x0, x23
    bl print_message
    address x0, print_canceled_tail
    bl print_message
3:
    // Close the gap.
    ldr x9, [x20, #PS_COUNT]
    sub x9, x9, #1
    str x9, [x20, #PS_COUNT]
    mov x10, x21
4:
    cmp x10, x9
    b.hs 1b
    address x11, print_paths
    add x12, x11, x10, lsl #6
    add x13, x12, #PRINT_PATH
    mov x14, #0
41:
    ldr x15, [x13, x14]
    str x15, [x12, x14]
    add x14, x14, #8
    cmp x14, #PRINT_PATH
    b.lo 41b
    add x10, x10, #1
    b 4b
5:
    add x21, x21, #1
    b 1b
6:
    str wzr, [x20, #PS_GUARD]
    mov x0, x22
    mov x1, #0
    cbnz x22, 7f
    mov x0, #2
    mov x1, #1
7:
8:
    ldp x23, x24, [sp], #16
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

// x0 = pattern, x1 = path. Returns x0 = 1 when they match.
print_path_match:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x19, x0
    mov x20, x1
    bl print_last_component
    mov x21, x0                 // pattern name
    mov x0, x20
    bl print_last_component
    mov x22, x0                 // path name
    sub x9, x21, x19
    sub x10, x22, x20
    cmp x9, x10
    b.ne 8f
    mov x11, #0
1:
    cmp x11, x9
    b.hs 3f
    ldrb w12, [x19, x11]
    ldrb w13, [x20, x11]
    sub w14, w12, #'a'          // fold a-z only
    cmp w14, #25
    b.hi 2f
    sub w12, w12, #32
2:
    sub w14, w13, #'a'
    cmp w14, #25
    b.hi 21f
    sub w13, w13, #32
21:
    cmp w12, w13
    b.ne 8f
    add x11, x11, #1
    b 1b
3:
    mov x0, x21
    mov x1, x22
    bl wildcard_match
    cbnz x0, 9f
    // "FOO.*" also names an extensionless FOO: try the name with a '.'.
    mov x0, x22
    bl strlen_k
    cmp x0, #(PRINT_PATH - 2)
    b.hs 8f
    mov x9, x22
41:
    ldrb w10, [x9], #1
    cbz w10, 42f
    cmp w10, #'.'
    b.eq 8f
    b 41b
42:
    address x1, print_name_dot
    mov x0, x22
    bl copy_cstring
    address x1, print_name_dot
    mov x0, x22
    bl strlen_k
    address x1, print_name_dot
    mov w10, #'.'
    strb w10, [x1, x0]
    add x0, x0, #1
    strb wzr, [x1, x0]
    mov x0, x21
    bl wildcard_match
    b 9f
8:
    mov x0, #0
9:
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

// x0 = path. Returns x0 = its last component.
print_last_component:
    mov x1, x0
1:
    ldrb w2, [x1], #1
    cbz w2, 2f
    cmp w2, #'\\'
    b.eq 11f
    cmp w2, #':'
    b.ne 1b
11:
    mov x0, x1
    b 1b
2:
    ret

// Forgets the file being printed (queue entry 0 stays for the caller):
// closes it and drops what was buffered from it.
print_drop_current:
    frame
    str x19, [sp, #-16]!
    address x19, print_state
    ldr x0, [x19, #PS_FILE]
    cbz x0, 1f
    bl print_close_object
    str xzr, [x19, #PS_FILE]
1:
    str xzr, [x19, #PS_BUF_POS]
    str xzr, [x19, #PS_BUF_LEN]
    str xzr, [x19, #PS_TABS]
    str xzr, [x19, #PS_EOF]
    ldr x19, [sp], #16
    unframe

// x0 = file object opened by print_open.
print_close_object:
    frame
    str x19, [sp, #-16]!
    mov x19, x0
    ldr x3, [x0, #16]           // Close
    blr x3
    mov x0, x19
    bl sft_release
    ldr x19, [sp], #16
    unframe

// x0 = text: appended to what goes to the printer before more file data.
// What is already out is dropped from the front first; text that does not
// fit is cut.
print_message:
    address x9, print_state
    ldr x10, [x9, #PS_MSG_POS]
    ldr x11, [x9, #PS_MSG_LEN]
    address x12, print_msg
    mov x13, #0
1:
    cmp x10, x11                // move the unsent part to the front
    b.hs 11f
    ldrb w14, [x12, x10]
    strb w14, [x12, x13]
    add x10, x10, #1
    add x13, x13, #1
    b 1b
11:
    mov x11, x13
    str xzr, [x9, #PS_MSG_POS]
2:
    ldrb w13, [x0], #1
    cbz w13, 3f
    cmp x11, #PRINT_MSG_SIZE
    b.hs 3f
    strb w13, [x12, x11]
    add x11, x11, #1
    b 2b
3:
    str x11, [x9, #PS_MSG_LEN]
    ret

// x0 = NUL-terminated string. Returns x0 = length (x0-x2 only).
strlen_k:
    mov x1, x0
1:
    ldrb w2, [x1], #1
    cbnz w2, 1b
    sub x0, x1, x0
    sub x0, x0, #1
    ret

// ---------------------------------------------------------------------------
// The idle entry point: file work, then output. Preserves AAPCS64
// callee-saved registers; may clobber x0-x18.
.global print_spool_idle
print_spool_idle:
    adrp x9, print_state
    add x9, x9, :lo12:print_state
    ldr x10, [x9, #PS_COUNT]
    ldr x11, [x9, #PS_MSG_LEN]
    orr x10, x10, x11
    cbz x10, 9f
    ldr w10, [x9, #PS_GUARD]
    cbnz w10, 9f
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x9
    mov w10, #1
    str w10, [x19, #PS_GUARD]
    bl print_refill
    str wzr, [x19, #PS_GUARD]
    mov x0, #1
    bl print_drain
    ldp x19, x20, [sp], #16
    ldp x29, x30, [sp], #16
9:
    ret

// x19 = print_state. Brings the next data of the current file into the
// buffer once the last chunk has gone out; ends files and starts the next.
print_refill:
    frame
    stp x20, x21, [sp, #-16]!
    ldr x9, [x19, #PS_BUF_POS]
    ldr x10, [x19, #PS_BUF_LEN]
    cmp x9, x10
    b.lo 9f
    ldr x9, [x19, #PS_TABS]
    cbnz x9, 9f
    ldr x9, [x19, #PS_COUNT]
    cbz x9, 9f
    ldr x9, [x19, #PS_EOF]
    cbnz x9, 5f
    ldr x20, [x19, #PS_FILE]
    cbnz x20, 3f
    // Open the file at the head of the queue, outside any process: the
    // object leaves the handle table at once.
    address x0, print_paths
    mov x1, #0
    bl dos_open
    cbz x1, 2f
    cmp x0, #4                  // no free handle here: try again later
    b.eq 9f
    address x0, print_paths     // gone: say so and drop it
    bl print_message
    address x0, print_read_error
    bl print_message
    b 6f
2:
    address x9, handles
    ldr x20, [x9, x0, lsl #3]
    str xzr, [x9, x0, lsl #3]
    address x9, handle_modes
    strb wzr, [x9, x0]
    str x20, [x19, #PS_FILE]
    str xzr, [x19, #PS_COL]
3:
    ldr x9, [x19, #PS_BUFSIZE]
    sub sp, sp, #16
    str x9, [sp]
    mov x0, x20
    mov x1, sp
    address x2, print_buffer
    ldr x3, [x20, #32]          // Read
    blr x3
    ldr x21, [sp]
    add sp, sp, #16
    cbnz x0, 4f
    cbz x21, 4f
    str xzr, [x19, #PS_BUF_POS]
    str x21, [x19, #PS_BUF_LEN]
    b 9f
4:
    mov x9, #1                  // end of file (or a read error)
    str x9, [x19, #PS_EOF]
5:
    // The file is out: close it, feed the page and take the next.
    bl print_drop_current
    address x0, print_form_feed
    bl print_message
6:
    ldr x9, [x19, #PS_COUNT]
    sub x9, x9, #1
    str x9, [x19, #PS_COUNT]
    address x10, print_paths
    mov x11, #0
    lsl x12, x9, #6
7:
    cmp x11, x12
    b.hs 9f
    add x13, x10, #PRINT_PATH
    ldr x14, [x13, x11]
    str x14, [x10, x11]
    add x11, x11, #8
    b 7b
9:
    ldp x20, x21, [sp], #16
    unframe

// ---------------------------------------------------------------------------
// The timer tick's entry point: at most PRINT_CHUNK bytes, raw UART only.
.global print_spool_poll
print_spool_poll:
    mov x0, #0
// x0 = 1 from an idle point (the device's write path), 0 from the tick.
print_drain:
    adrp x9, print_state
    add x9, x9, :lo12:print_state
    ldr x10, [x9, #PS_COUNT]
    ldr x11, [x9, #PS_MSG_LEN]
    orr x10, x10, x11
    cbz x10, 9f
    ldr w10, [x9, #PS_GUARD]
    cbnz w10, 9f
    cbnz x0, 1f
    // The tick: only PRN rerouted to COM1, in native mode.
    adrp x10, platform_native
    ldr x10, [x10, :lo12:platform_native]
    cbz x10, 9f
    adrp x10, mode_lpt_table
    ldrb w10, [x10, :lo12:mode_lpt_table]
    cmp w10, #1
    b.ne 9f
    ldr x10, [x9, #PS_DEVICE]
    adrp x11, dev_objects
    add x11, x11, :lo12:dev_objects
    add x11, x11, #(DEV_PRN * DEV_OBJ_SIZE)
    cmp x10, x11
    b.ne 9f
1:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    mov x22, x0                 // 1 idle, 0 tick
    mov x19, x9
    mov w10, #1
    str w10, [x19, #PS_GUARD]
    mov x20, #PRINT_CHUNK
2:
    cbz x20, 8f
    sub x20, x20, #1
    ldr x9, [x19, #PS_MSG_POS]
    ldr x10, [x19, #PS_MSG_LEN]
    cmp x9, x10
    b.hs 4f
    address x11, print_msg
    ldrb w0, [x11, x9]
    bl print_put
    cbnz x0, 6f
    ldr x9, [x19, #PS_MSG_POS]
    add x9, x9, #1
    str x9, [x19, #PS_MSG_POS]
    ldr x10, [x19, #PS_MSG_LEN]
    cmp x9, x10
    b.lo 2b
    str xzr, [x19, #PS_MSG_POS]
    str xzr, [x19, #PS_MSG_LEN]
    str xzr, [x19, #PS_COL]
    b 2b
4:
    ldr x9, [x19, #PS_TABS]
    cbz x9, 5f
    mov w0, #' '
    bl print_put
    cbnz x0, 6f
    ldr x9, [x19, #PS_TABS]
    sub x9, x9, #1
    str x9, [x19, #PS_TABS]
    ldr x9, [x19, #PS_COL]
    add x9, x9, #1
    str x9, [x19, #PS_COL]
    b 2b
5:
    ldr x9, [x19, #PS_BUF_POS]
    ldr x10, [x19, #PS_BUF_LEN]
    cmp x9, x10
    b.hs 8f
    address x11, print_buffer
    ldrb w21, [x11, x9]
    cmp w21, #26                // ^Z ends the text
    b.ne 51f
    str x9, [x19, #PS_BUF_LEN]
    mov x9, #1
    str x9, [x19, #PS_EOF]
    b 8f
51:
    cmp w21, #9
    b.ne 52f
    add x9, x9, #1
    str x9, [x19, #PS_BUF_POS]
    ldr x9, [x19, #PS_COL]
    and x9, x9, #7
    mov x10, #8
    sub x10, x10, x9
    str x10, [x19, #PS_TABS]
    b 2b
52:
    mov w0, w21
    bl print_put
    cbnz x0, 6f
    ldr x9, [x19, #PS_BUF_POS]
    add x9, x9, #1
    str x9, [x19, #PS_BUF_POS]
    ldr x9, [x19, #PS_COL]
    add x9, x9, #1
    cmp w21, #13
    b.eq 53f
    cmp w21, #12
    b.eq 53f
    cmp w21, #8
    b.ne 54f
    subs x9, x9, #2
    csel x9, x9, xzr, pl
    b 54f
53:
    mov x9, #0
54:
    cmp w21, #10
    b.ne 55f
    sub x9, x9, #1              // line feed: the column stays
55:
    str x9, [x19, #PS_COL]
    b 2b
6:
    cmp x0, #2                  // the UART is busy: try at the next tick
    b.eq 8f
    mov x9, #1                  // the device took nothing: hold and report
    str x9, [x19, #PS_ERROR]
8:
    str wzr, [x19, #PS_GUARD]
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
9:
    ret

// w0 = byte to the list device, x22 = 1 idle / 0 tick. Returns x0 = 0
// sent, 1 not taken, 2 no room in the UART's FIFO now (tick only).
print_put:
    cbnz x22, 1f
    mov x1, #1                  // the tick never waits
    stp x29, x30, [sp, #-16]!
    bl uart_raw_putc
    ldp x29, x30, [sp], #16
    lsl x0, x0, #1
    cbnz x0, 2f
    adrp x9, print_state
    add x9, x9, :lo12:print_state
    str xzr, [x9, #PS_ERROR]
2:
    ret
1:
    frame
    sub sp, sp, #16
    strb w0, [sp]
    address x9, print_state
    ldr x0, [x9, #PS_DEVICE]
    mov x1, sp
    mov x2, #1
    bl dev_write
    cmp x0, #1
    cset x0, ne
    cbnz x0, 1f
    address x9, print_state     // the device works again
    str xzr, [x9, #PS_ERROR]
1:
    add sp, sp, #16
    unframe

.section .rodata
print_form_feed: .asciz "\f"
print_canceled_head: .asciz "\r\n\nFile "
print_canceled_tail: .asciz " canceled by operator\r\n\f"
print_all_canceled: .asciz "\r\n\nAll files canceled by operator\r\n\f"
print_read_error: .asciz " error reading file\r\n\f"


.section .bss
.balign 16
print_state: .skip PS_SIZE
print_paths: .skip PRINT_MAX_QUEUE * PRINT_PATH
print_msg: .skip PRINT_MSG_SIZE
print_scratch: .skip 128
print_name_dot: .skip PRINT_PATH
print_buffer: .skip PRINT_MAX_BUFFER
