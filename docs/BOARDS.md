# Boards and devices

ARM DOS runs on any 64-bit ARM (AArch64, Cortex-A class) machine whose
firmware can start an EFI application. There are three levels of support:

- **Firmware mode** works on every UEFI machine: EDK2/Tianocore firmware,
  or U-Boot with its EFI support (on by default for ARM64 boards). ARM DOS
  keeps the firmware running and uses its screen, keyboard and disks. This
  is the fallback whenever native mode is not possible, so a board that
  boots ARM DOS at all always reaches the `A:\>` prompt.
- **Native ROM mode** (`make rom-generic`, `make rom-pi`): the kernel leaves
  the firmware and needs only a console UART it knows, found through ACPI
  SPCR or the device tree's `/chosen` `stdout-path`. Drive A: is in memory.
- **Full native mode** (disk images and the ISO): also needs a native disk
  driver. Only QEMU `virt` (virtio-blk) and the Raspberry Pi 3 and 4 (SD
  card) have one.

## Console UARTs known to native mode

| UART | Device tree `compatible` | ACPI SPCR interface | Typical boards |
| --- | --- | --- | --- |
| ARM PL011 / SBSA | `arm,pl011`, `arm,sbsa-uart` | 03h, 0Dh, 0Eh | QEMU `virt`, Pi 4/5, ARM servers and cloud VMs, Juno |
| 16550 / 8250 / DesignWare | `ns16550a`, `ns16550`, `ns16450`, `snps,dw-apb-uart`, `mediatek,mt6577-uart` (`reg-shift` 0 with `reg-io-width` 1, or `reg-shift` 2 with width 1 or 4) | 00h, 12h | Rockchip RK3588/RK3399/RK3566, Allwinner H5/H6/H616/A64, MediaTek, some servers |
| BCM2835 mini UART | `brcm,bcm2835-aux-uart` | 10h | Pi 3, Pi Zero 2 W |
| NXP i.MX UART | `fsl,imx8mq-uart`, `fsl,imx8mm-uart`, `fsl,imx8mn-uart`, `fsl,imx8mp-uart`, `fsl,imx6q-uart`, `fsl,imx21-uart` | none | i.MX 8M Quad/Mini/Nano/Plus |
| NXP LPUART (32-bit) | `fsl,imx8qxp-lpuart`, `fsl,imx8ulp-lpuart`, `fsl,imx7ulp-lpuart`, `fsl,imx93-lpuart` | none | i.MX 8QXP/8QM, 8ULP, 93 |
| Samsung / Apple S5L | `apple,s5l-uart`, `samsung,exynos4210-uart` | none | Apple M1/M2 (debug UART), Exynos. With a GOP screen these stay in firmware mode (no native keyboard yet) |
| Amlogic Meson | `amlogic,meson-gx-uart`, `amlogic,meson-ao-uart` | none | Odroid C2/C4/N2, Khadas VIM, Libre Computer boards |

Only a PL011 found through ACPI gets interrupt-driven input (with the GIC
from the MADT); every other UART is polled, which is fine for a console.
ARM DOS uses the UART at the speed the firmware set up. The 8-bit
big-endian LPUART of Layerscape/Vybrid chips is not supported.

## Boards

"QEMU" means the path is exercised by the test suite. Nothing outside QEMU
has been verified on real hardware yet; reports are welcome.

