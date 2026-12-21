// SPDX-License-Identifier: MIT
// SD Host Controller (SDHCI 2.0/3.0) driver for the Raspberry Pi SD slot:
// the Pi 3's Arasan EMMC controller (BCM2837, 3F300000h) and the Pi 4's
// EMMC2 (BCM2711, FE340000h). The controller base, its base clock and the
// board quirks are parameters of sd_init, so the same code also runs on any
// standard SDHCI (the DMA test uses QEMU's xlnx-zcu102).
//
// Card initialisation, then multi-block transfers (CMD18/CMD25 with
// auto-CMD12) by ADMA2 or SDMA when the capabilities advertise them and a
// self-test agrees, otherwise by PIO. A DMA transfer that fails where its
// PIO retry works drops the driver to PIO for good; a failed multi-block
// PIO transfer is retried a block at a time. With DMA, small reads go
// through a 16 KiB read-ahead window (never past the card's capacity from
// the CSD), so the FAT layer's one-sector reads of a file become one
// multi-block read. The DMA self-test only reads: writing a scratch sector
// on a user's card is not safe, so DMA writes are first proven by use.
//
// The BCM2835 wrapper only takes 32-bit register writes, so every access
// here is a 32-bit read-modify-write. One data line and a clock of at most
// 25 MHz at 3.3 V keep it within every card's limits (no UHS, no 1.8 V).
// Shared by the kernel (platform.S) and the bare-metal tests (tests/pi).
.equ SD_SDMA_ADDR, 0x00
.equ SD_BLOCK_CNT, 0x04         // block size 0-11, SDMA boundary 12-14, count 16-31
.equ SD_ARG1, 0x08
.equ SD_CMD_TM, 0x0c
.equ SD_RESP0, 0x10
.equ SD_DATA, 0x20
.equ SD_STATUS, 0x24
.equ SD_CONTROL0, 0x28          // host control 1, power, block gap, wakeup
.equ SD_CONTROL1, 0x2c          // clock, timeout, software reset
.equ SD_INTERRUPT, 0x30
.equ SD_IRPT_MASK, 0x34
.equ SD_IRPT_EN, 0x38
.equ SD_CAPS, 0x40
.equ SD_ADMA_ADDR, 0x58
.equ SD_ADMA_ADDR_HI, 0x5c
.equ SD_VERSION, 0xfc
.equ SD_INT_CMD_DONE, 1
.equ SD_INT_DATA_DONE, 2
.equ SD_INT_DMA, 8
.equ SD_INT_WRITE_READY, 0x10
.equ SD_INT_READ_READY, 0x20
.equ SD_INT_ERROR, 0x8000
// Command register flags (bits 16-21 of SD_CMD_TM).
.equ SD_R_NONE, 0
.equ SD_R2, 0x09                // 136 bits, CRC
.equ SD_R3, 0x02                // 48 bits, no CRC
.equ SD_R1, 0x1a                // 48 bits, CRC, index
.equ SD_R1B, 0x1b               // ... and busy
.equ SD_DATA_PRESENT, 0x20
// Transfer mode (bits 0-15 of SD_CMD_TM).
.equ SD_TM_DMA, 0x01
.equ SD_TM_BLKCNT, 0x02
.equ SD_TM_ACMD12, 0x04
.equ SD_TM_READ, 0x10
.equ SD_TM_MULTI, 0x20
.equ SD_ASSUMED_BASE, 250000000 // when neither caller nor capabilities give a clock
.equ SD_POLL, 0x2000000
// sd_init flags.
.equ SD_F_GPIO, 1               // Pi 3: route GPIO 48-53 to this controller
.equ SD_F_CD, 2                 // no card-detect line (Pi 4): force "present"
// sd_dma_mode.
.equ SD_PIO, 0
.equ SD_SDMA, 1
.equ SD_ADMA2, 2
.equ SD_MAX_RUN, 256            // sectors per command (128 KiB)
.equ SD_DESC_BYTES, 0x8000      // bytes per ADMA2 descriptor
.equ SD_RA_SECTORS, 32          // read-ahead window
// The DMA area given to sd_dma_setup: descriptor table, read-ahead window,
// then the bounce buffer for caller buffers DMA cannot reach.
.equ SD_AREA_RA, 0x1000
.equ SD_AREA_BOUNCE, SD_AREA_RA + SD_RA_SECTORS * 512
.equ SD_AREA_MIN, SD_AREA_BOUNCE + 4 * 512

