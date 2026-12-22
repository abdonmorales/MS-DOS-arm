#!/usr/bin/env python3
"""Sound test: virtio-sound, the E5h tone service, the bell and ARM BASIC's
BEEP, SOUND and PLAY under QEMU.

QEMU records what the guest plays into a WAV file. Each command's sound is
found in it as runs of one frequency (counted from the zero crossings of the
square wave) and silence, and compared with the notes asked for. A second
boot without a sound device checks that notes still take their time.
"""
import argparse
import array
import os
from pathlib import Path
import re
import selectors
import shutil
import struct
import subprocess
import tempfile
import time

RATE = 48000


class Machine:
    def __init__(self, args, image, wav=None, firmware_mode=False):
        cmd = [args.qemu, '-machine', 'virt', '-cpu', 'cortex-a72', '-m', '256',
               '-bios', str(args.firmware),
               '-drive', f'file={image},format=raw,if=none,id=dos',
               # Without a virtio-blk disk the kernel stays in firmware mode.
               *(['-device', 'virtio-scsi-pci', '-device', 'scsi-hd,drive=dos']
                 if firmware_mode else ['-device', 'virtio-blk-pci,drive=dos']),
               '-net', 'none',
               '-nographic', '-monitor', 'none', '-no-reboot',
               '-boot', 'menu=on,splash-time=0']
        if wav:
            cmd += ['-audiodev', f'wav,id=snd0,path={wav},out.frequency={RATE}',
                    '-device', 'virtio-sound-pci,audiodev=snd0']
        self.timeout = args.timeout
        self.output = bytearray()
        self.process = subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT)
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)

    def until(self, expected):
        deadline = time.monotonic() + self.timeout
        mark = len(self.output)
        while time.monotonic() < deadline:
            for key, _ in self.selector.select(timeout=0.02):
                chunk = os.read(key.fileobj.fileno(), 8192)
                if not chunk:
                    raise RuntimeError('QEMU exited: ' + self.output[-600:].decode(errors='replace'))
                self.output.extend(chunk)
            cleaned = re.sub(rb'\x1b\[[0-9;=?]*[A-Za-z]|\r', b'', self.output[mark:])
            if expected in cleaned:
                return cleaned
            if b'CPU exception' in cleaned:
                raise RuntimeError('Fault: ' + self.output[-600:].decode(errors='replace'))
        raise RuntimeError(f'Timed out waiting for {expected!r}: '
                           + self.output[-600:].decode(errors='replace'))

    def send(self, data):
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def command(self, line, prompt=b'A:\\>'):
        """Types a line; returns (its output, seconds until the prompt)."""
        self.send(line.encode())
        self.until(line.encode())
        began = time.monotonic()
        self.send(b'\r')
        return self.until(prompt), time.monotonic() - began

    def basic(self, line):
        return self.command(line, b'Ok\n')

    def quit(self):
        self.selector.close()
        self.process.terminate()        # a clean exit: QEMU completes the WAV
        try:
            self.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()


