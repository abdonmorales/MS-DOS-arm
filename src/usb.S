// SPDX-License-Identifier: MIT
// USB host core for native mode: device enumeration, a hub class driver and
// the two class drivers DOS needs, a HID boot-protocol keyboard and a USB
// mass storage disk (Bulk-Only Transport, SCSI). Everything is polled; there
// are no interrupts. The host controller drivers (src/xhci.S for PCI xHCI,
// src/dwc2.S for the Raspberry Pi 3's DesignWare OTG core) fill usb_hc with
// their entry points and call usb_attach for each device they find on a
// root port; the hub driver here calls it again for devices behind hubs.
//
// This file and src/dwc2.S are also assembled into the bare-metal raspi3b
// test (tests/pi/usbtest.S, USB_STANDALONE defined), so the code above the
// kernel glue section uses only usb_puts / usb_putc and the macros below.
//
// Every device poll is bounded by a time limit taken from the generic timer
// (CNTVCT), so a missing or wedged device costs at most its timeout.

.equ USB_MAXDEV, 8
.equ USB_DMA_PAGES, 256         // 1 MiB of DMA memory, taken before ExitBootServices
.equ USB_MAX_DEPTH, 4           // hub tiers below the root port
// Device table entries.
.equ USBD_SIZE, 128
.equ USBD_USED, 0
.equ USBD_ADDR, 8               // USB address (DWC2) or xHCI slot ID
.equ USBD_SPEED, 16             // 1 full, 2 low, 3 high, 4 super (xHCI speed IDs)
.equ USBD_MPS0, 24              // endpoint 0 max packet size
.equ USBD_PORT, 32              // port on the parent (root port when parent is 0)
.equ USBD_PARENT, 40            // parent hub's device index + 1, 0 = root port
.equ USBD_ROOTPORT, 48          // root port the device hangs off (through hubs)
.equ USBD_ROUTE, 56             // xHCI route string: hub port per tier
.equ USBD_DEPTH, 64             // number of hubs between the root and the device
.equ USBD_TT, 72                // transaction translator: hub dev idx+1 | port << 8
.equ USBD_HUB, 80               // nonzero for a hub: its port count
.equ USBD_EP_INTR, 88           // endpoint words (below); 0 = none
.equ USBD_EP_BIN, 96
.equ USBD_EP_BOUT, 104
.equ USBD_TOGGLE, 112           // DWC2 data toggles: bit n IN ep n, bit 16+n OUT
.equ USBD_IFACE, 120            // interface number the class driver uses
// An endpoint word: bEndpointAddress | wMaxPacketSize << 16 | bInterval << 32
// | transfer type << 40 (2 bulk, 3 interrupt).
.equ USB_EPT_BULK, 2
.equ USB_EPT_INTR, 3
// Host controller entry points (usb_hc).
.equ HC_ADDRESS, 0              // x0 = device: assign an address, size EP0
.equ HC_CONTROL, 8              // x0 = device, x1 = setup packet (u64), x2 = buffer
.equ HC_BULK, 16                // x0 = device, x1 = endpoint word, x2 = buffer, x3 = length
.equ HC_INTR, 24                // as HC_BULK, never waits: x0 = 0 data, 1 none yet, 2 error
.equ HC_CONFIGURE, 32           // x0 = device: make its USBD_EP_* endpoints usable
.equ HC_RESET_EP, 40            // x0 = device, x1 = endpoint word: clear a halt, toggle DATA0
.equ HC_FLAGS, 48
.equ HC_NAME, 56
// Transfer results: x0 = 0 done (x1 = bytes for HC_BULK/HC_INTR), 1 the
// device stalled, 2 any other error or a timeout.
.equ USB_OK, 0
.equ USB_STALL, 1
.equ USB_ERROR, 2
.equ USB_BOUNCE, 16384          // mass storage transfer buffer: 32 sectors
.equ USB_KEYQ, 64               // keyboard queue (bytes, a power of two)

// A setup packet as the u64 the controllers take: bmRequestType, bRequest,
// wValue, wIndex, wLength.
.macro usb_setup reg, rt, req, val, idx, len
    movz \reg, #((\rt) | ((\req) << 8))
    movk \reg, #(\val), lsl #16
    movk \reg, #(\idx), lsl #32
    movk \reg, #(\len), lsl #48
.endm
.macro usb_imm reg, value
    movz \reg, #((\value) & 0xffff)
    movk \reg, #(((\value) >> 16) & 0xffff), lsl #16
.endm
.macro usb_say text
    .pushsection .rodata
9876:
    .asciz "\text"
    .popsection
    address x0, 9876b
    bl usb_puts
.endm

.section .text

// ---------------------------------------------------------------------------
// Time: the generic timer's virtual count.

usb_time_init:
    mrs x0, cntfrq_el0
    and x0, x0, #0xffffffff
    cbnz x0, 1f
    movz x0, #(19200000 & 0xffff)       // the Pi's crystal when firmware left 0
    movk x0, #(19200000 >> 16), lsl #16
1:
    address x1, usb_freq
    str x0, [x1]
    ret

// x0 = microseconds from now. Returns x0 = the counter value then. Leaf.
usb_deadline:
    adrp x1, usb_freq
    ldr x1, [x1, :lo12:usb_freq]
    mul x0, x0, x1
    movz x1, #(1000000 & 0xffff)
    movk x1, #(1000000 >> 16), lsl #16
    udiv x0, x0, x1
    isb
    mrs x1, cntvct_el0
    add x0, x0, x1
    ret

// x0 = deadline. Returns x0 = 1 once it has passed. Leaf.
usb_expired:
    isb
    mrs x1, cntvct_el0
    sub x0, x1, x0
    lsr x0, x0, #63
    eor x0, x0, #1
    ret

// x0 = milliseconds.
usb_delay_ms:
    frame
    mov x2, #1000
    mul x0, x0, x2
    bl usb_deadline
    mov x2, x0
1:
    mov x0, x2
    bl usb_expired
    cbnz x0, 2f
    yield
    b 1b
2:
    unframe

// ---------------------------------------------------------------------------
// DMA memory: a bump allocator over pages set aside before ExitBootServices
// (or a static block in the bare-metal test). Nothing is ever freed: devices
// are enumerated once at boot.

// x0 = bytes, x1 = alignment (a power of two, at least 4096). Returns x0 =
// zeroed memory, or 0 when the pool is exhausted.
usb_dma_alloc:
    adrp x9, usb_dma_base
    ldr x10, [x9, :lo12:usb_dma_base]
    cbz x10, 9f
    address x9, usb_dma_next
    ldr x11, [x9]
    sub x12, x1, #1
    add x11, x11, x12
    bic x11, x11, x12           // aligned start
    mov x13, #0xfff
    add x0, x0, x13
    bic x0, x0, x13
    add x12, x11, x0            // end
    adrp x13, usb_dma_end
    ldr x13, [x13, :lo12:usb_dma_end]
    cmp x12, x13
    b.hi 9f
    str x12, [x9]
    mov x13, x11
1:
    stp xzr, xzr, [x13], #16
    cmp x13, x12
    b.lo 1b
    mov x0, x11
    sub x1, x12, x11
    b usb_clean                 // DMA sees the zeroes, not stale lines
