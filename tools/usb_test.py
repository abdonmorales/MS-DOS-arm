#!/usr/bin/env python3
"""USB host stack on QEMU virt: xHCI, a HID keyboard driven through the QEMU
monitor (sendkey, never the serial port) and a USB mass storage disk that
ARM DOS mounts as a drive letter, reads and writes. The disk's FAT image is
checked afterwards with fsck.fat and mtools on the host.

Two boots: devices on the root ports, then the same devices behind a
usb-hub (the hub class driver and xHCI route strings).
"""
import argparse
import os
from pathlib import Path
import re
import selectors
import shutil
import socket
import subprocess
import tempfile
import time

# Characters to QEMU sendkey names (US layout).
KEYS = {' ': 'spc', '\r': 'ret', '.': 'dot', ',': 'comma', '-': 'minus', '=': 'equal',
        '\\': 'backslash', '/': 'slash', ';': 'semicolon', "'": 'apostrophe',
        '[': 'bracket_left', ']': 'bracket_right', '`': 'grave_accent',
        ':': 'shift-semicolon', '!': 'shift-1', '@': 'shift-2', '#': 'shift-3',
        '$': 'shift-4', '%': 'shift-5', '>': 'shift-dot', '<': 'shift-comma',
        '"': 'shift-apostrophe', '_': 'shift-minus', '+': 'shift-equal', '?': 'shift-slash',
        '*': 'shift-8', '(': 'shift-9', ')': 'shift-0'}


def key_name(ch):
    if ch in KEYS:
        return KEYS[ch]
    if ch.isdigit() or ch.islower():
        return ch
    if ch.isupper():
        return 'shift-' + ch.lower()
    raise ValueError(f'no key for {ch!r}')


class Machine:
    def __init__(self, args, directory, boot, disk, hub, empty=False):
        self.timeout = args.timeout
        self.output = bytearray()
        monitor = directory / 'monitor.sock'
        cmd = [args.qemu, '-machine', 'virt', '-cpu', 'cortex-a72', '-m', '256',
               '-bios', str(args.firmware),
               '-drive', f'file={boot},format=raw,if=none,id=dos',
               '-device', 'virtio-blk-pci,drive=dos',
               '-drive', (f'file={disk},format=raw,if=none,id=usbdisk' if not empty
                          else 'if=none,id=usbdisk'),
               '-device', 'qemu-xhci,id=xhci']
        if empty:
            cmd += ['-device', 'usb-kbd',
                    '-device', 'usb-storage,drive=usbdisk,removable=on']
        elif hub:
            cmd += ['-device', 'usb-hub,bus=xhci.0,port=1,id=hub',
                    '-device', 'usb-kbd,bus=xhci.0,port=1.1',
                    '-device', 'usb-storage,bus=xhci.0,port=1.2,drive=usbdisk']
        else:
            cmd += ['-device', 'usb-kbd', '-device', 'usb-storage,drive=usbdisk']
        cmd += ['-nographic', '-monitor', f'unix:{monitor},server,nowait',
                '-net', 'none', '-no-reboot', '-boot', 'menu=on,splash-time=0']
        self.process = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        deadline = time.monotonic() + 10
        while True:
            try:
                self.monitor = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                self.monitor.connect(str(monitor))
                break
            except OSError:
                if time.monotonic() > deadline:
                    raise RuntimeError('QEMU monitor socket did not appear')
                time.sleep(0.1)
        self.monitor.settimeout(0.05)

    def until(self, expected, timeout=None):
        deadline = time.monotonic() + (timeout or self.timeout)
        mark = len(self.output)
        while time.monotonic() < deadline:
            for key, _ in self.selector.select(timeout=0.1):
                chunk = os.read(key.fileobj.fileno(), 8192)
                if not chunk:
                    raise RuntimeError('QEMU exited before expected console output')
                self.output.extend(chunk)
            self.drain_monitor()
            cleaned = re.sub(rb'\x1b\[[0-9;=?]*[A-Za-z]', b'', self.output[mark:])
            if expected in cleaned:
                return cleaned.replace(b'\r', b'')
            if b'CPU exception' in cleaned or b'Synchronous Exception' in cleaned:
                raise RuntimeError('fault: ' + self.output[-400:].decode(errors='replace'))
        raise RuntimeError('Timed out waiting for ' + repr(expected) + '; last output:\n'
                           + self.output[-600:].decode(errors='replace'))

    def drain_monitor(self):
        try:
            while self.monitor.recv(4096):
                pass
        except (socket.timeout, BlockingIOError):
            pass

    def sendkey(self, name):
        self.monitor.sendall(f'sendkey {name}\n'.encode())
        time.sleep(0.06)        # press and release at a typing pace
        self.drain_monitor()

    def type(self, text):
        for ch in text:
            self.sendkey(key_name(ch))

    def serial(self, line):
        self.process.stdin.write(line.encode() + b'\r')
        self.process.stdin.flush()

    def close(self, log):
        self.selector.close()
        self.process.terminate()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        if log:
            log.write_bytes(self.output)


