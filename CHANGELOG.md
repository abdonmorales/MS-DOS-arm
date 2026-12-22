# Changelog

All notable changes to ARM DOS are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). From 4.0 on, a
release carries the version of MS-DOS that ARM DOS implements, the one `VER`
reports. The two releases before that were numbered 0.1.0 and 0.2.0-preview.

## [Unreleased]

### Added

- `make new-firmware-test`, also run in CI: the boot tests on the UEFI
  firmware bundled with QEMU 11.2 (edk2-stable202608), which catches startup
  hangs that Ubuntu's older firmware does not show.

## [4.0-preview] - 2026-12-22

A preview release, first published the same day as 0.3.0-preview and
renumbered to match MS-DOS 4.0. It was tested in QEMU and with unit tests,
and tried by hand in QEMU 11.2 on an Apple M4 Mac mini, sound included. ARM
DOS has still not been verified running directly on a physical board or Mac.

### Added

- Sound (`src/sound.S`): one PC-speaker-style voice with a background note
  queue, kernel call `E5h`. It plays through virtio-sound on QEMU `virt`
  (QEMU 8.2 or later) and, unverified on hardware, the headphone jack of the
  Raspberry Pi 3A+, 3B, 3B+ and 4B in native mode. The bell character rings, and
  ARM BASIC has `BEEP`, `SOUND` and `PLAY`. `tools/run.py` adds the sound
  device when the host can play it (`--sound`). `make sound-test` records
  and measures the notes.
- `DOSSHELL`: a full-screen file manager and program launcher in the manner
  of the MS-DOS 5.0/6.x Shell, with a program list in `DOSSHELL.INI`
  (`make shell-test`). No task swapping or mouse.
- Kernel extension `E6h` runs a COMMAND line for a program (`ABI.md`).
- Firmware mode delivers cursor, editing and function keys as the VT220
  sequences the native USB keyboard sends, and ESC as 1Bh; both were dropped.
- Utilities from MS-DOS 5 and 6: `EDIT` (full-screen editor), `MOVE`,
  `DELTREE`, `CHOICE`, `UNDELETE`, `SCANDISK`, `DEFRAG` and `DOSKEY`
  (`make util-test`).
- Command-line editing in the kernel (`src/lineedit.S`): cursor keys, Home,
  End, Ins, Del and Esc in every line typed, and a command history and
  macros at the prompt (extension `E7h`).

### Fixed