9:
    mov x0, #0
    ret

// x0 = start, x1 = length: clean and invalidate the data cache lines, so a
// non-coherent DMA master (the Pi's DWC2, some PCIe roots) sees what the CPU
// wrote and the CPU later re-reads what the device wrote. Harmless where DMA
// is coherent or memory is uncached. Leaf; returns x0 unchanged.
usb_clean:
    cbz x1, 3f
    mrs x9, ctr_el0
    ubfx x9, x9, #16, #4
    mov x10, #4
    lsl x10, x10, x9            // line size
    add x11, x0, x1
    sub x12, x10, #1
    bic x12, x0, x12
    dsb sy
1:
    dc civac, x12
    add x12, x12, x10
    cmp x12, x11
    b.lo 1b
    dsb sy
3:
    ret

// x0 = start, x1 = length: drop cache lines before reading what a device
// wrote (the buffer must not hold CPU writes still wanted). Leaf.
usb_inval:
    cbz x1, 3f
    mrs x9, ctr_el0
    ubfx x9, x9, #16, #4
    mov x10, #4
    lsl x10, x10, x9
    add x11, x0, x1
    sub x12, x10, #1
    bic x12, x0, x12
    dsb sy
1:
    dc ivac, x12
    add x12, x12, x10
    cmp x12, x11
    b.lo 1b
    dsb sy
3:
    ret

// x0 = destination, x1 = source, x2 = bytes. Leaf.
usb_copy:
    cbz x2, 2f
1:
    ldrb w9, [x1], #1
    strb w9, [x0], #1
    subs x2, x2, #1
    b.ne 1b
2:
    ret

// ---------------------------------------------------------------------------
// Core start-up. usb_core_init sets up the shared buffers; then the
// controller driver enumerates its root ports.

// Returns x0 = 0 when the buffers exist.
usb_core_init:
    frame
    bl usb_time_init
    address x9, usb_devs
    mov x10, #0
1:
    str xzr, [x9, x10]
    add x10, x10, #8
    cmp x10, #(USB_MAXDEV * USBD_SIZE)
    b.lo 1b
    stv xzr, usb_kbd_dev, x9
    stv xzr, usb_msc_dev, x9
    stv xzr, usb_msc_sectors, x9
    stv xzr, usb_keyq_head, x9
    stv xzr, usb_keyq_tail, x9
    mov x0, #4096               // control data (descriptors, small replies)
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, 9f
    stv x0, usb_ctrl_buf, x9
    mov x0, #4096               // CBW at 0, CSW at 1024, keyboard report at 2048 (DWC2 reads whole packets)
    mov x1, #4096
    bl usb_dma_alloc
    cbz x0, 9f
    stv x0, usb_small_buf, x9
    mov x0, #USB_BOUNCE         // aligned to its size: never crosses 64 KiB
    mov x1, #USB_BOUNCE
    bl usb_dma_alloc
    cbz x0, 9f
    stv x0, usb_bounce, x9
    mov x0, #0
    unframe
9:
    mov x0, #1
    unframe

// x0 = device, x1 = setup packet, through usb_ctrl_buf. Returns x0 = result.
// An IN reply is read into a zeroed buffer: a short reply leaves zeros
// (bLength 0 ends a descriptor walk), never stale bytes.
usb_control:
    ldv x2, usb_ctrl_buf
    tbz x1, #7, 2f
    lsr x3, x1, #48
    add x3, x3, #7
    lsr x3, x3, #3
    mov x4, x2
1:
    cbz x3, 2f
    str xzr, [x4], #8
    sub x3, x3, #1
    b 1b
