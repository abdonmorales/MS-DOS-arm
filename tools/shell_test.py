#!/usr/bin/env python3
"""Drive DOSSHELL.EXE (and the E6h command line service) under QEMU.

The serial output goes through a small VT100 screen model, so the checks see
what a person sees: text at a row and column, and its colours. The file
operations are checked again on the host with mtools and fsck.fat.
"""
import argparse
import concurrent.futures
import os
from pathlib import Path
import selectors
import shutil
import struct
import subprocess
import tempfile
import time

UP, DOWN, RIGHT, LEFT = '\x1b[A', '\x1b[B', '\x1b[C', '\x1b[D'
HOME, END, DELETE, PGUP, PGDN = '\x1b[H', '\x1b[F', '\x1b[3~', '\x1b[5~', '\x1b[6~'
F1, F3, F5, F7, F8, F9, F10 = ('\x1bOP', '\x1bOR', '\x1b[15~', '\x1b[18~', '\x1b[19~',
                               '\x1b[20~', '\x1b[21~')
ENTER, TAB, ESC, BACKSPACE = '\r', '\t', '\x1b', '\x08'
WHITE, BLUE, BLACK = 7, 4, 0
ENV = dict(os.environ, MTOOLS_SKIP_CHECK='1')


class Terminal:
    """80 by 25 cells: the escape sequences ARM DOS programs send."""

    def __init__(self):
        self.row = self.col = 0
        self.fg, self.bg, self.bold = WHITE, BLACK, False
        self.pending = ''
        self.scrolled = 0
        self.clear()

    def clear(self):
        self.cells = [[(' ', WHITE, BLACK)] * 80 for _ in range(25)]

    def feed(self, data):
        for char in data.decode('latin-1'):
            if self.pending:
                self.pending += char
                if len(self.pending) == 2 and char != '[':
                    self.pending = ''
                elif len(self.pending) > 2 and '@' <= char <= '~':
                    self.sequence(self.pending[2:-1], char)
                    self.pending = ''
            elif char == '\x1b':
                self.pending = char
            elif char == '\r':
                self.col = 0
            elif char == '\n':
                self.newline()
            elif char == '\b':
                self.col = max(0, self.col - 1)
            elif char >= ' ':
                if self.col == 80:
                    self.col = 0
                    self.newline()
                self.cells[self.row][self.col] = (char, self.fg, self.bg)
                self.col += 1

    def newline(self):
        self.row += 1
        if self.row == 25:
            self.row = 24
            self.scrolled += 1
            self.cells = self.cells[1:] + [[(' ', WHITE, BLACK)] * 80]

    def sequence(self, text, final):
        values = [int(v) if v.isdigit() else 0 for v in text.split(';')]
        if final in 'Hf':
            values += [1]
            self.row = min(24, max(values[0], 1) - 1)
            self.col = min(79, max(values[1], 1) - 1)
        elif final == 'J':
            self.clear()
            self.row = self.col = 0
        elif final == 'm':
            for value in values:
                if value == 0:
                    self.fg, self.bg = WHITE, BLACK
                elif 30 <= value <= 37:
                    self.fg = value - 30
                elif 40 <= value <= 47:
                    self.bg = value - 40

    def lines(self):
        return [''.join(cell[0] for cell in row) for row in self.cells]

    def dump(self):
        return '\n'.join(f'{n + 1:2}|{line}|' for n, line in enumerate(self.lines()))


