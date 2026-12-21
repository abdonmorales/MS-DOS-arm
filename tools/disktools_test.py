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
                parts.insert(0, (piece, slot))
                continue
            if e[11] & 8:
                parts = []
                continue
            short = e[:8].decode('latin-1').rstrip()
            if e[8:11] != b'   ':
                short += '.' + e[8:11].decode('latin-1').rstrip()
            name = ''.join(p for p, _ in parts).split('\0')[0].rstrip('\uffff') if parts else short
            lfn = [s for _, s in parts]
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
    args = parser.parse_args()
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix='arm64-disktools-') as directory:
        if args.mode == 'native':
            sessions = [('scandisk', lambda: scandisk(args, directory)),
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