def samples_of(path):
    """Left-channel samples of the 16-bit stereo WAV."""
    data = path.read_bytes()
    if data[:4] != b'RIFF' or struct.unpack_from('<HHI', data, 20)[1:] != (2, RATE):
        raise RuntimeError('unexpected WAV format')
    body = data[44:]
    pcm = array.array('h', body[:len(body) // 4 * 4])
    return pcm[::2]


def tones_of(samples):
    """[(Hz, ms)] for the runs in the samples; Hz 0 is silence. Runs split
    where the half-period changes by more than 4 % and a sample."""
    runs = []

    def add(kind, length):          # kind: half-period in samples, 0 silence
        if runs:
            last, total, count = runs[-1]
            mean = total / count
            if (kind == 0) == (last == 0) and (
                    kind == 0 or abs(length - mean) <= 1.01 + mean * 0.04):
                runs[-1] = (last, total + length, count + 1)
                return
        runs.append((kind, length, 1))

    position, end = 0, len(samples)
    while position < end:
        start, sign = position, samples[position] > 0
        if samples[position] == 0:
            while position < end and samples[position] == 0:
                position += 1
            if position - start > 1:
                add(0, position - start)
            continue
        while position < end and samples[position] and (samples[position] > 0) == sign:
            position += 1
        add(1, position - start)
    result = []
    for kind, total, count in runs:
        if total < RATE * 0.004:
            continue                # the odd half-wave at a boundary
        hz = 0 if kind == 0 else RATE * count / total / 2
        if result and (hz == 0) == (result[-1][0] == 0) and \
                abs(hz - result[-1][0]) <= hz * 0.01:
            result[-1] = (result[-1][0], result[-1][1] + total * 1000 / RATE)
        else:
            result.append((hz, total * 1000 / RATE))
    return result


def compare(expected, heard):
    """Checks the notes heard against [(Hz, ms)]; ms None: stopped early,
    ms negative: must follow the note before it without a gap."""
    got = list(heard)
    for number, (hz, ms) in enumerate(expected, 1):
        problem = None
        joined = ms is not None and ms < 0
        if hz and got and got[0][0] == 0 and not joined:
            got.pop(0)          # silence between commands
        real_hz, real_ms = got.pop(0) if got else (0, 0)
        if abs(real_hz - hz) > max(1.5, hz * 0.004):
            problem = 'wrong pitch'
        elif ms is None:
            if not 200 < real_ms < 2500:
                problem = 'not stopped in time'
        elif real_ms < abs(ms) - 4 or (hz and real_ms > abs(ms) + 4):
            problem = 'wrong length'
        if problem:
            raise SystemExit(f'FAIL: note {number}, {hz} Hz for {ms} ms: {problem}, heard '
                             f'{real_hz:.1f} Hz for {real_ms:.1f} ms\nheard: '
                             + ' '.join(f'{h:.0f}/{m:.0f}' for h, m in heard))
    if any(hz for hz, _ in got):
        raise SystemExit(f'FAIL: sound after the last note: {got}')
    return len(expected)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('image', type=Path)
    parser.add_argument('--firmware', required=True, type=Path)
    parser.add_argument('--qemu', default='qemu-system-aarch64')
    parser.add_argument('--timeout', type=float, default=40)
    parser.add_argument('--log', type=Path)
    args = parser.parse_args()
    devices = subprocess.run([args.qemu, '-device', 'help'], capture_output=True, text=True)
    if 'virtio-sound-pci' not in devices.stdout + devices.stderr:
        raise SystemExit('FAIL: this QEMU has no virtio-sound-pci (needs QEMU 8.2 or later)')
    began = time.monotonic()
    logs = bytearray()
    with tempfile.TemporaryDirectory(prefix='arm64-sound-') as directory:
        directory = Path(directory)
        image = directory / 'test.img'
        shutil.copyfile(args.image, image)
        (directory / 'BELL.TXT').write_bytes(b'ding\x07\x07 dong\r\n')
        with image.open('rb') as disk:
            start = struct.unpack_from('<I', disk.read(512), 454)[0]
        subprocess.run(['mcopy', '-i', f'{image}@@{start * 512}',
                        str(directory / 'BELL.TXT'), '::/BELL.TXT'], check=True,
                       env=dict(os.environ, MTOOLS_SKIP_CHECK='1'))
        wav = directory / 'out.wav'
        expected = []

        def note(hz, ms):
            expected.append((hz, ms))

        machine = Machine(args, image, wav)
        try:
            if b'Platform: native AArch64 kernel' not in machine.until(b'A:\\>'):
                raise RuntimeError('Not in native mode')
            text, _ = machine.command('type BELL.TXT')
            if b'ding dong' not in text or b'\x07' in text:
                raise RuntimeError(f'the bell characters were not taken: {text!r}')
            # To AUX 07h is data: it goes down the line and nothing beeps.
            if b'ding\x07\x07 dong' not in machine.command('copy /b BELL.TXT AUX')[0]:
                raise RuntimeError('AUX lost the 07h bytes')
            for _ in range(2):
                note(800, 200)
                note(0, 50)
            machine.command('basic', b'Ok\n')
            # Past the silent second after which the kernel stops the stream:
            # QEMU's WAV writer makes up for idle time in a running stream by
            # taking the next notes too fast, which would spoil the timing.
            time.sleep(1.8)
            # Foreground PLAY: legato, then normal and staccato notes, a
            # rest, a sharp, dots, and a wait until it has finished.
            _, spent = machine.basic('PLAY "T120 ML O2 L4 A O3 C E8. P8 MN O4 L8 C MS C# T240 N34"')
            for hz, ms in [(440, 500), (523, 500), (659, 375), (0, 250), (1047, 219),
                           (0, 31), (1109, 187), (0, 63), (440, 94), (0, 31)]:
                note(hz, ms)
            if not 1.9 < spent < 4:
                raise RuntimeError(f'foreground PLAY took {spent:.2f} s, not about 2.2 s')
            time.sleep(0.3)
            # Background music returns at once; SOUND and BEEP follow it.
            _, spent = machine.basic('PLAY "MB ML T120 O1 L4 AB": SOUND 1000, 9: BEEP')
            if spent > 0.9:
                raise RuntimeError(f'background PLAY took {spent:.2f} s')
            for hz, ms in [(220, 500), (247, 500), (1000, 494), (800, 250)]:
                note(hz, ms)
            # The music, then again a silent second: with idle time to make up
            # for, the WAV writer swallows the first note at once, and a slow
            # host is then late with the second.
            time.sleep(3.4)
            # More than 64 notes: BASIC waits for room in the queue.
            machine.basic('PLAY "MF": FOR I = 1 TO 50: SOUND 300 + 300 * (I MOD 2), 1: NEXT')
            for index in range(50):
                # From the third on without a gap: starting the stream also
                # fills QEMU's own buffer faster than real time.
                note(300 if index % 2 else 600, -54 if index > 1 else 54)
            time.sleep(0.5)
            # Ctrl-C ends a long note at once; SOUND n, 0 ends one too.
            machine.send(b'SOUND 2000, 60: PLAY "MFP1"\r')
            time.sleep(1)
            machine.send(b'\x03')
            machine.until(b'Break')
            machine.basic('PRINT 1')
            note(2000, None)
            time.sleep(1.5)             # long enough for the stream to stop
            machine.basic('SOUND 3000, 600')
            time.sleep(0.5)
            machine.basic('SOUND 3000, 0')
            note(3000, None)
            time.sleep(0.3)
            for bad in ('SOUND 36, 1', 'SOUND 40, 65536', 'PLAY "H"', 'PLAY "T31"',
                        'PLAY "O7"', 'PLAY "N85"'):
                if b'Illegal function call' not in machine.basic(bad)[0]:
                    raise RuntimeError(f'{bad} was accepted')
            machine.command('system')
            # Leaving BASIC ends a note that is still playing.
            note(500, None)
            machine.command('basic', b'Ok\n')
            machine.basic('SOUND 500, 600')
            time.sleep(0.4)
            machine.command('system')
        finally:
            machine.quit()
            logs += machine.output
            if args.log:
                args.log.write_bytes(logs)
                if wav.exists():
                    shutil.copyfile(wav, args.log.with_suffix('.wav'))

        checked = compare(expected, tones_of(samples_of(wav)))

        # The same device in firmware mode (as on the live CD), which has no
        # timer tick: the queue advances at DOS calls and at the prompt.
        machine = Machine(args, image, wav, firmware_mode=True)
        try:
            if b'Platform: native' in machine.until(b'A:\\>'):
                raise RuntimeError('Not in firmware mode')
            machine.command('type BELL.TXT')
            machine.command('basic', b'Ok\n')
            machine.basic('PLAY "T120 ML O2 L8 A O3 C E": BEEP')
            time.sleep(0.6)
            machine.command('system')
        finally:
            machine.quit()
            logs += machine.output
            if args.log:
                args.log.write_bytes(logs)
        checked += compare([(800, 200), (0, 50), (800, 200), (0, 50), (440, 250), (523, 250),
                            (659, 250), (800, 250)], tones_of(samples_of(wav)))

        # No sound device: silent, but in time.
        machine = Machine(args, image)
        try:
            machine.until(b'A:\\>')
            machine.command('basic', b'Ok\n')
            _, spent = machine.basic('PLAY "T120 L4 CDE"')
            if not 1.3 < spent < 3:
                raise RuntimeError(f'without a device PLAY took {spent:.2f} s, not 1.5 s')
            machine.command('system')
        finally:
            machine.quit()
            logs += machine.output
            if args.log:
                args.log.write_bytes(logs)
    print(f'PASS: virtio-sound: {checked} notes and rests heard at the right pitch and '
          f'length (native and firmware mode); a machine without sound keeps time, '
          f'{time.monotonic() - began:.1f}s.')


if __name__ == '__main__':
    main()
