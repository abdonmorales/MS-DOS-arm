// SPDX-License-Identifier: MIT
// Synopsys DesignWare USB 2.0 OTG core (DWC2) in host mode, as found on the
// Raspberry Pi 3 (BCM2837, registers at 3F980000h). Polled, buffer DMA mode:
// channel 0 carries control and bulk transfers synchronously, channel 1 the
// keyboard's interrupt IN without waiting. The single root port is reset
// and its device handed to usb_attach (src/usb.S). On a real Pi 3B that
// device is the onboard LAN9514 high-speed hub, so keyboards and disks sit
// behind it: the hub class driver in usb.S enumerates them, and full/low-
// speed devices behind a high-speed hub are reached with split transactions
// (start split, then complete split until it stops answering NYET).
//
// Verified on QEMU raspi3b (make pi-test), whose root port always carries a
// full-speed hub, so splits are never needed there: the split path and the
// LAN9514 have not been exercised. The controller's power domain is assumed
// on (the firmware powers it to boot from USB and the Pi UEFI uses it).
//
// The DMA master sees VideoCore bus addresses: RAM through the uncached
// alias at C0000000h. Buffers are cleaned/invalidated by VA around each
// transfer, as ARM-side caches are not coherent with it.

.equ DWC2_BASE, 0x3f980000
.equ DWC2_BUS_ALIAS, 0xc0000000
.equ DWC2_GAHBCFG, 0x008
.equ DWC2_GUSBCFG, 0x00c
.equ DWC2_GRSTCTL, 0x010
.equ DWC2_GINTSTS, 0x014
.equ DWC2_GRXFSIZ, 0x024
.equ DWC2_GNPTXFSIZ, 0x028
.equ DWC2_GSNPSID, 0x040
.equ DWC2_GHWCFG2, 0x048
.equ DWC2_HPTXFSIZ, 0x100
.equ DWC2_HCFG, 0x400
.equ DWC2_HFNUM, 0x408
.equ DWC2_HPRT, 0x440
.equ DWC2_PCGCCTL, 0xe00
.equ DWC2_HC, 0x500             // channel n at +n*20h
.equ HC_CHAR, 0
.equ HC_SPLT, 4
.equ HC_INT, 8
.equ HC_INTMSK, 12
.equ HC_TSIZ, 16
.equ HC_DMA, 20
// HPRT bits that a write would clear or toggle (W1C) and must not echo.
.equ HPRT_W1C, 0x2e             // ConnDet, Ena, EnaChng, OvrCurrChng
.equ HPRT_ENA, 4
.equ HPRT_RST, 0x100
.equ HPRT_PWR, 0x1000
// HCINT.
.equ HCI_XFERCOMPL, 1
.equ HCI_CHHLTD, 2
.equ HCI_STALL, 8
.equ HCI_NAK, 0x10
.equ HCI_ACK, 0x20
.equ HCI_NYET, 0x40
.equ HCI_ERRORS, 0x784          // AHB error, transaction, babble, frame overrun, toggle
// PIDs in HCTSIZ.
.equ PID_DATA0, 0
.equ PID_DATA1, 2
.equ PID_SETUP, 3
.equ DWC2_NAK_RETRY, 3          // result: the device NAKed (internal)

.section .text

