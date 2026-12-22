// SPDX-License-Identifier: MIT
// Platform layer. UEFI is only the boot loader: once the runtime has found a
// console UART (ACPI SPCR) and the boot disk on virtio-blk (ACPI MCFG + PCI
// ECAM), it reserves its memory, calls ExitBootServices and from then on owns
// the machine: its own exception vectors, PL011 console (interrupt driven,
// src/irq.S), virtio-blk driver, memory arena and program loader. On boards without those drivers it
// stays in firmware mode and uses UEFI services instead.

.equ PLAT_ARENA_BYTES, 0x2000000        // 32 MiB DOS memory arena
.equ PLAT_GRANULE_SHIFT, 16             // 64 KiB arena granules
.equ PLAT_GRANULES, 512
.equ VQ_SIZE, 8

.section .text

// ---------------------------------------------------------------------------
// Console

// w0 = byte.
plat_putc:
    adrp x1, platform_native
    ldr x1, [x1, :lo12:platform_native]
    cbz x1, 2f
    ldv x1, fbcon_active        // a screen mirrors the UART (src/fbcon.S)
    cbnz x1, fbcon_mirror
plat_putc_uart:
    ldv x1, plat_uart
    adrp x2, plat_uart_type
    ldr x2, [x2, :lo12:plat_uart_type]
    cbnz x2, 4f
