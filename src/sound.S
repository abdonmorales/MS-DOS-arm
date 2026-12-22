// SPDX-License-Identifier: MIT
// Sound: the PC speaker's job, one square-wave voice, behind E5h, the bell
// (07h on the console) and ARM BASIC's BEEP, SOUND and PLAY.
//
// Notes (frequency, duration) wait in a queue and play in the background.
// snd_driver says what plays them:
//   0  nothing: notes still take their time, silently, so a program that
//      paces itself by its music runs the same
//   1  virtio-sound (modern PCI transport, QEMU virt): notes are rendered to
//      48 kHz stereo S16 in SND_SLOTS buffers of 10.7 ms each
//   2  Raspberry Pi 3/4 headphone jack: the PWM block makes the square wave
//      itself. UNVERIFIED on hardware (QEMU does not model it).
//
// snd_poll advances everything and never waits for the device to play. It
// runs from the 100 Hz tick, and where there is no tick (the Raspberry Pi)
// from the console input wait and every DOS call. It uses no FP registers.
// Shared state is only touched with IRQs masked (snd_lock).
//
// Like virtio-net, the device is found by snd_probe while the firmware is
// up and started by snd_init after ExitBootServices; or, on QEMU virt in
// firmware mode, right away (UEFI has no driver that would own it).

.equ SND_NOTES, 64              // queue entries (power of two)
.equ SND_MAX_MS, 4194304
.equ SND_MIN_HZ, 20
.equ SND_MAX_HZ, 20000          // above: inaudible, played as silence
.equ SND_BELL_HZ, 800
.equ SND_BELL_MS, 200
.equ SND_BELL_GAP, 50
.equ SND_BELL_QUEUE, 8          // no more bells while this much waits
.equ SND_NONE, 0
.equ SND_VIRTIO, 1
.equ SND_PWM, 2
.equ SND_ERR_PARAM, 87
.equ SND_ERR_BUSY, 170

.equ SND_RATE, 48000
.equ SND_LEVEL, 6000            // amplitude, of 32767
.equ SND_SLOTS, 8
.equ SND_FRAMES, 512            // per slot
.equ SND_HOLD, 4               // posted slots that allow waiting for more
.equ SND_SLOT_BYTES, SND_FRAMES * 4
.equ SND_CTL_SIZE, 8            // queue sizes
.equ SND_TX_SIZE, 32            // three descriptors per slot
.equ SND_PAGES, 5
// Offsets in the DMA area.
.equ SND_CTL_DESC, 0x000
.equ SND_CTL_AVAIL, 0x080
.equ SND_CTL_USED, 0x100
.equ SND_TX_DESC, 0x400
.equ SND_TX_AVAIL, 0x600
.equ SND_TX_USED, 0x700
.equ SND_REQ, 0x900
.equ SND_RESP, 0x940            // status + SND_STREAMS info records
.equ SND_XFER, 0xb00            // the stream id every transfer starts with
.equ SND_STATUS, 0xb40          // 8 bytes per slot
.equ SND_DATA, 0x1000
.equ SND_STREAMS, 8             // streams looked at
// virtio-sound control requests.
.equ SND_R_INFO, 0x0100
.equ SND_R_SET_PARAMS, 0x0101
.equ SND_R_PREPARE, 0x0102
.equ SND_R_START, 0x0104
.equ SND_R_STOP, 0x0105
.equ SND_S_OK, 0x8000
.equ SND_FMT_S16, 5
.equ SND_RATE_48000, 7
.equ SND_STUCK_TICKS, 300       // no buffer consumed for 3 s: give up

// Raspberry Pi: PWM channels 1 and 2 on GPIO 40 and 41 (ALT0).
.equ SND_PI_GPFSEL4, 0x200010
.equ SND_PI_CM_PWMCTL, 0x1010a0
.equ SND_PI_PWM0, 0x20c000      // Pi 3
.equ SND_PI_PWM1, 0x20c800      // Pi 4

.section .text

// Masks IRQs; x15 = the state snd_unlock puts back. Both keep all else.
.macro snd_lock
    mrs x15, daif
    msr daifset, #2
.endm
.macro snd_unlock
    msr daif, x15
.endm

// ---------------------------------------------------------------------------
// E5h: x0 = subfunction (ABI.md).
sound_services:
    cbz x0, snd_info
    cmp x0, #1
    b.eq snd_note
    cmp x0, #2
    b.eq snd_stop
    cmp x0, #3
    b.eq snd_status
    mov x0, #1
    mov x1, #1
    ret

snd_info:
    ldv x0, snd_driver
    mov x2, #SND_NOTES
    mov x1, #0
    ret

