# ARM DOS (MS-DOS 4.0 on AArch64): definition of done and status

This file is the checklist for "the port is finished". Each milestone lands
with tests that run in CI-style `make` targets (`smoke`, `validate`,
`fat-test`, and later ones listed below).

MS-DOS 4.0 is an 8086 operating system for IBM PC hardware. Porting it to
AArch64 means re-implementing its kernel, shell, drivers and utilities as
native ARM64 code with the same behaviour, on-disk formats and commands. It
does **not** mean running original x86 `.COM`/`.EXE` binaries; that would need
a CPU emulator and is tracked separately as an optional milestone.

## Milestones

| # | Milestone | Status |
|---|-----------|--------|
| 1 | Native FAT12/16/32 filesystem (`src/fat.S`) | Done |
| 2 | Standalone kernel: leave UEFI (`ExitBootServices`), own exception vectors, PL011 console, virtio-blk disk, own PE32+ program loader and memory arena; firmware mode kept only as a fallback for boards without native drivers | Done (QEMU `virt`; `make smoke`, `make smoke-firmware`). Multi-disk block layer (`src/blk.S`): further FAT partitions on the boot disk and on every other virtio-blk disk (MBR, extended, GPT) mount as C:, D:, ...; `disk_register` takes other backends; E0h disk services and `INSTALL` work natively (multi-disk session in `make smoke`). Native mode on `virt` is interrupt driven (`src/irq.S`: GICv2/GICv3 from the ACPI MADT, 100 Hz EL1 virtual timer, PL011 receive ring): Ctrl-C with BREAK ON stops programs in tight loops without DOS calls; tick hooks for drivers (`TICKDRV.SYS` checks them). The Pi 3 keeps a polled console and has no tick |
| 3 | Complete DOS function set (INT 21h equivalents 00h–6Ch in the native ABI, including FCB, IOCTL, sharing/locking, extended open, NLS queries) | Done (`DOSTEST.EXE` in `make smoke`; dispatch table checked by `make unit`) |
| 4 | COMMAND parity: pipes, `FOR`, `SET`, `SHIFT`, `PATH`, `PROMPT`, `VOL`, `VERIFY`, `BREAK`, `CTTY`, wildcard `COPY`/`DEL`/`REN`, `DIR` switches, environment, `AUTOEXEC.BAT` | Done (`FEATURES.BAT`, `AUTOEXEC.BAT` and COMMAND checks in `make smoke`) |
| 5 | `CONFIG.SYS`: `FILES`, `BUFFERS`, `SHELL`, `DEVICE` (native drivers), `BREAK`, `COUNTRY`, `LASTDRIVE` | Done (`CONFIG.SYS` fixture with `TESTDRV.SYS` in `make smoke`; also `INSTALL`, `FCBS`, `STACKS`) |
| 6 | Portable utilities from MS-DOS 4.0 `src/CMD` as native programs: ATTRIB, CHKDSK, COMP, EDLIN, FC, FIND, FORMAT, LABEL, MEM, MORE, REPLACE, SORT, SUBST, SYS, TREE, XCOPY, plus BACKUP/RESTORE, APPEND, ASSIGN, JOIN, RECOVER, DISKCOPY/DISKCOMP, MODE (serial, printer, console and code page parts; kernel extension `E3h`), PRINT (background spooler in the kernel, `src/print.S`, extension `E4h`); ARM BASIC (`BASIC.EXE`, a new native interpreter in place of the x86 GW-BASIC) | Done (each is `NAME.EXE` on the image; multi-drive tools use the RAMDRIVE/VDISK drives B:–D: from the `CONFIG.SYS` fixture; checks in `make smoke`) |
| 7 | Portable drivers from MS-DOS 4.0 `src/DEV`: ANSI (console escape handling), RAMDRIVE/VDISK, COUNTRY data, PRINTER as a serial/null device | Done (`ANSI.SYS`, `RAMDRIVE.SYS`, `VDISK.SYS`, `PRINTER.SYS`; `COUNTRY.SYS` built from `MKCNTRY.ASM` with `CHCP`/`66h` code page switching; all loaded by the `CONFIG.SYS` fixture and checked in `make smoke`) |
| 7a | Persistent DATE/TIME: loaded from the RTC at boot, `2Bh`/`2Dh` written back (PL031 in native mode on QEMU `virt`, UEFI `SetTime` in firmware mode). Native mode on other boards does not persist yet, and the Pi 3 has no battery-backed RTC at all | Done (`make smoke`/`smoke-firmware` boot with a known `-rtc base`, set the clock, reset the guest through QMP and check it persisted; conversions checked by `make unit`) |
| 8 | Hardware: QEMU `virt` fully native; Raspberry Pi 3 native console and SD drivers (needs a physical board to validate) | QEMU `virt` done. Pi 3: PL011/mini UART console and SDHCI SD driver written and passing `make pi-test` on QEMU `raspi3b` (SDSC and SDHC cards); the kernel uses them on a Pi whose card has `\NATIVE.ON`. Booting on a physical Pi 3 is not yet verified (no board available). Screen: in native mode the console is mirrored onto a framebuffer (`src/fbcon.S`, 80x25 text, CGA colours, the ANSI.SYS escape subset; E2h reports it): the UEFI GOP captured before `ExitBootServices` (QEMU `ramfb`), or on a Pi without a GOP one allocated through the VideoCore mailbox. `make fb-test` checks both on QEMU (`virt` + `ramfb`, `raspi3b`); neither has run on a physical Pi, and QEMU's `virtio-gpu` GOP is Blt-only (no linear framebuffer, flushes needed), so that machine stays serial-only. USB (native mode, polled): xHCI on PCI (`src/xhci.S`: legacy handoff, scratchpads, command/event/transfer rings, root ports and hubs via route strings), DWC2 on the Pi 3 (`src/dwc2.S`: buffer DMA, hub support with split transactions), HID boot keyboard and Bulk-Only/SCSI mass storage (`src/usb.S`, `usb_msc_rw`; registered with `disk_register` as a removable disk after `CONFIG.SYS`, so its FAT volumes take the next free letters). `make usb-test` checks xHCI with keyboard, disk and hub on QEMU `virt`, and DWC2 behind QEMU's full-speed hub on `raspi3b`. Not verified on hardware: any physical xHCI, the Pi 3's LAN9514 high-speed hub and split transactions. Pi 4: its VL805 xHCI is behind the BCM2711 PCIe root complex, which the kernel does not bring up; xHCI works there only if the firmware leaves PCIe configured and describes it in ACPI MCFG (unverified) |
| 9 | Networking (beyond DOS 4.0, which had none built in): virtio-net driver, a packet driver call (E1h) and a TFTP client | Done on QEMU `virt` (`make net-test`: GET from QEMU's TFTP server, PUT and fault recovery against a test server). Native mode only; no NIC driver for the Pi 3; no DHCP, DNS or TCP. Verified only under QEMU (modern and transitional virtio-net-pci) |

| — | C SDK for application developers (`sdk/`): `armdos.h` with the ABI and typed wrappers, `crt0` (argc/argv, environ, private stack, `4Ch` exit), a freestanding libc subset (string, ctype, stdlib with a `48h` heap, stdio with `printf` and `FILE *`, errno), examples `HELLO.EXE` and `WC.EXE` | Done (`make sdk-test`: `LIBTEST.EXE` and the examples under QEMU in native and firmware modes, files verified on the host). No floating point in the libc; not on the release image |

## Not applicable to AArch64

These components exist only to drive IBM PC hardware or x86 binaries. Each is
listed with what replaces it.

| Component | Reason | Replacement |
|-----------|--------|-------------|
| DEBUG | x86 debugger and disassembler | Native exception reports; an AArch64 monitor is optional |
| EXE2BIN | Converts x86 EXE to COM | None needed (one native executable format) |
| XMA2EMS, XMAEM, SMARTDRV EMS paths | x86 expanded/extended memory | Flat 64-bit memory |
| GRAFTABL, GRAPHICS, DISPLAY, KEYB, MODE (video/keyboard parts) | CGA/EGA/VGA and PC keyboard hardware | Serial/ANSI console. `MODE.EXE` keeps the COM, LPT (incl. `LPTn=COMm`), CON geometry and code page parts (programs the PL011 baud rate in native mode); video modes report "Function not supported on this computer", `CON RATE/DELAY` is recorded only |
| FASTOPEN, IFSFUNC, NLSFUNC, SHARE as TSRs | x86 resident programs hooking INT 21h | Built into the kernel where the behaviour is kept |
| FDISK (MBR CHS editing), SELECT (the DOS 4 installer) | BIOS geometry and INT 13h; x86 menus | `INSTALL.EXE` partitions (one MBR partition, type EFh), formats and copies ARM DOS to another disk (firmware or native mode) |
