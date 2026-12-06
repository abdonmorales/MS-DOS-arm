// SPDX-License-Identifier: MIT
// ARM DOS extension E3h: the device settings that MS-DOS 4.0 MODE kept
// (src/CMD/MODE: MODECOM.ASM, MODEPRIN.ASM, MODESCRN.ASM). DOS stored them
// in the BIOS data area and in MODE's resident INT 14h/17h code; here the
// kernel keeps them, so they last until the next restart:
//
// - COM1-COM4: baud, parity, data bits, stop bits and retry. COM1 is the
//   console UART (AUX); in native mode on a PL011 its baud rate and line
//   control (IBRD, FBRD, LCR_H) are programmed. COM2-COM4 have no hardware
//   and only keep their settings; output redirected to them fails.
// - LPT1-LPT3: columns, lines per inch, retry and LPTn=COMm redirection.
//   LPT1 is PRN: prn_write sends PRN output to COM1 when it is redirected
//   there (and nowhere, reporting no bytes written, for COM2-COM4).
// - CON: columns, lines, typematic rate/delay (stored only, a serial
//   terminal has no keyboard controller) and the prepared code pages.
//
// Records (ABI.md): COM 16 bytes: u32 baud, u8 parity (N O E M S), u8 data
// bits, u8 stop bits (1, 2, or 3 = 1.5), u8 retry (N E B R), u8 flags
// (1 port exists, 2 hardware programmed). LPT 16 bytes: u8 redirect (0 or
// COM 1-4), u8 columns (80/132), u8 lines per inch (6/8), u8 retry. CON 32
// bytes: u16 columns, u16 lines, u16 rate, u16 delay, u16 prepared count,
// u16 code pages[4].
.equ MODE_COM_SIZE, 16
.equ MODE_LPT_SIZE, 16
.equ MODE_CON_SIZE, 32
.equ MODE_CON_PREPARED, 4
.equ PL011_FR, 0x18
.equ PL011_IBRD, 0x24
.equ PL011_FBRD, 0x28
.equ PL011_LCR_H, 0x2c
.equ PL011_CR, 0x30

.section .text
// E3h: x0 = subfunction, x1 = port (0-based), x2 = record.
// 0/1 get/set COMn, 2/3 get/set LPTn, 4/5 get/set CON.
mode_services:
    cmp x0, #5
    b.hi mode_bad_function
    cmp x0, #4
    b.hs mode_con
    cmp x0, #2
    b.hs mode_lpt
    cmp x1, #3
    b.hi mode_bad_value
    address x9, mode_com
    add x9, x9, x1, lsl #4
    cbnz x0, mode_set_com
    ldp x10, x11, [x9]
    stp x10, x11, [x2]
    mov w10, #1                 // the port exists in the table
    cbnz x1, 1f
    frame
    bl mode_com1_programmable
    ldp x29, x30, [sp], #16
    cbz x0, 1f
    mov w10, #3
