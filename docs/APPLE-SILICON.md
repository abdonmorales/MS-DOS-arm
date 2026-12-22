# ARM DOS on Apple Silicon

Apple M-series Macs are AArch64 machines, so ARM DOS runs on them without
any x86 emulation. There are two ways: in a virtual machine (recommended,
everything works) or on the bare metal through the Asahi Linux boot chain
(firmware mode only for now).

| Way | Mode | Status |
| --- | --- | --- |
| QEMU with HVF (`tools/run.py`) | Full native: PL011 console, virtio disks, network, ramfb screen, sound | Same machine as the CI's QEMU `virt` tests; HVF acceleration itself is not run in CI |
| UTM, QEMU backend | Full native (same `virt` machine) | Not tested, configuration below |
| UTM, Apple Virtualization backend; tart; VirtualBuddy | Firmware mode | Not tested |
| VMware Fusion 13+ | Firmware mode (EFI console and disks) | Not tested |
| Parallels Desktop | Firmware mode | Not tested |
| Bare metal via m1n1 + U-Boot | Firmware mode (U-Boot's screen, keyboard and storage) | Not tested |

"Firmware mode" means ARM DOS keeps the VM's or board's UEFI firmware
running and uses its console and disks; everything in DOS works, only the
kernel does not take over the hardware. ARM DOS picks it automatically
whenever it finds no native console UART or disk it can drive.

## QEMU with HVF (recommended)

```sh
brew install qemu
python3 tools/fetch_release.py --tag v4.0-preview armdos.iso
python3 tools/run.py --iso images/armdos.iso --disk armdos-disk.img
```

On an Apple Silicon Mac `run.py` uses `-accel hvf -cpu host` automatically
(`--accel tcg` to compare without it, `--print` to see the command). Add
`--screen` for a ramfb window next to the serial console in the terminal.
QEMU 8.2 or later is recommended (sound needs it; `--sound off` turns
sound off); any M1 to M4 Mac works, because ARM DOS
uses 4 KiB pages and less than 4 GiB of memory.

## UTM

UTM's QEMU backend runs the same `virt` machine as `run.py`, so ARM DOS can
run natively there:

1. **Create a New Virtual Machine** > **Virtualize** > **Other**. Choose
   `armdos.iso` as the boot ISO image.
2. Memory 256 MiB or more, 1 CPU core. Storage: any size from 64 MiB.
3. Before the first start, open the VM's settings:
   - **QEMU**: leave UEFI boot on.
   - **Drives**: set the new disk's interface to **VirtIO** (ARM DOS's
     native disk driver is virtio-blk; with NVMe it stays in firmware mode).
   - **Display**: choose **ramfb** to keep the screen after ARM DOS leaves
     the firmware (`virtio-gpu` has no linear framebuffer that ARM DOS can
     take over; the console then continues only on the serial port).
   - **Sound**: choose **virtio-sound-pci**; the Intel HDA cards have no
     driver.
   - **Serial**: add a serial device in **Built-in Terminal** mode. That is
     the native console.
4. Start the VM. Run `INSTALL` to put ARM DOS on the disk, then remove the
   ISO.

With the **Apple Virtualization** backend there is no PL011 UART and no
ramfb, so ARM DOS stays in firmware mode on the VM's screen and keyboard.

## VMware Fusion and Parallels Desktop

Both give ARM guests a UEFI firmware with a graphical console and NVMe or
SATA disks, which ARM DOS uses in firmware mode.

- **VMware Fusion:** create a custom virtual machine, choose
  **Other** > **Other 64-bit Arm**, and attach `armdos.iso` as the CD.
- **Parallels Desktop:** **Install Windows, Linux or macOS from an image
  file**, choose `armdos.iso`, and continue when Parallels cannot detect the
  operating system (pick **Other Linux**).

Run `INSTALL` from the live ISO to put ARM DOS on the VM's disk.

## Bare metal: m1n1 and U-Boot (Asahi)

Apple's boot chain loads only Apple-signed objects or a "custom kernel"
installed with Asahi's tools into its own macOS boot volume. The Asahi
project's m1n1 bootloader and U-Boot provide a UEFI environment there,
and U-Boot starts `\EFI\BOOT\BOOTAA64.EFI` from the EFI system partition.

1. In macOS, run the Asahi installer (`curl https://alx.sh | sh`) and pick
   **UEFI environment only (m1n1 + U-Boot + ESP)**. This adds a small
   partition set and does not touch macOS.
2. Build the ROM build with `make rom-generic` (or take `ARMDOS.EFI` from
   a release; on a Mac with a screen it stays in firmware mode by itself) and copy it to the new EFI system partition
   as `EFI/BOOT/BOOTAA64.EFI`, leaving its other files alone (mount it from macOS with
   `diskutil list` / `sudo diskutil mount diskXsY`).
3. Choose the new volume as the startup disk (hold the power button at
   start-up). U-Boot starts ARM DOS, which shows its console on the screen
   through U-Boot's framebuffer and reads the keyboard U-Boot initialises
   (the built-in keyboard, or a USB keyboard on a USB-C port).

To try it without changing the ESP, put `ARMDOS.EFI` on a FAT USB stick as
`EFI/BOOT/BOOTAA64.EFI`, interrupt U-Boot, and run `bootcmd_usb0`. USB-A
ports do not work in U-Boot on these machines.

Remove it again with Asahi's instructions for deleting a UEFI-only install
(delete the partitions it created from macOS's Disk Utility).

### Native mode on Apple Silicon: what is missing

The kernel knows Apple's S5L serial UART, so a Mac with a debug serial
connection (through m1n1's USB-C debug mode) and no screen can run the ROM
build natively. A machine with this UART and a screen (any Mac, or an Exynos board) stays
in firmware mode on purpose,
because nothing else is driven natively yet:

- **Interrupts:** Apple's AIC interrupt controller (no GIC); the timer
  arrives as an FIQ. Without it the native console is polled and there is
  no timer tick.
- **USB keyboard:** Apple's DWC3 USB controllers sit behind the DART IOMMU,
  which needs its own driver before any DMA works.
- **Storage:** the NVMe controller is Apple's ANS, which needs the SART and
  a co-processor (RTKit) handshake, not a standard NVMe start-up.
- **Screen:** the framebuffer U-Boot sets up could be kept (as on other
  machines), but without a keyboard it is of little use alone.

These need real hardware to develop against; they are not attempted here.
