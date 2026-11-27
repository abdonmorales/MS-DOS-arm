// SPDX-License-Identifier: MIT
// Interrupts in native mode: a 100 Hz EL1 virtual timer tick, the console
// UART's receive interrupt feeding a ring buffer, and asynchronous Ctrl-C.
//
// Interrupt controllers: GICv2 (MMIO CPU interface) or GICv3 (system
// register CPU interface), found through the ACPI MADT, on QEMU virt; the
// BCM2836 local controller plus the BCM2835 controller on a Raspberry Pi 3.
// The UART's interrupt comes from SPCR (GIC) or is the fixed BCM2835 number.
// Firmware mode never enables interrupts; nor does a kernel left at EL2.
//
// The vectors in src/platform.S send entries 5 (IRQ, current EL, SP_ELx)
// and 9 (IRQ from a lower EL) here before anything else in plat_exception.
// The handler saves x0-x30, ELR and SPSR in a 288-byte frame:
//   0..239 x0-x29, 240 x30, 248 ELR and 256 SPSR to return with,
//   264 ELR and 272 SPSR as interrupted, 280 vector index.
//
// Ctrl-C: the receive handler queues 03h like any key (so the existing
// in-API checks see it) and, while a program runs, marks a break pending.
// With BREAK ON the break is delivered when an interrupt (the key's own, or
// a later tick) finds the CPU in the program's own code: no DOS call in
// progress (irq_kernel_depth 0) and the PC outside the kernel image. The
// interrupt then returns to irq_break_trampoline instead, leaving the frame
// on the stack; the trampoline calls ctrl_c_raise (echo ^C, vector 23h,
// else terminate with type 1) and, if the program continues, restores the
// frame exactly. In kernel code the break waits for such a point.
//
// Tick hooks (tick_hook_register) run once per tick, either from the
// interrupt when it finds the CPU in a program's own code, or from the
// kernel's console-input wait loops (the INT 28h idle point), never during
// another DOS call and never nested.

.equ IRQ_FRAME, 288
.equ IRQ_HZ, 100
.equ IRQ_RING, 256
.equ IRQ_HOOKS, 4
.equ IRQ_TIMER_PPI, 27          // EL1 virtual timer (SBSA)
.equ IRQ_GICV2, 2
.equ IRQ_GICV3, 3
.equ IRQ_PI, 4
.equ PI_LOCAL, 0x40000000       // BCM2836 local interrupt controller
.equ PI_IC, 0x3f00b200          // BCM2835 interrupt controller

.section .text

