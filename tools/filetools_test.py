#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""MOVE.EXE, DELTREE.EXE and CHOICE.EXE under QEMU: put test trees on a copy
of the disk image with mtools, boot it as tools/smoke.py does, drive the
three programs at the prompt (the RAM disks of CONFIG.SYS, B: C: D:, are the
other drives), then check the image with fsck.fat and mtools."""
import argparse
import os
from pathlib import Path
import random
import re
import selectors
import shutil
import struct
import subprocess
import tempfile
import time

MTOOLS_ENV = dict(os.environ, MTOOLS_SKIP_CHECK='1', MTOOLS_NO_VFAT='0', TZ='UTC')
STAMP = 981173106                       # 2001-02-03 04:05:06 UTC
STAMP_SHOWN = r'2001-02-03\s+4:05'
BIG = random.Random(1).randbytes(200_000)
DEEP = 100                              # levels of \d: a path of 207 characters
MANY = 130


class Disk:
    """The image's boot partition, through mtools."""
    def __init__(self, image, work):
        self.start = struct.unpack_from('<I', image.read_bytes()[:512], 454)[0]
        self.image, self.work = image, work
        self.spec = f'{image}@@{self.start * 512}'

    def run(self, *command, check=True):
        result = subprocess.run([command[0], '-i', self.spec, *command[1:]],
                                capture_output=True, env=MTOOLS_ENV)
        if check and result.returncode:
            raise RuntimeError(f'{command}: {result.stderr.decode(errors="replace")}')
        return result

    def put(self, name, data):
        source = self.work / 'source'
        source.write_bytes(data)
        os.utime(source, (STAMP, STAMP))
        self.run('mcopy', '-o', '-m', str(source), '::/' + name)

    def md(self, *names):
        self.run('mmd', *['::/' + n for n in names])

    def read(self, name):
        result = self.run('mtype', '::/' + name, check=False)
        return None if result.returncode else result.stdout

    def exists(self, name):
        return self.run('mdir', '-a', '::/' + name, check=False).returncode == 0

    def listing(self, name):
        return self.run('mdir', '-a', '::/' + name).stdout.decode(errors='replace')

    def attributes(self, name):
        line = self.run('mattrib', '::/' + name).stdout.decode()
        return set(line[:line.index(':')].replace(' ', ''))

    def fsck(self):
        part = self.work / 'partition.img'
        with self.image.open('rb') as disk, part.open('wb') as out:
            disk.seek(self.start * 512)
            shutil.copyfileobj(disk, out)
        result = subprocess.run(['fsck.fat', '-n', str(part)], capture_output=True, text=True)
        if result.returncode:
            raise RuntimeError('fsck.fat:\n' + result.stdout + result.stderr)