- ARM DOS no longer hangs at startup in native mode with newer EDK2 firmware
  (edk2-stable202608, as in Homebrew's QEMU 11.2), which flushes FAT volumes
  when the kernel leaves the firmware.
- Cursor and function keys no longer type `[A` and the like into a line.
- Releases attach `ARMDOS.EFI` on its own, as the Apple Silicon guide says,
  and no longer carry test programs or intermediate ROM disks.

## [0.2.0-preview] - 2026-12-06

A preview release: everything new here is tested in QEMU and unit tests
only. Nothing has been verified on a physical board or Mac yet.

### Added

- More boards: native console UARTs for NXP i.MX and LPUART, Samsung/Apple
  S5L, Amlogic Meson and MediaTek (device tree), and ACPI SPCR 16550 and
  SBSA 32-bit interfaces. `make rom-pi` also builds a Raspberry Pi 5 image
  (rpi5-uefi v0.3); the Pi 3 image covers the Pi Zero 2 W. Board matrix in
  `docs/BOARDS.md`, Apple Silicon VMs and the Asahi m1n1 + U-Boot route in
  `docs/APPLE-SILICON.md`. None of it verified on physical boards.
- Raspberry Pi 4 USB (native mode): `src/bcm2711_pcie.S` reuses or brings up
  the BCM2711 PCIe root complex, asks the VideoCore to load the VL805
  firmware and starts the xHCI driver on it. Unverified on hardware (QEMU's
  raspi4b has no PCIe); only the window arithmetic is unit-tested.
- A polled USB host stack for native mode: xHCI (PCI) and the Raspberry
  Pi 3's DWC2, hubs, a USB keyboard as console input, and USB disks as a
  drive letter (`make usb-test`).
- Raspberry Pi 4 native SD card: the kernel recognises a Pi 4 (SPCR UART
  window, Cortex-A72, EMMC2 registers) and with `\NATIVE.ON` drives the card
  on EMMC2 (`src/rpi.S`), with the base clock from the firmware mailbox.
  Verified only on QEMU 9.2 `raspi4b` (`make pi4-test`, skipped without a
  QEMU that has that machine).
- SD driver multi-block transfers (CMD18/CMD25, auto-CMD12) and, with DMA, a
  read-ahead window for the FAT layer's single-sector reads, clamped to the
  card capacity read from the CSD.
- SD driver DMA: ADMA2 or SDMA when the controller advertises it, proven by
  a read-back self-test, with cache maintenance, a bounce buffer below 1 GiB
  and PIO fallback when a DMA transfer fails but its PIO retry works. The
  Pi 3 stays on PIO (its controller's capabilities are not trusted). QEMU's Pi models advertise no DMA, so `make pi-test` also
  runs the driver on QEMU `xlnx-zcu102` and checks every write and read
  checksum against the card image on the host.

### Changed

- The Pi platform check runs before the PCI one, and a Pi skips the
  virtio-net scan. The native Pi banner and checkpoints say "Raspberry Pi" /
  "Pi:" rather than "Pi 3".

## [0.1.0] - 2026-11-29

The first ARM DOS release: MS-DOS 4.0 re-implemented in AArch64 assembly.

### Added

- **Milestone 1:** a native FAT12/16/32 file system with VFAT long names,
  FAT mirroring and a write-through sector cache.
- **Milestone 2:** a standalone kernel that leaves UEFI
  (`ExitBootServices`) and owns the machine with its own exception vectors,
  PL011 console, virtio-blk driver, memory arena and PE32+ program loader;
  firmware mode remains as a fallback for boards without native drivers.
- **Milestone 3:** the complete DOS function set `00h`-`6Ch` in a native
  AAPCS64 ABI (`ABI.md`): console and device I/O, handle and FCB files,
  SHARE locking, IOCTL, EXEC, memory allocation and NLS queries.
- **Milestone 4:** COMMAND parity: pipes, redirection, `FOR`, `SET`,
  `SHIFT`, `PATH`, `PROMPT`, `VOL`, `VERIFY`, `BREAK`, `CTTY`, wildcard
  `COPY`/`DEL`/`REN`, `DIR /W /P`, batch files and `AUTOEXEC.BAT`.
- **Milestone 5:** `CONFIG.SYS` (`BREAK`, `BUFFERS`, `COUNTRY`, `DEVICE`,
  `FCBS`, `FILES`, `INSTALL`, `LASTDRIVE`, `REM`, `SHELL`, `STACKS`) and
  native installable device drivers.
- **Milestone 6:** the DOS 4.0 utilities as native programs: APPEND,
  ASSIGN, ATTRIB, BACKUP, CHKDSK, COMP, DISKCOMP, DISKCOPY, EDLIN, FC,
  FIND, FORMAT, JOIN, LABEL, MEM, MORE, RECOVER, REPLACE, RESTORE, SORT,
  SUBST, SYS, TREE and XCOPY; multiple drives and block device drivers.
- **Milestone 7:** the drivers ANSI.SYS, RAMDRIVE.SYS, VDISK.SYS and
  PRINTER.SYS, and COUNTRY.SYS built from the MS-DOS 4.0 `MKCNTRY.ASM`
  tables with `CHCP` code page switching.
- **Milestone 8 (partial):** QEMU `virt` runs fully native, including on
  Apple Silicon with HVF; native Raspberry Pi 3 UART and SD card drivers
  pass their tests on QEMU `raspi3b` but have not been booted on a board.
- A live ISO (`make iso`) and `INSTALL.EXE`, which partitions, formats and
  copies ARM DOS to a blank disk, using the new `E0h` raw disk services.
- ARM BASIC (`BASIC.EXE`), a BASIC interpreter written from scratch in
  AArch64 assembly.
- ROM builds (`make rom-generic`, `make rom-pi`): the kernel and a
  read-only drive A: in one EFI application for the Raspberry Pi 3/4 and
  generic ARM64 boards, bootable from SD, USB, the network or flash through
  U-Boot.
- `tools/run.py`, a QEMU launcher for the live ISO, INSTALL disks and
  installed disks on Linux and macOS.
- Tests: Unicorn unit tests, the QEMU console smoke test in native and
  firmware modes, FAT stress tests, the Pi driver test and ISO/INSTALL
  tests.
- Continuous integration on every push and pull request, a nightly
  validate and fuzz run, and a tag-triggered Release workflow that builds
  the images, the live ISO, the ROM builds and `SHA256SUMS`.
- GitHub Releases as the home of the images: `tools/fetch_release.py`
  downloads and verifies them, and `tools/run.py --iso latest` boots the
  latest live ISO.
- Fuzzing of the FAT driver, the PE32+ loader, ARM BASIC and COMMAND.
- Documentation: a command reference (`docs/COMMANDS.md`), an ARM BASIC
  guide (`docs/BASIC.md`), a programmer's guide (`docs/PROGRAMMING.md`),
  this changelog and a security policy (`SECURITY.md`).
- Kernel page tables: read-only kernel code, no-execute data, a guarded
  null page, and a drop from EL2 to EL1 when the firmware starts at EL2.
- A framebuffer text console in native mode (UEFI GOP and the Pi mailbox
  framebuffer).
- Fixed disks: extra partitions and virtio disks mount as C:, D: and on,
  and INSTALL works natively.
- DATE and TIME persist in the real-time clock (PL031 natively, UEFI
  SetTime in firmware mode).
- MODE (serial ports, printer rerouting `LPTn=COMm`, console geometry,
  code pages, `/STATUS`; the PL011 baud rate and line control are
  programmed in native mode) and PRINT with a background spooler in the
  kernel (`src/print.S`), through the new kernel extensions E3h and E4h.
- Interrupts in native mode (`src/irq.S`): GICv2/v3 from the ACPI MADT, a
  100 Hz generic-timer tick with hooks for `DEVICE=` drivers, and an
  interrupt-driven PL011 console, so Ctrl-C breaks a program in a tight
  loop, ARM BASIC and protected EL0 programs included.
- Networking: a virtio-net driver, the E1h packet-driver interface and
  `TFTP.EXE`.
- Hardware bring-up aids: `ARMDOS:` boot checkpoints on the UART
  (`\DEBUG.ON` or `make ARMDOS_DEBUG=1`), a full register dump on native
  CPU exceptions, and a Raspberry Pi 3 bring-up checklist
  (`docs/PI3-BRINGUP.md`).

### Changed

- Disk images and the live ISO are no longer committed to `images/`; they
  are published as release assets.

### Fixed

- PE32+ loader: overlay loads zeroed the wrong address; headers, the
  optional header and the section table could be read past the end of the
  file; `SizeOfHeaders` larger than `SizeOfImage` overflowed the image
  block; an odd relocation block size read past the block (found by
  fuzzing).
- FAT driver: a directory whose cluster chain loops on itself made every
  directory scan quadratic, so one file create took about 25 seconds
  (found by fuzzing).

### Removed

- The original x86 MS-DOS sources, which were the reference for the port;
  only the MS-DOS 4.0 country tables (`data/country/`) remain. The sources
  stay available in Microsoft's upstream repository.

[Unreleased]: https://github.com/abdonmorales/MS-DOS-arm/compare/v4.0-preview...HEAD
[4.0-preview]: https://github.com/abdonmorales/MS-DOS-arm/releases/tag/v4.0-preview
[0.2.0-preview]: https://github.com/abdonmorales/MS-DOS-arm/releases/tag/v0.2.0-preview
[0.1.0]: https://github.com/abdonmorales/MS-DOS-arm/releases/tag/v0.1.0