// ---------------------------------------------------------------------------
// Entry: sp points to the vector's 64-byte block (x0/x1 at [sp]), x0 = the
// vector index.
irq_entry:
    sub sp, sp, #(IRQ_FRAME - 64)
    stp x2, x3, [sp, #16]
    ldp x2, x3, [sp, #(IRQ_FRAME - 64)]
    stp x2, x3, [sp, #0]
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
    str x0, [sp, #280]
    mrs x2, elr_el1
    mrs x3, spsr_el1
    stp x2, x3, [sp, #248]
    stp x2, x3, [sp, #264]
    mov x29, #0
    mov x0, sp
    bl irq_dispatch
    mov x30, x0                 // 1: return into the trampoline, frame kept
    ldp x2, x3, [sp, #248]
    msr elr_el1, x2
    msr spsr_el1, x3
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldp x18, x19, [sp, #144]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldp x28, x29, [sp, #224]
    cbnz x30, 1f
    ldr x30, [sp, #240]
    add sp, sp, #IRQ_FRAME
    eret
1:
    ldr x30, [sp, #240]
    eret

// x0 = frame. Acknowledges and handles every pending interrupt, then acts
// at a safe point. Returns x0 = 1 when the frame now returns to the
// Ctrl-C trampoline.
irq_dispatch:
    enter
    mov x19, x0
1:
    bl irq_ack                  // x0 = interrupt id, x1 = raw value to EOI
    cmp x0, #1020
    b.hs 5f
    mov x20, x1
    ldv x2, irq_timer_id
    cmp x0, x2
    b.ne 2f
    bl irq_tick
    bl irq_uart_rx
    b 4f
2:
    ldv x2, irq_uart_id
    cmp x0, x2
    b.ne 4f
    bl irq_uart_rx
4:
    mov x0, x20
    bl irq_eoi
    b 1b
5:
    mov x0, x19
    bl irq_program_context
    cbz x0, 8f
    ldv x2, irq_break_pending
    cbz x2, 6f
    ldv x2, dos_break_flag
    cbz x2, 6f
    // Deliver Ctrl-C: drop type-ahead, then return into the trampoline.
    stv xzr, irq_break_pending, x2
    ldv x2, irq_rx_head
    stv x2, irq_rx_tail, x3
    address x2, pending_key
    ldr x3, [x2]
    cmp x3, #3
    b.ne 51f
    str xzr, [x2]
51:
    address x2, irq_break_trampoline
    ldr x3, [x19, #272]
    and x3, x3, #0x3c0          // keep D, A, F; IRQs on
    bic x3, x3, #0x80
    orr x3, x3, #4              // EL1h
    orr x3, x3, #1
    stp x2, x3, [x19, #248]
    mov x0, #1
    leave
6:
    ldv x2, irq_ticks
    ldv x3, irq_hook_tick
    cmp x2, x3
    b.eq 8f
    bl irq_run_hooks
8:
    mov x0, #0
    leave

// x0 = frame. Returns x0 = 1 when the interrupted code is a program's own
// code: a program runs, no DOS call is in progress, and the PC lies outside
// the kernel image.
irq_program_context:
    ldv x1, process_frames
    cbz x1, 9f
    ldv x1, irq_kernel_depth
    cbnz x1, 9f
    ldr x2, [x0, #264]
    address x3, efi_main        // the first byte of the kernel's text
    address x4, __image_end
    cmp x2, x3
    b.lo 1f
    cmp x2, x4
    b.lo 9f
1:
    mov x0, #1
    ret
9:
    mov x0, #0
    ret

// Ctrl-C delivered to a program: sp = the interrupt frame, every register
// as interrupted. Runs with IRQs enabled.
irq_break_trampoline:
    sub sp, sp, #528
    stp q0, q1, [sp, #0]
    stp q2, q3, [sp, #32]
    stp q4, q5, [sp, #64]
    stp q6, q7, [sp, #96]
    stp q8, q9, [sp, #128]
    stp q10, q11, [sp, #160]
    stp q12, q13, [sp, #192]
    stp q14, q15, [sp, #224]
    stp q16, q17, [sp, #256]
    stp q18, q19, [sp, #288]
    stp q20, q21, [sp, #320]
    stp q22, q23, [sp, #352]
    stp q24, q25, [sp, #384]
    stp q26, q27, [sp, #416]
    stp q28, q29, [sp, #448]
    stp q30, q31, [sp, #480]
    mrs x0, fpsr
    mrs x1, fpcr
    add x2, sp, #512
    stp x0, x1, [x2]
    adrp x9, irq_kernel_depth   // the 23h handler runs as from a DOS call
    ldr x10, [x9, :lo12:irq_kernel_depth]
    add x10, x10, #1
    str x10, [x9, :lo12:irq_kernel_depth]
    bl ctrl_c_raise             // returns only if the program continues
    adrp x9, irq_kernel_depth
    ldr x10, [x9, :lo12:irq_kernel_depth]
    sub x10, x10, #1
    str x10, [x9, :lo12:irq_kernel_depth]
    add x2, sp, #512
    ldp x0, x1, [x2]
    msr fpsr, x0
    msr fpcr, x1
    ldp q0, q1, [sp, #0]
    ldp q2, q3, [sp, #32]
    ldp q4, q5, [sp, #64]
    ldp q6, q7, [sp, #96]
    ldp q8, q9, [sp, #128]
    ldp q10, q11, [sp, #160]
    ldp q12, q13, [sp, #192]
    ldp q14, q15, [sp, #224]
    ldp q16, q17, [sp, #256]
    ldp q18, q19, [sp, #288]
    ldp q20, q21, [sp, #320]
    ldp q22, q23, [sp, #352]
    ldp q24, q25, [sp, #384]
    ldp q26, q27, [sp, #416]
    ldp q28, q29, [sp, #448]
    ldp q30, q31, [sp, #480]
    add sp, sp, #528
    msr daifset, #2
    ldp x2, x3, [sp, #264]      // back to where the program was
    stp x2, x3, [sp, #248]
    mov x0, sp
    mov x30, #0
    b irq_resume_frame

// x0 = frame (= sp): restore it and return from the exception.
irq_resume_frame:
    ldp x2, x3, [sp, #248]
    msr elr_el1, x2
    msr spsr_el1, x3
    ldp x0, x1, [sp, #0]
    ldp x2, x3, [sp, #16]
    ldp x4, x5, [sp, #32]
    ldp x6, x7, [sp, #48]
    ldp x8, x9, [sp, #64]
    ldp x10, x11, [sp, #80]
    ldp x12, x13, [sp, #96]
    ldp x14, x15, [sp, #112]
    ldp x16, x17, [sp, #128]
    ldp x18, x19, [sp, #144]
    ldp x20, x21, [sp, #160]
    ldp x22, x23, [sp, #176]
    ldp x24, x25, [sp, #192]
    ldp x26, x27, [sp, #208]
    ldp x28, x29, [sp, #224]
    ldr x30, [sp, #240]
    add sp, sp, #IRQ_FRAME
    eret

// ---------------------------------------------------------------------------
// Interrupt controller access. Returns x0 = interrupt id (1023 none),
// x1 = the value irq_eoi takes.
irq_ack:
    ldv x2, irq_kind
    cmp x2, #IRQ_GICV3
    b.eq 3f
    cmp x2, #IRQ_PI
    b.eq 4f
    ldv x2, irq_gicc
    ldr w1, [x2, #0x0c]         // GICC_IAR
    and x0, x1, #0x3ff
    ret
3:
    mrs x1, S3_0_C12_C12_0      // ICC_IAR1_EL1
    and x0, x1, #0xffffff
    ret
4:
    // Pi: the core 0 interrupt source register names the timer, or the
    // GPU controller whose pending registers name the UART.
    movz x2, #0x0060
    movk x2, #(PI_LOCAL >> 16), lsl #16
    ldr w3, [x2]
    tbz w3, #3, 41f             // CNTVIRQ
    mov x0, #IRQ_TIMER_PPI
    mov x1, x0
    ret
41:
    tbz w3, #8, 49f             // GPU interrupt
    movz x2, #(PI_IC & 0xffff)
    movk x2, #(PI_IC >> 16), lsl #16
    ldv x4, irq_uart_id
    cmp x4, #32
    b.hs 42f
    ldr w3, [x2, #4]            // IRQ pending 1
    lsr w3, w3, w4
    tbz w3, #0, 49f
    mov x0, x4
    mov x1, x0
    ret
42:
    sub x5, x4, #32
    ldr w3, [x2, #8]            // IRQ pending 2
    lsr w3, w3, w5
    tbz w3, #0, 49f
    mov x0, x4
    mov x1, x0
    ret
49:
    mov x0, #1023
    mov x1, x0
    ret

irq_eoi:
    ldv x2, irq_kind
    cmp x2, #IRQ_GICV3
    b.eq 3f
    cmp x2, #IRQ_PI
    b.eq 4f
    ldv x2, irq_gicc
    str w0, [x2, #0x10]         // GICC_EOIR
4:
    ret
3:
    msr S3_0_C12_C12_1, x0      // ICC_EOIR1_EL1
    isb
    ret

// Timer: count the tick and program the next one (drift free).
irq_tick:
    ldv x0, irq_ticks
    add x0, x0, #1
    stv x0, irq_ticks, x1
    ldv x1, irq_interval
    mrs x2, cntv_cval_el0
    add x2, x2, x1
    isb
    mrs x3, cntvct_el0
    cmp x2, x3
    b.hi 1f
    add x2, x3, x1              // fell behind: restart from now
1:
    msr cntv_cval_el0, x2
    isb
    ret

// UART receive: drain the FIFO into the ring. The PL011's interrupt is
// cleared first, so a key arriving during the drain raises it again (QEMU
// raises it only when the FIFO goes from empty to one byte). Each tick
// drains too, so a lost interrupt can only delay a key by one tick.
irq_uart_rx:
    ldv x4, plat_uart
    ldv x5, plat_uart_type
    cbnz x5, 1f
    mov w0, #0x50               // clear RX and receive-timeout interrupts
    str w0, [x4, #0x44]
    dsb sy
1:
    cbnz x5, 2f
    ldr w0, [x4, #0x18]         // PL011 UARTFR: RXFE
    tbnz w0, #4, 8f
    b 3f
2:
    ldr w0, [x4, #0x14]         // mini UART LSR: data ready
    tbz w0, #0, 8f
3:
    ldr w0, [x4]
    and w0, w0, #0xff
    ldv x1, irq_rx_head
    ldv x2, irq_rx_tail
    add x3, x1, #1
    and x3, x3, #(IRQ_RING - 1)
    cmp x3, x2
    b.eq 1b                     // full: drop the key
    address x2, irq_rx_ring
    strb w0, [x2, x1]
    dmb ish
    stv x3, irq_rx_head, x2
    cmp w0, #3
    b.ne 1b
    ldv x2, process_frames
    cbz x2, 1b
    mov x2, #1
    stv x2, irq_break_pending, x3
    b 1b
8:
    ret

// Kernel side of the ring (plat_poll_key in interrupt mode). Returns
// x0 = byte or 0 when none is waiting; DEL becomes backspace.
irq_poll_key:
    address x3, irq_rx_ring
1:
    ldv x1, irq_rx_tail
    ldv x2, irq_rx_head
    cmp x1, x2
    b.eq 9f
    dmb ish
    ldrb w0, [x3, x1]
    add x1, x1, #1
    and x1, x1, #(IRQ_RING - 1)
    stv x1, irq_rx_tail, x2
    cbz w0, 1b
    cmp w0, #0x7f
    b.ne 2f
    mov w0, #8
2:
    cmp w0, #3                  // whoever reads ^C now handles it
    b.ne 3f
    stv xzr, irq_break_pending, x2
3:
    ret
9:
    mov x0, #0
    ret

// ---------------------------------------------------------------------------
// Tick hooks.

// x0 = function, called as f(x0 = tick count) under AAPCS64. Returns x1 = 0
// (x0 = slot), or x1 = 1, x0 = 8 when all IRQ_HOOKS slots are taken.
.global tick_hook_register
tick_hook_register:
    address x2, irq_hooks
    mov x3, #0
1:
    ldr x4, [x2, x3, lsl #3]
    cmp x4, x0
    b.eq 3f
    add x3, x3, #1
    cmp x3, #IRQ_HOOKS
    b.lo 1b
    mov x3, #0
2:
    ldr x4, [x2, x3, lsl #3]
    cbz x4, 4f
    add x3, x3, #1
    cmp x3, #IRQ_HOOKS
    b.lo 2b
    mov x0, #8
    mov x1, #1
    ret
4:
    str x0, [x2, x3, lsl #3]
3:
    mov x0, x3
    mov x1, #0
    ret

// x0 = function: remove it. Returns x1 = 0, or 1 if it was not registered.
.global tick_hook_unregister
tick_hook_unregister:
    address x2, irq_hooks
    mov x3, #0
1:
    ldr x4, [x2, x3, lsl #3]
    cmp x4, x0
    b.eq 2f
    add x3, x3, #1
    cmp x3, #IRQ_HOOKS
    b.lo 1b
    mov x1, #1
    ret
2:
    str xzr, [x2, x3, lsl #3]
    mov x1, #0
    ret

// The kernel's idle point (console input wait loops): run the hooks once
// per tick. Preserves nothing beyond AAPCS64.
tick_idle:
    ldv x0, irq_active
    cbz x0, 1f
    ldv x0, irq_ticks
    ldv x1, irq_hook_tick
    cmp x0, x1
    b.ne irq_run_hooks
1:
    ret

// Runs each registered hook, then print_spool_poll if it is linked in.
// Not nested; counts as kernel code for Ctrl-C (irq_kernel_depth).
.weak print_spool_poll
irq_run_hooks:
    ldv x0, irq_hook_busy
    cbnz x0, 9f
    enter
    mov x0, #1
    stv x0, irq_hook_busy, x1
    ldv x0, irq_ticks
    stv x0, irq_hook_tick, x1
    adrp x9, irq_kernel_depth
    ldr x10, [x9, :lo12:irq_kernel_depth]
    add x10, x10, #1
    str x10, [x9, :lo12:irq_kernel_depth]
    sub sp, sp, #528            // hooks may use FP/SIMD registers
    stp q0, q1, [sp, #0]
    stp q2, q3, [sp, #32]
    stp q4, q5, [sp, #64]
    stp q6, q7, [sp, #96]
    stp q16, q17, [sp, #128]
    stp q18, q19, [sp, #160]
    stp q20, q21, [sp, #192]
    stp q22, q23, [sp, #224]
    stp q24, q25, [sp, #256]
    stp q26, q27, [sp, #288]
    stp q28, q29, [sp, #320]
    stp q30, q31, [sp, #352]
    stp d8, d9, [sp, #384]
    stp d10, d11, [sp, #400]
    stp d12, d13, [sp, #416]
    stp d14, d15, [sp, #432]
    mrs x0, fpsr
    mrs x1, fpcr
    stp x0, x1, [sp, #448]
    mov x19, #0
1:
    address x2, irq_hooks
    ldr x9, [x2, x19, lsl #3]
    cbz x9, 2f
    ldv x0, irq_ticks
    blr x9
2:
    add x19, x19, #1
    cmp x19, #IRQ_HOOKS
    b.lo 1b
    // The image has no relocations: the stored link-time address is 0 only
    // when no print spooler is linked in.
    address x2, irq_spool_link
    ldr x2, [x2]
    cbz x2, 3f
    address x9, print_spool_poll
    ldv x0, irq_ticks
    blr x9
3:
    ldp x0, x1, [sp, #448]
    msr fpsr, x0
    msr fpcr, x1
    ldp q0, q1, [sp, #0]
    ldp q2, q3, [sp, #32]
    ldp q4, q5, [sp, #64]
    ldp q6, q7, [sp, #96]
    ldp q16, q17, [sp, #128]
    ldp q18, q19, [sp, #160]
    ldp q20, q21, [sp, #192]
    ldp q22, q23, [sp, #224]
    ldp q24, q25, [sp, #256]
    ldp q26, q27, [sp, #288]
    ldp q28, q29, [sp, #320]
    ldp q30, q31, [sp, #352]
    ldp d8, d9, [sp, #384]
    ldp d10, d11, [sp, #400]
    ldp d12, d13, [sp, #416]
    ldp d14, d15, [sp, #432]
    add sp, sp, #528
    adrp x9, irq_kernel_depth
    ldr x10, [x9, :lo12:irq_kernel_depth]
    sub x10, x10, #1
    str x10, [x9, :lo12:irq_kernel_depth]
    stv xzr, irq_hook_busy, x1
    leave
9:
    ret

// ---------------------------------------------------------------------------
// Discovery (before ExitBootServices): called by plat_find_acpi with x0 =
// each ACPI table. Keeps the GIC from MADT and the UART interrupt from
// SPCR. Uses x0-x15 only.
irq_acpi_table:
    ldr w2, [x0]
    mov w3, #0x5053             // "SPCR"
    movk w3, #0x5243, lsl #16
    cmp w2, w3
    b.eq 20f
    mov w3, #0x5041             // "APIC" (MADT)
    movk w3, #0x4349, lsl #16
    cmp w2, w3
    b.ne 99f
    mov x15, x30
    mov x10, x0
    ldr w11, [x10, #4]          // length
    add x11, x10, x11
    add x12, x10, #44           // first interrupt controller structure
1:
    add x2, x12, #2
    cmp x2, x11
    b.hi 9f
    ldrb w13, [x12]
    ldrb w14, [x12, #1]
    cbz w14, 9f
    cmp w13, #0x0c              // GICD
    b.ne 2f
    add x0, x12, #8
    bl plat_ld64
    stv x0, irq_gicd, x2
    ldrb w2, [x12, #20]
    stv x2, irq_gic_version, x3
    b 8f
2:
    cmp w13, #0x0b              // GICC: the first one is the boot CPU
    b.ne 3f
    ldv x2, irq_gicc
    cbnz x2, 8f
    add x0, x12, #32
    bl plat_ld64
    stv x0, irq_gicc, x2
    cmp w14, #68
    b.lo 8f
    add x0, x12, #60
    bl plat_ld64
    stv x0, irq_gicr, x2
    b 8f
3:
    cmp w13, #0x0e              // GICR discovery range
    b.ne 8f
    add x0, x12, #4
    bl plat_ld64
    stv x0, irq_gicr, x2
8:
    add x12, x12, x14
    b 1b
9:
    mov x30, x15
    ret
20:
    ldr w2, [x0, #4]
    cmp w2, #58
    b.lo 99f
    ldrb w2, [x0, #52]          // interrupt type: bit 3 ARM GIC
    tbz w2, #3, 99f
    ldrb w2, [x0, #54]          // global system interrupt (u32, unaligned)
    ldrb w3, [x0, #55]
    orr w2, w2, w3, lsl #8
    ldrb w3, [x0, #56]
    orr w2, w2, w3, lsl #16
    ldrb w3, [x0, #57]
    orr w2, w2, w3, lsl #24
    stv x2, irq_spcr_gsiv, x3
99:
    ret

// ---------------------------------------------------------------------------
// Start interrupts once firmware is gone (end of platform_go_native).
// Leaves everything polled when the board or exception level does not fit.
irq_init:
    enter
    mrs x0, CurrentEL
    cmp x0, #4                  // EL1 only
    b.ne 9f
    ldv x0, plat_uart
    lsr x0, x0, #24
    cmp x0, #0x3f               // Raspberry Pi 3 peripherals
    b.eq 30f
    ldv x19, irq_gicd
    cbz x19, 9f
    ldv x0, plat_uart_type      // a PL011 with an SPCR interrupt
    cbnz x0, 9f
    ldv x20, irq_spcr_gsiv
    cmp x20, #32
    b.lo 9f
    cmp x20, #1020
    b.hs 9f
    stv x20, irq_uart_id, x2
    mov x0, #IRQ_TIMER_PPI
    stv x0, irq_timer_id, x2
    ldv x0, irq_gic_version
    cmp x0, #3
    b.hs 20f
    cbnz x0, 10f
    ldv x0, irq_gicr            // version not given: a GICR means v3
    cbnz x0, 20f
10:
    // GICv2: distributor and the MMIO CPU interface.
    ldv x21, irq_gicc
    cbz x21, 9f
    mov x0, #IRQ_GICV2
    stv x0, irq_kind, x2
    ldr w0, [x19]               // GICD_CTLR: enable forwarding
    orr w0, w0, #1
    str w0, [x19]
    ldr w22, [x19, #0x800]      // ITARGETSR0 reads this CPU's mask
    and w22, w22, #0xff
    cbnz w22, 11f
    mov w22, #1
11:
    add x2, x19, #0x800         // UART: target, priority, level, enable
    strb w22, [x2, x20]
    mov x0, x20
    bl irq_gicd_common
    mov x0, #IRQ_TIMER_PPI
    bl irq_gicd_common
    mov w0, #0xff
    str w0, [x21, #4]           // GICC_PMR: everything
    ldr w0, [x21]
    orr w0, w0, #1              // GICC_CTLR
    str w0, [x21]
    b 40f
20:
    // GICv3: distributor with affinity routing, this CPU's redistributor,
    // and the system register CPU interface.
    ldv x21, irq_gicr
    cbz x21, 9f
    mov x0, #IRQ_GICV3
    stv x0, irq_kind, x2
    ldr w0, [x19]               // GICD_CTLR: ARE + Group 1
    orr w0, w0, #0x10
    orr w0, w0, #0x2
    str w0, [x19]
    bl irq_gicd_wait
    mrs x22, mpidr_el1
    and x23, x22, #0xffffff     // Aff2.Aff1.Aff0
    ubfx x2, x22, #32, #8
    orr x23, x23, x2, lsl #24   // + Aff3: GICR_TYPER's affinity layout
    mov x24, #512               // redistributor search bound
21:
    ldr x2, [x21, #8]           // GICR_TYPER
    lsr x3, x2, #32
    cmp x3, x23
    b.eq 23f
    tbnz x2, #4, 9f             // Last
    mov x3, #0x20000
    tst x2, #2                  // VLPIS: two more frames
    b.eq 22f
    mov x3, #0x40000
22:
    add x21, x21, x3
    subs x24, x24, #1
    b.ne 21b
    b 9f
23:
    ldr w0, [x21, #0x14]        // GICR_WAKER: wake the redistributor
    bic w0, w0, #2
    str w0, [x21, #0x14]
24:
    ldr w0, [x21, #0x14]
    tbnz w0, #2, 24b
    add x2, x21, #0x10000       // SGI/PPI frame: the timer
    ldr w0, [x2, #0x80]
    orr w0, w0, #(1 << IRQ_TIMER_PPI)
    str w0, [x2, #0x80]         // GICR_IGROUPR0: group 1
    mov w0, #0xa0
    strb w0, [x2, #(0x400 + IRQ_TIMER_PPI)]
    mov w0, #(1 << IRQ_TIMER_PPI)
    str w0, [x2, #0x100]        // GICR_ISENABLER0
    // UART SPI: group 1, priority, level, routed to this CPU, enabled.
    lsr x2, x20, #5
    add x3, x19, #0x80
    ldr w4, [x3, x2, lsl #2]
    and x5, x20, #31
    mov w6, #1
    lsl w6, w6, w5
    orr w4, w4, w6
    str w4, [x3, x2, lsl #2]
    and x2, x22, #0xffffff      // MPIDR affinity fields for IROUTER
    ubfx x3, x22, #32, #8
    orr x2, x2, x3, lsl #32
    add x3, x19, #0x6000
    str x2, [x3, x20, lsl #3]
    mov x0, x20
    bl irq_gicd_common
    bl irq_gicd_wait
    mrs x0, S3_0_C12_C12_5      // ICC_SRE_EL1: system registers
    orr x0, x0, #7
    msr S3_0_C12_C12_5, x0
    isb
    mov x0, #0xff
    msr S3_0_C4_C6_0, x0        // ICC_PMR_EL1
    msr S3_0_C12_C12_3, xzr     // ICC_BPR1_EL1
    mrs x0, S3_0_C12_C12_4      // ICC_CTLR_EL1: EOI also deactivates
    bic x0, x0, #2
    msr S3_0_C12_C12_4, x0
    mov x0, #1
    msr S3_0_C12_C12_7, x0      // ICC_IGRPEN1_EL1
    isb
    b 40f
30:
    // Raspberry Pi 3: the virtual timer through the core 0 timer control
    // of the local controller, the UART through the BCM2835 controller
    // (GPU interrupts reach core 0 by default).
    mov x0, #IRQ_PI
    stv x0, irq_kind, x2
    mov x0, #IRQ_TIMER_PPI
    stv x0, irq_timer_id, x2
    movz x2, #0x0040
    movk x2, #(PI_LOCAL >> 16), lsl #16
    ldr w0, [x2]
    orr w0, w0, #8              // nCNTVIRQ -> IRQ
    str w0, [x2]
    movz x2, #(PI_IC & 0xffff)
    movk x2, #(PI_IC >> 16), lsl #16
    ldv x0, plat_uart_type
    cbnz x0, 31f
    mov x0, #57                 // PL011: GPU IRQ 57
    stv x0, irq_uart_id, x3
    mov w0, #(1 << 25)
    str w0, [x2, #0x14]         // enable IRQs 2
    b 40f
31:
    mov x0, #29                 // AUX (mini UART): GPU IRQ 29
    stv x0, irq_uart_id, x3
    mov w0, #(1 << 29)
    str w0, [x2, #0x10]         // enable IRQs 1
40:
    // Timer: CNTV at IRQ_HZ; the physical timer stays off.
    msr cntp_ctl_el0, xzr
    msr cntv_ctl_el0, xzr
    mrs x0, cntfrq_el0
    mov x1, #IRQ_HZ
    udiv x0, x0, x1
    cbz x0, 9f
    stv x0, irq_interval, x1
    isb
    mrs x1, cntvct_el0
    add x1, x1, x0
    msr cntv_cval_el0, x1
    mov x0, #1                  // enabled, not masked
    msr cntv_ctl_el0, x0
    // UART: keys already waiting go to the ring first.
    stv xzr, irq_rx_head, x2
    stv xzr, irq_rx_tail, x2
    bl irq_uart_rx
    ldv x2, plat_uart
    ldv x0, plat_uart_type
    cbnz x0, 41f
    mov w0, #0x7ff
    str w0, [x2, #0x44]         // UARTICR: clear everything
    ldr w0, [x2, #0x38]
    mov w1, #0x50               // UARTIMSC: RXIM | RTIM
    orr w0, w0, w1
    str w0, [x2, #0x38]
    b 42f
41:
    ldr w0, [x2, #4]            // AUX_MU_IER: receive interrupt
    orr w0, w0, #1
    str w0, [x2, #4]
42:
    mov x0, #1
    stv x0, irq_active, x2
    dsb sy
    isb
    msr daifclr, #2
9:
    leave

// x0 = interrupt id: priority A0h, level triggered (SPIs), enabled.
irq_gicd_common:
    add x2, x19, #0x400
    mov w3, #0xa0
    strb w3, [x2, x0]
    cmp x0, #32
    b.lo 1f
    lsr x2, x0, #4              // GICD_ICFGR: 2 bits each, bit 1 = edge
    add x3, x19, #0xc00
    ldr w4, [x3, x2, lsl #2]
    and x5, x0, #15
    lsl x5, x5, #1
    add x5, x5, #1
    mov w6, #1
    lsl w6, w6, w5
    bic w4, w4, w6
    str w4, [x3, x2, lsl #2]
1:
    lsr x2, x0, #5
    add x3, x19, #0x100         // GICD_ISENABLER
    and x5, x0, #31
    mov w6, #1
    lsl w6, w6, w5
    str w6, [x3, x2, lsl #2]
    ret

irq_gicd_wait:
    ldr w0, [x19]               // GICD_CTLR.RWP
    tbnz w0, #31, irq_gicd_wait
    ret

.section .data
.balign 8
irq_spool_link: .quad print_spool_poll

.section .bss
.balign 8
irq_active: .skip 8             // 1 once interrupts run (native mode)
irq_kind: .skip 8               // IRQ_GICV2, IRQ_GICV3 or IRQ_PI
irq_gicd: .skip 8
irq_gicc: .skip 8               // GICv2 CPU interface
irq_gicr: .skip 8               // GICv3 redistributors
irq_gic_version: .skip 8
irq_spcr_gsiv: .skip 8
irq_timer_id: .skip 8
irq_uart_id: .skip 8
irq_interval: .skip 8           // counter ticks per timer tick
irq_ticks: .skip 8              // timer ticks since interrupts started
irq_kernel_depth: .skip 8       // DOS calls in progress for this program
irq_break_pending: .skip 8      // an unread ^C arrived while a program ran
irq_hook_busy: .skip 8
irq_hook_tick: .skip 8
irq_hooks: .skip IRQ_HOOKS * 8
irq_rx_head: .skip 8
irq_rx_tail: .skip 8
irq_rx_ring: .skip IRQ_RING
