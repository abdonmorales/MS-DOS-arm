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
| 2 | Standalone kernel: leave UEFI (`ExitBootServices`), own exception vectors, PL011 console, virtio-blk disk, own PE32+ program loader and memory arena; firmware mode kept only as a fallback for boards without native drivers | Done (QEMU `virt`; `make smoke`, `make smoke-firmware`). Multi-disk block layer (`src/blk.S`): further FAT partitions on the boot disk and on every other virtio-blk disk (MBR, extended, GPT) mount as C:, D:, ...; `disk_register` takes other backends; E0h disk services and `INSTALL` work natively (multi-disk session in `make smoke`) |
| 3 | Complete DOS function set (INT 21h equivalents 00h–6Ch in the native ABI, including FCB, IOCTL, sharing/locking, extended open, NLS queries) | Done (`DOSTEST.EXE` in `make smoke`; dispatch table checked by `make unit`) |
| 4 | COMMAND parity: pipes, `FOR`, `SET`, `SHIFT`, `PATH`, `PROMPT`, `VOL`, `VERIFY`, `BREAK`, `CTTY`, wildcard `COPY`/`DEL`/`REN`, `DIR` switches, environment, `AUTOEXEC.BAT` | Done (`FEATURES.BAT`, `AUTOEXEC.BAT` and COMMAND checks in `make smoke`) |
| 5 | `CONFIG.SYS`: `FILES`, `BUFFERS`, `SHELL`, `DEVICE` (native drivers), `BREAK`, `COUNTRY`, `LASTDRIVE` | Done (`CONFIG.SYS` fixture with `TESTDRV.SYS` in `make smoke`; also `INSTALL`, `FCBS`, `STACKS`) |
| 6 | Portable utilities from MS-DOS 4.0 `src/CMD` as native programs: ATTRIB, CHKDSK, COMP, EDLIN, FC, FIND, FORMAT, LABEL, MEM, MORE, REPLACE, SORT, SUBST, SYS, TREE, XCOPY, plus BACKUP/RESTORE, APPEND, ASSIGN, JOIN, RECOVER, DISKCOPY/DISKCOMP; ARM BASIC (`BASIC.EXE`, a new native interpreter in place of the x86 GW-BASIC) | Done (each is `NAME.EXE` on the image; multi-drive tools use the RAMDRIVE/VDISK drives B:–D: from the `CONFIG.SYS` fixture; checks in `make smoke`) |
| 7 | Portable drivers from MS-DOS 4.0 `src/DEV`: ANSI (console escape handling), RAMDRIVE/VDISK, COUNTRY data, PRINTER as a serial/null device | Done (`ANSI.SYS`, `RAMDRIVE.SYS`, `VDISK.SYS`, `PRINTER.SYS`; `COUNTRY.SYS` built from `MKCNTRY.ASM` with `CHCP`/`66h` code page switching; all loaded by the `CONFIG.SYS` fixture and checked in `make smoke`) |
| 7a | Persistent DATE/TIME: loaded from the RTC at boot, `2Bh`/`2Dh` written back (PL031 in native mode on QEMU `virt`, UEFI `SetTime` in firmware mode). Native mode on other boards does not persist yet, and the Pi 3 has no battery-backed RTC at all | Done (`make smoke`/`smoke-firmware` boot with a known `-rtc base`, set the clock, reset the guest through QMP and check it persisted; conversions checked by `make unit`) |
| 8 | Hardware: QEMU `virt` fully native; Raspberry Pi 3 native console and SD drivers (needs a physical board to validate) | QEMU `virt` done. Pi 3: PL011/mini UART console and SDHCI SD driver written and passing `make pi-test` on QEMU `raspi3b` (SDSC and SDHC cards); the kernel uses them on a Pi whose card has `\NATIVE.ON`. Booting on a physical Pi 3 is not yet verified (no board available). SD driver (`src/sdhci.S`, Pi glue `src/rpi.S`): multi-block CMD18/CMD25 with auto-CMD12 (block-by-block retry on failure), ADMA2 or SDMA when the capabilities advertise them and a DMA-vs-PIO read-back agrees (cache clean/invalidate around every transfer; bounce buffer below 1 GiB for buffers DMA cannot reach; PIO for good once a DMA transfer fails where its PIO retry works), and with DMA a 16 KiB read-ahead window, clamped to the card capacity from the CSD, that turns the FAT layer's one-sector reads into multi-block reads. The DMA self-test only reads (writing a scratch sector on a user's card is not safe), so DMA writes are proven only by use. The Pi 3 is kept on PIO: the BCM2835 Arasan's capabilities register is not trusted. Pi 4: recognised by its SPCR UART window and Cortex-A72 MIDR, its EMMC2 registers probed only once `\NATIVE.ON` is found; with `\NATIVE.ON` the card runs on EMMC2 (FE340000h, mailbox clock id 12, default 100 MHz, forced card-detect, 3.3 V default speed). What is verified where: Pi 3 PIO/multi-block on QEMU 8.2 `raspi3b`; Pi 4 EMMC2 PIO on QEMU 9.2 `raspi4b` (`make pi4-test`, QEMU built locally into `.qemu/`); ADMA2 and SDMA only on QEMU `xlnx-zcu102`'s generic SDHCI, because QEMU's Pi models advertise no DMA (and the real Pi 3 Arasan has none). Unverified without hardware: everything on a physical Pi 4 (EMMC2 DMA addressing on BCM2711 B0 vs C0 steppings, the real EMMC2 base clock, a card the firmware left at 1.8 V), DMA cache maintenance on real non-coherent hardware, and the kernel's native Pi 4 boot path as a whole (no Pi 4 SD image target; `make rom-pi` builds a Pi 4 ROM image). Screen: in native mode the console is mirrored onto a framebuffer (`src/fbcon.S`, 80x25 text, CGA colours, the ANSI.SYS escape subset; E2h reports it): the UEFI GOP captured before `ExitBootServices` (QEMU `ramfb`), or on a Pi without a GOP one allocated through the VideoCore mailbox. `make fb-test` checks both on QEMU (`virt` + `ramfb`, `raspi3b`); neither has run on a physical Pi, and QEMU's `virtio-gpu` GOP is Blt-only (no linear framebuffer, flushes needed), so that machine stays serial-only |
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
| GRAFTABL, GRAPHICS, DISPLAY, KEYB, MODE (video/keyboard parts) | CGA/EGA/VGA and PC keyboard hardware | Serial/ANSI console; MODE keeps serial settings |
| FASTOPEN, IFSFUNC, NLSFUNC, SHARE as TSRs | x86 resident programs hooking INT 21h | Built into the kernel where the behaviour is kept |
| FDISK (MBR CHS editing), SELECT (the DOS 4 installer) | BIOS geometry and INT 13h; x86 menus | `INSTALL.EXE` partitions (one MBR partition, type EFh), formats and copies ARM DOS to another disk (firmware or native mode) |