// Returns x0 = 0 when the controller is in host mode with its port reset
// (with or without a device).
dwc2_init:
    enter
    usb_imm x19, DWC2_BASE
    ldr w2, [x19, #DWC2_GSNPSID]
    lsr w2, w2, #12
    mov w3, #0x4f54
    lsl w3, w3, #4
    orr w3, w3, #2              // 4F542xxxh: OTG 2.xx
    cmp w2, w3
    b.eq 1f
    add w3, w3, #1              // 4F543xxxh
    cmp w2, w3
    b.ne dwc2_init_fail
1:
    ldv x2, usb_dma_end         // the bus alias reaches the first GiB only
    mov x3, #0x40000000
    cmp x2, x3
    b.hi dwc2_init_fail
    ldr w2, [x19, #DWC2_GHWCFG2]
    ubfx w2, w2, #14, #4
    cmp w2, #1                  // two channels at least
    b.lo dwc2_init_fail
    add w2, w2, #1
    stv x2, dwc2_channels, x3
    ldr w2, [x19, #DWC2_GAHBCFG]
    bic w2, w2, #1              // no interrupts to the CPU
    str w2, [x19, #DWC2_GAHBCFG]
    ldr w2, [x19, #DWC2_GUSBCFG]
    bic w2, w2, #(3 << 8)       // no SRP / HNP
    bic w2, w2, #(1 << 20)      // ULPI external VBUS drive off
    bic w2, w2, #(1 << 22)      // TermSel DL pulse off
    str w2, [x19, #DWC2_GUSBCFG]
    bl dwc2_core_reset
    cbnz x0, dwc2_init_fail
    ldr w2, [x19, #DWC2_GUSBCFG]
    bic w2, w2, #(1 << 30)
    orr w2, w2, #(1 << 29)      // force host mode
    str w2, [x19, #DWC2_GUSBCFG]
    mov x0, #50
    bl usb_delay_ms
    ldr w2, [x19, #DWC2_GAHBCFG]
    orr w2, w2, #0x20           // DMA enable
    orr w2, w2, #0x10           // BCM2835: wait for AXI writes
    str w2, [x19, #DWC2_GAHBCFG]
    str wzr, [x19, #DWC2_PCGCCTL]   // PHY clock running
    ldr w2, [x19, #DWC2_HCFG]
    bic w2, w2, #7              // 30/60 MHz PHY clock, high speed allowed
    str w2, [x19, #DWC2_HCFG]
    mov w2, #512                // FIFOs (words): RX, non-periodic, periodic TX
    str w2, [x19, #DWC2_GRXFSIZ]
    movz w2, #512
    movk w2, #512, lsl #16
    str w2, [x19, #DWC2_GNPTXFSIZ]
    movz w2, #1024
    movk w2, #512, lsl #16
    str w2, [x19, #DWC2_HPTXFSIZ]
    mov w2, #((0x10 << 6) | 0x20)       // flush all TX FIFOs
    bl dwc2_flush
    mov w2, #0x10               // and the RX FIFO
    bl dwc2_flush
    bl dwc2_halt_all
    // A page for setup packets.
    mov x0, #4096
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, dwc2_init_fail
    stv x0, dwc2_setup_buf, x2
    stv xzr, dwc2_intr_pending, x2
    mov x2, #1
    stv x2, dwc2_next_addr, x3
    // Root port: power, then reset.
    ldr w2, [x19, #DWC2_HPRT]
    tst w2, #HPRT_PWR
    b.ne 2f
    mov w4, #HPRT_W1C
    bic w2, w2, w4
    orr w2, w2, #HPRT_PWR
    str w2, [x19, #DWC2_HPRT]
2:
    mov x0, #100
    bl usb_delay_ms
    address x2, usb_hc
    address x3, dwc2_address
    str x3, [x2, #HC_ADDRESS]
    address x3, dwc2_control
    str x3, [x2, #HC_CONTROL]
    address x3, dwc2_bulk
    str x3, [x2, #HC_BULK]
    address x3, dwc2_intr
    str x3, [x2, #HC_INTR]
    address x3, dwc2_configure
    str x3, [x2, #HC_CONFIGURE]
    address x3, dwc2_reset_ep
    str x3, [x2, #HC_RESET_EP]
    mov x3, #1
    str x3, [x2, #HC_FLAGS]
    usb_say "USB: DWC2 controller\r\n"
    ldr w2, [x19, #DWC2_HPRT]
    tbz w2, #0, 8f              // nothing connected
    mov w4, #HPRT_W1C
    bic w2, w2, w4
    orr w2, w2, #HPRT_RST
    str w2, [x19, #DWC2_HPRT]
    mov x0, #60                 // reset for 50 ms or more
    bl usb_delay_ms
    ldr w2, [x19, #DWC2_HPRT]
    mov w4, #HPRT_W1C
    bic w2, w2, w4
    bic w2, w2, #HPRT_RST
    str w2, [x19, #DWC2_HPRT]
    usb_imm x0, 500000
    bl usb_deadline
    mov x20, x0
3:
    ldr w2, [x19, #DWC2_HPRT]
    tbnz w2, #2, 4f             // enabled
    mov x0, x20
    bl usb_expired
    cbz x0, 3b
    b 8f
4:
    mov x0, #20                 // reset recovery
    bl usb_delay_ms
    ldr w2, [x19, #DWC2_HPRT]
    ubfx w3, w2, #17, #2        // 0 high, 1 full, 2 low speed
    mov w4, #HPRT_W1C           // acknowledge the change bits, keep enabled
    bic w2, w2, w4
    mov w4, #0x2a
    orr w2, w2, w4
    str w2, [x19, #DWC2_HPRT]
    mov x1, #3
    cmp w3, #1
    mov x4, #1
    csel x1, x4, x1, eq
    cmp w3, #2
    mov x4, #2
    csel x1, x4, x1, eq
    mov x0, #1
    mov x2, #0
    bl usb_attach
8:
    mov x0, #0
    leave
dwc2_init_fail:
    mov x0, #1
    leave

// Core soft reset. x19 = base. Returns x0 = 0.
dwc2_core_reset:
    enter
    usb_imm x0, 100000
    bl usb_deadline
    mov x20, x0
1:
    ldr w2, [x19, #DWC2_GRSTCTL]
    tbnz w2, #31, 2f            // AHB idle
    mov x0, x20
    bl usb_expired
    cbz x0, 1b
    b 9f
2:
    mov w2, #1
    str w2, [x19, #DWC2_GRSTCTL]
    usb_imm x0, 100000
    bl usb_deadline
    mov x20, x0
3:
    ldr w2, [x19, #DWC2_GRSTCTL]
    tbz w2, #0, 4f
    mov x0, x20
    bl usb_expired
    cbz x0, 3b
    b 9f
4:
    mov x0, #100
    bl usb_delay_ms
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// w2 = GRSTCTL flush bits; waits for them to clear (bounded).
dwc2_flush:
    frame
    str w2, [x19, #DWC2_GRSTCTL]
    stp x20, x21, [sp, #-16]!
    mov w21, w2
    usb_imm x0, 10000
    bl usb_deadline
    mov x20, x0
1:
    ldr w2, [x19, #DWC2_GRSTCTL]
    tst w2, w21
    b.eq 2f
    mov x0, x20
    bl usb_expired
    cbz x0, 1b
2:
    ldp x20, x21, [sp], #16
    unframe

// Disables every channel (firmware may have left some running).
dwc2_halt_all:
    enter
    ldv x20, dwc2_channels
    mov x21, #0
1:
    cmp x21, x20
    b.hs 2f
    mov x0, x21
    bl dwc2_halt
    add x21, x21, #1
    b 1b
2:
    leave

// x0 = channel: disable it and wait (bounded) until the core lets go.
dwc2_halt:
    enter
    usb_imm x19, DWC2_BASE
    add x19, x19, #DWC2_HC
    add x19, x19, x0, lsl #5
    ldr w2, [x19, #HC_CHAR]
    tbz w2, #31, 3f
    orr w2, w2, #(3 << 30)      // ChEna | ChDis
    str w2, [x19, #HC_CHAR]
    usb_imm x0, 20000
    bl usb_deadline
    mov x20, x0
1:
    ldr w2, [x19, #HC_CHAR]
    tbz w2, #31, 3f
    mov x0, x20
    bl usb_expired
    cbz x0, 1b
3:
    mov w2, #-1
    str w2, [x19, #HC_INT]
    leave

// x0 = device, x1 = endpoint address. Returns x0 = next PID for it
// (DATA0/DATA1) from USBD_TOGGLE. Leaf.
dwc2_toggle_bit:
    and x2, x1, #0xf
    tbz x1, #7, 1f
    b 2f
1:
    add x2, x2, #16
2:
    ldr x3, [x0, #USBD_TOGGLE]
    lsr x3, x3, x2
    and x3, x3, #1
    lsl x0, x3, #1              // 0 DATA0, 2 DATA1
    ret

// x0 = device, x1 = endpoint address, x2 = PID now due (DATA0 / DATA1).
// Leaf.
dwc2_set_toggle:
    and x3, x1, #0xf
    tbnz x1, #7, 1f
    add x3, x3, #16
1:
    mov x4, #1
    lsl x4, x4, x3
    ldr x5, [x0, #USBD_TOGGLE]
    bic x5, x5, x4
    cmp x2, #PID_DATA1
    b.ne 2f
    orr x5, x5, x4
2:
    str x5, [x0, #USBD_TOGGLE]
    ret

// Programs channel x20 for one transfer and enables it; no waiting.
// x19 = device, x21 = endpoint address | type << 40 | mps << 16 (word),
// x22 = buffer, x23 = bytes, x24 = PID, x25 = HCSPLT value.
// Returns x0 = the channel's registers.
dwc2_start:
    frame
    usb_imm x0, DWC2_BASE
    add x0, x0, #DWC2_HC
    add x0, x0, x20, lsl #5
    mov w2, #-1
    str w2, [x0, #HC_INT]
    mov w2, #0x7ff
    str w2, [x0, #HC_INTMSK]
    str w25, [x0, #HC_SPLT]
    ubfx x3, x21, #16, #11      // max packet size
    cbnz x3, 1f
    ldr x3, [x19, #USBD_MPS0]
1:
    // Packets: at least one. IN transfers ask for whole packets.
    add x4, x23, x3
    sub x4, x4, #1
    udiv x4, x4, x3
    cmp x4, #1
    csinc x4, x4, xzr, hs
    mov x5, x23
    tbz x21, #7, 2f
    mul x5, x4, x3
2:
    cbz x25, 21f                // a split moves one packet at a time
    mov x4, #1
    cmp x5, x3
    csel x5, x3, x5, hi
21:
    orr x6, x5, x4, lsl #19
    orr x6, x6, x24, lsl #29
    str w6, [x0, #HC_TSIZ]
    mov x6, x22
    orr x6, x6, #DWC2_BUS_ALIAS
    str w6, [x0, #HC_DMA]
    // HCCHAR: size, endpoint, direction, low speed, type, one packet per
    // frame, address, odd frame for periodic transfers.
    and x6, x3, #0x7ff
    and x7, x21, #0xf
    orr x6, x6, x7, lsl #11
    ubfx x7, x21, #7, #1
    orr x6, x6, x7, lsl #15
    ldr x7, [x19, #USBD_SPEED]
    cmp x7, #2
    b.ne 3f
    orr x6, x6, #(1 << 17)
3:
    ubfx x7, x21, #40, #2
    orr x6, x6, x7, lsl #18
    orr x6, x6, #(1 << 20)
    ldr x8, [x19, #USBD_ADDR]
    and x8, x8, #0x7f
    orr x6, x6, x8, lsl #22
    cmp x7, #USB_EPT_INTR
    b.ne 4f
    usb_imm x8, DWC2_BASE
    ldr w8, [x8, #DWC2_HFNUM]
    tbnz w8, #0, 4f             // next frame odd if this one is even
    orr x6, x6, #(1 << 29)
4:
    orr x6, x6, #(1 << 31)
    dsb sy
    str w6, [x0, #HC_CHAR]
    unframe

// x0 = channel registers, x1 = deadline: waits for the channel to halt.
// Returns x0 = HCINT, or 0 after halting a channel that timed out.
dwc2_wait:
    enter
    mov x19, x0
    mov x20, x1
1:
    ldr w2, [x19, #HC_INT]
    tbnz w2, #1, 2f             // halted
    mov x0, x20
    bl usb_expired
    cbz x0, 1b
    usb_imm x2, DWC2_BASE + DWC2_HC
    sub x0, x19, x2
    lsr x0, x0, #5
    bl dwc2_halt
    mov x0, #0
    leave
2:
    mov x0, x2
    leave

// One transfer on channel 0, waiting for it: x0 = device, x1 = endpoint
// word (type in bits 40-41; endpoint 0 for control), x2 = buffer, x3 =
// bytes, x4 = PID, x5 = timeout (µs). NAKs are retried until the timeout
// unless x6 = 1 (then the result is DWC2_NAK_RETRY). Returns x0 = result,
// x1 = bytes moved, x2 = PID for the next transfer.
dwc2_transfer:
    enter
    mov x19, x0
    mov x21, x1
    mov x22, x2
    mov x23, x3
    mov x24, x4
    mov x26, x6
    mov x20, #0                 // channel 0
    mov x0, x5
    bl usb_deadline
    mov x27, x0
    mov x0, x22
    mov x1, x23
    tbz x21, #7, 1f
    ubfx x2, x21, #16, #11      // IN: the controller writes whole packets
    cbnz x2, 11f
    ldr x2, [x19, #USBD_MPS0]
11:
    add x1, x1, x2
1:
    bl usb_clean
    mov x28, #0                 // bytes done
    ldr x25, [x19, #USBD_TT]
    cbnz x25, dwc2_split_transfer
    mov x25, #0
2:
    bl dwc2_start
    mov x1, x27
    bl dwc2_wait
    cbz x0, 8f
    tst w0, #HCI_XFERCOMPL
    b.ne 5f
    tst w0, #HCI_STALL
    b.ne 6f
    tst w0, #HCI_NAK
    b.eq 8f                     // halted on an error
    cbnz x26, 7f
    mov x0, x27
    bl usb_expired
    cbz x0, 2b
    b 8f
5:
    usb_imm x2, DWC2_BASE + DWC2_HC
    ldr w3, [x2, #HC_TSIZ]
    ubfx x24, x3, #29, #2       // the toggle now due
    and x3, x3, #0x7ffff        // bytes left
    mov x1, x23
    tbz x21, #7, 51f
    ubfx x4, x21, #16, #11      // IN: requested whole packets less what's left
    cbnz x4, 52f
    ldr x4, [x19, #USBD_MPS0]
52:
    add x1, x23, x4
    sub x1, x1, #1
    udiv x1, x1, x4
    cmp x1, #1
    csinc x1, x1, xzr, hs
    mul x1, x1, x4
    subs x1, x1, x3
    csel x1, xzr, x1, lo
    cmp x1, x23
    csel x1, x23, x1, hi
    mov x0, x22
    mov x28, x1
    mov x1, x23
    bl usb_inval
    mov x1, x28
51:
    mov x0, #USB_OK
    mov x2, x24
    leave
6:
    mov x0, #USB_STALL
    mov x1, #0
    mov x2, #PID_DATA0
    leave
7:
    mov x0, #DWC2_NAK_RETRY
    mov x1, #0
    mov x2, x24
    leave
8:
    mov x0, #USB_ERROR
    mov x1, #0
    mov x2, x24
    leave

// The same transfer as split transactions through the high-speed hub's
// transaction translator, one packet at a time. Registers as above, x25 =
// USBD_TT (hub device index + 1, port << 8).
dwc2_split_transfer:
    and x2, x25, #0xff
    sub x2, x2, #1
    address x3, usb_devs
    mov x4, #USBD_SIZE
    madd x3, x2, x4, x3
    ldr x3, [x3, #USBD_ADDR]    // the hub's address
    ubfx x4, x25, #8, #7        // its port
    orr x25, x4, x3, lsl #7
    orr x25, x25, #(3 << 14)    // XactPos: all
    orr x25, x25, #(1 << 31)    // SpltEna
    mov x9, #8                  // error retries
    str x9, [sp, #-16]!
1:
    // Start split for the next packet.
    sub x23, x23, x28
    add x22, x22, x28
    bl dwc2_start
    add x23, x23, x28
    sub x22, x22, x28
    mov x1, x27
    bl dwc2_wait
    cbz x0, 9f
    tst w0, #HCI_STALL
    b.ne 7f
    tst w0, #HCI_NAK
    b.ne 6f
    tst w0, #HCI_ACK
    b.eq 8f
2:
    // Complete split until the translator has the answer.
    usb_imm x2, DWC2_BASE + DWC2_HC
    ldr w3, [x2, #HC_SPLT]
    orr w3, w3, #(1 << 16)
    str w3, [x2, #HC_SPLT]
    mov w3, #-1
    str w3, [x2, #HC_INT]
    ldr w3, [x2, #HC_CHAR]
    orr w3, w3, #(1 << 31)
    bic w3, w3, #(1 << 30)
    str w3, [x2, #HC_CHAR]
    mov x0, x2
    mov x1, x27
    bl dwc2_wait
    cbz x0, 9f
    tst w0, #HCI_STALL
    b.ne 7f
    tst w0, #HCI_NYET
    b.ne 21f
    tst w0, #HCI_NAK
    b.ne 6f
    tst w0, #HCI_XFERCOMPL
    b.eq 8f
    // One packet done.
    usb_imm x2, DWC2_BASE + DWC2_HC
    ldr w3, [x2, #HC_TSIZ]
    ubfx x24, x3, #29, #2
    and x3, x3, #0x7ffff
    ubfx x4, x21, #16, #11
    cbnz x4, 3f
    ldr x4, [x19, #USBD_MPS0]
3:
    sub x5, x23, x28            // what this packet asked for
    cmp x5, x4
    csel x5, x4, x5, hi
    tbz x21, #7, 4f
    mov x5, x4
    subs x5, x5, x3             // IN: a packet less what is left
    csel x5, xzr, x5, lo
4:
    add x28, x28, x5
    cmp x28, x23
    b.hs 5f
    cmp x5, x4                  // short packet: the transfer ends
    b.lo 5f
    b 1b
21:
    mov x0, x27
    bl usb_expired
    cbz x0, 2b
    b 9f
5:
    cmp x28, x23
    csel x28, x23, x28, hi
    tbz x21, #7, 51f
    mov x0, x22
    mov x1, x23
    bl usb_inval
51:
    add sp, sp, #16
    mov x0, #USB_OK
    mov x1, x28
    mov x2, x24
    leave
6:
    cbnz x26, 61f
    mov x0, x27
    bl usb_expired
    cbz x0, 1b
    b 9f
61:
    add sp, sp, #16
    mov x0, #DWC2_NAK_RETRY
    mov x1, #0
    mov x2, x24
    leave
7:
    add sp, sp, #16
    mov x0, #USB_STALL
    mov x1, #0
    mov x2, #PID_DATA0
    leave
8:
    ldr x9, [sp]                // transaction error: retry a few times
    subs x9, x9, #1
    str x9, [sp]
    b.ne 1b
9:
    add sp, sp, #16
    mov x0, #USB_ERROR
    mov x1, #0
    mov x2, x24
    leave

// ---------------------------------------------------------------------------
// Host controller entry points (usb_hc).

// x0 = device at address 0: read EP0's size, then SET_ADDRESS.
dwc2_address:
    enter
    mov x19, x0
    str xzr, [x19, #USBD_ADDR]
    usb_setup x1, 0x80, 6, 0x0100, 0, 8
    ldv x2, usb_ctrl_buf
    bl dwc2_control
    cbnz x0, 9f
    ldv x0, usb_ctrl_buf
    mov x1, #8
    bl usb_inval
    ldrb w2, [x0, #7]
    cmp w2, #8
    b.eq 1f
    cmp w2, #16
    b.eq 1f
    cmp w2, #32
    b.eq 1f
    cmp w2, #64
    b.ne 9f
1:
    str x2, [x19, #USBD_MPS0]
    ldv x20, dwc2_next_addr
    cmp x20, #127
    b.hi 9f
    mov x0, x19
    usb_setup x1, 0x00, 5, 0, 0, 0
    orr x1, x1, x20, lsl #16
    ldv x2, usb_ctrl_buf
    bl dwc2_control
    cbnz x0, 9f
    add x2, x20, #1
    stv x2, dwc2_next_addr, x3
    str x20, [x19, #USBD_ADDR]
    mov x0, #10                 // SET_ADDRESS recovery
    bl usb_delay_ms
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// x0 = device, x1 = setup packet, x2 = data buffer. Returns x0.
dwc2_control:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    lsr x22, x20, #48           // wLength
    ubfx x23, x20, #7, #1       // data in
    ldv x24, dwc2_setup_buf
    str x20, [x24]
    // SETUP.
    mov x0, x19
    usb_imm x1, (0 << 40)       // endpoint 0 OUT, control
    mov x2, x24
    mov x3, #8
    mov x4, #PID_SETUP
    usb_imm x5, 1000000
    mov x6, #0
    bl dwc2_transfer
    cbnz x0, 9f
    // DATA, starting with DATA1.
    cbz x22, 1f
    mov x0, x19
    lsl x1, x23, #7
    mov x2, x21
    mov x3, x22
    mov x4, #PID_DATA1
    usb_imm x5, 2000000
    mov x6, #0
    bl dwc2_transfer
    cbnz x0, 9f
1:
    // STATUS: the other direction (IN when there was no data), DATA1.
    mov x0, x19
    mov x1, #0x80
    cbz x22, 2f
    cbz x23, 2f
    mov x1, #0
2:
    mov x2, x24
    add x2, x2, #64
    mov x3, #0
    mov x4, #PID_DATA1
    usb_imm x5, 2000000
    mov x6, #0
    bl dwc2_transfer
9:
    cmp x0, #DWC2_NAK_RETRY
    mov x1, #USB_ERROR
    csel x0, x1, x0, eq
    leave

// x0 = device, x1 = endpoint word, x2 = buffer, x3 = length. Returns x0,
// x1 = bytes.
dwc2_bulk:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    and x1, x20, #0xff
    bl dwc2_toggle_bit
    mov x4, x0
    mov x0, x19
    mov x1, x20
    mov x2, x21
    mov x3, x22
    usb_imm x5, 10000000
    mov x6, #0
    bl dwc2_transfer
    mov x21, x0
    mov x22, x1
    cmp x0, #USB_OK
    b.ne 1f
    mov x0, x19
    and x1, x20, #0xff
    bl dwc2_set_toggle
1:
    mov x0, x21
    mov x1, x22
    cmp x0, #DWC2_NAK_RETRY
    mov x2, #USB_ERROR
    csel x0, x2, x0, eq
    leave

// x0 = device, x1 = interrupt IN endpoint word, x2 = buffer, x3 = length.
// Never waits long: without a translator the transfer runs on channel 1
// while the caller goes on; behind one, a split is tried at most every
// bInterval. Returns x0 = 0 with x1 = bytes, 1 none yet, 2 error.
dwc2_intr:
    enter
    mov x19, x0
    mov x21, x1
    mov x22, x2
    mov x23, x3
    ldr x2, [x19, #USBD_TT]
    cbnz x2, dwc2_intr_split
    ldv x2, dwc2_intr_pending
    cbnz x2, 2f
    // Rate limit: one transfer per bInterval (at least 8 ms).
    ldv x0, dwc2_intr_next
    bl usb_expired
    cbz x0, 7f
    ubfx x0, x21, #32, #8
    cmp x0, #8
    mov x2, #8
    csel x0, x2, x0, lo
    mov x2, #1000
    mul x0, x0, x2
    bl usb_deadline
    stv x0, dwc2_intr_next, x2
    mov x0, x22
    mov x1, x23
    bl usb_clean
    mov x0, x19
    and x1, x21, #0xff
    bl dwc2_toggle_bit
    mov x24, x0
    mov x20, #1                 // channel 1
    mov x25, #0
    bl dwc2_start
    mov x2, #1
    stv x2, dwc2_intr_pending, x3
    b 7f
2:
    usb_imm x24, DWC2_BASE + DWC2_HC + 32
    ldr w2, [x24, #HC_INT]
    tbz w2, #1, 7f              // still running
    stv xzr, dwc2_intr_pending, x3
    tst w2, #HCI_XFERCOMPL
    b.ne 3f
    tst w2, #HCI_NAK
    b.ne 7f
    mov x0, #USB_ERROR
    leave
3:
    ldr w3, [x24, #HC_TSIZ]
    ubfx x2, x3, #29, #2
    and x24, x3, #0x7ffff       // bytes left of the packet asked for
    mov x0, x19
    and x1, x21, #0xff
    bl dwc2_set_toggle
    ubfx x2, x21, #16, #11
    subs x1, x2, x24
    csel x1, xzr, x1, lo
    cmp x1, x23
    csel x1, x23, x1, hi
    mov x0, #USB_OK
    leave
7:
    mov x0, #1
    leave
dwc2_intr_split:
    ldv x0, dwc2_intr_next
    bl usb_expired
    cbz x0, 7b
    ubfx x0, x21, #32, #8
    cmp x0, #8
    mov x2, #8
    csel x0, x2, x0, lo
    mov x2, #1000
    mul x0, x0, x2
    bl usb_deadline
    stv x0, dwc2_intr_next, x2
    mov x0, x19
    and x1, x21, #0xff
    bl dwc2_toggle_bit
    mov x4, x0
    mov x0, x19
    mov x1, x21
    mov x2, x22
    mov x3, x23
    usb_imm x5, 20000
    mov x6, #1                  // a NAK means no report
    bl dwc2_transfer
    cmp x0, #DWC2_NAK_RETRY
    b.eq 7b
    cbnz x0, 8f
    mov x20, x1
    mov x0, x19
    and x1, x21, #0xff
    bl dwc2_set_toggle
    mov x1, x20
    mov x0, #USB_OK
    leave
8:
    mov x0, #USB_ERROR
    leave

// x0 = device: all endpoints start at DATA0.
dwc2_configure:
    str xzr, [x0, #USBD_TOGGLE]
    stv xzr, dwc2_intr_pending, x2
    mov x0, #0
    ret

// x0 = device, x1 = endpoint word: DATA0 again after a halt.
dwc2_reset_ep:
    frame
    and x1, x1, #0xff
    mov x2, #PID_DATA0
    bl dwc2_set_toggle
    unframe

.section .bss
.balign 8
dwc2_channels: .skip 8
dwc2_setup_buf: .skip 8
dwc2_next_addr: .skip 8
dwc2_intr_pending: .skip 8
dwc2_intr_next: .skip 8
.section .text