// x1 = Hz (0 silence), x2 = milliseconds.
snd_note:
    cbz x2, 8f
    mov x3, #SND_MAX_MS
    cmp x2, x3
    b.hi 8f
    cbz x1, 1f
    cmp x1, #SND_MIN_HZ
    b.lo 8f
    mov x3, #SND_MAX_HZ
    cmp x1, x3
    csel x1, xzr, x1, hi
1:
    frame
    sub sp, sp, #16
    snd_lock
    str x15, [sp]
    ldv x3, snd_head
    ldv x4, snd_tail
    sub x5, x4, x3
    cmp x5, #SND_NOTES
    b.hs 7f
    and x5, x4, #(SND_NOTES - 1)
    address x6, snd_queue
    add x6, x6, x5, lsl #3
    stp w1, w2, [x6]
    add x4, x4, #1
    stv x4, snd_tail, x5
    bl snd_poll                 // start at once when idle
    ldr x15, [sp]
    snd_unlock
    add sp, sp, #16
    mov x0, #0
    mov x1, #0
    unframe
7:
    snd_unlock
    add sp, sp, #16
    mov x0, #SND_ERR_BUSY
    mov x1, #1
    unframe
8:
    mov x0, #SND_ERR_PARAM
    mov x1, #1
    ret

// Empties the queue and silences the voice.
snd_stop:
    frame
    sub sp, sp, #16
    snd_lock
    str x15, [sp]
    ldv x3, snd_tail
    stv x3, snd_head, x4
    stv xzr, snd_active, x4
    ldv x3, snd_driver
    cmp x3, #SND_VIRTIO
    b.ne 2f
    ldv x3, snd_mem             // blank what is posted but not yet played
    add x3, x3, #SND_DATA
    mov x4, #(SND_SLOTS * SND_SLOT_BYTES)
1:
    stp xzr, xzr, [x3], #16
    subs x4, x4, #16
    b.ne 1b
    b 3f
2:
    mov x0, #0
    bl snd_pwm_tone
3:
    ldr x15, [sp]
    snd_unlock
    add sp, sp, #16
    mov x0, #0
    mov x1, #0
    unframe

// Before the machine or the kernel stops: nothing keeps sounding, and the
// device lets go of the kernel's memory.
snd_shutdown:
    frame
    bl snd_stop
    ldv x0, snd_driver
    cmp x0, #SND_VIRTIO
    b.ne 1f
    snd_lock
    bl snd_give_up              // keeps x15
    snd_unlock
1:
    unframe

// x0 = notes not finished (queued or being generated), x2 = 1 while
// anything can still be heard.
snd_status:
    frame
    sub sp, sp, #16
    snd_lock
    str x15, [sp]
    bl snd_poll
    ldr x15, [sp]
    ldv x0, snd_tail
    ldv x3, snd_head
    sub x0, x0, x3
    ldv x3, snd_active
    add x0, x0, x3
    ldv x2, snd_posted
    orr x2, x2, x0
    cmp x2, #0
    cset x2, ne
    snd_unlock
    add sp, sp, #16
    mov x1, #0
    unframe