1:
    strb w10, [x2, #8]
    mov x0, #0
    mov x1, #0
    ret
mode_set_com:
    ldr w3, [x2]                // baud: one of the rates MODE knows
    address x10, mode_bauds
2:
    ldr w11, [x10], #4
    cbz w11, mode_bad_value
    cmp w11, w3
    b.ne 2b
    ldrb w4, [x2, #4]
    address x10, mode_parities
3:
    ldrb w11, [x10], #1
    cbz w11, mode_bad_value
    cmp w11, w4
    b.ne 3b
    ldrb w5, [x2, #5]
    sub w11, w5, #5
    cmp w11, #3
    b.hi mode_bad_value
    ldrb w6, [x2, #6]
    sub w11, w6, #1
    cmp w11, #2
    b.hi mode_bad_value
    ldrb w7, [x2, #7]
    address x10, mode_retries
4:
    ldrb w11, [x10], #1
    cbz w11, mode_bad_value
    cmp w11, w7
    b.ne 4b
    str w3, [x9]
    strb w4, [x9, #4]
    strb w5, [x9, #5]
    strb w6, [x9, #6]
    strb w7, [x9, #7]
    cbnz x1, 5f
    frame
    mov x0, x9
    bl mode_program_com1
    ldp x29, x30, [sp], #16
5:
    mov x0, #0
    mov x1, #0
    ret

mode_lpt:
    cmp x1, #2
    b.hi mode_bad_value
    address x9, mode_lpt_table
    add x9, x9, x1, lsl #4
    cmp x0, #3
    b.eq 1f
    ldp x10, x11, [x9]
    stp x10, x11, [x2]
    mov x0, #0
    mov x1, #0
    ret
1:
    ldrb w3, [x2]
    cmp w3, #4
    b.hi mode_bad_value
    ldrb w4, [x2, #1]
    cmp w4, #80
    b.eq 2f
    cmp w4, #132
    b.ne mode_bad_value
2:
    ldrb w5, [x2, #2]
    cmp w5, #6
    b.eq 3f
    cmp w5, #8
    b.ne mode_bad_value
3:
    ldrb w6, [x2, #3]
    address x10, mode_retries
4:
    ldrb w11, [x10], #1
    cbz w11, mode_bad_value
    cmp w11, w6
    b.ne 4b
    strb w3, [x9]
    strb w4, [x9, #1]
    strb w5, [x9, #2]
    strb w6, [x9, #3]
    mov x0, #0
    mov x1, #0
    ret

mode_con:
    address x9, mode_con_state
    cmp x0, #5
    b.eq 1f
    ldp x10, x11, [x9]
    stp x10, x11, [x2]
    ldp x10, x11, [x9, #16]
    stp x10, x11, [x2, #16]
    mov x0, #0
    mov x1, #0
    ret
1:
    ldrh w3, [x2, #8]           // prepared count
    cmp w3, #MODE_CON_PREPARED
    b.hi mode_bad_value
    ldrh w3, [x2]
    cbz w3, mode_bad_value
    ldrh w3, [x2, #2]
    cbz w3, mode_bad_value
    ldp x10, x11, [x2]
    stp x10, x11, [x9]
    ldp x10, x11, [x2, #16]
    stp x10, x11, [x9, #16]
    mov x0, #0
    mov x1, #0
    ret

mode_bad_value:
    mov x0, #87                 // invalid parameter
    mov x1, #1
    ret
mode_bad_function:
    mov x0, #1
    mov x1, #1
    ret

// Returns x0 = 1 when COM1 is a PL011 this kernel drives (native mode)
// and whose UARTCLK is known (mode_com1_clock).
mode_com1_programmable:
    frame
    bl mode_com1_clock
    cmp x0, #0
    cset x0, ne
    unframe

// Returns x0 = the console PL011's UARTCLK, or 0 when it is unknown (then
// a setting is only recorded): 24 MHz on QEMU virt (ACPI OEM ID QEMU's),
// 48 MHz for the Pi 3's PL011 at 3F201000h (the firmware's clock).
mode_com1_clock:
    adrp x0, platform_native
    ldr x0, [x0, :lo12:platform_native]
    cbz x0, 9f
    adrp x0, plat_uart_type
    ldr x0, [x0, :lo12:plat_uart_type]
    cbnz x0, 8f
    adrp x0, plat_qemu_virt
    ldr x0, [x0, :lo12:plat_qemu_virt]
    cbz x0, 1f
    ldr x0, =24000000
    ret
1:
    adrp x0, plat_uart
    ldr x0, [x0, :lo12:plat_uart]
    ldr x1, =0x3f201000
    cmp x0, x1
    b.ne 8f
    ldr x0, =48000000
    ret
8:
    mov x0, #0
9:
    ret

// x0 = COM1 record: programs the PL011 (PrimeCell UART TRM, 3.3.6: wait
// until idle, disable, write IBRD/FBRD, then LCR_H to latch them, restore
// CR), with interrupts masked so that nothing writes to the UART while it
// is off. Waits are bounded.
mode_program_com1:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    bl mode_com1_clock
    cbz x0, 9f
    mov x10, x0
    ldv x20, plat_uart
    ldr w11, [x19]              // divisor * 64 = UARTCLK * 4 / baud, rounded
    lsl x10, x10, #2
    add x10, x10, x11, lsr #1
    udiv x10, x10, x11
    lsr x12, x10, #6            // IBRD
    and x13, x10, #63           // FBRD
    mov x14, #0x10              // FEN: keep the FIFOs
    ldrb w9, [x19, #5]          // WLEN = data bits - 5
    sub w9, w9, #5
    orr x14, x14, x9, lsl #5
    ldrb w9, [x19, #6]
    cmp w9, #1
    b.eq 1f
    orr x14, x14, #0x08         // STP2 (also for 1.5)
1:
    ldrb w9, [x19, #4]
    cmp w9, #'O'
    b.ne 2f
    orr x14, x14, #0x02         // PEN, odd
2:
    cmp w9, #'E'
    b.ne 3f
    orr x14, x14, #0x06         // PEN | EPS
3:
    cmp w9, #'M'
    b.ne 4f
    orr x14, x14, #0x80
    orr x14, x14, #0x02         // PEN | SPS: parity bit 1
4:
    cmp w9, #'S'
    b.ne 5f
    orr x14, x14, #0x80
    orr x14, x14, #0x06         // PEN | EPS | SPS: parity bit 0
    mrs x16, daif
    msr daifset, #0xf
    mov x17, #0x100000
5:
    ldr w9, [x20, #PL011_FR]
    tbz w9, #3, 6f              // BUSY: let the last byte leave
    subs x17, x17, #1
    b.ne 5b
6:
    ldr w15, [x20, #PL011_CR]
    bic w9, w15, #1
    str w9, [x20, #PL011_CR]    // UARTEN off
    str w12, [x20, #PL011_IBRD]
    str w13, [x20, #PL011_FBRD]
    str w14, [x20, #PL011_LCR_H]
    str w15, [x20, #PL011_CR]
    msr daif, x16
9:
    ldp x19, x20, [sp], #16
    unframe
.ltorg

// x0 = bytes, x1 = count: PRN (LPT1) output. LPT1=COM1 sends it to the
// serial line itself (uart_raw_putc in native mode, never the screen or a
// CON driver), LPT1=COM2-4 has no port (returns 0 written); otherwise a
// PRN driver (PRINTER.SYS) takes it, or it is discarded. Returns x0 =
// bytes written.
prn_write:
    address x9, mode_lpt_table
    ldrb w9, [x9]
    cbz w9, 3f
    cmp w9, #1
    b.ne 2f
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x19, x0
    mov x20, x1
    mov x21, #0
1:
    cmp x21, x20
    b.hs 11f
    ldrb w0, [x19, x21]
    adrp x9, platform_native
    ldr x9, [x9, :lo12:platform_native]
    cbz x9, 12f
    mov x1, #0x100000
    bl uart_raw_putc
    cbnz x0, 11f                // the line is stuck: report what went out
    b 13f
12:
    bl plat_putc                // firmware mode: UEFI's serial console
13:
    add x21, x21, #1
    b 1b
11:
    mov x0, x21
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe
2:
    mov x0, #0
    ret
3:
    address x9, dev_objects
    ldr x9, [x9, #(DEV_PRN * DEV_OBJ_SIZE + DEV_DRV_WRITE)]
    cbz x9, 4f
    br x9
4:
    mov x0, x1                  // no printer: discarded
    ret

// w0 = byte, x1 = how many times to look for room (at least 1): the console
// UART directly (native mode only; any plat_uart_type, as plat_putc_uart).
// Returns x0 = 0 sent, 1 no room. Uses x0-x5 only, so a timer tick may use
// it with x1 = 1.
uart_raw_putc:
    adrp x2, plat_uart
    ldr x2, [x2, :lo12:plat_uart]
    adrp x3, plat_uart_type
    ldr x3, [x3, :lo12:plat_uart_type]
    cbnz x3, 3f
1:
    ldr w4, [x2, #0x18]         // UARTFR
    tbz w4, #5, 2f              // TXFF
    subs x1, x1, #1
    b.ne 1b
    mov x0, #1
    ret
2:
    and w0, w0, #0xff
    str w0, [x2]
    mov x0, #0
    ret
3:
    cmp x3, #4
    b.hs 7f
    mov x5, #0x14               // LSR: 32-bit registers (types 1, 3)
    cmp x3, #2
    b.ne 4f
    mov x5, #5                  // 8-bit registers, stride 1
4:
    cmp x3, #1
    b.ne 41f
    ldr w4, [x2, x5]            // 32-bit register file
    b 42f
41:
    ldrb w4, [x2, x5]
42:
    tbnz w4, #5, 5f             // THRE
    subs x1, x1, #1
    b.ne 4b
    mov x0, #1
    ret
5:
    cmp x3, #2
    b.hs 6f
    and w0, w0, #0xff
    str w0, [x2]
    mov x0, #0
    ret
6:
    strb w0, [x2]
    mov x0, #0
    ret
7:
    // Types 4-7 (i.MX, LPUART, Samsung/Apple S5L, Amlogic): 32-bit
    // registers; x0-x4 only.
    and w0, w0, #0xff
    cmp x3, #5
    b.lo 71f
    b.eq 72f
    cmp x3, #6
    b.eq 73f
    cmp x3, #7
    b.ne 79f
74:
    ldr w4, [x2, #0x0c]         // Amlogic: bit 21 TX FIFO full
    tbz w4, #21, 741f
    subs x1, x1, #1
    b.ne 74b
    b 78f
741:
    str w0, [x2]                // WFIFO
    b 79f
71:
    ldr w4, [x2, #0xb4]         // i.MX UTS: bit 4 TXFULL
    tbz w4, #4, 711f
    subs x1, x1, #1
    b.ne 71b
    b 78f
711:
    str w0, [x2, #0x40]         // URTX
    b 79f
72:
    ldr w4, [x2, #0x14]         // LPUART STAT: bit 23 TDRE
    tbnz w4, #23, 721f
    subs x1, x1, #1
    b.ne 72b
    b 78f
721:
    str w0, [x2, #0x1c]         // DATA
    b 79f
73:
    ldr w4, [x2, #0x10]         // Samsung/Apple UTRSTAT: bit 2 transmitter empty
    tbnz w4, #2, 731f
    subs x1, x1, #1
    b.ne 73b
78:
    mov x0, #1                  // no room
    ret
731:
    str w0, [x2, #0x20]         // UTXH
79:
    mov x0, #0                  // sent (an unknown type drops the byte)
    ret
.ltorg

.section .rodata
.balign 4
mode_bauds:
    .word 110, 150, 300, 600, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 0
mode_parities: .asciz "NOEMS"
mode_retries: .asciz "NEBR"

.section .data
.balign 16
// COM1 starts as the firmware left the console: 115200,N,8,1. DOS's MODE
// defaults (E,7,1) apply only to fields a MODE command leaves out.
mode_com:
    .word 115200
    .byte 'N', 8, 1, 'N', 0, 0, 0, 0, 0, 0, 0, 0
    .word 9600
    .byte 'E', 7, 1, 'N', 0, 0, 0, 0, 0, 0, 0, 0
    .word 9600
    .byte 'E', 7, 1, 'N', 0, 0, 0, 0, 0, 0, 0, 0
    .word 9600
    .byte 'E', 7, 1, 'N', 0, 0, 0, 0, 0, 0, 0, 0
mode_lpt_table:
    .byte 0, 80, 6, 'N', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    .byte 0, 80, 6, 'N', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    .byte 0, 80, 6, 'N', 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
mode_con_state:
    .short 80, 25, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