| Board / device | Firmware to use | What works | Tested |
| --- | --- | --- | --- |
| QEMU `virt` (Linux, Windows, macOS hosts) | EDK2 (`QEMU_EFI.fd`) or U-Boot | Full native mode, ISO, installer, network, USB, screen, sound (virtio-sound) | QEMU |
| Apple Silicon Mac, as a VM | see [APPLE-SILICON.md](APPLE-SILICON.md) | Full native mode under QEMU/HVF and UTM (QEMU backend); firmware mode elsewhere | QEMU (TCG); HVF not in CI |
| Apple Silicon Mac, bare metal | Asahi's m1n1 + U-Boot | Firmware mode (screen, U-Boot's keyboard and storage) | No |
| Raspberry Pi 3B / 3B+ / CM3 | [pftf RPi3](https://github.com/pftf/RPi3) (`make pi-image`, `make rom-pi`) | Firmware mode; native (UART + SD, headphone jack sound except CM3) with `\NATIVE.ON` | QEMU `raspi3b` (drivers only) |
| Raspberry Pi Zero 2 W | the same Pi 3 image (the pftf zip carries its device tree) | Same as the Pi 3: mini UART on GPIO 14/15 | No |
| Raspberry Pi 4B / 400 / CM4 | [pftf RPi4](https://github.com/pftf/RPi4) (`make rom-pi`) | Firmware mode; native SD (EMMC2), USB and (4B) headphone jack sound with `\NATIVE.ON` | QEMU `raspi4b` (SD only, QEMU 9+) |
| Raspberry Pi 5 | [rpi5-uefi](https://github.com/worproject/rpi5-uefi) v0.3 (`make rom-pi` builds `armdos-rom-pi5.img`) | Firmware mode (HDMI, USB keyboard); native ROM mode on the PL011 of the dedicated debug-UART connector with `PI_NATIVE=1` (not verified: needs the firmware to describe that UART) | Image contents only |
| Rockchip RK3588 (Orange Pi 5, Rock 5B, ...) | [edk2-rk3588](https://github.com/edk2-porting/edk2-rk3588) UEFI, or U-Boot | Firmware mode; native ROM mode on the 16550 debug UART (ACPI SPCR or DT) | No |
| Rockchip RK3399 / RK3566 / RK3568 | U-Boot (EFI) | Firmware mode; native ROM mode on the DesignWare UART | No |
| Allwinner H5/H6/H616/A64 | U-Boot (EFI) | Firmware mode; native ROM mode on the DesignWare UART | No |
| NXP i.MX 8M / 8QXP / 93 | U-Boot (EFI) | Firmware mode; native ROM mode on the i.MX UART or LPUART | Unit tests (register model) |
| Amlogic S905/S922 | U-Boot (EFI) | Firmware mode; native ROM mode on the Meson UART | Unit tests (register model) |
| ARM servers (Ampere Altra, NVIDIA Grace, SBSA) | Vendor UEFI with ACPI | Firmware mode; native ROM mode on the SPCR PL011/SBSA UART | QEMU `virt` with ACPI |
| Cloud VMs (AWS Graviton, Azure Cobalt, GCP Axion, Oracle Ampere) | The provider's UEFI | Firmware mode on the serial console; native ROM mode on the SPCR UART. Their disks are NVMe or SCSI, which ARM DOS cannot drive natively, so disk images stay in firmware mode | No |

### How to boot on a board

1. Build `make rom-generic` (or take `ARMDOS.EFI` from a release).
2. Copy it as `\EFI\BOOT\BOOTAA64.EFI` to a FAT-formatted USB stick or SD
   card. On U-Boot boards, the board's normal U-Boot boot order
   (`distro_bootcmd` / `bootflow`) finds it; otherwise run
   `load mmc 0:1 ${kernel_addr_r} EFI/BOOT/BOOTAA64.EFI; bootefi ${kernel_addr_r} ${fdtcontroladdr}`.
3. Connect the board's serial console at its usual speed (1500000 baud on
   Rockchip, 115200 elsewhere). With `\NATIVE.ON` on the ROM disk ARM DOS
   switches to that UART; build with `GENERIC_NATIVE=0` to stay on the
   firmware's screen and keyboard instead.

The boot log names the UART it chose:

```
console UART (ACPI SPCR or device tree) base=00000000FEB50000
  UART type (0 PL011, 1 mini UART/16550 32-bit, 2-3 16550 8-bit, 4-7 i.MX/LPUART/S5L/Meson)=0000000000000001
```

If no line appears, or the type is wrong, ARM DOS stays in firmware mode:
please report the board's `/chosen` and UART node (`fdtdump`) or its SPCR
table.

## What is not supported

- 32-bit ARM (ARMv7, Cortex-A7/A9/A53 in AArch32 mode) and Cortex-M
  microcontrollers: ARM DOS needs AArch64.
- Boards whose firmware cannot start EFI applications (very old U-Boot
  builds without `CONFIG_EFI_LOADER`): update U-Boot.
- Native disk drivers other than virtio-blk and the Pi's SD controllers
  (no NVMe, AHCI, eMMC on other SoCs yet): those machines use firmware mode
  for disks.
- Interrupt controllers other than the GIC (Apple's AIC): no tick or
  interrupt-driven console there; the console is polled.