def make_disk(path):
    """A 32 MiB disk with an MBR and one FAT16 partition at sector 2048."""
    part = path.with_name('part.img')
    subprocess.run(['mkfs.fat', '-C', '-F', '16', '-n', 'USBDISK', str(part), str(30 * 1024)],
                   check=True, capture_output=True)
    hello = path.with_name('HELLO.TXT')
    hello.write_bytes(b'Hello from a USB disk\r\n')
    env = dict(os.environ, MTOOLS_SKIP_CHECK='1')
    subprocess.run(['mcopy', '-i', str(part), str(hello), '::HELLO.TXT'], check=True, env=env)
    sectors = part.stat().st_size // 512
    mbr = bytearray(512)
    entry = bytes([0, 0, 0, 0, 0x06, 0, 0, 0]) + (2048).to_bytes(4, 'little') + \
        sectors.to_bytes(4, 'little')
    mbr[446:462] = entry
    mbr[510:512] = b'\x55\xaa'
    with path.open('wb') as out:
        out.write(mbr)
        out.seek(2048 * 512)
        out.write(part.read_bytes())
        out.truncate(32 << 20)
    part.unlink()


def check_disk(path, expected_files):
    part = path.with_name('check.img')
    with path.open('rb') as disk:
        disk.seek(2048 * 512)
        part.write_bytes(disk.read(30 << 20))
    fsck = subprocess.run(['fsck.fat', '-n', str(part)], capture_output=True, text=True)
    if fsck.returncode:
        raise RuntimeError('fsck.fat on the USB disk:\n' + fsck.stdout + fsck.stderr)
    env = dict(os.environ, MTOOLS_SKIP_CHECK='1')
    for name, data in expected_files.items():
        got = subprocess.run(['mtype', '-i', str(part), '::' + name], capture_output=True,
                             env=env)
        if got.returncode or got.stdout != data:
            raise RuntimeError(f'mtools read {name!r} as {got.stdout!r}')


