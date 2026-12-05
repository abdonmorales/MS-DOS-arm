// SPDX-License-Identifier: MIT
// xHCI host controller driver (eXtensible Host Controller Interface 1.x),
// polled, for native mode on PCI machines. The controller is found by class
// code 0C0330h on the ECAM space the platform layer took from ACPI MCFG;
// UEFI has already assigned its BARs. The driver takes it from the
// firmware (USBLEGSUP handoff), resets it and runs one command ring, one
// event ring (no interrupts: the ring is simply read) and a transfer ring
// per endpoint in use. Root-hub ports are reset and their devices handed to
// usb_attach (src/usb.S); hubs work through route strings.
//
// Limits: one controller (the first found), at most 8 device slots, one TD
// in flight per endpoint, 64 scratchpad buffers. Transfers use buffers from
// the USB DMA pool, which never cross a 64 KiB boundary.
//
// Raspberry Pi 4: its VL805 xHCI sits behind the BCM2711 PCIe root complex,
// which src/bcm2711_pcie.S reuses or brings up (native mode); it hands the
// BAR0 address to xhci_attach_mmio. None of that has been run on hardware.

.equ XHCI_RING_TRBS, 256        // one page; the last TRB links back
.equ XHCI_EVT_TRBS, 256
.equ XHCI_MAX_SLOTS, 8
.equ XHCI_MAX_SCRATCH, 64
.equ XHCI_RS_SIZE, 32           // ring state: base, index, cycle, pending
// TRB types.
.equ TRB_NORMAL, 1
.equ TRB_SETUP, 2
.equ TRB_DATA, 3
.equ TRB_STATUS, 4
.equ TRB_LINK, 6
.equ TRB_ENABLE_SLOT, 9
.equ TRB_ADDRESS, 11
.equ TRB_CONFIGURE, 12
.equ TRB_EVALUATE, 13
.equ TRB_RESET_EP, 14
.equ TRB_STOP_EP, 15
.equ TRB_SET_DEQ, 16
.equ TRB_EV_TRANSFER, 32
.equ TRB_EV_COMMAND, 33
.equ TRB_IOC, 0x20
.equ TRB_ISP, 0x04
.equ TRB_IDT, 0x40
// PORTSC.
.equ PORTSC_CCS, 1
.equ PORTSC_PED, 2
.equ PORTSC_PR, 0x10
.equ PORTSC_PP, 0x200
.equ PORTSC_PRC, 0x200000
.equ PORTSC_CHANGES, 0xfe0000   // CSC .. CEC, write 1 to clear
.equ PORTSC_KEEP, 0x0e000200    // PP and the wake enables survive a write

.section .text

// x0 = MMIO base of a controller the platform already found and enabled
// (the Pi 4's VL805, src/bcm2711_pcie.S): same as xhci_init, minus the PCI
// scan and BAR sizing. Returns x0 = 0 when it is running.
xhci_attach_mmio:
    enter
    mov x20, x0
    mov x23, #0x10000
    b xhci_have_mmio