def populate(disk):
    disk.md('T', 'T/M1', 'T/DST', 'T/W', 'T/BIG', 'T/BIG3')
    for name in ('one', 'two', 'three', 'four', 'five', 'six', 'seven'):
        disk.put(f'T/M1/{name}.txt', f'{name}\r\n'.encode())
    for name in ('one', 'two'):
        disk.put(f'T/DST/{name}.txt', f'old {name}\r\n'.encode())
    disk.put('T/M1/Long File Name.text', b'long name\r\n')
    disk.put('T/M1/ro.txt', b'read only\r\n')
    disk.put('T/M1/ro2.txt', b'read only two\r\n')
    disk.put('T/M1/hid.txt', b'hidden\r\n')
    disk.put('T/M1/rodst.txt', b'protected\r\n')
    disk.run('mattrib', '+r', '::/T/M1/ro.txt', '::/T/M1/ro2.txt', '::/T/M1/rodst.txt')
    disk.run('mattrib', '+h', '::/T/M1/hid.txt')
    disk.put('T/big.bin', BIG)
    disk.put('T/dated.txt', b'dated\r\n')
    disk.put('T/YES.TXT', b'y\r\ny\r\n')
    disk.put('T/ZZZ.TXT', b'zzz\r\n')
    for letter in 'abc':
        disk.put(f'T/W/{letter}.tmp', letter.encode() * 3)
    for index in range(MANY):
        disk.put(f'T/BIG/f{index:03d}.dat', f'file {index}\r\n'.encode())
        disk.put(f'T/BIG3/g{index:03d}.dat', b'x')
    # Directory moves.
    disk.md('T/DIR1', 'T/DIR1/SUB', 'T/HOLD', 'T/CW', 'T/CW/IN', 'T/CW2')
    disk.put('T/DIR1/SUB/in.txt', b'inside\r\n')
    # DELTREE: special attributes at several levels, and a deep tree.
    disk.md('T/DT', 'T/DT/RODIR', 'T/DT/HDIR', 'T/DT/HDIR/EMPTY')
    for name, flag in (('DT/r.txt', '+r'), ('DT/h.txt', '+h'), ('DT/s.txt', '+s'),
                       ('DT/RODIR/all.txt', '+r')):
        disk.put('T/' + name, b'x')
        disk.run('mattrib', flag, '::/T/' + name)
    disk.run('mattrib', '+h', '+s', '::/T/DT/RODIR/all.txt')
    disk.run('mattrib', '+r', '::/T/DT/RODIR')
    disk.run('mattrib', '+h', '::/T/DT/HDIR')
    path = 'T/DEEP'
    disk.md(path)
    for level in range(DEEP):
        path += '/d'
        disk.md(path)
        if level % 25 == 0 or level == DEEP - 1:
            disk.put(path + '/leaf.txt', b'leaf')
    # A tree DOS paths cannot reach the bottom of (over 255 characters).
    path = 'T/LONG'
    disk.md(path)
    for level in range(10):
        path += f'/level{level}-' + 'n' * 20
        disk.md(path)
        disk.put(path + '/f', b'x')
    disk.put('T/LONG/shallow.txt', b'x')
    disk.md('T/OPEN', 'T/OPEN/a', 'T/OPEN/m', 'T/OPEN/z', 'T/Two Words', 'T/Two Words/sub')
    for name in ('T/OPEN/a/1', 'T/OPEN/m/2', 'T/OPEN/z/3', 'T/OPEN/4', 'T/Two Words/sub/k',
                 'T/Two Words/stay'):
        disk.put(name, b'x')
    disk.md('T/GL', 'T/GL/match1', 'T/KEEP', 'T/JN', 'T/JN/MNT')
    disk.put('T/GL/match1/in', b'x')
    disk.put('T/GL/match2', b'x')
    disk.put('T/GL/other', b'x')


class Session:
    def __init__(self, args, image):
        machine = 'virt' if args.mode == 'native' else 'virt,acpi=off'
        cmd = [args.qemu, '-machine', machine, '-cpu', 'cortex-a72', '-m', '256',
               '-bios', str(args.firmware), '-drive', f'file={image},format=raw,if=none,id=dos',
               '-device', 'virtio-blk-pci,drive=dos', '-nographic', '-monitor', 'none',
               '-net', 'none', '-no-reboot', '-boot', 'menu=on,splash-time=0']
        self.timeout = args.timeout
        # The firmware's console shows BEL as '?'.
        self.beep = b'\x07' if args.mode == 'native' else b'?'
        self.process = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.output = bytearray()
        self.seen = 0
        self.checks = 0

    def until(self, expected, timeout=None):
        """Waits for expected (a bytes regex) in the output not yet used."""
        deadline = time.monotonic() + (timeout or self.timeout)
        while True:
            text = re.sub(rb'\x1b\[[0-9;=?]*[A-Za-z]', b'',
                          self.output[self.seen:]).replace(b'\r', b'')
            if re.search(expected, text):
                self.seen = len(self.output)
                return text
            if b'CPU exception' in text or b'Synchronous Exception' in text \
                    or b'Protection fault' in text:
                for _ in range(60):
                    for key, _ in self.selector.select(timeout=0.05):
                        self.output.extend(os.read(key.fileobj.fileno(), 65536))
                text = self.output[self.seen:]
                raise RuntimeError('A program faulted:\n' + text.decode(errors='replace'))
            if time.monotonic() > deadline:
                raise RuntimeError(f'timed out waiting for {expected!r}:\n' +
                                   self.output[-1500:].decode(errors='replace'))
            for key, _ in self.selector.select(timeout=0.05):
                chunk = os.read(key.fileobj.fileno(), 65536)
                if not chunk:
                    raise RuntimeError('QEMU exited')
                self.output.extend(chunk)

    def type(self, keys):
        self.process.stdin.write(keys.encode())
        self.process.stdin.flush()

    def expect(self, text, wanted, absent, line):
        if line.startswith('dir '):     # names keep the case they were made with
            wanted = [w.upper() for w in wanted]
            absent = [a.upper() for a in absent]
            text = text.upper()
        for item in wanted:
            if item not in text:
                raise RuntimeError(f'{line!r}: expected {item!r} in:\n' +
                                   text.decode(errors='replace'))
        for item in absent:
            if item in text:
                raise RuntimeError(f'{line!r}: unexpected {item!r} in:\n' +
                                   text.decode(errors='replace'))
        self.checks += 1

    def command(self, line, *wanted, code=None, absent=(), answers=(), prompt=rb'A:\\>'):
        """Runs line; answers is a list of (regex to wait for, keys)."""
        self.type(line + '\r')
        text = b''
        for question, keys in answers:
            text += self.until(question)
            self.type(keys)
        text += self.until(prompt)
        self.expect(text, wanted, absent, line)
        if code is not None:
            self.type('el\r')
            result = self.until(prompt)
            self.expect(result, [b'code:%d\n' % code], (), line + ' (ERRORLEVEL)')
        return text

    def close(self):
        self.selector.close()
        self.process.terminate()
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()


