// SPDX-License-Identifier: MIT
// Native AArch64 port foundation for MS-DOS 4.0 src/DOS and COMMAND.
// UEFI supplies the platform console and storage; this is an application
// runtime, not yet the complete DOS kernel or an x86 binary emulator.

.macro frame
    stp x29, x30, [sp, #-16]!
    mov x29, sp
.endm
.macro unframe
    ldp x29, x30, [sp], #16
    ret
.endm
.macro address reg, name
    adrp \reg, \name
    add \reg, \reg, :lo12:\name
.endm

.section .text
.global efi_main
efi_main:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    address x2, image_handle
    str x0, [x2]
    address x2, system_table
    str x1, [x2]
    bl dbg_entry                // boot checkpoints (src/debug.S), if on
    address x1, system_table
    ldr x1, [x1]
    ldr x0, [x1, #96]            // EFI_BOOT_SERVICES
    address x2, boot_services
    str x0, [x2]
    ldr x3, [x0, #256]           // SetWatchdogTimer
    mov x0, #0
    mov x1, #0
    mov x2, #0
    mov x4, x3
    mov x3, #0
    blr x4
    bl filesystem_init
    bl dbg_mount
    bl drives_init
    bl search_init
    bl memory_init
    bl clock_init
    bl dos2_init
    bl env_init
    bl dbg_check_flag           // \DEBUG.ON turns boot checkpoints on
    bl platform_go_native
    address x0, dbg_msg_banner
    bl dbg_mark
    address x0, banner
    bl puts
    address x0, plat_firmware_message
.ifdef ROM_BUILD
    address x0, plat_rom_firmware_message
.endif
    adrp x1, platform_native
    ldr x1, [x1, :lo12:platform_native]
    cbz x1, 1f
    address x0, plat_native_message
    adrp x1, plat_disk_kind
    ldr x1, [x1, :lo12:plat_disk_kind]
    cbz x1, 1f
    address x0, plat_pi_message
    cmp x1, #2
    b.ne 1f
    address x0, plat_rom_native_message
    bl puts
    adrp x0, plat_uart
    ldr x0, [x0, :lo12:plat_uart]
    bl plat_print_hex
    address x0, plat_rom_native_end
1:
    bl puts
    adrp x1, platform_native
    ldr x1, [x1, :lo12:platform_native]
    cbz x1, 1f                  // firmware mode: nothing to report
    address x0, mmu_banner
    adrp x1, mmu_live
    ldr x1, [x1, :lo12:mmu_live]
    cbnz x1, 2f
    address x0, mmu_off_banner
2:
    bl puts
1:
    bl usb_boot                 // native mode: USB keyboard and disk
    bl fat_print_backend
    bl blk_init                 // native: further disks and partitions
    adrp x0, boot_read_only     // live system (CD/ISO): A: cannot be written,
    ldr x0, [x0, :lo12:boot_read_only]  // so the write self-test is skipped
    cbz x0, 2f
    address x0, live_message
.ifdef ROM_BUILD
    address x0, rom_message
.endif
    bl puts
    b 3f
2:
    address x0, dbg_msg_selftest
    bl dbg_mark
    bl selftest
    cbnz x0, boot_failed
3:
    address x0, dbg_msg_config
    bl dbg_mark
    bl config_process
    bl usb_mount                // the USB disk after the DEVICE= drives
    address x0, dbg_msg_command
    bl dbg_mark
    address x0, config_shell_program
    ldr x0, [x0]
    cbz x0, 1f
    bl config_start_shell       // SHELL= program instead of COMMAND
    b shell_loop
1:
    bl run_autoexec
shell_loop:
    bl shell_prompt
    address x0, command_buffer
    mov x1, #255
    bl read_line
    address x0, command_buffer  // % expansion is for batch files only
    bl shell_execute
    address x0, shell_exit_requested
    ldr x0, [x0]
    cbz x0, shell_loop
    b efi_exit
boot_failed:
    address x0, failed_message
    bl puts
    mov x0, #1
    b efi_return
efi_exit:
    mov x0, #0
efi_return:
    mov x19, x0
    bl fat_unmount
    adrp x1, platform_native
    ldr x1, [x1, :lo12:platform_native]
    cbz x1, 1f
    b plat_shutdown             // firmware is gone: power off instead
1:
    bl snd_shutdown
    mov x0, x19
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

// Adapted from GETSET.ASM $GET_VERSION: 4.00 and OEM/user identity.
// Segmented pointers and the compatibility fake-version state are absent.
dos_get_version:
    mov x0, #4
    mov x1, #0
    mov x2, #0                  // user number
    mov x3, #0xff               // Microsoft OEM identifier
    ret

dos_console_out:
    frame
    str x19, [sp, #-16]!
    and x19, x0, #255
    bl stdout_putc
    mov x0, x19
    mov x1, #0
    ldr x19, [sp], #16
    unframe

// CPMIO.ASM $Std_Con_String_Output, retaining DOS '$' termination.
dos_print_string:
    frame
    str x19, [sp, #-16]!
    mov x19, x0
1:
    ldrb w0, [x19], #1
    cmp w0, #'$'
    b.eq 2f
    cbz w0, 2f
    bl stdout_putc
    b 1b
2:
    mov x0, #0x24
    mov x1, #0
    ldr x19, [sp], #16
    unframe

// HANDLE.ASM-style native handles. Firmware protocol objects never escape
// through the DOS-facing API. Open mode is 0=read, 1=write, 2=read/write.
dos_open:
    mov x2, #0
    b open_common
dos_create:
    mov x3, #0x27              // read-only, hidden, system, archive
    bic x3, x1, x3
    cbnz x3, create_bad_attributes
    lsl x2, x1, #8
    orr x2, x2, #1
    mov x1, #2
    b open_common
// 6Ch create: x0 = path, x1 = attributes, x2 = open mode (its access and
// sharing apply to the new handle).
dos_create_mode:
    mov x3, #0x27
    bic x3, x1, x3
    cbnz x3, create_bad_attributes
    lsl x3, x1, #8
    orr x3, x3, #1
    mov x1, x2
    mov x2, x3
    b open_common
create_bad_attributes:
    mov x0, #1
    mov x1, #1
    ret
open_common:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    stp x23, x24, [sp, #-16]!
    stp x25, x26, [sp, #-16]!
    // Open mode byte: bits 0-2 access, 4-6 sharing, 7 not inherited.
    mov x9, #0xf7
    bics xzr, x1, x9
    b.ne open_bad_mode
    and x23, x1, #7
    cmp x23, #2
    b.hi open_bad_mode
    ubfx x25, x1, #4, #3
    cmp x25, #4
    b.hi open_bad_mode
    and x26, x1, #0x80
    mov x24, x2
    mov x19, x0
    address x20, handles
    mov x21, #5
1:
    ldr x0, [x20, x21, lsl #3]
    cbz x0, 2f
    add x21, x21, #1
    cmp x21, #32
    b.lo 1b
    mov x0, #4                  // too many open files
    b open_error
2:
    mov x0, x19
    bl dev_lookup
    cbnz x0, open_device
    bl sft_used                 // CONFIG.SYS FILES= bounds open files
    address x9, config_files
    ldr x9, [x9]
    cmp x0, x9
    mov x0, #4
    b.hs open_error
    mov x0, x19
    mov x1, x23
    mov x2, x25
    bl sft_check
    cbnz x1, open_error
    mov x0, x19
    bl path_to_utf16
    cbnz x1, open_path_error
    mov x2, x0
    bl canonical_root           // the root of the drive the path names
    mov x22, x0
    cbz x22, open_not_ready
    mov x0, x22
    add x1, x20, x21, lsl #3
    mov x3, #1                  // EFI_FILE_MODE_READ
    cbnz x24, 2f                // creating needs READ | WRITE
    cbz x23, 3f
2:
    mov x3, #3                  // READ | WRITE
3:
    cbz x24, 4f
    orr x3, x3, #0x8000000000000000  // EFI_FILE_MODE_CREATE
4:
    lsr x4, x24, #8
    ldr x5, [x22, #8]
    blr x5
    cbnz x0, open_not_found
    cbz x24, open_success
    // DOS create truncates an existing file to zero bytes, unlike EFI Open.
    ldr x0, [x20, x21, lsl #3]
    bl truncate_file
    cbz x0, open_success
    ldr x0, [x20, x21, lsl #3]
    ldr x3, [x0, #16]
    blr x3
    str xzr, [x20, x21, lsl #3]
    b open_denied
open_success:
    ldr x0, [x20, x21, lsl #3]
    bl get_file_info
    cbnz x0, open_reject_object
    ldr x2, [x1, #72]
    tbnz x2, #4, open_reject_object
    ldr x0, [x20, x21, lsl #3]
    mov x1, x23
    mov x2, x25
    bl sft_register
open_install_mode:
    address x3, handle_modes
    orr w4, w23, w26
    strb w4, [x3, x21]
    mov x0, x21
    mov x1, #0
    b open_return
open_device:
    str x0, [x20, x21, lsl #3]
    b open_install_mode
open_reject_object:
    ldr x0, [x20, x21, lsl #3]
    ldr x3, [x0, #16]
    blr x3
    str xzr, [x20, x21, lsl #3]
    b open_denied
open_not_found:
    bl efi_path_error_to_dos
    b open_error
open_path_error:
    b open_error
open_not_ready:
    mov x0, #21
    b open_error
open_bad_mode:
    mov x0, #12                 // invalid access code
    b open_error
open_denied:
    mov x0, #5
open_error:
    mov x1, #1
open_return:
    ldp x25, x26, [sp], #16
    ldp x23, x24, [sp], #16
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

truncate_file:
    frame
    str x19, [sp, #-16]!
    mov x19, x0
    sub sp, sp, #16
    mov x2, #1024
    str x2, [sp]
    mov x2, sp
    address x1, file_info_guid
    address x3, file_info_buffer
    ldr x4, [x19, #64]
    blr x4
    cbnz x0, truncate_return
    address x3, file_info_buffer
    str xzr, [x3, #8]           // FileSize
    ldr x2, [x3]                // Size of EFI_FILE_INFO
    mov x0, x19
    address x1, file_info_guid
    ldr x4, [x19, #72]
    blr x4
truncate_return:
    add sp, sp, #16
    ldr x19, [sp], #16
    unframe

file_handle:
    cmp x0, #32
    b.hs 1f
    address x3, handles
    ldr x0, [x3, x0, lsl #3]
    cbz x0, 1f
    ret
1:
    mov x0, #0
    ret
dos_close:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    bl file_handle
    cbz x0, close_bad_handle
    mov x20, x0
    // Duplicates share the same object and position. Close it only when the
    // final native handle reference is released.
    address x3, handles
    mov x4, #0
1:
    cmp x4, x19
    b.eq 2f
    ldr x5, [x3, x4, lsl #3]
    cmp x5, x0
    b.eq close_release
2:
    add x4, x4, #1
    cmp x4, #32
    b.lo 1b
    bl parent_references_file
    cbnz x1, close_release
    mov x0, x20
    ldr x3, [x0, #16]
    blr x3
    cbnz x0, close_bad_handle
    mov x0, x20
    bl sft_release
close_release:
    address x3, handles
    str xzr, [x3, x19, lsl #3]
    mov x1, #0
    b close_return
close_bad_handle:
    mov x0, #6
    mov x1, #1
close_return:
    ldp x19, x20, [sp], #16
    unframe
dos_read:
    cbnz x0, read_file_handle
    address x3, handles
    ldr x3, [x3]
    cbz x3, read_console_handle
read_file_handle:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x19, x1                 // destination
    mov x20, x2                 // length
    cmp x0, #32
    b.hs read_bad_handle
    address x3, handle_modes
    ldrb w4, [x3, x0]
    and w4, w4, #3
    bl file_handle
    cbz x0, read_bad_handle
    cmp w4, #1
    b.eq read_access_error
    mov x21, x0
    bl dev_id_of
    cmn x0, #1
    b.ne read_device
    mov x0, x21
    sub sp, sp, #16
    mov x1, sp
    ldr x3, [x0, #48]
    blr x3
    ldr x22, [sp]
    add sp, sp, #16
    cbnz x0, read_device_error
    mov x1, x22
    mov x2, x20
    mov x0, x21
    bl lock_check
    cbnz x0, read_error
    mov x0, x21
    bl get_file_info
    cbnz x0, read_device_error
    ldr x2, [x1, #8]
    cmp x22, x2
    b.hs read_at_eof
    sub x2, x2, x22
    cmp x20, x2
    csel x20, x20, x2, lo
    mov x0, x21
    sub sp, sp, #16
    str x20, [sp]
    mov x1, sp
    mov x2, x19
    ldr x3, [x0, #32]
    blr x3
    ldr x2, [sp]
    add sp, sp, #16
    cbnz x0, read_device_error
    mov x0, x2
    mov x1, #0
    b read_return
read_at_eof:
    mov x0, #0
    mov x1, #0
    b read_return
read_device:
    mov x0, x21
    mov x1, x19
    mov x2, x20
    bl dev_read
    b read_return
read_bad_handle:
    mov x0, #6
    b read_error
read_device_error:
    bl efi_error_to_dos
    b read_error
read_access_error:
    mov x0, #5
read_error:
    mov x1, #1
read_return:
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

dos_write:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x19, x1
    mov x20, x2
    cmp x0, #1
    b.eq write_standard
    cmp x0, #2
    b.eq write_standard
    b write_file_handle
write_standard:
    address x3, handles
    ldr x3, [x3, x0, lsl #3]
    cbz x3, write_console
write_file_handle:
    cmp x0, #32
    b.hs write_bad_handle
    address x3, handle_modes
    ldrb w4, [x3, x0]
    and w4, w4, #3
    bl file_handle
    cbz x0, write_bad_handle
    cbz w4, write_access_error
    mov x21, x0
    bl dev_id_of
    cmn x0, #1
    b.ne write_device
    sub sp, sp, #16
    mov x0, x21
    mov x1, sp
    ldr x3, [x0, #48]           // GetPosition for the lock check
    blr x3
    ldr x1, [sp]
    add sp, sp, #16
    cbnz x0, write_device_error
    mov x0, x21
    mov x2, x20
    bl lock_check
    cbnz x0, write_error
    mov x0, x21
    cbz x20, write_truncate
    sub sp, sp, #16
    str x20, [sp]
    mov x1, sp
    mov x2, x19
    ldr x3, [x0, #40]
    blr x3
    ldr x20, [sp]
    add sp, sp, #16
    cbnz x0, write_device_error
    mov x0, x21
    ldr x3, [x0, #80]           // Flush before reporting successful persistence
    blr x3
    cbnz x0, write_device_error
    mov x0, x20
    mov x1, #0
    b write_return
write_device:
    mov x0, x21
    mov x1, x19
    mov x2, x20
    bl dev_write
    b write_return
write_console:
    address x0, process_frames
    ldr x0, [x0]
    cbz x0, 3f
    bl ctrl_c_poll              // output to the console checks for Ctrl-C
3:
    mov x21, #0
1:
    cmp x21, x20
    b.hs 2f
    ldrb w0, [x19, x21]
    bl putc
    add x21, x21, #1
    b 1b
2:
    mov x0, x20
    mov x1, #0
    b write_return
write_bad_handle:
    mov x0, #6
    b write_error
write_truncate:
    sub sp, sp, #16
    mov x1, sp
    ldr x3, [x0, #48]
    blr x3
    ldr x1, [sp]
    add sp, sp, #16
    cbnz x0, write_device_error
    mov x0, x21
    bl resize_file
    cbnz x0, write_device_error
    mov x0, x21
    ldr x3, [x0, #80]
    blr x3
    cbnz x0, write_device_error
    mov x0, #0
    mov x1, #0
    b write_return
write_device_error:
    bl efi_error_to_dos
    b write_error
write_access_error:
    mov x0, #5
write_error:
    mov x1, #1
write_return:
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

dos_delete:
    frame
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    bl dev_lookup
    cbnz x0, delete_denied      // devices cannot be deleted
    mov x0, x19
    bl sft_path_open
    cbnz x0, delete_denied      // SHARE refuses to delete an open file
    mov x0, x19
    mov x1, #2
    bl dos_open
    cbnz x1, delete_return
    mov x19, x0
    bl file_handle
    mov x20, x0
    ldr x3, [x0, #24]           // Delete also closes the EFI handle
    blr x3
    address x3, handles
    str xzr, [x3, x19, lsl #3]
    mov x19, x0
    mov x0, x20
    bl sft_release
    cbnz x19, delete_denied
    mov x0, #0
    mov x1, #0
    b delete_return
delete_denied:
    mov x0, #5
    mov x1, #1
delete_return:
    ldp x19, x20, [sp], #16
    unframe

// Prefer the native FAT driver; firmware SimpleFileSystem is the fallback.
filesystem_init:
    frame
    str x19, [sp, #-16]!
.ifdef ROM_BUILD
    bl fat_mount_rom            // A: is the ROM disk; no firmware fallback
    b fs_return
.endif
    bl fat_mount
    cbz x0, fs_return
    address x19, boot_services
    ldr x19, [x19]
    address x0, image_handle
    ldr x0, [x0]
    address x1, loaded_image_guid
    address x2, protocol_result
    ldr x3, [x19, #152]          // HandleProtocol
    blr x3
    cbnz x0, fs_return
    address x0, protocol_result
    ldr x0, [x0]
    ldr x0, [x0, #24]           // LoadedImage.DeviceHandle
    address x1, simple_fs_guid
    address x2, protocol_result
    ldr x3, [x19, #152]
    blr x3
    cbnz x0, fs_return
    address x0, protocol_result
    ldr x0, [x0]
    address x1, root_directory
    ldr x3, [x0, #8]            // OpenVolume
    blr x3
fs_return:
    ldr x19, [sp], #16
    unframe

// Firmware console backend. All stacks remain 16-byte aligned (AAPCS64).
// w0 = byte. A DEVICE= driver that took over CON (ANSI.SYS) sees every
// console byte; its own output goes straight to the UART (see con_busy).
putc:
    cmp w0, #7                  // BEL: the speaker (src/sound.S)
    b.eq snd_putc_bell
putc_raw:                       // the same for AUX, where 07h is data
    address x9, dev_objects
    ldr x9, [x9, #DEV_DRV_WRITE]
    cbz x9, plat_putc
    address x10, con_busy
    ldr x11, [x10]
    cbnz x11, plat_putc
    frame
    sub sp, sp, #16
    mov x11, #1
    str x11, [x10]
    strb w0, [sp]
    mov x0, sp
    mov x1, #1
    blr x9
    address x10, con_busy
    str xzr, [x10]
    add sp, sp, #16
    unframe
puts:
    frame
    mov x1, x0
    mov x2, #0
1:
    ldrb w3, [x1, x2]
    cbz w3, 2f
    add x2, x2, #1
    b 1b
2:
    mov x0, #1
    bl dos_write
    unframe
stdout_putc:
    frame
    sub sp, sp, #16
    strb w0, [sp]
    mov x0, #1
    mov x1, sp
    mov x2, #1
    bl dos_write
    add sp, sp, #16
    unframe
read_key:
    frame
    stp x19, x20, [sp, #-16]!
    sub sp, sp, #32
    address x0, con_direct
    ldr x0, [x0]
    cbnz x0, read_key_pending
    address x0, handles
    ldr x0, [x0]
    cbz x0, read_key_pending
    address x1, dev_objects
    cmp x0, x1
    b.eq read_key_pending       // stdin is CON itself
    add x1, x1, #(DEV_AUX * DEV_OBJ_SIZE)
    cmp x0, x1                  // or AUX (CTTY AUX), the same UART
    b.eq read_key_pending
    mov x0, #0
    mov x1, sp
    mov x2, #1
    bl dos_read
    cbnz x1, read_key_file_eof
    cbz x0, read_key_file_eof
    ldrb w0, [sp]
    b read_key_return
read_key_file_eof:
    mov x0, #26
    b read_key_return
read_key_pending:
    address x0, pending_key
    ldr x1, [x0]
    cbz x1, read_key_firmware
    str xzr, [x0]
    mov x0, x1
    b read_key_return
read_key_firmware:
    bl con_read_key
    cmp x0, #3
    b.ne read_key_return
    address x1, process_frames
    ldr x1, [x1]
    cbz x1, read_key_return     // the shell handles ^C itself
    bl ctrl_c_raise             // returns only if vector 23h continues
    b read_key_pending
read_key_return:
    add sp, sp, #32
    ldp x19, x20, [sp], #16
    unframe
read_line:
    frame
    stp x19, x20, [sp, #-16]!
    stp x21, x22, [sp, #-16]!
    mov x19, x0
    mov x20, x1
    mov x21, #0
    mov x22, #0
1:
    bl read_key
    cmp w0, #26
    b.eq read_line_eof
    cmp w0, #3
    b.eq read_line_cancel
    cmp w0, #13
    b.eq 4f
    cmp w0, #10
    b.eq 4f
    cmp w0, #8
    b.eq 3f
    cmp w0, #127
    b.eq 3f
    cmp w0, #32
    b.lo 1b
    cmp w0, #126
    b.hi 1b
    cmp x21, x20
    b.hs 1b
    strb w0, [x19, x21]
    add x21, x21, #1
    bl stdout_putc
    b 1b
read_line_eof:
    address x9, read_line_dos
    ldrb w9, [x9]
    cbnz w9, 6f
    mov x22, #1
    b 4f
6:                                  // 0Ah keeps ^Z as a character and shows it
    cmp x21, x20
    b.hs 1b
    mov w0, #26
    strb w0, [x19, x21]
    add x21, x21, #1
    address x0, ctrl_z_mark
    bl puts
    b 1b
read_line_cancel:               // ^C discards the line, as COMMAND does
    address x0, ctrl_c_mark
    bl puts
    mov x21, #0
3:
    cbz x21, 1b
    sub x21, x21, #1
    address x0, erase_char
    bl puts
    b 1b
4:
    strb wzr, [x19, x21]
    address x0, newline
    address x9, read_line_dos       // 0Ah echoes only the carriage return
    ldrb w10, [x9]
    strb wzr, [x9]
    cbz w10, 5f
    address x0, carriage_return
5:
    bl puts
    mov x0, x21
    mov x2, x22
    ldp x21, x22, [sp], #16
    ldp x19, x20, [sp], #16
    unframe

split_command:
1:
    ldrb w1, [x0]
    cbz w1, 4f
    cmp w1, #' '
    b.eq 3f
    cmp w1, #'a'
    b.lo 2f
    cmp w1, #'z'
    b.hi 2f
    sub w1, w1, #32
    strb w1, [x0]
2:
    add x0, x0, #1
    b 1b
3:
    strb wzr, [x0], #1
    ldrb w1, [x0]
    cmp w1, #' '
    b.eq 3b
4:
    ret
strcmp:
1:
    ldrb w2, [x0], #1
    ldrb w3, [x1], #1
    cmp w2, w3
    b.ne 2f
    cbnz w2, 1b
2:
    sub w0, w2, w3
    ret
path_to_utf16:
    frame
    address x1, canonical_buffer
    bl canonicalize_path
    cbnz x1, path_utf16_return
    // Wildcards name no single file: DOS reports file (2) or path (3) not
    // found rather than letting firmware call the name invalid.
    mov x9, x0
    mov x10, #0
5:
    ldrb w2, [x9], #1
    cbz w2, 7f
    cmp w2, #'\\'
    b.ne 6f
    cbz x10, 5b
    mov x0, #3
    mov x1, #1
    b path_utf16_return
6:
    cmp w2, #'*'
    b.eq 61f
    cmp w2, #'?'
    b.ne 5b
61:
    mov x10, #1
    b 5b
7:
    cbz x10, 8f
    mov x0, #2
    mov x1, #1
    b path_utf16_return
8:
    address x1, path_buffer
    mov x2, x1
    mov x3, #255
1:
    ldrb w4, [x0], #1
    cmp w4, #'/'
    b.ne 2f
    mov w4, #'\\'
2:
    strh w4, [x1], #2
    cbz w4, 3f
    subs x3, x3, #1
    b.ne 1b
    strh wzr, [x1]
3:
    mov x0, x2
    mov x1, #0
path_utf16_return:
    unframe

cmd_help:
    address x0, help_message
    b puts
cmd_ver:
    address x0, version_message
    b puts
cmd_cls:
    b plat_clear_screen
cmd_exit:
    b shell_exit
cmd_type:
    frame
    str x19, [sp, #-16]!
    bl next_word
    mov x1, #0
    mov w8, #0x3d
    bl dos_call
    cbnz x1, type_error
    mov x19, x0
1:
    mov x0, x19
    address x1, io_buffer
    mov x2, #512
    mov w8, #0x3f
    bl dos_call
    cbnz x1, type_read_error
    cbz x0, type_close
    mov x2, x0
    address x1, io_buffer
    mov x0, #1
    bl dos_write
    b 1b
type_read_error:
    address x0, file_error
    bl puts
type_close:
    mov x0, x19
    mov w8, #0x3e
    bl dos_call
    address x0, newline
    bl puts
    b type_return
type_error:
    address x0, file_error
    bl puts
type_return:
    ldr x19, [sp], #16
    unframe
cmd_selftest:
    b selftest
// Actual API/read checks, not just reaching a prompt.
selftest:
    frame
    stp x19, x20, [sp, #-16]!
    address x0, current_directory
    address x1, selftest_saved_cwd
    bl copy_cstring
    address x0, root_path
    bl dos_chdir
    cbnz x1, selftest_failed
    bl api_selftest
    cbnz x0, selftest_failed
    mov w8, #0x30
    bl dos_call
    cbnz x1, selftest_failed
    cmp x0, #4
    b.ne selftest_failed
    address x0, dos_string_message
    mov w8, #0x09
    bl dos_call
    cbnz x1, selftest_failed
    cmp x0, #0x24
    b.ne selftest_failed
    mov w8, #0xff
    bl dos_call
    cmp x1, #1
    b.ne selftest_failed
    mov x0, #64
    mov w8, #0x48
    bl dos_call
    cbnz x1, selftest_failed
    cbz x0, selftest_failed
    mov w8, #0x49
    bl dos_call
    cbnz x1, selftest_failed
    address x0, test_filename
    mov x1, #0
    mov w8, #0x3d
    bl dos_call
    cbnz x1, selftest_failed
    mov x19, x0
    address x1, io_buffer
    mov x2, #64
    mov w8, #0x3f
    bl dos_call
    cbnz x1, selftest_close_fail
    cmp x0, #16
    b.ne selftest_close_fail
    address x0, io_buffer
    address x1, test_contents
    mov x20, #16
1:
    ldrb w2, [x0], #1
    ldrb w3, [x1], #1
    cmp w2, w3
    b.ne selftest_close_fail
    subs x20, x20, #1
    b.ne 1b
    mov x0, x19
    mov w8, #0x3e
    bl dos_call
    cbnz x1, selftest_failed
    // Use a dedicated scratch name. This self-test changes only that file.
    address x0, write_filename
    mov x1, #0
    mov w8, #0x3d
    bl dos_call
    cbnz x1, selftest_create
    mov w8, #0x3e
    bl dos_call
    b selftest_failed            // Preserve an existing reserved scratch file.
selftest_create:
    cmp x0, #2
    b.ne selftest_failed
    address x0, write_filename
    mov x1, #0
    mov w8, #0x3c
    bl dos_call
    cbnz x1, selftest_failed
    mov x19, x0
    address x1, test_contents
    mov x2, #16
    mov w8, #0x40
    bl dos_call
    cbnz x1, selftest_close_fail
    cmp x0, #16
    b.ne selftest_close_fail
    mov x0, x19
    mov w8, #0x3e
    bl dos_call
    cbnz x1, selftest_failed
    address x0, write_filename
    mov x1, #0
    mov w8, #0x3d
    bl dos_call
    cbnz x1, selftest_failed
    mov x19, x0
    address x1, io_buffer
    mov x2, #64
    mov w8, #0x3f
    bl dos_call
    cbnz x1, selftest_close_fail
    cmp x0, #16
    b.ne selftest_close_fail
    address x0, io_buffer
    address x1, test_contents
    mov x20, #16
2:
    ldrb w2, [x0], #1
    ldrb w3, [x1], #1
    cmp w2, w3
    b.ne selftest_close_fail
    subs x20, x20, #1
    b.ne 2b
    mov x0, x19
    mov w8, #0x3e
    bl dos_call
    cbnz x1, selftest_failed
    address x0, write_filename
    mov w8, #0x41
    bl dos_call
    cbnz x1, selftest_failed
    address x0, write_filename
    mov x1, #0
    mov w8, #0x3d
    bl dos_call
    cmp x1, #1
    b.ne selftest_failed
    address x0, passed_message
    bl puts
    mov x0, #0
    b selftest_return
selftest_close_fail:
    mov x0, x19
    mov w8, #0x3e
    bl dos_call
selftest_failed:
    address x0, failed_message
    bl puts
    mov x0, #1
selftest_return:
    mov x20, x0
    address x0, selftest_saved_cwd
    bl dos_chdir
    cbz x1, 1f
    mov x20, #1
1:
    mov x0, x20
    ldp x19, x20, [sp], #16
    unframe

.section .rodata
.balign 8
loaded_image_guid:
    .long 0x5b1b31a1
    .short 0x9562, 0x11d2
    .byte 0x8e,0x3f,0x00,0xa0,0xc9,0x69,0x72,0x3b
simple_fs_guid:
    .long 0x964e5b22
    .short 0x6459, 0x11d2
    .byte 0x8e,0x39,0x00,0xa0,0xc9,0x69,0x72,0x3b
file_info_guid:
    .long 0x09576e92
    .short 0x6d3f, 0x11d2
    .byte 0x8e,0x39,0x00,0xa0,0xc9,0x69,0x72,0x3b
commands:
    .long name_help - ., cmd_help - (. - 4)
    .long name_ver - ., cmd_ver - (. - 4)
    .long name_echo - ., cmd_echo - (. - 4)
    .long name_cls - ., cmd_cls - (. - 4)
    .long name_type - ., cmd_type - (. - 4)
    .long name_dir - ., cmd_dir - (. - 4)
    .long name_del - ., cmd_del - (. - 4)
    .long name_cd - ., cmd_cd - (. - 4)
    .long name_chdir - ., cmd_cd - (. - 4)
    .long name_md - ., cmd_md - (. - 4)
    .long name_mkdir - ., cmd_md - (. - 4)
    .long name_rd - ., cmd_rd - (. - 4)
    .long name_rmdir - ., cmd_rd - (. - 4)
    .long name_copy - ., cmd_copy - (. - 4)
    .long name_ren - ., cmd_ren - (. - 4)
    .long name_rename - ., cmd_ren - (. - 4)
    .long name_rem - ., cmd_rem - (. - 4)
    .long name_call - ., cmd_call - (. - 4)
    .long name_goto - ., cmd_goto - (. - 4)
    .long name_if - ., cmd_if - (. - 4)
    .long name_date - ., cmd_date - (. - 4)
    .long name_time - ., cmd_time - (. - 4)
    .long name_selftest - ., cmd_selftest - (. - 4)
    .long name_exit - ., cmd_exit - (. - 4)
    .long name_set - ., cmd_set - (. - 4)
    .long name_path - ., cmd_path - (. - 4)
    .long name_prompt - ., cmd_prompt - (. - 4)
    .long name_for - ., cmd_for - (. - 4)
    .long name_shift - ., cmd_shift - (. - 4)
    .long name_vol - ., cmd_vol - (. - 4)
    .long name_verify - ., cmd_verify - (. - 4)
    .long name_break - ., cmd_break - (. - 4)
    .long name_ctty - ., cmd_ctty - (. - 4)
    .long name_pause - ., cmd_pause - (. - 4)
    .long name_chcp - ., cmd_chcp - (. - 4)
    .long name_truename - ., cmd_truename - (. - 4)
    .long name_erase - ., cmd_del - (. - 4)
    .long 0, 0
name_help: .asciz "HELP"
name_ver: .asciz "VER"
name_echo: .asciz "ECHO"
name_cls: .asciz "CLS"
name_type: .asciz "TYPE"
name_dir: .asciz "DIR"
name_del: .asciz "DEL"
name_cd: .asciz "CD"
name_chdir: .asciz "CHDIR"
name_md: .asciz "MD"
name_mkdir: .asciz "MKDIR"
name_rd: .asciz "RD"
name_rmdir: .asciz "RMDIR"
name_copy: .asciz "COPY"
name_ren: .asciz "REN"
name_rename: .asciz "RENAME"
name_rem: .asciz "REM"
name_call: .asciz "CALL"
name_goto: .asciz "GOTO"
name_if: .asciz "IF"
name_date: .asciz "DATE"
name_time: .asciz "TIME"
name_selftest: .asciz "SELFTEST"
name_exit: .asciz "EXIT"
name_set: .asciz "SET"
name_path: .asciz "PATH"
name_prompt: .asciz "PROMPT"
name_for: .asciz "FOR"
name_shift: .asciz "SHIFT"
name_vol: .asciz "VOL"
name_verify: .asciz "VERIFY"
name_break: .asciz "BREAK"
name_ctty: .asciz "CTTY"
name_pause: .asciz "PAUSE"
name_chcp: .asciz "CHCP"
name_truename: .asciz "TRUENAME"
name_erase: .asciz "ERASE"
banner: .asciz "\r\nARM DOS 4.0 for AArch64 (MS-DOS 4.0 compatible)\r\nNative ARM64 assembly. x86 programs do not run.\r\n"
prompt: .asciz "A:\\> "
newline: .asciz "\r\n"
carriage_return: .asciz "\r"
erase_char: .asciz "\b \b"
ctrl_c_mark: .asciz "^C"
unknown_message: .asciz "Bad command or file name\r\n"
help_message: .asciz "HELP VER ECHO CLS DIR TYPE DEL ERASE CD MD RD COPY REN DATE TIME VOL\r\nSET PATH PROMPT FOR SHIFT REM CALL GOTO IF PAUSE VERIFY BREAK CTTY CHCP TRUENAME\r\nSELFTEST EXIT. Native ARM64 EXE and BAT files; quote paths containing spaces.\r\nRedirection: < input, > output, >> append, | pipe. A: is the boot volume.\r\n"
live_message: .asciz "Live system: drive A: is read-only, and files on RAM disks last until\r\npower-off. Run INSTALL to put ARM DOS on a writable disk.\r\n"
rom_message: .asciz "ROM system: drive A: is built in and read-only; B: is a RAM disk whose\r\nfiles last until power-off.\r\n"
version_message: .asciz "ARM DOS Version 4.00 (AArch64), MS-DOS 4.00 API\r\n"
passed_message: .asciz "SELFTEST PASS: file/FCB APIs, directories/search, memory, clock, native processes.\r\n"
failed_message: .asciz "SELFTEST FAIL\r\n"
file_error: .asciz "File/device error.\r\n"
test_filename: .asciz "\\ARMTEST.TXT"
root_path: .asciz "\\"
write_filename: .asciz "\\ARMCHK.TMP"
test_contents: .ascii "ARM64 FAT read\r\n"
dos_string_message: .asciz "DOS string service OK\r\n$"

.ifdef ROM_BUILD
// The ROM disk (tools/romdisk.py): drive A:, a FAT12 image served from
// memory by fat_mount_rom. The Makefile puts armdos-romdisk.img on the
// include path.
.section .rodata
.balign 4096
.global rom_disk
rom_disk:
.incbin "armdos-romdisk.img"
.balign 512
.global rom_disk_end
rom_disk_end:
.endif

.section .bss
.balign 16
image_handle: .skip 8
system_table: .skip 8
boot_services: .skip 8
root_directory: .skip 8
protocol_result: .skip 8
pool_result: .skip 8
handles: .skip 256
handle_modes: .skip 32
command_buffer: .skip 256
path_buffer: .skip 512
io_buffer: .skip 528
file_info_buffer: .skip 1024
selftest_saved_cwd: .skip 256

.include "src/files.S"
.include "src/drives.S"
.include "src/fat.S"
.include "src/disks.S"
.include "src/blk.S"
.include "src/platform.S"
.include "src/irq.S"
.include "src/mmu.S"
.include "src/el0.S"
.include "src/usercheck.S"
.include "src/sdhci.S"
.include "src/rpi.S"
.include "src/vnet.S"
.include "src/sound.S"
.include "src/usb.S"
.include "src/xhci.S"
.include "src/bcm2711_pcie.S"
.include "src/dwc2.S"
.include "src/dbguart.S"
.include "src/debug.S"
.include "src/fbcon.S"
.include "src/api_test.S"
.include "src/search.S"

.include "src/shell.S"

.include "src/memory.S"
.include "src/process.S"
.include "src/console.S"
.include "src/batch.S"
.include "src/redirect.S"
.include "src/clock.S"
.include "src/fcb.S"
.include "src/misc.S"
.include "src/dispatch.S"
.include "src/devices.S"
.include "src/mode.S"
.include "src/print.S"
.include "src/share.S"
.include "src/nls.S"
.include "src/disk.S"
.include "src/dos3.S"
.include "src/append.S"
.include "src/env.S"
.include "src/cmd2.S"
.include "src/cmd3.S"
.include "src/config.S"
