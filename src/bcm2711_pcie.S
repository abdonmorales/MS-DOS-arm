// SPDX-License-Identifier: MIT
// Raspberry Pi 4 USB: the VIA VL805 xHCI controller sits behind the BCM2711
// PCI Express root complex (registers at FD500000h), which nothing else in
// this kernel brings up. Native mode on a Pi 4 only (usb_boot); firmware
// mode and every other machine never run any of it.
//
//   1. If the firmware left the link up with an outbound memory window and
//      the VL805 enumerated on bus 1 (what the pftf RPi4 UEFI does), that
//      configuration is reused: nothing is reset.
//   2. Otherwise the root complex is brought up from scratch: bridge and
//      PERST# reset, SerDes power, inbound window 0 -> RAM below 1 GiB (the
//      device DMAs to PCI address = CPU address there), outbound window
//      CPU 6_0000_0000h -> PCI F800_0000h, link training (bounded wait),
//      then bus 1 device 0: BAR0 in the window, memory + bus master.
//   3. The VideoCore firmware is asked to load the VL805's own firmware
//      (property tag NOTIFY_XHCI_RESET, value = the device's PCI address).
//   4. The BAR0 address (a CPU address) goes to xhci_attach_mmio.
//
// Every wait is bounded; any failure returns 0 and the Pi simply has no USB.
// Register layout from public documentation of the BCM2711 root complex.
// UNVERIFIED on hardware: QEMU's raspi4b has no PCIe or VL805 model, so only
// the address and window arithmetic is unit-tested (tools/unit.py).

.equ PCIE_BASE, 0xfd500000
// Root-complex registers (offsets from PCIE_BASE; 0-FFFh is the root port's
// own type 1 configuration header).
.equ PCIE_RC_CLASS, 0x043c          // class code override, bits 23:0
.equ PCIE_RC_ENDIAN, 0x0188         // bits 3:2: byte-lane mode, 0 = little
.equ PCIE_CFG_DATA, 0x8000          // 4 KiB window onto the selected device
.equ PCIE_CFG_INDEX, 0x9000         // (bus << 20) | (dev << 15) | (fn << 12)
.equ PCIE_MISC_CTRL, 0x4008
.equ PCIE_WIN0_LO, 0x400c           // outbound window 0: PCI address
.equ PCIE_WIN0_HI, 0x4010
.equ PCIE_STATUS, 0x4068
.equ PCIE_WIN0_BASE_LIMIT, 0x4070   // CPU base MiB [15:4], limit MiB [31:20]
.equ PCIE_WIN0_BASE_HI, 0x4080
.equ PCIE_WIN0_LIMIT_HI, 0x4084
.equ PCIE_RC_BAR2_LO, 0x4034        // inbound window: PCI address | size code
.equ PCIE_RC_BAR2_HI, 0x4038
.equ PCIE_HARD_DEBUG, 0x4204
.equ PCIE_UBUS_BAR2_REMAP, 0x40b4   // inbound window's CPU address | enable
.equ PCIE_RGR1_SW_INIT, 0x9210      // bit 0 PERST#, bit 1 bridge
.equ PCIE_MISC_SCB_EN, 0x1000       // MISC_CTRL: inbound accesses enabled
.equ PCIE_MISC_UR, 0x2000           // config reads of absent devices: ffffffff
.equ PCIE_MISC_RCB, 0x480           // 64-byte read completion boundary + MPS
.equ PCIE_LINK_UP, 0x30             // STATUS: PHY link up (4), DL active (5)
.equ PCIE_IDDQ, 0x08000000          // HARD_DEBUG: SerDes powered down
.equ PCIE_CPU_WIN, 0x600000000      // outbound window, CPU side
.equ PCIE_PCI_WIN, 0xf8000000       // and PCI side
.equ PCIE_WIN_SIZE, 0x4000000       // 64 MiB
.equ PCIE_INBOUND, 0x40000000       // PCI 0 -> CPU 0, 1 GiB
.equ PCIE_VL805_ID, 0x1106          // VIA vendor
.equ PCIE_NOTIFY_TAG, 0x00030058    // firmware: NOTIFY_XHCI_RESET
.equ PCIE_DEV_ADDR, 0x100000        // bus 1, device 0, function 0
.equ PCIE_MBOX_POLL, 2000000

.section .text

.macro pcie_rd reg, off             // x19 = PCIE_BASE
    mov64 x10, \off
    ldr \reg, [x19, x10]
.endm
.macro pcie_wr reg, off
    mov64 x10, \off
    str \reg, [x19, x10]