// Returns x0 = 0 when a controller is running (with or without devices).
xhci_init:
    enter
    ldv x2, plat_ecam
    cbz x2, xhci_init_fail
    bl xhci_find
    cbz x0, xhci_init_fail
    mov x19, x0                 // config space
    ldr w2, [x19, #0x10]        // BAR0: memory, maybe 64-bit
    tbnz w2, #0, xhci_init_fail
    and x20, x2, #0xfffffff0
    and w3, w2, #6
    cmp w3, #4
    b.ne 1f
    ldr w3, [x19, #0x14]
    orr x20, x20, x3, lsl #32
1:
    cbz x20, xhci_init_fail
    // BAR size (decoding off while the BAR reads back its mask), so the
    // kernel's page tables can map all of it as Device memory: by default
    // they cover MMIO below 1 TiB only.
    ldrh w2, [x19, #4]
    bic w2, w2, #7
    strh w2, [x19, #4]
    ldr w22, [x19, #0x10]
    mov w2, #-1
    str w2, [x19, #0x10]
    ldr w23, [x19, #0x10]
    str w22, [x19, #0x10]
    mov x24, #0xffffffff        // 32-bit BAR: the high half is all ones
    and w3, w22, #6
    cmp w3, #4
    b.ne 11f
    ldr w22, [x19, #0x14]
    mov w2, #-1
    str w2, [x19, #0x14]
    ldr w24, [x19, #0x14]
    str w22, [x19, #0x14]
11:
    and x23, x23, #0xfffffff0
    orr x23, x23, x24, lsl #32
    neg x23, x23                // size
    mov x2, #0x10000
    cmp x23, x2
    csel x23, x2, x23, lo       // at least the 64 KiB xHCI expects
    ldrh w2, [x19, #4]
    orr w2, w2, #6              // memory space + bus master
    strh w2, [x19, #4]
xhci_have_mmio:
    mov x0, x20
    add x1, x20, x23
    bl mmu_map_device           // no-op unless the kernel's tables are live
    stv x20, xhci_cap, x2
    ldrb w2, [x20]              // CAPLENGTH
    add x21, x20, x2
    stv x21, xhci_op, x2
    ldr w2, [x20, #0x18]        // RTSOFF
    and x2, x2, #0xffffffe0
    add x2, x20, x2
    stv x2, xhci_rt, x3
    ldr w2, [x20, #0x14]        // DBOFF
    and x2, x2, #0xfffffffc
    add x2, x20, x2
    stv x2, xhci_db, x3
    ldr w2, [x20, #4]           // HCSPARAMS1
    lsr w3, w2, #24
    stv x3, xhci_nports, x4
    and w2, w2, #0xff
    cbz w2, xhci_init_fail
    cmp w2, #XHCI_MAX_SLOTS
    mov w3, #XHCI_MAX_SLOTS
    csel w2, w3, w2, hi
    stv x2, xhci_nslots, x3
    ldr w2, [x20, #0x10]        // HCCPARAMS1
    tbnz w2, #0, 2f             // AC64: 64-bit addresses
    ldv x3, usb_dma_end         // a 32-bit controller needs the pool low
    mov x4, #0x100000000
    cmp x3, x4
    b.hi xhci_init_fail
2:
    mov x3, #32
    tst w2, #4                  // CSZ: 64-byte contexts
    mov x4, #64
    csel x3, x4, x3, ne
    stv x3, xhci_csz, x4
    bl xhci_handoff
    bl xhci_reset
    cbnz x0, xhci_init_dead
    ldr w2, [x21, #8]           // PAGESIZE: 4 KiB pages supported
    tbz w2, #0, xhci_init_dead
    // Device context base array (ERST shares its page at +2048), command
    // ring, event ring.
    mov x0, #4096
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, xhci_init_dead
    stv x0, xhci_dcbaa, x2
    mov x22, x0
    mov x0, #4096
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, xhci_init_dead
    address x2, xhci_cmd_rs
    str x0, [x2]
    str xzr, [x2, #8]
    mov x3, #1
    str x3, [x2, #16]
    mov x0, #4096
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, xhci_init_dead
    stv x0, xhci_evt, x2
    stv xzr, xhci_evt_idx, x2
    mov x2, #1
    stv x2, xhci_evt_cyc, x3
    add x23, x22, #2048         // ERST: one segment
    str x0, [x23]
    mov w2, #XHCI_EVT_TRBS
    str w2, [x23, #8]
    str wzr, [x23, #12]
    // Scratchpad buffers the controller may ask for.
    ldr w2, [x20, #8]           // HCSPARAMS2
    ubfx w3, w2, #27, #5
    ubfx w4, w2, #21, #5
    orr w24, w3, w4, lsl #5
    cbz w24, 3f
    cmp w24, #XHCI_MAX_SCRATCH
    b.hi xhci_init_dead
    mov x0, #4096
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, xhci_init_dead
    mov x25, x0
    str x25, [x22]              // DCBAA[0]
    mov x26, #0
2:
    mov x0, #4096
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, xhci_init_dead
    str x0, [x25, x26, lsl #3]
    add x26, x26, #1
    cmp x26, x24
    b.lo 2b
    mov x0, x25
    mov x1, #4096
    bl usb_clean
3:
    mov x0, x22
    mov x1, #4096
    bl usb_clean
    // Program the operational and runtime registers, then run.
    ldv x2, xhci_nslots
    str w2, [x21, #0x38]        // CONFIG: MaxSlotsEn
    str w22, [x21, #0x30]       // DCBAAP
    lsr x2, x22, #32
    str w2, [x21, #0x34]
    address x2, xhci_cmd_rs
    ldr x2, [x2]
    orr x3, x2, #1              // CRCR: ring, RCS = 1
    str w3, [x21, #0x18]
    lsr x3, x2, #32
    str w3, [x21, #0x1c]
    ldv x24, xhci_rt
    mov w2, #1
    str w2, [x24, #0x28]        // ERSTSZ
    ldv x2, xhci_evt
    str w2, [x24, #0x38]        // ERDP
    lsr x3, x2, #32
    str w3, [x24, #0x3c]
    str w23, [x24, #0x30]       // ERSTBA (last: it starts the event ring)
    lsr x3, x23, #32
    str w3, [x24, #0x34]
    mov w2, #1
    str w2, [x24, #0x20]        // IMAN: clear IP, interrupts stay disabled
    dsb sy
    mov w2, #1
    str w2, [x21]               // USBCMD: Run
    usb_imm x0, 100000
    bl usb_deadline
    mov x25, x0
4:
    ldr w2, [x21, #4]
    tbz w2, #0, 5f              // HCHalted clear
    mov x0, x25
    bl usb_expired
    cbz x0, 4b
    b xhci_init_dead
5:
    address x2, usb_hc
    address x3, xhci_address
    str x3, [x2, #HC_ADDRESS]
    address x3, xhci_control
    str x3, [x2, #HC_CONTROL]
    address x3, xhci_bulk
    str x3, [x2, #HC_BULK]
    address x3, xhci_intr
    str x3, [x2, #HC_INTR]
    address x3, xhci_configure
    str x3, [x2, #HC_CONFIGURE]
    address x3, xhci_reset_ep
    str x3, [x2, #HC_RESET_EP]
    mov x3, #1                  // hubs supported
    str x3, [x2, #HC_FLAGS]
    usb_say "USB: xHCI controller, "
    ldv x0, xhci_nports
    bl usb_print_dec
    usb_say " ports\r\n"
    bl xhci_ports
    mov x0, #0
    leave
xhci_init_dead:
    usb_say "USB: xHCI controller did not start\r\n"
    ldv x2, xhci_op             // leave it halted
    cbz x2, xhci_init_fail
    str wzr, [x2]
xhci_init_fail:
    mov x0, #1
    leave

// Scans PCI for class 0C0330h. Returns x0 = its config space, or 0.
xhci_find:
    enter
    ldv x19, plat_bus_start
1:
    ldv x2, plat_bus_end
    cmp x19, x2
    b.hi 9f
    mov x20, #0
2:
    mov x21, #0
3:
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl plat_pci_cfg
    mov x22, x0
    ldr w2, [x22]
    mov w3, #0xffff
    and w4, w2, w3
    cmp w4, w3
    b.eq 5f                     // nothing here
    ldr w2, [x22, #8]
    lsr w2, w2, #8
    movz w3, #0x0330
    movk w3, #0x0c, lsl #16
    cmp w2, w3
    b.ne 4f
    mov x0, x22
    leave
4:
    cbnz x21, 5f
    ldrb w2, [x22, #14]         // multi-function?
    tbz w2, #7, 6f
5:
    add x21, x21, #1
    cmp x21, #8
    b.lo 3b
6:
    add x20, x20, #1
    cmp x20, #32
    b.lo 2b
    add x19, x19, #1
    b 1b
9:
    mov x0, #0
    leave

// BIOS/OS handoff through the USB Legacy Support capability, and SMIs off.
xhci_handoff:
    enter
    ldv x19, xhci_cap
    ldr w2, [x19, #0x10]
    lsr w2, w2, #16             // xECP, in dwords
    cbz w2, 9f
    add x20, x19, x2, lsl #2
    mov x21, #64                // loop guard
1:
    ldr w2, [x20]
    and w3, w2, #0xff
    cmp w3, #1
    b.ne 5f
    tbz w2, #16, 4f             // BIOS does not own it
    orr w2, w2, #(1 << 24)      // OS owned semaphore
    str w2, [x20]
    usb_imm x0, 1000000
    bl usb_deadline
    mov x22, x0
2:
    ldr w2, [x20]
    tbz w2, #16, 4f
    mov x0, x22
    bl usb_expired
    cbz x0, 2b
    ldr w2, [x20]               // firmware never let go: take it
    bic w2, w2, #(1 << 16)
    str w2, [x20]
4:
    ldr w2, [x20, #4]           // USBLEGCTLSTS: SMI enables off, status cleared
    mov w3, #0xe011
    bic w2, w2, w3
    orr w2, w2, #0xe0000000
    str w2, [x20, #4]
    b 9f
5:
    ubfx w3, w2, #8, #8
    cbz w3, 9f
    add x20, x20, x3, lsl #2
    subs x21, x21, #1
    b.ne 1b
9:
    leave

// Halt, then reset. Returns x0 = 0 when the controller is ready.
xhci_reset:
    enter
    ldv x19, xhci_op
    ldr w2, [x19]
    bic w2, w2, #1
    str w2, [x19]
    usb_imm x0, 100000
    bl usb_deadline
    mov x20, x0
1:
    ldr w2, [x19, #4]
    tbnz w2, #0, 2f             // HCHalted
    mov x0, x20
    bl usb_expired
    cbz x0, 1b
    b 9f
2:
    mov w2, #2                  // HCRST
    str w2, [x19]
    mov x0, #2
    bl usb_delay_ms
    usb_imm x0, 1000000
    bl usb_deadline
    mov x20, x0
3:
    ldr w2, [x19]
    tbnz w2, #1, 4f
    ldr w2, [x19, #4]
    tbz w2, #11, 5f             // Controller Not Ready clear
4:
    mov x0, x20
    bl usb_expired
    cbz x0, 3b
    b 9f
5:
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// Powers, resets and enumerates the root-hub ports.
xhci_ports:
    enter
    ldv x19, xhci_op
    add x19, x19, #0x400
    ldv x20, xhci_nports
    mov x21, #0
1:
    cmp x21, x20
    b.hs 2f
    add x2, x19, x21, lsl #4
    ldr w3, [x2]
    tst w3, #PORTSC_PP
    b.ne 11f
    mov w3, #PORTSC_PP          // power on (controllers with PPC)
    str w3, [x2]
11:
    add x21, x21, #1
    b 1b
2:
    mov x0, #100                // power good and USB 3 link training
    bl usb_delay_ms
    mov x21, #0
3:
    cmp x21, x20
    b.hs 9f
    add x22, x19, x21, lsl #4
    ldr w2, [x22]
    tst w2, #PORTSC_CCS
    b.eq 8f
    tst w2, #PORTSC_PED
    b.ne 6f
    // USB 2 port: reset it to enable it (USB 3 ports enable on their own).
    usb_imm w3, PORTSC_KEEP
    and w3, w2, w3
    orr w3, w3, #PORTSC_PR
    str w3, [x22]
    usb_imm x0, 500000
    bl usb_deadline
    mov x23, x0
4:
    mov x0, #5
    bl usb_delay_ms
    ldr w2, [x22]
    tst w2, #PORTSC_PRC
    b.ne 5f
    mov x0, x23
    bl usb_expired
    cbz x0, 4b
    b 8f
5:
    mov x0, #20                 // reset recovery
    bl usb_delay_ms
6:
    ldr w2, [x22]
    usb_imm w3, PORTSC_KEEP        // acknowledge the change bits
    and w3, w2, w3
    orr w3, w3, #PORTSC_CHANGES
    str w3, [x22]
    tst w2, #PORTSC_PED
    b.eq 8f
    ubfx w1, w2, #10, #4        // port speed
    cbz w1, 8f
    cmp w1, #4
    mov w3, #4
    csel w1, w3, w1, hi         // SuperSpeedPlus runs as SuperSpeed here
    add x0, x21, #1
    mov x2, #0
    bl usb_attach
8:
    add x21, x21, #1
    b 3b
9:
    leave

// ---------------------------------------------------------------------------
// Rings and events.

// x0 = device, x1 = DCI. Returns x0 = its ring state. Leaf.
xhci_rs_addr:
    address x9, usb_devs
    sub x0, x0, x9
    mov x9, #USBD_SIZE
    udiv x0, x0, x9
    lsl x0, x0, #5
    add x0, x0, x1
    address x9, xhci_rs
    add x0, x9, x0, lsl #5
    ret

// x0 = ring state, x1 = parameter, w2 = status, w3 = control without the
// cycle bit. Returns x0 = the TRB's address. Leaf (x9-x15).
xhci_push:
    ldp x9, x10, [x0]
    ldr x11, [x0, #16]
    add x12, x9, x10, lsl #4
    str x1, [x12]
    str w2, [x12, #8]
    dmb sy                      // the cycle bit last: it hands the TRB over
    orr w3, w3, w11
    str w3, [x12, #12]
    dc civac, x12
    add x10, x10, #1
    cmp x10, #(XHCI_RING_TRBS - 1)
    b.lo 1f
    add x13, x9, #((XHCI_RING_TRBS - 1) * 16)
    str x9, [x13]               // link TRB back to the start, toggle cycle
    str wzr, [x13, #8]
    dmb sy
    mov w14, #((TRB_LINK << 10) | 2)
    orr w14, w14, w11
    str w14, [x13, #12]
    dc civac, x13
    eor x11, x11, #1
    mov x10, #0
1:
    dsb sy
    stp x10, x11, [x0, #8]
    mov x0, x12
    ret

// Consumes every pending event: command completions go to xhci_cmd_result,
// transfer events to xhci_done[slot][dci]. Leaf (x9-x17).
xhci_events:
    adrp x9, xhci_evt
    ldr x9, [x9, :lo12:xhci_evt]
    cbz x9, 9f
    address x10, xhci_evt_idx
    ldr x11, [x10]              // index
    ldr x12, [x10, #8]          // cycle (xhci_evt_cyc follows xhci_evt_idx)
    mov x17, #0
1:
    add x13, x9, x11, lsl #4
    dc ivac, x13
    dsb sy
    ldr w14, [x13, #12]
    and w15, w14, #1
    cmp w15, w12
    b.ne 5f
    dmb sy
    ldr w15, [x13, #8]          // status
    ubfx w16, w14, #10, #6
    cmp w16, #TRB_EV_COMMAND
    b.ne 2f
    ldr x16, [x13]              // the command TRB it completes
    adrp x14, xhci_cmd_trb
    ldr x14, [x14, :lo12:xhci_cmd_trb]
    cmp x16, x14
    b.ne 4f                     // a stale completion: not ours
    lsr w16, w15, #24           // completion code
    ldr w14, [x13, #12]         // control again (w14 was reused)
    lsr w15, w14, #24           // slot
    orr x15, x15, x16, lsl #32
    orr x15, x15, #(1 << 63)
    adrp x16, xhci_cmd_result
    str x15, [x16, :lo12:xhci_cmd_result]
    b 4f
2:
    cmp w16, #TRB_EV_TRANSFER
    b.ne 4f
    lsr w16, w14, #24           // slot
    cmp w16, #XHCI_MAX_SLOTS
    b.hi 4f
    ubfx w14, w14, #16, #5      // DCI
    add x16, x14, x16, lsl #5
    orr x15, x15, #(1 << 63)
    adrp x14, xhci_done
    add x14, x14, :lo12:xhci_done
    str x15, [x14, x16, lsl #3]
4:
    mov x17, #1
    add x11, x11, #1
    cmp x11, #XHCI_EVT_TRBS
    b.lo 1b
    mov x11, #0
    eor x12, x12, #1
    b 1b
5:
    stp x11, x12, [x10]
    cbz x17, 9f
    add x13, x9, x11, lsl #4    // ERDP: what has been consumed, EHB cleared
    orr x13, x13, #8
    adrp x14, xhci_rt
    ldr x14, [x14, :lo12:xhci_rt]
    str w13, [x14, #0x38]
    lsr x13, x13, #32
    str w13, [x14, #0x3c]
9:
    ret

// x0 = parameter, w1 = control. Returns x0 = completion code (0 on a
// timeout), x1 = slot ID.
xhci_command:
    enter
    mov x19, x0
    mov w20, w1
    stv xzr, xhci_cmd_result, x2
    address x0, xhci_cmd_rs
    mov x1, x19
    mov w2, #0
    mov w3, w20
    bl xhci_push
    stv x0, xhci_cmd_trb, x2
    ldv x2, xhci_db
    str wzr, [x2]               // doorbell 0: the command ring
    usb_imm x0, 2000000
    bl usb_deadline
    mov x21, x0
1:
    bl xhci_events
    ldv x2, xhci_cmd_result
    tbnz x2, #63, 2f
    mov x0, x21
    bl usb_expired
    cbz x0, 1b
    mov x0, #0
    mov x1, #0
    leave
2:
    ubfx x0, x2, #32, #8
    and x1, x2, #0xff
    leave

// x19 = device, x0 = DCI, x1 = timeout (µs): rings the endpoint's doorbell
// and waits for its transfer event. Returns x0 = USB_OK / USB_STALL /
// USB_ERROR with x1 = residue. A halted or timed-out endpoint is reset so
// the next transfer can run.
xhci_kick_wait:
    enter
    mov x20, x0
    mov x21, x1
    ldr x22, [x19, #USBD_ADDR]  // slot
    add x2, x20, x22, lsl #5
    address x23, xhci_done
    add x23, x23, x2, lsl #3
    str xzr, [x23]
    dsb sy
    ldv x2, xhci_db
    str w20, [x2, x22, lsl #2]
    mov x0, x21
    bl usb_deadline
    mov x24, x0
1:
    bl xhci_events
    ldr x25, [x23]
    tbnz x25, #63, 2f
    mov x0, x24
    bl usb_expired
    cbz x0, 1b
    mov x25, #0                 // timeout: as an error
2:
    str xzr, [x23]
    ubfx x2, x25, #24, #8       // completion code
    and x1, x25, #0xffffff
    cmp x2, #1                  // success
    b.eq 3f
    cmp x2, #13                 // short packet
    b.eq 3f
    mov x26, #USB_ERROR
    cmp x2, #6
    mov x3, #USB_STALL
    csel x26, x3, x26, eq
    mov x0, x19
    mov x1, x20
    bl xhci_reset_dci
    mov x0, x26
    mov x1, #0
    leave
3:
    mov x0, #USB_OK
    leave

// x0 = device, x1 = DCI: Reset Endpoint (halted) or Stop Endpoint (still
// running), then move the dequeue pointer past anything left on the ring.
xhci_reset_dci:
    enter
    mov x19, x0
    mov x20, x1
    ldr x21, [x19, #USBD_ADDR]
    lsl w22, w20, #16
    orr w22, w22, w21, lsl #24
    // The endpoint's state in the output context: halted needs Reset
    // Endpoint, running needs Stop Endpoint, stopped needs neither (a
    // second reset after a stall costs only the Set TR Dequeue).
    address x2, usb_devs
    sub x2, x19, x2
    mov x3, #USBD_SIZE
    udiv x2, x2, x3
    address x3, xhci_out_ctx
    ldr x23, [x3, x2, lsl #3]
    ldv x2, xhci_csz
    mul x2, x2, x20
    add x23, x23, x2
    mov x0, x23
    mov x1, #4
    bl usb_inval
    ldr w2, [x23]
    and w2, w2, #7
    cmp w2, #3                  // stopped
    b.eq 1f
    cbz w2, 1f                  // disabled
    mov w1, #(TRB_RESET_EP << 10)
    cmp w2, #2                  // halted
    b.eq 2f
    mov w1, #(TRB_STOP_EP << 10)
2:
    mov x0, #0
    orr w1, w1, w22
    bl xhci_command
1:
    mov x0, x19
    mov x1, x20
    bl xhci_rs_addr
    str xzr, [x0, #24]          // no TD pending any more
    ldp x2, x3, [x0]
    ldr x4, [x0, #16]
    add x0, x2, x3, lsl #4
    orr x0, x0, x4              // DCS
    mov w1, #(TRB_SET_DEQ << 10)
    orr w1, w1, w22
    bl xhci_command
    leave

// x1 = endpoint word. Returns x0 = its DCI (0 for endpoint 0 is not used:
// EP0 is DCI 1). Leaf.
xhci_dci:
    and x2, x1, #0xf
    ubfx x3, x1, #7, #1
    add x0, x3, x2, lsl #1
    cbnz x2, 1f
    mov x0, #1
1:
    ret

// ---------------------------------------------------------------------------
// Host controller entry points (usb_hc).

// x0 = device: Enable Slot, Address Device, and EP0's real size for
// full-speed devices. Returns x0 = 0.
xhci_address:
    enter
    mov x19, x0
    mov x0, #0
    mov w1, #(TRB_ENABLE_SLOT << 10)
    bl xhci_command
    cmp x0, #1
    b.ne 9f
    cbz x1, 9f
    ldv x2, xhci_nslots
    cmp x1, x2
    b.hi 9f
    mov x20, x1
    str x20, [x19, #USBD_ADDR]
    address x2, usb_devs
    sub x21, x19, x2
    mov x2, #USBD_SIZE
    udiv x21, x21, x2           // device index
    mov x0, #4096               // output (device) context
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, 9f
    address x2, xhci_out_ctx
    str x0, [x2, x21, lsl #3]
    ldv x2, xhci_dcbaa
    str x0, [x2, x20, lsl #3]
    add x0, x2, x20, lsl #3
    mov x1, #8
    bl usb_clean
    mov x0, #4096               // input context
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, 9f
    address x2, xhci_in_ctx
    str x0, [x2, x21, lsl #3]
    mov x22, x0
    mov x0, #4096               // EP0 transfer ring
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, 9f
    mov x23, x0
    mov x0, x19
    mov x1, #1
    bl xhci_rs_addr
    str x23, [x0]
    str xzr, [x0, #8]
    mov x2, #1
    str x2, [x0, #16]
    str xzr, [x0, #24]
    // Input context: add the slot and EP0.
    ldv x24, xhci_csz
    mov w2, #3
    str w2, [x22, #4]
    add x25, x22, x24           // slot context
    ldr x2, [x19, #USBD_ROUTE]
    ldr x3, [x19, #USBD_SPEED]
    orr x2, x2, x3, lsl #20
    orr x2, x2, #(1 << 27)      // context entries: 1
    str w2, [x25]
    ldr x2, [x19, #USBD_ROOTPORT]
    lsl w2, w2, #16
    str w2, [x25, #4]
    ldr x2, [x19, #USBD_TT]     // behind a high-speed hub: its slot and port
    cbz x2, 1f
    and x3, x2, #0xff
    sub x3, x3, #1
    address x4, usb_devs
    mov x5, #USBD_SIZE
    madd x4, x3, x5, x4
    ldr x4, [x4, #USBD_ADDR]
    ubfx x3, x2, #8, #8
    orr w4, w4, w3, lsl #8
    str w4, [x25, #8]
1:
    add x0, x25, x24            // EP0 context
    bl xhci_ep0_ctx
    mov x0, x22
    mov x1, #4096
    bl usb_clean
    mov x0, x22
    mov w1, #(TRB_ADDRESS << 10)
    orr w1, w1, w20, lsl #24
    bl xhci_command
    cmp x0, #1
    b.ne 9f
    mov x0, #10                 // SET_ADDRESS recovery
    bl usb_delay_ms
    // Full speed: EP0 may be 8, 16, 32 or 64 bytes; ask, then tell the
    // controller (Evaluate Context).
    ldr x2, [x19, #USBD_SPEED]
    cmp x2, #1
    b.ne 8f
    mov x0, x19
    usb_setup x1, 0x80, 6, 0x0100, 0, 8
    ldv x2, usb_ctrl_buf
    bl xhci_control
    cbnz x0, 9f
    ldv x0, usb_ctrl_buf
    mov x1, #8
    bl usb_inval
    ldrb w2, [x0, #7]
    cmp w2, #8
    b.eq 2f
    cmp w2, #16
    b.eq 2f
    cmp w2, #32
    b.eq 2f
    cmp w2, #64
    b.ne 9f
2:
    ldr x3, [x19, #USBD_MPS0]
    cmp x2, x3
    b.eq 8f
    str x2, [x19, #USBD_MPS0]
    mov x0, x22
    mov x1, #4096
3:
    subs x1, x1, #8
    str xzr, [x0, x1]
    b.ne 3b
    mov w2, #2                  // add EP0
    str w2, [x22, #4]
    add x0, x22, x24, lsl #1
    bl xhci_ep0_ctx
    mov x0, x22
    mov x1, #4096
    bl usb_clean
    mov x0, x22
    mov w1, #(TRB_EVALUATE << 10)
    orr w1, w1, w20, lsl #24
    bl xhci_command
    cmp x0, #1
    b.ne 9f
8:
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// x0 = EP0 context to fill for device x19, ring x23 (control, CErr 3).
xhci_ep0_ctx:
    ldr x2, [x19, #USBD_MPS0]
    lsl w2, w2, #16
    mov w3, #((4 << 3) | (3 << 1))
    orr w2, w2, w3
    str w2, [x0, #4]
    mov x3, x0
    mov x0, x19
    mov x1, #1
    mov x15, x30                // xhci_rs_addr only touches x0, x1, x9
    bl xhci_rs_addr
    mov x30, x15
    ldp x4, x5, [x0]            // ring base, index
    ldr x6, [x0, #16]
    add x4, x4, x5, lsl #4
    orr x4, x4, x6
    str x4, [x3, #8]
    mov w2, #8                  // average TRB length
    str w2, [x3, #16]
    ret

// x0 = device, x1 = setup packet, x2 = data buffer (DMA). Returns x0.
xhci_control:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    lsr x22, x20, #48           // wLength
    ubfx x23, x20, #7, #1       // 1: data in
    cbz x22, 1f
    mov x0, x21
    mov x1, x22
    bl usb_clean
1:
    mov x0, x19
    mov x1, #1
    bl xhci_rs_addr
    mov x24, x0
    mov w3, #((TRB_SETUP << 10) | TRB_IDT)
    cbz x22, 2f
    mov w4, #2                  // TRT: OUT data
    add w4, w4, w23             // 3: IN data
    orr w3, w3, w4, lsl #16
2:
    mov x1, x20
    mov w2, #8
    bl xhci_push
    cbz x22, 3f
    mov x0, x24
    mov x1, x21
    mov w2, w22
    mov w3, #(TRB_DATA << 10)
    orr w3, w3, w23, lsl #16
    bl xhci_push
3:
    mov x0, x24
    mov x1, #0
    mov w2, #0
    mov w3, #((TRB_STATUS << 10) | TRB_IOC)
    cbz x22, 4f
    cbnz x23, 5f
4:
    orr w3, w3, #(1 << 16)      // status stage IN after OUT or no data
5:
    bl xhci_push
    mov x0, #1
    usb_imm x1, 2000000
    bl xhci_kick_wait
    leave

// x0 = device, x1 = endpoint word, x2 = buffer (DMA, within 64 KiB), x3 =
// length. Returns x0 with x1 = bytes transferred.
xhci_bulk:
    enter
    mov x19, x0
    mov x20, x2
    mov x21, x3
    bl xhci_dci
    mov x22, x0
    mov x0, x19
    mov x1, x22
    bl xhci_rs_addr
    mov x1, x20
    mov w2, w21
    mov w3, #((TRB_NORMAL << 10) | TRB_IOC | TRB_ISP)
    bl xhci_push
    mov x0, x22
    mov x1, #(10000000 & 0xffff)
    movk x1, #(10000000 >> 16), lsl #16
    bl xhci_kick_wait
    cbnz x0, 1f
    subs x1, x21, x1
    csel x1, xzr, x1, lo
1:
    leave

// x0 = device, x1 = interrupt IN endpoint word, x2 = buffer, x3 = length.
// Keeps one TD queued; never waits. Returns x0 = 0 with x1 = bytes when a
// report arrived, 1 when none has yet, 2 on an error.
xhci_intr:
    enter
    mov x19, x0
    mov x20, x2
    mov x21, x3
    bl xhci_dci
    mov x22, x0
    mov x0, x19
    mov x1, x22
    bl xhci_rs_addr
    mov x23, x0
    ldr x2, [x19, #USBD_ADDR]
    add x2, x22, x2, lsl #5
    address x24, xhci_done
    add x24, x24, x2, lsl #3
    ldr x2, [x23, #24]
    cbnz x2, 2f
    str xzr, [x24]
    mov x0, x20
    mov x1, x21
    bl usb_clean
    mov x0, x23
    mov x1, x20
    mov w2, w21
    mov w3, #((TRB_NORMAL << 10) | TRB_IOC | TRB_ISP)
    bl xhci_push
    mov x2, #1
    str x2, [x23, #24]
    ldv x2, xhci_db
    ldr x3, [x19, #USBD_ADDR]
    str w22, [x2, x3, lsl #2]
    mov x0, #1
    leave
2:
    bl xhci_events
    ldr x2, [x24]
    tbz x2, #63, 4f
    str xzr, [x24]
    str xzr, [x23, #24]
    ubfx x3, x2, #24, #8
    and x2, x2, #0xffffff
    cmp x3, #1
    b.eq 3f
    cmp x3, #13
    b.eq 3f
    mov x0, #USB_ERROR          // usb_poll_key resets the endpoint
    leave
3:
    subs x1, x21, x2
    csel x1, xzr, x1, lo
    mov x0, #USB_OK
    leave
4:
    mov x0, #1
    leave

// x0 = device, x1 = endpoint word: after a stall (CLEAR_FEATURE follows).
xhci_reset_ep:
    enter
    mov x19, x0
    bl xhci_dci
    mov x1, x0
    mov x0, x19
    bl xhci_reset_dci
    mov x0, #0
    leave

// x0 = device: Configure Endpoint for its USBD_EP_* endpoints, and the hub
// fields of the slot context for a hub. Returns x0 = 0.
xhci_configure:
    enter
    mov x19, x0
    address x2, usb_devs
    sub x21, x19, x2
    mov x2, #USBD_SIZE
    udiv x21, x21, x2
    address x2, xhci_in_ctx
    ldr x22, [x2, x21, lsl #3]
    address x2, xhci_out_ctx
    ldr x23, [x2, x21, lsl #3]
    ldv x24, xhci_csz
    mov x0, x22
    mov x1, #4096
1:
    subs x1, x1, #8
    str xzr, [x0, x1]
    b.ne 1b
    mov x0, x23                 // the slot context as the controller has it
    mov x1, x24
    bl usb_inval
    add x0, x22, x24
    mov x1, x23
    mov x2, x24
    bl usb_copy
    mov x25, #1                 // add flags: slot
    mov x26, #1                 // highest DCI
    mov x27, #USBD_EP_INTR
2:
    ldr x20, [x19, x27]
    cbz x20, 6f
    mov x1, x20
    bl xhci_dci
    mov x28, x0
    mov x2, #1
    lsl x2, x2, x28
    orr x25, x25, x2
    cmp x28, x26
    csel x26, x28, x26, hi
    mov x0, x19
    mov x1, x28
    bl xhci_rs_addr
    str x0, [sp, #-16]!
    ldr x2, [x0]
    cbnz x2, 3f
    mov x0, #4096
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, 9f
    ldr x2, [sp]
    str x0, [x2]
3:
    ldr x0, [sp], #16
    ldr x2, [x0]
    str xzr, [x0, #8]
    mov x3, #1
    str x3, [x0, #16]
    str xzr, [x0, #24]
    orr x2, x2, #1              // TR dequeue pointer, DCS = 1
    add x3, x28, #1
    mul x3, x3, x24
    add x3, x22, x3             // endpoint context
    str x2, [x3, #8]
    ubfx x4, x20, #16, #11      // max packet size
    ubfx x5, x20, #40, #2       // transfer type
    ubfx x6, x20, #7, #1        // IN
    cmp x5, #USB_EPT_INTR
    b.ne 4f
    mov x7, #3                  // interrupt OUT / IN
    add x7, x7, x6, lsl #2
    ubfx x0, x20, #32, #8
    ldr x1, [x19, #USBD_SPEED]
    bl xhci_interval
    lsl w0, w0, #16
    str w0, [x3]
    lsl w8, w4, #16             // max ESIT payload
    orr w8, w8, w4              // average TRB length
    str w8, [x3, #16]
    b 5f
4:
    mov x7, #2                  // bulk OUT / IN
    add x7, x7, x6, lsl #2
    mov w8, #1024
    str w8, [x3, #16]
5:
    lsl w8, w4, #16
    orr w8, w8, w7, lsl #3
    orr w8, w8, #(3 << 1)       // CErr
    str w8, [x3, #4]
6:
    add x27, x27, #8
    cmp x27, #(USBD_EP_BOUT + 8)
    b.lo 2b
    str w25, [x22, #4]          // add context flags
    add x3, x22, x24            // slot context: entries, hub fields
    ldr w2, [x3]
    and w2, w2, #0x07ffffff
    and w2, w2, #~(3 << 25)
    orr w2, w2, w26, lsl #27
    ldr x4, [x19, #USBD_HUB]
    cbz x4, 7f
    orr w2, w2, #(1 << 26)      // Hub
    ldr w5, [x3, #4]
    and w5, w5, #0x00ffffff
    orr w5, w5, w4, lsl #24     // number of ports
    str w5, [x3, #4]
7:
    str w2, [x3]
    str wzr, [x3, #12]          // slot state / address: controller owned
    mov x0, x22
    mov x1, #4096
    bl usb_clean
    mov x0, x22
    ldr x2, [x19, #USBD_ADDR]
    mov w1, #(TRB_CONFIGURE << 10)
    orr w1, w1, w2, lsl #24
    bl xhci_command
    cmp x0, #1
    b.ne 8f
    mov x0, #0
    leave
9:
    add sp, sp, #16
8:
    mov x0, #1
    leave

// x0 = bInterval, x1 = speed. Returns x0 = the context's Interval field
// (period 2^n x 125 µs). Leaf.
xhci_interval:
    cmp x1, #3
    b.lo 1f
    cmp x0, #1
    csinc x0, x0, xzr, hs       // at least 1
    cmp x0, #16
    mov x2, #16
    csel x0, x2, x0, hi
    sub x0, x0, #1
    ret
1:
    cmp x0, #1                  // full/low speed: milliseconds
    csinc x0, x0, xzr, hs
    lsl x0, x0, #3
    clz x0, x0
    mov x2, #63
    sub x0, x2, x0
    cmp x0, #3
    mov x2, #3
    csel x0, x2, x0, lo
    cmp x0, #10
    mov x2, #10
    csel x0, x2, x0, hi
    ret

.section .bss
.balign 16
xhci_cap: .skip 8
xhci_op: .skip 8
xhci_rt: .skip 8
xhci_db: .skip 8
xhci_nports: .skip 8
xhci_nslots: .skip 8
xhci_csz: .skip 8
xhci_dcbaa: .skip 8
xhci_evt: .skip 8
xhci_evt_idx: .skip 8
xhci_evt_cyc: .skip 8           // must follow xhci_evt_idx
xhci_cmd_result: .skip 8
xhci_cmd_trb: .skip 8
xhci_cmd_rs: .skip XHCI_RS_SIZE
xhci_in_ctx: .skip USB_MAXDEV * 8
xhci_out_ctx: .skip USB_MAXDEV * 8
xhci_rs: .skip USB_MAXDEV * 32 * XHCI_RS_SIZE
xhci_done: .skip (XHCI_MAX_SLOTS + 1) * 32 * 8
.section .text
