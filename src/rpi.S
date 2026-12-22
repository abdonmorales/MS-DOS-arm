// SPDX-License-Identifier: MIT
// Raspberry Pi 3 and 4 glue for the native SD card path (src/sdhci.S):
// which Pi this is, memory for SD DMA below 1 GiB, and bringing the card
// up after ExitBootServices with the right controller, clock and DMA
// addressing. platform.S calls these; native mode on a Pi stays opt-in
// (\NATIVE.ON, plat_pi_check).
//
//              Pi 3 (BCM2837)            Pi 4 (BCM2711)
//   CPU        Cortex-A53 (MIDR D03h)     Cortex-A72 (MIDR D08h)
//   console    3F201000h / 3F215040h      FE201000h / FE215040h (SPCR)
//   SD slot    Arasan at 3F300000h,       EMMC2 at FE340000h, own pins,
//              GPIO 48-53 muxed to it     no card-detect line
//   SD clock   capabilities               mailbox GET_CLOCK_RATE id 12
//   SD DMA     none, caps untrusted (PIO)  ADMA2/SDMA if advertised, bus
//                                         address = physical, kept < 1 GiB

.equ RPI3_PERI, 0x3f000000
.equ RPI4_PERI, 0xfe000000
.equ RPI_MAILBOX, 0xb880
.equ RPI3_EMMC, RPI3_PERI + 0x300000
.equ RPI4_EMMC2, RPI4_PERI + 0x340000
.equ RPI_EMMC2_CLOCK_ID, 12
.equ RPI_EMMC2_DEFAULT_CLOCK, 100000000  // when the mailbox gives nothing sane
// SD DMA area (src/sdhci.S): descriptors, read-ahead window, 64 KiB bounce.
.equ RPI_SD_AREA_PAGES, 21
.equ RPI_DMA_LIMIT, 0x40000000           // below 1 GiB on every BCM2711 stepping

.section .text

// Returns x0 = 3 or 4 for a Raspberry Pi of that model, else 0, without
// touching any device: the console UART (ACPI SPCR) gives the peripheral
// window, and a Pi 4 must also have a Cortex-A72. plat_pi4_probe checks
// its EMMC2 once the card has opted in.
plat_pi_model:
    adrp x0, plat_uart
    ldr x0, [x0, :lo12:plat_uart]
    lsr x1, x0, #24
    cmp x1, #(RPI3_PERI >> 24)
    b.ne 1f
    mov x0, #3
    ret
1:
    cmp x1, #(RPI4_PERI >> 24)
    b.ne 9f
    mrs x1, midr_el1
    ubfx x2, x1, #24, #8        // implementer: Arm
    cmp x2, #0x41
    b.ne 9f
    ubfx x2, x1, #4, #12        // part: Cortex-A72
    mov x3, #0xd08
    cmp x2, x3
    b.ne 9f
    mov x0, #4
    ret
9:
    mov x0, #0
    ret