.endm

// ---------------------------------------------------------------------------
// Pure arithmetic (leaf, unit-tested).

// x0 = bus, x1 = device, x2 = function -> EXT_CFG_INDEX value.
pcie_cfg_index:
    and x0, x0, #0xff
    lsl x0, x0, #20
    and x1, x1, #0x1f
    orr x0, x0, x1, lsl #15
    and x2, x2, #7
    orr x0, x0, x2, lsl #12
    ret

// x0 = outbound window CPU base (1 MiB aligned), x1 = size (multiple of
// 1 MiB, >= 1 MiB). Returns x0 = BASE_LIMIT, x1 = BASE_HI, x2 = LIMIT_HI.
pcie_win_regs:
    lsr x3, x0, #20             // base, MiB
    add x4, x0, x1
    sub x4, x4, #1
    lsr x4, x4, #20             // last MiB
    and x0, x3, #0xfff
    lsl x0, x0, #4
    and x5, x4, #0xfff
    orr x0, x0, x5, lsl #20
    lsr x1, x3, #12
    lsr x2, x4, #12
    ret

// x0 = size in bytes -> inbound window size code (log2(size) - 15), or
// 0 when the size is not a power of two between 32 KiB and 2^47.
pcie_size_code:
    cbz x0, 9f
    sub x1, x0, #1
    tst x0, x1
    b.ne 9f
    clz x1, x0
    mov x2, #63
    sub x1, x2, x1              // log2
    subs x0, x1, #15
    b.lo 9f
    ret
9:
    mov x0, #0
    ret

// x0 = BAR address (PCI), x1 = window PCI base, x2 = window CPU base,
// x3 = window size. Returns x0 = CPU address, or 0 when the BAR lies
// outside the window.
pcie_bar_cpu:
    subs x0, x0, x1
    b.lo 9f
    cmp x0, x3
    b.hs 9f
    add x0, x0, x2
    ret
9:
    mov x0, #0
    ret

// x0 = microseconds. Leaf, generic timer.
pcie_delay_us:
    mrs x1, cntfrq_el0
    mul x1, x1, x0
    mov64 x2, 1000000
    udiv x1, x1, x2
    mrs x3, cntvct_el0
    add x1, x1, x3
1:
    mrs x3, cntvct_el0
    cmp x3, x1
    b.lo 1b
    ret

// ---------------------------------------------------------------------------

// Returns x0 = CPU address of the VL805's registers, or 0 (no USB).
pcie_pi4_start:
    enter
    mov64 x19, PCIE_BASE
    ldv x0, usb_dma_end         // device DMA reaches the first 1 GiB only
    mov x1, #PCIE_INBOUND
    cmp x0, x1
    b.hi 8f
    ldv x0, usb_dma_base
    cbz x0, 8f
    mov x0, x19                 // map the controller's registers
    add x1, x19, #0x10000
    bl mmu_map_device
    bl pcie_reuse
    mov x20, x0
    cbnz x20, 2f
    bl pcie_bringup
    mov x20, x0
    cbz x20, 8f
2:
    bl pcie_notify_firmware     // failure is not fatal: the firmware may
    mov x0, #5000               // already have loaded the VL805
    bl pcie_delay_us
    mov x0, x20
    add x1, x20, #0x10000
    bl mmu_map_device
    mov x0, x20
    leave
8:
    usb_say "USB: Pi 4 PCIe did not come up\r\n"
    mov x0, #0
    leave