def boot(machine, hub):
    text = machine.until(b'A:\\>')
    for needed in (b'Platform: native AArch64 kernel', b'USB: xHCI controller',
                   b'USB: keyboard', b'USB: storage "QEMU', b'32 MiB'):
        if needed not in text:
            raise RuntimeError(f'boot output lacks {needed!r}:\n' + text.decode(errors='replace'))
    if hub and b'USB: hub with' not in text:
        raise RuntimeError('the hub was not enumerated')
    disk = re.search(rb'USB: storage is disk (\d+)', text)
    if not disk:
        raise RuntimeError('the USB disk was not registered:\n' + text.decode(errors='replace'))
    found = re.search(rb'Drive ([A-Z]): is disk ' + disk.group(1) + rb', partition 1', text)
    if not found:
        raise RuntimeError('the USB disk was not given a drive letter:\n'
                           + text.decode(errors='replace'))
    return found.group(1).decode()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('image', type=Path)
    parser.add_argument('--firmware', required=True, type=Path)
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    parser.add_argument('--timeout', type=float, default=30)
    parser.add_argument('--log', type=Path)
    args = parser.parse_args()
    checks = 0
    with tempfile.TemporaryDirectory(prefix='arm64-usb-') as name:
        directory = Path(name)
        boot_image = directory / 'boot.img'
        disk = directory / 'usbdisk.img'
        shutil.copyfile(args.image, boot_image)
        make_disk(disk)

        # 1. Root ports: keyboard input, then the disk read and written.
        machine = Machine(args, directory, boot_image, disk, hub=False)
        try:
            drive = boot(machine, hub=False)
            checks += 1
            machine.type('ver\r')
            if b'ARM DOS Version 4.00' not in machine.until(b'A:\\>'):
                raise RuntimeError('VER typed on the USB keyboard did not run')
            checks += 1
            machine.type('echo Shift-OK! [a=b]\r')
            if b'\nShift-OK! [a=b]\n' not in machine.until(b'A:\\>'):
                raise RuntimeError('shifted characters from the USB keyboard are wrong')
            checks += 1
            # Caps Lock, then Backspace editing.
            machine.sendkey('caps_lock')
            machine.type('echo caps')
            machine.sendkey('caps_lock')
            machine.type('x')
            machine.sendkey('backspace')
            machine.type('y\r')
            if b'\nCAPSy\n' not in machine.until(b'A:\\>'):
                raise RuntimeError('Caps Lock / Backspace on the USB keyboard failed')
            checks += 1
            # Ctrl-C from the USB keyboard reaches the break check (03h).
            machine.type('dostest ctrlc\r')
            machine.until(b'WAIT>')
            machine.sendkey('ctrl-c')
            text = machine.until(b'A:\\>')
            if b'^C' not in text or b'CTRL-C OK' not in text:
                raise RuntimeError('Ctrl-C on the USB keyboard did not break the program')
            checks += 1
            # The disk (commands over the serial port, which stays first).
            machine.serial(f'type {drive}:\\HELLO.TXT')
            if b'Hello from a USB disk' not in machine.until(b'A:\\>'):
                raise RuntimeError('could not read HELLO.TXT from the USB disk')
            checks += 1
            machine.serial(f'echo written natively>{drive}:\\NATIVE.TXT')
            machine.until(b'A:\\>')
            machine.serial(f'copy ARMTEST.TXT {drive}:\\')
            machine.until(b'A:\\>')
            machine.serial(f'md {drive}:\\SUBDIR')
            machine.until(b'A:\\>')
            machine.serial(f'copy {drive}:\\HELLO.TXT {drive}:\\SUBDIR\\COPY.TXT')
            machine.until(b'A:\\>')
            machine.serial(f'dir {drive}:\\')
            text = machine.until(b'A:\\>')
            if b'NATIVE' not in text or b'ARMTEST' not in text or b'USBDISK' not in text:
                raise RuntimeError('DIR of the USB disk is wrong:\n' + text.decode(errors='replace'))
            checks += 1
            machine.serial(f'type {drive}:\\SUBDIR\\COPY.TXT')
            if b'Hello from a USB disk' not in machine.until(b'A:\\>'):
                raise RuntimeError('reading back a copy on the USB disk failed')
            checks += 1
        finally:
            machine.close(args.log)
        check_disk(disk, {'HELLO.TXT': b'Hello from a USB disk\r\n',
                          'NATIVE.TXT': b'written natively\r\n',
                          'ARMTEST.TXT': b'ARM64 FAT read\r\n',
                          'SUBDIR/COPY.TXT': b'Hello from a USB disk\r\n'})
        checks += 1

        # 2. Behind a hub: the keyboard and the disk still work.
        machine = Machine(args, directory, boot_image, disk, hub=True)
        try:
            drive = boot(machine, hub=True)
            machine.type(f'type {drive}:native.txt\r')
            if b'written natively' not in machine.until(b'A:\\>'):
                raise RuntimeError('keyboard or disk behind the hub failed')
            checks += 1
        finally:
            machine.close(args.log.with_suffix('.hub.log') if args.log else None)
        # 3. A disk that never becomes ready (removable, no medium): the
        # TEST UNIT READY loop gives up within its 10 s limit, no letter is
        # assigned, and the keyboard still works.
        machine = Machine(args, directory, boot_image, disk, hub=False, empty=True)
        try:
            started = time.monotonic()
            text = machine.until(b'A:\\>', timeout=45)
            if b'not ready' not in text or b'USB: storage is disk' in text:
                raise RuntimeError('an empty USB drive was not refused:\n'
                                   + text.decode(errors='replace'))
            if time.monotonic() - started > 40:
                raise RuntimeError('an empty USB drive held up the boot')
            machine.type('ver\r')
            if b'ARM DOS Version 4.00' not in machine.until(b'A:\\>'):
                raise RuntimeError('keyboard failed next to an empty USB drive')
            checks += 1
        finally:
            machine.close(args.log.with_suffix('.empty.log') if args.log else None)
    print(f'PASS: USB on QEMU virt (xHCI, keyboard via monitor sendkey, mass storage '
          f'read/write verified with fsck.fat and mtools, hub, no-medium timeout), {checks} checks.')


if __name__ == '__main__':
    main()