// ---------------------------------------------------------------------------
// The bell. w0 = 7, from putc (console output); keeps x0-x18. With virtio-sound the byte ends here, else the terminal at
// the other end of the UART would ring as well.
snd_putc_bell:
    stp x29, x30, [sp, #-176]!
    mov x29, sp
    stp x0, x1, [sp, #16]
    stp x2, x3, [sp, #32]
    stp x4, x5, [sp, #48]
    stp x6, x7, [sp, #64]
    stp x8, x9, [sp, #80]
    stp x10, x11, [sp, #96]
    stp x12, x13, [sp, #112]
    stp x14, x15, [sp, #128]
    stp x16, x17, [sp, #144]
    str x18, [sp, #160]
    ldv x3, snd_driver
    str x3, [sp, #168]
    cbz x3, 1f
    ldv x3, snd_tail
    ldv x4, snd_head
    sub x3, x3, x4
    cmp x3, #SND_BELL_QUEUE
    b.hs 1f
    mov x1, #SND_BELL_HZ
    mov x2, #SND_BELL_MS
    bl snd_note
    mov x1, #0
    mov x2, #SND_BELL_GAP
    bl snd_note
1:
    ldp x0, x1, [sp, #16]
    ldp x2, x3, [sp, #32]
    ldp x4, x5, [sp, #48]
    ldp x6, x7, [sp, #64]
    ldp x8, x9, [sp, #80]
    ldp x10, x11, [sp, #96]
    ldp x12, x13, [sp, #112]
    ldp x14, x15, [sp, #128]
    ldp x16, x17, [sp, #144]
    ldr x18, [sp, #160]
    ldr x1, [sp, #168]
    ldp x29, x30, [sp], #176
    cmp x1, #SND_VIRTIO
    b.ne putc_raw
    ret

// ---------------------------------------------------------------------------
// The engine.

// The timer tick (from irq_dispatch, IRQs masked).
snd_tick:
    frame
    bl snd_poll
    ldv x0, snd_driver
    cmp x0, #SND_VIRTIO
    b.ne 9f
    ldv x0, snd_posted
    cbz x0, 8f
    ldv x1, snd_stuck           // snd_reclaim clears it on progress
    add x1, x1, #1
    stv x1, snd_stuck, x2
    cmp x1, #SND_STUCK_TICKS
    b.lo 9f
    bl snd_give_up
    b 9f
8:
    stv xzr, snd_stuck, x2
9:
    unframe

// Boards without a tick: x0-x18 clobbered.
snd_idle:
    ldv x0, irq_active
    cbnz x0, 1f
    ldv x0, snd_driver
    ldv x1, snd_active
    orr x0, x0, x1
    cbz x0, 1f
    frame
    sub sp, sp, #16
    snd_lock
    str x15, [sp]
    bl snd_poll
    ldr x15, [sp]
    snd_unlock
    add sp, sp, #16
    unframe
1:
    ret

// Advances the sound. IRQs masked. Clobbers x0-x14, x16, x17.
snd_poll:
    ldv x0, snd_driver
    cmp x0, #SND_VIRTIO
    b.eq snd_poll_virtio
    // Timed notes: the PWM, or no device.
    frame
    isb
    mrs x12, cntvct_el0
    mrs x13, cntfrq_el0
1:
    ldv x0, snd_active
    cbz x0, 2f
    ldv x11, snd_deadline
    cmp x12, x11
    b.lo 9f                     // still playing
    mov x1, #10                 // more than 100 ms late (nobody polled):
    udiv x1, x13, x1            // go on from now instead of catching up
    add x1, x11, x1
    cmp x12, x1
    csel x11, x12, x11, hi
    b 3f
2:
    mov x11, x12
3:
    bl snd_next                 // x0 = 1, w1 = Hz, w2 = ms
    stv x0, snd_active, x3
    cbz x0, 4f
    umull x2, w2, w13
    mov x3, #1000
    udiv x2, x2, x3
    add x2, x11, x2
    stv x2, snd_deadline, x3
    mov w0, w1
    bl snd_pwm_tone
    b 1b
4:
    mov x0, #0
    bl snd_pwm_tone
9:
    unframe

// Takes the next note off the queue: x0 = 1, w1 = Hz, w2 = ms; or x0 = 0.
// Clobbers x0-x4.
snd_next:
    ldv x3, snd_head
    ldv x4, snd_tail
    cmp x3, x4
    b.eq 1f
    and x1, x3, #(SND_NOTES - 1)
    address x2, snd_queue
    add x2, x2, x1, lsl #3
    ldp w1, w2, [x2]
    add x3, x3, #1
    stv x3, snd_head, x4
    mov x0, #1
    ret
1:
    mov x0, #0
    ret

// The virtio-sound side: take back played buffers, post new ones while there
// are notes, start the stream when needed and stop it after a silent second
// (a running stream keeps the host's audio device awake).
snd_poll_virtio:
    enter
    bl snd_reclaim
    cbnz x0, 8f
    mov x19, #0                 // buffers posted now
1:
    bl snd_ready
    cbz x0, 3f                  // no notes
    cmp x0, #SND_FRAMES
    b.hs 2f
    ldv x0, snd_posted          // too little to fill a buffer: silence would
    cmp x0, #SND_HOLD           // complete it, so while the device is busy
    b.hs 3f                     // give the next note a chance to follow
2:
    ldv x20, snd_free           // bit n: slot n is free
    cbz x20, 3f
    rbit x0, x20
    clz x20, x0
    mov x0, x20
    bl snd_render
    mov x0, x20
    bl snd_post
    add x19, x19, #1
    b 1b
3:
    cbz x19, 4f
    dsb sy
    ldv x0, snd_tx_notify
    mov w1, #2
    strh w1, [x0]
4:
    isb
    mrs x21, cntvct_el0
    ldv x0, snd_posted
    cbz x0, 5f
    stv x21, snd_last, x1
    ldv x0, snd_running
    cbnz x0, 9f
    mov w0, #SND_R_START
    bl snd_command
    cbnz x0, 8f
    mov x0, #1
    stv x0, snd_running, x1
    leave
5:
    ldv x0, snd_running
    cbz x0, 9f
    ldv x0, snd_last
    mrs x1, cntfrq_el0
    add x0, x0, x1
    cmp x21, x0
    b.lo 9f
    mov w0, #SND_R_STOP
    bl snd_command
    cbnz x0, 8f
    stv xzr, snd_running, x1
9:
    leave
8:
    bl snd_give_up
    leave

// x0 = frames the notes would still fill, counted only up to SND_FRAMES or
// a little more. Clobbers x0-x6.
snd_ready:
    ldv x0, snd_left
    ldv x1, snd_active
    cmp x1, #0
    csel x0, x0, xzr, ne
    ldv x1, snd_head
    ldv x2, snd_tail
    address x3, snd_queue
    mov w5, #(SND_RATE / 1000)
1:
    cmp x0, #SND_FRAMES
    b.hs 2f
    cmp x1, x2
    b.eq 2f
    and x4, x1, #(SND_NOTES - 1)
    add x4, x3, x4, lsl #3
    ldr w6, [x4, #4]
    umaddl x0, w6, w5, x0
    add x1, x1, #1
    b 1b
2:
    ret

// The device misbehaved: reset it and carry on silently, in time.
snd_give_up:
    ldv x0, snd_common
    strb wzr, [x0, #20]
    dsb sy
    stv xzr, snd_driver, x0     // SND_NONE
    stv xzr, snd_posted, x0
    ldv x0, snd_active
    cbz x0, 1f
    ldv x0, snd_left
    mrs x1, cntfrq_el0
    mul x0, x0, x1
    mov x1, #SND_RATE
    udiv x0, x0, x1
    isb
    mrs x1, cntvct_el0
    add x0, x0, x1
    stv x0, snd_deadline, x1
1:
    ret

// Used transmit buffers become free. Returns x0 = 0, or 1 when the device
// broke the queue protocol.
snd_reclaim:
    ldv x9, snd_mem
    add x9, x9, #SND_TX_USED
    ldv x10, snd_tx_seen
    ldv x11, snd_free
    ldv x12, snd_posted
1:
    ldrh w1, [x9, #2]           // used.idx
    cmp w1, w10
    b.eq 8f
    dmb sy
    and x2, x10, #(SND_TX_SIZE - 1)
    add x3, x9, #4
    add x3, x3, x2, lsl #3
    ldr w4, [x3]                // the chain's first descriptor: 3 * slot
    mov w5, #3
    udiv w6, w4, w5
    msub w7, w6, w5, w4
    cbnz w7, 9f
    cmp w6, #SND_SLOTS
    b.hs 9f
    mov x7, #1
    lsl x7, x7, x6
    tst x11, x7
    b.ne 9f                     // returned twice
    orr x11, x11, x7
    sub x12, x12, #1
    add w10, w10, #1
    and w10, w10, #0xffff
    stv xzr, snd_stuck, x1
    b 1b
8:
    stv x10, snd_tx_seen, x1
    stv x11, snd_free, x1
    stv x12, snd_posted, x1
    mov x0, #0
    ret
9:
    mov x0, #1
    ret

// x0 = slot: publishes its chain (the caller notifies).
snd_post:
    mov x1, #1
    lsl x1, x1, x0
    ldv x2, snd_free
    bic x2, x2, x1
    stv x2, snd_free, x1
    ldv x2, snd_posted
    add x2, x2, #1
    stv x2, snd_posted, x1
    ldv x9, snd_mem
    add x9, x9, #SND_TX_AVAIL
    ldrh w3, [x9, #2]
    and x4, x3, #(SND_TX_SIZE - 1)
    add x5, x9, #4
    add x6, x0, x0, lsl #1
    strh w6, [x5, x4, lsl #1]
    dmb sy
    add w3, w3, #1
    strh w3, [x9, #2]
    ret

// x0 = slot: fills it with SND_FRAMES frames of the notes, then silence.
// The wave is a 32-bit phase; its top bit is the sign. The sample an edge
// falls in is weighted by where the edge is, which keeps high notes clean.
snd_render:
    enter
    ldv x19, snd_mem
    add x19, x19, #SND_DATA
    mov x1, #SND_SLOT_BYTES
    madd x19, x0, x1, x19
    mov x20, #SND_FRAMES
    ldv x21, snd_left
    ldv x22, snd_phase
    ldv x23, snd_step
    ldv x24, snd_active
1:
    cbz x24, 2f
    cbnz x21, 4f
2:
    bl snd_next
    mov x24, x0
    cbz x24, 7f
    mov x3, #(SND_RATE / 1000)
    umull x21, w2, w3
    lsl x23, x1, #32
    mov x3, #SND_RATE
    udiv x23, x23, x3
    cbnz x23, 4f
    mov x22, #0                 // silence: the next note starts afresh
4:
    mov w0, #0
    cbz x23, 6f
    add w22, w22, w23
    mov w0, #SND_LEVEL
    and w1, w22, #0x7fffffff    // phase since the last edge
    cmp w1, w23
    b.hs 5f
    lsl x2, x1, #1              // the edge is in this sample
    sub x2, x2, x23
    mul x2, x2, x0
    sdiv x0, x2, x23
5:
    tbz w22, #31, 6f
    neg w0, w0
6:
    and w0, w0, #0xffff
    orr w0, w0, w0, lsl #16     // left and right
    str w0, [x19], #4
    sub x21, x21, #1
    subs x20, x20, #1
    b.ne 1b
    cbnz x21, 9f                // a note that ends with the buffer is over
    mov x24, #0
    b 9f
7:
    mov x22, #0
8:
    str wzr, [x19], #4
    subs x20, x20, #1
    b.ne 8b
9:
    stv x21, snd_left, x0
    stv x22, snd_phase, x0
    stv x23, snd_step, x0
    stv x24, snd_active, x0
    leave

// ---------------------------------------------------------------------------
// Control queue: one request at a time.

// Waits (bounded) for the previous request. x0 = 0, or 1: the device did
// not answer, or refused it.
snd_command_wait:
    frame
    mov x0, #100
    bl vnet_deadline
    ldv x9, snd_mem
    ldv x10, snd_ctl_next
1:
    add x11, x9, #SND_CTL_USED
    ldrh w1, [x11, #2]
    cmp w1, w10, uxth
    b.eq 2f
    isb
    mrs x1, cntvct_el0
    cmp x1, x0
    b.hs 3f
    yield
    b 1b
2:
    dmb sy
    cbz x10, 21f                // nothing was ever asked
    ldr w1, [x9, #SND_RESP]
    mov w2, #SND_S_OK
    cmp w1, w2
    b.ne 3f
21:
    mov x0, #0
    unframe
3:
    mov x0, #1
    unframe

// w0 = PREPARE, START or STOP for the stream: sent without waiting for the
// answer, which the next command checks. x0 as snd_command_wait.
snd_command:
    frame
    str x0, [sp, #-16]!
    bl snd_command_wait
    ldr x3, [sp], #16
    cbnz x0, 1f
    ldv x9, snd_mem
    ldv x1, snd_stream
    add x2, x9, #SND_REQ
    stp w3, w1, [x2]
    mov x0, #8
    mov x1, #4
    bl snd_send
    mov x0, #0
1:
    unframe

// The request at SND_REQ: x0 = its bytes, x1 = response bytes.
snd_send:
    ldv x9, snd_mem
    add x2, x9, #SND_REQ
    str x2, [x9, #SND_CTL_DESC]
    str w0, [x9, #(SND_CTL_DESC + 8)]
    mov w3, #1                  // NEXT, next = 1
    movk w3, #1, lsl #16
    str w3, [x9, #(SND_CTL_DESC + 12)]
    add x2, x9, #SND_RESP
    str wzr, [x2]
    str x2, [x9, #(SND_CTL_DESC + 16)]
    str w1, [x9, #(SND_CTL_DESC + 24)]
    mov w3, #2                  // WRITE
    str w3, [x9, #(SND_CTL_DESC + 28)]
    ldv x10, snd_ctl_next
    and x3, x10, #(SND_CTL_SIZE - 1)
    add x4, x9, #SND_CTL_AVAIL
    add x5, x4, #4
    strh wzr, [x5, x3, lsl #1]
    add x10, x10, #1
    dmb sy
    strh w10, [x4, #2]
    stv x10, snd_ctl_next, x3
    dsb sy
    ldv x3, snd_ctl_notify
    strh wzr, [x3]
    ret

// ---------------------------------------------------------------------------
// Before ExitBootServices: find a virtio-sound function, as vnet_probe does.
snd_probe:
    enter
    ldv x2, plat_ecam
    cbz x2, 9f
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
    movz w3, #0x1af4            // modern virtio device 25
    movk w3, #0x1059, lsl #16
    cmp w2, w3
    b.ne 5f
    mov x0, x22
    bl snd_caps
    cbnz x0, 5f
    mov x0, #SND_PAGES
    bl plat_alloc_pages
    cbz x0, 9f
    stv x0, snd_mem, x2
    stv x22, snd_pci, x2
    leave
5:
    cbnz x21, 6f
    ldr w2, [x22]
    cmn w2, #1
    b.eq 7f                     // no function 0: no device
    ldrb w2, [x22, #14]
    tbz w2, #7, 7f              // not multi-function
6:
    add x21, x21, #1
    cmp x21, #8
    b.lo 3b
7:
    add x20, x20, #1
    cmp x20, #32
    b.lo 2b
    add x19, x19, #1
    b 1b
9:
    leave

// x0 = PCI config address: finds the common, notify and device windows.
// Returns x0 = 0 when all are there.
snd_caps:
    enter
    mov x19, x0
    stv xzr, snd_common, x2
    stv xzr, snd_notify, x2
    stv xzr, snd_device, x2
    ldrh w2, [x19, #6]
    tbz w2, #4, 9f
    ldrb w20, [x19, #0x34]
    mov x24, #48                // guard against a cyclic list
1:
    and x20, x20, #0xfc
    cbz x20, 4f
    subs x24, x24, #1
    b.eq 4f
    add x21, x19, x20
    ldrb w2, [x21]
    cmp w2, #0x09
    b.ne 3f
    ldrb w22, [x21, #3]         // cfg_type
    ldrb w0, [x21, #4]
    bl vio_bar
    cbz x0, 3f
    ldr w2, [x21, #8]
    add x0, x0, x2
    cmp x22, #1
    b.ne 2f
    stv x0, snd_common, x2
    b 3f
2:
    cmp x22, #2
    b.ne 21f
    stv x0, snd_notify, x2
    ldr w2, [x21, #16]
    stv x2, snd_notify_mul, x3
    b 3f
21:
    cmp x22, #4
    b.ne 3f
    stv x0, snd_device, x2
3:
    ldrb w20, [x21, #1]
    b 1b
4:
    ldv x2, snd_common
    cbz x2, 9f
    ldv x2, snd_notify
    cbz x2, 9f
    ldv x2, snd_device
    cbz x2, 9f
    mov x0, #0
    leave
9:
    mov x0, #1
    leave

// Start the device found by snd_probe, choose the first output stream
// that takes 48 kHz stereo S16 and prepare it. Any failure leaves
// snd_driver as it was (0).
snd_init:
    enter
    ldv x20, snd_mem
    cbz x20, 9f
    ldv x2, snd_pci
    ldrh w3, [x2, #4]
    orr w3, w3, #6              // memory space, bus master
    strh w3, [x2, #4]
    ldv x19, snd_common
    dsb sy
    strb wzr, [x19, #20]        // reset
    mov x0, #100
    bl vnet_deadline
1:
    ldrb w2, [x19, #20]
    cbz w2, 2f
    isb
    mrs x3, cntvct_el0
    cmp x3, x0
    b.hs 8f
    yield
    b 1b
2:
    mov w2, #3                  // ACKNOWLEDGE | DRIVER
    strb w2, [x19, #20]
    mov w2, #1
    str w2, [x19, #0]
    ldr w3, [x19, #4]
    tbz w3, #0, 8f              // VIRTIO_F_VERSION_1
    str wzr, [x19, #8]
    str wzr, [x19, #12]
    str w2, [x19, #8]
    str w2, [x19, #12]
    mov w2, #11                 // FEATURES_OK
    strb w2, [x19, #20]
    ldrb w2, [x19, #20]
    tbz w2, #3, 8f
    mov x0, x20
    mov x1, #(SND_PAGES * 4096)
    bl fat_zero_bytes
    mov w0, #0                  // control
    mov w1, #SND_CTL_SIZE
    add x2, x20, #SND_CTL_DESC
    add x3, x20, #SND_CTL_AVAIL
    add x4, x20, #SND_CTL_USED
    bl snd_queue_setup
    cbz x0, 8f
    stv x0, snd_ctl_notify, x2
    mov w0, #2                  // transmit
    mov w1, #SND_TX_SIZE
    add x2, x20, #SND_TX_DESC
    add x3, x20, #SND_TX_AVAIL
    add x4, x20, #SND_TX_USED
    bl snd_queue_setup
    cbz x0, 8f
    stv x0, snd_tx_notify, x2
    stv xzr, snd_ctl_next, x2
    stv xzr, snd_tx_seen, x2
    mov x2, #((1 << SND_SLOTS) - 1)
    stv x2, snd_free, x3
    // Slot n owns descriptors 3n (stream id), 3n+1 (samples), 3n+2 (status).
    add x2, x20, #SND_TX_DESC
    add x3, x20, #SND_XFER
    add x4, x20, #SND_DATA
    add x5, x20, #SND_STATUS
    mov w6, #1                  // next descriptor
3:
    str x3, [x2]
    mov w7, #4
    str w7, [x2, #8]
    mov w8, #1                  // NEXT
    strh w8, [x2, #12]
    strh w6, [x2, #14]
    add w6, w6, #1
    str x4, [x2, #16]
    mov w7, #SND_SLOT_BYTES
    str w7, [x2, #24]
    strh w8, [x2, #28]
    strh w6, [x2, #30]
    add w6, w6, #2
    str x5, [x2, #32]
    mov w7, #8
    str w7, [x2, #40]
    mov w8, #2                  // WRITE
    str w8, [x2, #44]
    add x2, x2, #48
    add x4, x4, #SND_SLOT_BYTES
    add x5, x5, #8
    cmp w6, #(3 * SND_SLOTS)
    b.lo 3b
    mov w2, #15                 // DRIVER_OK
    strb w2, [x19, #20]
    dsb sy
    // Which stream?
    ldv x2, snd_device
    ldr w21, [x2, #4]           // streams
    cbz w21, 8f
    mov w3, #SND_STREAMS
    cmp w21, w3
    csel w21, w21, w3, lo
    add x2, x20, #SND_REQ
    mov w3, #SND_R_INFO
    stp w3, wzr, [x2]
    mov w3, #32
    stp w21, w3, [x2, #8]
    mov x0, #16
    lsl x1, x21, #5
    add x1, x1, #4
    bl snd_send
    bl snd_command_wait
    cbnz x0, 8f
    mov x2, #0
    add x3, x20, #(SND_RESP + 4)
4:
    ldrb w4, [x3, #24]          // direction: 0 output
    cbnz w4, 5f
    ldr w4, [x3, #8]            // formats
    tbz w4, #SND_FMT_S16, 5f
    ldr w4, [x3, #16]           // rates
    tbz w4, #SND_RATE_48000, 5f
    ldrb w4, [x3, #25]          // channels_min
    cmp w4, #2
    b.hi 5f
    ldrb w4, [x3, #26]          // channels_max
    cmp w4, #2
    b.hs 6f
5:
    add x3, x3, #32
    add x2, x2, #1
    cmp x2, x21
    b.lo 4b
    b 8f
6:
    stv x2, snd_stream, x3
    str w2, [x20, #SND_XFER]
    add x3, x20, #SND_REQ
    mov w4, #SND_R_SET_PARAMS
    stp w4, w2, [x3]
    mov w4, #(SND_SLOTS * SND_SLOT_BYTES)
    mov w5, #SND_SLOT_BYTES
    stp w4, w5, [x3, #8]
    str wzr, [x3, #16]          // features
    movz w4, #(2 | SND_FMT_S16 << 8)
    movk w4, #SND_RATE_48000, lsl #16
    str w4, [x3, #20]
    mov x0, #24
    mov x1, #4
    bl snd_send
    mov w0, #SND_R_PREPARE
    bl snd_command
    cbnz x0, 8f
    bl snd_command_wait
    cbnz x0, 8f
    mov x0, #SND_VIRTIO
    stv x0, snd_driver, x1
    leave
8:
    strb wzr, [x19, #20]        // leave it reset: it must not DMA
9:
    leave

// w0 = queue, w1 = size, x2/x3/x4 = descriptors/avail/used, x19 = common
// config. Returns x0 = its notify address, or 0. No interrupts: we poll.
snd_queue_setup:
    strh w0, [x19, #22]
    ldrh w5, [x19, #24]
    cmp w5, w1
    b.lo 9f
    strh w1, [x19, #24]
    mov w5, #1
    strh w5, [x3]               // VIRTQ_AVAIL_F_NO_INTERRUPT
    str w2, [x19, #32]
    lsr x5, x2, #32
    str w5, [x19, #36]
    str w3, [x19, #40]
    lsr x5, x3, #32
    str w5, [x19, #44]
    str w4, [x19, #48]
    lsr x5, x4, #32
    str w5, [x19, #52]
    ldrh w5, [x19, #30]
    ldv x6, snd_notify_mul
    mul x5, x5, x6
    ldv x6, snd_notify
    add x0, x6, x5
    mov w5, #1
    strh w5, [x19, #28]
    ret
9:
    mov x0, #0
    ret

// ---------------------------------------------------------------------------
// Raspberry Pi. x0 = model (3 or 4), w1 = board revision code (mailbox).
// Only boards whose headphone jack hangs on GPIO 40/41 are touched: others
// wire those pins to something else (the Zero 2 W's wireless chip).
snd_pi_init:
    tbz w1, #23, 9f             // old-style revision: none of these
    ubfx w2, w1, #4, #8
    cmp x0, #4
    b.eq 1f
    movz x9, #(RPI3_PERI >> 16), lsl #16
    movz x10, #(SND_PI_PWM0 & 0xffff)
    movk x10, #(SND_PI_PWM0 >> 16), lsl #16
    mov w11, #2                 // 19.2 MHz / 2
    movz w12, #(9600000 & 0xffff)
    movk w12, #(9600000 >> 16), lsl #16
    cmp w2, #0x08               // 3B
    b.eq 2f
    cmp w2, #0x0d               // 3B+
    b.eq 2f
    cmp w2, #0x0e               // 3A+
    b.eq 2f
9:
    ret
1:
    movz x9, #(RPI4_PERI >> 16), lsl #16
    movz x10, #(SND_PI_PWM1 & 0xffff)
    movk x10, #(SND_PI_PWM1 >> 16), lsl #16
    mov w11, #6                 // 54 MHz / 6
    movz w12, #(9000000 & 0xffff)
    movk w12, #(9000000 >> 16), lsl #16
    cmp w2, #0x11               // 4B
    b.ne 9b
2:
    add x10, x9, x10
    str wzr, [x10]              // PWM off
    // Its clock: the oscillator, divided.
    movz x3, #(SND_PI_CM_PWMCTL & 0xffff)
    movk x3, #(SND_PI_CM_PWMCTL >> 16), lsl #16
    add x3, x9, x3
    movz w4, #0x5a00, lsl #16   // password
    add w5, w4, #1              // source 1, disabled
    str w5, [x3]
    dsb sy
    mov w6, #0x100000
3:
    ldr w7, [x3]
    tbz w7, #7, 4f              // BUSY clear
    subs w6, w6, #1
    b.ne 3b
    ret
4:
    orr w7, w4, w11, lsl #12
    str w7, [x3, #4]
    dsb sy
    add w5, w5, #0x10           // ENAB
    str w5, [x3]
    // Pins 40 and 41 to ALT0 (100b).
    movz x3, #(SND_PI_GPFSEL4 & 0xffff)
    movk x3, #(SND_PI_GPFSEL4 >> 16), lsl #16
    add x3, x9, x3
    ldr w4, [x3]
    bic w4, w4, #0x3f
    mov w5, #0x24
    orr w4, w4, w5
    str w4, [x3]
    dsb sy
    stv x12, snd_pwm_clock, x3
    stv x10, snd_pwm, x3
    mov x0, #SND_PWM
    stv x0, snd_driver, x1
    ret

// w0 = Hz, 0 off. Does nothing without the PWM. An eighth of each period is
// high: the jack takes the pin's full swing, and a half would be very loud.
// Clobbers x0-x3.
snd_pwm_tone:
    ldv x1, snd_pwm
    cbz x1, 9f
    cbz w0, 1f
    ldv x2, snd_pwm_clock
    udiv w2, w2, w0
    lsr w3, w2, #3
    str w2, [x1, #0x10]         // RNG1, DAT1
    str w3, [x1, #0x14]
    str w2, [x1, #0x20]         // RNG2, DAT2
    str w3, [x1, #0x24]
    dsb sy
    mov w0, #0x8181             // both channels on, mark:space mode
1:
    str w0, [x1]
    dsb sy
9:
    ret

.section .bss
.balign 8
snd_driver: .skip 8
snd_head: .skip 8               // free-running; tail - head notes wait
snd_tail: .skip 8
snd_active: .skip 8             // 1 while a note is being generated
snd_deadline: .skip 8           // when it ends (drivers 0 and 2)
snd_left: .skip 8               // its frames still to render (driver 1)
snd_phase: .skip 8
snd_step: .skip 8
snd_queue: .skip SND_NOTES * 8  // u32 Hz, u32 ms
snd_pci: .skip 8
snd_mem: .skip 8                // DMA area; 0 when no device was found
snd_common: .skip 8
snd_notify: .skip 8
snd_notify_mul: .skip 8
snd_device: .skip 8
snd_ctl_notify: .skip 8
snd_tx_notify: .skip 8
snd_ctl_next: .skip 8           // requests sent
snd_tx_seen: .skip 8            // used.idx consumed (16-bit)
snd_free: .skip 8               // free slots, one bit each
snd_posted: .skip 8             // slots the device holds
snd_stream: .skip 8
snd_running: .skip 8
snd_last: .skip 8               // when a slot was last in use
snd_stuck: .skip 8              // ticks without progress
snd_pwm: .skip 8                // PWM registers; 0 when not a Pi's jack
snd_pwm_clock: .skip 8
.section .text
