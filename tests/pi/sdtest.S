// SPDX-License-Identifier: MIT
// Bare-metal check of src/sdhci.S, run by `make pi-test` and `make
// pi4-test` (tools/pi_test.py). Assembled once per board (BOARD = 3 for
// QEMU raspi3b, 4 for raspi4b, 0 for xlnx-zcu102, a generic SDHCI whose
// capabilities advertise SDMA and ADMA2, which QEMU's Pi models do not).
//
// Initialise the card, read the MBR, then for each DMA mode the controller
// allows (ADMA2, SDMA, PIO; the Pi models only reach PIO): write 300
// sectors in one call (two commands), read them back, write and read 5
// sectors through an unaligned buffer (the bounce path), checksum the first
// 2048 sectors of the partition in one call and again one sector at a time
// (the read-ahead window). The host checks the written sectors in the card
// image and the checksums against the pristine image.
.macro address reg, name
    adrp \reg, \name
    add \reg, \reg, :lo12:\name
.endm
.macro say text
    .pushsection .rodata
9876:
    .asciz "\text"
    .popsection
    address x0, 9876b
    bl print
.endm
.macro li reg, value
    movz \reg, #((\value) & 0xffff)
    movk \reg, #(((\value) >> 16) & 0xffff), lsl #16
.endm

.ifndef BOARD
.equ BOARD, 3
.endif
.if BOARD == 3
.equ PERI, 0x3f000000
.equ EMMC, PERI + 0x300000      // Arasan
.equ SD_FLAGS, 1                // SD_F_GPIO
.equ BUS_OFFSET, 0xc0000000     // VideoCore bus alias of ARM RAM
.equ DMA_LIMIT, 0x3f000000
.elseif BOARD == 4
.equ PERI, 0xfe000000
.equ EMMC, PERI + 0x340000      // EMMC2
.equ SD_FLAGS, 2                // SD_F_CD
.equ BUS_OFFSET, 0
.equ DMA_LIMIT, 0x40000000
.else
.equ EMMC, 0xff160000           // ZynqMP SD0
.equ SD_FLAGS, 0
.equ BUS_OFFSET, 0
.equ DMA_LIMIT, 0x80000000
.endif
.if BOARD
.equ PL011, PERI + 0x201000
.equ MINI_UART, PERI + 0x215040
.equ MAILBOX, PERI + 0xb880
.endif
.equ PART, 2048                 // first partition sector of the test image
.equ WRITE_BASE, 256            // free sectors before the partition
.equ BIG, 300
.equ SMALL, 5
.equ SUM_SECTORS, 2048
.equ AREA_BYTES, 0x15000        // descriptors, read-ahead, 64 KiB bounce

.section .text.boot
.global _start
_start:
    mrs x0, mpidr_el1
    and x0, x0, #3
    cbnz x0, halt
    li x0, 0x80000
    mov sp, x0