def choice_checks(s):
    s.command('CHOICE /?', b'CHOICE [/C[:]choices]', code=0)
    s.command('CHOICE', b'[Y,N]?Y\n', code=1, answers=[(rb'\[Y,N\]\?', 'y')])
    s.command('CHOICE Go on', b'Go on[Y,N]?N\n', code=2, answers=[(rb'\]\?', 'N')])
    # An invalid key beeps and is not accepted.
    s.command('CHOICE /C:abc Pick one', b'Pick one[A,B,C]?' + s.beep + b'C\n', code=3,
              answers=[(rb'\]\?', 'z'), (re.escape(s.beep), 'c')])
    s.command('CHOICE/Cxyz/N Silent', b'Silent', code=2, absent=(b'[X',),
              answers=[(rb'Silent', 'y')])
    s.command('CHOICE /S /C:aA', b'[a,A]?A\n', code=2, answers=[(rb'\]\?', 'A')])
    s.command('CHOICE /c:ab "a/b or c, d"', b'a/b or c, d[A,B]?B\n', code=2,
              answers=[(rb'\]\?', 'b')])
    started = time.monotonic()
    s.command('CHOICE /C:abc /T:c,3 wait', b'wait[A,B,C]?C\n', code=3)
    if not 2.0 < time.monotonic() - started < 12:
        raise RuntimeError('CHOICE /T:c,3 did not wait about three seconds')
    s.command('CHOICE /Tn,0', b'[Y,N]?N\n', code=2)
    s.command('CHOICE /T:n,30', b'[Y,N]?' + s.beep + b'Y\n', code=1,
              answers=[(rb'\]\?', 'q'), (re.escape(s.beep), 'y')])
    s.command('echo n| CHOICE', b'[Y,N]?N\n', code=2)
    s.command('CHOICE <T\\YES.TXT', b'[Y,N]?Y\n', code=1)
    s.command('CHOICE <T\\ZZZ.TXT', b'[Y,N]?', code=255)
    s.command('CHOICE <NUL', b'[Y,N]?', code=255)
    s.command('CHOICE /T:n,1 <NUL', b'[Y,N]?N\n', code=2)
    s.command('CHOICE /T:y,1 <T\\ZZZ.TXT', b'Y\n', code=1)
    s.command('CHOICE /C:abc ctrl', b'^C', code=0, answers=[(rb'\]\?', '\x03')])
    s.command('CHOICE /T:y,60 ctrl', b'^C', code=0, answers=[(rb'\]\?', '\x03')])
    # The time out runs on across midnight.
    s.command('TIME 23:59:58')
    started = time.monotonic()
    s.command('CHOICE /T:n,4 midnight', b'midnight[Y,N]?N\n', code=2)
    if not 2.5 < time.monotonic() - started < 14:
        raise RuntimeError('CHOICE /T across midnight did not wait about four seconds')
    s.command('TIME 12:00')
    s.command('CHOICE /T:x,5', b'Timeout default not in', code=255)
    s.command('CHOICE /T:y,100', b'Incorrect timeout syntax', code=255)
    s.command('CHOICE /T:y', b'Incorrect timeout syntax', code=255)
    s.command('CHOICE /Q', b'Invalid switch', code=255)
    s.command('CHOICE /C:', b'Invalid switch', code=255)


