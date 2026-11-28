#!/usr/bin/env python3
"""Run tests/pi/usbtest.S (the DWC2 host driver and USB core) on QEMU
raspi3b: QEMU puts a full-speed hub on the single root port, with a USB
keyboard and a USB disk behind it. The disk is read and written at the
block level (checked on the host afterwards) and keys typed through the
QEMU monitor's sendkey must come back from the USB keyboard."""
import argparse
from pathlib import Path
import socket
import subprocess
import tempfile
import time

import usb_test


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('kernel', type=Path)
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='arm64-piusb-') as name:
        directory = Path(name)
        disk = directory / 'usbdisk.img'
        usb_test.make_disk(disk)
        log = directory / 'pl011.log'
        monitor = directory / 'monitor.sock'
        cmd = [args.qemu, '-M', 'raspi3b', '-m', '1G', '-display', 'none',
               '-monitor', f'unix:{monitor},server,nowait', '-kernel', str(args.kernel),
               '-serial', f'file:{log}', '-device', 'usb-kbd',
               '-drive', f'file={disk},format=raw,if=none,id=usbdisk',
               '-device', 'usb-storage,drive=usbdisk']
        process = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def wait(marker, timeout=40):
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                text = log.read_text(errors='replace') if log.exists() else ''
                if marker in text or 'USBTEST FAIL' in text:
                    return text
                time.sleep(0.2)
            return log.read_text(errors='replace') if log.exists() else ''

        try:
            text = wait('USBTEST READY')
            if 'USBTEST READY' not in text:
                raise SystemExit('Pi USB test failed:\n' + text)
            sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            sock.connect(str(monitor))
            for key in ('h', 'shift-i', 'shift-1', 'ret'):
                sock.sendall(f'sendkey {key}\n'.encode())
                time.sleep(0.1)
            text = wait('USBTEST PASS', timeout=20)
            sock.close()
        finally:
            process.terminate()
            process.wait(timeout=5)
        if 'USBTEST PASS' not in text or 'KEYS:hI!' not in text:
            raise SystemExit('Pi USB test failed:\n' + text)
        for needed in ('USB: DWC2 controller', 'USB: hub with', 'USB: keyboard', 'USB: storage'):
            if needed not in text:
                raise SystemExit(f'Pi USB test output lacks {needed!r}:\n' + text)
        with disk.open('rb') as f:
            f.seek(100 * 512)
            data = f.read(2048)
        expected = bytes(((0xa5 ^ i) + (i >> 9)) & 0xff for i in range(2048))
        if data != expected:
            raise SystemExit('Pi USB test: sectors 100-103 not written on the disk')
    print('PASS: Pi 3 DWC2 USB host on QEMU raspi3b (hub, keyboard via sendkey, '
          'disk write/read-back checked on the host).')


if __name__ == '__main__':
    main()
