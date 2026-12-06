#!/usr/bin/env python3
"""Run tests/pi/sdtest.S (src/sdhci.S and the Pi UARTs) bare metal on QEMU.

Boards:
  3      raspi3b, Arasan controller at 3F300000h (QEMU 8.2 and later).
  4      raspi4b, EMMC2 at FE340000h (QEMU 9.0 and later): the card is
         plugged into the EMMC2's own SD bus.
  zynq   xlnx-zcu102: QEMU's Pi models advertise neither SDMA nor ADMA2 in
         their capabilities, so the DMA paths of the same driver are run on
         this generic SDHCI, which advertises both.

Two card sizes cover both addressing modes: the 64 MiB test image is a
standard-capacity (byte-addressed) card and a 4 GiB sparse copy is SDHC
(block-addressed). Every run is checked on the host: the sectors the test
wrote must be in the card image at the right address, nothing else before
the partition may change, and the checksums of the 2048-sector reads must
match the pristine image.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

WRITE_BASE, BIG, SMALL = 256, 300, 5
PART, SUM_SECTORS = 2048, 2048


def pattern(npass):
    n = (BIG + SMALL) * 512
    seed = 0x35 * npass
    return bytes(((7 * i) ^ (i >> 9) ^ seed) & 0xff for i in range(n))


def checksum(data):
    s = 0
    for i in range(0, len(data), 4):
        s = ((s << 5) | (s >> 27)) & 0xffffffff
        s ^= int.from_bytes(data[i:i + 4], 'little')
    return s


def command(board, qemu, kernel, card, directory):
    log = directory / 'console.log'
    mini = directory / 'mini.log'
    if board == 'zynq':
        return log, None, [
            qemu, '-M', 'xlnx-zcu102', '-display', 'none', '-monitor', 'none',
            '-serial', 'null', '-audio', 'none', '-kernel', str(kernel),
            '-drive', f'file={card},format=raw,if=sd,index=0',
            '-semihosting-config', 'enable=on,target=native,chardev=semi',
            '-chardev', f'file,id=semi,path={log}']
    cmd = [qemu, '-M', f'raspi{board}b', '-display', 'none', '-monitor', 'none',
           '-kernel', str(kernel), '-serial', f'file:{log}', '-serial', f'file:{mini}']
    if board == '3':
        cmd += ['-m', '1G', '-drive', f'file={card},format=raw,if=sd']
    else:
        # raspi4b wires drive index 0 to the Arasan/SDHost pins; the first
        # generic-sdhci on the system bus is EMMC2 (the test only talks to
        # FE340000h, so a card anywhere else would make it fail).
        cmd += ['-drive', f'file={card},format=raw,if=none,id=emmc2card',
                '-device', 'sd-card,drive=emmc2card,bus=/generic-sdhci/sd-bus']
    return log, mini, cmd


def run(board, qemu, kernel, card, directory, pristine):
    for old in directory.glob('*.log'):
        old.unlink()
    log, mini, cmd = command(board, qemu, kernel, card, directory)
    process = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline:
            text = log.read_text(errors='replace') if log.exists() else ''
            if 'SDTEST PASS' in text or 'SDTEST FAIL' in text:
                break
            if process.poll() is not None:
                break
            time.sleep(0.2)
    finally:
        process.terminate()
        process.wait(timeout=5)
    text = log.read_text(errors='replace') if log.exists() else ''
    if 'SDTEST PASS' not in text:
        raise SystemExit(f'SD driver test failed (board {board}, {card.name}):\n' + text)
    if mini is not None:
        mini_text = mini.read_text(errors='replace')
        if 'MU OK' not in mini_text:
            raise SystemExit(f'mini UART output missing (board {board})')
        marker = 'ARMDOS: sdhci init ok, raw UART check=00000000a5a5c3c3'
        if marker not in text:
            raise SystemExit('Raw checkpoint output (src/dbguart.S) missing on the PL011')
        if marker not in mini_text:
            raise SystemExit('Raw checkpoint output (src/dbguart.S) missing on the mini UART')
    modes = {int(p): int(m) for p, m in re.findall(r'pass (\d): dma mode (\d)', text)}
    expected = {2: 2, 1: 1, 0: 0} if board == 'zynq' else {2: 0, 1: 0, 0: 0}
    if modes != expected:
        raise SystemExit(f'board {board}: DMA modes {modes}, expected {expected}')
    want = checksum(pristine[PART * 512:(PART + SUM_SECTORS) * 512])
    sums = [int(s, 16) for s in re.findall(r'bulk checksum ([0-9A-F]{8})', text)]
    if len(sums) != 3 or any(s != want for s in sums):
        raise SystemExit(f'board {board}: checksums {sums}, expected {want:08X}')
    size = card.stat().st_size // 512
    capacity = re.search(r'card capacity ([0-9A-F]{8}) sectors', text)
    if not capacity or int(capacity.group(1), 16) != size:
        raise SystemExit(f'board {board}: capacity from the CSD is not {size} sectors')
    with card.open('rb') as f:
        f.seek((size - 1) * 512)
        last = checksum(f.read(512))
    lasts = [int(s, 16) for s in re.findall(r'last sector checksum ([0-9A-F]{8})', text)]
    if len(lasts) != 3 or any(s != last for s in lasts):
        raise SystemExit(f'board {board}: last-sector checksums {lasts}, expected {last:08X}')
    if board == 'zynq' and 'bulk buffer crosses 512 KiB: 1' not in text:
        raise SystemExit('zynq: the bulk read no longer crosses an SDMA boundary')
    check_card(card, pristine)
    return text


def check_card(card, pristine):
    """The driver must have written each pass's sectors at that address of
    the card itself, and nothing else before the partition: a wrong
    addressing mode (bytes for blocks or the reverse) or a misplaced DMA
    would read back its own data from elsewhere and still pass inside the
    guest."""
    with card.open('rb') as f:
        data = bytearray(f.read(PART * 512))
    for npass in range(3):
        start = (WRITE_BASE + 512 * npass) * 512
        expect = pattern(npass)
        if data[start:start + len(expect)] != expect:
            raise SystemExit(f'pass {npass}: sectors not written at their address')
        data[start:start + len(expect)] = pristine[start:start + len(expect)]
        # the read-ahead coherence check writes the pattern's first sector
        # to sector base + 401
        start = (WRITE_BASE + 512 * npass + 401) * 512
        if data[start:start + 512] != expect[:512]:
            raise SystemExit(f'pass {npass}: coherence sector not written')
        data[start:start + 512] = pristine[start:start + 512]
    if bytes(data) != pristine[:PART * 512]:
        raise SystemExit('sectors before the partition changed outside the test areas')


def card_sizes(image, directory):
    sdsc = directory / 'sdsc.img'
    shutil.copyfile(image, sdsc)
    sdhc = directory / 'sdhc.img'
    with image.open('rb') as source, sdhc.open('wb') as output:
        output.write(source.read(PART * 512 + SUM_SECTORS * 512))
        output.truncate(4 << 30)
    return sdsc, sdhc


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('kernel', type=Path)
    parser.add_argument('image', type=Path)
    parser.add_argument('--board', default='3', choices=['3', '4'])
    parser.add_argument('--zynq', type=Path, help='DMA test build for xlnx-zcu102')
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    args = parser.parse_args()
    pristine = args.image.read_bytes()[:(PART + SUM_SECTORS) * 512]
    runs = [(args.board, args.kernel)]
    if args.zynq:
        runs.append(('zynq', args.zynq))
    with tempfile.TemporaryDirectory(prefix='arm64-pi-') as name:
        directory = Path(name)
        for board, kernel in runs:
            sdsc, sdhc = card_sizes(args.image, directory)
            text = run(board, args.qemu, kernel, sdsc, directory, pristine)
            if 'block addressed' in text:
                raise SystemExit('64 MiB card unexpectedly block addressed')
            text = run(board, args.qemu, kernel, sdhc, directory, pristine)
            if 'block addressed' not in text:
                raise SystemExit('4 GiB card not block addressed')
            clock = re.search(r'mailbox EMMC2 clock ([0-9A-F]{8})', text)
            if board == '4' and not clock:
                raise SystemExit('Pi 4: no mailbox clock line')
            name = {'3': 'Pi 3 Arasan on QEMU raspi3b (PIO)',
                    '4': 'Pi 4 EMMC2 on QEMU raspi4b (PIO, mailbox clock '
                         f'{int(clock.group(1), 16) if clock else 0} Hz)',
                    'zynq': 'generic SDHCI on QEMU xlnx-zcu102 (ADMA2, SDMA, PIO)'}[board]
            print(f'PASS: {name}: SDSC and SDHC cards, multi-block and read-ahead '
                  'transfers, read-ahead coherence and the last sector checked '
                  'against the card image'
                  + (', mini UART and raw checkpoint output on both UARTs'
                     if board != 'zynq' else '') + '.')


if __name__ == '__main__':
    main()
