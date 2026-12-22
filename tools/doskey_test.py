#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""The console line editor, the command history and DOSKEY's macros under
QEMU: keys go to the serial console, and a small screen model (from
edit_test.py) checks what the prompt line shows and where the cursor is."""
import argparse
from pathlib import Path
import shutil
import tempfile

from edit_test import (Guest, UP, DOWN, RIGHT, LEFT, HOME, END, INS, DEL, PGUP, PGDN,
                       F1, F3, BS, ENTER)

ESC = b'\x1b'
F7, F8, F9 = b'\x1b[18~', b'\x1b[19~', b'\x1b[20~'
WORD_LEFT, WORD_RIGHT = b'\x1b[1;5D', b'\x1b[1;5C'
PROMPT = 'A:\\>'


class Console(Guest):
    def shows(self, text, cursor=None, keys=b'', prompt=PROMPT):
        """The prompt line reads `text`, with the cursor `cursor` characters
        into it (at its end by default)."""
        if keys:
            self.send(keys)
        col = len(prompt) + (len(text) if cursor is None else cursor)
        self.wait(f'{prompt}{text!r} cursor {col}', lambda s: (
            s.line(s.row) == (prompt + text).rstrip() and s.col == col))

    def run(self, expected=b'', keys=b''):
        """Enter; the output up to the next prompt holds `expected`."""
        since = self.mark()
        self.send(keys + ENTER)
        text = self.until(b'\n' + PROMPT.encode(), since)
        if expected not in text:
            self.fail(f'expected {expected!r} in {text!r}')
        self.checks += 1
        return text


def editing(g):
    g.shows('echo hxllo', keys=b'echo hxllo')
    g.shows('echo hxllo', 7, keys=LEFT * 3)
    g.shows('echo hllo', 6, keys=BS)
    g.shows('echo hello', 7, keys=b'e')
    g.shows('echo hello', 0, keys=HOME)
    g.shows('echo hello', 0, keys=LEFT + BS)
    g.shows('cho hello', 0, keys=DEL)
    g.shows('Echo hello', 1, keys=b'E')
    g.shows('Echo hello', keys=END)
    g.shows('Echo hello', keys=RIGHT + DEL)
    g.shows('Echo hello', 5, keys=WORD_LEFT)
    g.shows('Echo hello', 0, keys=WORD_LEFT)
    g.shows('Echo hello', 5, keys=WORD_RIGHT)
    g.shows('Echo Jello', 6, keys=INS + b'J')       # overstrike
    g.shows('Echo Jzello', 7, keys=INS + b'z')
    g.shows('Echo Jello', 6, keys=BS)
    g.run(b'\nJello\n')                             # Enter in the middle
    g.shows('nonsense', keys=b'nonsense')
    g.shows('', keys=ESC)
    # Keys with no meaning here type nothing.
    g.shows('ab', keys=b'a\x1b[15~\x1b[24~\x1bOS\tb')
    g.shows('', keys=ESC)
    # Enter right behind an unfinished sequence is still Enter.
    g.run(b'\n[\n', keys=b'echo \x1b[')
    # SS3 cursor keys, as a terminal in application mode sends them.
    g.shows('xab', 1, keys=b'ab\x1bOD\x1bODx')
    g.shows('', keys=ESC)
    # A line at its limit: 255 characters.
    g.send(b'rem ' + b'0123456789' * 26)
    g.send(HOME)
    g.wait('a long line on its own row', lambda s: s.line(s.row).startswith('rem 0123')
           and s.col == 0 and len(s.line(s.row)) == 78)
    g.send(END)
    g.wait('its end', lambda s: s.line(s.row).endswith('67890') and s.col == 77)
    g.send(BS)
    g.wait('one less', lambda s: s.line(s.row).endswith('6789') and s.col == 76)
    g.send(ESC)
    g.wait('cleared', lambda s: s.line(s.row) == '' and s.col == 0)
    g.run(b'\nok\n', keys=b'echo ok')


def long_lines(g):
    """Editing a line that has wrapped gives the right command."""
    text = ' '.join(f'w{n:02d}' for n in range(30))
    g.send(f'echo {text}'.encode())
    g.send(HOME + WORD_RIGHT * 4 + b'NEW ')
    g.run(f'\n{text[:12]}NEW {text[12:]}\n'.encode())
    g.send(UP)
    g.wait('recalled', lambda s: s.line(s.row).endswith('w29'))
    g.run(f'\n{text[:12]}NEW {text[12:]}x\n'.encode(), keys=b'x')
    # Exactly up to the edge and over it.
    g.shows('r' * 74, keys=b'r' * 74)
    g.shows('r' * 73, 72, keys=LEFT + BS)
    g.send(b'sss')
    g.wait('a new row at the edge', lambda s: s.line(s.row) == 'r' * 72 + 'sssr' and s.col == 75)
    g.send(ESC)
    g.run(b'\nok\n', keys=b'echo ok')


def history(g):
    g.command('doskey /reinstall')
    g.run(b'\none\n', keys=b'echo one')
    g.run(b'\ntwo\n', keys=b'echo two')
    g.run(b'\ntwo\n', keys=b'echo two')             # stored once
    g.run(b'\nARM DOS', keys=b'ver')
    g.shows('ver', keys=UP)
    g.shows('echo two', keys=UP)
    g.shows('echo one', keys=UP)
    g.shows('echo one', keys=UP)
    g.shows('echo two', keys=DOWN)
    g.shows('ver', keys=PGDN)
    g.shows('', keys=DOWN)
    g.shows('', keys=DOWN)
    g.shows('echo one', keys=PGUP)
    g.run(b'\none\n')
    g.shows('echo one', 4, keys=b'echo' + F8)
    g.shows('echo two', 4, keys=F8)
    g.shows('echo one', 4, keys=F8)
    g.shows('echo one', 4, keys=F8)                 # around: the newest again
    g.shows('', keys=ESC)
    g.shows('zz', keys=b'zz' + F8)
    g.shows('', keys=ESC)
    g.shows('ec', keys=F1 + F1)
    g.shows('eXho one', keys=BS + b'X' + F3)
    g.shows('', keys=ESC)
    text = g.command('doskey /history')
    if text.replace(b'\r', b'').split(b'\n')[1:-1] != [
            b'echo one', b'echo two', b'ver', b'echo one', b'doskey /history']:
        g.fail(f'/HISTORY: {text!r}')
    since = g.mark()
    g.shows('par', 1, keys=b'par' + LEFT * 2 + F7)
    text = g.until(b'5: doskey /history\n', since)
    if b'1: echo one\n2: echo two\n3: ver\n4: echo one\n' not in text:
        g.fail(f'F7: {text!r}')
    g.send(ESC + F9)
    g.wait('F9 asks', lambda s: s.line(s.row) == 'Line number:')
    g.shows('echo two', keys=b'13' + BS + BS + b'2' + ENTER)
    g.run(b'\ntwo\n')
    g.shows('', keys=F9 + b'99' + ENTER)
    g.shows('', keys=F9 + ESC)
    # The smallest buffer keeps the newest commands.
    g.command('doskey /bufsize=256')
    for n in range(12):
        g.command(f'rem {n:02d} {"p" * 40}')
    text = g.command('doskey /h')
    if b'rem 11 ' not in text or b'rem 06 ' in text or b'rem 07 ' not in text:
        g.fail(f'/BUFSIZE: {text!r}')
    g.shows('rem 07 ' + 'p' * 40, keys=PGUP)
    g.shows('', keys=ESC)
    g.command('doskey /bufsize:8192')
    for bad in ('255', '8193', '', 'x', '300x'):
        g.command(f'doskey /bufsize={bad}', b'Invalid history size')


def macros(g):
    g.command('doskey', b'always installed')
    g.command('doskey /?', b'macroname=')
    g.command('doskey /x', b'Invalid switch')
    g.command('doskey /insertx', b'Invalid switch')
    g.command('doskey foo', b'Invalid macro definition')
    g.command('doskey a b=c', b'Invalid macro definition')
    g.command('doskey =c', b'Invalid macro definition')
    g.command('doskey hi=echo [$1] [$2] [$*] [$$] [$9] $q')
    g.command('hi a "b c" d', b'\n[a] ["b c"] [a "b c" d] [$] [] $q\n')
    g.command('HI', b'\n[] [] [] [$] [] $q\n')
    g.command(' hi', b'Bad command or file name')
    g.command('doskey  Two = echo 1$techo 2')
    g.command('two', b'\n1\n2\n')
    g.command('doskey save=echo $1$gM.TXT$Ttype M.TXT$tfind "k" $lM.TXT')
    g.command('save kept', b'\nkept\n\nkept\n')   # TYPE ends with a new line
    g.command('doskey pip=type M.TXT $b find "ep"')
    g.command('pip', b'\nkept\n')
    g.command('doskey ver=echo mine')
    g.command('ver', b'\nmine\n')
    g.command(' ver', b'ARM DOS')
    text = g.command('doskey /macros')
    if text.split(b'\n')[1:-1] != [
            b'HI=echo [$1] [$2] [$*] [$$] [$9] $q', b'TWO=echo 1$techo 2',
            b'SAVE=echo $1$gM.TXT$Ttype M.TXT$tfind "k" $lM.TXT',
            b'PIP=type M.TXT $b find "ep"', b'VER=echo mine']:
        g.fail(f'/MACROS: {text!r}')
    g.command('doskey ver=')
    g.command('ver', b'ARM DOS')
    g.command('doskey set=echo macro')              # SET=... is not the macro
    g.command('set', b'\nmacro\n')
    if b'macro' in g.command('set=x'):
        g.fail('SET=x ran the macro SET')
    g.command('doskey set=')
    g.command('doskey ver=', b'Macro not found')
    g.command('doskey two=echo three')              # replaces it
    g.command('two', b'\nthree\n')
    text = g.command('doskey /m')
    if text.count(b'TWO=') != 1 or b'VER=' in text:
        g.fail(f'/M: {text!r}')
    # In a batch file a macro is not used; DOSKEY itself is.
    g.command('echo hi there>T.BAT')
    g.command('echo doskey bat=echo from a batch file>>T.BAT')
    g.command('t', b'Bad command or file name')
    g.command('bat', b'\nfrom a batch file\n')
    # 200 characters twice do not fit in a command line.
    g.command('doskey dup=echo $*$*')
    g.command('dup ' + 'd' * 200, b'Macro expands to more than 255 characters')
    g.command('dup ' + 'd' * 100, b'\n' + b'd' * 200 + b'\n')
    # Fill the macro memory.
    for n in range(40):
        text = g.command(f'doskey m{n}=' + 'm' * 220)
        if b'Insufficient memory' in text:
            break
    else:
        g.fail('40 macros of 220 characters fitted in 8192 bytes')
    if n < 30:
        g.fail(f'only {n} macros fitted')
    g.command('two', b'\nthree\n')
    g.command('doskey /reinstall')
    text = g.command('doskey /m')
    if b'=' in text:
        g.fail(f'/REINSTALL kept macros: {text!r}')
    g.command('doskey /overstrike')
    g.shows('Xb', 1, keys=b'ab' + HOME + b'X')
    g.shows('', keys=ESC)
    g.command('doskey /insert')
    g.shows('Xab', 1, keys=b'ab' + HOME + b'X')
    g.shows('', keys=ESC)


def programs(g):
    """Editing, without the history, in programs and with redirection."""
    g.command('echo del me>IN.TXT')
    g.command('find "me" <IN.TXT', b'\ndel me\n')
    # EDLIN reads its commands with 0Ah.
    g.send(b'edlin E.TXT' + ENTER)
    g.wait('EDLIN', lambda s: s.line(s.row) == '*')
    g.shows('ab', 1, keys=b'ab' + LEFT, prompt='*')
    g.shows('ab', 1, keys=UP + F3, prompt='*')      # no history here
    g.shows('', keys=ESC, prompt='*')
    g.run(b'', keys=b'q' + ENTER + b'y')
    # COPY CON reads the console through a handle.
    g.send(b'copy con C.TXT' + ENTER)
    g.send(b'wrld' + LEFT * 3 + b'o' + ENTER)
    since = g.mark()
    g.send(b'\x1a')
    g.until(b'1 File(s) copied\nA:\\>', since)
    g.command('type C.TXT', b'\nworld\n')
    # Ctrl-C drops the line and prompts again.
    since = g.mark()
    g.shows('', keys=b'gone\x03')
    g.until(b'gone^C\nA:\\>', since)
    g.shows('echo b', 5, keys=b'echo ab' + LEFT + BS)
    g.run(b'\nb\n')
    # Escape sequences in a file are not keys.
    g.command('prompt $e[1m$p$g')
    g.shows('ab', 1, keys=b'ab' + LEFT)
    g.shows('', keys=ESC)
    g.command('prompt $p$g')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('image', type=Path)
    parser.add_argument('--firmware', default='/usr/share/qemu-efi-aarch64/QEMU_EFI.fd')
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    parser.add_argument('--timeout', type=float, default=20)
    parser.add_argument('--mode', choices=('native', 'firmware'), default='native')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as temporary:
        image = Path(temporary) / 'dos.img'
        shutil.copyfile(args.image, image)
        g = Console(args, image)
        try:
            g.until(PROMPT.encode(), 0, timeout=90)
            for part in (editing, long_lines, history, macros, programs):
                part(g)
                print(f'  {part.__name__}: ok', flush=True)
        finally:
            g.close()
    print(f'DOSKEY PASS ({args.mode}): {g.checks} checks')


if __name__ == '__main__':
    main()