def move_checks(s):
    s.command('MOVE /?', b'MOVE [/Y | /-Y]', code=0)
    s.command('MOVE', b'Required parameter missing', code=1)
    s.command('MOVE T\\M1\\one.txt', b'Required parameter missing', code=1)
    s.command('MOVE /Q a b', b'Invalid switch', code=1)
    s.command('MOVE a b c', b'Invalid parameter', code=1)
    s.command('MOVE T\\nothing T\\DST', b'File not found - T\\nothing', code=1)
    s.command('MOVE T\\M1\\one.txt T\\*.x', b'Invalid destination', code=1)
    s.command('MOVE T\\M1\\one.txt NUL', b'Invalid destination', code=1)
    s.command('MOVE T\\M1\\one.txt T\\no\\such', b'[Path not found]', code=1)
    # Rename, and into a directory.
    s.command('MOVE T\\M1\\three.txt T\\M1\\drei.txt',
              b'a:\\t\\m1\\three.txt => a:\\t\\m1\\drei.txt [ok]', code=0)
    s.command('MOVE T\\dated.txt T\\DST', b'a:\\t\\dated.txt => a:\\t\\dst\\dated.txt [ok]', code=0)
    # A comma list; several sources need a directory.
    s.command('MOVE T\\M1\\four.txt, T\\M1\\five.txt T\\uno', code=1,
              answers=[(rb'Make directory "T\\uno"\? \[yn\]', 'n')])
    s.command('MOVE T\\M1\\four.txt,T\\M1\\five.txt T\\big.bin',
              b'Cannot move multiple files to a single file', code=1)
    s.command('MOVE T\\M1\\four.txt,T\\M1\\five.txt T\\DST',
              b'four.txt => a:\\t\\dst\\four.txt [ok]', b'five.txt => a:\\t\\dst\\five.txt [ok]',
              code=0)
    s.command('MOVE T\\W\\*.tmp T\\W2', b'c.tmp => a:\\t\\w2\\c.tmp [ok]', code=0,
              answers=[(rb'\[yn\]', 'y')])
    # More than a hundred files.
    text = s.command('MOVE T\\BIG\\*.dat T\\BIG2', b'f129.dat => a:\\t\\big2\\f129.dat [ok]',
                     code=0, answers=[(rb'\[yn\]', 'y')])
    if text.count(b'[ok]') != MANY:
        raise RuntimeError(f'MOVE moved {text.count(b"[ok]")} of {MANY} files')
    # Overwriting.
    ask = rb'Overwrite a:\\t\\dst\\one.txt \(Yes/No/All\)\?'
    s.command('MOVE T\\M1\\one.txt T\\DST', code=1, answers=[(ask, 'n')], absent=(b'[ok]',))
    s.command('type T\\DST\\one.txt', b'old one')
    s.command('MOVE T\\M1\\one.txt T\\DST', b'[ok]', code=0, answers=[(ask, 'x'), (ask, 'y')])
    s.command('type T\\DST\\one.txt', b'one', absent=(b'old',))
    s.command('echo again>T\\M1\\one.txt')
    s.command('echo again2>T\\M1\\two.txt')
    s.command('MOVE T\\M1\\one.txt,T\\M1\\two.txt T\\DST', b'two.txt [ok]', code=0,
              answers=[(ask, 'a')])
    s.command('echo y1>T\\M1\\one.txt')
    s.command('MOVE /Y T\\M1\\one.txt T\\DST', b'[ok]', code=0, absent=(b'Overwrite',))
    s.command('set COPYCMD=/Y')
    s.command('echo y2>T\\M1\\one.txt')
    s.command('MOVE T\\M1\\one.txt T\\DST', b'[ok]', code=0, absent=(b'Overwrite',))
    s.command('echo y3>T\\M1\\one.txt')
    s.command('MOVE /-Y T\\M1\\one.txt T\\DST', code=1, answers=[(ask, 'n')])
    s.command('set COPYCMD=')
    # Read-only and hidden.
    s.command('MOVE /Y T\\M1\\six.txt T\\M1\\rodst.txt', b'[Access denied]', code=1)
    s.command('MOVE T\\M1\\hid.txt T\\DST', b'File not found', code=1)
    s.command('MOVE T\\M1\\ro.txt T\\DST', b'[ok]', code=0)
    # A file never overwrites itself, however it is named.
    s.command('MOVE /Y T\\M1\\six.txt T\\M1\\six.txt', b'onto itself', code=1)
    s.command('MOVE /Y T\\M1\\six.txt t\\dst\\..\\M1\\SIX.TXT', b'onto itself', code=1)
    s.command('MOVE /Y T\\M1\\six.txt T\\M1', b'onto itself', code=1)
    s.command('SUBST E: A:\\T\\M1')
    s.command('MOVE /Y E:\\six.txt A:\\T\\M1\\six.txt', b'onto itself', code=1)
    s.command('MOVE /Y A:\\T\\M1\\six.txt E:', b'onto itself', code=1)
    s.command('SUBST E: /D')
    s.command('MOVE /Y "T\\M1\\Long File Name.text" T\\M1\\LONGFI~1.TEX', b'onto itself', code=1)
    s.command('MOVE /Y T\\M1\\LONGFI~1.TEX "T\\M1\\long file name.TEXT"', b'onto itself', code=1)
    s.command('type T\\M1\\six.txt', b'six')
    s.command('MOVE "T\\M1\\Long File Name.text" "T\\DST\\A Longer Quoted Name.text"', b'[ok]',
              code=0)
    s.command('MOVE "T\\M1"\\seven.txt "T\\DST"\\sept.txt', b'[ok]', code=0)
    s.command('MOVE T\\DST\\sept.txt T\\M1\\seven.txt', b'[ok]', code=0)
    # Directories.
    s.command('MOVE T\\DIR1 T\\DIR1\\SUB', b'[Cannot move a directory into itself]', code=1)
    s.command('MOVE T\\DIR1 T\\DIR1\\NEW', b'[Cannot move a directory into itself]', code=1)
    s.command('MOVE \\ T\\x', b'[Cannot move this directory]', code=1)
    s.command('MOVE T\\DIR1\\. T\\x', b'[Cannot move this directory]', code=1)
    s.command('MOVE T\\DIR1 T\\big.bin', b'onto a file', code=1)
    s.command('MOVE T\\DIR1 B:\\DIR1', b'another drive', code=1)
    s.command('cd \\T\\CW\\IN', prompt=rb'A:\\T\\CW\\IN>')
    s.command('MOVE \\T\\CW \\T\\CWX', b'current directory', prompt=rb'A:\\T\\CW\\IN>')
    s.command('cd \\', prompt=rb'A:\\>')
    s.command('MOVE T\\DIR1\\ T\\DIR2', b'a:\\t\\dir1 => a:\\t\\dir2 [ok]', code=0)
    s.command('MOVE T\\DIR2 T\\HOLD', b'a:\\t\\dir2 => a:\\t\\hold\\dir2 [ok]', code=0)
    # To another drive and back: contents, date and attributes survive.
    s.command('MOVE T\\big.bin B:\\', b'a:\\t\\big.bin => b:\\big.bin [ok]', code=0)
    s.command('dir A:\\T\\big.bin', b'FILE NOT FOUND')
    s.command('dir B:\\', b'BIG      BIN')
    s.command('MOVE B:\\big.bin A:\\T\\back.bin', b'[ok]', code=0)
    s.command('dir B:\\big.bin', b'FILE NOT FOUND')
    s.command('MOVE T\\M1\\ro2.txt B:', b'[ok]', code=0)
    s.command('attrib B:\\ro2.txt', b'R')
    s.command('del B:\\ro2.txt', b'Access denied')
    s.command('MOVE B:\\ro2.txt T\\DST', b'[ok]', code=0)
    s.command('dir B:\\ro2.txt', b'FILE NOT FOUND')
    # Cross-drive overwrite, and a full destination: D: holds 128 KB.
    s.command('echo keep me>D:\\keep.txt')
    s.command('echo new text>T\\M1\\keep.txt')
    s.command('MOVE /Y T\\back.bin D:\\keep.txt', b'[Insufficient disk space]', code=1)
    s.command('type D:\\keep.txt', b'keep me')
    s.command('dir D:\\', b'KEEP     TXT', absent=(b'~M', b'BACK'))
    s.command('MOVE /Y T\\back.bin D:\\', b'[Insufficient disk space]', code=1)
    s.command('dir D:\\', absent=(b'BACK',))
    s.command('dir T\\back.bin', b'BACK     BIN')
    s.command('MOVE /Y T\\M1\\keep.txt D:\\', b'[ok]', code=0)
    s.command('type D:\\keep.txt', b'new text', absent=(b'keep me',))
    s.command('dir D:\\', absent=(b'~M',))
    # Ctrl-C at the question ends the program with nothing changed.
    s.command('echo z>T\\M1\\one.txt')
    s.command('MOVE /-Y T\\M1\\one.txt T\\DST', b'^C', code=0, absent=(b'[ok]',),
              answers=[(ask, '\x03')])
    s.command('dir T\\M1\\one.txt', b'ONE      TXT')
    # The end of redirected input answers No.
    s.command('MOVE /-Y T\\M1\\one.txt T\\DST <NUL', code=1, absent=(b'[ok]',))