1:
    ldr w2, [x1, #0x18]         // UARTFR
    tbnz w2, #5, 1b             // TXFF
    and w0, w0, #0xff
    str w0, [x1]
    ret
4:
    cmp x2, #1
    b.ne 8f
41:
    ldr w2, [x1, #0x14]         // 16550 / mini UART LSR: transmitter empty
    tbz w2, #5, 41b
    and w0, w0, #0xff
    str w0, [x1]
    ret
8:
    cmp x2, #4
    b.hs 9f
    cmp x2, #2                  // byte registers: LSR at 5 or 5 * 4
    mov x3, #5
    mov x4, #0x14
    csel x3, x3, x4, eq
81:
    ldrb w2, [x1, x3]
    tbz w2, #5, 81b
    strb w0, [x1]
    ret
9:
    // Types 4-7: 32-bit registers, polled for transmit space.
    and w0, w0, #0xff
    cmp x2, #5
    b.lo 91f
    b.eq 92f
    cmp x2, #6
    b.eq 93f
    cmp x2, #7
    b.ne 99f
97:
    ldr w2, [x1, #0x0c]         // Amlogic UART_STATUS: bit 21 TX FIFO full
    tbnz w2, #21, 97b
    str w0, [x1]                // UART_WFIFO
99:
    ret
91:
    ldr w2, [x1, #0xb4]         // i.MX UTS: bit 4 TXFULL
    tbnz w2, #4, 91b
    str w0, [x1, #0x40]         // URTX
    ret
92:
    ldr w2, [x1, #0x14]         // LPUART STAT: bit 23 TDRE
    tbz w2, #23, 92b
    str w0, [x1, #0x1c]         // DATA
    ret
93:
    ldr w2, [x1, #0x10]         // Samsung/Apple UTRSTAT: bit 2 transmitter empty
    tbz w2, #2, 93b
    str w0, [x1, #0x20]         // UTXH
    ret
2:
    // The UEFI console shows ESC as '?', so ANSI sequences (from ANSI.SYS)
    // become ConOut calls: ESC[2J clear, ESC[r;cH/f position, ESC[..m
    // colours. Other sequences are dropped.
    and w0, w0, #0xff
    address x9, fw_esc_state
    ldr x10, [x9]
    cbnz x10, 5f
    cmp w0, #27
    b.ne plat_fw_output
    mov x10, #1
    str x10, [x9]
    str xzr, [x9, #8]           // parameter count
    stp xzr, xzr, [x9, #16]     // parameters
    stp xzr, xzr, [x9, #32]
    ret
5:
    cmp x10, #1
    b.ne 6f
    cmp w0, #'['
    csel x10, xzr, x10, ne      // ESC 7, ESC 8 and the like: dropped
    mov x11, #2
    csel x10, x11, x10, eq
    str x10, [x9]
    ret
6:
    sub w11, w0, #'0'
    cmp w11, #9
    b.hi 7f
    ldr x12, [x9, #8]           // a digit of the current parameter
    cmp x12, #3
    b.hi 61f
    add x13, x9, #16
    ldr x14, [x13, x12, lsl #3]
    mov x15, #10
    madd x14, x14, x15, x11
    str x14, [x13, x12, lsl #3]
61:
    ret
7:
    cmp w0, #';'
    b.ne 71f
    ldr x12, [x9, #8]
    add x12, x12, #1
    str x12, [x9, #8]
    ret
71:
    cmp w0, #'='                // ESC[=7h and ESC[?..: parameters too
    b.eq 61b
    cmp w0, #'?'
    b.eq 61b
    str xzr, [x9]               // the final letter
    address x10, system_table
    ldr x10, [x10]
    ldr x10, [x10, #64]         // ConOut
    cmp w0, #'J'
    b.ne 72f
    ldr x2, [x10, #48]          // ClearScreen
    mov x0, x10
    br x2
72:
    cmp w0, #'H'
    b.eq 73f
    cmp w0, #'f'
    b.ne 74f
73:
    ldp x11, x12, [x9, #16]     // row, column (1-based; 0 means 1)
    subs x11, x11, #1
    csel x11, xzr, x11, lo
    subs x12, x12, #1
    csel x12, xzr, x12, lo
    mov x0, x10
    mov x1, x12
    mov x2, x11
    ldr x3, [x10, #56]          // SetCursorPosition(column, row)
    br x3
74:
    cmp w0, #'m'
    b.ne 79f
    address x11, fw_attribute
    ldr x12, [x11]
    ldr x13, [x9, #8]
    add x13, x13, #1            // parameters given
    mov x14, #0
75:
    add x15, x9, #16
    ldr x15, [x15, x14, lsl #3]
    cbnz x15, 751f
    mov x12, #0x07              // 0: normal
    b 76f
751:
    cmp x15, #1
    b.ne 752f
    orr x12, x12, #0x08         // bold: bright
    b 76f
752:
    sub x16, x15, #30
    cmp x16, #7
    b.hi 753f
    address x17, fw_ansi_colour
    ldrb w16, [x17, x16]
    and x12, x12, #0xf8
    orr x12, x12, x16
    b 76f
753:
    sub x16, x15, #40
    cmp x16, #7
    b.hi 76f
    address x17, fw_ansi_colour
    ldrb w16, [x17, x16]
    bic x12, x12, #0x70
    orr x12, x12, x16, lsl #4
76:
    add x14, x14, #1
    cmp x14, x13
    b.hs 77f
    cmp x14, #4
    b.lo 75b
77:
    str x12, [x11]
    mov x0, x10
    mov x1, x12
    ldr x2, [x10, #40]          // SetAttribute
    br x2
79:
    ret
plat_fw_output:
    frame
    sub sp, sp, #16
    strh w0, [sp]
    strh wzr, [sp, #2]
    mov x1, sp
    address x0, system_table
    ldr x0, [x0]
    ldr x0, [x0, #64]
    ldr x2, [x0, #8]            // ConOut->OutputString
    blr x2
    add sp, sp, #16
    unframe

// Non-blocking. Returns x0 = byte, or 0 when no key is waiting.
plat_poll_key:
    adrp x1, platform_native
    ldr x1, [x1, :lo12:platform_native]
    cbz x1, 2f
    adrp x1, irq_active         // interrupt mode: the receive ring
    ldr x1, [x1, :lo12:irq_active]
    cbz x1, 8f
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    bl irq_poll_key
    ldp x29, x30, [sp], #16
    cbz w0, 1f                  // ring empty: still poll the USB keyboard
    ret
8:
    ldv x1, plat_uart
    adrp x2, plat_uart_type
    ldr x2, [x2, :lo12:plat_uart_type]
    cbz x2, 5f
    cmp x2, #1
    b.ne 7f
    ldr w2, [x1, #0x14]         // 16550 / mini UART LSR: data ready
    tbz w2, #0, 1f
    b 6f
7:
    cmp x2, #4
    b.hs 9f
    cmp x2, #2                  // byte registers: LSR at 5 or 5 * 4
    mov x3, #5
    mov x4, #0x14
    csel x3, x3, x4, eq
    ldrb w2, [x1, x3]
    tbz w2, #0, 1f
    ldrb w0, [x1]
    b 66f
9:
    // Types 4-7: 32-bit registers.
    cmp x2, #5
    b.lo 91f
    b.eq 92f
    cmp x2, #6
    b.eq 93f
    cmp x2, #7
    b.ne 1f
    ldr w2, [x1, #0x0c]         // Amlogic UART_STATUS: bit 20 RX FIFO empty
    tbnz w2, #20, 1f
    ldr w0, [x1, #4]            // UART_RFIFO
    and w0, w0, #0xff
    b 66f
91:
    ldr w2, [x1, #0x98]         // i.MX USR2: bit 0 RDR
    tbz w2, #0, 1f
    ldr w0, [x1]                // URXD: data in the low 8 bits
    and w0, w0, #0xff
    b 66f
92:
    // LPUART STAT bit 21 RDRF (cleared by reading DATA). An overrun (OR,
    // bit 19) also stops reception until written back; not handled here.
    ldr w2, [x1, #0x14]
    tbz w2, #21, 1f
    ldr w0, [x1, #0x1c]
    and w0, w0, #0xff
    b 66f
93:
    ldr w2, [x1, #0x10]         // Samsung/Apple UTRSTAT: bit 0 receive data ready
    tbz w2, #0, 1f
    ldr w0, [x1, #0x24]         // URXH
    and w0, w0, #0xff
    b 66f
5:
    ldr w2, [x1, #0x18]
    tbnz w2, #4, 1f             // RXFE
6:
    ldr w0, [x1]
    and w0, w0, #0xff
66:
    cmp w0, #0x7f               // terminals send DEL for backspace
    b.ne 3f
    mov w0, #8
3:
    cbz w0, 1f
    ret
1:
    b usb_poll_key              // no UART byte: the USB keyboard (src/usb.S)
2:
    frame
    sub sp, sp, #16
4:
    bl usb_keyq_pop             // the rest of a special key's sequence
    cbnz x0, 7f
    address x0, system_table
    ldr x0, [x0]
    ldr x0, [x0, #48]
    mov x1, sp
    ldr x3, [x0, #8]            // ConIn->ReadKeyStroke
    blr x3
    cbnz x0, 5f
    ldrh w0, [sp, #2]
    cbnz w0, 7f
    // A key without a character: queue the bytes the USB keyboard driver
    // sends for it (cursor and function keys as VT220 sequences, ESC as 1Bh).
    ldrh w1, [sp]               // EFI scan code
    cmp w1, #(fw_scan_usage_end - fw_scan_usage)
    b.hs 4b
    address x2, fw_scan_usage
    ldrb w0, [x2, x1]
    cbz w0, 4b
    bl usb_kbd_press
    b 4b
7:
    add sp, sp, #16
    unframe
5:
    mov x0, #0
    add sp, sp, #16
    unframe

// Blocking. Returns x0 = byte.
plat_read_key:
    frame
1:
    bl plat_poll_key
    cbnz x0, 2f
    bl tick_idle
    yield
    b 1b
2:
    unframe

// Discard type-ahead.
plat_flush_input:
    frame
1:
    bl plat_poll_key
    cbnz x0, 1b
    unframe

plat_clear_screen:
    frame
    address x1, dev_objects     // a CON driver (ANSI.SYS) clears the screen
    ldr x1, [x1, #DEV_DRV_WRITE]
    cbnz x1, 2f
    adrp x1, platform_native
    ldr x1, [x1, :lo12:platform_native]
    cbz x1, 1f
2:
    address x0, plat_cls_sequence
    bl puts
    unframe
1:
    address x0, system_table
    ldr x0, [x0]
    ldr x0, [x0, #64]
    ldr x1, [x0, #48]           // ConOut->ClearScreen
    blr x1
    unframe

// Power off (native) or return status to firmware (caller's job otherwise).
plat_shutdown:
    bl snd_shutdown             // before interrupts, and so the tick, stop
    msr daifset, #2             // no interrupts into the firmware's reset
    address x0, system_table
    ldr x0, [x0]
    ldr x0, [x0, #88]           // RuntimeServices stay callable after exit
    ldr x4, [x0, #104]          // ResetSystem
    mov x0, #2                  // EfiResetShutdown
    mov x1, #0
    mov x2, #0
    mov x3, #0
    blr x4
1:
    wfi
    b 1b

// ---------------------------------------------------------------------------
// Memory: 64 KiB granules from one region reserved before ExitBootServices.
// Firmware mode uses AllocatePool.

// x0 = bytes. Returns x0 = pointer or 0. Always at least 4 KiB aligned:
// native programs use ADRP, so images must keep their link-time page offset.
plat_alloc:
    adrp x1, platform_native
    ldr x1, [x1, :lo12:platform_native]
    cbnz x1, 3f
    frame
    mov x1, #0xfff
    add x0, x0, x1
    lsr x0, x0, #12
    bl plat_alloc_pages
    unframe
3:
    mov x1, #0xffff
    add x0, x0, x1
    lsr x0, x0, #PLAT_GRANULE_SHIFT     // granules needed
    cbz x0, 9f
    // Walk the free runs and pick one by the 58h strategy:
    // 0 first fit, 1 best fit (smallest run that fits), 2 last fit.
    address x1, plat_granule_map
    ldv x6, plat_alloc_strategy
    mov x7, #-1                 // chosen start
    mov x8, #-1                 // chosen run length (best fit)
    mov x4, #0
4:
    cmp x4, #PLAT_GRANULES
    b.hs 6f
    ldrh w5, [x1, x4, lsl #1]
    cbz w5, 41f
    add x4, x4, #1
    b 4b
41:
    mov x2, x4                  // run start
42:
    add x4, x4, #1
    cmp x4, #PLAT_GRANULES
    b.hs 43f
    ldrh w5, [x1, x4, lsl #1]
    cbz w5, 42b
43:
    sub x3, x4, x2              // run length
    cmp x3, x0
    b.lo 4b
    cmp x6, #1
    b.eq 44f
    b.hi 45f
    mov x7, x2                  // first fit: take it
    b 6f
44:
    cmp x3, x8
    b.hs 4b
    mov x8, x3
    mov x7, x2
    b 4b
45:
    sub x7, x4, x0              // last fit: top of the highest run
    b 4b
6:
    cmn x7, #1
    b.eq 9f
    mov x2, x7
    add x3, x2, x0
7:
    // Mark the run: first granule holds the count, the rest hold 0xffff.
    strh w0, [x1, x2, lsl #1]
    add x4, x2, #1
    mov w5, #0xffff
8:
    cmp x4, x3
    b.hs 10f
    strh w5, [x1, x4, lsl #1]
    add x4, x4, #1
    b 8b
10:
    ldv x1, plat_arena
    add x0, x1, x2, lsl #PLAT_GRANULE_SHIFT
    ret
9:
    mov x0, #0
    ret

// x0 = pointer from plat_alloc, x1 = bytes requested. Returns x0 = 0 on success.
plat_free:
    adrp x2, platform_native
    ldr x2, [x2, :lo12:platform_native]
    cbnz x2, 2f
    frame
    mov x2, #0xfff
    add x1, x1, x2
    lsr x1, x1, #12
    address x3, boot_services
    ldr x3, [x3]
    ldr x3, [x3, #48]           // FreePages
    blr x3
    unframe
2:
    ldv x1, plat_arena
    subs x2, x0, x1
    b.lo 9f
    tst x2, #0xffff
    b.ne 9f
    lsr x2, x2, #PLAT_GRANULE_SHIFT
    cmp x2, #PLAT_GRANULES
    b.hs 9f
    address x1, plat_granule_map
    ldrh w3, [x1, x2, lsl #1]
    cbz w3, 9f
    mov w4, #0xffff
    cmp w3, w4
    b.eq 9f
    add x3, x2, x3
3:
    strh wzr, [x1, x2, lsl #1]
    add x2, x2, #1
    cmp x2, x3
    b.lo 3b
    mov x0, #0
    ret
9:
    mov x0, #1
    ret

// x0 = start, x1 = length: make freshly written code visible to fetch.
plat_sync_code:
    mrs x2, ctr_el0
    ubfx x3, x2, #16, #4        // DminLine (log2 words)
    mov x4, #4
    lsl x4, x4, x3
    add x1, x0, x1
    sub x5, x4, #1
    bic x0, x0, x5
1:
    dc cvau, x0
    add x0, x0, x4
    cmp x0, x1
    b.lo 1b
    dsb ish
    ic iallu
    dsb ish
    isb
    ret

// ---------------------------------------------------------------------------
// Leaving firmware.

// Returns x0 = 0 when the runtime now owns the machine.
platform_go_native:
    enter
.ifdef ROM_BUILD
    b plat_rom_native
.endif
    ldv x2, fat_mounted         // the native disk path needs the FAT driver
    cbz x2, plat_fail
    ldv x2, fat_bps
    cmp x2, #512
    b.ne plat_fail
    bl plat_find_acpi
    cbnz x0, plat_fail
    address x0, dbg_msg_uart    // the UART used once firmware is gone
    ldv x1, plat_uart
    bl dbg_mark_hex
    address x0, dbg_msg_uart_type
    ldv x1, plat_uart_type
    bl dbg_mark_hex
    address x0, dbg_msg_ecam
    ldv x1, plat_ecam
    bl dbg_mark_hex
    ldv x2, plat_uart
    cbz x2, plat_fail
    // A Raspberry Pi 3 or 4 that opted in, checked before PCI: the Pi 4's
    // ACPI tables may list its PCIe (USB) root, which holds no boot disk.
    bl plat_pi_check
    cbnz x0, 10f
    mov x2, #1
    stv x2, plat_disk_kind, x3
    b 11f
10:
    cmp x0, #1                  // a Pi in firmware mode: no PCI scan either
    b.ne plat_fail
    ldv x2, plat_ecam
    cbz x2, plat_fail
    b 11f
.ifdef ROM_BUILD
// ROM builds: A: is in memory, so leaving firmware takes only a console
// UART (ACPI SPCR, else the device tree's /chosen stdout-path) and memory,
// on any board. It is opt-in: the ROM disk must hold \NATIVE.ON
// (tools/romdisk.py --native); otherwise the firmware keeps the console.
plat_rom_native:
    address x0, plat_pi_marker  // "A:\NATIVE.ON"
    mov x1, #0
    bl dos_open
    cbnz x1, plat_fail
    bl dos_close
    bl plat_find_acpi           // no ACPI is fine: try the device tree
    ldv x2, plat_uart
    cbnz x2, 10f
    bl plat_find_fdt
    cbz x0, plat_fail
    bl plat_fdt_console
    cbz x0, plat_fail
    stv x0, plat_uart, x2
    stv x1, plat_uart_type, x2
10:
    // Apple silicon or Exynos (S5L UART, e.g. from m1n1/U-Boot's device
    // tree): native mode
    // has no keyboard there (USB sits behind the DART IOMMU) and the UART
    // needs a debug cable, so a machine with a screen keeps the firmware
    // console. Headless boards with this UART (serial only) still go native.
    ldv x2, plat_uart_type
    cmp x2, #6
    b.ne 15f
    bl fbcon_gop_present
    cbnz x0, plat_fail
15:
    address x0, dbg_msg_uart
    ldv x1, plat_uart
    bl dbg_mark_hex
    address x0, dbg_msg_uart_type
    ldv x1, plat_uart_type
    bl dbg_mark_hex
    mov x2, #2                  // no disk driver: A: is the ROM disk
    stv x2, plat_disk_kind, x3
.endif
11:
    // Memory the runtime keeps after firmware is gone.
    mov x0, #(PLAT_ARENA_BYTES >> 12)
    bl plat_alloc_pages
    cbz x0, plat_fail
    stv x0, plat_arena, x2
    ldv x2, plat_disk_kind
    cmp x2, #2                  // ROM disk: no disk driver pages
    b.eq 12f
    mov x0, #1
    bl plat_alloc_pages
    cbz x0, plat_fail
    stv x0, vio_queue, x2
    ldv x2, plat_disk_kind
    cbz x2, 13f
    bl plat_pi_reserve          // SD DMA pages below 1 GiB (src/rpi.S)
    b 14f                       // and no PCI scan on a Pi
13:
    bl plat_find_disk
    cbnz x0, plat_fail
    bl plat_no_firmware_flush   // the firmware's virtio queues are gone
12:
    bl vnet_probe               // virtio-net, if any (src/vnet.S)
    bl snd_probe                // virtio-sound, if any (src/sound.S)
14:
    address x0, dbg_msg_ebs     // the last line through the firmware console
    bl dbg_mark
    bl fbcon_capture            // the GOP framebuffer, if any (src/fbcon.S)
    bl mmu_reserve              // the kernel's own page tables, if possible
    bl usb_reserve              // USB DMA pages, while boot services run
    // ExitBootServices needs the current memory map key; retry once if the
    // map changed between the two calls.
    mov x19, #2
1:
    address x0, plat_map_size
    mov x1, #16384
    str x1, [x0]
    address x1, plat_memory_map
    address x2, plat_map_key
    address x3, plat_desc_size
    address x4, plat_desc_version
    address x5, boot_services
    ldr x5, [x5]
    ldr x5, [x5, #56]           // GetMemoryMap
    blr x5
    cbnz x0, plat_fail
    address x0, image_handle
    ldr x0, [x0]
    ldv x1, plat_map_key
    address x5, boot_services
    ldr x5, [x5]
    ldr x5, [x5, #232]          // ExitBootServices
    blr x5
    cbz x0, 2f
    subs x19, x19, #1
    b.ne 1b
    b plat_fail
2:
    // Firmware is gone. Nothing below may call boot services.
    mov x2, #1
    stv x2, platform_native, x3
    msr daifset, #0xf
    address x0, plat_vectors
    mrs x1, CurrentEL
    cmp x1, #8
    b.eq 3f
    msr vbar_el1, x0
    b 4f
3:
    msr vbar_el2, x0
4:
    isb
    address x0, dbg_msg_native  // first line written to the UART directly
    mrs x1, CurrentEL
    lsr x1, x1, #2
    bl dbg_mark_hex
    bl mmu_init                 // own tables; drops EL2 to EL1
    bl fbcon_start              // after mmu_init: maps the framebuffer
    ldv x2, plat_disk_kind
    cbnz x2, 5f
    // The firmware's virtio driver reset the device on exit; start ours.
    bl vio_init
    mov x19, x0
    address x0, dbg_msg_vio
    mov x1, x19
    bl dbg_mark_hex
    cbnz x19, plat_dead
    bl plat_rtc_probe           // a PL031 RTC: reload the clock from it
    cbnz x0, 6f
    bl clock_init
6:
    bl vnet_init                // failure only means no network
    bl snd_init                 // or no sound
    bl irq_init                 // timer tick and console interrupts
    mov x0, #0
    leave
5:
    cmp x2, #2                  // ROM disk: nothing to restart
    b.ne 51f
    bl vnet_init                // a ROM build on a PCI board may have a NIC
    bl snd_init                 // or a sound device
    mov x0, #0
    leave
51:
    // Raspberry Pi: the SD card on the Pi 3's Arasan controller or the
    // Pi 4's EMMC2, from scratch (src/rpi.S).
    address x0, dbg_msg_sd
    bl dbg_mark
    bl plat_pi_sd_start
    cbz x0, 6f
    bl dbg_sd_failed
    b plat_dead
6:
    address x0, dbg_msg_sd_ok
    ldv x1, sd_block_addressing
    bl dbg_mark_hex
    bl plat_pi_partition
    mov x19, x0
    address x0, dbg_msg_part
    ldv x1, sd_part_lba
    cbz x19, 7f
    address x0, dbg_msg_part_err
7:
    bl dbg_mark_hex
    cbnz x19, plat_dead
    mov x0, #0
    leave
plat_fail:
    address x0, dbg_msg_fw_mode
    bl dbg_mark
    // The firmware has no use for a sound card, so on QEMU virt (the live
    // CD, say) it is ours in this mode too.
    ldv x0, plat_qemu_virt
    cbz x0, 1f
    ldv x0, snd_mem
    cbnz x0, 1f
    bl snd_probe
    bl snd_init
1:
    mov x0, #1
    leave

// QEMU virt (ACPI OEM "BOCHS ", PCI present): the PL031 RTC sits at
// 09010000h (ACPI does not describe it). Its PrimeCell ID registers are
// checked before use. Sets plat_rtc; returns x0 = 0 when found.
.equ PLAT_VIRT_PL031, 0x09010000
plat_rtc_probe:
    ldv x0, plat_qemu_virt
    cbz x0, 9f
    ldv x0, plat_ecam
    cbz x0, 9f
    movz x0, #(PLAT_VIRT_PL031 & 0xffff)
    movk x0, #(PLAT_VIRT_PL031 >> 16), lsl #16
    address x1, plat_pl031_id
    mov x2, #0
1:
    add x3, x0, #0xfe0
    ldr w4, [x3, x2, lsl #2]
    and w4, w4, #0xff
    ldrb w5, [x1, x2]
    cmp x2, #2                  // PeriphID2: revision in bits 7:4
    b.ne 2f
    and w4, w4, #0x0f
2:
    cmp w4, w5
    b.ne 9f
    add x2, x2, #1
    cmp x2, #8
    b.lo 1b
    stv x0, plat_rtc, x1
    mov x0, #0
    ret
9:
    mov x0, #1
    ret
plat_dead:
    address x0, plat_disk_lost
    bl puts
    b plat_shutdown

// plat_find_disk resets virtio disks that the firmware still drives. Newer
// EDK2 (edk2-stable202608, in Homebrew's QEMU 11.2) flushes mounted FAT
// volumes in ExitBootServices, and its virtio driver then waits forever on
// its old queue. It skips the flush for media without a write cache, so
// clear WriteCaching on every whole disk. ARM DOS has written nothing yet.
plat_no_firmware_flush:
    enter
    sub sp, sp, #32
    address x19, boot_services
    ldr x19, [x19]
    mov x0, #2                  // ByProtocol
    address x1, block_io_guid
    mov x2, #0
    mov x3, sp                  // count
    add x4, sp, #8              // handles
    ldr x5, [x19, #312]         // LocateHandleBuffer
    blr x5
    cbnz x0, 3f
    ldp x20, x21, [sp]
    mov x22, #0
1:
    cmp x22, x20
    b.hs 2f
    ldr x0, [x21, x22, lsl #3]
    add x22, x22, #1
    address x1, block_io_guid
    add x2, sp, #16
    ldr x3, [x19, #152]         // HandleProtocol
    blr x3
    cbnz x0, 1b
    ldr x9, [sp, #16]
    ldr x9, [x9, #8]            // EFI_BLOCK_IO_MEDIA
    ldrb w10, [x9, #6]          // LogicalPartition: flushes its whole disk
    cbnz w10, 1b
    strb wzr, [x9, #8]          // WriteCaching
    b 1b
2:
    mov x0, x21
    ldr x3, [x19, #72]          // FreePool
    blr x3
3:
    add sp, sp, #32
    leave

// x0 = page count. Returns x0 = address or 0 (EfiLoaderData pages).
plat_alloc_pages:
    frame
    sub sp, sp, #16
    mov x2, x0
    mov x0, #0                  // AllocateAnyPages
    mov x1, #2                  // EfiLoaderData
    mov x3, sp
    address x4, boot_services
    ldr x4, [x4]
    ldr x4, [x4, #40]           // AllocatePages
    blr x4
    mov x1, x0
    ldr x0, [sp]
    add sp, sp, #16
    cbz x1, 1f
    mov x0, #0
1:
    unframe

// x0 = address. Returns x0 = little-endian u64 from unaligned memory.
plat_ld64:
    mov x2, #0
    mov x3, #0
1:
    ldrb w4, [x0, x3]
    lsl x5, x3, #3
    lsl x4, x4, x5
    orr x2, x2, x4
    add x3, x3, #1
    cmp x3, #8
    b.lo 1b
    mov x0, x2
    ret

// Returns x0 = the flattened device tree from the UEFI configuration table,
// or 0.
plat_find_fdt:
    enter
    address x19, system_table
    ldr x19, [x19]
    ldr x20, [x19, #104]        // NumberOfTableEntries
    ldr x21, [x19, #112]        // ConfigurationTable
1:
    cbz x20, 2f
    mov x0, x21
    address x1, fdt_guid
    bl fat_guid_eq
    cbnz x0, 3f
    add x21, x21, #24
    sub x20, x20, #1
    b 1b
2:
    mov x0, #0
    leave
3:
    ldr x0, [x21, #16]
    leave

// Find SPCR (console UART) and MCFG (PCI ECAM) through the ACPI 2.0 tables.
plat_find_acpi:
    enter
    address x19, system_table
    ldr x19, [x19]
    ldr x20, [x19, #104]        // NumberOfTableEntries
    ldr x21, [x19, #112]        // ConfigurationTable
1:
    cbz x20, plat_acpi_fail
    mov x0, x21
    address x1, acpi20_guid
    bl fat_guid_eq
    cbnz x0, 2f
    add x21, x21, #24
    sub x20, x20, #1
    b 1b
2:
    ldr x22, [x21, #16]         // RSDP
    ldr x2, [x22]
    address x3, rsdp_signature
    ldr x3, [x3]
    cmp x2, x3
    b.ne plat_acpi_fail
    ldrb w2, [x22, #15]
    cmp w2, #2
    b.lo plat_acpi_fail
    // QEMU's ACPI tables carry OEM ID "BOCHS ": the PL031 RTC probe in
    // plat_rtc_probe touches its fixed virt address only on QEMU.
    add x0, x22, #9
    address x1, plat_qemu_oem
    mov x2, #0
21:
    ldrb w3, [x0, x2]
    ldrb w4, [x1, x2]
    cmp w3, w4
    b.ne 22f
    add x2, x2, #1
    cmp x2, #6
    b.lo 21b
    mov x2, #1
    stv x2, plat_qemu_virt, x3
22:
    add x0, x22, #24
    bl plat_ld64
    mov x23, x0                 // XSDT
    ldr w24, [x23, #4]          // length
    mov x25, #36
3:
    add x2, x25, #8
    cmp x2, x24
    b.hi 8f
    add x0, x23, x25
    bl plat_ld64
    mov x26, x0
    bl irq_acpi_table           // MADT and SPCR interrupts (src/irq.S)
    ldr w2, [x26]
    mov w3, #0x5053             // "SPCR"
    movk w3, #0x5243, lsl #16
    cmp w2, w3
    b.ne 4f
    ldrb w2, [x26, #40]         // address space: system memory
    cbnz w2, 6f
    ldrb w2, [x26, #36]         // interface: PL011 (3), SBSA generic (0xe)
    cmp w2, #3                  // or the BCM2835 mini UART (10h, Pi 3)
    b.eq 31f
    cmp w2, #0x0e
    b.eq 31f
    cmp w2, #0x0d               // ARM SBSA, 32-bit accesses only: as the PL011 path
    b.eq 31f
    cbz w2, 33f                 // 16550 (0) or 16550 with a GAS (12h)
    cmp w2, #0x12
    b.eq 33f
    cmp w2, #0x10
    b.ne 6f
    add x0, x26, #44
    bl plat_ld64
    tst x0, #0xff               // the AUX block: its UART is at +40h
    b.ne 32f
    add x0, x0, #0x40
32:
    stv x0, plat_uart, x2
    mov x2, #1
    stv x2, plat_uart_type, x3
    b 6f
31:
    add x0, x26, #44
    bl plat_ld64
    stv x0, plat_uart, x2
    b 6f
33:
    // 16550: the GAS access size gives the register layout, as Linux reads
    // it: 3 (dword) 32-bit registers 4 apart (type 1); 1 (byte) or 0
    // (legacy, unspecified) byte registers 1 apart (type 2). Anything else
    // (word, qword) is refused.
    ldrb w3, [x26, #43]
    mov x4, #1
    cmp w3, #3
    b.eq 34f
    mov x4, #2
    cmp w3, #1
    b.ls 34f
    b 6f
34:
    mov x27, x4
    add x0, x26, #44
    bl plat_ld64
    stv x0, plat_uart, x2
    stv x27, plat_uart_type, x3
    b 6f
4:
    mov w3, #0x434d             // "MCFG"
    movk w3, #0x4746, lsl #16
    cmp w2, w3
    b.ne 6f
    ldr w2, [x26, #4]
    cmp w2, #60
    b.lo 6f
    add x0, x26, #44
    bl plat_ld64
    stv x0, plat_ecam, x2
    ldrb w2, [x26, #54]         // start bus
    stv x2, plat_bus_start, x3
    ldrb w2, [x26, #55]         // end bus
    stv x2, plat_bus_end, x3
6:
    add x25, x25, #8
    b 3b
8:
    mov x0, #0
    leave
plat_acpi_fail:
    mov x0, #1
    leave

// ---------------------------------------------------------------------------
// Raspberry Pi 3 and 4 (src/rpi.S): no PCI disk, the console UART in the peripheral
// window (3F000000h, FE000000h), the SD card on the Arasan or EMMC2 SDHCI.
// Native mode there has not been validated on a physical board yet, so it
// is used only when the boot volume has \NATIVE.ON; otherwise the Pi stays
// in firmware mode.

// Returns x0 = 0 to run the Pi natively, 1 when this is not a Pi, 2 for a
// Pi that stays in firmware mode.
plat_pi_check:
    frame
    bl plat_pi_model            // src/rpi.S: 3, 4 or not a Pi
    cbz x0, 1f
    str x0, [sp, #-16]!
    address x0, plat_pi_marker
    mov x1, #0
    bl dos_open
    cbnz x1, 3f
    bl dos_close
    ldr x0, [sp], #16
    cmp x0, #4
    b.ne 4f
    bl plat_pi4_probe           // only now touch the Pi 4's EMMC2
    cbnz x0, 5f
4:
    address x0, dbg_msg_pi_native
    bl dbg_mark
    mov x0, #0
    unframe
3:
    add sp, sp, #16
2:
    address x0, dbg_msg_pi_fw
    b 6f
5:
    address x0, dbg_msg_pi4_probe  // NATIVE.ON is there, EMMC2 is not
6:
    bl dbg_mark
    mov x0, #2
    unframe
1:
    mov x0, #1
    unframe

// Finds the boot volume on the card: sector 0 itself, or the MBR partition
// whose first sector is the boot sector the FAT driver mounted. Returns
// x0 = 0 with sd_part_lba set.
plat_pi_partition:
    enter
    ldv x19, vio_queue          // a page for the probe buffer
    add x19, x19, #2048
    stv x19, vio_buffer, x2
    address x9, sd_part_lba
    str xzr, [x9]
    mov x0, #0
    mov x1, #1
    mov x2, x19
    mov x3, #0
    bl sd_rw
    cbnz x0, 9f
    bl vio_compare_boot
    cbz x0, 8f
    add x20, x19, #512          // keep the MBR
    mov x2, #0
1:
    ldr x3, [x19, x2]
    str x3, [x20, x2]
    add x2, x2, #8
    cmp x2, #512
    b.lo 1b
    mov x21, #0
2:
    mov x2, #16
    mul x2, x21, x2
    add x2, x2, #0x1c6
    add x0, x20, x2
    bl plat_ld32
    mov x22, x0
    cbz x22, 3f
    address x9, sd_part_lba
    str xzr, [x9]
    mov x0, x22
    mov x1, #1
    mov x2, x19
    mov x3, #0
    bl sd_rw
    cbnz x0, 3f
    bl vio_compare_boot
    cbnz x0, 3f
    address x9, sd_part_lba
    str x22, [x9]
    b 8f
3:
    add x21, x21, #1
    cmp x21, #4
    b.lo 2b
9:
    mov x0, #1
    leave
8:
    mov x0, #0
    leave

// x0 = address: little-endian u32 at any alignment.
plat_ld32:
    ldrb w1, [x0]
    ldrb w2, [x0, #1]
    orr w1, w1, w2, lsl #8
    ldrb w2, [x0, #2]
    orr w1, w1, w2, lsl #16
    ldrb w2, [x0, #3]
    orr w0, w1, w2, lsl #24
    ret

// x0 = partition-relative LBA, x1 = count, x2 = buffer, x3 = 0 read /
// 1 write: the native disk, virtio-blk or the Pi's SD card.
plat_disk_rw:
    adrp x9, plat_disk_kind
    ldr x9, [x9, :lo12:plat_disk_kind]
    cbz x9, vio_rw
    b sd_rw

// ---------------------------------------------------------------------------
// PCI and virtio-blk (virtio 1.0 "modern" transport).

// x0 = bus, x1 = device, x2 = function. Returns x0 = ECAM config address.
plat_pci_cfg:
    ldv x3, plat_ecam
    ldv x4, plat_bus_start
    sub x0, x0, x4
    lsl x0, x0, #20
    orr x0, x0, x1, lsl #15
    orr x0, x0, x2, lsl #12
    add x0, x0, x3
    ret

// Scan PCI for virtio-blk devices; keep the one whose MBR partition (or
// unpartitioned sector 0) holds the boot sector the FAT driver mounted.
plat_find_disk:
    enter
    ldv x19, plat_bus_start
1:
    ldv x2, plat_bus_end
    cmp x19, x2
    b.hi 9f
    mov x20, #0
2:
    cmp x20, #32
    b.hs 8f
    mov x21, #0
3:
    cmp x21, #8
    b.hs 7f
    mov x0, x19
    mov x1, x20
    mov x2, x21
    bl plat_pci_cfg
    mov x22, x0
    ldr w2, [x22]
    mov w3, #0xffff
    and w4, w2, w3
    cmp w4, w3
    b.eq 6f
    mov w3, #0x1af4
    cmp w4, w3
    b.ne 5f
    lsr w4, w2, #16
    mov w3, #0x1001
    cmp w4, w3
    b.eq 4f
    mov w3, #0x1042
    cmp w4, w3
    b.ne 5f
4:
    mov x0, x22
    bl vio_probe
    cbnz x0, 5f
    stv x22, vio_pci, x2
    mov x0, #0
    leave
5:
    cbnz x21, 6f
    ldrb w2, [x22, #14]         // header type: probe functions 1-7 only
    tbz w2, #7, 7f              // for multi-function devices
6:
    add x21, x21, #1
    b 3b
7:
    add x20, x20, #1
    b 2b
8:
    add x19, x19, #1
    b 1b
9:
    mov x0, #1
    leave

// x0 = PCI config address of a virtio device. Parses its capabilities,
// starts it, and checks whether it holds the boot volume. Returns x0 = 0
// when it does (and leaves it configured).
vio_probe:
    enter
    mov x19, x0
    ldrh w2, [x19, #4]
    orr w2, w2, #6              // memory space + bus master
    strh w2, [x19, #4]
    ldrh w2, [x19, #6]
    tbz w2, #4, vio_probe_fail  // no capability list
    ldrb w20, [x19, #0x34]
    stv xzr, vio_common, x2
    stv xzr, vio_notify, x2
    mov x24, #48                // loop guard
1:
    and x20, x20, #0xfc
    cbz x20, 4f
    subs x24, x24, #1
    b.eq 4f
    add x21, x19, x20
    ldrb w2, [x21]
    cmp w2, #0x09               // vendor-specific: virtio_pci_cap
    b.ne 3f
    ldrb w22, [x21, #3]         // cfg_type
    ldrb w0, [x21, #4]          // BAR
    bl vio_bar
    cbz x0, 3f
    ldr w2, [x21, #8]
    add x0, x0, x2
    cmp x22, #1
    b.ne 2f
    stv x0, vio_common, x2
    b 3f
2:
    cmp x22, #2
    b.ne 3f
    stv x0, vio_notify, x2
    ldr w2, [x21, #16]
    stv x2, vio_notify_mul, x3
3:
    ldrb w20, [x21, #1]
    b 1b
4:
    ldv x2, vio_common
    cbz x2, vio_probe_fail
    ldv x2, vio_notify
    cbz x2, vio_probe_fail
    stv xzr, vio_part_lba, x2
    bl vio_init
    cbnz x0, vio_probe_fail
    // Match the mounted boot sector, first unpartitioned, then via the MBR.
    mov x0, #0
    bl vio_read_probe
    cbnz x0, vio_probe_fail
    bl vio_compare_boot
    cbz x0, vio_probe_ok
    ldv x23, vio_buffer
    ldrb w2, [x23, #510]
    cmp w2, #0x55
    b.ne vio_probe_fail
    ldrb w2, [x23, #511]
    cmp w2, #0xaa
    b.ne vio_probe_fail
    mov x24, #0
5:
    cmp x24, #4
    b.hs vio_probe_fail
    mov x2, #16
    mov x3, #446
    madd x2, x24, x2, x3
    ldv x23, vio_buffer
    add x2, x23, x2
    ldrb w3, [x2, #4]           // partition type
    cbz w3, 6f
    ldrb w4, [x2, #8]
    ldrb w5, [x2, #9]
    orr w4, w4, w5, lsl #8
    ldrb w5, [x2, #10]
    orr w4, w4, w5, lsl #16
    ldrb w5, [x2, #11]
    orr w25, w4, w5, lsl #24    // start LBA
    mov x0, x25
    bl vio_read_probe
    cbnz x0, 6f
    bl vio_compare_boot
    cbnz x0, 6f
    stv x25, vio_part_lba, x2
    b vio_probe_ok
6:
    ldv x0, vio_part_lba        // vio_read_probe reads absolute sectors
    add x24, x24, #1
    mov x0, #0
    bl vio_read_probe           // reload the MBR for the next entry
    cbnz x0, vio_probe_fail
    b 5b
vio_probe_ok:
    mov x0, #0
    leave
vio_probe_fail:
    mov x0, #1
    leave

// w0 = BAR number. Returns x0 = BAR base address (memory BARs), or 0.
vio_bar:
    cmp w0, #5
    b.hi 2f
    add x1, x19, #0x10
    ldr w2, [x1, x0, lsl #2]
    tbnz w2, #0, 2f             // I/O BAR
    and x3, x2, #0xfffffff0
    and w4, w2, #6
    cmp w4, #4
    b.ne 1f
    add x0, x0, #1
    ldr w4, [x1, x0, lsl #2]
    orr x3, x3, x4, lsl #32
1:
    mov x0, x3
    ret
2:
    mov x0, #0
    ret

// x0 = absolute LBA: read one sector into vio_buffer.
vio_read_probe:
    frame
    ldv x2, vio_part_lba
    sub x0, x0, x2              // vio_rw adds the partition offset
    mov x1, #1
    ldv x2, vio_buffer
    mov x3, #0
    bl vio_rw
    unframe

// Compare vio_buffer with the boot sector the FAT driver mounted.
vio_compare_boot:
    ldv x0, vio_buffer
    address x1, fat_boot_copy
    mov x2, #0
1:
    ldrb w3, [x0, x2]
    ldrb w4, [x1, x2]
    cmp w3, w4
    b.ne 2f
    add x2, x2, #1
    cmp x2, #96
    b.lo 1b
    mov x0, #0
    ret
2:
    mov x0, #1
    ret

// Reset and start the device with one 8-entry request queue.
vio_init:
    enter
    ldv x19, vio_common
    ldv x20, vio_queue
    dsb sy
    strb wzr, [x19, #20]        // device_status = reset
1:
    ldrb w2, [x19, #20]
    cbnz w2, 1b
    mov w2, #3                  // ACKNOWLEDGE | DRIVER
    strb w2, [x19, #20]
    mov w2, #1
    str w2, [x19, #0]           // device_feature_select = 1
    ldr w3, [x19, #4]
    tbz w3, #0, vio_init_fail   // VIRTIO_F_VERSION_1 required
    str wzr, [x19, #8]
    str wzr, [x19, #12]
    str w2, [x19, #8]
    str w2, [x19, #12]          // accept VERSION_1 only
    mov w2, #11                 // | FEATURES_OK
    strb w2, [x19, #20]
    ldrb w2, [x19, #20]
    tbz w2, #3, vio_init_fail
    strh wzr, [x19, #22]        // queue_select = 0
    ldrh w2, [x19, #24]
    cmp w2, #VQ_SIZE
    b.lo vio_init_fail
    mov w2, #VQ_SIZE
    strh w2, [x19, #24]
    // Queue page: descriptors @0, avail @256, used @512, header @1024,
    // status @1040, bounce/probe buffer @2048.
    mov x0, x20
    mov x1, #2048
    bl fat_zero_bytes
    str x20, [x19, #32]
    add x2, x20, #256
    str x2, [x19, #40]
    add x2, x20, #512
    str x2, [x19, #48]
    add x2, x20, #2048
    stv x2, vio_buffer, x3
    ldrh w2, [x19, #30]         // queue_notify_off
    ldv x3, vio_notify_mul
    mul x2, x2, x3
    ldv x3, vio_notify
    add x2, x2, x3
    stv x2, vio_notify_addr, x3
    mov w2, #1
    strh w2, [x19, #28]         // queue_enable
    stv xzr, vio_used_seen, x2
    mov w2, #15                 // | DRIVER_OK
    strb w2, [x19, #20]
    dsb sy
    mov x0, #0
    leave
vio_init_fail:
    mov w2, #0x80               // FAILED
    strb w2, [x19, #20]
    mov x0, #1
    leave

// x0 = partition-relative LBA, x1 = sector count, x2 = buffer, x3 = 0 read
// / 1 write. Returns x0 = 0 or an EFI device error.
vio_rw:
    ldv x9, vio_part_lba
    add x0, x0, x9
    ldv x9, vio_queue
    // Request header.
    str w3, [x9, #1024]         // type: 0 in, 1 out
    str wzr, [x9, #1028]
    str x0, [x9, #1032]
    mov w4, #0xff
    strb w4, [x9, #1040]
    // Descriptor 0: header (device reads).
    add x4, x9, #1024
    str x4, [x9, #0]
    mov w4, #16
    str w4, [x9, #8]
    mov w4, #1                  // NEXT
    strh w4, [x9, #12]
    mov w4, #1
    strh w4, [x9, #14]
    // Descriptor 1: data.
    str x2, [x9, #16]
    lsl x4, x1, #9
    str w4, [x9, #24]
    mov w4, #3                  // NEXT | WRITE (device writes for reads)
    cbz x3, 1f
    mov w4, #1
1:
    strh w4, [x9, #28]
    mov w4, #2
    strh w4, [x9, #30]
    // Descriptor 2: status (device writes).
    add x4, x9, #1040
    str x4, [x9, #32]
    mov w4, #1
    str w4, [x9, #40]
    mov w4, #2
    strh w4, [x9, #44]
    strh wzr, [x9, #46]
    // Publish head 0 in the available ring.
    add x5, x9, #256
    ldrh w6, [x5, #2]           // avail.idx
    and w7, w6, #(VQ_SIZE - 1)
    add x8, x5, #4
    strh wzr, [x8, x7, lsl #1]
    dmb sy
    add w6, w6, #1
    strh w6, [x5, #2]
    dsb sy
    ldv x5, vio_notify_addr
    strh wzr, [x5]              // notify queue 0
    ldv x6, vio_used_seen
    add x5, x9, #512
    mov x7, #0x4000000          // bounded wait
2:
    ldrh w8, [x5, #2]           // used.idx
    cmp w8, w6, uxth
    b.ne 3f
    subs x7, x7, #1
    b.eq 4f
    yield
    b 2b
3:
    dmb sy
    add x6, x6, #1
    and x6, x6, #0xffff
    stv x6, vio_used_seen, x8
    ldrb w4, [x9, #1040]
    cbnz w4, 4f
    mov x0, #0
    ret
4:
    efierr x0, 7
    ret

// ---------------------------------------------------------------------------
// Exceptions. A fault in a native program terminates that program; a fault
// in the kernel itself is reported and halts.

.equ PLAT_VECTOR_FRAME, 256         // el0_sync (src/el0.S) undoes this
.balign 2048
plat_vectors:
.irp n, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
.balign 128
    sub sp, sp, #PLAT_VECTOR_FRAME // x0-x30, dumped by dbg_exception
    stp x0, x1, [sp]
    mov x0, #\n
    b plat_exception
.endr

plat_exception:
    cmp x0, #5                  // IRQ (current EL, SP_ELx): src/irq.S
    b.eq irq_entry
    cmp x0, #9                  // IRQ from a lower EL
    b.eq irq_entry
    cmp x0, #8                  // synchronous from EL0: SVC or fault
    b.eq el0_sync
plat_exception_fault:
    stp x2, x3, [sp, #16]
    stp x4, x5, [sp, #32]
    stp x6, x7, [sp, #48]
    stp x8, x9, [sp, #64]
    stp x10, x11, [sp, #80]
    stp x12, x13, [sp, #96]
    stp x14, x15, [sp, #112]
    stp x16, x17, [sp, #128]
    stp x18, x19, [sp, #144]
    stp x20, x21, [sp, #160]
    stp x22, x23, [sp, #176]
    stp x24, x25, [sp, #192]
    stp x26, x27, [sp, #208]
    stp x28, x29, [sp, #224]
    str x30, [sp, #240]
    mov x19, x0
    // Report on the UART only: if drawing on the screen faulted, mirroring
    // the report there would fault again and nest until the stack is gone.
    address x2, fbcon_state
    str xzr, [x2]               // FS_ACTIVE
    mrs x20, esr_el1
    mrs x21, elr_el1
    mrs x22, far_el1
    mrs x2, CurrentEL
    cmp x2, #8
    b.ne 1f
    mrs x20, esr_el2
    mrs x21, elr_el2
    mrs x22, far_el2
1:
    bl dbg_exception            // registers straight to the UART, if on
    address x0, newline
    bl puts
    mov x0, x20
    mov x1, x22
    bl plat_fault_text          // DOS-style description first
    bl puts
    address x0, plat_exc_message
    bl puts
    mov x0, x20
    bl plat_print_hex
    address x0, plat_exc_pc
    bl puts
    mov x0, x21
    bl plat_print_hex
    address x0, plat_exc_far
    bl puts
    mov x0, x22
    bl plat_print_hex
    address x0, plat_exc_base   // lets PC be matched against kernel.elf
    bl puts
    address x0, __text_start
    sub x0, x0, #0x1000         // kernel.elf links at 0x1000
    bl plat_print_hex
    address x0, newline
    bl puts
    address x2, process_frames
    ldr x2, [x2]
    cbz x2, 2f
    address x0, plat_exc_process
    bl puts
    b proc_abort                // never returns here
2:
    address x0, plat_exc_halt
    bl puts
3:
    wfi
    b 3b

// x0 = ESR, x1 = FAR. Returns x0 = a one-line description of the fault.
plat_fault_text:
    ubfx x2, x0, #26, #6        // exception class
    and x3, x0, #0x3f           // fault status code (aborts)
    cmp x2, #0x24
    b.eq 1f
    cmp x2, #0x25
    b.eq 1f
    cmp x2, #0x20
    b.eq 5f
    cmp x2, #0x21
    b.eq 5f
    address x4, plat_fault_align
    cmp x2, #0x22               // PC alignment
    b.eq 9f
    cmp x2, #0x26               // SP alignment
    b.eq 9f
    address x4, plat_fault_undef
    cbz x2, 9f
    address x4, plat_fault_priv
    cmp x2, #0x18               // MSR/MRS/system instruction trapped
    b.eq 9f
    cmp x2, #0x01               // WFI/WFE trapped
    b.eq 9f
    address x4, plat_fault_brk
    cmp x2, #0x3c
    b.eq 9f
    address x4, plat_fault_other
    b 9f
1:
    // Data abort.
    lsr x5, x3, #2
    address x4, plat_fault_null
    cmp x5, #1                  // translation fault, any level
    b.ne 2f
    cmp x1, #MMU_NULL_GUARD
    b.lo 9f
    address x4, plat_fault_unmapped
    b 9f
2:
    cmp x5, #3                  // permission fault
    b.ne 3f
    address x4, plat_fault_write
    tbnz x0, #6, 9f             // WnR
    address x4, plat_fault_read
    b 9f
3:
    address x4, plat_fault_align
    cmp x3, #0x21
    b.eq 9f
    address x4, plat_fault_memory
    b 9f
5:
    // Instruction abort.
    lsr x5, x3, #2
    address x4, plat_fault_nx
    cmp x5, #3
    b.eq 9f
    address x4, plat_fault_jump_null
    cmp x5, #1
    b.ne 6f
    cmp x1, #MMU_NULL_GUARD
    b.lo 9f
    address x4, plat_fault_jump
    b 9f
6:
    address x4, plat_fault_memory
9:
    mov x0, x4
    ret

// x0 = value: print as 16 hex digits.
plat_print_hex:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    mov x20, #60
1:
    lsr x0, x19, x20
    and x0, x0, #15
    cmp x0, #10
    add x1, x0, #'0'
    add x2, x0, #('a' - 10)
    csel x0, x1, x2, lo
    bl plat_putc
    subs x20, x20, #4
    b.pl 1b
    ldp x19, x20, [sp], #16
    unframe

// ---------------------------------------------------------------------------
// Device tree (ROM builds on boards without ACPI, e.g. under U-Boot's UEFI):
// the console UART named by /chosen stdout-path. Parsing needs no firmware
// services, so tools/unit.py checks it against trees built by dtc.

.equ FDT_LEVELS, 8

// x0 = flattened device tree. Returns x0 = console UART base address (0
// when none is usable) and x1 = plat_uart_type: 0 PL011, 1 16550 with
// 32-bit registers 4 bytes apart (as the BCM2835 mini UART), 2 16550 with
// byte registers 1 byte apart, 3 16550 with byte registers 4 bytes apart,
// 4 i.MX UART, 5 NXP LPUART (32-bit), 6 Samsung/Apple S5L, 7 Amlogic Meson.
.global plat_fdt_console
plat_fdt_console:
    enter
    mov x19, x0
    ldr w2, [x19]
    rev w2, w2
    mov w3, #0xfeed
    movk w3, #0xd00d, lsl #16
    cmp w2, w3
    b.ne 90f
    ldr w20, [x19, #4]          // totalsize
    rev w20, w20
    add x2, x19, x20
    stv x2, fdt_end, x3
    ldr w2, [x19, #8]           // off_dt_struct
    rev w2, w2
    cmp x2, x20
    b.hs 90f
    add x2, x19, x2
    stv x2, fdt_struct, x3
    ldr w2, [x19, #12]          // off_dt_strings
    rev w2, w2
    ldr w3, [x19, #32]          // size_dt_strings
    rev w3, w3
    add x4, x2, x3
    cmp x4, x20
    b.hi 90f
    stv x3, fdt_strings_size, x4
    add x2, x19, x2
    stv x2, fdt_strings, x3
    // stdout-path: "/path[:options]", or an alias name from /aliases.
    address x0, fdt_chosen_path
    mov x1, #7
    bl fdt_find_node
    cbz x0, 90f
    mov x20, x0
    address x1, fdt_stdout_name
    mov x2, #11
    bl fdt_get_prop
    cbnz x0, 1f
    mov x0, x20
    address x1, fdt_linux_stdout_name
    mov x2, #17
    bl fdt_get_prop
    cbz x0, 90f
1:
    bl fdt_path_length
    mov x21, x0
    mov x22, x1
    cbz x22, 90f
    ldrb w2, [x21]
    cmp w2, #'/'
    b.eq 2f
    address x0, fdt_aliases_path
    mov x1, #8
    bl fdt_find_node
    cbz x0, 90f
    mov x1, x21
    mov x2, x22
    bl fdt_get_prop
    cbz x0, 90f
    bl fdt_path_length
    mov x21, x0
    mov x22, x1
    cbz x22, 90f
    ldrb w2, [x21]
    cmp w2, #'/'
    b.ne 90f
2:
    mov x0, x21
    mov x1, x22
    bl fdt_find_node
    cbz x0, 90f
    mov x20, x0                 // the UART node's properties
    ldv x23, fdt_matched
    subs x23, x23, #1           // its level (the root is 0)
    b.eq 90f
    address x1, fdt_status_name // status: absent, "okay" or "ok"
    mov x2, #6
    bl fdt_get_prop
    cbz x0, 21f
    mov x21, x0
    address x1, fdt_okay
    bl fat_strcmp
    cbz x0, 21f
    mov x0, x21
    address x1, fdt_ok
    bl fat_strcmp
    cbnz x0, 90f
21:
    // compatible: the first string of the list that names a known UART.
    mov x0, x20
    address x1, fdt_compatible_name
    mov x2, #10
    bl fdt_get_prop
    cbz x0, 90f
    mov x24, x0
    add x25, x0, x1             // end of the list
3:
    cmp x24, x25
    b.hs 90f
    address x27, fdt_uart_table
31:
    ldrb w26, [x27]             // kind: 1 PL011, 2 16550 family, 3 mini UART
    cbz w26, 34f
    mov x0, x24
    add x1, x27, #1
    bl fat_strcmp
    cbz x0, 4f
    add x27, x27, #1
32:
    ldrb w2, [x27], #1
    cbnz w2, 32b
    b 31b
34:
    ldrb w2, [x24], #1          // the next string of the list
    cbnz w2, 34b
    b 3b
4:
    mov x2, #0                  // PL011
    cmp x26, #1
    b.eq 5f
    mov x2, #1                  // mini UART: 32-bit registers 4 bytes apart
    cmp x26, #3
    b.eq 5f
    mov x2, x26                 // kinds 4-7 are the UART types themselves
    cmp x26, #4
    b.hs 5f
    // 16550: reg-shift (default 0) and reg-io-width (default 1).
    mov x0, x20
    address x1, fdt_shift_name
    mov x2, #9
    mov x3, #0
    bl fdt_get_u32
    mov x26, x0
    mov x0, x20
    address x1, fdt_width_name
    mov x2, #12
    mov x3, #1
    bl fdt_get_u32
    mov x2, #2
    cbnz x26, 41f
    cmp x0, #1                  // shift 0: byte registers only
    b.eq 5f
    b 90f
41:
    cmp x26, #2
    b.ne 90f
    mov x2, #1
    cmp x0, #4
    b.eq 5f
    mov x2, #3
    cmp x0, #1
    b.ne 90f
5:
    stv x2, fdt_uart_type, x3
    // reg, in the parent's #address-cells, then up through each ranges.
    mov x0, x20
    address x1, fdt_reg_name
    mov x2, #3
    bl fdt_get_prop
    cbz x0, 90f
    sub x22, x23, #1            // the bus whose children use this address
    address x2, fdt_acells
    ldr x3, [x2, x22, lsl #3]
    cbz x3, 90f
    cmp x3, #2                  // 3-cell (PCI) addresses: not handled
    b.hi 90f
    cmp x1, x3, lsl #2
    b.lo 90f
    mov x1, x3
    bl fdt_cells
    mov x21, x0
6:
    cbz x22, 8f                 // the root: a CPU physical address
    address x2, fdt_rlen
    ldr x25, [x2, x22, lsl #3]
    cmn x25, #1
    b.eq 90f                    // no ranges: not memory-mapped
    cbz x25, 7f                 // empty ranges: the same addresses
    address x2, fdt_rptr
    ldr x24, [x2, x22, lsl #3]
    add x25, x24, x25           // end of the table
    ldv x2, fdt_end
    cmp x25, x2
    b.hi 90f
    address x2, fdt_acells
    ldr x26, [x2, x22, lsl #3]  // child address cells
    sub x3, x22, #1
    ldr x27, [x2, x3, lsl #3]   // parent address cells
    address x2, fdt_scells
    ldr x28, [x2, x22, lsl #3]  // size cells
    cmp x26, #2                 // at most 64-bit addresses and sizes:
    b.hi 90f                    // a 3-cell PCI range could match wrongly
    cmp x27, #2
    b.hi 90f
    cmp x28, #2
    b.hi 90f
61:
    add x2, x26, x27
    add x2, x2, x28
    cbz x2, 90f
    add x2, x24, x2, lsl #2
    cmp x2, x25
    b.hi 90f                    // the address is in no range
    mov x0, x24
    mov x1, x26
    bl fdt_cells
    mov x9, x0                  // child base
    mov x0, x1
    mov x1, x27
    bl fdt_cells
    mov x10, x0                 // parent base
    mov x0, x1
    mov x1, x28
    bl fdt_cells                // x0 = size
    mov x24, x1
    cmp x21, x9
    b.lo 61b
    sub x3, x21, x9
    cmp x3, x0
    b.hs 61b
    add x21, x10, x3
7:
    sub x22, x22, #1
    b 6b
8:
    cbz x21, 90f
    mov x0, x21
    ldv x1, fdt_uart_type
    leave
90:
    mov x0, #0
    mov x1, #0
    leave

// x0 = path, x1 = its length. Walks the tree to that node; returns x0 =
// the start of its properties (0 if absent) and sets fdt_matched to its
// level + 1. Each node on the way records #address-cells, #size-cells and
// ranges for its children in fdt_acells/fdt_scells/fdt_rptr/fdt_rlen.
fdt_find_node:
    enter
    mov x19, x0
    add x20, x0, x1             // end of the path
    ldv x21, fdt_struct
    mov x22, #-1                // depth of the open node
    mov x23, #0                 // nodes matched (the root is the first)
    bl fdt_skip_slashes
1:
    ldv x2, fdt_end
    add x3, x21, #4
    cmp x3, x2
    b.hi 9f
    ldr w2, [x21], #4
    rev w2, w2
    cmp w2, #4                  // FDT_NOP
    b.eq 1b
    cmp w2, #3                  // FDT_PROP
    b.eq 5f
    cmp w2, #2                  // FDT_END_NODE
    b.eq 6f
    cmp w2, #1                  // FDT_BEGIN_NODE
    b.ne 9f
    mov x24, x21                // its name
    ldv x3, fdt_end
2:
    cmp x21, x3
    b.hs 9f
    ldrb w2, [x21], #1
    cbnz w2, 2b
    add x21, x21, #3
    and x21, x21, #~3
    add x22, x22, #1            // deep unrelated subtrees are only skipped
    cbnz x22, 3f
    mov x0, #0                  // the root
    bl fdt_level_init
    mov x23, #1
    b 4f
3:
    cmp x22, x23                // a child of the deepest matched node?
    b.ne 1b
    mov x25, x19                // this path component: [x19, x25)
31:
    cmp x25, x20
    b.hs 32f
    ldrb w2, [x25]
    cmp w2, #'/'
    b.eq 32f
    add x25, x25, #1
    b 31b
32:
    mov x0, x24
    mov x1, x19
    sub x2, x25, x19
    bl fdt_name_eq
    cbz x0, 1b
    cmp x22, #FDT_LEVELS        // levels on the path are recorded
    b.hs 9f
    mov x0, x22
    bl fdt_level_init
    add x23, x23, #1
    mov x19, x25
    bl fdt_skip_slashes
4:
    cmp x19, x20
    b.lo 1b
    stv x23, fdt_matched, x2    // the whole path matched
    mov x0, x21
    leave
5:
    ldv x2, fdt_end             // the length and name offset
    add x3, x21, #8
    cmp x3, x2
    b.hi 9f
    ldr w25, [x21]              // property length
    rev w25, w25
    ldr w26, [x21, #4]          // name offset
    rev w26, w26
    add x24, x21, #8            // value
    add x21, x24, x25
    ldv x2, fdt_end
    cmp x21, x2
    b.hi 9f                     // a value past the end of the blob
    add x21, x21, #3
    and x21, x21, #~3
    sub x2, x23, #1             // only the deepest matched node's own
    cmp x22, x2
    b.ne 1b
    ldv x2, fdt_strings_size
    cmp x26, x2
    b.hs 9f
    ldv x27, fdt_strings
    add x27, x27, x26
    mov x0, x27
    address x1, fdt_acells_name
    bl fat_strcmp
    cbnz x0, 51f
    address x3, fdt_acells
    b 52f
51:
    mov x0, x27
    address x1, fdt_scells_name
    bl fat_strcmp
    cbnz x0, 53f
    address x3, fdt_scells
52:
    cmp x25, #4
    b.lo 1b
    ldr w2, [x24]
    rev w2, w2
    str x2, [x3, x22, lsl #3]
    b 1b
53:
    mov x0, x27
    address x1, fdt_ranges_name
    bl fat_strcmp
    cbnz x0, 1b
    address x3, fdt_rptr
    str x24, [x3, x22, lsl #3]
    address x3, fdt_rlen
    str x25, [x3, x22, lsl #3]
    b 1b
6:
    sub x2, x23, #1             // the deepest matched node ended: absent
    cmp x22, x2
    b.eq 9f
    sub x22, x22, #1
    b 1b
9:
    mov x0, #0
    leave

// Advances x19 past '/' characters, up to x20. Leaf.
fdt_skip_slashes:
    cmp x19, x20
    b.hs 1f
    ldrb w2, [x19]
    cmp w2, #'/'
    b.ne 1f
    add x19, x19, #1
    b fdt_skip_slashes
1:
    ret

// x0 = level: the device tree defaults for its children. Leaf.
fdt_level_init:
    address x2, fdt_acells
    mov x3, #2
    str x3, [x2, x0, lsl #3]
    address x2, fdt_scells
    mov x3, #1
    str x3, [x2, x0, lsl #3]
    address x2, fdt_rlen
    mov x3, #-1
    str x3, [x2, x0, lsl #3]
    ret

// x0 = node name ("name@unit", NUL-terminated), x1 = path component, x2 =
// its length. Returns x0 = 1 when they name the same node: the whole name,
// or the name without its unit address when the component has none. Leaf.
fdt_name_eq:
    mov x3, #0
    mov x6, #0                  // the component has a unit address
1:
    cmp x3, x2
    b.hs 2f
    ldrb w4, [x1, x3]
    ldrb w5, [x0, x3]
    cmp w4, w5
    b.ne 8f
    cmp w4, #'@'
    cset x7, eq
    orr x6, x6, x7
    add x3, x3, #1
    b 1b
2:
    ldrb w5, [x0, x3]
    cbz w5, 9f
    cmp w5, #'@'
    b.ne 8f
    cbnz x6, 8f
9:
    mov x0, #1
    ret
8:
    mov x0, #0
    ret

// x0 = start of a node's properties, x1 = name, x2 = name length. Returns
// x0 = the value (0 if absent) and x1 = its length.
fdt_get_prop:
    enter
    mov x19, x0
    mov x20, x1
    mov x21, x2
1:
    ldv x2, fdt_end
    add x3, x19, #12
    cmp x3, x2
    b.hi 9f
    ldr w2, [x19], #4
    rev w2, w2
    cmp w2, #4                  // FDT_NOP
    b.eq 1b
    cmp w2, #3                  // properties end at the first child or END
    b.ne 9f
    ldr w22, [x19]
    rev w22, w22
    ldr w23, [x19, #4]
    rev w23, w23
    add x24, x19, #8
    add x19, x24, x22
    ldv x2, fdt_end
    cmp x19, x2
    b.hi 9f                     // a value past the end of the blob
    add x19, x19, #3
    and x19, x19, #~3
    ldv x2, fdt_strings_size
    cmp x23, x2
    b.hs 9f
    ldv x0, fdt_strings
    add x0, x0, x23
    mov x3, #0
2:
    cmp x3, x21                 // the name, exactly
    b.hs 3f
    ldrb w4, [x0, x3]
    ldrb w5, [x20, x3]
    cmp w4, w5
    b.ne 1b
    add x3, x3, #1
    b 2b
3:
    ldrb w4, [x0, x3]
    cbnz w4, 1b
    mov x0, x24
    mov x1, x22
    leave
9:
    mov x0, #0
    mov x1, #0
    leave

// x0 = node properties, x1 = name, x2 = name length, x3 = default.
// Returns x0 = the property as a u32 cell, or the default.
fdt_get_u32:
    frame
    str x3, [sp, #-16]!
    bl fdt_get_prop
    ldr x3, [sp], #16
    cbz x0, 1f
    cmp x1, #4
    b.lo 1f
    ldr w3, [x0]
    rev w3, w3
1:
    mov x0, x3
    unframe

// x0 = cells, x1 = count. Returns x0 = their value (the low 64 bits) and
// x1 = the next cell. Leaf: x0-x4 only.
fdt_cells:
    mov x2, #0
1:
    cbz x1, 2f
    ldr w3, [x0], #4
    rev w3, w3
    orr x2, x3, x2, lsl #32
    sub x1, x1, #1
    b 1b
2:
    mov x1, x0
    mov x0, x2
    ret

// x0 = string property, x1 = its length. Returns x0 unchanged and x1 =
// the length of the path in it: up to a NUL, a ':' (options) or the end.
fdt_path_length:
    mov x2, #0
1:
    cmp x2, x1
    b.hs 2f
    ldrb w3, [x0, x2]
    cbz w3, 2f
    cmp w3, #':'
    b.eq 2f
    add x2, x2, #1
    b 1b
2:
    mov x1, x2
    ret

.section .rodata
fw_ansi_colour: .byte 0, 4, 2, 6, 1, 5, 3, 7   // ANSI colour -> EFI colour
.balign 8
acpi20_guid:
    .long 0x8868e871
    .short 0xe4f1, 0x11d3
    .byte 0xbc,0x22,0x00,0x80,0xc7,0x3c,0x88,0x81
rsdp_signature: .ascii "RSD PTR "
plat_qemu_oem: .ascii "BOCHS "
plat_pl031_id: .byte 0x31, 0x10, 0x04, 0x00, 0x0d, 0xf0, 0x05, 0xb1
plat_cls_sequence: .asciz "\x1b[2J\x1b[H"
plat_exc_message: .asciz "CPU exception: ESR="
plat_fault_null: .asciz "Protection fault: null pointer reference\r\n"
plat_fault_unmapped: .asciz "Protection fault: reference to unmapped memory\r\n"
plat_fault_write: .asciz "Protection fault: write to read-only or protected memory\r\n"
plat_fault_read: .asciz "Protection fault: read of protected memory\r\n"
plat_fault_nx: .asciz "Protection fault: execution of non-executable memory\r\n"
plat_fault_jump_null: .asciz "Protection fault: jump to a null pointer\r\n"
plat_fault_jump: .asciz "Protection fault: jump to unmapped memory\r\n"
plat_fault_align: .asciz "Alignment fault: misaligned code, stack or data address\r\n"
plat_fault_memory: .asciz "Memory error: the access could not be completed\r\n"
plat_fault_undef: .asciz "Invalid instruction\r\n"
plat_fault_priv: .asciz "Privileged instruction\r\n"
plat_fault_brk: .asciz "Breakpoint instruction\r\n"
plat_fault_other: .asciz "Unexpected CPU exception\r\n"
plat_exc_pc: .asciz " PC="
plat_exc_base: .asciz " KERNEL="
plat_exc_far: .asciz " FAR="
plat_exc_process: .asciz "Program terminated by CPU exception.\r\n"
plat_exc_halt: .asciz "Kernel halted.\r\n"
plat_disk_lost: .asciz "\r\nBoot disk did not restart after leaving firmware.\r\n"
plat_native_message: .asciz "Platform: native AArch64 kernel (firmware exited; PL011 console, virtio-blk disk)\r\n"
plat_pi_message: .asciz "Platform: native AArch64 kernel (firmware exited; Raspberry Pi UART console, SD card)\r\n"
plat_pi_marker: .asciz "A:\\NATIVE.ON"
dbg_msg_uart: .asciz "console UART (ACPI SPCR or device tree) base="
dbg_msg_uart_type: .asciz "  UART type (0 PL011, 1 mini UART/16550 32-bit, 2-3 16550 8-bit, 4-7 i.MX/LPUART/S5L/Meson)="
dbg_msg_ecam: .asciz "  PCI ECAM (0: none, Raspberry Pi path)="
dbg_msg_pi_native: .asciz "Pi: \\NATIVE.ON found, going native"
dbg_msg_pi4_probe: .asciz "Pi 4: EMMC2 probe failed, staying on UEFI"
dbg_msg_pi_fw: .asciz "Pi: no \\NATIVE.ON, staying on UEFI"
dbg_msg_ebs: .asciz "exit boot services"
dbg_msg_native: .asciz "boot services exited, UART direct, vectors set, EL="
dbg_msg_vio: .asciz "virtio-blk init (0 ok)="
dbg_msg_sd: .asciz "sdhci init"
dbg_msg_sd_ok: .asciz "sdhci init ok, block addressed="
dbg_msg_part: .asciz "SD boot partition found, LBA="
dbg_msg_part_err: .asciz "SD boot partition NOT found, LBA="
dbg_msg_fw_mode: .asciz "firmware mode (UEFI console and disk services)"
plat_rom_native_message: .asciz "Platform: native AArch64 kernel (firmware exited; console UART at "
plat_rom_native_end: .asciz ", A: in ROM)\r\n"
plat_rom_firmware_message: .asciz "Platform: UEFI firmware services (ROM build; native mode not enabled or no known UART)\r\n"
fdt_guid:
    .long 0xb1b621d5
    .short 0xf19c, 0x41a5
    .byte 0x83,0x0b,0xd9,0x15,0x2c,0x69,0xaa,0xe0
fdt_chosen_path: .asciz "/chosen"
fdt_aliases_path: .asciz "/aliases"
fdt_stdout_name: .asciz "stdout-path"
fdt_linux_stdout_name: .asciz "linux,stdout-path"
fdt_compatible_name: .asciz "compatible"
fdt_reg_name: .asciz "reg"
fdt_status_name: .asciz "status"
fdt_okay: .asciz "okay"
fdt_ok: .asciz "ok"
fdt_shift_name: .asciz "reg-shift"
fdt_width_name: .asciz "reg-io-width"
fdt_acells_name: .asciz "#address-cells"
fdt_scells_name: .asciz "#size-cells"
fdt_ranges_name: .asciz "ranges"
// compatible strings: a kind byte (1 PL011, 2 16550 family, 3 BCM2835 mini
// UART, 4-7 the NXP/Samsung/Amlogic types of plat_uart_type) then the NUL-terminated name; a 0 kind ends the table.
fdt_uart_table:
    .byte 1
    .asciz "arm,pl011"
    .byte 1
    .asciz "arm,sbsa-uart"
    .byte 3
    .asciz "brcm,bcm2835-aux-uart"
    .byte 2
    .asciz "ns16550a"
    .byte 2
    .asciz "ns16550"
    .byte 2
    .asciz "ns16450"
    .byte 2
    .asciz "snps,dw-apb-uart"
    .byte 2
    .asciz "mediatek,mt6577-uart"
    // Kinds 4-7 are the plat_uart_type values.
    .byte 4
    .asciz "fsl,imx8mq-uart"
    .byte 4
    .asciz "fsl,imx8mm-uart"
    .byte 4
    .asciz "fsl,imx8mn-uart"
    .byte 4
    .asciz "fsl,imx8mp-uart"
    .byte 4
    .asciz "fsl,imx6q-uart"
    .byte 4
    .asciz "fsl,imx21-uart"
    .byte 5
    .asciz "fsl,imx8qxp-lpuart"
    .byte 5
    .asciz "fsl,imx8ulp-lpuart"
    .byte 5
    .asciz "fsl,imx7ulp-lpuart"
    .byte 5
    .asciz "fsl,imx93-lpuart"
    .byte 6
    .asciz "apple,s5l-uart"
    .byte 6
    .asciz "samsung,exynos4210-uart"
    .byte 7
    .asciz "amlogic,meson-gx-uart"
    .byte 7
    .asciz "amlogic,meson-ao-uart"
    .byte 0
// EFI scan codes 00h-17h as HID usage codes: up, down, right, left, home, end,
// insert, delete, page up, page down, F1-F12, ESC.
fw_scan_usage:
    .byte 0, 0x52, 0x51, 0x4f, 0x50, 0x4a, 0x4d, 0x49, 0x4c, 0x4b, 0x4e
    .byte 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x3f, 0x40, 0x41, 0x42, 0x43, 0x44, 0x45
    .byte 0x29
fw_scan_usage_end:
plat_firmware_message: .asciz "Platform: UEFI firmware services (no native drivers for this board)\r\n"

.section .data
.balign 8
fw_attribute: .quad 0x07
.section .bss
.balign 8
fw_esc_state: .skip 48          // state, parameter count, 4 parameters
.balign 16
platform_native: .skip 8
plat_qemu_virt: .skip 8           // ACPI OEM ID is QEMU's
plat_uart: .skip 8
plat_uart_type: .skip 8           // 0 PL011, 1 16550/mini UART (32-bit, stride 4), 2 16550 (8-bit, stride 1), 3 16550 (8-bit, stride 4), 4 i.MX, 5 LPUART, 6 Samsung/Apple S5L, 7 Amlogic
plat_disk_kind: .skip 8           // 0 virtio-blk, 1 Pi SD card, 2 none (ROM disk)
fdt_end: .skip 8
fdt_struct: .skip 8
fdt_strings: .skip 8
fdt_strings_size: .skip 8
fdt_matched: .skip 8
fdt_uart_type: .skip 8
fdt_acells: .skip 8 * FDT_LEVELS
fdt_scells: .skip 8 * FDT_LEVELS
fdt_rptr: .skip 8 * FDT_LEVELS
fdt_rlen: .skip 8 * FDT_LEVELS
plat_ecam: .skip 8
plat_bus_start: .skip 8
plat_bus_end: .skip 8
plat_arena: .skip 8
plat_map_size: .skip 8
plat_map_key: .skip 8
plat_desc_size: .skip 8
plat_desc_version: .skip 8
vio_pci: .skip 8
vio_common: .skip 8
vio_notify: .skip 8
vio_notify_mul: .skip 8
vio_notify_addr: .skip 8
vio_queue: .skip 8
vio_buffer: .skip 8
vio_used_seen: .skip 8
vio_part_lba: .skip 8
plat_granule_map: .skip PLAT_GRANULES * 2
plat_alloc_strategy: .skip 8
.balign 16
plat_memory_map: .skip 16384
