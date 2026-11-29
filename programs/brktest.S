// SPDX-License-Identifier: MIT
// BRKTEST.EXE: interrupt-driven Ctrl-C (src/irq.S) in a protected (EL0)
// program, run by `make smoke`. With no argument it spins without DOS
// calls; "loop" runs that as a child and checks termination type 1;
// "handler" installs a 23h handler that continues (it runs at EL0) and
// checks that the interrupted registers survive.
.macro address reg, name
    adrp \reg, \name
    add \reg, \reg, :lo12:\name
.endm
.macro dos fn
    mov w8, #\fn
    blr x19
.endm
.section .text
.global efi_main
efi_main:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    stp x23, x24, [sp, #-16]!
    stp x25, x26, [sp, #-16]!
    ldr x19, [x0, #24]          // DOS service
    ldr x20, [x0, #32]          // command tail
    ldrb w0, [x20]
    cmp w0, #'l'
    b.eq mode_loop
    cmp w0, #'h'
    b.eq mode_handler
    address x0, spin_message
    dos 0x09
1:
    add x0, x0, #1
    b 1b

mode_loop:
    address x0, own_name
    address x1, empty
    mov x2, #0
    dos 0x4b
    cbnz x1, fail
    dos 0x4d
    cmp x0, #0x100
    b.ne fail
    address x0, loop_message
    dos 0x09
    mov x0, #0
    b done

mode_handler:
    mov x0, #0x23
    address x1, break_continue
    dos 0x25
    address x0, handler_message
    dos 0x09
    mov x20, #0x1234
    mov x21, #0x5678
    mov x23, #-7
    mov x9, #0x4242
    mov x17, #0x1717
    fmov d16, #1.5
    fmov d3, #-2.0
    address x24, break_count
1:
    ldr x25, [x24]
    add x9, x9, #0
    cbz x25, 1b
    mov x10, sp                 // SP_EL0 must come back too
    cmp x10, x29
    b.hi fail
    mov x10, #0x1234
    cmp x20, x10
    b.ne fail
    mov x10, #0x5678
    cmp x21, x10
    b.ne fail
    cmn x23, #7
    b.ne fail
    mov x10, #0x4242
    cmp x9, x10
    b.ne fail
    mov x10, #0x1717
    cmp x17, x10
    b.ne fail
    fmov d0, #1.5
    fcmp d16, d0
    b.ne fail
    fmov d0, #-2.0
    fcmp d3, d0
    b.ne fail
    address x0, continued_message
    dos 0x09
    mov x0, #5
    dos 0x4c
fail:
    address x0, fail_message
    dos 0x09
    mov x0, #1
done:
    ldp x25, x26, [sp], #16
    ldp x23, x24, [sp], #16
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    ldp x29, x30, [sp], #16
    ret

// Ctrl-C (vector 23h), at EL0: count it, clobber what AAPCS64 allows, and
// continue (x0 = 0).
break_continue:
    adrp x9, break_count
    add x9, x9, :lo12:break_count
    ldr x10, [x9]
    add x10, x10, #1
    str x10, [x9]
    mov x17, #0
    fmov d3, #1.0
    mov x0, #0
    ret

.section .rodata
own_name: .asciz "\\BRKTEST.EXE"
empty: .asciz ""
spin_message: .asciz "SPIN>$"
loop_message: .asciz "\r\nEL0 BREAK OK\r\n$"
handler_message: .asciz "HANDLER>$"
continued_message: .asciz "\r\nEL0 HANDLER CONTINUED\r\n$"
fail_message: .asciz "\r\nBRKTEST FAIL\r\n$"
.section .bss
.balign 16
break_count: .skip 16