def deltree_checks(s):
    s.command('DELTREE /?', b'DELTREE [/Y]', code=0)
    s.command('DELTREE', b'Required parameter missing', code=1)
    s.command('DELTREE /Z T\\KEEP', b'Invalid switch', code=1)
    s.command('DELTREE T\\nothing', b'File not found', code=1)
    s.command('DELTREE /Y \\', b'Cannot delete the root', code=1)
    s.command('DELTREE /Y A:\\', b'Cannot delete the root', code=1)
    s.command('DELTREE /Y T\\..', b'current or parent', code=1)
    s.command('DELTREE /Y .', b'current or parent', code=1)
    s.command('DELTREE /Y B:', b'current or parent', code=1)
    s.command('cd \\T\\CW\\IN', prompt=rb'A:\\T\\CW\\IN>')
    for name in ('\\T\\CW', '\\T\\CW\\IN', '\\T'):
        s.command('DELTREE /Y ' + name, b'Cannot delete a current directory',
                  prompt=rb'A:\\T\\CW\\IN>')
    s.command('cd \\', prompt=rb'A:\\>')
    # A wildcard: the current directory's tree stays, the other goes.
    s.command('cd \\T\\CW\\IN', prompt=rb'A:\\T\\CW\\IN>')
    s.command('DELTREE /Y \\T\\CW*', b'Cannot delete a current directory - \\T\\CW\n',
              b'Deleting \\T\\CW2...', prompt=rb'A:\\T\\CW\\IN>')
    s.command('cd \\', prompt=rb'A:\\>')
    # Prompts.
    s.command('DELTREE T\\M1\\seven.txt', code=1,
              answers=[(rb'Delete file "T\\M1\\seven.txt"\? \[yn\]', 'n')])
    s.command('type T\\M1\\seven.txt', b'seven')
    s.command('DELTREE T\\M1\\seven.txt', b'Deleting T\\M1\\seven.txt...', code=0,
              answers=[(rb'\[yn\]', 'y')])
    ask = rb'Delete directory "T\\DT" and all its subdirectories\? \[yn\]'
    s.command('DELTREE T\\DT', code=1, answers=[(ask, 'n')], absent=(b'Deleting',))
    s.command('DELTREE T\\DT\\', b'Deleting T\\DT...', code=0, answers=[(ask, 'y')])
    s.command('DELTREE <NUL T\\KEEP', code=1, absent=(b'Deleting',))
    s.command('DELTREE T\\GL\\match*', b'Deleting T\\GL\\match1...', b'Deleting T\\GL\\match2...',
              code=0, answers=[(rb'"T\\GL\\match[12]".*\[yn\]', 'y'), (rb'\[yn\]', 'y')])
    s.command('DELTREE /Y T\\DEEP', b'Deleting T\\DEEP...', code=0, absent=(b'Cannot', b'long'))
    s.command('DELTREE /Y T\\BIG3 T\\BIG2', b'Deleting T\\BIG2...', code=0, absent=(b'Cannot',))
    # Deeper than a DOS path reaches: said, and it still ends.
    s.command('DELTREE /Y T\\LONG', b'Path too long - T\\LONG\\level0', code=1)
    # A drive joined below the tree is another drive: left alone.
    s.command('echo other>C:\\other.txt')
    s.command('JOIN C: A:\\T\\JN\\MNT')
    s.command('DELTREE /Y T\\JN', b'Cannot delete T\\JN\\MNT', code=1)
    s.command('JOIN C: /D')
    s.command('type C:\\other.txt', b'other')
    # A file that cannot be deleted (open for redirection): the rest goes,
    # and the walk ends.
    s.command('DELTREE /Y T\\OPEN >T\\OPEN\\m\\log', code=1)
    s.command('type T\\OPEN\\m\\log', b'Cannot delete', b'log - Access denied')
    # A quote ends nothing: this is one name, not "T\Two Words" and "\sub".
    s.command('DELTREE /Y "T\\Two Words"\\sub', code=0)
    # The other drive, several names at once.
    s.command('md B:\\X')
    s.command('md B:\\X\\Y')
    s.command('echo 1>B:\\X\\Y\\f')
    s.command('echo 1>B:\\g')
    s.command('DELTREE /y B:\\X B:\\g', b'Deleting B:\\X...', b'Deleting B:\\g...', code=0)
    s.command('dir B:\\', b'FILE NOT FOUND')


