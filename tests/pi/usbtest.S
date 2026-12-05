// SPDX-License-Identifier: MIT
// Bare-metal check of the DWC2 host driver (src/dwc2.S) and the USB core
// (src/usb.S) on QEMU's raspi3b model, run by `make usb-test`: enumerate
// through the hub QEMU puts on the root port, read and write a USB disk at
// the block level, then echo what is typed on the USB keyboard (driven by
// the QEMU monitor's sendkey). Output goes to the PL011.
.set USB_STANDALONE, 1
.macro address reg, name
    adrp \reg, \name
    add \reg, \reg, :lo12:\name
.endm
.macro frame
    stp x29, x30, [sp, #-16]!
    mov x29, sp
.endm
.macro unframe
    ldp x29, x30, [sp], #16
    ret
.endm
.macro ldv reg, sym
    adrp \reg, \sym
    ldr \reg, [\reg, :lo12:\sym]
.endm
.macro stv reg, sym, tmp
    adrp \tmp, \sym
    str \reg, [\tmp, :lo12:\sym]
.endm
.macro enter
    stp x29, x30, [sp, #-96]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
.endm
.macro leave
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #96
    ret
.endm
.macro say text
    .pushsection .rodata
9876:
    .asciz "\text"
    .popsection
    address x0, 9876b
    bl usb_puts
.endm
.equ PL011, 0x3f201000

// The drivers first: usb.S defines macros the test uses (usb_imm).
.include "src/usb.S"
.include "src/dwc2.S"

.section .text.boot
.global _start
_start:
    mrs x0, mpidr_el1
    and x0, x0, #3
    cbnz x0, halt
    mov x0, #0x80000
    mov sp, x0
    movz x1, #(PL011 & 0xffff)
    movk x1, #(PL011 >> 16), lsl #16
    str wzr, [x1, #0x30]
    mov w2, #0x70
    str w2, [x1, #0x2c]
    mov w2, #0x301
    str w2, [x1, #0x30]
    say "USBTEST start\r\n"
    address x0, dma_pool
    stv x0, usb_dma_base, x2
    stv x0, usb_dma_next, x2
    add x0, x0, #(USB_DMA_PAGES * 4096)
    stv x0, usb_dma_end, x2
    bl usb_core_init
    cbnz x0, fail_core
    bl dwc2_init
    cbnz x0, fail_init
    ldv x0, usb_kbd_dev
    cbz x0, fail_kbd
    ldv x0, usb_msc_sectors
    cbz x0, fail_msc
    // Block level: MBR, then sectors 100-103 written and read back.
    mov x0, #0
    mov x1, #1
    address x2, buffer
    mov w3, #0
    bl usb_msc_rw
    cbnz x0, fail_read
    address x2, buffer
    ldrb w3, [x2, #510]
    ldrb w4, [x2, #511]
    cmp w3, #0x55
    b.ne fail_mbr
    cmp w4, #0xaa
    b.ne fail_mbr
    address x2, pattern
    mov x3, #0
1:
    mov w4, #0xa5
    eor w4, w4, w3
    add w4, w4, w3, lsr #9
    strb w4, [x2, x3]
    add x3, x3, #1
    cmp x3, #2048
    b.lo 1b
    mov x0, #100
    mov x1, #4
    address x2, pattern
    mov w3, #1
    bl usb_msc_rw
    cbnz x0, fail_write
    mov x0, #100
    mov x1, #4
    address x2, readback
    mov w3, #0
    bl usb_msc_rw
    cbnz x0, fail_read
    address x2, pattern
    address x3, readback
    mov x4, #0
2:
    ldrb w5, [x2, x4]
    ldrb w6, [x3, x4]
    cmp w5, w6
    b.ne fail_compare
    add x4, x4, #1
    cmp x4, #2048
    b.lo 2b
    say "disk: 4-sector write/read-back matches\r\nUSBTEST READY\r\n"
    // Keyboard: collect a line (bounded: about 60 s).
    usb_imm x0, 60000000
    bl usb_deadline
    mov x19, x0
    address x20, line
    mov x21, #0
3:
    bl usb_poll_key
    cbz x0, 4f
    cmp x0, #13
    b.eq 5f
    cmp x21, #60
    b.hs 3b
    strb w0, [x20, x21]
    add x21, x21, #1
    b 3b
4:
    mov x0, x19
    bl usb_expired
    cbz x0, 3b
    say "USBTEST FAIL no keyboard input\r\n"
    b halt
5:
    strb wzr, [x20, x21]
    say "KEYS:"
    address x0, line
    bl usb_puts
    say "\r\nUSBTEST PASS\r\n"
halt:
    wfe
    b halt
fail_core:
    say "USBTEST FAIL core\r\n"
    b halt
fail_init:
    say "USBTEST FAIL controller\r\n"
    b halt
fail_kbd:
    say "USBTEST FAIL no keyboard\r\n"
    b halt
fail_msc:
    say "USBTEST FAIL no disk\r\n"
    b halt
fail_read:
    say "USBTEST FAIL read\r\n"
    b halt
fail_write:
    say "USBTEST FAIL write\r\n"
    b halt
fail_mbr:
    say "USBTEST FAIL MBR signature\r\n"
    b halt
fail_compare:
    say "USBTEST FAIL compare\r\n"
    b halt

// x0 = string.
usb_puts:
    mov x7, x30
    mov x6, x0
1:
    ldrb w0, [x6], #1
    cbz w0, 2f
    bl usb_putc
    b 1b
2:
    br x7

// w0 = byte to the PL011. Uses x1, x2.
usb_putc:
    movz x1, #(PL011 & 0xffff)
    movk x1, #(PL011 >> 16), lsl #16
1:
    ldr w2, [x1, #0x18]
    tbnz w2, #5, 1b
    str w0, [x1]
    ret


.section .bss
.balign 4096
dma_pool: .skip USB_DMA_PAGES * 4096
buffer: .skip 512
pattern: .skip 2048
readback: .skip 2048
line: .skip 64