// Before ExitBootServices, on a Pi 4 with \NATIVE.ON. Returns x0 = 0 when
// the EMMC2 register block reads like an SDHCI (spec version 1.00-4.20,
// capabilities not all 0 or all 1), else 1: a board that only happens to
// have a UART in that window is left in firmware mode.
plat_pi4_probe:
    movz x1, #(RPI4_EMMC2 & 0xffff)
    movk x1, #(RPI4_EMMC2 >> 16), lsl #16
    ldr w2, [x1, #SD_VERSION]
    ubfx w3, w2, #16, #8
    cmp w3, #5
    b.hi 9f
    ldr w2, [x1, #SD_CAPS]
    cbz w2, 9f
    cmn w2, #1
    b.eq 9f
    mov x0, #0
    ret
9:
    mov x0, #1
    ret

// Before ExitBootServices: pages for SD DMA below RPI_DMA_LIMIT (the
// firmware may hand out memory above 1 GiB, which the SD controller cannot
// reach on every board). Failure only means PIO without read-ahead.
plat_pi_reserve:
    frame
    sub sp, sp, #16
    movz x2, #((RPI_DMA_LIMIT - 1) & 0xffff)
    movk x2, #((RPI_DMA_LIMIT - 1) >> 16), lsl #16
    str x2, [sp]
    mov x0, #1                  // AllocateMaxAddress
    mov x1, #2                  // EfiLoaderData
    mov x2, #RPI_SD_AREA_PAGES
    mov x3, sp
    address x4, boot_services
    ldr x4, [x4]
    ldr x4, [x4, #40]           // AllocatePages
    blr x4
    ldr x1, [sp]
    cmp x0, #0
    csel x1, x1, xzr, eq
    address x2, plat_pi_area
    str x1, [x2]
    add sp, sp, #16
    unframe

// x0 = model. The headphone jack, if the board's revision code (firmware
// mailbox) says it has one (src/sound.S).
plat_pi_sound:
    enter
    mov x19, x0
    ldv x20, plat_pi_area
    cbz x20, 9f
    str wzr, [x20, #20]
    mov x2, #RPI4_PERI
    mov x0, #RPI3_PERI
    cmp x19, #4
    csel x0, x2, x0, eq
    mov x2, #RPI_MAILBOX
    add x0, x0, x2
    mov x1, x20
    mov x2, #0
    movz w3, #0x0002
    movk w3, #0x0001, lsl #16   // tag: GET_BOARD_REVISION
    bl sd_mbox_query
    ldr w0, [x20, #4]
    mov w1, #0x80000000         // answered?
    cmp w0, w1
    b.ne 9f
    mov x0, x19
    ldr w1, [x20, #20]          // its first value word
    bl snd_pi_init
9:
    leave

// After ExitBootServices: initialise the card on this Pi's controller and
// set up DMA. Returns x0 = 0, or sd_init's failing step.
plat_pi_sd_start:
    frame
    stp x19, x20, [sp, #-16]!
    bl plat_pi_model
    mov x19, x0
    bl plat_pi_sound            // while the DMA area is still free
    cmp x19, #4
    b.eq 4f
    movz x0, #(RPI3_EMMC & 0xffff)
    movk x0, #(RPI3_EMMC >> 16), lsl #16
    mov x1, #0                  // base clock from the capabilities
    mov x2, #SD_F_GPIO
    bl sd_init
    cbnz x0, 9f
    // PIO only: the BCM2835 Arasan's capabilities register is not to be
    // trusted (Linux overrides it with no DMA). Without DMA sd_dma_setup
    // just records the area. (VideoCore bus addresses would be physical |
    // C0000000h, first 1 GiB.)
    mov x2, #0xc0000000
    mov x4, #SD_PIO
    b 8f
4:
    mov x20, #0
    address x1, plat_pi_area
    ldr x1, [x1]
    cbz x1, 41f
    movz x0, #((RPI4_PERI + RPI_MAILBOX) & 0xffff)
    movk x0, #((RPI4_PERI + RPI_MAILBOX) >> 16), lsl #16
    mov x2, #RPI_EMMC2_CLOCK_ID
    bl sd_mbox_clock            // the area is free until sd_dma_setup
    mov x20, x0
41:
    movz x1, #(1000000 & 0xffff)  // keep 1-300 MHz, else the default
    movk x1, #(1000000 >> 16), lsl #16
    cmp x20, x1
    b.lo 42f
    movz x1, #(300000000 & 0xffff)
    movk x1, #(300000000 >> 16), lsl #16
    cmp x20, x1
    b.ls 43f
42:
    movz x20, #(RPI_EMMC2_DEFAULT_CLOCK & 0xffff)
    movk x20, #(RPI_EMMC2_DEFAULT_CLOCK >> 16), lsl #16
43:
    address x0, dbg_msg_sd_clock
    mov x1, x20
    bl dbg_mark_hex
    movz x0, #(RPI4_EMMC2 & 0xffff)
    movk x0, #(RPI4_EMMC2 >> 16), lsl #16
    mov x1, x20
    mov x2, #SD_F_CD
    bl sd_init
    cbnz x0, 9f
    mov x2, #0                  // EMMC2 bus address = physical
    mov x4, #SD_ADMA2
8:
    address x0, plat_pi_area
    ldr x0, [x0]
    movz x1, #(RPI_SD_AREA_PAGES << 12 & 0xffff)
    movk x1, #(RPI_SD_AREA_PAGES << 12 >> 16), lsl #16
    mov x3, #RPI_DMA_LIMIT
    bl sd_dma_setup             // also proves DMA by reading sectors 0-1
    mov x1, x0
    address x0, dbg_msg_sd_dma
    bl dbg_mark_hex
    mov x0, #0
9:
    ldp x19, x20, [sp], #16
    unframe

.section .rodata
dbg_msg_sd_clock: .asciz "Pi 4: EMMC2 base clock"
dbg_msg_sd_dma: .asciz "SD DMA mode (0 PIO, 1 SDMA, 2 ADMA2)"

.section .bss
.balign 8
plat_pi_area: .skip 8
.section .text