// After a failed command or transfer the CMD and DAT circuits must be
// reset (CONTROL1 bits 25, 26) before the next command. x10 = base.
.macro sd_reset_lines
    ldr w4, [x10, #SD_CONTROL1]
    orr w4, w4, #(6 << 24)
    str w4, [x10, #SD_CONTROL1]
    mov x3, #SD_POLL
9876:
    ldr w4, [x10, #SD_CONTROL1]
    tst w4, #(6 << 24)
    b.eq 9877f
    subs x3, x3, #1
    b.ne 9876b
9877:
    mov w4, #-1
    str w4, [x10, #SD_INTERRUPT]
.endm

.section .text

// x0 = controller base, x1 = base clock in Hz (0: from the capabilities),
// x2 = SD_F_* flags. Returns x0 = 0 when a card is ready, or the step that
// failed (1 reset, 2 clock, 3 CMD0, 4 ACMD41, 5 CMD2/3, 6 CMD7, 7 CMD16,
// 8 data clock). Leaves the driver in PIO mode (see sd_dma_setup).
// Uses x0-x15 only; no stack.
sd_init:
    mov x15, x30
    address x9, sd_base
    str x0, [x9]
    str x1, [x9, #(sd_base_clock - sd_base)]
    str x2, [x9, #(sd_flags - sd_base)]
    str xzr, [x9, #(sd_dma_mode - sd_base)]
    str xzr, [x9, #(sd_ra_count - sd_base)]
    mov x10, x0
    tbz x2, #0, 2f              // SD_F_GPIO
    // Pi 3: the card slot (GPIO 48-53) goes to this controller: ALT3, with
    // pull-ups on CMD and DAT0-3. Firmware may have given it to SDHost.
    // The Pi 4's EMMC2 has its own pins and needs none of this.
    sub x9, x10, #0x100000      // GPIO block, 1 MB below the EMMC
    ldr w1, [x9, #0x10]         // GPFSEL4: pins 48, 49
    mov w2, #(0x3f << 24)
    orr w1, w1, w2
    str w1, [x9, #0x10]
    ldr w1, [x9, #0x14]         // GPFSEL5: pins 50-53
    mov w2, #0xfff
    orr w1, w1, w2
    str w1, [x9, #0x14]
    mov w1, #2                  // GPPUD: pull up
    str w1, [x9, #0x94]
    mov x2, #300
1:
    subs x2, x2, #1
    b.ne 1b
    mov w1, #(0x1f << 17)       // GPPUDCLK1: pins 49-53
    str w1, [x9, #0x9c]
    mov x2, #300
1:
    subs x2, x2, #1
    b.ne 1b
    str wzr, [x9, #0x94]
    str wzr, [x9, #0x9c]
2:
    ldr w1, [x10, #SD_CONTROL1] // reset the whole controller
    orr w1, w1, #(1 << 24)
    str w1, [x10, #SD_CONTROL1]
    mov x2, #SD_POLL
1:
    ldr w1, [x10, #SD_CONTROL1]
    tst w1, #(7 << 24)
    b.eq 2f
    subs x2, x2, #1
    b.ne 1b
    mov x0, #1
    br x15
2:
    // 3.3 V selected first, then bus power on (the spec's order), SDMA
    // selected, 1-bit bus. Without a card-detect line the CD test bits
    // (6, 7) report a card so the controller will talk to it.
    mov w1, #0x0e00
    address x9, sd_flags
    ldr x2, [x9]
    tbz x2, #1, 21f             // SD_F_CD
    orr w1, w1, #0xc0
21:
    str w1, [x10, #SD_CONTROL0]
    orr w1, w1, #0x100
    str w1, [x10, #SD_CONTROL0]
    movz x0, #(400000 & 0xffff) // identification clock
    movk x0, #(400000 >> 16), lsl #16
    bl sd_clock
    cbz x0, 3f
    mov x0, #2
    br x15
3:
    mov w1, #-1
    str w1, [x10, #SD_IRPT_MASK] // every status bit visible, no interrupts
    str wzr, [x10, #SD_IRPT_EN]
    str w1, [x10, #SD_INTERRUPT]
    mov x0, #0x20000
4:
    subs x0, x0, #1             // let the card power up (74+ clocks)
    b.ne 4b
    mov x0, #0                  // CMD0: idle
    mov x1, #0
    mov x2, #SD_R_NONE
    bl sd_command
    cbz x0, 5f
    mov x0, #3
    br x15
5:
    mov x0, #8                  // CMD8: 2.7-3.6 V, check pattern AAh
    mov x1, #0x1aa
    mov x2, #SD_R1
    bl sd_command
    mov x13, #0                 // HCS: only for version 2 cards
    cbnz x0, 6f
    and w1, w1, #0xfff
    cmp w1, #0x1aa
    b.ne 6f
    mov x13, #(1 << 30)
6:
    mov x14, #2000              // ACMD41 until the card is no longer busy
7:
    mov x0, #55
    mov x1, #0
    mov x2, #SD_R1
    bl sd_command
    cbnz x0, 8f
    mov x0, #41
    mov x1, #0xff8000           // 2.7-3.6 V; S18R stays 0: no 1.8 V switch
    orr x1, x1, x13
    mov x2, #SD_R3
    bl sd_command
    cbnz x0, 8f
    tbnz w1, #31, 9f
    mov x0, #0x10000
71:
    subs x0, x0, #1
    b.ne 71b
    subs x14, x14, #1
    b.ne 7b
8:
    mov x0, #4
    br x15
9:
    ubfx x1, x1, #30, #1        // CCS: block-addressed (SDHC/SDXC)
    address x9, sd_block_addressing
    str x1, [x9]
    mov x0, #2                  // CMD2: CID
    mov x1, #0
    mov x2, #SD_R2
    bl sd_command
    cbnz x0, 10f
    mov x0, #3                  // CMD3: relative card address
    mov x1, #0
    mov x2, #SD_R1
    bl sd_command
    cbz x0, 11f
10:
    mov x0, #5
    br x15
11:
    lsr w1, w1, #16
    lsl w1, w1, #16
    address x9, sd_rca
    str x1, [x9]
    // CMD9: the CSD, for the capacity (read-ahead must stop at the end of
    // the card). The R2 response sits in RESP0-3 without its CRC byte, so
    // CSD bit n is response bit n - 8. Unknown capacity stays 0.
    mov x0, #9
    mov x2, #SD_R2
    bl sd_command
    mov x8, #0
    cbnz x0, 112f
    ldr w2, [x10, #SD_RESP0]
    ldr w3, [x10, #(SD_RESP0 + 4)]
    orr x2, x2, x3, lsl #32     // response bits 0-63
    ldr w3, [x10, #(SD_RESP0 + 8)]
    ldr w4, [x10, #(SD_RESP0 + 12)]
    orr x3, x3, x4, lsl #32     // response bits 64-127
    ubfx x4, x3, #54, #2        // CSD_STRUCTURE (CSD 127:126)
    cmp x4, #1
    b.hi 112f
    b.lo 111f
    ubfx x8, x2, #40, #22       // version 2: C_SIZE (CSD 69:48)
    add x8, x8, #1
    lsl x8, x8, #10             // (C_SIZE + 1) * 512 KiB
    b 112f
111:
    lsr x5, x2, #54             // version 1: C_SIZE (CSD 73:62)
    and x6, x3, #3
    orr x5, x5, x6, lsl #10
    ubfx x6, x2, #39, #3        // C_SIZE_MULT (CSD 49:47)
    ubfx x7, x3, #8, #4         // READ_BL_LEN (CSD 83:80)
    add x5, x5, #1
    add x6, x6, x7
    add x6, x6, #2
    lsl x8, x5, x6              // bytes
    lsr x8, x8, #9
112:
    address x9, sd_capacity
    str x8, [x9]
    address x9, sd_rca
    ldr x1, [x9]
    mov x0, #7                  // CMD7: select
    mov x2, #SD_R1B
    bl sd_command
    cbz x0, 12f
    mov x0, #6
    br x15
12:
    mov x0, #16                 // CMD16: 512-byte blocks
    mov x1, #512
    mov x2, #SD_R1
    bl sd_command
    cbz x0, 13f
    mov x0, #7
    br x15
13:
    movz x0, #(25000000 & 0xffff)
    movk x0, #(25000000 >> 16), lsl #16
    bl sd_clock
    cbz x0, 14f
    mov x0, #8
    br x15
14:
    mov x0, #0
    br x15

// x0 = wanted SD clock in Hz: programs the divider for at most that, from
// the base clock sd_init was given, else the one in the capabilities.
// Returns x0 = 0, or 1 if it never became stable.
sd_clock:
    address x9, sd_base
    ldr x10, [x9]
    ldr w1, [x10, #SD_CONTROL1] // clock off first
    bic w1, w1, #4
    str w1, [x10, #SD_CONTROL1]
    ldr x2, [x9, #(sd_base_clock - sd_base)]
    cbnz x2, 1f
    ldr w2, [x10, #SD_CAPS]
    ubfx w2, w2, #8, #8         // base clock in MHz (SDHCI 3.0 uses 8 bits)
    movz x3, #(1000000 & 0xffff)
    movk x3, #(1000000 >> 16), lsl #16
    mul x2, x2, x3
    cbnz x2, 1f
    movz x2, #(SD_ASSUMED_BASE & 0xffff)
    movk x2, #(SD_ASSUMED_BASE >> 16), lsl #16
1:
    ldr w4, [x10, #SD_VERSION]
    ubfx w4, w4, #16, #8        // specification version: 2 means 3.00
    cmp w4, #2
    b.lo 3f
    // SDHCI 3.0: 10-bit divider N, clock = base / (2N).
    add x5, x0, x0
    add x6, x2, x5
    sub x6, x6, #1
    udiv x6, x6, x5             // N = ceil(base / (2 * wanted))
    mov x7, #0x3ff
    cmp x6, x7
    csel x6, x6, x7, ls
    and x7, x6, #0xff
    lsl w8, w7, #8
    ubfx x7, x6, #8, #2
    orr w8, w8, w7, lsl #6
    b 4f
3:
    // SDHCI 2.0: power-of-two divider 2^k (k = 0..8), field = 2^(k-1).
    mov x6, #1
31:
    udiv x7, x2, x6
    cmp x7, x0
    b.ls 32f
    lsl x6, x6, #1
    cmp x6, #256
    b.lo 31b
32:
    lsr x6, x6, #1
    lsl w8, w6, #8
4:
    ldr w1, [x10, #SD_CONTROL1]
    mov w3, #0xffff
    bic w1, w1, w3
    bic w1, w1, #(0xf << 16)
    orr w1, w1, #(0xe << 16)    // data timeout: the longest
    orr w1, w1, w8
    orr w1, w1, #1              // internal clock on
    str w1, [x10, #SD_CONTROL1]
    mov x2, #SD_POLL
5:
    ldr w1, [x10, #SD_CONTROL1]
    tbnz w1, #1, 6f             // stable
    subs x2, x2, #1
    b.ne 5b
    mov x0, #1
    ret
6:
    orr w1, w1, #4              // SD clock on
    str w1, [x10, #SD_CONTROL1]
    mov x0, #0x10000
7:
    subs x0, x0, #1
    b.ne 7b
    ret

// x0 = command index, x1 = argument, x2 = response flags (no data).
// Returns x0 = 0 with x1 = response word 0, or x0 = 1 on an error/timeout.
// Uses x0-x5, x9, x10.
sd_command:
    address x9, sd_base
    ldr x10, [x9]
    mov x3, #SD_POLL
1:
    ldr w4, [x10, #SD_STATUS]   // command (and data) lines free
    tst w4, #3
    b.eq 2f
    subs x3, x3, #1
    b.ne 1b
    b 9f
2:
    mov w4, #-1
    str w4, [x10, #SD_INTERRUPT]
    str w1, [x10, #SD_ARG1]
    lsl w4, w0, #24
    orr w4, w4, w2, lsl #16
    str w4, [x10, #SD_CMD_TM]
    mov x3, #SD_POLL
3:
    ldr w4, [x10, #SD_INTERRUPT]
    tst w4, #SD_INT_ERROR
    b.ne 8f
    tbnz w4, #0, 4f
    subs x3, x3, #1
    b.ne 3b
    b 8f
4:
    mov w5, #SD_INT_CMD_DONE
    str w5, [x10, #SD_INTERRUPT]
    and x5, x2, #3
    cmp x5, #3                  // R1b: wait for the busy signal to end
    b.ne 6f
    mov x3, #SD_POLL
5:
    ldr w4, [x10, #SD_INTERRUPT]
    tst w4, #SD_INT_ERROR
    b.ne 8f
    tbnz w4, #1, 51f
    ldr w4, [x10, #SD_STATUS]
    tbnz w4, #20, 51f           // DAT0 high: no longer busy
    subs x3, x3, #1
    b.ne 5b
    b 8f                        // still busy: an error, not success
51:
    mov w5, #SD_INT_DATA_DONE
    str w5, [x10, #SD_INTERRUPT]
6:
    ldr w1, [x10, #SD_RESP0]
    mov x0, #0
    ret
8:
    sd_reset_lines              // a failed command
    mov x0, #1
    ret
9:
    sd_reset_lines              // lines stuck busy: clear them for next time
    mov x0, #1
    ret

// x0 = start, x1 = length, x2 = 0 clean+invalidate / 1 invalidate, by VA
// to the point of coherency. DMA is not coherent with the caches on the Pi:
// the device must see what the CPU wrote, and the CPU must not keep stale
// (or speculatively refetched) lines over what the device wrote. Invalidate
// only buffers whose ends are cache-line aligned. Uses x0-x5.
sd_cache:
    cbz x1, 9f
    mrs x3, ctr_el0
    ubfx x3, x3, #16, #4        // DminLine (log2 words)
    mov x4, #4
    lsl x4, x4, x3
    add x1, x0, x1
    sub x5, x4, #1
    bic x0, x0, x5
    dsb sy
1:
    cbnz x2, 2f
    dc civac, x0
    b 3f
2:
    dc ivac, x0
3:
    add x0, x0, x4
    cmp x0, x1
    b.lo 1b
9:
    dsb sy
    ret

// x0 = destination, x1 = source, x2 = bytes (a multiple of 16).
// Uses x0-x4.
sd_copy:
    cbz x2, 2f
1:
    ldp x3, x4, [x1], #16
    stp x3, x4, [x0], #16
    subs x2, x2, #16
    b.ne 1b
2:
    ret

// One data command: x0 = absolute card sector, x1 = blocks (1..65535),
// x2 = buffer, x3 = 0 read / 1 write, x4 = SD_PIO, SD_SDMA or SD_ADMA2.
// For DMA the buffer must be one sd_dma_reach accepts. Several blocks use
// CMD18/CMD25 with auto-CMD12; after an error the lines are reset and an
// explicit CMD12 returns the card to the transfer state. Returns x0 = 0 or
// 1 on an error. Uses x0-x15.
sd_xfer:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x11, x2
    mov x12, x1
    mov x13, x3
    mov x14, x4
    address x9, sd_block_addressing
    ldr x5, [x9]
    cbnz x5, 1f
    lsl x0, x0, #9              // standard capacity: byte addresses
1:
    mov x15, x0
    cbz x14, 3f
    mov x0, x11                 // DMA: the device reads/writes RAM directly
    lsl x1, x12, #9
    mov x2, #0
    bl sd_cache
    address x9, sd_bus_offset
    ldr x8, [x9]
    address x9, sd_base
    ldr x10, [x9]
    cmp x14, #SD_ADMA2
    b.ne 2f
    // ADMA2 (32-bit): one 8-byte descriptor per 32 KiB: attributes (valid,
    // transfer, end on the last) and length in the first word, address in
    // the second.
    address x9, sd_dma_area
    ldr x6, [x9]                // descriptor table
    mov x1, x6
    mov x2, x11
    lsl x3, x12, #9             // bytes left
11:
    mov x4, #SD_DESC_BYTES
    cmp x3, x4
    csel x4, x3, x4, ls
    mov w5, #0x21               // valid, act = transfer
    cmp x3, x4
    b.ne 12f
    orr w5, w5, #2              // end
12:
    orr w5, w5, w4, lsl #16
    orr x7, x2, x8              // bus address
    stp w5, w7, [x1], #8
    add x2, x2, x4
    subs x3, x3, x4
    b.ne 11b
    mov x0, x6
    sub x1, x1, x6
    mov x2, #0
    bl sd_cache                 // the controller fetches the table from RAM
    orr x0, x6, x8
    str w0, [x10, #SD_ADMA_ADDR]
    str wzr, [x10, #SD_ADMA_ADDR_HI]
    mov w6, #(2 << 3)           // DMA select: ADMA2 32-bit
    b 21f
2:
    orr x0, x11, x8
    str w0, [x10, #SD_SDMA_ADDR]
    mov w6, #0                  // DMA select: SDMA
21:
    ldr w5, [x10, #SD_CONTROL0]
    bic w5, w5, #(3 << 3)
    orr w5, w5, w6
    str w5, [x10, #SD_CONTROL0]
3:
    address x9, sd_base
    ldr x10, [x9]
    mov x3, #SD_POLL
31:
    ldr w4, [x10, #SD_STATUS]   // command and data lines free
    tst w4, #3
    b.eq 32f
    subs x3, x3, #1
    b.ne 31b
    b 8f                        // stuck busy: reset the lines (and stop)
32:
    mov w4, #-1
    str w4, [x10, #SD_INTERRUPT]
    mov w4, #(512 | (7 << 12))  // 512-byte blocks, SDMA stops every 512 KiB
    orr w4, w4, w12, lsl #16
    str w4, [x10, #SD_BLOCK_CNT]
    str w15, [x10, #SD_ARG1]
    movz w4, #SD_TM_BLKCNT
    movk w4, #(SD_R1 | SD_DATA_PRESENT), lsl #16
    cbnz x13, 33f
    orr w4, w4, #SD_TM_READ
33:
    cbz x14, 34f
    orr w4, w4, #SD_TM_DMA
34:
    cmp x12, #1
    b.eq 35f
    orr w4, w4, #SD_TM_MULTI
    orr w4, w4, #SD_TM_ACMD12
    mov w5, #(18 << 24)         // READ_MULTIPLE_BLOCK
    mov w6, #(25 << 24)         // WRITE_MULTIPLE_BLOCK
    b 36f
35:
    mov w5, #(17 << 24)         // READ_SINGLE_BLOCK
    mov w6, #(24 << 24)         // WRITE_BLOCK
36:
    cmp x13, #0
    csel w5, w5, w6, eq
    orr w4, w4, w5
    str w4, [x10, #SD_CMD_TM]
    mov x3, #SD_POLL
4:
    ldr w4, [x10, #SD_INTERRUPT]
    tst w4, #SD_INT_ERROR
    b.ne 8f
    tbnz w4, #0, 41f
    subs x3, x3, #1
    b.ne 4b
    b 8f
41:
    mov w4, #SD_INT_CMD_DONE
    str w4, [x10, #SD_INTERRUPT]
    cbnz x14, 6f
    // PIO: each block waits for buffer read/write ready, then 128 words.
    mov x7, x12
    mov x8, x11
    mov w5, #SD_INT_READ_READY
    cbz x13, 5f
    mov w5, #SD_INT_WRITE_READY
5:
    mov x3, #SD_POLL
51:
    ldr w4, [x10, #SD_INTERRUPT]
    tst w4, #SD_INT_ERROR
    b.ne 8f
    tst w4, w5
    b.ne 52f
    subs x3, x3, #1
    b.ne 51b
    b 8f
52:
    str w5, [x10, #SD_INTERRUPT]
    mov x6, #0
53:
    cbnz x13, 54f
    ldr w4, [x10, #SD_DATA]
    str w4, [x8, x6]
    b 55f
54:
    ldr w4, [x8, x6]
    str w4, [x10, #SD_DATA]
55:
    add x6, x6, #4
    cmp x6, #512
    b.lo 53b
    add x8, x8, #512
    subs x7, x7, #1
    b.ne 5b
6:
    // Transfer complete. SDMA pauses at each 512 KiB boundary with a DMA
    // interrupt; writing back the address it reached resumes it.
    mov x3, #SD_POLL
61:
    ldr w4, [x10, #SD_INTERRUPT]
    tst w4, #SD_INT_ERROR
    b.ne 8f
    tbnz w4, #1, 7f
    tbz w4, #3, 62f
    mov w4, #SD_INT_DMA
    str w4, [x10, #SD_INTERRUPT]
    ldr w4, [x10, #SD_SDMA_ADDR]
    str w4, [x10, #SD_SDMA_ADDR]
    mov x3, #SD_POLL
62:
    subs x3, x3, #1
    b.ne 61b
    b 8f
7:
    mov w4, #-1
    str w4, [x10, #SD_INTERRUPT]
    cbz x14, 71f
    cbnz x13, 71f
    mov x0, x11                 // DMA read: drop lines fetched meanwhile
    lsl x1, x12, #9
    mov x2, #1
    bl sd_cache
71:
    mov x0, #0
    ldp x29, x30, [sp], #16
    ret
8:
    sd_reset_lines              // a command, data or DMA error, or timeout
    cmp x12, #1
    b.eq 9f
    mov x0, #12                 // STOP_TRANSMISSION, whatever state it is in
    mov x1, #0
    mov x2, #SD_R1B
    bl sd_command
9:
    mov x0, #1
    ldp x29, x30, [sp], #16
    ret

// x0 = buffer, x1 = bytes. Returns x0 = 1 when the controller can DMA
// straight to it: cache-line aligned at both ends (sd_cache invalidates
// whole lines) and below the DMA limit. Uses x0-x5.
sd_dma_reach:
    mrs x3, ctr_el0
    ubfx x3, x3, #16, #4
    mov x4, #4
    lsl x4, x4, x3
    sub x4, x4, #1
    orr x5, x0, x1
    tst x5, x4
    b.ne 8f
    address x2, sd_dma_limit
    ldr x2, [x2]
    add x5, x0, x1
    cmp x5, x2
    b.hi 8f
    mov x0, #1
    ret
8:
    mov x0, #0
    ret

// After sd_init: x0 = DMA area (4 KiB aligned, at least SD_AREA_MIN bytes,
// identity mapped), x1 = its size, x2 = value ORed into a physical address
// to give the controller's bus address (Pi 3: C0000000h), x3 = first
// physical address the controller cannot reach, x4 = the highest mode
// allowed (SD_ADMA2, SD_SDMA, SD_PIO). Picks ADMA2 or SDMA from the
// capabilities, proves it by reading sectors 0-1 both ways, and steps down
// to PIO when the result differs. Returns x0 = the mode now in use.
sd_dma_setup:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    address x9, sd_dma_mode
    str xzr, [x9]
    address x9, sd_dma_area
    str xzr, [x9]
    str xzr, [x9, #(sd_ra_count - sd_dma_area)]
    mov x19, #SD_PIO
    cbz x0, 9f
    mov x5, #SD_AREA_MIN
    cmp x1, x5
    b.lo 9f
    add x5, x0, x1
    cmp x5, x3                  // the area itself must be reachable
    b.hi 9f
    tst x0, #0xfff
    b.ne 9f
    str x0, [x9]
    str x2, [x9, #(sd_bus_offset - sd_dma_area)]
    str x3, [x9, #(sd_dma_limit - sd_dma_area)]
    mov x5, #SD_AREA_BOUNCE
    sub x5, x1, x5
    lsr x5, x5, #9
    mov x6, #SD_MAX_RUN
    cmp x5, x6
    csel x5, x5, x6, ls
    str x5, [x9, #(sd_bounce_sectors - sd_dma_area)]
    mov x20, x0
    mov x22, x4
    address x9, sd_base
    ldr x10, [x9]
    ldr w5, [x10, #SD_CAPS]
    tbz w5, #22, 1f             // SDMA supported
    mov x19, #SD_SDMA
1:
    tbz w5, #19, 2f             // ADMA2 supported
    mov x19, #SD_ADMA2
2:
    cmp x19, x22
    csel x19, x19, x22, ls
3:
    cbz x19, 9f
    // Reference copy of sectors 0-1 by PIO, the DMA buffer filled with its
    // complement so a transfer that does nothing cannot match.
    add x21, x20, #SD_AREA_BOUNCE
    mov x0, #0
    mov x1, #2
    add x2, x21, #1024
    mov x3, #0
    mov x4, #SD_PIO
    bl sd_xfer
    cbnz x0, 8f
    mov x2, #0
4:
    add x3, x21, #1024
    ldr x4, [x3, x2]
    mvn x4, x4
    str x4, [x21, x2]
    add x2, x2, #8
    cmp x2, #1024
    b.lo 4b
    mov x0, #0
    mov x1, #2
    mov x2, x21
    mov x3, #0
    mov x4, x19
    bl sd_xfer
    cbnz x0, 7f
    mov x2, #0
5:
    add x3, x21, #1024
    ldr x4, [x3, x2]
    ldr x5, [x21, x2]
    cmp x4, x5
    b.ne 7f
    add x2, x2, #8
    cmp x2, #1024
    b.lo 5b
    b 9f
7:
    sub x19, x19, #1            // ADMA2 -> SDMA -> PIO
    b 3b
8:
    mov x19, #SD_PIO
9:
    address x9, sd_dma_mode
    str x19, [x9]
    mov x0, x19
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// x0 = absolute card sector, x1 = count, x2 = buffer, x3 = 0 read / 1 write.
// Splits the request into runs of at most SD_MAX_RUN sectors, each one
// command: DMA straight to the buffer when it can reach it, through the
// bounce buffer when not, PIO without DMA. Returns x0 = 0 or 1.
sd_span:
    stp x29, x30, [sp, #-64]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
1:
    cbz x20, 8f
    mov x23, #SD_MAX_RUN
    cmp x20, x23
    csel x23, x20, x23, ls
    address x9, sd_dma_mode
    ldr x24, [x9]
    cbz x24, 4f
    mov x0, x21
    lsl x1, x23, #9
    bl sd_dma_reach
    cbz x0, 2f
    mov x0, x19
    mov x1, x23
    mov x2, x21
    mov x3, x22
    mov x4, x24
    bl sd_xfer
    cbz x0, 6f
    b 3f
2:
    address x9, sd_bounce_sectors
    ldr x2, [x9]
    cmp x23, x2
    csel x23, x23, x2, ls
    cbz x22, 21f
    address x9, sd_dma_area
    ldr x0, [x9]
    add x0, x0, #SD_AREA_BOUNCE
    mov x1, x21
    lsl x2, x23, #9
    bl sd_copy
21:
    mov x0, x19
    mov x1, x23
    address x9, sd_dma_area
    ldr x2, [x9]
    add x2, x2, #SD_AREA_BOUNCE
    mov x3, x22
    mov x4, x24
    bl sd_xfer
    cbnz x0, 3f
    cbnz x22, 6f
    mov x0, x21
    address x9, sd_dma_area
    ldr x1, [x9]
    add x1, x1, #SD_AREA_BOUNCE
    lsl x2, x23, #9
    bl sd_copy
    b 6f
3:
    // DMA failed: retry the run by PIO. Only if that works was DMA to
    // blame (PIO from then on); a bad sector or the end of the card fails
    // both ways and leaves DMA alone.
    address x9, sd_dma_suspect
    mov x0, #1
    str x0, [x9]
4:
    mov x0, x19
    mov x1, x23
    mov x2, x21
    mov x3, x22
    mov x4, #SD_PIO
    bl sd_xfer
    cbz x0, 6f
    cmp x23, #1
    b.eq 9f
    mov x24, #0                 // a multi-block failure: one block at a time
5:
    add x0, x19, x24
    mov x1, #1
    add x2, x21, x24, lsl #9
    mov x3, x22
    mov x4, #SD_PIO
    bl sd_xfer
    cbnz x0, 9f
    add x24, x24, #1
    cmp x24, x23
    b.lo 5b
6:
    address x9, sd_dma_suspect
    ldr x0, [x9]
    cbz x0, 61f
    str xzr, [x9]
    address x9, sd_dma_mode
    str xzr, [x9]
61:
    add x19, x19, x23
    add x21, x21, x23, lsl #9
    sub x20, x20, x23
    b 1b
8:
    mov x0, #0
    b 10f
9:
    address x9, sd_dma_suspect
    str xzr, [x9]
    mov x0, #1
10:
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x29, x30, [sp], #64
    ret

// x0 = partition-relative LBA, x1 = count, x2 = buffer, x3 = 0 read /
// 1 write (as vio_rw). With DMA, reads shorter than the read-ahead window
// are served from it, refilling it with one multi-block read from the first
// sector asked for (clamped to the card's capacity); writes drop it when
// they overlap. Returns x0 = 0, or 1 on a
// device error.
sd_rw:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    address x9, sd_part_lba
    ldr x9, [x9]
    add x19, x0, x9
    mov x20, x1
    mov x21, x2
    mov x22, x3
    cbz x20, 7f
    address x9, sd_ra_count
    ldr x4, [x9]
    ldr x5, [x9, #(sd_ra_lba - sd_ra_count)]
    cbz x22, 2f
    cbz x4, 6f                  // write: drop an overlapping window
    add x6, x19, x20
    cmp x6, x5
    b.ls 6f
    add x6, x5, x4
    cmp x19, x6
    b.hs 6f
    str xzr, [x9]
    b 6f
2:
    // Read-ahead only with DMA: by PIO every sector costs the same CPU
    // time read now or later, and a window would thrash between the FAT
    // and the data.
    address x9, sd_dma_mode
    ldr x6, [x9]
    cbz x6, 6f
    cmp x20, #SD_RA_SECTORS
    b.hs 6f
    cbz x4, 3f
    cmp x19, x5                 // inside the window?
    b.lo 3f
    add x6, x19, x20
    add x7, x5, x4
    cmp x6, x7
    b.ls 4f
3:
    address x9, sd_ra_count
    str xzr, [x9]
    mov x22, #SD_RA_SECTORS     // (x22 = 0, a read: reused for the count)
    address x9, sd_capacity     // never past the end of the card
    ldr x6, [x9]
    cbz x6, 31f
    subs x7, x6, x19
    b.ls 32f
    cmp x7, x22
    csel x22, x7, x22, lo
31:
    cmp x22, x20
    b.lo 32f
    mov x0, x19
    mov x1, x22
    address x9, sd_dma_area
    ldr x2, [x9]
    add x2, x2, #SD_AREA_RA
    mov x3, #0
    bl sd_span
    cbnz x0, 32f                // read just what was asked for
    address x9, sd_ra_count
    str x22, [x9]
    str x19, [x9, #(sd_ra_lba - sd_ra_count)]
    mov x5, x19
    mov x22, #0
    b 4f
32:
    mov x22, #0
    b 6f
4:
    mov x0, x21
    address x9, sd_dma_area
    ldr x1, [x9]
    add x1, x1, #SD_AREA_RA
    sub x2, x19, x5
    add x1, x1, x2, lsl #9
    lsl x2, x20, #9
    bl sd_copy
    b 7f
6:
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    bl sd_span
    b 8f
7:
    mov x0, #0
8:
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x29, x30, [sp], #48
    ret

// Raspberry Pi firmware mailbox, property channel: x0 = mailbox base
// (Pi 3 3F00B880h, Pi 4 FE00B880h), x1 = 32-byte buffer, 16-byte aligned,
// below 1 GiB, x2 = clock id. Returns x0 = GET_CLOCK_RATE in Hz, or 0.
// The VideoCore reads the buffer through its uncached alias (C0000000h),
// so it is cleaned before and invalidated after. Uses x0-x9.
sd_mbox_clock:
    movz w3, #0x0002
    movk w3, #0x0003, lsl #16   // tag: GET_CLOCK_RATE
// The same with w3 = any tag of up to two value words; x0 = the second.
sd_mbox_query:
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov x8, x0
    mov x9, x1
    str w3, [x9, #8]
    mov w3, #32
    str w3, [x9]                // buffer size
    str wzr, [x9, #4]           // request
    mov w3, #8
    str w3, [x9, #12]           // value buffer bytes
    str wzr, [x9, #16]          // request code
    str w2, [x9, #20]           // clock id
    str wzr, [x9, #24]
    str wzr, [x9, #28]          // end tag
    mov x0, x9
    mov x1, #32
    mov x2, #0
    bl sd_cache
    and x7, x9, #0x3fffffff
    orr x7, x7, #0xc0000000
    mov x3, #SD_POLL
1:
    ldr w4, [x8, #0x38]         // mailbox 1 (ARM -> VC) status: full?
    tbz w4, #31, 2f
    subs x3, x3, #1
    b.ne 1b
    b 8f
2:
    orr w4, w7, #8              // channel 8: properties ARM -> VC
    str w4, [x8, #0x20]
    mov x3, #SD_POLL
3:
    ldr w4, [x8, #0x18]         // mailbox 0 (VC -> ARM) status: empty?
    tbnz w4, #30, 4f
    ldr w4, [x8]
    and w5, w4, #0xf
    cmp w5, #8
    b.ne 4f
    bic w4, w4, #0xf
    cmp w4, w7
    b.eq 5f
4:
    subs x3, x3, #1
    b.ne 3b
    b 8f
5:
    mov x0, x9
    mov x1, #32
    mov x2, #1
    bl sd_cache
    ldr w4, [x9, #4]
    mov w5, #0x80000000         // request successful
    cmp w4, w5
    b.ne 8f
    ldr w4, [x9, #16]
    tbz w4, #31, 8f             // tag answered
    ldr w0, [x9, #24]
    b 9f
8:
    mov x0, #0
9:
    ldp x29, x30, [sp], #16
    ret

.section .bss
.balign 8
sd_base: .skip 8
sd_base_clock: .skip 8
sd_flags: .skip 8
sd_dma_mode: .skip 8
sd_rca: .skip 8
sd_block_addressing: .skip 8
sd_part_lba: .skip 8
sd_dma_area: .skip 8
sd_bus_offset: .skip 8
sd_dma_limit: .skip 8
sd_bounce_sectors: .skip 8
sd_ra_count: .skip 8
sd_ra_lba: .skip 8
sd_capacity: .skip 8                // sectors, from the CSD; 0 unknown
sd_dma_suspect: .skip 8
.section .text
