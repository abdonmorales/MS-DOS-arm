// SPDX-License-Identifier: MIT
// TICKDRV.SYS: test driver for the timer tick hooks (src/irq.S).
// DEVICE=\TICKDRV.SYS registers a tick hook through the init request's
// tick_hook_register (+88) and installs TICKS: reading it gives
// "TICKS OK" once the hook has run 20 times, otherwise "NO TICKS"
// (firmware mode has no timer interrupt). The hook also makes a DOS call
// (0Bh, console status) on every tick, as a spooler would: typed keys must
// still arrive in order and Ctrl-C must still reach the program.
.macro address reg, name
    adrp \reg, \name
    add \reg, \reg, :lo12:\name
.endm
.section .text
.global efi_main
efi_main:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    address x1, device_name
    ldr x1, [x1]
    str x1, [x0, #16]
    address x1, ticks_read
    str x1, [x0, #24]
    mov x1, #0xc0
    str x1, [x0, #40]
    ldr x1, [x0]                // dos_call
    address x2, dos_entry
    str x1, [x2]
    ldr x9, [x0, #88]           // tick_hook_register
    cbz x9, 1f
    address x0, tick_hook
    blr x9
1:
    mov x1, #0
    ldp x29, x30, [sp], #16
    ret

// x0 = tick count. Runs once per timer tick at a safe point.
tick_hook:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    address x1, hook_calls
    ldr x2, [x1]
    add x2, x2, #1
    str x2, [x1]
    address x9, dos_entry
    ldr x9, [x9]
    mov w8, #0x0b
    blr x9
    ldp x29, x30, [sp], #16
    ret

// x0 = buffer, x1 = count. One message, then end of file.
ticks_read:
    address x6, message_done
    ldr x7, [x6]
    cbz x7, 1f
    str xzr, [x6]
    mov x0, #0
    ret
1:
    address x2, no_ticks
    address x3, hook_calls
    ldr x3, [x3]
    cmp x3, #20
    b.lo 2f
    address x2, ticks_ok
2:
    mov x5, #0
3:
    cmp x5, x1
    b.hs 4f
    ldrb w7, [x2, x5]
    cbz w7, 4f
    strb w7, [x0, x5]
    add x5, x5, #1
    b 3b
4:
    mov x7, #1
    str x7, [x6]
    mov x0, x5
    ret

.section .rodata
device_name: .ascii "TICKS\0\0\0"
ticks_ok: .asciz "TICKS OK\r\n"
no_ticks: .asciz "NO TICKS\r\n"
.section .bss
.balign 8
hook_calls: .skip 8
dos_entry: .skip 8
message_done: .skip 8
