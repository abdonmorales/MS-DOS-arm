#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""UNDELETE, SCANDISK and DEFRAG under QEMU. FAT12, FAT16 and FAT32 volumes
are built with mkfs.fat and mtools, damaged or fragmented by editing bytes
here, and attached as extra virtio disks. After each session the volumes are
checked with fsck.fat -n and every file is compared by SHA-256, using a FAT
reader written here (independent of the kernel's)."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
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

ENV = dict(os.environ, MTOOLS_SKIP_CHECK='1', MTOOLS_NO_VFAT='0')
MIB = 1 << 20
START = 2048                    # first sector of the partition
PTYPE = {12: 0x01, 16: 0x06, 32: 0x0c}
SECTORS = {12: 8192, 16: 32768, 32: 81920}      # partition sizes
CLUSTER_SECTORS = {12: 4, 16: 4, 32: 1}


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()[:16]


def pattern(seed, size):
    return random.Random(seed).randbytes(size)


# ---------------------------------------------------------------------------
# Host side FAT access.
class Fat:
    def __init__(self, path, offset=START * 512):
        self.path, self.offset = Path(path), offset
        self.data = bytearray(self.path.read_bytes())
        b = self.data[offset:offset + 512]
        self.bps = struct.unpack_from('<H', b, 11)[0]
        self.spc = b[13]
        self.reserved = struct.unpack_from('<H', b, 14)[0]
        self.nfats = b[16]
        self.root_entries = struct.unpack_from('<H', b, 17)[0]
        total = struct.unpack_from('<H', b, 19)[0] or struct.unpack_from('<I', b, 32)[0]
        self.fat_secs = struct.unpack_from('<H', b, 22)[0] or struct.unpack_from('<I', b, 36)[0]
        self.root_start = self.reserved + self.nfats * self.fat_secs
        self.data_start = self.root_start + (self.root_entries * 32 + self.bps - 1) // self.bps
        self.nclus = (total - self.data_start) // self.spc
        self.type = 12 if self.nclus < 4085 else 16 if self.nclus < 65525 else 32
        self.root_cluster = struct.unpack_from('<I', b, 44)[0] if self.type == 32 else 0
        self.cb = self.spc * self.bps
        self.eoc = {12: 0xfff, 16: 0xffff, 32: 0x0fffffff}[self.type]
        self.bad = self.eoc - 8

    def save(self):
        self.path.write_bytes(self.data)

    def sector(self, n):
        return self.offset + n * self.bps

    def fat_offset(self, copy):
        return self.sector(self.reserved + copy * self.fat_secs)

    def get(self, c, copy=0):
        o = self.fat_offset(copy)
        if self.type == 12:
            v = struct.unpack_from('<H', self.data, o + c + c // 2)[0]
            return v >> 4 if c & 1 else v & 0xfff
        if self.type == 16:
            return struct.unpack_from('<H', self.data, o + c * 2)[0]
        return struct.unpack_from('<I', self.data, o + c * 4)[0] & 0x0fffffff

    def set(self, c, v, copies=None):
        for copy in range(self.nfats) if copies is None else copies:
            o = self.fat_offset(copy)
            if self.type == 12:
                p = o + c + c // 2
                old = struct.unpack_from('<H', self.data, p)[0]
                old = (old & 0x000f) | (v << 4) if c & 1 else (old & 0xf000) | v
                struct.pack_into('<H', self.data, p, old & 0xffff)
            elif self.type == 16:
                struct.pack_into('<H', self.data, o + c * 2, v)
            else:
                struct.pack_into('<I', self.data, o + c * 4, v)

    def is_eoc(self, v):
        return v >= self.eoc - 7

    def chain(self, c):
        out, seen = [], set()
        while 2 <= c < self.nclus + 2:
            check(c not in seen, f'{self.path.name}: loop in a chain at {c}')
            seen.add(c)
            out.append(c)
            c = self.get(c)
        return out

    def free_clusters(self):
        return [c for c in range(2, self.nclus + 2) if self.get(c) == 0]

    def cluster_offset(self, c):
        return self.sector(self.data_start + (c - 2) * self.spc)

    def cluster(self, c):
        o = self.cluster_offset(c)
        return bytes(self.data[o:o + self.cb])

    def dir_slots(self, cluster):
        """Byte offsets of the 32-byte slots of a directory (0: the root)."""
        if cluster == 0 and self.type != 32:
            base = self.sector(self.root_start)
            return [base + i * 32 for i in range(self.root_entries)]
        out = []
        for c in self.chain(cluster or self.root_cluster):
            out += [self.cluster_offset(c) + i for i in range(0, self.cb, 32)]
        return out

    def entries(self, cluster=0, prefix=''):
        """Live entries below `cluster`, depth first."""
        parts = []
        for slot in self.dir_slots(cluster):
            e = self.data[slot:slot + 32]
            if e[0] == 0:
                break
            if e[0] == 0xe5:
                parts = []
                continue
            if e[11] == 0x0f:
                piece = bytes(e[1:11] + e[14:26] + e[28:32]).decode('utf-16-le', 'replace')
                parts.insert(0, (piece, slot, e[13]))
                continue
            if e[11] & 8:
                parts = []
                continue
            short = e[:8].decode('latin-1').rstrip()
            if e[8:11] != b'   ':
                short += '.' + e[8:11].decode('latin-1').rstrip()
            total = 0
            for byte in e[:11]:
                total = (((total & 1) << 7) + (total >> 1) + byte) & 0xff
            if any(c != total for _, _, c in parts):
                parts = []
            name = ''.join(p for p, _, _ in parts).split('\0')[0].rstrip('\uffff') if parts else short
            lfn = [s for _, s, _ in parts]
            parts = []
            if e[:1] == b'.':
                continue
            first = struct.unpack_from('<H', e, 26)[0]
            if self.type == 32:
                first |= struct.unpack_from('<H', e, 20)[0] << 16
            item = dict(path=prefix + name, short=short, attr=e[11], cluster=first,
                        size=struct.unpack_from('<I', e, 28)[0], slot=slot, lfn=lfn,
                        parent=cluster)
            yield item
            if e[11] & 0x10 and 2 <= first < self.nclus + 2:
                yield from self.entries(first, prefix + name + '/')

    def find(self, path):
        for item in self.entries():
            if item['path'].upper() == path.upper():
                return item
        raise RuntimeError(f'{self.path.name}: {path} is not in the volume')

    def read(self, item):
        data = b''.join(self.cluster(c) for c in self.chain(item['cluster']))
        check(len(data) >= item['size'], f"{self.path.name}: {item['path']}: chain too short")
        return data[:item['size']]

    def hashes(self):
        return {i['path']: digest(self.read(i)) for i in self.entries() if not i['attr'] & 0x10}

    def set_first(self, item, c):
        struct.pack_into('<H', self.data, item['slot'] + 26, c & 0xffff)
        if self.type == 32:
            struct.pack_into('<H', self.data, item['slot'] + 20, c >> 16)

    def relocate(self, path, clusters):
        """Moves a file to the given free clusters, in that order."""
        item = self.find(path)
        old = self.chain(item['cluster'])
        check(len(old) == len(clusters), f'relocate {path}: {len(old)} clusters needed')
        content = [self.cluster(c) for c in old]
        for c in old:
            self.set(c, 0)
        for i, (c, data) in enumerate(zip(clusters, content)):
            check(self.get(c) == 0, f'relocate {path}: cluster {c} is in use')
            o = self.cluster_offset(c)
            self.data[o:o + self.cb] = data
            self.set(c, clusters[i + 1] if i + 1 < len(clusters) else self.eoc)
        self.set_first(item, clusters[0])


class Volume:
    """A disk image with one MBR partition holding a FAT of `bits`."""

    def __init__(self, directory, name, bits, files=(), dirs=()):
        self.path = Path(directory) / f'{name}.img'
        self.bits = bits
        sectors = SECTORS[bits]
        fs = self.path.with_suffix('.fs')
        subprocess.run(['mkfs.fat', '-C', '-F', str(bits), '-s', str(CLUSTER_SECTORS[bits]),
                        '-n', name.upper()[:11], '-i', '1234ABCD', str(fs), str(sectors // 2)],
                       check=True, capture_output=True)
        for d in dirs:
            subprocess.run(['mmd', '-i', str(fs), '::/' + d], check=True, env=ENV)
        source = Path(directory) / f'{name}.src'
        for target, data in files:
            source.write_bytes(data)
            subprocess.run(['mcopy', '-i', str(fs), str(source), '::/' + target], check=True, env=ENV)
        disk = bytearray((START + sectors) * 512)
        disk[446:462] = struct.pack('<B3sB3sII', 0, b'\xfe\xff\xff', PTYPE[bits], b'\xfe\xff\xff',
                                    START, sectors)
        disk[510:512] = b'\x55\xaa'
        disk[START * 512:] = fs.read_bytes()
        fs.unlink()
        self.path.write_bytes(disk)

    def fat(self):
        return Fat(self.path)

    def fsck(self):
        part = self.path.with_suffix('.part')
        with self.path.open('rb') as disk, part.open('wb') as out:
            disk.seek(START * 512)
            shutil.copyfileobj(disk, out)
        result = subprocess.run(['fsck.fat', '-n', str(part)], capture_output=True, text=True)
        part.unlink()
        return result.returncode, result.stdout

    def check_clean(self, what):
        code, text = self.fsck()
        check(code == 0, f'{what}: fsck.fat {self.path.name}:\n{text}')


def check_boot_volume(image, what):
    start = struct.unpack_from('<I', image.read_bytes()[:512], 454)[0]
    part = image.with_suffix('.part')
    with image.open('rb') as disk, part.open('wb') as out:
        disk.seek(start * 512)
        shutil.copyfileobj(disk, out)
    result = subprocess.run(['fsck.fat', '-n', str(part)], capture_output=True, text=True)
    part.unlink()
    check(result.returncode == 0, f'{what}: fsck.fat of the boot disk:\n{result.stdout}')


# ---------------------------------------------------------------------------
class Session:
    """One QEMU run: the boot disk (a copy) plus extra virtio disks."""
    checks = 0

    def __init__(self, args, directory, name, disks=(), mode='native', disk_options=()):
        self.args, self.name = args, name
        self.directory = Path(directory)
        self.image = self.directory / f'{name}-boot.img'
        shutil.copyfile(args.image, self.image)
        start = struct.unpack_from('<I', self.image.read_bytes()[:512], 454)[0]
        self.spec = f'{self.image}@@{start * 512}'
        self.disks = list(disks)
        self.disk_options = dict(disk_options)
        self.mode = mode
        self.output = bytearray()
        self.process = None

    def mcopy(self, name, data):
        source = self.directory / f'{self.name}.src'
        source.write_bytes(data)
        subprocess.run(['mcopy', '-o', '-i', self.spec, str(source), '::/' + name], check=True, env=ENV)

    def mtype(self, name):
        result = subprocess.run(['mtype', '-i', self.spec, '::/' + name], capture_output=True, env=ENV)
        check(result.returncode == 0, f'{name} is missing from the boot disk')
        return result.stdout

    def __enter__(self):
        machine = 'virt' if self.mode == 'native' else 'virt,acpi=off'
        drives = []
        for index, disk in enumerate([self.image] + [d.path for d in self.disks]):
            drive = f'file={disk},format=raw,if=none,id=d{index}'
            drive = self.disk_options.get(index, drive)
            drives += ['-drive', drive, '-device', f'virtio-blk-pci,drive=d{index}']
        cmd = [self.args.qemu, '-machine', machine, '-cpu', 'cortex-a72', '-m', '256',
               '-bios', str(self.args.firmware), *drives, '-nographic', '-monitor', 'none',
               '-net', 'none', '-no-reboot', '-boot', 'menu=on,splash-time=0']
        self.process = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.until(rb'A:\\>')
        return self

    def __exit__(self, *exc):
        self.kill()
        if self.args.log:
            log = self.args.log.with_name(f'{self.args.log.stem}-{self.name}.log')
            log.write_bytes(self.output)

    def kill(self):
        if self.process:
            self.selector.close()
            self.process.kill()
            self.process.wait()
            self.process = None

    def poll(self, timeout):
        for key, _ in self.selector.select(timeout=timeout):
            chunk = os.read(key.fileobj.fileno(), 65536)
            check(chunk, f'{self.name}: QEMU exited')
            self.output.extend(chunk)

    def until(self, expected, mark=None):
        """Reads until the pattern appears after `mark`; returns the text."""
        deadline = time.monotonic() + self.args.timeout
        mark = len(self.output) if mark is None else mark
        while True:
            text = re.sub(rb'\x1b\[[0-9;=?]*[A-Za-z]', b'', bytes(self.output[mark:]))
            if re.search(expected, text):
                return text.replace(b'\r\n', b'\n')
            check(b'CPU exception' not in text and b'Protection fault' not in text
                  and b'Synchronous Exception' not in text,
                  f'{self.name}: a program faulted:\n' + text[-1500:].decode(errors='replace'))
            check(time.monotonic() < deadline,
                  f'{self.name}: timed out waiting for {expected!r}:\n' +
                  text[-1500:].decode(errors='replace'))
            self.poll(0.1)

    def send(self, data):
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def command(self, line, *expected, absent=(), answers=(), code=None):
        """Runs a command; `answers` are (prompt, keys) pairs on the way."""
        mark = len(self.output)
        self.send(line.encode() + b'\r')
        seen = mark
        for prompt, keys in answers:
            self.until(prompt, seen)
            seen = len(self.output)
            self.send(keys)
        text = self.until(rb'A:\\>$', mark)
        for item in expected:
            check(item.encode() in text,
                  f'{self.name}: {line}: expected {item!r} in:\n' + text.decode(errors='replace'))
        for item in absent:
            check(item.encode() not in text,
                  f'{self.name}: {line}: unexpected {item!r} in:\n' + text.decode(errors='replace'))
        if code is not None:
            got = self.command('call el.bat')
            found = re.search(rb'code:(\d+)', got)
            check(found and int(found.group(1)) == code,
                  f'{self.name}: {line}: exit code {code} expected, got '
                  f'{found and found.group(1)}:\n' + text.decode(errors='replace'))
        Session.checks += 1
        return text

    def errorlevel_helper(self):
        lines = ''.join(f'@if errorlevel {n} set EL={n}\r\n'
                        for n in (0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 254, 255))
        self.mcopy('EL.BAT', (lines + '@echo code:%EL%\r\n@set EL=\r\n').encode())


# ---------------------------------------------------------------------------
# UNDELETE

def undelete_files():
    return {
        'KEEP.TXT': pattern(1, 3000),
        'FIRST.DAT': pattern(2, 9000),
        'A Long File Name.document': pattern(3, 5000),
        'EXACTLY13.TXT': pattern(4, 100),
        'EMPTY.BIN': b'',
        'SUB/INNER.TXT': pattern(5, 7000),
    }


def undelete_native(args, directory):
    files = undelete_files()
    volumes = [Volume(directory, f'und{bits}', bits, files.items(), ['SUB']) for bits in (16, 32, 12)]
    # A file whose clusters get reused and one that was fragmented.
    lost = Volume(directory, 'undlost', 16,
                  [('OLD.DAT', pattern(6, 6000)), ('FRAG.DAT', pattern(7, 6000)),
                   ('STAY.DAT', pattern(8, 100))])
    fat = lost.fat()
    free = fat.free_clusters()
    fat.relocate('FRAG.DAT', [free[0], free[2], free[4]])
    fat.relocate('STAY.DAT', [free[1]])
    fat.save()
    volumes.append(lost)
    with Session(args, directory, 'undelete', volumes) as s:
        s.errorlevel_helper()
        for letter, volume in zip('CDE', volumes):
            for name in ('FIRST.DAT', '"A Long File Name.document"', 'EXACTLY13.TXT', 'EMPTY.BIN',
                         'SUB\\INNER.TXT'):
                quoted = name.strip('"')
                s.command(f'del "{letter}:\\{quoted}"')
            s.command(f'undelete {letter}:\\ /list', 'deleted entries found', 'can be recovered',
                      'A Long File Name.document', code=0)
            s.command(f'undelete {letter}:\\*.document /all', 'File successfully undeleted: A Long File Name.document')
            s.command(f'undelete {letter}:\\first.dat', 'File successfully undeleted: FIRST.DAT',
                      answers=[(rb'Undelete \(Y/N\)\? ', b'y'), (rb'\(Enter skips\): ', b'f')])
            s.command(f'undelete {letter}:\\ /all', 'EXACTLY13.TXT', '#MPTY.BIN')
            s.command(f'undelete {letter}:\\SUB /all', 'File successfully undeleted: #NNER.TXT')
            s.command(f'echo still writable>{letter}:\\AFTER.TXT')
            s.command(f'type {letter}:\\AFTER.TXT', 'still writable')
        # F: (the fourth disk): lost and fragmented files.
        s.command('del f:\\OLD.DAT')
        s.command('del f:\\FRAG.DAT')
        s.command('copy KEEPME.NEW f:\\ >nul')
        s.command('echo x>f:\\OVER.TXT')
        s.command('undelete f: /all', 'some clusters lost', absent=['FRAG.DAT successfully'])
        s.command('undelete c:\\nosuchdir\\x', 'Path not found', code=1)
        s.command('undelete /bogus', 'Invalid switch', code=1)
        s.command('undelete q:', 'Invalid drive specification', code=1)
        s.command('undelete /?', 'UNDELETE [d:]', code=0)
        s.command('undelete c: /dt /list', 'only the DOS method')
        s.command('assign b=c')
        s.command('undelete b:', 'ASSIGNed', code=1)
        s.command('assign')
    for volume in volumes[:3]:
        volume.check_clean('UNDELETE')
        fat = volume.fat()
        got = fat.hashes()
        want = {name: digest(data) for name, data in files.items()}
        want['#MPTY.BIN'] = want.pop('EMPTY.BIN')       # /ALL picked the character
        want['SUB/#NNER.TXT'] = want.pop('SUB/INNER.TXT')
        want['AFTER.TXT'] = digest(b'still writable\r\n')
        check(got == want, f'UNDELETE {volume.path.name}: {got} != {want}')
    volumes[3].check_clean('UNDELETE lost')
    check_boot_volume(s.image, 'UNDELETE')
    print('PASS: UNDELETE on FAT12, FAT16 and FAT32: DEL then undelete (long names, subdirectory, empty '
          'file), contents identical, fsck.fat clean, volumes writable afterwards.')


def undelete_boot(args, directory, mode):
    """UNDELETE on A: itself."""
    long_data, short_data = pattern(10, 12345), pattern(11, 2222)
    with Session(args, directory, f'undelete-{mode}', mode=mode) as s:
        s.mcopy('Undelete Me Please.data', long_data)
        s.mcopy('GONE.BIN', short_data)
        s.command('del "Undelete Me Please.data"')
        s.command('del GONE.BIN')
        s.command('undelete *.* /all', 'Undelete Me Please.data', '#ONE.BIN')
        s.command('echo after>AFTER.TXT')
        s.command('type AFTER.TXT', 'after')
    check(s.mtype('Undelete Me Please.data') == long_data, 'long file differs on A:')
    check(s.mtype('#ONE.BIN') == short_data, 'short file differs on A:')
    check_boot_volume(s.image, f'UNDELETE ({mode})')
    print(f'PASS: UNDELETE on the boot drive A: ({mode} mode).')


# ---------------------------------------------------------------------------
# SCANDISK

DAMAGE_FILES = ('ALPHA.DAT', 'BRAVO.DAT', 'CHARLIE.DAT', 'DELTA.DAT', 'ECHO.DAT')


def scandisk_volume(directory, name, bits):
    cb = CLUSTER_SECTORS[bits] * 512
    files = [(n, pattern(20 + i, cb * 5 - 100)) for i, n in enumerate(DAMAGE_FILES)]
    files += [('Some long file name.text', pattern(30, 3000)), ('SUB/INNER.DAT', pattern(31, 2000)),
              ('SUB/DEEP/LEAF.DAT', pattern(32, 700))]
    return Volume(directory, name, bits, files, ['SUB', 'SUB/DEEP']), dict(files)


def chain_data(fat, clusters):
    return b''.join(fat.cluster(c) for c in clusters)


def damage(volume, files):
    """Damages a volume in many ways. Returns what a full repair must give:
    {path: contents} plus the contents of the FILEnnnn.CHK files."""
    fat = volume.fat()
    cb = fat.cb
    chain = {n: fat.chain(fat.find(n)['cluster']) for n in DAMAGE_FILES}
    content = {n: chain_data(fat, chain[n]) for n in DAMAGE_FILES}
    want = dict(files)
    # Cross link: BRAVO's third cluster onwards is ALPHA's.
    fat.set(chain['BRAVO.DAT'][1], chain['ALPHA.DAT'][2])
    want['BRAVO.DAT'] = (content['BRAVO.DAT'][:2 * cb] + content['ALPHA.DAT'][2 * cb:])[:cb * 5 - 100]
    # ...which orphans the rest of BRAVO.
    saved = [content['BRAVO.DAT'][2 * cb:]]
    # Size mismatch: the entry claims more than the chain holds.
    item = fat.find('CHARLIE.DAT')
    struct.pack_into('<I', fat.data, item['slot'] + 28, cb * 9)
    want['CHARLIE.DAT'] = content['CHARLIE.DAT']
    # Bad chain: DELTA's second cluster links to a free cluster.
    hole = fat.free_clusters()[-1]
    fat.set(chain['DELTA.DAT'][1], hole)
    want['DELTA.DAT'] = content['DELTA.DAT'][:2 * cb]
    saved.append(content['DELTA.DAT'][2 * cb:])
    # A loop: ECHO's last cluster points back to its first.
    fat.set(chain['ECHO.DAT'][-1], chain['ECHO.DAT'][0])
    # A lost chain with no entry at all.
    lost = fat.free_clusters()[10:13]
    data = pattern(40, len(lost) * cb)
    for i, c in enumerate(lost):
        o = fat.cluster_offset(c)
        fat.data[o:o + cb] = data[i * cb:(i + 1) * cb]
        fat.set(c, lost[i + 1] if i + 1 < len(lost) else fat.eoc)
    saved.append(data)
    # Wrong "..", and a wrong media byte.
    deep = fat.find('SUB/DEEP')
    dotdot = fat.dir_slots(deep['cluster'])[1]
    struct.pack_into('<H', fat.data, dotdot + 26, 0)
    for copy in range(fat.nfats):
        fat.data[fat.fat_offset(copy)] = 0xf0
    # An orphaned long name slot in SUB.
    sub = fat.find('SUB')
    slot = next(s for s in fat.dir_slots(sub['cluster']) if fat.data[s] == 0)
    orphan = bytearray(32)
    orphan[0], orphan[11], orphan[13] = 0x41, 0x0f, 0x99
    orphan[1:3] = b'x\0'
    fat.data[slot:slot + 32] = orphan
    if fat.type == 32:
        struct.pack_into('<I', fat.data, fat.sector(1) + 488, 0xffffffff)
    fat.save()
    return want, saved


def verify_repair(volume, want, saved, what):
    volume.check_clean(what)
    fat = volume.fat()
    got = {i['path']: fat.read(i) for i in fat.entries() if not i['attr'] & 0x10}
    checks = sorted((v for k, v in got.items() if k.endswith('.CHK')), key=digest)
    check(len(checks) == len(saved), f'{what}: {len(checks)} CHK files, not {len(saved)}')
    check(checks == sorted(saved, key=digest), f'{what}: the CHK files differ from the lost chains')
    got = {k: v for k, v in got.items() if not k.endswith('.CHK')}
    check(got.keys() == want.keys(), f'{what}: files {sorted(got)}')
    for name, data in want.items():
        if name == 'CHARLIE.DAT':       # size raised to the whole chain
            check(got[name] == data and len(got[name]) == 5 * fat.cb, f'{what}: {name}')
        else:
            check(got[name] == data, f'{what}: {name} has wrong contents '
                  f'({len(got[name])} bytes, {len(data)} expected)')


def fat_mismatch_volumes(directory):
    """Copy 2 damaged (copy 1 must win) and copy 1 wiped (copy 2 must win)."""
    out = []
    for name, bits, victim in (('copy2bad', 16, 1), ('copy1bad', 16, 0), ('copy1b12', 12, 0)):
        volume = Volume(directory, name, bits, [(f'F{i}.DAT', pattern(50 + i, 9000)) for i in range(6)])
        fat = volume.fat()
        want = fat.hashes()
        o = fat.fat_offset(victim)
        fat.data[o + 4:o + 200] = bytes(196)
        fat.save()
        out.append((volume, want))
    return out


def scandisk(args, directory):
    sets = [scandisk_volume(directory, f'scan{bits}', bits) for bits in (12, 16, 32)]
    plans = [damage(volume, files) for volume, files in sets]
    volumes = [v for v, _ in sets]
    mismatch = fat_mismatch_volumes(directory)
    volumes += [v for v, _ in mismatch]
    before = [v.path.read_bytes() for v in volumes]

    with Session(args, directory, 'scan-checkonly', volumes) as s:
        s.errorlevel_helper()
        for letter in 'CDE':
            s.command(f'scandisk {letter}: /checkonly', 'Cross-linked file', 'lost cluster(s)',
                      'Damaged cluster chain', 'Allocation error', 'Wrong cluster in a',
                      'Orphaned long name', 'media descriptor', 'NOT fixed', code=255)
        for letter in 'FGH':
            s.command(f'scandisk {letter}: /checkonly', 'copies of the file allocation table differ', code=255)
    for volume, data in zip(volumes, before):
        check(volume.path.read_bytes() == data, f'/CHECKONLY wrote to {volume.path.name}')

    with Session(args, directory, 'scan-fix', volumes) as s:
        s.errorlevel_helper()
        for letter in 'CDE':
            s.command(f'scandisk {letter}: /autofix /nosummary', 'fixed them all',
                      absent=['bytes total'], code=254)
        s.command('scandisk f: /autofix', 'sounder copy of the FAT is number 1', 'fixed them all', code=254)
        s.command('scandisk g: /autofix', 'sounder copy of the FAT is number 2', 'fixed them all', code=254)
        s.command('scandisk h: /autofix', 'sounder copy of the FAT is number 2', code=254)
        for letter in 'CDEFGH':
            s.command(f'scandisk {letter}: /checkonly', 'found no problems', 'bytes available on disk', code=0)
            s.command(f'echo after>{letter}:\\AFTER.TXT')
            s.command(f'type {letter}:\\AFTER.TXT', 'after')
        s.command('scandisk c: /surface', 'Checking the surface', '100% complete', 'found no problems', code=0)
        s.command('scandisk /all /checkonly', 'drive A:', 'drive H:', code=0)
        s.command('scandisk /bogus', 'Invalid switch', code=1)
        s.command('scandisk c: /autofix /checkonly', 'Invalid switch', code=1)
        s.command('scandisk zz', 'Invalid parameter', code=1)
        s.command('scandisk q:', 'Invalid drive specification', code=2)
        s.command('scandisk /?', 'SCANDISK [d:', code=0)
    for (volume, _), (want, saved) in zip(sets, plans):
        want = dict(want, **{'AFTER.TXT': b'after\r\n'})
        verify_repair(volume, want, saved, f'SCANDISK {volume.path.name}')
    for volume, want in mismatch:
        volume.check_clean('SCANDISK FAT copies')
        got = volume.fat().hashes()
        got.pop('AFTER.TXT')
        check(got == want, f'FAT mismatch {volume.path.name}: {got} != {want}')
    check_boot_volume(s.image, 'SCANDISK')
    print('PASS: SCANDISK on FAT12, FAT16 and FAT32 (cross-link, size, bad chain, loop, lost chains, "..", '
          'orphan slots, media byte, FAT copies): /CHECKONLY wrote nothing, /AUTOFIX repaired, contents '
          'identical, fsck.fat clean.')


def scandisk_questions(args, directory):
    """Interactive answers, /NOSAVE, open files, write protection, surface."""
    volume, files = scandisk_volume(directory, 'ask', 16)
    want, saved = damage(volume, files)
    nosave, files2 = scandisk_volume(directory, 'nosave', 16)
    want2, _ = damage(nosave, files2)
    protected = Volume(directory, 'protect', 12, [('P.DAT', pattern(60, 5000))])
    surface = Volume(directory, 'surface', 16, [('S.DAT', pattern(61, 9000))])
    fat = surface.fat()
    free_bad = fat.free_clusters()[5]
    used_bad = fat.chain(fat.find('S.DAT')['cluster'])[2]
    config = Path(directory) / 'blkdebug.conf'
    text = ''
    for cluster in (free_bad, used_bad):
        sector = START + fat.data_start + (cluster - 2) * fat.spc + 1
        text += f'[inject-error]\nevent = "read_aio"\nerrno = "5"\nsector = "{sector}"\n'
    config.write_text(text)
    volumes = [volume, nosave, protected, surface]
    options = {3: f'file={protected.path},format=raw,if=none,id=d3,readonly=on',
               4: f'file=blkdebug:{config}:{surface.path},format=raw,if=none,id=d4'}
    with Session(args, directory, 'scan-ask', volumes, disk_options=options) as s:
        s.errorlevel_helper()
        ask = rb'\(F\)ix It, \(D\)on\'t Fix It, or e\(X\)it\? '
        before = volume.path.read_bytes()
        s.command('scandisk c:', 'ended before finishing', answers=[(ask, b'x')], code=3)
        check(volume.path.read_bytes() == before, 'exit at the first question wrote something')
        s.command('scandisk c: /autofix > c:\\LOG.TXT', code=255)
        s.command('type c:\\LOG.TXT', 'Files are open on this drive')
        s.command('del c:\\LOG.TXT')
        # Classes are asked once each, in the order met.
        s.command('scandisk c:', 'NOT fixed', answers=[(ask, b'f'), (ask, b'f'), (ask, b'd'), (ask, b'f'),
                                                     (ask, b'f'), (ask, b'f'), (ask, b'f')], code=255)
        s.command('scandisk c: /autofix', 'fixed them all', code=254)
        s.command('scandisk d: /autofix /nosave', 'fixed them all', code=254)
        s.command('scandisk e: /autofix', 'Write protect error', code=2)
        s.command('scandisk e: /checkonly', 'found no problems', code=0)
        s.command('scandisk f: /autofix /surface', f'Cluster {free_bad} cannot be read',
                  f'Cluster {used_bad} cannot be read', 'S.DAT', 'NOT fixed', code=255)
    fat = nosave.fat()
    check(not [i for i in fat.entries() if i['path'].endswith('.CHK')], '/NOSAVE made CHK files')
    nosave.check_clean('SCANDISK /NOSAVE')
    for name, data in want2.items():
        check(fat.read(fat.find(name)) == data, f'/NOSAVE: {name} has wrong contents')
    volume.check_clean('SCANDISK interactive')
    fat = surface.fat()
    check(fat.get(free_bad) == fat.bad, 'the unreadable free cluster is not marked bad')
    check(digest(fat.read(fat.find('S.DAT'))) == digest(pattern(61, 9000)), 'surface scan changed S.DAT')
    print('PASS: SCANDISK questions (exit, per class), open files, /NOSAVE, write-protected drive, '
          '/SURFACE with injected read errors.')


# ---------------------------------------------------------------------------
# DEFRAG

def scramble(fat, seed, keep=()):
    """Spreads every file (but those in `keep`) over random free clusters."""
    rng = random.Random(seed)
    files = [i for i in fat.entries()
             if not i['attr'] & 0x10 and i['cluster'] and i['path'] not in keep]
    data = {}
    for item in files:
        clusters = fat.chain(item['cluster'])
        data[item['path']] = [fat.cluster(c) for c in clusters]
        for c in clusters:
            fat.set(c, 0)
    free = fat.free_clusters()
    # Over the lower part of the volume, so that files interleave.
    pool = free[:sum(map(len, data.values())) * 3 // 2 + 8]
    rng.shuffle(pool)
    for item in files:
        clusters, pool = pool[:len(data[item['path']])], pool[len(data[item['path']]):]
        for i, c in enumerate(clusters):
            o = fat.cluster_offset(c)
            fat.data[o:o + fat.cb] = data[item['path']][i]
            fat.set(c, clusters[i + 1] if i + 1 < len(clusters) else fat.eoc)
        fat.set_first(item, clusters[0])


def defrag_volume(directory, name, bits, seed, count=24):
    cb = CLUSTER_SECTORS[bits] * 512
    rng = random.Random(seed)
    files = [(f'FILE{i:02d}.DAT', pattern(seed * 100 + i, rng.randrange(1, 9 * cb))) for i in range(count)]
    files += [('A file with a long name.data', pattern(seed, 7 * cb + 5)), ('EMPTY.TXT', b''),
              ('HIDDEN.SYS', pattern(seed + 1, 3 * cb)), ('SUB/ONE.BIN', pattern(seed + 2, 6 * cb)),
              ('SUB/Another long name.bin', pattern(seed + 3, 4 * cb)),
              ('EFI/BOOT/BOOTAA64.EFI', pattern(seed + 4, 5 * cb))]
    volume = Volume(directory, name, bits, files, ['SUB', 'EFI', 'EFI/BOOT'])
    fat = volume.fat()
    scramble(fat, seed)
    fat.find('HIDDEN.SYS')
    fat.data[fat.find('HIDDEN.SYS')['slot'] + 11] = 0x06
    bad = fat.free_clusters()[3]
    fat.set(bad, fat.bad)
    fat.save()
    return volume


FIXED = ('HIDDEN.SYS', 'EFI/BOOT/BOOTAA64.EFI')


def fragmented(fat):
    out = []
    for item in fat.entries():
        if not item['attr'] & 0x10 and item['cluster']:
            chain = fat.chain(item['cluster'])
            if chain != list(range(chain[0], chain[0] + len(chain))):
                out.append(item['path'])
    return out


def layout(fat):
    return {i['path']: tuple(fat.chain(i['cluster'])) for i in fat.entries() if i['cluster']}


def no_cross_links(fat, what):
    seen = {}
    for item in fat.entries():
        for c in fat.chain(item['cluster']) if item['cluster'] else []:
            check(c not in seen, f"{what}: {item['path']} and {seen.get(c)} share cluster {c}")
            check(fat.get(c) != 0, f"{what}: {item['path']} uses free cluster {c}")
            seen[c] = item['path']


def check_defragmented(volume, before, full, what):
    volume.check_clean(what)
    fat = volume.fat()
    hashes = fat.hashes()
    hashes.pop('AFTER.TXT', None)
    check(hashes == before.hashes(), f'{what}: file contents changed')
    old, new = layout(before), layout(fat)
    for name, chain in old.items():
        item = fat.find(name)
        if name in FIXED or item['attr'] & 0x10:
            check(new[name] == chain, f'{what}: {name} was moved')
    left = [n for n in fragmented(fat) if n not in FIXED]
    check(not left, f'{what}: still fragmented: {left}')
    check([c for c in range(2, fat.nclus + 2) if fat.get(c) == fat.bad] ==
          [c for c in range(2, fat.nclus + 2) if before.get(c) == before.bad], f'{what}: bad clusters')
    for copy in range(1, fat.nfats):
        check(all(fat.get(c, copy) == fat.get(c) for c in range(fat.nclus + 2)), f'{what}: FAT copies')
    if full:
        # No free run between files could hold a movable file that lies after it.
        runs, start = [], None
        for c in range(2, fat.nclus + 3):
            is_free = c < fat.nclus + 2 and fat.get(c) == 0
            if is_free and start is None:
                start = c
            elif not is_free and start is not None:
                runs.append((start, c - start))
                start = None
        for name, chain in new.items():
            if chain and name not in FIXED and name != 'AFTER.TXT' and not fat.find(name)['attr'] & 0x10:
                for first, length in runs:
                    check(first > chain[0] or length < len(chain),
                          f'{what}: {name} ({len(chain)} clusters) fits the hole of {length} at {first}')


def short_order(fat, cluster):
    return [i['short'] for i in fat.entries() if i['parent'] == cluster]


def defrag(args, directory):
    volumes = [defrag_volume(directory, f'def{bits}', bits, bits) for bits in (12, 16, 32)]
    unfrag = defrag_volume(directory, 'unfrag', 16, 7)
    # Almost full: little room to work in.
    tight = Volume(directory, 'tight', 12, [(f'T{i:02d}.DAT', pattern(200 + i, 20 * 2048)) for i in range(40)])
    fat = tight.fat()
    free = len(fat.free_clusters())
    for name in ('T05.DAT', 'T11.DAT'):        # some room, in pieces
        item = fat.find(name)
        for c in fat.chain(item['cluster']):
            fat.set(c, 0)
        fat.data[item['slot']] = 0xe5
    filler = fat.free_clusters()[40:]
    fat.save()
    scramble(fat, 5)
    fat.save()
    volumes += [unfrag, tight]
    before = [Fat(v.path) for v in volumes]
    with Session(args, directory, 'defrag', volumes) as s:
        s.errorlevel_helper()
        images = [v.path.read_bytes() for v in volumes]
        s.command('defrag c: /a', 'files fragmented', absent=['After:'], code=0)
        for letter in 'CDE':
            # The two hidden files stay as they are, fragmented.
            s.command(f'defrag {letter}: /f', 'Before: ', 'After:  2 of 29 files', '% done', 'Defragmentation complete', code=0)
        s.command('defrag f: /u /b /skiphigh', 'Defragmentation complete', code=0)
        s.command('defrag g:', 'Defragmentation complete', code=0)
        for letter in 'CDEFG':
            s.command(f'defrag {letter}: /a', '2 of 29 files fragmented' if letter != 'G' else 'files fragmented')
            s.command(f'echo after>{letter}:\\AFTER.TXT')
            s.command(f'type {letter}:\\AFTER.TXT', 'after')
    check(images[0] != volumes[0].path.read_bytes(), 'nothing was written')
    for volume, old, full in zip(volumes, before, (True, True, True, False, True)):
        check(layout(old) != layout(volume.fat()), f'{volume.path.name}: nothing moved')
        check_defragmented(volume, old, full and volume is not tight, f'DEFRAG {volume.path.name}')
    print('PASS: DEFRAG /F and /U on FAT12, FAT16, FAT32 and a nearly full volume: contents unchanged, '
          'movable files contiguous, hidden, \\EFI\\BOOT, directories and bad clusters untouched, '
          'fsck.fat clean.')


def defrag_sort(args, directory):
    names = [f'{chr(65 + (i * 7) % 26)}{i:03d}.{"TXT" if i % 3 else "BIN"}' for i in range(90)]
    long_names = [f'Zulu {25 - i} is a rather long file name number {i}.data' for i in range(8)]
    volumes = []
    for bits in (12, 16, 32):
        files = [(n, pattern(300 + i, 100 + i * 13)) for i, n in enumerate(names[:40])]
        files += [(n, pattern(400 + i, 500)) for i, n in enumerate(long_names)]
        files += [('SUB/' + n, pattern(500 + i, 90 - i)) for i, n in enumerate(names)]
        files += [('ONE/B.TXT', b'b'), ('ONE/A.TXT', b'a')]
        volume = Volume(directory, f'sort{bits}', bits, files, ['SUB', 'ONE'])
        fat = volume.fat()
        for name in names[1:30:4]:          # leave deleted slots behind
            item = fat.find('SUB/' + name)
            for c in fat.chain(item['cluster']):
                fat.set(c, 0)
            for slot in item['lfn'] + [item['slot']]:
                fat.data[slot] = 0xe5
        fat.save()
        volumes.append(volume)
    before = [Fat(v.path) for v in volumes]
    with Session(args, directory, 'defrag-sort', volumes) as s:
        s.errorlevel_helper()
        for letter in 'CDE':
            s.command(f'defrag {letter}: /u /s:n', 'Sorting directories', 'complete', absent=['Not sorted'], code=0)
    for volume, old in zip(volumes, before):
        volume.check_clean('DEFRAG /S:N')
        fat = volume.fat()
        check(fat.hashes() == old.hashes(), f'sort {volume.path.name}: files changed')
        for cluster in (0, fat.find('SUB')['cluster'], fat.find('ONE')['cluster']):
            order = short_order(fat, cluster)
            check(order == sorted(order, key=lambda n: (n.partition('.')[0].ljust(8), n.partition('.')[2])),
                  f'sort {volume.path.name}: not in name order: {order}')
    with Session(args, directory, 'defrag-sort2', volumes) as s:
        s.command('defrag c: /s:s-', 'complete')
        s.command('defrag d: /s:e', 'complete')
        s.command('defrag e: /sd-', 'complete')
    for volume, old in zip(volumes, before):
        volume.check_clean('DEFRAG /S')
        check(volume.fat().hashes() == old.hashes(), f'sort {volume.path.name}: files changed')
    fat = volumes[0].fat()
    sizes = [i['size'] for i in fat.entries() if i['parent'] == fat.find('SUB')['cluster']]
    check(sizes == sorted(sizes, reverse=True), '/S:S- is not by size')
    fat = volumes[1].fat()
    exts = [n.partition('.')[2] for n in short_order(fat, fat.find('SUB')['cluster'])]
    check(exts == sorted(exts), '/S:E is not by extension')
    print('PASS: DEFRAG /S by name, extension, date and size on FAT12, FAT16, FAT32 (long names, '
          'deleted slots, fixed root): contents unchanged, fsck.fat clean.')


def defrag_refusals(args, directory):
    broken = defrag_volume(directory, 'broken', 16, 9)
    fat = broken.fat()
    a, b = fat.chain(fat.find('FILE00.DAT')['cluster']), fat.chain(fat.find('FILE01.DAT')['cluster'])
    fat.set(a[0], b[0])
    fat.save()
    good = defrag_volume(directory, 'good', 16, 10)
    images = [broken.path.read_bytes(), good.path.read_bytes()]
    with Session(args, directory, 'defrag-refuse', [broken, good]) as s:
        s.errorlevel_helper()
        s.command('defrag c:', 'Run SCANDISK first', code=7)
        s.command('defrag d: > d:\\LOG.TXT', code=4)
        s.command('type d:\\LOG.TXT', 'Files are open')
        s.command('del d:\\LOG.TXT')
        s.command('assign b=d')
        s.command('defrag b:', 'ASSIGNed', code=4)
        s.command('assign')
        s.command('defrag d: /x', 'Invalid switch', code=1)
        s.command('defrag d: /f /u', 'Invalid switch', code=1)
        s.command('defrag d: e:', 'Invalid parameter', code=1)
        s.command('defrag q:', 'Invalid drive specification', code=4)
        s.command('defrag /?', 'DEFRAG [d:]', code=0)
    check(broken.path.read_bytes() == images[0], 'DEFRAG wrote to a damaged volume')
    check(Fat(good.path).hashes().keys() - {'LOG.TXT'} == Fat(good.path).hashes().keys(), 'LOG.TXT left')
    print('PASS: DEFRAG refuses damaged volumes (7), open files and ASSIGNed drives (4), bad switches (1).')


def defrag_boot(args, directory):
    """DEFRAG A:, the drive the running programs come from."""
    name = 'defrag-boot'
    image = Path(directory) / 'fragboot.img'
    shutil.copyfile(args.image, image)
    start = struct.unpack_from('<I', image.read_bytes()[:512], 454)[0]
    fat = Fat(image, start * 512)
    scramble(fat, 11, keep=('EFI/BOOT/BOOTAA64.EFI',))
    fat.save()
    before = Fat(image, start * 512)
    boot_args = argparse.Namespace(**dict(vars(args), image=image))
    with Session(boot_args, directory, name) as s:
        s.errorlevel_helper()
        s.command('defrag /f /s:n', 'Defragmentation complete', code=0)
        s.command('chkdsk', 'bytes total disk space', absent=['lost', 'rror'])
        s.command('defrag /a', '(0%)')
        s.command('mem', 'bytes')
        s.command('echo after>AFTER.TXT')
        s.command('type AFTER.TXT', 'after')
    check_boot_volume(s.image, 'DEFRAG A:')
    after = Fat(s.image, start * 512)
    got = after.hashes()
    for path, value in before.hashes().items():
        check(got.get(path) == value, f'DEFRAG A: changed {path}')
    check(after.chain(after.find('EFI/BOOT/BOOTAA64.EFI')['cluster']) ==
          before.chain(before.find('EFI/BOOT/BOOTAA64.EFI')['cluster']), 'DEFRAG moved the boot file')
    # ...and the defragmented disk still boots.
    boot_args.image = s.image
    with Session(boot_args, directory, 'defrag-reboot') as s:
        s.command('ver', 'ARM')
    print('PASS: DEFRAG /F /S:N on the boot drive A: (every file intact, boot file unmoved, reboots).')


def crash_trial(args, directory, trial, sorting):
    """Kills QEMU at a random moment of a slowed-down DEFRAG."""
    name = f'crash-{"sort" if sorting else "move"}{trial}'
    bits = (16, 32, 12)[trial % 3]
    if sorting:
        files = [(f'{chr(90 - i % 26)}{i:03d}.DAT', pattern(700 + i, 300)) for i in range(60)]
        files += [('SUB/' + f'{chr(90 - i % 26)} long name of file {i}.data', pattern(800 + i, 200))
                  for i in range(60)]
        volume = Volume(directory, name, bits, files, ['SUB'])
    else:
        volume = defrag_volume(directory, name, bits, 20 + trial, count=40)
    before = Fat(volume.path).hashes()
    rng = random.Random(1000 * trial + sorting + args.seed)
    speed = 150 if sorting else 700
    options = {1: f'file={volume.path},format=raw,if=none,id=d1,throttling.iops-total={speed}'}
    command = b'defrag c: /u /s:n\r' if sorting else b'defrag c:\r'
    with Session(args, directory, name, [volume], disk_options=options) as s:
        mark = len(s.output)
        s.send(command)
        s.until(rb'Sorting directories' if sorting else rb'Before: ', mark)
        end = time.monotonic() + rng.uniform(0.1, 2.5 if sorting else 4.0)
        while time.monotonic() < end and b'complete' not in s.output[mark:]:
            s.poll(0.02)
        interrupted = b'complete' not in s.output[mark:]
        s.kill()
    # Whatever the moment: every file is there with the right contents.
    fat = Fat(volume.path)
    got = fat.hashes()
    for path, value in before.items():
        check(got.get(path) == value, f'{name}: {path} is damaged after a crash')
    if not sorting:
        check(got.keys() == before.keys(), f'{name}: files {sorted(set(got) ^ set(before))}')
        no_cross_links(fat, name)
        code, text = volume.fsck()
        for word in ('share clusters', 'free cluster', 'Truncating', 'Duplicate', 'invalid', 'Wrong'):
            check(word not in text, f'{name}: fsck.fat after a crash:\n{text}')
    with Session(args, directory, name + '-fix', [volume]) as s:
        s.command('scandisk c: /autofix', 'ScanDisk found')
        s.command('scandisk c: /checkonly', 'found no problems')
    volume.check_clean(f'{name}: after SCANDISK')
    repaired = Fat(volume.path).hashes()
    for path, value in before.items():
        check(repaired.get(path) == value, f'{name}: {path} is damaged after SCANDISK')
    if sorting:
        names = [n for n in repaired if not n.endswith('.CHK')]
        check(sorted(names) == sorted(before), f'{name}: entries left twice: {sorted(set(names) ^ set(before))}')
    return interrupted


def defrag_crash(args, directory, sorting):
    trials = args.trials
    hit = sum(crash_trial(args, directory, i, sorting) for i in range(trials))
    check(hit >= trials // 2, f'only {hit} of {trials} crash trials interrupted DEFRAG')
    print(f'PASS: DEFRAG{" /S" if sorting else ""} crash safety: QEMU killed during {hit} of {trials} runs, '
          'every file present with the right contents each time; SCANDISK leaves the volume clean.')


# ---------------------------------------------------------------------------
def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('image', type=Path)
    parser.add_argument('--firmware', required=True, type=Path)
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    parser.add_argument('--timeout', type=float, default=60)
    parser.add_argument('--log', type=Path)
    parser.add_argument('--mode', choices=['native', 'firmware'], default='native',
                        help='firmware: only the checks on A: (extra disks need native mode)')
    parser.add_argument('--only', help='run the sessions whose name contains this')
    parser.add_argument('--trials', type=int, default=6, help='crash trials of each kind')
    parser.add_argument('--seed', type=int, default=0, help='varies the crash moments')
    args = parser.parse_args()
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix='arm64-disktools-') as directory:
        if args.mode == 'native':
            sessions = [('defrag', lambda: defrag(args, directory)),
                        ('defrag-sort', lambda: defrag_sort(args, directory)),
                        ('defrag-refuse', lambda: defrag_refusals(args, directory)),
                        ('defrag-boot', lambda: defrag_boot(args, directory)),
                        ('defrag-crash', lambda: defrag_crash(args, directory, False)),
                        ('defrag-crash-sort', lambda: defrag_crash(args, directory, True)),
                        ('scandisk', lambda: scandisk(args, directory)),
                        ('scandisk-ask', lambda: scandisk_questions(args, directory)),
                        ('undelete', lambda: undelete_native(args, directory)),
                        ('undelete-boot', lambda: undelete_boot(args, directory, 'native'))]
        else:
            sessions = [('undelete-boot', lambda: undelete_boot(args, directory, 'firmware'))]
        sessions = [s for s in sessions if not args.only or args.only in s[0]]
        with ThreadPoolExecutor(max_workers=4) as pool:
            futures = [(name, pool.submit(function)) for name, function in sessions]
        failed = 0
        for name, future in futures:
            if future.exception():
                failed += 1
                print(f'FAIL: {name}: {future.exception()}')
    check(not failed, f'{failed} session(s) failed')
    print(f'PASS: disk tools ({args.mode} mode), {Session.checks} console checks in '
          f'{time.monotonic() - started:.0f} s.')


if __name__ == '__main__':
    main()