class Session:
    def __init__(self, args, image, extra=()):
        self.timeout = args.timeout
        machine = 'virt' if args.mode == 'native' else 'virt,acpi=off'
        self.process = subprocess.Popen(
            [args.qemu, '-machine', machine, '-cpu', 'cortex-a72', '-m', '256',
             '-bios', str(args.firmware), '-drive', f'file={image},format=raw,if=none,id=dos',
             '-device', 'virtio-blk-pci,drive=dos', '-nographic', '-monitor', 'none',
             '-net', 'none', '-no-reboot', '-boot', 'menu=on,splash-time=0', *extra],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.terminal = Terminal()
        self.output = bytearray()
        self.checks = 0

    def pump(self, seconds):
        for key, _ in self.selector.select(timeout=seconds):
            chunk = os.read(key.fileobj.fileno(), 65536)
            if not chunk:
                raise RuntimeError('QEMU exited:\n' + self.terminal.dump())
            self.output.extend(chunk)
            self.terminal.feed(chunk)
            return True
        return False

    def wait(self, test, what):
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            busy = self.pump(0.05)
            if not busy and test():         # judge only a screen at rest
                self.checks += 1
                return
        raise RuntimeError(f'timed out: {what}\n' + self.terminal.dump())

    def send(self, keys):
        self.process.stdin.write(keys.encode('latin-1'))
        self.process.stdin.flush()

    def has(self, text):
        return any(text in line for line in self.terminal.lines())

    def see(self, *texts, gone=()):
        self.wait(lambda: all(map(self.has, texts)) and not any(map(self.has, gone)),
                  f'screen with {texts}' + (f' without {gone}' if gone else ''))

    def press(self, keys, *texts, gone=()):
        self.send(keys)
        self.see(*texts, gone=gone)

    def prompt(self, line, *texts, prompt='A:\\>'):
        """Type a command line at the DOS prompt; wait for the next prompt."""
        mark = len(self.output)
        self.send(line + ENTER)
        self.wait(lambda: self.output[mark:].count(prompt.encode()) > 0
                  and self.output.rstrip(b' ').endswith(prompt.encode()), f'prompt after {line!r}')
        text = self.output[mark:].decode('latin-1').replace('\r', '')
        for expected in texts:
            if expected not in text:
                raise RuntimeError(f'{line!r}: no {expected!r} in\n{text}')
        return text

    def cells(self, text):
        for row, line in enumerate(self.terminal.lines()):
            col = line.find(text)
            if col >= 0:
                return row, col, self.terminal.cells[row][col:col + len(text)]
        raise RuntimeError(f'{text!r} is not on the screen\n' + self.terminal.dump())

    def selected(self, text):
        """The selection bar: white on blue."""
        def test():
            return any(all((c[1], c[2]) == (WHITE, BLUE)
                           for c in self.terminal.cells[row][col:col + len(text)])
                       for row, line in enumerate(self.terminal.lines()) if row >= 3
                       for col in range(80) if line.startswith(text, col))
        self.wait(test, f'selection bar on {text!r}')

    def jump(self, name):
        """Type the first letter from the top until the bar is on name."""
        self.send(HOME)
        for _ in range(40):
            self.send(name[0].lower())
            time.sleep(0.05)
            while self.pump(0.05):
                pass
            if self.terminal.lines()[self.terminal.row][30:].startswith(name):
                self.selected(name)
                return
        raise RuntimeError(f'no {name} in the list\n' + self.terminal.dump())

    def close(self):
        self.selector.close()
        self.process.terminate()
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()


def partition(image):
    with image.open('rb') as disk:
        start = struct.unpack_from('<I', disk.read(512), 454)[0]
    return f'{image}@@{start * 512}'


def add_files(image, files):
    where = partition(image)
    with tempfile.TemporaryDirectory() as directory:
        for name, data in files.items():
            if data is None:
                subprocess.run(['mmd', '-i', where, '::' + name], check=True, env=ENV)
                continue
            source = Path(directory) / 'file'
            source.write_bytes(data)
            subprocess.run(['mcopy', '-i', where, str(source), '::' + name], check=True, env=ENV)


def read_file(image, name):
    result = subprocess.run(['mtype', '-i', partition(image), '::' + name],
                            capture_output=True, env=ENV)
    return None if result.returncode else result.stdout


BIG = bytes((i * 7 + i // 251) & 0xff for i in range(200000))
FILES = {
    '/WORK': None, '/WORK/SUB1': None, '/WORK/SUB1/DEEP': None, '/WORK/SUB2': None,
    '/WORK/ALPHA.TXT': b''.join(b'alpha line %d\r\n' % i for i in range(1, 61)),
    '/WORK/BETA.DAT': BIG,
    '/WORK/GAMMA.TXT': b'gamma\r\n',
    '/WORK/DELTA.TXT': b'delta\r\n',
    '/WORK/HI.BAT': b'@ECHO OFF\r\nECHO batch says hi %1\r\n',
    '/WORK/SUB2/GAMMA.TXT': b'old gamma\r\n',
}


def scenario(s):
    s.wait(lambda: s.output.rstrip().endswith(b'A:\\>'), 'boot')
    if s.output.count(b'SELFTEST PASS') != 1:
        raise RuntimeError('boot self-test')
    s.prompt('cd WORK', prompt='A:\\WORK>')
    s.send('dosshell\r')
    # The opening screen: bars, drives, tree, files, programs.
    s.see('ARM DOS Shell', 'File', 'Options', 'View', 'Tree', 'Help', 'A:\\WORK', '[A:]',
          'Directory Tree', 'ALPHA.TXT', 'BETA.DAT', '200,000', 'Main', 'Command Prompt',
          'F10=Actions', 'SUB1', 'SUB2')
    s.selected('[A:]')
    if s.terminal.scrolled and s.terminal.lines()[0].find('ARM DOS Shell') < 0:
        raise RuntimeError('the screen scrolled')
    # Tab moves drive bar -> tree -> files -> programs and round.
    s.send(TAB)
    s.selected('WORK')
    s.send(TAB)
    s.selected('ALPHA.TXT')
    s.send(TAB)
    s.selected('Command Prompt')
    s.send(TAB)
    s.selected('[A:]')
    # Tree: move to SUB2, its files show; expand SUB1.
    s.send(TAB + DOWN)
    s.selected('SUB1')
    s.press('+', 'DEEP')
    s.press('-', gone=['DEEP'])
    s.press(DOWN, 'A:\\WORK\\SUB2', 'GAMMA.TXT', gone=['ALPHA.TXT'])
    s.press(UP + UP, 'ALPHA.TXT')
    # File viewer.
    s.send(TAB)
    s.selected('ALPHA.TXT')
    s.press(F9, 'alpha line 1', 'ALPHA.TXT', gone=['Directory Tree'])
    s.press(PGDN, 'alpha line 30', gone=['alpha line 1 '])
    s.press(END, 'alpha line 60')
    s.press(ESC, 'Directory Tree', 'BETA.DAT')
    # Copy (F8): a new name, then over an existing file with confirmation.
    s.send(DOWN)
    s.selected('BETA.DAT')
    s.press(F8, 'Copy File', 'BETA.DAT')
    s.press('A:\\WORK\\SUB1\\COPY.DAT' + ENTER, 'Directory Tree', gone=['Copy File'])
    s.send(DOWN + DOWN)
    s.selected('GAMMA.TXT')
    s.press(F8, 'Copy File')
    s.press('A:\\WORK\\SUB2' + ENTER, 'Replace')
    s.press('n', gone=['Replace'])
    s.press(F8, 'Copy File')
    s.press('A:\\WORK\\SUB2' + ENTER, 'Replace')
    s.press('y', gone=['Replace', 'Copy File'])
    # Move (F7) and rename through the menu.
    s.send(HOME)
    s.selected('ALPHA.TXT')
    s.press(F7, 'Move File')
    s.press('SUB1' + ENTER, gone=['Move File', 'ALPHA.TXT'])
    s.send(HOME)
    s.selected('BETA.DAT')
    s.press(F10 + ENTER, 'Rename...', 'Delete...', 'Create Directory...', 'Exit')
    s.press('n', 'Rename File')
    s.press('NEWNAME.DAT' + ENTER, 'NEWNAME.DAT', gone=['Rename File', 'BETA.DAT'])
    # Delete with confirmation: Esc keeps it, Enter deletes.
    s.send(HOME)
    s.selected('DELTA.TXT')
    s.press(DELETE, 'Delete File')
    s.press(ESC, 'DELTA.TXT', gone=['Delete File'])
    s.press(DELETE, 'Delete File')
    s.press(ENTER, gone=['Delete File', 'DELTA.TXT'])
    # Create a directory; it appears in the tree.
    s.press(F10 + ENTER + 'e', 'Create Directory')
    s.press('MADE' + ENTER, 'MADE', gone=['Create Directory'])
    # Attributes: hide GAMMA.TXT, and it leaves the list.
    s.send(HOME)
    s.selected('GAMMA.TXT')
    s.press(F10 + ENTER + 'g', 'Change Attributes', 'Hidden')
    s.press('h' + ENTER, gone=['Change Attributes', 'GAMMA.TXT'])
    # Options: show hidden files again.
    s.press(F10 + RIGHT + ENTER + 'f', 'File Display Options', 'Name')
    s.press(ESC, gone=['File Display Options'])
    # Enter on a batch file runs it through COMMAND.
    s.send(HOME)
    s.selected('HI.BAT')
    s.press(ENTER, 'batch says hi', 'Press any key to return to ARM DOS Shell')
    s.press(' ', 'Directory Tree', gone=['batch says hi'])
    # Run dialog: an internal command with a redirection.
    s.press(F10 + ENTER + 'r', 'Run', 'Command Line')
    s.press('echo from the run box>RUN.TXT' + ENTER, 'Press any key to return')
    s.press(' ', 'Directory Tree', 'RUN.TXT')
    # A program that needs kernel access runs from the shell.
    s.press(F10 + ENTER + 'r', 'Command Line')
    s.press('chkdsk' + ENTER, 'bytes total disk space', 'Press any key to return')
    s.press(' ', 'Directory Tree')
    # Command prompt and EXIT; the directory it leaves is picked up.
    s.send(TAB)
    s.selected('Command Prompt')
    s.press(ENTER, 'Type EXIT to return to ARM DOS Shell', 'A:\\WORK>')
    s.prompt('ver', 'ARM DOS Version 4.00', prompt='A:\\WORK>')
    s.prompt('for %f in (1 2) do echo item%f', 'item1', 'item2', prompt='A:\\WORK>')
    s.press('exit' + ENTER, 'Directory Tree', 'RUN.TXT')
    # Help, and a program group.
    s.press(F1, 'Help', 'Keys')
    s.press(ESC, 'Directory Tree')
    s.send(DOWN * 9)
    s.press(ENTER, 'Format')
    s.press(ESC, 'Command Prompt', gone=['Format'])
    # View menu: programs only, then back to both.
    s.press(F10 + RIGHT + RIGHT + ENTER, 'Single File List', 'Program/File Lists', 'Program List')
    s.press('l', 'Main', gone=['Directory Tree'])
    s.press(F10 + RIGHT + RIGHT + ENTER + 'f', 'Directory Tree', 'Main')
    # Ctrl-C does not end the shell. F3 leaves; the prompt works.
    s.send('\x03')
    s.see('Directory Tree', 'Main')
    mark = len(s.output)
    s.send(F3)
    s.wait(lambda: s.output[mark:].rstrip().endswith(b'A:\\WORK>'), 'exit to the prompt')
    s.prompt('ver', 'ARM DOS Version 4.00', prompt='A:\\WORK>')
    # Started from a batch file: a batch file run inside returns to it.
    s.prompt('echo @dosshell>GO.BAT', prompt='A:\\WORK>')
    s.prompt('echo @echo after shell>>GO.BAT', prompt='A:\\WORK>')
    s.send('go\r')
    s.see('Directory Tree', 'HI.BAT')
    s.press(F10 + ENTER + 'r', 'Command Line')
    s.press('hi there' + ENTER, 'batch says hi there', 'Press any key to return')
    s.press(' ', 'Directory Tree')
    mark = len(s.output)
    s.send(F3)
    s.wait(lambda: b'after shell' in s.output[mark:]
           and s.output.rstrip().endswith(b'A:\\WORK>'), 'the batch file goes on')
    s.prompt('dosshell >X.TXT', 'needs', prompt='A:\\WORK>')


INI = (b'; a hostile list\r\n[First group]\r\nEcho It=ECHO got (%1) and (%1)\r\n'
       b'Tools=[Tools]\r\nNowhere=[Missing]\r\nno equals sign\r\n=no title\r\nempty=\r\n'
       + b'L' * 400 + b'=too long\r\nBad\x01Title=VER\r\n[Unclosed\r\n[]\r\n'
       b'[Tools]\r\nVersion=VER\r\n[-Associations]\r\nDAT=ECHO opened\r\n'
       b'TOOLONGEXT=VER\r\n[-Settings]\r\nSort=9\r\nConfirmDelete=x\r\n'
       + b''.join(b'[G%d]\r\nI=VER\r\n' % i for i in range(40)))
DEEP = '/DEEP' + '/ABCDEFGHIJKLMNOPQRSTUVWXYZ01234' * 7        # 229 characters
EDGE_FILES = {
    '/DOSSHELL.INI': INI, '/MANY': None, '/BIG.DAT': bytes(400000),
    '/HEX.DAT': bytes(range(256)), '/RO.TXT': b'keep me\r\n', '/ONE.TXT': b'one\r\n',
    '/TWO.TXT': b'two\r\n', '/NEW.TXT': b'new\r\n', '/OLD.TXT': b'old\r\n',
}
COUNT = 450


def edge_scenario(s):
    """Damaged settings, full disks, long lists and paths, nesting."""
    s.wait(lambda: s.output.rstrip().endswith(b'A:\\>'), 'boot')
    s.prompt('attrib +r RO.TXT')
    s.prompt('attrib +r OLD.TXT')
    s.send('dosshell\r')
    # The damaged list: good lines survive, the rest is skipped.
    s.see('Echo It', 'Tools', 'Nowhere', gone=['no title', 'LLLL', 'Bad', 'empty'])
    s.send(TAB * 3)
    s.selected('Echo It')
    s.press(ENTER, 'Parameters:')
    s.press('a b' + ENTER, 'got (a b) and (a b)', 'Press any key')
    s.press(' ', 'Directory Tree')
    s.press(DOWN + DOWN + ENTER, 'no such program group')
    s.press(ENTER, gone=['no such program group'])
    s.press(UP + ENTER, 'Version', gone=['Echo It'])
    s.press(ESC, 'Echo It', gone=['Version'])
    # New, Properties, Delete: written to DOSSHELL.INI.
    s.press(F10 + ENTER + 'n', 'New Program', 'Command:')
    s.press('Zeta' + TAB + 'VER' + ENTER, 'Zeta', gone=['New Program'])
    s.send(END)
    s.selected('Zeta')
    s.press(F10 + ENTER + 'p', 'Program Properties')
    s.press(' Two' + ENTER, 'Zeta Two', gone=['Program Properties'])
    s.send(HOME + DOWN + DOWN)
    s.selected('Nowhere')
    s.press(DELETE, 'Delete Program')
    s.press(ENTER, gone=['Delete Program', 'Nowhere'])
    # The hex view, and an association from the list.
    s.send(TAB + TAB + TAB)
    s.jump('HEX.DAT')
    s.press(F9 + 'h', '00000010', '10 11 12', '@ABCDEFGHIJKLMNO')
    s.press(ESC, 'Directory Tree')
    s.press(ENTER, 'opened A:\\HEX.DAT', 'Press any key')
    s.press(' ', 'Directory Tree')
    # A copy that does not fit leaves nothing behind.
    s.jump('BIG.DAT')
    s.press(F8, 'Copy File')
    s.press('B:\\BIG.DAT' + ENTER, 'Insufficient disk space')
    s.press(ENTER, 'Directory Tree', gone=['Insufficient'])
    # Onto itself; to a missing directory; over a read-only file.
    s.press(F8, 'Copy File')
    s.press('.\\big.dat' + ENTER, 'onto itself')
    s.press(ENTER, gone=['onto itself'])
    s.press(F8, 'Copy File')
    s.press('A:\\NOPE\\X' + ENTER, 'Path not found')
    s.press(ENTER, gone=['Path not found'])
    s.jump('NEW.TXT')
    s.press(F7, 'Move File')
    s.press('OLD.TXT' + ENTER, 'read-only', 'Replace')
    s.press('y', gone=['Move File', 'Replace', 'NEW.TXT', 'Error'])
    # Read-only files ask twice; two marked files go together.
    s.jump('RO.TXT')
    s.press(DELETE, 'Delete this file?')
    s.press(ENTER, 'read-only')
    s.press(ESC, 'RO.TXT', gone=['read-only'])
    s.jump('ONE.TXT')
    s.send(' ')
    s.jump('TWO.TXT')
    s.press(' ' + F7, 'Move File', '2 files')
    s.press('MANY' + ENTER, gone=['Move File', 'ONE.TXT', 'TWO.TXT'])
    # Long names and paths, a long list.
    s.send(TAB + TAB + TAB + HOME + 'm')
    s.see('A:\\MANY', 'F000.TXT', 'F010.TXT')
    s.send(TAB + PGDN)
    s.selected('F011.TXT')
    s.send(END)
    s.selected('TWO.TXT')
    s.send(TAB + TAB + TAB + HOME + 'd*')
    s.send(DOWN * 7)
    s.selected('[ ] ABCDEFGH')
    s.press(TAB, 'BOTTOM.TXT')
    s.press(F9, 'at the bottom')
    s.press(ESC, 'Directory Tree')
    s.press(F8, 'Copy File')
    s.press('Y' * 60 + ENTER, 'Error')
    s.press(ENTER, 'Directory Tree', gone=['Error'])
    # The drive bar: B: and back.
    s.send(TAB + TAB)
    s.press('b', 'B:\\*.*', gone=['BIG.DAT'])
    s.press('a', 'BOTTOM.TXT')
    # Shells inside shells: COMMAND refuses the fifth line, and all end.
    for _ in range(4):
        s.press(F10 + ENTER + 'r', 'Command Line')
        mark = len(s.output)
        s.send('A:\\DOSSHELL' + ENTER)
        s.wait(lambda: b'\x1b[2J' in s.output[mark + 40:] and s.has('Directory Tree')
               and s.output.count(b'\x1b[2J', mark) >= 2, 'a nested shell')
    s.press(F10 + ENTER + 'r', 'Command Line')
    s.press('ver' + ENTER, 'Insufficient memory')
    s.press(ENTER, gone=['Insufficient memory'])
    for _ in range(4):
        s.press(F3, 'Press any key to return')
        s.press(' ', 'Directory Tree')
    mark = len(s.output)
    s.send(F3)
    s.wait(lambda: s.output[mark:].rstrip().endswith(b'>'), 'exit to the prompt')


def edge_verify(image):
    check_disk(image)
    ini = read_file(image, '/DOSSHELL.INI')
    for wanted, there in ((b'Zeta Two=VER\r\n', True), (b'Nowhere', False), (b'[Tools]', True),
                          (b'DAT=ECHO opened\r\n', True), (b'[Main]\r\nEcho It=', True)):
        if (wanted in ini) != there:
            raise RuntimeError(f'DOSSHELL.INI: {wanted} is wrong in\n{ini.decode("latin-1")}')
    expected = {'/OLD.TXT': b'new\r\n', '/NEW.TXT': None, '/RO.TXT': b'keep me\r\n',
                '/MANY/ONE.TXT': b'one\r\n', '/MANY/TWO.TXT': b'two\r\n', '/ONE.TXT': None,
                '/BIG.DAT': bytes(400000), '/DOSSHELL.BAK': None}
    for name, data in expected.items():
        got = read_file(image, name)
        if name == '/DOSSHELL.BAK':
            if got is None:
                raise RuntimeError('no DOSSHELL.BAK')
        elif got != data:
            raise RuntimeError(f'{name} is wrong on the disk')


def check_disk(image):
    part = image.with_name('partition.img')
    with image.open('rb') as disk, part.open('wb') as out:
        disk.seek(int(partition(image).rsplit('@@', 1)[1]))
        shutil.copyfileobj(disk, out)
    fsck = subprocess.run(['fsck.fat', '-n', str(part)], capture_output=True, text=True)
    if fsck.returncode:
        raise RuntimeError('fsck.fat:\n' + fsck.stdout + fsck.stderr)


def verify(image):
    check_disk(image)
    expected = {
        '/WORK/SUB1/COPY.DAT': BIG, '/WORK/NEWNAME.DAT': BIG, '/WORK/BETA.DAT': None,
        '/WORK/SUB1/ALPHA.TXT': FILES['/WORK/ALPHA.TXT'], '/WORK/ALPHA.TXT': None,
        '/WORK/SUB2/GAMMA.TXT': b'gamma\r\n', '/WORK/GAMMA.TXT': b'gamma\r\n',
        '/WORK/DELTA.TXT': None, '/WORK/RUN.TXT': b'from the run box\r\n',
    }
    for name, data in expected.items():
        if read_file(image, name) != data:
            raise RuntimeError(f'{name} is wrong on the disk')
    listing = subprocess.run(['mdir', '-b', '-i', partition(image), '::/WORK'],
                             capture_output=True, env=ENV, text=True).stdout
    if '/WORK/MADE/' not in listing:
        raise RuntimeError('the new directory is missing:\n' + listing)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('image', type=Path)
    parser.add_argument('--firmware', required=True, type=Path)
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    parser.add_argument('--timeout', type=float, default=20)
    parser.add_argument('--mode', choices=['native', 'firmware'], default='native')
    parser.add_argument('--only', choices=['main', 'edge'], help='one of the two sessions')
    parser.add_argument('--log', type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='arm64-shell-') as directory, \
            concurrent.futures.ThreadPoolExecutor() as pool:
        directory = Path(directory)
        many = directory / 'many'
        many.mkdir()
        for number in range(COUNT):
            (many / f'F{number:03}.TXT').write_bytes(b'x' * number)
        deep = directory / 'deep'
        bottom = deep.joinpath(*DEEP.split('/')[2:])
        bottom.mkdir(parents=True)
        (bottom / 'BOTTOM.TXT').write_bytes(b'at the bottom\r\n')

        def run(name, files, steps, check):
            image = directory / f'{name}.img'
            shutil.copyfile(args.image, image)
            add_files(image, files)
            if name == 'edge':
                where = partition(image)
                subprocess.run(['mcopy', '-i', where, *sorted(map(str, many.iterdir())),
                                '::/MANY/'], check=True, env=ENV)
                subprocess.run(['mcopy', '-s', '-i', where, str(deep), '::/DEEP'],
                               check=True, env=ENV)
            session = Session(args, image)
            try:
                steps(session)
            finally:
                session.close()
                if args.log:
                    args.log.with_name(f'{args.log.stem}-{name}.log').write_bytes(session.output)
            check(image)
            return session.checks
        jobs = [pool.submit(run, *job) for job in (
                    ('main', FILES, scenario, verify),
                    ('edge', EDGE_FILES, edge_scenario, edge_verify))
                if args.only in (None, job[0])]
        checks = sum(job.result() for job in jobs)
    print(f'PASS: DOSSHELL ({args.mode} mode), {checks} screen checks; '
          'copies, moves and deletes verified on the host.')


if __name__ == '__main__':
    main()