def check_disk(disk):
    disk.fsck()

    def gone(*names):
        for name in names:
            if disk.exists(name):
                raise RuntimeError(f'{name} still exists')

    def content(name, data):
        if disk.read(name) != data:
            raise RuntimeError(f'{name} has the wrong contents: {disk.read(name)!r:.80}')

    def dated(name):
        listing = disk.listing(name)
        if not re.search(STAMP_SHOWN, listing):
            raise RuntimeError(f'{name} lost its date:\n{listing}')

    gone('T/big.bin', 'T/dated.txt', 'T/M1/three.txt', 'T/M1/four.txt', 'T/M1/ro.txt',
         'T/M1/ro2.txt', 'T/DIR1', 'T/DIR2', 'T/CW2', 'T/M1/seven.txt', 'T/DT', 'T/GL/match1',
         'T/GL/match2', 'T/DEEP', 'T/BIG2', 'T/BIG3', 'T/uno', 'T/W/a.tmp')
    content('T/back.bin', BIG)
    dated('T/back.bin')
    content('T/DST/dated.txt', b'dated\r\n')
    dated('T/DST/dated.txt')
    content('T/M1/drei.txt', b'three\r\n')
    content('T/DST/four.txt', b'four\r\n')
    content('T/DST/ro2.txt', b'read only two\r\n')
    dated('T/DST/ro2.txt')
    content('T/DST/ro.txt', b'read only\r\n')
    for name in ('T/DST/ro.txt', 'T/DST/ro2.txt', 'T/M1/rodst.txt'):
        if 'R' not in disk.attributes(name):
            raise RuntimeError(f'{name} is no longer read-only')
    content('T/M1/rodst.txt', b'protected\r\n')
    content('T/M1/six.txt', b'six\r\n')
    content('T/M1/hid.txt', b'hidden\r\n')
    content('T/DST/A Longer Quoted Name.text', b'long name\r\n')
    content('T/HOLD/dir2/SUB/in.txt', b'inside\r\n')
    gone('T/OPEN/a', 'T/OPEN/z', 'T/OPEN/4', 'T/OPEN/m/2', 'T/Two Words/sub')
    content('T/Two Words/stay', b'x')
    gone('T/LONG/shallow.txt')
    content('T/W2/b.tmp', b'bbb')
    content('T/W2/c.tmp', b'ccc')
    for name in ('T/CW/IN', 'T/KEEP', 'T/GL/other', 'T/JN/MNT'):
        if not disk.exists(name):
            raise RuntimeError(f'{name} was deleted')
    for name in ('T/DST', 'T/M1', 'T', 'T/W2'):
        if '~M' in disk.listing(name):
            raise RuntimeError(f'a temporary file was left in {name}')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('image', type=Path)
    parser.add_argument('--firmware', required=True, type=Path)
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    parser.add_argument('--timeout', type=float, default=30)
    parser.add_argument('--log', type=Path)
    parser.add_argument('--mode', choices=['native', 'firmware'], default='native',
                        help='firmware: boot without ACPI so the kernel stays on UEFI')
    args = parser.parse_args()
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix='arm64-filetools-') as directory:
        work = Path(directory)
        image = work / 'test.img'
        shutil.copyfile(args.image, image)
        disk = Disk(image, work)
        populate(disk)
        s = Session(args, image)
        try:
            s.until(rb'A:\\>')
            s.command('echo @echo code:%ERRORLEVEL%>EL.BAT')
            choice_checks(s)
            move_checks(s)
            deltree_checks(s)
        finally:
            s.close()
            if args.log:
                args.log.write_bytes(s.output)
        check_disk(disk)
    print(f'PASS: MOVE, DELTREE and CHOICE ({args.mode} mode): {s.checks} console checks, '
          f'files and dates verified with mtools, fsck.fat clean, '
          f'{time.monotonic() - started:.0f} s.')


if __name__ == '__main__':
    main()
