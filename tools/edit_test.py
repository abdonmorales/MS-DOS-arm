#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""EDIT.EXE end-to-end test: copy test files onto a copy of the disk image
with mtools, boot it under QEMU, drive EDIT with key bytes over the serial
console while a small ANSI screen model checks what is shown and where the
cursor is, then check the files byte for byte on the host and fsck.fat the
volume."""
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

MTOOLS_ENV = dict(os.environ, MTOOLS_SKIP_CHECK='1', MTOOLS_NO_VFAT='0')

ESC = b'\x1b'
UP, DOWN, RIGHT, LEFT = b'\x1b[A', b'\x1b[B', b'\x1b[C', b'\x1b[D'
HOME, END, INS, DEL = b'\x1b[H', b'\x1b[F', b'\x1b[2~', b'\x1b[3~'
PGUP, PGDN = b'\x1b[5~', b'\x1b[6~'
F1, F2, F3 = b'\x1bOP', b'\x1bOQ', b'\x1bOR'
F5, F10 = b'\x1b[15~', b'\x1b[21~'
BS, ENTER, TAB = b'\x08', b'\r', b'\t'
CTRL_B, CTRL_C, CTRL_F, CTRL_O = b'\x02', b'\x03', b'\x06', b'\x0f'
CTRL_Q, CTRL_T, CTRL_V, CTRL_X = b'\x11', b'\x14', b'\x16', b'\x18'

ROWS, COLS = 25, 80
STATUS = 24                 # screen rows are 0-based; text starts at row 2


class Screen:
    """ESC[2J, ESC[r;cH, ESC[..m, CR, LF, BS and printable bytes."""

    def __init__(self):
        self.pending = b''
        self.fg, self.bg = 7, 0
        self.row = self.col = 0
        self.clear()

    def clear(self):
        self.cells = [[(' ', 7, 0)] * COLS for _ in range(ROWS)]

    def put(self, char):
        if self.col >= COLS:            # deferred wrap, as a VT100 does
            self.col = 0
            self.newline()
        self.cells[self.row][self.col] = (char, self.fg, self.bg)
        self.col += 1

    def newline(self):
        if self.row < ROWS - 1:
            self.row += 1
        else:
            self.cells = self.cells[1:] + [[(' ', 7, 0)] * COLS]

    def feed(self, data):
        data = self.pending + data
        self.pending = b''
        i = 0
        while i < len(data):
            byte = data[i]
            if byte == 27:
                match = re.compile(rb'\x1b\[([0-9;=?]*)([A-Za-z])').match(data, i)
                if not match:
                    if len(data) - i < 16:
                        self.pending = data[i:]
                        return
                    i += 1
                    continue
                self.csi(match.group(1), match.group(2))
                i = match.end()
                continue
            if byte == 13:
                self.col = 0
            elif byte == 10:
                self.newline()
            elif byte == 8:
                self.col = max(0, self.col - 1)
            elif byte >= 32:
                self.put(chr(byte))
            i += 1

    def csi(self, params, final):
        values = [int(p) if p.isdigit() else 0 for p in params.split(b';')]
        if final == b'J' and values[0] == 2:
            self.clear()
        elif final in (b'H', b'f'):
            self.row = min(ROWS, max(1, values[0])) - 1
            self.col = min(COLS, max(1, values[1] if len(values) > 1 else 1)) - 1
        elif final == b'm':
            for value in values:
                if value == 0:
                    self.fg, self.bg = 7, 0
                elif 30 <= value <= 37:
                    self.fg = value - 30
                elif 40 <= value <= 47:
                    self.bg = value - 40

    def text(self, row):
        return ''.join(c[0] for c in self.cells[row])

    def line(self, row):
        return self.text(row).rstrip()

    def dump(self):
        rows = '\n'.join(f'{i:2d}|{self.line(i)}' for i in range(ROWS))
        return f'{rows}\ncursor {self.row},{self.col}'


class Guest:
    def __init__(self, args, image):
        machine = 'virt' if args.mode == 'native' else 'virt,acpi=off'
        cmd = [args.qemu, '-machine', machine, '-cpu', 'cortex-a72', '-m', '256',
               '-bios', str(args.firmware), '-drive', f'file={image},format=raw,if=none,id=dos',
               '-device', 'virtio-blk-pci,drive=dos', '-nographic', '-monitor', 'none',
               '-net', 'none', '-no-reboot', '-boot', 'menu=on,splash-time=0']
        self.timeout = args.timeout
        self.process = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.output = bytearray()
        self.screen = Screen()
        self.checks = 0

    def pump(self, wait):
        got = False
        for key, _ in self.selector.select(timeout=wait):
            chunk = os.read(key.fileobj.fileno(), 65536)
            if not chunk:
                raise RuntimeError('QEMU exited: ' + self.output[-600:].decode(errors='replace'))
            self.output.extend(chunk)
            self.screen.feed(chunk)
            got = True
        return got

    def send(self, data):
        # The console driver keeps 255 bytes (src/irq.S) and drops the rest,
        # which QEMU can deliver faster than any program reads: long input
        # goes in pieces (of whole 3-byte cursor keys).
        for start in range(0, len(data), 150):
            if start:
                time.sleep(0.05)
            self.process.stdin.write(data[start:start + 150])
            self.process.stdin.flush()

    def fail(self, what):
        raise RuntimeError(f'{what}\n{self.screen.dump()}\n--- output tail ---\n'
                           f'{bytes(self.output[-700:])!r}')

    def wait(self, what, predicate, timeout=None):
        """Until predicate(screen) holds and the output has gone quiet."""
        deadline = time.monotonic() + (timeout or self.timeout)
        while time.monotonic() < deadline:
            self.pump(0.05)
            if predicate(self.screen):
                while self.pump(0.04):
                    pass
                if predicate(self.screen):
                    self.checks += 1
                    return
        self.fail('timed out: ' + what)

    def status(self, line, col, modified=None, keys=b'', mode='INS', timeout=None):
        """Sends keys, then waits for the status line to show line:col."""
        if keys:
            self.send(keys)
        want = f'{mode}  {line}:{col} '

        def check(s):
            text = s.text(STATUS).replace(' MARK', '')
            if not text.rstrip(' ').endswith(want.rstrip()):
                return False
            if modified is None:
                return True
            return ('* ' + mode in text) == modified
        self.wait(f'status {want!r} modified={modified}', check, timeout)

    def mark(self):
        return len(self.output)

    def until(self, expected, since, timeout=None):
        """Plain console text (escape sequences removed) since a mark."""
        deadline = time.monotonic() + (timeout or self.timeout)
        while True:
            text = re.sub(rb'\x1b\[[0-9;=?]*[A-Za-z]', b'', self.output[since:])
            text = text.replace(b'\r', b'')
            if expected in text:
                return text
            if time.monotonic() > deadline:
                self.fail(f'timed out waiting for {expected!r}')
            self.pump(0.05)

    def command(self, line, expected=b'', timeout=None, prompt=b'A:\\>'):
        since = self.mark()
        self.send(line.encode() + b'\r')
        text = self.until(prompt, since, timeout)
        if expected not in text:
            self.fail(f'{line}: expected {expected!r} in {text!r}')
        self.checks += 1
        return text

    def edit(self, argument, title=None):
        """Starts EDIT and waits for its screen."""
        self.send(f'edit {argument}'.strip().encode() + b'\r')
        title = title or argument or 'Untitled'
        self.wait(f'EDIT {argument}', lambda s: s.text(0).startswith('  File  Edit  Search  Help')
                  and s.text(1).strip() == title and s.text(STATUS).rstrip().endswith('INS  1:1'),
                  timeout=30)

    def leave(self, keys=CTRL_Q, prompt=b'A:\\>'):
        since = self.mark()
        self.send(keys)
        self.until(prompt, since)
        self.checks += 1

    def box(self, text, keys=b''):
        if keys:
            self.send(keys)
        self.wait(f'box {text!r}', lambda s: any(text in s.text(r) for r in range(ROWS)))

    def no_box(self):
        self.wait('box closed', lambda s: not any('+---' in s.text(r) for r in range(ROWS)))

    def rows(self, first, expected, keys=b''):
        """Screen rows from `first` (0 = the first text row) show `expected`."""
        if keys:
            self.send(keys)
        self.wait(f'rows {first}+ = {expected!r}', lambda s: all(
            s.line(2 + first + i) == text for i, text in enumerate(expected)))

    def cursor(self, row, col):
        """The cursor at text row/column (0-based)."""
        self.wait(f'cursor at {row},{col}', lambda s: (s.row, s.col) == (2 + row, col))

    def close(self):
        self.selector.close()
        self.process.terminate()
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()


# ---------------------------------------------------------------------------
# The files.

def lines(*text, end=b'\r\n'):
    return b''.join(t.encode() + end for t in text)


def binary_data():
    rng = random.Random(1234)
    data = bytearray(rng.randbytes(20000))
    data[:40] = b'\x00start\r\nstray\rCR\n\x1a ctrl-z \x1b[2J\x07\x7f\x9b\r\r\n\n'
    data += b'\x1a\x00 no final newline\r'
    return bytes(data)


LONG_LINE = ''.join(f'[{i:04d}]' for i in range(250))  # 1500 characters
BIG = b''.join(f'line {i:06d} of a large file, padded to some length\r\n'.encode()
               for i in range(30000))              # 1.56 MiB
NUL_HEAVY = binary_data()


def initial_files():
    return {
        'SAMPLE.TXT': lines('alpha', 'bravo', 'charlie', 'delta'),
        'BINARY.DAT': NUL_HEAVY,
        'LFONLY.TXT': b'one\ntwo\n\nthree',
        'LFEDIT.TXT': b'one\ntwo\n',
        'TABS.TXT': lines('a\tb\tcc', '\tindented', 'plain text here'),
        'LONG.TXT': lines(LONG_LINE, 'short'),
        'FIND.TXT': lines('hay Needle hay', 'nothing', 'needle and NEEDLE', 'end'),
        'BLOCK.TXT': lines('first', 'second', 'third'),
        'KEEP.TXT': lines('keep me'),
        'RO.TXT': lines('read only text'),
        'HIDDEN.TXT': lines('hidden file'),
        'Mixed Case Name.txt': lines('long name'),
        'BIG.TXT': BIG,
        'HUGE.TXT': bytes(16 << 20),
    }


# ---------------------------------------------------------------------------
# The session.

def startup_checks(g):
    g.command('edit /?', b'EDIT [d:][path][file]')
    g.command('edit /x', b'Invalid switch')
    g.command('edit a b', b'Too many parameters')
    g.command('md SUB')
    g.command('edit SUB', b'That is a directory - SUB')
    g.command('edit A:\\', b'That is a directory')
    g.command('edit CON', b'That is a device, not a file')
    g.command('edit SUB\\NUL.TXT', b'That is a device, not a file')
    g.command('edit *.TXT', b'Invalid file name')
    g.command('edit <KEEP.TXT', b'EDIT needs the console')
    g.command('edit HUGE.TXT', b'File too large to edit - HUGE.TXT', timeout=30)
    g.command('break', b'BREAK is on')


def new_file(g):
    g.command('cd SUB', prompt=b'A:\\SUB>')
    g.edit('new.txt')
    g.rows(0, ['', ''])
    g.cursor(0, 0)
    g.status(1, 6, modified=True, keys=b'Hello')
    g.status(2, 7, modified=True, keys=ENTER + b'Worldx')
    g.status(2, 6, keys=BS)
    g.rows(0, ['Hello', 'World'])
    g.cursor(1, 5)
    g.status(2, 6, modified=False, keys=F2)
    since = g.mark()
    g.leave(prompt=b'A:\\SUB>')
    end = bytes(g.output[since:]).split(b'A:\\SUB>')[0]
    if b'\x1b[0m' not in end or b'\x1b[2J' not in end:
        g.fail('the colours were not restored or the screen not cleared')
    g.command('cd \\')


def edit_existing(g):
    g.edit('SAMPLE.TXT')
    g.rows(0, ['alpha', 'bravo', 'charlie', 'delta', ''])
    title = g.screen
    if title.cells[2][0][1:] != (7, 4) or title.cells[0][0][1:] != (0, 7):
        g.fail('wrong colours for the text area or the menu bar')
    g.status(2, 1, keys=DOWN)
    g.status(2, 4, modified=True, keys=b'>> ')                  # insert
    g.rows(1, ['>> bravo'])
    g.status(2, 9, keys=END + DEL)                              # join with charlie
    g.rows(0, ['alpha', '>> bravocharlie', 'delta', ''])
    g.cursor(1, 8)
    g.status(3, 1, keys=ENTER)                                  # split again
    g.rows(1, ['>> bravo', 'charlie', 'delta'])
    g.status(2, 9, keys=BS)                                     # join by Backspace
    g.rows(1, ['>> bravocharlie', 'delta'])
    g.status(2, 4, keys=HOME + RIGHT * 3)
    g.status(3, 1, keys=ENTER)
    g.rows(1, ['>>', 'bravocharlie', 'delta'])
    g.status(3, 3, mode='OVR', keys=INS + b'BR')                # overtype
    g.rows(2, ['BRavocharlie'])
    g.status(3, 13, mode='OVR', keys=END)
    g.status(3, 15, mode='OVR', keys=b'!!')                     # past the end: added
    g.status(3, 16, keys=INS + b'.')
    g.status(4, 1, keys=DOWN + HOME)
    g.status(4, 2, keys=DEL + b'D')
    g.send(ESC)                                                 # File, Exit
    g.wait('File menu', lambda s: 'Save As' in s.text(5))
    g.send(b'x')
    g.box('Save it?')
    g.leave(b'y')


def fidelity(g):
    since = g.mark()
    g.edit('BINARY.DAT')
    g.wait('placeholders', lambda s: s.line(2) == '.start')
    g.status(1, 1, modified=False, keys=F2)
    g.send(PGDN + PGDN + CTRL_B)
    g.wait('end of the file', lambda s: 'no final newline.' in ''.join(map(s.text, range(2, 24))))
    g.status(1, 1, keys=CTRL_T)
    g.leave()
    if g.args.mode == 'native':
        raw = re.sub(rb'\x1b\[[0-9;]*[A-Za-z]', b'', bytes(g.output[since:]))
        raw = raw.split(b'F1=Help', 1)[1].rsplit(b'A:\\>', 1)[0]
        bad = sorted(set(c for c in raw if c < 32 or c in (0x7f, 0x9b)))
        if bad:
            g.fail(f'control bytes reached the screen: {bad}')
    g.edit('LFONLY.TXT')
    g.rows(0, ['one', 'two', '', 'three', ''])
    g.status(1, 1, modified=False, keys=F2)
    g.leave()
    g.edit('LFEDIT.TXT')
    g.status(1, 4, keys=END)
    g.status(2, 4, keys=ENTER + b'new')
    g.status(2, 4, modified=False, keys=F2)
    g.leave()


def tabs(g):
    g.edit('TABS.TXT')
    g.rows(0, ['a       b       cc', '        indented', 'plain text here'])
    g.status(1, 2, keys=RIGHT)
    g.cursor(0, 1)
    g.status(1, 9, keys=RIGHT)
    g.cursor(0, 8)
    g.status(2, 9, keys=DOWN)
    g.cursor(1, 8)
    g.status(3, 9, keys=DOWN)
    g.status(2, 9, keys=UP)
    g.status(1, 9, keys=UP)
    g.status(1, 17, keys=TAB)
    g.rows(0, ['a               b       cc'])
    g.status(2, 1, keys=DOWN + HOME)
    g.status(2, 9, keys=RIGHT)
    g.status(3, 4, keys=DOWN + HOME + RIGHT * 3)
    g.status(2, 1, keys=UP)                                     # inside the tab
    g.cursor(1, 0)
    g.status(2, 1, modified=False, keys=F2)
    g.leave()


def long_line(g):
    g.edit('LONG.TXT')
    g.rows(0, [LONG_LINE[:80], 'short'])
    g.status(1, 1501, keys=END)
    g.wait('the end of the long line', lambda s: s.line(2) == LONG_LINE[s_left(s):]
           and s.col == 1500 - s_left(s) and s.row == 2)
    g.status(1, 1503, modified=True, keys=b'ZZ')
    g.wait('typed at the end', lambda s: s.line(2).endswith(LONG_LINE[-20:] + 'ZZ'))
    g.status(1, 1, keys=HOME)
    g.rows(0, [LONG_LINE[:80], 'short'])
    g.status(1, 101, keys=RIGHT * 100)
    g.wait('scrolled', lambda s: s.text(2)[s.col:s.col + 6] == LONG_LINE[100:106])
    g.status(1, 101, modified=False, keys=F2)
    g.leave()


def s_left(screen):
    """The left column implied by the first row of the long line."""
    head = screen.text(2)[:6]
    index = LONG_LINE.find(head)
    return index if index >= 0 else 0


def find_replace(g):
    g.edit('FIND.TXT')
    g.box('Find:', CTRL_F)
    g.status(1, 5, keys=b'needle' + ENTER)
    g.cursor(0, 4)
    g.status(3, 1, keys=F3)
    g.status(3, 12, keys=F3)
    g.status(1, 5, keys=F3)                                     # wraps
    g.box('Find:', CTRL_F)
    g.box('Text not found:', BS * 6 + b'absent' + ENTER)
    g.send(ENTER)
    g.no_box()
    # Search menu, Replace: y, n, then Esc stops.
    g.send(b'\x1bs')
    g.wait('Search menu', lambda s: 'Replace...' in s.text(4))
    g.box('Find:', b'p')
    g.box('Replace with:', BS * 6 + b'needle' + ENTER)
    g.send(b'pin' + ENTER)
    g.wait('first match', lambda s: 'Replace?' in s.text(STATUS) and s.cells[2][4][1:] == (0, 7))
    g.send(b'y')
    g.wait('second match', lambda s: s.line(2) == 'hay pin hay' and (s.row, s.col) == (4, 0))
    g.send(b'n')
    g.wait('third match', lambda s: (s.row, s.col) == (4, 11))
    g.send(ESC)
    g.wait('stopped', lambda s: 'occurrences replaced' in ''.join(map(s.text, range(ROWS))))
    g.send(ENTER)
    g.no_box()
    # All the rest without asking.
    g.send(b'\x1bs')
    g.wait('Search menu', lambda s: 'Replace...' in s.text(4))
    g.box('Find:', b'p')
    g.box('Replace with:', ENTER)
    g.send(BS * 3 + b'thimble' + ENTER)
    g.wait('asked', lambda s: 'Replace?' in s.text(STATUS))
    g.box('occurrences replaced', b'a')
    g.send(ENTER)
    g.rows(0, ['hay pin hay', 'nothing', 'thimble and thimble', 'end'])
    g.status(3, 20, modified=True, keys=END)
    g.status(3, 20, modified=False, keys=F2)
    g.leave()


def cut_and_paste(g):
    g.edit('BLOCK.TXT')
    g.status(1, 3, keys=RIGHT * 2)
    g.send(F5)
    g.wait('MARK shown', lambda s: 'MARK' in s.text(STATUS))
    g.status(2, 4, keys=DOWN + RIGHT)
    g.wait('marked text in its colour', lambda s: s.cells[2][2][1:] == (0, 7)
           and s.cells[3][2][1:] == (0, 7) and s.cells[3][3][1:] == (7, 4)
           and s.cells[2][1][1:] == (7, 4))
    g.status(1, 3, modified=True, keys=CTRL_X)                  # "rst\r\nsec"
    g.rows(0, ['fiond', 'third', ''])
    g.status(3, 1, keys=DOWN * 2 + HOME)
    g.status(4, 4, keys=CTRL_V)
    g.rows(0, ['fiond', 'third', 'rst', 'sec'])
    g.status(1, 1, keys=CTRL_T)
    g.status(1, 1, keys=CTRL_O)                                 # copy the line
    g.status(2, 1, keys=CTRL_V)
    g.rows(0, ['fiond', 'fiond', 'third', 'rst', 'sec'])
    g.status(2, 1, keys=CTRL_X)                                 # cut the line
    g.rows(0, ['fiond', 'third', 'rst', 'sec'])
    g.status(4, 4, keys=CTRL_B)
    g.status(6, 1, keys=ENTER + CTRL_V)
    g.rows(0, ['fiond', 'third', 'rst', 'sec', 'fiond', ''])
    g.status(6, 1, modified=False, keys=F2)
    g.leave()


def prompts_and_menus(g):
    g.edit('KEEP.TXT')
    g.status(1, 2, modified=True, keys=b'X')
    g.box('Save it?', CTRL_Q)
    g.send(ESC)                                                 # stay
    g.no_box()
    g.rows(0, ['Xkeep me'])
    g.send(ESC)                                                 # open
    g.wait('menu opened by Esc', lambda s: 'New' in s.text(2)
           and s.cells[2][3][1:] == (7, 0))
    g.send(ESC)                                                 # and closed
    g.no_box()
    g.cursor(0, 1)
    g.send(F10)
    g.wait('menu opened by F10', lambda s: 'Open...' in s.text(3))
    g.send(DOWN)
    g.wait('second item chosen', lambda s: s.cells[3][3][1:] == (7, 0)
           and s.cells[2][4][1:] == (0, 7))
    g.send(RIGHT)
    g.wait('Edit menu', lambda s: 'Paste' in ''.join(map(s.text, range(2, 8))))
    g.send(RIGHT + RIGHT)
    g.wait('Help menu', lambda s: 'About...' in s.text(3))
    g.box('Ctrl+O  (Ctrl+C)', b'k')
    g.send(ENTER)
    g.no_box()
    g.send(b'\x1bh')
    g.wait('Help menu', lambda s: 'About...' in s.text(3))
    g.box('A full-screen text editor.', b'a')
    g.send(ENTER)
    g.no_box()
    # File, New asks; N discards.
    g.send(F10)
    g.wait('File menu', lambda s: 'Open...' in s.text(3))
    g.box('Save it?', ENTER)
    g.send(b'n')
    g.wait('new text', lambda s: s.text(1).strip() == 'Untitled' and s.line(2) == '')
    # Save As from an untitled text, over an existing file (asks).
    g.status(1, 4, keys=b'abc')
    g.box('Save as:', F2)
    g.box('That file exists', b'LFONLY.TXT' + ENTER)
    g.send(b'n')
    g.no_box()
    g.box('Save as:', F2)
    g.send(b'SUB\\SAVEDAS.TXT' + ENTER)
    g.wait('saved under the new name', lambda s: s.text(1).strip() == 'SUB\\SAVEDAS.TXT'
           and '*' not in s.text(STATUS))
    # File, Open another file; then a directory is refused.
    g.send(F10)
    g.wait('File menu', lambda s: 'Open...' in s.text(3))
    g.box('Open file:', b'o')
    g.box('That is a directory', b'SUB' + ENTER)
    g.send(ENTER)
    g.no_box()
    g.rows(0, ['abc'])
    g.send(F10)
    g.wait('File menu', lambda s: 'Open...' in s.text(3))
    g.box('Open file:', b'o')
    g.send(b'"mixed' + BS * 6 + b'mixed case name.txt' + ENTER)
    g.rows(0, ['long name'])
    g.status(1, 3, modified=True, keys=b'a ')                   # keeps its own name
    g.status(1, 3, modified=False, keys=F2)
    g.leave()
    # Exit without saving leaves the file alone.
    g.edit('KEEP.TXT')
    g.status(1, 2, modified=True, keys=b'Y')
    g.box('Save it?', CTRL_Q)
    g.leave(b'n')


def protected_files(g):
    g.command('attrib +r RO.TXT')
    g.edit('RO.TXT')
    g.status(1, 2, modified=True, keys=b'!')
    g.box('The file is read-only', F2)
    g.send(ENTER)
    g.no_box()
    g.rows(0, ['!read only text'])
    # Nowhere to write: a directory that does not exist.
    g.send(F10)
    g.wait('File menu', lambda s: 'Save As' in s.text(5))
    g.box('Save as:', b'a')
    g.box('Path not found', BS * 20 + b'NOSUCH\\X.TXT' + ENTER)
    g.send(ENTER)
    g.no_box()
    g.status(1, 2, modified=True, keys=LEFT + RIGHT)
    g.box('Save it?', CTRL_Q)
    g.leave(b'n')
    # Hidden and system stay set across a save.
    g.command('attrib +h +s HIDDEN.TXT')
    g.edit('HIDDEN.TXT')
    g.status(1, 2, modified=True, keys=b'+')
    g.status(1, 2, modified=False, keys=F2)
    g.leave()


def ctrl_c(g):
    g.edit('CTRLC.TXT')
    g.status(1, 7, keys=b'before')
    g.send(CTRL_C)
    g.status(1, 13, modified=True, keys=b' after')
    g.status(1, 13, keys=CTRL_C + CTRL_C)
    g.status(2, 13, keys=ENTER + CTRL_V)                        # ^C copied the line
    g.rows(0, ['before after', 'before after'])
    g.status(2, 13, modified=False, keys=F2)
    g.leave()
    g.command('break', b'BREAK is on')                          # restored


def big_and_fast(g):
    g.edit('BIG.TXT')
    g.rows(0, ['line 000000 of a large file, padded to some length'])
    g.status(30001, 1, keys=CTRL_B)
    g.status(30001, 5, keys=b'tail')
    g.status(1, 1, keys=CTRL_T)
    g.status(1, 5, keys=b'head')
    g.status(22, 5, keys=PGDN)
    g.status(1, 5, keys=PGUP)
    g.status(1, 5, modified=False, keys=F2, timeout=30)
    g.leave()
    # A long run of fast input, as a paste sends it: nothing may be lost.
    g.edit('PASTE.TXT')
    g.send(PASTE)
    last = PASTE.split(b'\r')[-1].decode()
    g.status(PASTE.count(b'\r') + 1, len(last) + 1, keys=b'', timeout=30)
    g.status(PASTE.count(b'\r') + 1, len(last) + 1, modified=False, keys=F2)
    g.leave()


PASTE = b'\r'.join(f'pasted line {i:03d} abcdefghijklmnopqrstuvwxyz'.encode() for i in range(40))


def disk_full(g):
    # The RAM disk B: holds 360 KiB: one copy of a 200 KiB file, not two.
    g.command('copy FULL.TXT B:\\FULL.TXT', b'1 File(s) copied')
    g.edit('B:\\FULL.TXT')
    g.status(1, 2, modified=True, keys=b'#')
    g.box('Disk full', F2)
    g.send(ENTER)
    g.no_box()
    g.rows(0, ['#' + FULL.split(b'\r')[0].decode()])
    g.status(1, 2, modified=True, keys=LEFT + RIGHT)
    g.box('Save it?', CTRL_Q)
    g.box('Disk full', b'y')                                    # still here
    g.send(ENTER)
    g.no_box()
    g.box('Save it?', CTRL_Q)
    g.leave(b'n')
    listing = g.command('dir B:\\', b'FULL     TXT')
    if b'EDIT$' in listing or b'1 File(s)' not in listing:
        g.fail('a temporary file was left on B:')
    g.command('copy B:\\FULL.TXT A:\\FULLBACK.TXT', b'1 File(s) copied')


FULL = lines(*[f'{i:05d} ' + 'x' * 60 for i in range(3000)])     # 200 KiB


def expected_files():
    files = initial_files()
    del files['HUGE.TXT']
    files.update({
        'SUB/NEW.TXT': b'Hello\r\nWorld',
        'SAMPLE.TXT': lines('alpha', '>> ', 'BRavocharlie!!.', 'Delta'),
        'LFEDIT.TXT': b'one\nnew\ntwo\n',
        'TABS.TXT': lines('a\t\tb\tcc', '\tindented', 'plain text here'),
        'LONG.TXT': lines(LONG_LINE + 'ZZ', 'short'),
        'FIND.TXT': lines('hay pin hay', 'nothing', 'thimble and thimble', 'end'),
        'BLOCK.TXT': lines('fiond', 'third', 'rst', 'sec', 'fiond'),
        'SUB/SAVEDAS.TXT': b'abc',
        'Mixed Case Name.txt': lines('a long name'),
        'HIDDEN.TXT': lines('+hidden file'),
        'CTRLC.TXT': b'before after\r\nbefore after',
        'BIG.TXT': b'head' + BIG + b'tail',
        'PASTE.TXT': PASTE.replace(b'\r', b'\r\n'),
        'FULLBACK.TXT': FULL,
    })
    return files


# ---------------------------------------------------------------------------

def partition_spec(image):
    with image.open('rb') as disk:
        start = struct.unpack_from('<I', disk.read(512), 454)[0]
    return start, f'{image}@@{start * 512}'


def mtools(*args):
    return subprocess.run(list(args), capture_output=True, env=MTOOLS_ENV)


def check_disk(image, directory):
    start, spec = partition_spec(image)
    for name, data in expected_files().items():
        result = mtools('mtype', '-i', spec, f'::/{name}')
        if result.returncode:
            raise RuntimeError(f'{name} is missing from the disk after the session')
        if result.stdout != data:
            got = result.stdout
            where = next((i for i, (a, b) in enumerate(zip(got, data)) if a != b),
                         min(len(got), len(data)))
            raise RuntimeError(f'{name} differs at byte {where}: {len(got)} bytes, expected '
                               f'{len(data)}: {got[max(0, where - 20):where + 40]!r}')
    listing = mtools('mdir', '-/', '-a', '-b', '-i', spec, '::/').stdout.decode(errors='replace')
    if 'EDIT$' in listing:
        raise RuntimeError('a temporary file was left behind:\n' + listing)
    if 'Mixed Case Name.txt' not in listing:
        raise RuntimeError('saving changed the case of a long name')
    for name, flags in (('RO.TXT', 'R'), ('HIDDEN.TXT', 'SH')):
        shown = mtools('mattrib', '-i', spec, f'::/{name}').stdout.decode()
        attributes = shown.split('::')[0].split('/')[0]
        if not all(flag in attributes for flag in flags):
            raise RuntimeError(f'{name} lost its attributes: {shown!r}')
    partition = directory / 'partition.img'
    with image.open('rb') as disk, partition.open('wb') as out:
        disk.seek(start * 512)
        shutil.copyfileobj(disk, out)
    fsck = subprocess.run(['fsck.fat', '-n', str(partition)], capture_output=True, text=True)
    if fsck.returncode:
        raise RuntimeError('fsck.fat after EDIT:\n' + fsck.stdout + fsck.stderr)
    return len(expected_files())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('image', type=Path)
    parser.add_argument('--firmware', required=True, type=Path)
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    parser.add_argument('--timeout', type=float, default=20)
    parser.add_argument('--log', type=Path)
    parser.add_argument('--mode', choices=['native', 'firmware'], default='native',
                        help='firmware: boot without ACPI so the kernel stays on UEFI')
    args = parser.parse_args()
    started = time.monotonic()
    with tempfile.TemporaryDirectory(prefix='arm64-edit-') as name:
        directory = Path(name)
        image = directory / 'test.img'
        shutil.copyfile(args.image, image)
        _, spec = partition_spec(image)
        for index, (file, data) in enumerate([*initial_files().items(), ('FULL.TXT', FULL)]):
            source = directory / f'source{index}'
            source.write_bytes(data)
            subprocess.run(['mcopy', '-o', '-i', spec, str(source), f'::/{file}'],
                           check=True, env=MTOOLS_ENV)
        g = Guest(args, image)
        g.args = args
        try:
            since = 0
            g.until(b'A:\\>', since, timeout=60)
            for step in (startup_checks, new_file, edit_existing, fidelity, tabs, long_line,
                         find_replace, cut_and_paste, prompts_and_menus, protected_files,
                         ctrl_c, big_and_fast, disk_full):
                began = time.monotonic()
                step(g)
                print(f'  {step.__name__}: ok ({time.monotonic() - began:.1f} s)', flush=True)
        finally:
            g.close()
            if args.log:
                args.log.write_bytes(g.output)
        files = check_disk(image, directory)
    print(f'PASS: EDIT ({args.mode} mode): {g.checks} console checks, {files} files verified '
          f'byte for byte, fsck.fat clean ({time.monotonic() - started:.0f} s).')


if __name__ == '__main__':
    main()