// Reuse what the firmware set up. Returns x0 = BAR0 CPU address or 0.
pcie_reuse:
    enter
    pcie_rd w2, PCIE_STATUS
    and w2, w2, #PCIE_LINK_UP
    cmp w2, #PCIE_LINK_UP
    b.ne 9f
    pcie_rd w0, PCIE_MISC_CTRL
    orr w0, w0, #PCIE_MISC_UR
    pcie_wr w0, PCIE_MISC_CTRL
    pcie_rd w21, PCIE_WIN0_BASE_LIMIT
    cbz w21, 9f
    pcie_rd w22, PCIE_WIN0_BASE_HI
    pcie_rd w23, PCIE_WIN0_LIMIT_HI
    // CPU base and last MiB of the outbound window.
    ubfx x0, x21, #4, #12
    orr x0, x0, x22, lsl #12
    lsl x24, x0, #20            // CPU base
    ubfx x1, x21, #20, #12
    orr x1, x1, x23, lsl #12
    lsl x1, x1, #20
    subs x1, x1, x24
    b.lo 9f
    add x25, x1, #0x100000      // size
    pcie_rd w0, PCIE_WIN0_LO
    pcie_rd w1, PCIE_WIN0_HI
    and x26, x0, #0xfff00000
    orr x26, x26, x1, lsl #32   // PCI base
    mov x0, #PCIE_DEV_ADDR
    bl pcie_dev_select
    mov x19, x0                 // device config window
    ldr w0, [x19]
    and w1, w0, #0xffff
    mov w2, #PCIE_VL805_ID
    cmp w1, w2
    b.ne 9f
    ldr w2, [x19, #0x10]
    tbnz w2, #0, 9f             // an I/O BAR is not an xHCI
    and x0, x2, #0xfffffff0
    and w3, w2, #6
    cmp w3, #4
    b.ne 1f
    ldr w3, [x19, #0x14]
    orr x0, x0, x3, lsl #32
1:
    mov x1, x26
    mov x2, x24
    mov x3, x25
    bl pcie_bar_cpu
    cbz x0, 9f
    mov x20, x0
    ldrh w2, [x19, #4]
    orr w2, w2, #6
    strh w2, [x19, #4]
    mov x0, x20
    leave
9:
    mov x0, #0
    leave

// x0 = (bus, dev, fn) index. Selects that device and returns x0 = its 4 KiB
// config window. Clobbers x10.
pcie_dev_select:
    mov64 x10, PCIE_BASE
    mov64 x11, PCIE_CFG_INDEX
    str w0, [x10, x11]
    dsb sy
    ldr w0, [x10, x11]          // read back: the write has landed
    mov64 x11, PCIE_CFG_DATA
    add x0, x10, x11
    ret

// From-scratch bring-up. Returns x0 = BAR0 CPU address or 0.
pcie_bringup:
    enter
    mov64 x19, PCIE_BASE
    // Reset the bridge and PERST#, power the SerDes, release the bridge.
    mov w0, #3
    pcie_wr w0, PCIE_RGR1_SW_INIT
    mov x0, #200
    bl pcie_delay_us
    pcie_rd w0, PCIE_RGR1_SW_INIT
    bic w0, w0, #2
    pcie_wr w0, PCIE_RGR1_SW_INIT
    mov x0, #200
    bl pcie_delay_us
    pcie_rd w0, PCIE_HARD_DEBUG
    mov w1, #PCIE_IDDQ
    bic w0, w0, w1
    pcie_wr w0, PCIE_HARD_DEBUG
    mov x0, #200
    bl pcie_delay_us
    // Inbound window: PCI 0 -> CPU 0, 1 GiB; the matching size in MISC_CTRL.
    mov x0, #PCIE_INBOUND
    bl pcie_size_code
    cbz x0, 9f
    mov x21, x0
    pcie_rd w0, PCIE_MISC_CTRL
    mov w1, #0xf8000000
    bic w0, w0, w1
    orr w0, w0, w21, lsl #27
    mov w1, #(PCIE_MISC_SCB_EN | PCIE_MISC_UR | PCIE_MISC_RCB)
    orr w0, w0, w1
    pcie_wr w0, PCIE_MISC_CTRL
    pcie_wr w21, PCIE_RC_BAR2_LO
    pcie_wr wzr, PCIE_RC_BAR2_HI
    mov w0, #1
    pcie_wr w0, PCIE_UBUS_BAR2_REMAP
    // The root port is a PCI-PCI bridge, little-endian.
    pcie_rd w0, PCIE_RC_CLASS
    mov w1, #0xffffff
    bic w0, w0, w1
    mov w1, #0x0400
    movk w1, #0x06, lsl #16
    orr w0, w0, w1
    pcie_wr w0, PCIE_RC_CLASS
    pcie_rd w0, PCIE_RC_ENDIAN
    bic w0, w0, #0xc
    pcie_wr w0, PCIE_RC_ENDIAN
    // Release PERST# (RGR1_SW_INIT bit 0 on the BCM2711; MISC_PCIE_CTRL's
    // PERSTB bit belongs to later Broadcom parts) and wait for the link: 100 ms for the device, then
    // up to 500 ms of training.
    pcie_rd w0, PCIE_RGR1_SW_INIT
    bic w0, w0, #1
    pcie_wr w0, PCIE_RGR1_SW_INIT
    mov64 x0, 100000
    bl pcie_delay_us
    mov x22, #100
1:
    pcie_rd w0, PCIE_STATUS
    and w0, w0, #PCIE_LINK_UP
    cmp w0, #PCIE_LINK_UP
    b.eq 2f
    mov x0, #5000
    bl pcie_delay_us
    subs x22, x22, #1
    b.ne 1b
    b 9f                        // no link: no VL805 (or it never trained)
2:
    // Outbound window and the root port's bus numbers and memory window.
    mov64 x0, PCIE_CPU_WIN
    mov64 x1, PCIE_WIN_SIZE
    bl pcie_win_regs
    mov w21, w1
    mov w22, w2
    pcie_wr w0, PCIE_WIN0_BASE_LIMIT
    pcie_wr w21, PCIE_WIN0_BASE_HI
    pcie_wr w22, PCIE_WIN0_LIMIT_HI
    mov64 x0, PCIE_PCI_WIN
    pcie_wr w0, PCIE_WIN0_LO
    pcie_wr wzr, PCIE_WIN0_HI
    mov w0, #0x0100
    movk w0, #0x0001, lsl #16   // primary 0, secondary 1, subordinate 1
    str w0, [x19, #0x18]
    mov w0, #((PCIE_PCI_WIN >> 16) & 0xffff)
    mov w1, #(((PCIE_PCI_WIN + PCIE_WIN_SIZE - 1) >> 16) & 0xfff0)
    orr w0, w0, w1, lsl #16     // memory base / limit, 1 MiB units
    str w0, [x19, #0x20]
    ldrh w0, [x19, #4]
    orr w0, w0, #6
    strh w0, [x19, #4]
    dsb sy
    // Bus 1 device 0: the VL805. BAR0 at the start of the window.
    mov x0, #PCIE_DEV_ADDR
    bl pcie_dev_select
    mov x21, x0
    ldr w0, [x21]
    and w1, w0, #0xffff
    mov w2, #PCIE_VL805_ID
    cmp w1, w2
    b.ne 9f
    mov64 x0, PCIE_PCI_WIN
    str w0, [x21, #0x10]
    ldr w1, [x21, #0x10]
    and w2, w1, #6
    cmp w2, #4
    b.ne 3f
    str wzr, [x21, #0x14]
3:
    ldrh w0, [x21, #4]
    orr w0, w0, #6
    strh w0, [x21, #4]
    dsb sy
    mov64 x0, PCIE_CPU_WIN
    leave
9:
    mov x0, #0
    leave

// Ask the VideoCore to load the VL805's firmware (tag NOTIFY_XHCI_RESET).
// Returns x0 = 0 when it answered, else 1. The 32-byte message lives in the
// USB DMA pool (below 1 GiB; the mailbox sees it through the uncached alias,
// so it is cleaned before and invalidated after, as for the EMMC2 clock).
pcie_notify_firmware:
    enter
    mov x0, #4096
    mov x1, #16
    bl usb_dma_alloc
    cbz x0, 9f
    mov x19, x0
    mov w3, #32
    str w3, [x19]
    str wzr, [x19, #4]
    mov64 x3, PCIE_NOTIFY_TAG
    str w3, [x19, #8]
    mov w3, #4
    str w3, [x19, #12]          // value buffer bytes
    str wzr, [x19, #16]
    mov w3, #PCIE_DEV_ADDR
    str w3, [x19, #20]
    str wzr, [x19, #24]         // end tag
    mov x0, x19
    mov x1, #32
    mov x2, #0
    bl sd_cache
    mov64 x20, (RPI4_PERI + RPI_MAILBOX)
    and x7, x19, #0x3fffffff
    orr x7, x7, #0xc0000000
    mov64 x3, PCIE_MBOX_POLL
1:
    ldr w4, [x20, #0x38]        // ARM -> VC mailbox full?
    tbz w4, #31, 2f
    subs x3, x3, #1
    b.ne 1b
    b 9f
2:
    orr w4, w7, #8              // channel 8: property tags
    str w4, [x20, #0x20]
    mov64 x3, PCIE_MBOX_POLL
3:
    ldr w4, [x20, #0x18]        // VC -> ARM empty?
    tbnz w4, #30, 4f
    ldr w4, [x20]
    and w5, w4, #0xf
    cmp w5, #8
    b.ne 4f
    bic w4, w4, #0xf
    cmp w4, w7
    b.eq 5f
4:
    subs x3, x3, #1
    b.ne 3b
    b 9f
5:
    mov x0, x19
    mov x1, #32
    mov x2, #1
    bl sd_cache
    ldr w4, [x19, #4]
    mov w5, #0x80000000         // request successful
    cmp w4, w5
    b.ne 9f
    mov x0, #0
    leave
9:
    mov x0, #1
    leave