.if BOARD
    li x1, PL011                // PL011 on: 8 bits, FIFO, transmit/receive
    str wzr, [x1, #0x30]
    mov w2, #0x70
    str w2, [x1, #0x2c]
    mov w2, #0x301
    str w2, [x1, #0x30]
.endif
    say "SDTEST start\r\n"
    mov x1, #0                  // base clock: from the capabilities
.if BOARD == 4
    // Pi 4: the EMMC2 clock comes from the firmware (clock id 12); keep
    // it only when plausible, else 100 MHz.
    li x0, MAILBOX
    address x1, mbox
    mov x2, #12
    bl sd_mbox_clock
    mov x19, x0
    say "mailbox EMMC2 clock "
    mov x0, x19
    bl put_hex32
    say "\r\n"
    mov x1, x19
    li x2, 1000000
    cmp x1, x2
    b.lo 1f
    li x2, 300000000
    cmp x1, x2
    b.ls 2f
1:
    li x1, 100000000
2:
.endif
    li x0, EMMC
    mov x2, #SD_FLAGS
    bl sd_init
    cbz x0, 1f
    mov x19, x0
    say "SDTEST FAIL init step "
    add x0, x19, #'0'
    bl putc
    b halt
1:
    address x9, sd_block_addressing
    ldr x0, [x9]
    cbz x0, 11f
    say "card: block addressed\r\n"
11:
    say "card capacity "
    address x9, sd_capacity
    ldr x0, [x9]
    bl put_hex32
    say " sectors\r\n"
    // The bulk read's first 128 KiB run must cross a 512 KiB boundary, so
    // SDMA has to pause and be resumed (tools/pi_test.py insists on it).
    address x0, big
    li x1, 0x1ffff
    add x1, x0, x1
    eor x0, x0, x1
    lsr x0, x0, #19
    cmp x0, #0
    cset x19, ne
    say "bulk buffer crosses 512 KiB: "
    add x0, x19, #'0'
    bl putc
    say "\r\n"
    mov x0, #0                  // MBR (PIO: no DMA set up yet)
    mov x1, #1
    address x2, buffer
    mov x3, #0
    bl sd_rw
    cbnz x0, fail_read
    address x2, buffer
    ldrb w3, [x2, #510]
    ldrb w4, [x2, #511]
    cmp w3, #0x55
    b.ne fail_mbr
    cmp w4, #0xaa
    b.ne fail_mbr
    say "MBR signature 55AA, partition type "
    address x2, buffer
    ldrb w0, [x2, #0x1c2]
    bl put_hex8
    say "\r\n"
    mov x20, #2                 // pass: highest mode allowed, 2 = ADMA2
pass:
    address x0, area
    li x1, AREA_BYTES
    li x2, BUS_OFFSET
    li x3, DMA_LIMIT
    mov x4, x20
    bl sd_dma_setup
    mov x21, x0
    say "pass "
    add x0, x20, #'0'
    bl putc
    say ": dma mode "
    add x0, x21, #'0'
    bl putc
    say "\r\n"
    // Pattern for this pass: byte i = (7i) ^ (i >> 9) ^ seed.
    address x2, pattern
    mov w5, #0x35
    mul w5, w5, w20
    mov x3, #0
2:
    mov w4, #7
    mul w4, w4, w3
    eor w4, w4, w3, lsr #9
    eor w4, w4, w5
    strb w4, [x2, x3]
    add x3, x3, #1
    li x6, (BIG + SMALL) * 512
    cmp x3, x6
    b.lo 2b
    // 300 sectors from an aligned buffer: DMA straight, two commands.
    mov x22, #512
    mul x22, x22, x20
    add x22, x22, #WRITE_BASE   // this pass's sectors
    mov x0, x22
    mov x1, #BIG
    address x2, pattern
    mov x3, #1
    bl sd_rw
    cbnz x0, fail_write
    address x0, readback
    li x1, BIG * 512
    bl clear
    mov x0, x22
    mov x1, #BIG
    address x2, readback
    mov x3, #0
    bl sd_rw
    cbnz x0, fail_read
    address x0, pattern
    address x1, readback
    li x2, BIG * 512
    bl compare
    cbnz x0, fail_compare
    say "  300-sector write/read-back matches\r\n"
    // 5 sectors through buffers 8 bytes off a cache line: the bounce path.
    address x0, pattern
    li x1, BIG * 512
    add x0, x0, x1
    address x1, unaligned
    add x1, x1, #8
    li x2, SMALL * 512
    bl copy
    add x0, x22, #BIG
    mov x1, #SMALL
    address x2, unaligned
    add x2, x2, #8
    mov x3, #1
    bl sd_rw
    cbnz x0, fail_write
    address x0, readback
    add x0, x0, #8
    li x1, SMALL * 512
    bl clear
    add x0, x22, #BIG
    mov x1, #SMALL
    address x2, readback
    add x2, x2, #8
    mov x3, #0
    bl sd_rw
    cbnz x0, fail_read
    address x0, unaligned
    add x0, x0, #8
    address x1, readback
    add x1, x1, #8
    li x2, SMALL * 512
    bl compare
    cbnz x0, fail_compare
    say "  5-sector unaligned write/read-back matches\r\n"
    // Read-ahead coherence: read sector S (with DMA this fills the window
    // S..S+31), write S+1, read S+1: the write must have dropped the window.
    add x0, x22, #400
    mov x1, #1
    address x2, readback
    mov x3, #0
    bl sd_rw
    cbnz x0, fail_read
    add x0, x22, #401
    mov x1, #1
    address x2, pattern
    mov x3, #1
    bl sd_rw
    cbnz x0, fail_write
    address x0, readback
    li x1, 512
    bl clear
    add x0, x22, #401
    mov x1, #1
    address x2, readback
    mov x3, #0
    bl sd_rw
    cbnz x0, fail_read
    address x0, pattern
    address x1, readback
    li x2, 512
    bl compare
    cbnz x0, fail_compare
    say "  read/write/read of a cached sector is coherent\r\n"
    // The card's last sector: read-ahead must stop at the capacity, and a
    // DMA mode must survive it.
    address x9, sd_capacity
    ldr x0, [x9]
    cbz x0, fail_capacity
    sub x0, x0, #1
    mov x1, #1
    address x2, readback
    mov x3, #0
    bl sd_rw
    cbnz x0, fail_read
    address x9, sd_dma_mode
    ldr x0, [x9]
    cmp x0, x21
    b.ne fail_demoted
    address x0, readback
    li x1, 512
    bl checksum
    mov x19, x0
    say "  last sector checksum "
    mov x0, x19
    bl put_hex32
    say "\r\n"
    // The partition's first 2048 sectors in one call ...
    li x0, PART
    li x1, SUM_SECTORS
    address x2, big
    mov x3, #0
    bl sd_rw
    cbnz x0, fail_read
    address x0, big
    li x1, SUM_SECTORS * 512
    bl checksum
    mov x23, x0
    say "  bulk checksum "
    mov x0, x23
    bl put_hex32
    say "\r\n"
    // ... and one sector at a time, through the read-ahead window.
    address x0, big
    li x1, SUM_SECTORS * 512
    bl clear
    mov x24, #0
3:
    li x0, PART
    add x0, x0, x24
    mov x1, #1
    address x2, big
    add x2, x2, x24, lsl #9
    mov x3, #0
    bl sd_rw
    cbnz x0, fail_read
    add x24, x24, #1
    cmp x24, #SUM_SECTORS
    b.lo 3b
    address x0, big
    li x1, SUM_SECTORS * 512
    bl checksum
    cmp x0, x23
    b.ne fail_sum
    say "  sector-by-sector checksum matches\r\n"
    subs x20, x20, #1
    b.hs pass
.if BOARD
    mov x0, #'M'
    bl mini_putc
    mov x0, #'U'
    bl mini_putc
    mov x0, #' '
    bl mini_putc
    mov x0, #'O'
    bl mini_putc
    mov x0, #'K'
    bl mini_putc
    mov x0, #'\n'
    bl mini_putc
    // The kernel's raw checkpoint output (src/dbguart.S) on both UARTs.
    movz x0, #(PL011 & 0xffff)
    movk x0, #(PL011 >> 16), lsl #16
    mov x1, #0
    bl dbg_check_line
    movz x0, #(MINI_UART & 0xffff)
    movk x0, #(MINI_UART >> 16), lsl #16
    mov x1, #1
    bl dbg_check_line
.endif
    say "SDTEST PASS\r\n"
halt:
    wfe
    b halt
fail_read:
    say "SDTEST FAIL read\r\n"
    b halt
fail_write:
    say "SDTEST FAIL write\r\n"
    b halt
fail_mbr:
    say "SDTEST FAIL MBR signature\r\n"
    b halt
fail_compare:
    say "SDTEST FAIL compare\r\n"
    b halt
fail_capacity:
    say "SDTEST FAIL no capacity from the CSD\r\n"
    b halt
fail_demoted:
    say "SDTEST FAIL DMA mode dropped\r\n"
    b halt
fail_sum:
    say "SDTEST FAIL checksum\r\n"
    b halt

// x0 = buffer, x1 = bytes (multiple of 8): fill with F0h.
clear:
    mov x2, #0xf0f0f0f0f0f0f0f0
1:
    str x2, [x0], #8
    subs x1, x1, #8
    b.ne 1b
    ret

// x0 = source, x1 = destination, x2 = bytes (multiple of 8).
copy:
    ldr x3, [x0], #8
    str x3, [x1], #8
    subs x2, x2, #8
    b.ne copy
    ret

// x0, x1 = buffers, x2 = bytes (multiple of 8). Returns x0 = 0 if equal.
compare:
    ldr x3, [x0], #8
    ldr x4, [x1], #8
    cmp x3, x4
    b.ne 1f
    subs x2, x2, #8
    b.ne compare
    mov x0, #0
    ret
1:
    mov x0, #1
    ret

// x0 = buffer, x1 = bytes (multiple of 4). Returns x0 = the 32-bit
// checksum s = rotl(s, 5) ^ word over little-endian words, s0 = 0
// (tools/pi_test.py computes the same).
checksum:
    mov w2, #0
1:
    ldr w3, [x0], #4
    ror w2, w2, #27
    eor w2, w2, w3
    subs x1, x1, #4
    b.ne 1b
    mov x0, x2
    ret

// x0 = string.
print:
    mov x7, x30
    mov x6, x0
1:
    ldrb w0, [x6], #1
    cbz w0, 2f
    bl putc
    b 1b
2:
    br x7

.if BOARD
// w0 = byte to the PL011.
putc:
    li x1, PL011
1:
    ldr w2, [x1, #0x18]
    tbnz w2, #5, 1b
    str w0, [x1]
    ret

// w0 = byte to the mini UART (8250 layout, 4-byte registers).
mini_putc:
    li x1, MINI_UART
1:
    ldr w2, [x1, #0x14]
    tbz w2, #5, 1b
    str w0, [x1]
    ret
.else
// w0 = byte, by semihosting SYS_WRITEC (no UART needed).
putc:
    address x1, putc_byte
    strb w0, [x1]
    mov w0, #3
    hlt #0xf000
    ret
.endif

// w0 = word: eight hex digits.
put_hex32:
    mov x9, x30
    mov x10, x0
    mov x11, #28
1:
    lsr x0, x10, x11
    and x0, x0, #15
    bl hex_digit
    subs x11, x11, #4
    b.hs 1b
    br x9

// w0 = byte: two hex digits.
put_hex8:
    mov x8, x30
    mov x5, x0
    ubfx x0, x5, #4, #4
    bl hex_digit
    and x0, x5, #15
    bl hex_digit
    br x8
hex_digit:
    cmp x0, #10
    add x1, x0, #'0'
    add x2, x0, #('A' - 10)
    csel x0, x1, x2, lo
    b putc

// x0 = UART base, x1 = type: one checkpoint line, as the kernel prints it.
dbg_check_line:
    mov x10, x30                // dbg_uart_* clobber x2-x8
    address x2, dbg_check_text
    bl dbg_uart_puts
    movz x2, #0xc3c3
    movk x2, #0xa5a5, lsl #16
    bl dbg_uart_hex
    address x2, dbg_check_crlf
    bl dbg_uart_puts
    br x10

.include "src/sdhci.S"
.include "src/dbguart.S"

.section .rodata
dbg_check_text: .asciz "ARMDOS: sdhci init ok, raw UART check="
dbg_check_crlf: .asciz "\r\n"

.section .bss
.balign 4096
area: .skip AREA_BYTES
.balign 64
mbox: .skip 64
buffer: .skip 512
putc_byte: .skip 8
.balign 64
pattern: .skip (BIG + SMALL) * 512
.balign 64
readback: .skip BIG * 512 + 64
.balign 64
unaligned: .skip SMALL * 512 + 64
.balign 64
big: .skip SUM_SECTORS * 512