2:
    adrp x9, usb_hc
    add x9, x9, :lo12:usb_hc
    ldr x9, [x9, #HC_CONTROL]
    br x9

// x0 = device, x1 = endpoint address: CLEAR_FEATURE(ENDPOINT_HALT) after
// the controller has reset its own endpoint state.
usb_clear_halt:
    enter
    mov x19, x0
    mov x20, x1
    mov x1, x20
    bl usb_ep_word
    mov x1, x0
    mov x0, x19
    address x9, usb_hc
    ldr x9, [x9, #HC_RESET_EP]
    blr x9
    usb_setup x1, 0x02, 1, 0, 0, 0
    and x2, x20, #0xff
    orr x1, x1, x2, lsl #32
    mov x0, x19
    bl usb_control
    leave

// x0 = device, x1 = endpoint address. Returns x0 = its endpoint word.
usb_ep_word:
    and x1, x1, #0xff
    ldr x2, [x0, #USBD_EP_INTR]
    and x3, x2, #0xff
    cmp x3, x1
    b.eq 1f
    ldr x2, [x0, #USBD_EP_BIN]
    and x3, x2, #0xff
    cmp x3, x1
    b.eq 1f
    ldr x2, [x0, #USBD_EP_BOUT]
1:
    mov x0, x2
    ret

// ---------------------------------------------------------------------------
// Enumeration.

// x0 = port on the parent (1-based), x1 = speed (1 FS, 2 LS, 3 HS, 4 SS),
// x2 = parent hub's device index + 1 (0: a root port). Addresses the device,
// reads its descriptors and starts a class driver for it. Returns x0 = 0
// when a driver took the device.
usb_attach:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    sub x2, x20, #1
    cmp x2, #3
    b.hi usb_attach_fail
    address x22, usb_devs
    mov x23, #0
1:
    ldr x2, [x22, #USBD_USED]
    cbz x2, 2f
    add x22, x22, #USBD_SIZE
    add x23, x23, #1
    cmp x23, #USB_MAXDEV
    b.lo 1b
    usb_say "USB: too many devices\r\n"
    b usb_attach_fail
2:
    mov x0, x22
    mov x1, #USBD_SIZE
3:
    subs x1, x1, #8
    str xzr, [x0, x1]
    b.ne 3b
    mov x2, #1
    str x2, [x22, #USBD_USED]
    str x20, [x22, #USBD_SPEED]
    str x19, [x22, #USBD_PORT]
    str x21, [x22, #USBD_PARENT]
    mov x2, #8                  // EP0 size until the descriptor says
    cmp x20, #3
    mov x3, #64
    csel x2, x3, x2, eq
    cmp x20, #4
    mov x3, #512
    csel x2, x3, x2, eq
    str x2, [x22, #USBD_MPS0]
    str x19, [x22, #USBD_ROOTPORT]
    cbz x21, 5f
    // Behind a hub: inherit the root port, extend the route string, and
    // find the transaction translator for a full/low-speed device.
    sub x2, x21, #1
    address x3, usb_devs
    mov x4, #USBD_SIZE
    madd x3, x2, x4, x3         // parent
    ldr x4, [x3, #USBD_ROOTPORT]
    str x4, [x22, #USBD_ROOTPORT]
    ldr x4, [x3, #USBD_DEPTH]
    cmp x4, #USB_MAX_DEPTH
    b.hs usb_attach_free
    add x5, x4, #1
    str x5, [x22, #USBD_DEPTH]
    mov x5, #15
    cmp x19, #15
    csel x5, x19, x5, lo
    lsl x6, x4, #2
    lsl x5, x5, x6
    ldr x6, [x3, #USBD_ROUTE]
    orr x5, x5, x6
    str x5, [x22, #USBD_ROUTE]
    cmp x20, #2                 // FS / LS device
    b.hi 5f
    ldr x4, [x3, #USBD_SPEED]
    cmp x4, #3
    b.ne 4f
    orr x4, x21, x19, lsl #8    // the parent is the high-speed hub
    str x4, [x22, #USBD_TT]
    b 5f
4:
    ldr x4, [x3, #USBD_TT]      // or the parent's own translator
    str x4, [x22, #USBD_TT]
5:
    mov x0, x22
    address x9, usb_hc
    ldr x9, [x9, #HC_ADDRESS]
    blr x9
    cbnz x0, usb_attach_noaddr
    // Device descriptor.
    mov x0, x22
    usb_setup x1, 0x80, 6, 0x0100, 0, 18
    bl usb_control
    cbnz x0, usb_attach_nodesc
    ldv x24, usb_ctrl_buf
    mov x0, x24
    mov x1, #18
    bl usb_inval
    ldrb w2, [x24]
    cmp w2, #18
    b.lo usb_attach_nodesc
    ldrb w2, [x24, #1]
    cmp w2, #1
    b.ne usb_attach_nodesc
    ldrb w25, [x24, #4]         // bDeviceClass
    // Configuration descriptor: header, then the whole thing (bounded).
    mov x0, x22
    usb_setup x1, 0x80, 6, 0x0200, 0, 9
    bl usb_control
    cbnz x0, usb_attach_nodesc
    mov x0, x24
    mov x1, #9
    bl usb_inval
    ldrb w2, [x24, #1]
    cmp w2, #2
    b.ne usb_attach_nodesc
    ldrh w26, [x24, #2]         // wTotalLength
    cmp w26, #9
    b.lo usb_attach_nodesc
    mov x2, #1024
    cmp x26, x2
    csel x26, x2, x26, hi
    mov x0, x22
    usb_setup x1, 0x80, 6, 0x0200, 0, 0
    orr x1, x1, x26, lsl #48
    bl usb_control
    cbnz x0, usb_attach_nodesc
    mov x0, x24
    mov x1, x26
    bl usb_inval
    ldrb w27, [x24, #5]         // bConfigurationValue
    // Walk the descriptors: pick the first interface a driver wants and
    // collect its endpoints. x28 = chosen class (1 kbd, 2 msc, 3 hub).
    mov x28, #0
    mov x3, #0                  // offset
    mov x4, #0                  // current interface's class, 0 = unwanted
6:
    add x5, x3, #2
    cmp x5, x26
    b.hi 9f
    add x5, x24, x3
    ldrb w6, [x5]               // bLength
    cmp w6, #2
    b.lo 9f
    add x7, x3, x6
    cmp x7, x26
    b.hi 9f
    ldrb w7, [x5, #1]
    cmp w7, #4                  // interface
    b.ne 7f
    cmp w6, #9
    b.lo 9f
    cbnz x28, 9f                // the chosen interface ended
    mov x4, #0
    ldrb w8, [x5, #3]           // bAlternateSetting: only 0
    cbnz w8, 8f
    ldrb w8, [x5, #5]           // class, subclass, protocol
    ldrb w9, [x5, #6]
    ldrb w10, [x5, #7]
    lsl w9, w9, #8
    orr w8, w8, w9
    orr w8, w8, w10, lsl #16
    movz w9, #0x0103            // HID, boot subclass, keyboard
    movk w9, #0x01, lsl #16
    cmp w8, w9
    b.ne 61f
    ldv x9, usb_kbd_dev
    cbnz x9, 8f
    mov x4, #1
    b 62f
61:
    movz w9, #0x0608            // mass storage, SCSI, Bulk-Only
    movk w9, #0x50, lsl #16
    cmp w8, w9
    b.ne 63f
    ldv x9, usb_msc_dev
    cbnz x9, 8f
    mov x4, #2
    b 62f
63:
    and w9, w8, #0xff
    cmp w9, #9                  // hub
    b.ne 8f
    address x9, usb_hc
    ldr x9, [x9, #HC_FLAGS]
    tbz x9, #0, 8f
    mov x4, #3
62:
    ldrb w8, [x5, #2]
    str x8, [x22, #USBD_IFACE]
    b 8f
7:
    cmp w7, #5                  // endpoint of the current interface
    b.ne 8f
    cbz x4, 8f
    cmp w6, #7
    b.lo 9f
    mov x28, x4                 // an interface we want, with endpoints
    ldrb w8, [x5, #2]           // bEndpointAddress
    ldrb w9, [x5, #4]
    ldrb w10, [x5, #5]
    orr w9, w9, w10, lsl #8
    and w9, w9, #0x7ff          // max packet size (no high-bandwidth)
    cbz w9, 8f
    ldrb w10, [x5, #6]          // bInterval
    ldrb w11, [x5, #3]
    and w11, w11, #3            // transfer type
    orr x12, x8, x9, lsl #16
    orr x12, x12, x10, lsl #32
    orr x12, x12, x11, lsl #40
    cmp w11, #USB_EPT_INTR
    b.ne 71f
    tbz w8, #7, 8f
    ldr x13, [x22, #USBD_EP_INTR]
    cbnz x13, 8f
    str x12, [x22, #USBD_EP_INTR]
    b 8f
71:
    cmp w11, #USB_EPT_BULK
    b.ne 8f
    add x13, x22, #USBD_EP_BOUT
    tbz w8, #7, 72f
    add x13, x22, #USBD_EP_BIN
72:
    ldr x14, [x13]
    cbnz x14, 8f
    str x12, [x13]
8:
    add x3, x3, x6
    b 6b
9:
    // A hub with its status endpoint, a keyboard with its interrupt IN, a
    // disk with both bulk pipes; anything else is left unconfigured.
    cmp x28, #1
    b.ne 91f
    ldr x2, [x22, #USBD_EP_INTR]
    cbz x2, usb_attach_unused
    b 93f
91:
    cmp x28, #2
    b.ne 92f
    ldr x2, [x22, #USBD_EP_BIN]
    cbz x2, usb_attach_unused
    ldr x2, [x22, #USBD_EP_BOUT]
    cbz x2, usb_attach_unused
    b 93f
92:
    cmp x28, #3
    b.ne usb_attach_unused
    str xzr, [x22, #USBD_EP_INTR]   // hubs are not polled: no hot-plug
    str xzr, [x22, #USBD_EP_BIN]
    str xzr, [x22, #USBD_EP_BOUT]
    mov x0, x22
    bl usb_hub_probe            // the port count goes in the slot context
    cbnz x0, usb_attach_unused
93:
    mov x0, x22
    address x9, usb_hc
    ldr x9, [x9, #HC_CONFIGURE]
    blr x9
    cbnz x0, usb_attach_noconf
    mov x0, x22
    usb_setup x1, 0x00, 9, 0, 0, 0      // SET_CONFIGURATION
    orr x1, x1, x27, lsl #16
    bl usb_control
    cbnz x0, usb_attach_noconf
    mov x0, x22
    cmp x28, #1
    b.ne 94f
    bl usb_kbd_start
    b 96f
94:
    cmp x28, #2
    b.ne 95f
    bl usb_msc_start
    b 96f
95:
    bl usb_hub_start
96:
    leave
usb_attach_noaddr:
    usb_say "USB: device on port "
    mov x0, x19
    bl usb_print_dec
    usb_say " did not take an address\r\n"
    b usb_attach_free
usb_attach_nodesc:
    usb_say "USB: unreadable device descriptors\r\n"
    b usb_attach_fail
usb_attach_noconf:
    usb_say "USB: device configuration failed\r\n"
    b usb_attach_fail
usb_attach_unused:
    // Addressed but not driven: keep the entry so its address stays taken.
usb_attach_fail:
    mov x0, #1
    leave
usb_attach_free:
    str xzr, [x22, #USBD_USED]
    mov x0, #1
    leave

// ---------------------------------------------------------------------------
// Hubs (USB 2.0 chapter 11): power every port, then reset and enumerate the
// ones with something connected. Hubs are not polled afterwards (no
// hot-plug), so their status-change endpoint is never opened.

// x0 = hub device (addressed, not configured). Reads the hub descriptor;
// returns x0 = 0 with USBD_HUB = port count.
usb_hub_probe:
    enter
    mov x19, x0
    ldr x2, [x19, #USBD_SPEED]
    cmp x2, #4                  // SuperSpeed hubs need USB 3 hub requests
    b.eq 9f
    mov x0, x19
    usb_setup x1, 0xa0, 6, 0x2900, 0, 8
    bl usb_control
    cbnz x0, 9f
    ldv x20, usb_ctrl_buf
    mov x0, x20
    mov x1, #8
    bl usb_inval
    ldrb w2, [x20, #1]
    cmp w2, #0x29
    b.ne 9f
    ldrb w2, [x20, #2]          // bNbrPorts
    cbz w2, 9f
    cmp w2, #15
    mov w3, #15
    csel w2, w3, w2, hi
    str x2, [x19, #USBD_HUB]
    ldrb w2, [x20, #5]          // bPwrOn2PwrGood, 2 ms units
    lsl x2, x2, #1
    stv x2, usb_hub_pgood, x3
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// x0 = configured hub device.
usb_hub_start:
    enter
    mov x19, x0
    address x2, usb_devs
    sub x2, x19, x2
    mov x3, #USBD_SIZE
    udiv x2, x2, x3
    add x22, x2, #1             // this hub as a parent
    ldr x20, [x19, #USBD_HUB]
    usb_say "USB: hub with "
    mov x0, x20
    bl usb_print_dec
    usb_say " ports\r\n"
    mov x21, #1
1:
    cmp x21, x20
    b.hi 2f
    mov x0, x19
    usb_setup x1, 0x23, 3, 8, 0, 0      // SET_FEATURE(PORT_POWER)
    orr x1, x1, x21, lsl #32
    bl usb_control
    add x21, x21, #1
    b 1b
2:
    ldv x0, usb_hub_pgood
    add x0, x0, #100            // power good, then connect debounce
    bl usb_delay_ms
    mov x21, #1
3:
    cmp x21, x20
    b.hi 9f
    mov x0, x19
    mov x1, x21
    bl usb_hub_port_status
    cbnz x1, 8f
    tbz w0, #0, 8f              // PORT_CONNECTION
    mov x0, x19
    usb_setup x1, 0x23, 1, 16, 0, 0     // CLEAR_FEATURE(C_PORT_CONNECTION)
    orr x1, x1, x21, lsl #32
    bl usb_control
    mov x0, x19
    usb_setup x1, 0x23, 3, 4, 0, 0      // SET_FEATURE(PORT_RESET)
    orr x1, x1, x21, lsl #32
    bl usb_control
    cbnz x0, 8f
    usb_imm x0, 500000
    bl usb_deadline
    mov x23, x0
4:
    mov x0, #10
    bl usb_delay_ms
    mov x0, x19
    mov x1, x21
    bl usb_hub_port_status
    cbnz x1, 5f
    tbnz w0, #4, 5f             // PORT_RESET still set
    tbnz w0, #20, 6f            // C_PORT_RESET
5:
    mov x0, x23
    bl usb_expired
    cbz x0, 4b
    b 8f
6:
    mov x24, x0
    mov x0, x19
    usb_setup x1, 0x23, 1, 20, 0, 0     // CLEAR_FEATURE(C_PORT_RESET)
    orr x1, x1, x21, lsl #32
    bl usb_control
    tbz w24, #1, 8f             // not enabled
    mov x0, #20                 // reset recovery
    bl usb_delay_ms
    mov x1, #1                  // full speed
    tst w24, #0x200
    mov x2, #2
    csel x1, x2, x1, ne         // low speed
    tst w24, #0x400
    mov x2, #3
    csel x1, x2, x1, ne         // high speed
    mov x0, x21
    mov x2, x22
    bl usb_attach
8:
    add x21, x21, #1
    b 3b
9:
    mov x0, #0
    leave

// x0 = hub, x1 = port. Returns x0 = wPortStatus | wPortChange << 16 with
// x1 = 0, or x1 = 1 when the request failed.
usb_hub_port_status:
    frame
    usb_setup x2, 0xa3, 0, 0, 0, 4      // GET_STATUS(port)
    orr x1, x2, x1, lsl #32
    bl usb_control
    cbnz x0, 1f
    ldv x0, usb_ctrl_buf
    mov x1, #4
    bl usb_inval
    ldr w0, [x0]
    mov x1, #0
    unframe
1:
    mov x0, #0
    mov x1, #1
    unframe

// ---------------------------------------------------------------------------
// HID boot keyboard. Reports are 8 bytes: modifiers, reserved, six usage
// codes. Keys become the bytes a serial terminal would send for them: ASCII,
// control codes, and VT220 escape sequences for cursor and function keys,
// which is what plat_poll_key already returns from the UART.

// x0 = configured keyboard.
usb_kbd_start:
    enter
    mov x19, x0
    ldr x20, [x19, #USBD_IFACE]
    mov x0, x19
    usb_setup x1, 0x21, 0x0b, 0, 0, 0   // SET_PROTOCOL(boot)
    orr x1, x1, x20, lsl #32
    bl usb_control
    mov x0, x19
    usb_setup x1, 0x21, 0x0a, 0, 0, 0   // SET_IDLE(0): reports on change only
    orr x1, x1, x20, lsl #32
    bl usb_control              // optional for boot keyboards: may stall
    address x9, usb_kbd_prev
    str xzr, [x9]
    stv xzr, usb_kbd_mods, x9
    stv xzr, usb_kbd_leds, x9
    stv xzr, usb_kbd_repeat_key, x9
    stv xzr, usb_kbd_errors, x9
    stv x19, usb_kbd_dev, x9
    usb_say "USB: keyboard\r\n"
    mov x0, #0
    leave

// Non-blocking. Returns x0 = the next byte from the USB keyboard, or 0.
usb_poll_key:
    adrp x9, usb_kbd_dev
    ldr x9, [x9, :lo12:usb_kbd_dev]
    cbz x9, usb_keyq_pop
    adrp x10, usb_busy          // inside a transfer already: queue only
    ldr x10, [x10, :lo12:usb_busy]
    cbnz x10, usb_keyq_pop
    enter
    mov x19, x9
    mov x2, #1
    stv x2, usb_busy, x3
    ldv x20, usb_small_buf
    add x20, x20, #2048
    mov x0, x19
    ldr x1, [x19, #USBD_EP_INTR]
    mov x2, x20
    mov x3, #8
    address x9, usb_hc
    ldr x9, [x9, #HC_INTR]
    blr x9
    cmp x0, #1
    b.eq 3f
    cbz x0, 2f
    // Errors: reset the endpoint now and then; give up after many.
    ldv x2, usb_kbd_errors
    add x2, x2, #1
    stv x2, usb_kbd_errors, x3
    cmp x2, #64
    b.lo 1f
    stv xzr, usb_kbd_dev, x3
    b 3f
1:
    mov x0, x19
    ldr x1, [x19, #USBD_EP_INTR]
    address x9, usb_hc
    ldr x9, [x9, #HC_RESET_EP]
    blr x9
    b 3f
2:
    cmp x1, #3
    b.lo 3f
    stv xzr, usb_kbd_errors, x3
    mov x21, x1
    mov x0, x20
    mov x1, #8
    bl usb_inval
21:
    cmp x21, #8                 // a short report: the rest reads as no keys
    b.hs 22f
    strb wzr, [x20, x21]
    add x21, x21, #1
    b 21b
22:
    mov x0, x20
    bl usb_kbd_report
3:
    bl usb_kbd_repeat
    stv xzr, usb_busy, x3
    bl usb_keyq_pop
    leave

// x0 = an 8-byte boot report.
usb_kbd_report:
    enter
    mov x19, x0
    ldrb w20, [x19]             // modifiers
    // Phantom state (ErrorRollOver in the key slots): keep the old state.
    ldrb w2, [x19, #2]
    cmp w2, #1
    b.eq 9f
    stv x20, usb_kbd_mods, x2
    address x21, usb_kbd_prev
    mov x22, #2
1:
    ldrb w23, [x19, x22]
    cmp w23, #4
    b.lo 4f
    mov x2, #2                  // already down in the last report?
2:
    ldrb w3, [x21, x2]
    cmp w3, w23
    b.eq 4f
    add x2, x2, #1
    cmp x2, #8
    b.lo 2b
    ldv x24, usb_keyq_tail      // newly pressed
    mov x0, x23
    bl usb_kbd_press
    ldv x2, usb_keyq_tail       // lock keys and the like queue nothing:
    cmp x2, x24                 // they never repeat
    b.eq 4f
    stv x23, usb_kbd_repeat_key, x2
    usb_imm x0, 500000             // typematic delay
    bl usb_deadline
    stv x0, usb_kbd_repeat_at, x2
4:
    add x22, x22, #1
    cmp x22, #8
    b.lo 1b
    // A released repeat key stops repeating.
    ldv x23, usb_kbd_repeat_key
    cbz x23, 7f
    mov x2, #2
5:
    ldrb w3, [x19, x2]
    cmp w3, w23
    b.eq 7f
    add x2, x2, #1
    cmp x2, #8
    b.lo 5b
    stv xzr, usb_kbd_repeat_key, x2
7:
    ldr x2, [x19]
    str x2, [x21]
9:
    leave

// Typematic repeat of the last key pressed while it stays down.
usb_kbd_repeat:
    frame
    ldv x2, usb_kbd_repeat_key
    cbz x2, 1f
    ldv x0, usb_kbd_repeat_at
    bl usb_expired
    cbz x0, 1f
    ldv x0, usb_kbd_repeat_key
    bl usb_kbd_press
    mov x0, #40000              // about 25 characters a second
    bl usb_deadline
    stv x0, usb_kbd_repeat_at, x2
1:
    unframe

// x0 = usage code of a key going down: queue its bytes.
usb_kbd_press:
    frame
    ldv x3, usb_kbd_mods
    mov x4, #0x22               // either shift
    tst x3, x4
    cset x4, ne
    cmp x0, #0x39               // Caps Lock: toggle, update the LED
    b.ne 1f
    ldv x2, usb_kbd_leds
    eor x2, x2, #2
    stv x2, usb_kbd_leds, x3
    bl usb_kbd_set_leds
    unframe
1:
    cmp x0, #0x53               // Num Lock: the LED only (keypad is numeric)
    b.ne 11f
    ldv x2, usb_kbd_leds
    eor x2, x2, #1
    stv x2, usb_kbd_leds, x3
    bl usb_kbd_set_leds
    unframe
11:
    cmp x0, #0x3a
    b.hs 5f
    // Printable keys 04h-38h.
    sub x5, x0, #4
    address x6, usb_kbd_plain
    address x7, usb_kbd_shifted
    cmp x4, #0
    csel x6, x7, x6, ne
    ldrb w0, [x6, x5]
    sub w5, w0, #'a'            // Caps Lock inverts shift for letters
    cmp w5, #25
    b.hi 2f
    ldv x2, usb_kbd_leds
    tbz x2, #1, 3f
    sub w0, w0, #0x20
    b 3f
2:
    sub w5, w0, #'A'
    cmp w5, #25
    b.hi 3f
    ldv x2, usb_kbd_leds
    tbz x2, #1, 3f
    add w0, w0, #0x20
3:
    mov x5, #0x11               // Ctrl: letters and [\]^_ become 01h-1Fh
    tst x3, x5
    b.eq 4f
    sub w5, w0, #0x40
    cmp w5, #0x3f
    b.hi 4f
    and w5, w0, #0x1f
    cbz w5, 41f                 // Ctrl-@ has no non-zero form
    mov w0, w5
4:
    cbz w0, 41f
    bl usb_keyq_push
41:
    unframe
5:
    // Keypad 54h-63h: always numeric.
    cmp x0, #0x54
    b.lo 6f
    cmp x0, #0x63
    b.hi 6f
    sub x5, x0, #0x54
    address x6, usb_kbd_keypad
    ldrb w0, [x6, x5]
    bl usb_keyq_push
    unframe
6:
    // Function and editing keys: escape sequences.
    address x6, usb_kbd_seq_codes
    mov x5, #0
7:
    ldrb w7, [x6, x5]
    cbz w7, 9f
    cmp w7, w0
    b.eq 8f
    add x5, x5, #1
    b 7b
8:
    address x6, usb_kbd_seq_text
    add x6, x6, x5, lsl #3      // 8 bytes each, NUL padded
    stp x19, x20, [sp, #-16]!
    mov x19, x6
    mov x20, #0
81:
    ldrb w0, [x19, x20]
    cbz w0, 82f
    bl usb_keyq_push
    add x20, x20, #1
    cmp x20, #8
    b.lo 81b
82:
    ldp x19, x20, [sp], #16
9:
    unframe

// Sends the LED state (SET_REPORT, output report 0).
usb_kbd_set_leds:
    frame
    ldv x0, usb_kbd_dev
    cbz x0, 1f
    ldv x2, usb_ctrl_buf
    ldv x3, usb_kbd_leds
    strb w3, [x2]
    mov x0, x2
    mov x1, #1
    bl usb_clean
    ldv x0, usb_kbd_dev
    ldr x2, [x0, #USBD_IFACE]
    usb_setup x1, 0x21, 0x09, 0x0200, 0, 1
    orr x1, x1, x2, lsl #32
    bl usb_control
1:
    unframe

// w0 = byte: append to the key queue (dropped when full). Leaf.
usb_keyq_push:
    address x9, usb_keyq_head
    ldp x10, x11, [x9]          // head (next to read), tail (next to write)
    add x12, x11, #1
    and x12, x12, #(USB_KEYQ - 1)
    cmp x12, x10
    b.eq 1f
    address x13, usb_keyq
    strb w0, [x13, x11]
    str x12, [x9, #8]
1:
    ret

// Returns x0 = the oldest queued byte, or 0. Leaf.
usb_keyq_pop:
    address x9, usb_keyq_head
    ldp x10, x11, [x9]
    cmp x10, x11
    b.eq 1f
    address x13, usb_keyq
    ldrb w0, [x13, x10]
    add x10, x10, #1
    and x10, x10, #(USB_KEYQ - 1)
    str x10, [x9]
    ret
1:
    mov x0, #0
    ret

// ---------------------------------------------------------------------------
// Mass storage: Bulk-Only Transport with SCSI commands, LUN 0, 512-byte
// blocks. Data moves through usb_bounce, at most 32 sectors per command.

// x0 = configured disk device.
usb_msc_start:
    enter
    mov x19, x0
    stv x19, usb_msc_dev, x2
    stv xzr, usb_msc_tag, x2
    // INQUIRY: a direct-access device.
    address x0, usb_scsi_inquiry
    mov x1, #6
    mov x2, #36
    mov x3, #1
    mov x4, #0
    bl usb_msc_command
    cbnz x0, usb_msc_bad
    ldv x20, usb_bounce
    ldrb w2, [x20]
    and w2, w2, #0x1f
    cbnz w2, usb_msc_bad
    usb_say "USB: storage \""
    mov x21, #8                 // vendor and product identification
1:
    ldrb w0, [x20, x21]
    sub w2, w0, #0x20
    cmp w2, #0x5e
    b.hi 2f
    bl usb_putc
2:
    add x21, x21, #1
    cmp x21, #32
    b.lo 1b
    usb_say "\""
    // TEST UNIT READY until the medium is ready: retried (after REQUEST
    // SENSE) only on a check condition and for at most 10 s; a transport
    // failure ends it at once, so a wedged disk cannot hold up the boot.
    usb_imm x0, 10000000
    bl usb_deadline
    mov x21, x0
3:
    address x0, usb_scsi_tur
    mov x1, #6
    mov x2, #0
    mov x3, #0
    mov x4, #0
    bl usb_msc_command
    cbz x0, 4f
    cmp x0, #1
    b.ne 31f
    bl usb_msc_sense
    mov x0, x21
    bl usb_expired
    cbnz x0, 31f
    mov x0, #50
    bl usb_delay_ms
    b 3b
31:
    usb_say " not ready\r\n"
    b usb_msc_fail
4:
    address x0, usb_scsi_capacity
    mov x1, #10
    mov x2, #8
    mov x3, #1
    mov x4, #0
    bl usb_msc_command
    cbz x0, 5f
    bl usb_msc_sense
    address x0, usb_scsi_capacity
    mov x1, #10
    mov x2, #8
    mov x3, #1
    mov x4, #0
    bl usb_msc_command
    cbnz x0, usb_msc_bad_nl
5:
    ldr w2, [x20]               // big-endian last LBA, block length
    rev w2, w2
    ldr w3, [x20, #4]
    rev w3, w3
    cmp w3, #512
    b.ne usb_msc_bad_size
    add x2, x2, #1
    stv x2, usb_msc_sectors, x3
    usb_say ", "
    ldv x0, usb_msc_sectors
    lsr x0, x0, #11
    bl usb_print_dec
    usb_say " MiB\r\n"
    mov x0, #0
    leave
usb_msc_bad_size:
    usb_say " has non-512-byte blocks\r\n"
    b usb_msc_fail
usb_msc_bad_nl:
    usb_say " "
usb_msc_bad:
    usb_say "USB: storage device not usable\r\n"
usb_msc_fail:
    stv xzr, usb_msc_dev, x2
    stv xzr, usb_msc_sectors, x2
    mov x0, #1
    leave

// REQUEST SENSE, to clear a check condition. Result ignored.
usb_msc_sense:
    frame
    address x0, usb_scsi_sense
    mov x1, #6
    mov x2, #18
    mov x3, #1
    mov x4, #0
    bl usb_msc_command
    unframe

// x0 = CDB, x1 = CDB length, x2 = data length (at most USB_BOUNCE, in or
// out of usb_bounce), x3 = 1 data in / 0 data out, x4 = 1 when all of the
// data must move (READ/WRITE: a short transfer or a nonzero residue with
// good status counts as a failed command). Returns x0 = 0 passed, 1 command
// failed (check condition), 2 transport failure.
usb_msc_command:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    mov x22, x3
    mov x26, #0                 // bytes the data stage moved
    mov x27, x4
    ldv x23, usb_msc_dev
    cbz x23, 98f
    ldv x24, usb_small_buf      // CBW
    stp xzr, xzr, [x24]
    stp xzr, xzr, [x24, #16]
    movz w2, #0x5355            // "USBC"
    movk w2, #0x4342, lsl #16
    str w2, [x24]
    ldv x2, usb_msc_tag
    add x2, x2, #1
    stv x2, usb_msc_tag, x3
    str w2, [x24, #4]
    str w21, [x24, #8]
    lsl w2, w22, #7
    strb w2, [x24, #12]         // flags: 80h data in
    strb w20, [x24, #14]
    add x0, x24, #15
    mov x1, x19
    mov x2, x20
    bl usb_copy
    mov x0, x24
    mov x1, #31
    bl usb_clean
    mov x0, x23
    ldr x1, [x23, #USBD_EP_BOUT]
    mov x2, x24
    mov x3, #31
    address x9, usb_hc
    ldr x9, [x9, #HC_BULK]
    blr x9
    cbnz x0, 97f
    // Data stage.
    cbz x21, 3f
    ldv x0, usb_bounce
    mov x1, x21
    bl usb_clean
    mov x0, x23
    ldr x1, [x23, #USBD_EP_BOUT]
    cbz x22, 1f
    ldr x1, [x23, #USBD_EP_BIN]
1:
    ldv x2, usb_bounce
    mov x3, x21
    address x9, usb_hc
    ldr x9, [x9, #HC_BULK]
    blr x9
    cbnz x0, 12f
    mov x26, x1
    b 2f
12:
    cmp x0, #USB_STALL
    b.ne 97f
    mov x0, x23                 // stalled data: clear it, the CSW follows
    ldr x1, [x23, #USBD_EP_BOUT]
    cbz x22, 11f
    ldr x1, [x23, #USBD_EP_BIN]
11:
    bl usb_clear_halt
2:
    cbz x22, 3f
    ldv x0, usb_bounce
    mov x1, x21
    bl usb_inval
3:
    // Status stage, retried once after a stall.
    mov x25, #2
4:
    add x0, x24, #1024
    mov x1, #512
    bl usb_clean
    mov x0, x23
    ldr x1, [x23, #USBD_EP_BIN]
    add x2, x24, #1024
    mov x3, #13
    address x9, usb_hc
    ldr x9, [x9, #HC_BULK]
    blr x9
    cbz x0, 5f
    cmp x0, #USB_STALL
    b.ne 97f
    mov x0, x23
    ldr x1, [x23, #USBD_EP_BIN]
    bl usb_clear_halt
    subs x25, x25, #1
    b.ne 4b
    b 97f
5:
    cmp x1, #13
    b.ne 97f
    add x0, x24, #1024
    mov x1, #13
    bl usb_inval
    ldr w2, [x24, #1024]
    movz w3, #0x5355            // "USBS"
    movk w3, #0x5342, lsl #16
    cmp w2, w3
    b.ne 97f
    ldr w2, [x24, #1028]
    ldr w3, [x24, #4]
    cmp w2, w3
    b.ne 97f
    ldrb w2, [x24, #1036]
    cbz w2, 6f
    cmp w2, #1
    b.ne 97f
    mov x0, #1
    leave
6:
    cbz x27, 7f
    cmp x26, x21                // all of it, by both counts
    b.ne 61f
    ldr w2, [x24, #1032]        // dCSWDataResidue
    cbnz w2, 61f
7:
    mov x0, #0
    leave
61:
    mov x0, #1
    leave
97:
    // Reset recovery (BOT 5.3.4): class reset, then clear both halts.
    mov x0, x23
    usb_setup x1, 0x21, 0xff, 0, 0, 0
    ldr x2, [x23, #USBD_IFACE]
    orr x1, x1, x2, lsl #32
    bl usb_control
    mov x0, x23
    ldr x1, [x23, #USBD_EP_BIN]
    bl usb_clear_halt
    mov x0, x23
    ldr x1, [x23, #USBD_EP_BOUT]
    bl usb_clear_halt
98:
    mov x0, #2
    leave

// x0 = LBA, x1 = sector count, x2 = buffer, w3 = 0 read / 1 write.
// Returns x0 = 0 on success, nonzero on a device error or a range outside
// the disk. The shape the multi-disk layer's disk_register takes.
.global usb_msc_rw
usb_msc_rw:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
    and x22, x3, #1
    ldv x2, usb_msc_dev
    cbz x2, 9f
    adds x2, x19, x20
    b.cs 9f
    ldv x3, usb_msc_sectors
    cmp x2, x3
    b.hi 9f
    ldv x2, usb_busy
    str x2, [sp, #-16]!
    mov x2, #1
    stv x2, usb_busy, x3
1:
    cbz x20, 8f
    mov x23, #(USB_BOUNCE / 512)
    cmp x20, x23
    csel x23, x20, x23, lo      // sectors this time
    lsl x24, x23, #9
    cbz x22, 2f
    ldv x0, usb_bounce
    mov x1, x21
    mov x2, x24
    bl usb_copy
2:
    mov x25, #3                 // tries after a check condition
    mov x26, #1                 // one more try after a transport failure
3:
    // READ(10) / WRITE(10): opcode, LBA (big-endian), length.
    sub sp, sp, #16
    stp xzr, xzr, [sp]
    mov w2, #0x28
    mov w3, #0x2a
    cmp x22, #0
    csel w2, w3, w2, ne
    strb w2, [sp]
    rev w2, w19
    str w2, [sp, #2]            // unaligned is fine on normal memory
    rev16 w2, w23
    strh w2, [sp, #7]
    mov x0, sp
    mov x1, #10
    mov x2, x24
    eor x3, x22, #1
    mov x4, #1
    bl usb_msc_command
    add sp, sp, #16
    cbz x0, 4f
    cmp x0, #1
    b.ne 31f
    bl usb_msc_sense
    subs x25, x25, #1
    b.ne 3b
    b 7f
31:
    subs x26, x26, #1           // already reset-recovered once: give up
    b.lo 7f
    b 3b
4:
    cbnz x22, 5f
    mov x0, x21
    ldv x1, usb_bounce
    mov x2, x24
    bl usb_copy
5:
    add x19, x19, x23
    sub x20, x20, x23
    add x21, x21, x24
    b 1b
7:
    ldr x2, [sp], #16
    stv x2, usb_busy, x3
    b 9f
8:
    ldr x2, [sp], #16
    stv x2, usb_busy, x3
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// ---------------------------------------------------------------------------
// Output helpers.

// x0 = value: unsigned decimal through usb_putc.
usb_print_dec:
    frame
    sub sp, sp, #32
    mov x1, sp
    add x1, x1, #24
    strb wzr, [x1]
    mov x2, #10
1:
    udiv x3, x0, x2
    msub x4, x3, x2, x0
    add w4, w4, #'0'
    sub x1, x1, #1
    strb w4, [x1]
    mov x0, x3
    cbnz x0, 1b
    mov x0, x1
    bl usb_puts
    add sp, sp, #32
    unframe

.section .rodata
// Usage codes 04h-38h, US layout.
usb_kbd_plain:
    .ascii "abcdefghijklmnopqrstuvwxyz1234567890"
    .byte 13, 27, 8, 9, ' '
    .ascii "-=[]\\#;'`,./"
usb_kbd_shifted:
    .ascii "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()"
    .byte 13, 27, 8, 9, ' '
    .ascii "_+{}|~:\"~<>?"
usb_kbd_keypad:                 // 54h-63h
    .ascii "/*-+"
    .byte 13
    .ascii "1234567890."
// Function and editing keys and the VT220/xterm sequences terminals send.
usb_kbd_seq_codes:
    .byte 0x52, 0x51, 0x4f, 0x50, 0x4a, 0x4d, 0x49, 0x4c, 0x4b, 0x4e
    .byte 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x40, 0x41, 0x42, 0x43, 0x44, 0x45
    .byte 0
.balign 8
usb_kbd_seq_text:
    .ascii "\033[A\0\0\0\0\0"       // up
    .ascii "\033[B\0\0\0\0\0"       // down
    .ascii "\033[C\0\0\0\0\0"       // right
    .ascii "\033[D\0\0\0\0\0"       // left
    .ascii "\033[H\0\0\0\0\0"       // home
    .ascii "\033[F\0\0\0\0\0"       // end
    .ascii "\033[2~\0\0\0\0"        // insert
    .ascii "\033[3~\0\0\0\0"        // delete
    .ascii "\033[5~\0\0\0\0"        // page up
    .ascii "\033[6~\0\0\0\0"        // page down
    .ascii "\033OP\0\0\0\0\0"       // F1-F4
    .ascii "\033OQ\0\0\0\0\0"
    .ascii "\033OR\0\0\0\0\0"
    .ascii "\033OS\0\0\0\0\0"
    .ascii "\033[15~\0\0\0"         // F5-F12
    .ascii "\033[17~\0\0\0"
    .ascii "\033[18~\0\0\0"
    .ascii "\033[19~\0\0\0"
    .ascii "\033[20~\0\0\0"
    .ascii "\033[21~\0\0\0"
    .ascii "\033[23~\0\0\0"
    .ascii "\033[24~\0\0\0"
// SCSI commands with constant fields.
usb_scsi_inquiry: .byte 0x12, 0, 0, 0, 36, 0
usb_scsi_tur: .byte 0, 0, 0, 0, 0, 0
usb_scsi_sense: .byte 0x03, 0, 0, 0, 18, 0
usb_scsi_capacity: .byte 0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0

.section .bss
.balign 16
usb_hc: .skip 64                // host controller entry points (HC_*)
usb_devs: .skip USB_MAXDEV * USBD_SIZE
usb_freq: .skip 8
usb_dma_base: .skip 8
usb_dma_next: .skip 8
usb_dma_end: .skip 8
usb_ctrl_buf: .skip 8
usb_small_buf: .skip 8
usb_bounce: .skip 8
usb_busy: .skip 8
usb_kbd_dev: .skip 8
usb_kbd_prev: .skip 8
usb_kbd_mods: .skip 8
usb_kbd_leds: .skip 8           // bit 0 Num Lock, bit 1 Caps Lock
usb_kbd_repeat_key: .skip 8
usb_kbd_repeat_at: .skip 8
usb_kbd_errors: .skip 8
usb_keyq_head: .skip 8
usb_keyq_tail: .skip 8
usb_keyq: .skip USB_KEYQ
usb_msc_dev: .skip 8
usb_msc_tag: .skip 8
usb_hub_pgood: .skip 8
usb_msc_sectors: .skip 8        // capacity in 512-byte sectors (0: no disk)
.section .text

.ifndef USB_STANDALONE
// ---------------------------------------------------------------------------
// Kernel glue. platform_go_native calls usb_reserve while boot services
// still run; efi_main calls usb_boot once native, and usb_mount after
// CONFIG.SYS so the USB disk takes the next drive letter after the
// DEVICE= drives. In firmware mode none of this runs.

// Sets aside the DMA pool (EfiLoaderData pages survive ExitBootServices).
usb_reserve:
    frame
    sub sp, sp, #16
    mov x2, #0xffffffff         // AllocateMaxAddress: below 4 GiB, so a
    str x2, [sp]                // 32-bit (AC64 = 0) controller can reach it
    mov x0, #1
    mov x1, #2                  // EfiLoaderData
    mov x2, #USB_DMA_PAGES
    mov x3, sp
    address x4, boot_services
    ldr x4, [x4]
    ldr x4, [x4, #40]           // AllocatePages
    blr x4
    ldr x2, [sp]
    add sp, sp, #16
    mov x3, x0
    mov x0, x2
    cbz x3, 2f
    mov x0, #USB_DMA_PAGES      // none low: anywhere (xHCI then needs AC64)
    bl plat_alloc_pages
    cbz x0, 1f
2:
    stv x0, usb_dma_base, x2
    stv x0, usb_dma_next, x2
    add x0, x0, #(USB_DMA_PAGES * 4096)
    stv x0, usb_dma_end, x2
1:
    unframe

// Starts the controller and enumerates. A missing or failing controller
// leaves the console and disks exactly as they were.
usb_boot:
    frame
    adrp x0, platform_native
    ldr x0, [x0, :lo12:platform_native]
    cbz x0, 9f
    ldv x0, usb_dma_base
    cbz x0, 9f
    bl usb_core_init
    cbnz x0, 9f
    ldv x0, plat_ecam
    cbz x0, 1f
    bl xhci_init
    b 9f
1:
    ldv x0, plat_uart           // no PCI, UART in the BCM2837 peripheral
    lsr x0, x0, #24             // window: a Raspberry Pi 3 and its DWC2
    cmp x0, #0x3f
    b.ne 9f
    bl dwc2_init
9:
    unframe

// Mounts the USB disk's first FAT partition (or an unpartitioned FAT
// volume) as the next free drive letter.
usb_mount:
    enter
    ldv x2, usb_msc_sectors
    cbz x2, 9f
    ldv x19, usb_bounce         // sector 0, read into the bounce buffer's
    add x19, x19, #(USB_BOUNCE / 2)     // upper half (usb_msc_rw uses the lower)
    mov x0, #0
    mov x1, #1
    mov x2, x19
    mov x3, #0
    bl usb_msc_rw
    cbnz x0, 8f
    ldrb w2, [x19, #510]
    cmp w2, #0x55
    b.ne 8f
    ldrb w2, [x19, #511]
    cmp w2, #0xaa
    b.ne 8f
    mov x20, #0                 // start
    ldv x21, usb_msc_sectors    // length
    ldrb w2, [x19]              // a boot sector (jump) rather than an MBR?
    cmp w2, #0xeb
    b.eq 4f
    cmp w2, #0xe9
    b.eq 4f
    mov x22, #0
1:
    mov x2, #16
    mov x3, #0x1be
    madd x2, x22, x2, x3
    add x3, x19, x2
    ldrb w4, [x3, #4]           // FAT types: 01 04 06 0B 0C 0E, EF (ESP)
    cmp w4, #1
    b.eq 2f
    cmp w4, #4
    b.eq 2f
    cmp w4, #6
    b.eq 2f
    cmp w4, #0x0b
    b.eq 2f
    cmp w4, #0x0c
    b.eq 2f
    cmp w4, #0x0e
    b.eq 2f
    cmp w4, #0xef
    b.ne 3f
2:
    mov x23, x3
    add x0, x23, #8
    bl plat_ld32
    mov x20, x0
    add x0, x23, #12
    bl plat_ld32
    mov x21, x0
    cbz x21, 3f
    adds x2, x20, x21
    b.cs 3f
    ldv x3, usb_msc_sectors
    cmp x2, x3
    b.ls 4f
3:
    add x22, x22, #1
    cmp x22, #4
    b.lo 1b
    b 8f
4:
    stv x20, usb_part_start, x2
    stv x21, usb_part_len, x2
    address x0, usb_part_rw
    mov x1, #512
    mov x2, x21
    bl drive_add_block
    cbnz x1, 8f
    mov x19, x0
    usb_say "USB: disk is drive "
    add x0, x19, #'A'
    bl usb_putc
    usb_say ":\r\n"
    leave
8:
    usb_say "USB: no FAT volume on the disk\r\n"
9:
    leave

// Block driver entry for the drive table: x0 = sector in the partition,
// x1 = buffer, x2 = count, x3 = 1 to write. Returns x0 = 0.
usb_part_rw:
    ldv x9, usb_part_len
    adds x10, x0, x2
    b.cs 1f
    cmp x10, x9
    b.hi 1f
    ldv x9, usb_part_start
    add x0, x0, x9
    mov x9, x1
    mov x1, x2
    mov x2, x9
    b usb_msc_rw
1:
    mov x0, #1
    ret

usb_puts:
    b puts
usb_putc:
    b plat_putc

.section .bss
.balign 8
usb_part_start: .skip 8
usb_part_len: .skip 8
.section .text
.endif
