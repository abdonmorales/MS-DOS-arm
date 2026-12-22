#!/usr/bin/env python3
"""Host-side unit tests: call individual AArch64 routines from kernel.elf.

The routines run under the Unicorn CPU emulator with no firmware and no boot,
so leaf code can be checked against a Python reference over every input in
its domain (or a large exhaustive slice of it) in a few seconds. Where the
domain is finite and fully enumerated, a pass is a proof for that routine.

Only routines that need no UEFI services are called here. Anything that
reaches firmware stops with a clear error instead of running off into
unmapped memory.
"""
import argparse
import concurrent.futures
import datetime
import functools
import itertools
import os
import re
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path

try:
    from unicorn import Uc, UcError, UC_ARCH_ARM64, UC_MODE_ARM, UC_PROT_ALL, UC_HOOK_CODE
    from unicorn.arm64_const import UC_ARM64_REG_X0, UC_ARM64_REG_SP, UC_ARM64_REG_LR, \
        UC_ARM64_REG_PC
except ImportError:
    sys.exit('unit.py needs the Unicorn emulator: python3 -m pip install unicorn')

SOURCE = Path(__file__).resolve().parent.parent
IMAGE_BASE = 0x1000          # link.ld: first section VMA; kernel.bin starts here
MEMORY_SIZE = 0x400000
SCRATCH = 0x300000           # argument strings
STACK_TOP = 0x3F0000
RETURN_TRAP = 0x3FF000       # BRK #0; reaching it ends a call
CALL_TIMEOUT = 2.0           # seconds; any single routine call is microseconds


class Kernel:
    def __init__(self, build, nm):
        self.build = build
        self.symbols = {}
        listing = subprocess.check_output([nm, str(build / 'kernel.elf')], text=True)
        for line in listing.splitlines():
            parts = line.split()
            if len(parts) == 3:
                self.symbols.setdefault(parts[2], int(parts[0], 16))
        image = (build / 'kernel.bin').read_bytes()
        end = self.symbols.get('__image_end', IMAGE_BASE + len(image))
        if end >= SCRATCH:
            raise RuntimeError('kernel image overlaps the unit-test scratch area')
        self.cpu = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
        self.cpu.mem_map(0, MEMORY_SIZE, UC_PROT_ALL)
        self.cpu.mem_write(IMAGE_BASE, image)
        self.cpu.mem_write(RETURN_TRAP, bytes.fromhex('000020d4'))
        self.stops = {}
        self.stopped_at = None
        # A hung routine must fail the test, not stall it. Unicorn's own
        # count=/timeout= limits make every call several times slower, so a
        # watchdog thread stops the CPU when one call runs past CALL_TIMEOUT.
        self.call_serial = 0
        self.in_call = False
        self.timed_out = False
        threading.Thread(target=self._watchdog, daemon=True).start()

    def _watchdog(self):
        seen = None
        while True:
            time.sleep(CALL_TIMEOUT / 2)
            current = (self.call_serial, self.in_call)
            if current[1] and current == seen:
                self.timed_out = True
                self.cpu.emu_stop()
            seen = current

    def address(self, name):
        try:
            return self.symbols[name]
        except KeyError:
            raise RuntimeError('symbol not found in kernel.elf: ' + name) from None

    def stop_at(self, names):
        """Stop a call as soon as execution reaches any of these symbols."""
        for name in names:
            address = self.address(name)
            if address not in self.stops:
                self.stops[address] = name
                self.cpu.hook_add(UC_HOOK_CODE, self._stop_hook, begin=address, end=address)

    def _stop_hook(self, cpu, address, size, data):
        self.stopped_at = self.stops[address]
        cpu.emu_stop()

    def call(self, name, *args, w8=None, results=3):
        """Run a routine with AAPCS64 integer arguments; return x0 onward.

        Only the registers named by the call are written and read, because
        each Unicorn register access costs about as much as a short routine.
        """
        cpu = self.cpu
        for index, value in enumerate(args):
            cpu.reg_write(UC_ARM64_REG_X0 + index, value)
        if w8 is not None:
            cpu.reg_write(UC_ARM64_REG_X0 + 8, w8)
        cpu.reg_write(UC_ARM64_REG_SP, STACK_TOP)
        cpu.reg_write(UC_ARM64_REG_LR, RETURN_TRAP)
        self.stopped_at = None
        self.call_serial += 1
        self.in_call = True
        try:
            # No count/timeout limit: either one makes Unicorn several times slower.
            cpu.emu_start(self.address(name), RETURN_TRAP)
        except UcError as error:
            pc = cpu.reg_read(UC_ARM64_REG_PC)
            raise RuntimeError(f'{name} faulted at pc={pc:#x}: {error}') from None
        finally:
            self.in_call = False
        pc = cpu.reg_read(UC_ARM64_REG_PC)
        if self.timed_out:
            raise RuntimeError(f'{name} did not return within {CALL_TIMEOUT:g}s '
                               f'(pc={pc:#x}); infinite loop?')
        if self.stopped_at is None and pc != RETURN_TRAP:
            raise RuntimeError(f'{name} stopped at pc={pc:#x} without returning')
        return [cpu.reg_read(UC_ARM64_REG_X0 + index) for index in range(results)]

    def strings(self, *values):
        """Place NUL-terminated byte strings in scratch memory; return addresses."""
        addresses, cursor = [], SCRATCH
        for value in values:
            self.cpu.mem_write(cursor, value + b'\0')
            addresses.append(cursor)
            cursor += (len(value) + 16) & ~15
        return addresses


def valid_dos_date(year, month, day):
    try:
        datetime.date(year, month, day)
    except ValueError:
        return False
    return 1980 <= year <= 2107


def test_dates(kernel):
    """validate_date, date_to_days, days_to_date: every y/m/d for 1975-2111."""
    epoch = datetime.date(1980, 1, 1)
    calls = 0
    for year in range(1975, 2112):
        for month in range(0, 14):
            for day in range(0, 33):
                expected = valid_dos_date(year, month, day)
                actual = kernel.call('validate_date', year, month, day, results=1)[0] == 0
                calls += 1
                if actual != expected:
                    raise AssertionError(f'validate_date({year}, {month}, {day}) = {actual}')
                if not expected:
                    continue
                days = (datetime.date(year, month, day) - epoch).days
                got = kernel.call('date_to_days', year, month, day, results=1)[0]
                if got != days:
                    raise AssertionError(f'date_to_days({year}, {month}, {day}) = {got}, '
                                         f'expected {days}')
                got = kernel.call('days_to_date', days)[:3]
                if got != [year, month, day]:
                    raise AssertionError(f'days_to_date({days}) = {got}')
                calls += 2
    return calls


def efi_time(year, month, day, hour=0, minute=0, second=0):
    return (year.to_bytes(2, 'little') + bytes([month, day, hour, minute, second]) +
            bytes(9))


def test_pack_efi_time(kernel):
    """pack_efi_time: every calendar date 1975-2111, then every time of day."""
    (buffer,) = kernel.strings(bytes(16))
    calls = 0

    def check(year, month, day, hour, minute, second):
        kernel.cpu.mem_write(buffer, efi_time(year, month, day, hour, minute, second))
        date, clock = kernel.call('pack_efi_time', buffer, results=2)
        if 1980 <= year <= 2107:
            expected = (((year - 1980) << 9) | (month << 5) | day,
                        (hour << 11) | (minute << 5) | (second >> 1))
        else:
            expected = (0, 0)
        if (date & 0xffffffff, clock & 0xffffffff) != expected:
            raise AssertionError(f'pack_efi_time({year}-{month}-{day} {hour}:{minute}:'
                                 f'{second}) = {date:#x}, {clock:#x}; expected '
                                 f'{expected[0]:#x}, {expected[1]:#x}')

    day = datetime.date(1975, 1, 1)
    while day.year < 2112:
        check(day.year, day.month, day.day, 23, 59, 59)
        day += datetime.timedelta(days=1)
        calls += 1
    for hour, minute, second in itertools.product(range(24), range(60), range(60)):
        check(2026, 11, 26, hour, minute, second)
        calls += 1
    return calls


# ---- RTC / Unix time conversions (workstream: DATE/TIME persistence) ----
UNIX_1980 = 315532800
DOS_MAX = (datetime.date(2108, 1, 1) - datetime.date(1980, 1, 1)).days * 86400 - 1
UNIX_EPOCH = datetime.datetime(1970, 1, 1)


def unix_samples():
    """Unix seconds around every boundary that matters, plus every day
    1970-2110 at a few times of day."""
    marks = [datetime.datetime(*v) for v in [
        (1970, 1, 1), (1979, 12, 31, 23, 59, 59), (1980, 1, 1), (1980, 2, 29),
        (1980, 3, 1), (1999, 12, 31, 23, 59, 59), (2000, 1, 1), (2000, 2, 29),
        (2000, 3, 1), (2038, 1, 19, 3, 14, 7), (2038, 1, 19, 3, 14, 8),
        (2099, 12, 31, 23, 59, 59), (2100, 2, 28, 23, 59, 59), (2100, 3, 1),
        (2104, 2, 29), (2106, 2, 7, 6, 28, 15), (2106, 2, 7, 6, 28, 16),
        (2107, 12, 31, 23, 59, 59), (2108, 1, 1)]]
    values = set()
    for mark in marks:
        base = int((mark - UNIX_EPOCH).total_seconds())
        values.update(base + delta for delta in range(-2, 3))
    day = 0
    while day < (datetime.date(2111, 1, 1) - datetime.date(1970, 1, 1)).days:
        for second in (0, 1, 43199, 86399):
            values.add(day * 86400 + second)
        day += 1
    values.update((0, 2**32 - 1, 2**32, 2**40))
    return sorted(v for v in values if v >= 0)


def test_unix_to_dos(kernel):
    """clock_unix_to_dos / clock_dos_to_unix, then days_to_date on the result:
    leap years, 2000, 2100, the 1980 and 2107 clamps, the 32-bit RTC limit."""
    calls = 0
    for unix in unix_samples():
        dos, clamped = kernel.call('clock_unix_to_dos', unix, results=2)
        expected = min(max(unix - UNIX_1980, 0), DOS_MAX)
        if dos != expected or clamped != (expected != unix - UNIX_1980):
            raise AssertionError(f'clock_unix_to_dos({unix}) = {dos}, {clamped}')
        calls += 1
        if clamped:
            continue
        back = kernel.call('clock_dos_to_unix', dos, results=1)[0]
        if back != unix:
            raise AssertionError(f'clock_dos_to_unix({dos}) = {back}, expected {unix}')
        when = UNIX_EPOCH + datetime.timedelta(seconds=unix)
        got = kernel.call('days_to_date', dos // 86400)[:3]
        if got != [when.year, when.month, when.day]:
            raise AssertionError(f'unix {unix}: days_to_date gave {got}, expected {when}')
        calls += 2
    return calls


def test_efi_unix(kernel):
    """efi_time_to_unix / unix_to_efi_time against Python for every date
    1975-2111 and every hour/minute, plus invalid fields."""
    (buffer,) = kernel.strings(bytes(16))
    calls = 0

    def to_unix(*fields):
        kernel.cpu.mem_write(buffer, efi_time(*fields))
        return kernel.call('efi_time_to_unix', buffer, results=2)[:2]

    def check(when):
        nonlocal calls
        unix = int((when - UNIX_EPOCH).total_seconds())
        valid = 1980 <= when.year <= 2107
        got = to_unix(when.year, when.month, when.day, when.hour, when.minute, when.second)
        if got != ([unix, 0] if valid else [0, 1]):
            raise AssertionError(f'efi_time_to_unix({when}) = {got}, expected {unix}')
        calls += 1
        if not valid:
            return
        kernel.cpu.mem_write(buffer, bytes([0xaa]) * 16)
        kernel.call('unix_to_efi_time', unix, buffer, results=1)
        expected = efi_time(when.year, when.month, when.day, when.hour, when.minute,
                            when.second)
        expected = expected[:12] + b'\xff\x07' + expected[14:]   # unspecified zone
        actual = bytes(kernel.cpu.mem_read(buffer, 16))
        if actual != expected:
            raise AssertionError(f'unix_to_efi_time({unix}) = {actual.hex()}, '
                                 f'expected {expected.hex()}')
        calls += 1

    day = datetime.datetime(1975, 1, 1, 23, 59, 59)
    while day.year < 2112:
        check(day)
        day += datetime.timedelta(days=1)
    for hour, minute in itertools.product(range(24), range(60)):
        check(datetime.datetime(2100, 2, 28, hour, minute, minute))
    for fields in [(2026, 2, 29), (2100, 2, 29), (2026, 13, 1), (2026, 1, 0),
                   (2026, 1, 1, 24), (2026, 1, 1, 0, 60), (2026, 1, 1, 0, 0, 60)]:
        if to_unix(*fields)[1] != 1:
            raise AssertionError(f'efi_time_to_unix accepted {fields}')
        calls += 1
    return calls


def test_rtc_pl031(kernel):
    """rtc_read_unix / rtc_write_unix on a fake PL031 in scratch memory."""
    rtc = SCRATCH + 0x1000
    kernel.cpu.mem_write(kernel.address('plat_rtc'), rtc.to_bytes(8, 'little'))
    calls = 0
    for unix in (0, UNIX_1980, 1700000000, 2**31, 2**32 - 1):
        kernel.cpu.mem_write(rtc, unix.to_bytes(4, 'little'))
        if kernel.call('rtc_read_unix', results=2) != [unix, 0]:
            raise AssertionError(f'rtc_read_unix did not return RTCDR {unix}')
        calls += 1
    for unix, stored in ((UNIX_1980, True), (1700000000, True), (2**32 - 1, True),
                         (UNIX_1980 - 1, False), (2**32, False), (UNIX_1980 + DOS_MAX, False)):
        kernel.cpu.mem_write(rtc + 8, bytes(4))
        result = kernel.call('rtc_write_unix', unix, results=1)[0]
        written = int.from_bytes(kernel.cpu.mem_read(rtc + 8, 4), 'little')
        if (result == 0) != stored or written != (unix if stored else 0):
            raise AssertionError(f'rtc_write_unix({unix}) = {result}, RTCLR {written}')
        calls += 1
    return calls
# ---- end RTC / Unix time conversions ----


def reference_wildcard(pattern, name):
    """DOS-flavoured glob: ? is one character, * any run, ASCII letters fold
    case, and the exact pattern *.* also matches names with no extension."""
    if pattern == b'*.*':
        return True
    fold = bytes.maketrans(b'abcdefghijklmnopqrstuvwxyz', b'ABCDEFGHIJKLMNOPQRSTUVWXYZ')
    pattern, name = pattern.translate(fold), name.translate(fold)

    @functools.lru_cache(maxsize=None)
    def match(p, n):
        if p == len(pattern):
            return n == len(name)
        if pattern[p] == ord('*'):
            return match(p + 1, n) or (n < len(name) and match(p, n + 1))
        if n < len(name) and pattern[p] in (ord('?'), name[n]):
            return match(p + 1, n + 1)
        return False
    return match(0, 0)


def check_wildcard(kernel, pairs):
    calls = 0
    for pattern, name in pairs:
        pattern_address, name_address = kernel.strings(pattern, name)
        actual = kernel.call('wildcard_match', pattern_address, name_address,
                             results=1)[0] == 1
        calls += 1
        if actual != reference_wildcard(pattern, name):
            raise AssertionError(f'wildcard_match({pattern!r}, {name!r}) = {actual}')
    return calls


def test_wildcard_strings(kernel):
    """wildcard_match: every pattern over {a,B,?,*,.} and name over {a,b,B,.} up to
    four characters, plus DOS spellings."""
    patterns = [bytes(p) for n in range(5) for p in itertools.product(b'aB?*.', repeat=n)]
    names = [bytes(p) for n in range(5) for p in itertools.product(b'abB.', repeat=n)]
    extra = [(b'*.*', b'NOEXT'), (b'*.*', b''), (b're?amed.*', b'RENAMED.TXT'),
             (b'*.TXT', b'armtest.txt'), (b'*.TXT', b'ARMTEST.TX'), (b'A*B*C', b'AXBYBC')]
    return check_wildcard(kernel, itertools.chain(itertools.product(patterns, names), extra))


def test_wildcard_bytes(kernel):
    """wildcard_match: every pair of single bytes 1-255, which covers case folding."""
    single = [bytes([n]) for n in range(1, 256)]
    return check_wildcard(kernel, itertools.product(single, single))


def documented_functions():
    """Function numbers listed in the ABI.md dispatch table."""
    numbers = set()
    for line in (SOURCE / 'ABI.md').read_text().splitlines():
        cell = line.split('|')[1] if line.startswith('| `') else ''
        numbers.update(int(value, 16) for value in re.findall(r'`([0-9A-Fa-f]{2})h`', cell))
    return numbers


# DOS function number -> handler label in dos_call. This is the spec the binary
# is checked against; change it together with dispatch.S and ABI.md.
DISPATCH = {
    0x00: 'dos_terminate_zero', 0x01: 'dos_console_input', 0x02: 'dos_console_out',
    0x03: 'dos_aux_input', 0x04: 'dos_aux_output', 0x05: 'dos_printer_output',
    0x06: 'dos_console_direct', 0x07: 'dos_console_noecho', 0x08: 'dos_console_noecho',
    0x09: 'dos_print_string', 0x0a: 'dos_console_buffer', 0x0b: 'dos_console_status',
    0x0c: 'dos_console_flush', 0x0d: 'dos_disk_reset', 0x0e: 'dos_set_drive',
    0x0f: 'fcbx_open', 0x10: 'fcbx_close', 0x11: 'dos_fcb_find_first',
    0x12: 'dos_fcb_find_next', 0x13: 'dos_fcb_delete_wild', 0x14: 'fcbx_seq_read',
    0x15: 'fcbx_seq_write', 0x16: 'fcbx_create', 0x17: 'dos_fcb_rename',
    0x18: 'dos_null_function', 0x19: 'dos_get_drive', 0x1a: 'dos_set_dta',
    0x1b: 'dos_alloc_info_default', 0x1c: 'dos_alloc_info', 0x1d: 'dos_null_function',
    0x1e: 'dos_null_function', 0x1f: 'dos_get_dpb_default', 0x20: 'dos_null_function',
    0x21: 'fcbx_random_read', 0x22: 'fcbx_random_write', 0x23: 'fcbx_get_length',
    0x24: 'fcbx_get_position', 0x25: 'dos_set_vector', 0x26: 'dos_create_psp',
    0x27: 'fcbx_block_read', 0x28: 'fcbx_block_write', 0x29: 'dos_parse_filename',
    0x2a: 'dos_get_date', 0x2b: 'dos_set_date', 0x2c: 'dos_get_time',
    0x2d: 'dos_set_time', 0x2e: 'dos_set_verify', 0x2f: 'dos_get_dta',
    0x30: 'dos_get_version', 0x31: 'dos_keep_process', 0x32: 'dos_get_dpb',
    0x33: 'dos_break', 0x34: 'dos_get_indos', 0x35: 'dos_get_vector',
    0x36: 'dos_free_space', 0x37: 'dos_switchar', 0x38: 'dos_country',
    0x39: 'dos_mkdir', 0x3a: 'dos_rmdir', 0x3b: 'dos_chdir', 0x3c: 'dos_create',
    0x3d: 'dos_open', 0x3e: 'dos_close', 0x3f: 'dos_read', 0x40: 'dos_write',
    0x41: 'dos_delete', 0x42: 'dos_seek', 0x43: 'dos_attributes', 0x44: 'dos_ioctl',
    0x45: 'dos_dup', 0x46: 'dos_dup2', 0x47: 'dos_getcwd', 0x48: 'dos_allocate',
    0x49: 'dos_free', 0x4a: 'dos_resize', 0x4b: 'dos_exec_call', 0x4c: 'dos_terminate',
    0x4d: 'dos_get_exit_code', 0x4e: 'dos_find_first', 0x4f: 'dos_find_next',
    0x50: 'dos_set_psp', 0x51: 'dos_get_psp', 0x52: 'dos_list_of_lists',
    0x53: 'dos_translate_bpb', 0x54: 'dos_get_verify', 0x55: 'dos_child_psp',
    0x56: 'dos_rename', 0x57: 'dos_file_time', 0x58: 'dos_strategy',
    0x59: 'dos_extended_error', 0x5a: 'dos_create_temp', 0x5b: 'dos_create_new',
    0x5c: 'dos_lock', 0x5d: 'dos_server', 0x5e: 'dos_network_machine',
    0x5f: 'dos_network_redirect', 0x60: 'dos_truename', 0x61: 'dos_null_function',
    0x62: 'dos_get_psp', 0x63: 'dos_dbcs', 0x64: 'dos_null_function',
    0x65: 'dos_ext_country', 0x66: 'dos_code_page', 0x67: 'dos_handle_count',
    0x68: 'dos_commit', 0x69: 'dos_media_id', 0x6a: 'dos_commit',
    0x6b: 'dos_null_function', 0x6c: 'dos_extended_open',
    0xe0: 'disk_services', 0xe1: 'net_services', 0xe2: 'fbcon_dos_info',
    0xe3: 'mode_services', 0xe4: 'print_services', 0xe5: 'sound_services',
    0xe6: 'dos_run_command',
    0xe7: 'doskey_services',
}


def test_dispatcher(kernel):
    """dos_call: every function number 0-255, plus out-of-range w8 values.

    Each number in DISPATCH must reach its handler; every other number must
    return x0=1, x1=1 without touching a handler. DISPATCH must list exactly
    the functions ABI.md documents.
    """
    table = DISPATCH
    documented = documented_functions()
    if set(table) != documented:
        raise AssertionError('DISPATCH and ABI.md disagree; only in DISPATCH: '
                             f'{sorted(hex(n) for n in set(table) - documented)}, only in '
                             f'ABI.md: {sorted(hex(n) for n in documented - set(table))}')
    kernel.stop_at(set(table.values()))
    # dos_call must look only at w8: the upper half of x8 is garbage.
    values = list(range(256)) + [0x100 + n for n in table] + [0xffffffff, 0x8000000d,
                                                            0xdead_0000_0000_000d,
                                                            0xffff_ffff_0000_0040]
    for number in values:
        x0, x1 = kernel.call('dos_call', w8=number, results=2)
        expected = table.get(number & 0xffffffff)
        if expected is None:
            if kernel.stopped_at is not None or (x0, x1) != (1, 1):
                raise AssertionError(f'dos_call w8={number:#x} should fail with error 1, '
                                     f'reached {kernel.stopped_at}, x0={x0}, x1={x1}')
        elif kernel.stopped_at != expected:
            raise AssertionError(f'dos_call w8={number:#x} reached {kernel.stopped_at}, '
                                 f'expected {expected}')
    return len(values)


FDT_CASES = [
    # (description, device tree source, expected (base, plat_uart_type))
    ('QEMU virt: PL011 by path', '''
        / { #address-cells = <2>; #size-cells = <2>;
            chosen { stdout = "/x"; stdout-path = "/pl011@9000000"; };
            pl011@9000000 { compatible = "arm,pl011", "arm,primecell";
                            reg = <0x0 0x9000000 0x0 0x1000>; }; };''', (0x9000000, 0)),
    ('Pi 4: alias with options, mini UART behind a translating ranges', '''
        / { #address-cells = <2>; #size-cells = <1>;
            aliases { serial1 = "/soc/serial@7e201000"; serial0 = "/soc/serial@7e215040"; };
            chosen { stdout-path = "serial0:115200n8"; };
            soc { #address-cells = <1>; #size-cells = <1>;
                  ranges = <0x7c000000 0x0 0xfc000000 0x2000000>,
                           <0x7e000000 0x0 0xfe000000 0x1800000>;
                  serial@7e201000 { compatible = "arm,pl011"; reg = <0x7e201000 0x200>; };
                  serial@7e215040 { compatible = "brcm,bcm2835-aux-uart";
                                    reg = <0x7e215040 0x40>; }; }; };''', (0xfe215040, 1)),
    ('DesignWare 16550, 32-bit registers, empty ranges', '''
        / { #address-cells = <2>; #size-cells = <2>;
            chosen { stdout-path = "/soc/serial@ff1a0000:1500000n8"; };
            soc { #address-cells = <2>; #size-cells = <2>; ranges;
                  serial@ff1a0000 { compatible = "rockchip,rk3399-uart", "snps,dw-apb-uart";
                                    reg = <0x0 0xff1a0000 0x0 0x100>;
                                    reg-shift = <2>; reg-io-width = <4>; }; }; };''', (0xff1a0000, 1)),
    ('16550 with byte registers (defaults)', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/uart@1c28000"; };
            uart@1c28000 { compatible = "ns16550a"; reg = <0x1c28000 0x400>; }; };''', (0x1c28000, 2)),
    ('16550 with byte registers 4 apart', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/uart@1c28000"; };
            uart@1c28000 { compatible = "ns16550a"; reg = <0x1c28000 0x400>;
                           reg-shift = <2>; }; };''', (0x1c28000, 3)),
    ('16550 with an unsupported register layout', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/uart@1000"; };
            uart@1000 { compatible = "ns16550a"; reg = <0x1000 0x100>;
                        reg-shift = <1>; }; };''', (0, 0)),
    ('linux,stdout-path and a node named without its unit address', '''
        / { #address-cells = <2>; #size-cells = <2>;
            chosen { linux,stdout-path = "/uart"; };
            uart@9000000 { compatible = "arm,sbsa-uart";
                           reg = <0x0 0x9000000 0x0 0x1000>; }; };''', (0x9000000, 0)),
    ('a UART kind ARM DOS does not drive', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/serial@30860000"; };
            serial@30860000 { compatible = "fsl,imx8mq-uart"; reg = <0x30860000 0x10000>; }; };''', (0x30860000, 4)),
    ('an 8-bit big-endian LPUART is not driven', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/serial@2950000"; };
            serial@2950000 { compatible = "fsl,vf610-lpuart"; reg = <0x2950000 0x1000>; }; };''', (0, 0)),
    ('an NXP ls1021a LPUART is not driven', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/serial@2950000"; };
            serial@2950000 { compatible = "fsl,ls1021a-lpuart"; reg = <0x2950000 0x1000>; }; };''', (0, 0)),
    ('MediaTek 16550 with 32-bit registers', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/serial@11002000"; };
            serial@11002000 { compatible = "mediatek,mt6577-uart", "mediatek,mt6765-uart";
                              reg = <0x11002000 0x400>; reg-shift = <2>; reg-io-width = <4>; }; };''', (0x11002000, 1)),
    ('a bus without ranges is not memory-mapped', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/bus/uart@10"; };
            bus { #address-cells = <1>; #size-cells = <1>;
                  uart@10 { compatible = "arm,pl011"; reg = <0x10 0x100>; }; }; };''', (0, 0)),
    ('an address outside every range', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/soc/uart@9000"; };
            soc { #address-cells = <1>; #size-cells = <1>; ranges = <0x0 0x10000000 0x1000>;
                  uart@9000 { compatible = "arm,pl011"; reg = <0x9000 0x100>; }; }; };''', (0, 0)),
    ('a path that names no node', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/uart@2000"; };
            uart@1000 { compatible = "arm,pl011"; reg = <0x1000 0x100>; }; };''', (0, 0)),
    ('no stdout-path', '''
        / { #address-cells = <1>; #size-cells = <1>; chosen { };
            uart@1000 { compatible = "arm,pl011"; reg = <0x1000 0x100>; }; };''', (0, 0)),
    ('an alias that does not exist', '''
        / { #address-cells = <1>; #size-cells = <1>;
            aliases { serial1 = "/uart@1000"; };
            chosen { stdout-path = "serial0"; };
            uart@1000 { compatible = "arm,pl011"; reg = <0x1000 0x100>; }; };''', (0, 0)),
    ('an unrelated subtree deeper than the recorded levels', '''
        / { #address-cells = <1>; #size-cells = <1>;
            a { b { c { d { e { f { g { h { i { j { }; }; }; }; }; }; }; }; }; };
            chosen { stdout-path = "/uart@1000"; };
            uart@1000 { compatible = "arm,pl011"; reg = <0x1000 0x100>; }; };''', (0x1000, 0)),
    ('a 3-cell (PCI) bus is refused rather than misread', '''
        / { #address-cells = <2>; #size-cells = <2>;
            chosen { stdout-path = "/pci/uart@1000"; };
            pci { #address-cells = <3>; #size-cells = <2>;
                  ranges = <0x01000000 0 0 0x0 0x3eff0000 0 0x10000>,
                           <0x02000000 0 0 0x0 0x10000000 0 0x10000000>;
                  uart@1000 { compatible = "ns16550a"; reg = <0x02000000 0 0x1000 0 8>; }; }; };''', (0, 0)),
    ('a disabled UART', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/uart@1000"; };
            uart@1000 { compatible = "arm,pl011"; reg = <0x1000 0x100>; status = "disabled"; }; };''', (0, 0)),
    ('a UART with status "okay"', '''
        / { #address-cells = <1>; #size-cells = <1>;
            chosen { stdout-path = "/uart@1000"; };
            uart@1000 { compatible = "arm,pl011"; reg = <0x1000 0x100>; status = "okay"; }; };''', (0x1000, 0)),
]

# One case per accepted compatible of the NXP, Samsung/Apple and Amlogic
# UARTs: (compatible, plat_uart_type).
for _compatible, _type in [
        ('fsl,imx8mq-uart', 4), ('fsl,imx8mm-uart', 4), ('fsl,imx8mn-uart', 4),
        ('fsl,imx8mp-uart', 4), ('fsl,imx6q-uart', 4), ('fsl,imx21-uart', 4),
        ('fsl,imx8qxp-lpuart', 5), ('fsl,imx8ulp-lpuart', 5),
        ('fsl,imx7ulp-lpuart', 5), ('fsl,imx93-lpuart', 5),
        ('apple,s5l-uart', 6), ('samsung,exynos4210-uart', 6),
        ('amlogic,meson-gx-uart', 7), ('amlogic,meson-ao-uart', 7)]:
    FDT_CASES.append((_compatible, f'''
        / {{ #address-cells = <2>; #size-cells = <2>;
            chosen {{ stdout-path = "/serial@12340000"; }};
            serial@12340000 {{ compatible = "{_compatible}", "other,uart";
                              reg = <0x0 0x12340000 0x0 0x1000>; }}; }};''', (0x12340000, _type)))



def test_fdt_console(kernel):
    """plat_fdt_console: the console UART from /chosen stdout-path in device
    trees built by dtc (paths, aliases, ranges, UART kinds, failures)."""
    if shutil.which('dtc') is None:
        print('skip test_fdt_console: needs dtc (device-tree-compiler)', file=sys.stderr)
        return 0
    calls = 0
    for name, source, expected in FDT_CASES:
        blob = subprocess.run(['dtc', '-q', '-I', 'dts', '-O', 'dtb', '-'],
                              input=('/dts-v1/;\n' + source).encode(),
                              capture_output=True, check=True).stdout
        kernel.cpu.mem_write(SCRATCH, blob)
        result = tuple(kernel.call('plat_fdt_console', SCRATCH, results=2))
        calls += 1
        if result != expected:
            raise AssertionError(f'{name}: got ({result[0]:#x}, {result[1]}), expected '
                                 f'({expected[0]:#x}, {expected[1]})')
    # A header whose strings block lies outside the blob is refused.
    bad = bytearray(blob)
    bad[12:16] = (0x7ff00000).to_bytes(4, 'big')
    kernel.cpu.mem_write(SCRATCH, bytes(bad))
    if tuple(kernel.call('plat_fdt_console', SCRATCH, results=2)) != (0, 0):
        raise AssertionError('a header with off_dt_strings past the blob was accepted')
    calls += 1
    kernel.cpu.mem_write(SCRATCH, b'\0' * 64)
    if tuple(kernel.call('plat_fdt_console', SCRATCH, results=2)) != (0, 0):
        raise AssertionError('a blob without the FDT magic was accepted')
    return calls + 1



# Registers of the types 4-7 console UARTs: (type, status offset, status bit,
# bit set when the transmitter has room, TX data offset, RX data-ready bit set
# means data (True) or empty (False), RX data offset).
UART_REGS = [
    (4, 0xb4, 4, False, 0x40, 0x98, 0, True, 0x00),    # i.MX: UTS TXFULL, USR2 RDR, URTX/URXD
    (5, 0x14, 23, True, 0x1c, 0x14, 21, True, 0x1c),   # LPUART: STAT TDRE/RDRF, DATA
    (6, 0x10, 2, True, 0x20, 0x10, 0, True, 0x24),     # Samsung/Apple: UTRSTAT, UTXH/URXH
    (7, 0x0c, 21, False, 0x00, 0x0c, 20, False, 0x04), # Meson: STATUS full/empty, WFIFO/RFIFO
]


def test_uart_types(kernel):
    """plat_putc_uart, plat_poll_key and uart_raw_putc on fake UARTs of types 4-7:
    the right registers, and the status bits honoured."""
    uart = SCRATCH + 0x2000
    cpu = kernel.cpu
    cpu.mem_write(kernel.address('plat_uart'), uart.to_bytes(8, 'little'))
    cpu.mem_write(kernel.address('platform_native'), (1).to_bytes(8, 'little'))
    cpu.mem_write(kernel.address('irq_active'), bytes(8))
    kernel.stop_at(['usb_poll_key'])        # "no UART byte" falls to the USB keyboard
    calls = 0

    def put(offset, value):
        cpu.mem_write(uart + offset, value.to_bytes(4, 'little'))

    def get(offset):
        return int.from_bytes(cpu.mem_read(uart + offset, 4), 'little')

    for kind, tx_status, tx_bit, tx_ready, tx_data, rx_status, rx_bit, rx_set, rx_data in UART_REGS:
        cpu.mem_write(kernel.address('plat_uart_type'), kind.to_bytes(8, 'little'))
        for putc, args in (('plat_putc_uart', ()), ('uart_raw_putc', (1,))):
            cpu.mem_write(uart, bytes(0x200))
            put(tx_status, (1 << tx_bit) if tx_ready else 0)
            result = kernel.call(putc, 0x141, *args, results=1)[0]
            calls += 1
            if get(tx_data) != 0x41 or (args and result != 0):
                raise AssertionError(f'type {kind} {putc}: data register {get(tx_data):#x}, '
                                     f'result {result}')
            if tx_status != tx_data and get(tx_status) != ((1 << tx_bit) if tx_ready else 0):
                raise AssertionError(f'type {kind} {putc} wrote the status register')
            if args:    # no room: refused, nothing written
                cpu.mem_write(uart, bytes(0x200))
                put(tx_status, 0 if tx_ready else (1 << tx_bit))
                result = kernel.call(putc, 0x42, *args, results=1)[0]
                calls += 1
                if result != 1 or get(tx_data) != 0:
                    raise AssertionError(f'type {kind} {putc} wrote with no room')
            # Other registers of the block stay untouched.
            if any(get(off) for off in range(0, 0x100, 4)
                   if off not in (tx_status, tx_data)):
                raise AssertionError(f'type {kind} {putc} wrote an unrelated register')
        # Receive: data ready, the byte (high bits ignored), then none.
        cpu.mem_write(uart, bytes(0x200))
        put(rx_status, (1 << rx_bit) if rx_set else 0)
        put(rx_data, 0xff00 | 0x61)
        if rx_status == rx_data:
            put(rx_data, (1 << rx_bit) | 0x61 if rx_set else 0xff00 | 0x61)
        got = kernel.call('plat_poll_key', results=1)[0]
        calls += 1
        if got != 0x61 or kernel.stopped_at:
            raise AssertionError(f'type {kind} plat_poll_key = {got:#x}, expected 0x61')
        put(rx_status, 0 if rx_set else (1 << rx_bit))
        put(rx_data, 0x61)
        kernel.call('plat_poll_key', results=1)
        calls += 1
        if kernel.stopped_at != 'usb_poll_key':
            raise AssertionError(f'type {kind} plat_poll_key read a byte with none waiting')
        # DEL becomes backspace.
        put(rx_status, (1 << rx_bit) if rx_set else 0)
        put(rx_data, 0x7f | ((1 << rx_bit) if rx_status == rx_data and rx_set else 0))
        if kernel.call('plat_poll_key', results=1)[0] != 8:
            raise AssertionError(f'type {kind} plat_poll_key did not map DEL to backspace')
        calls += 1
    return calls


# SPCR interface types and GAS fields -> (plat_uart, plat_uart_type); (0, 0) = refused.
SPCR_CASES = [
    # (name, interface, space id, bit width, access size, expected)
    ('PL011 (3)', 3, 0, 32, 3, (0x9000000, 0)),
    ('SBSA generic (0e)', 0x0e, 0, 32, 3, (0x9000000, 0)),
    ('SBSA 32-bit only (0d)', 0x0d, 0, 32, 3, (0x9000000, 0)),
    ('16550 dword (0)', 0x00, 0, 32, 3, (0x9000000, 1)),
    ('16550 byte stride 1 (0)', 0x00, 0, 8, 1, (0x9000000, 2)),
    ('16550 byte, width 32 still stride 1 (12h)', 0x12, 0, 32, 1, (0x9000000, 2)),
    ('16550 legacy access size 0', 0x00, 0, 8, 0, (0x9000000, 2)),
    ('16550 dword (12h)', 0x12, 0, 8, 3, (0x9000000, 1)),
    ('16550 word access refused', 0x12, 0, 16, 2, (0, 0)),
    ('16550 qword access refused', 0x00, 0, 64, 4, (0, 0)),
    ('16550 in I/O space refused', 0x00, 1, 8, 1, (0, 0)),
    ('unknown interface refused', 0x05, 0, 32, 3, (0, 0)),
]


def test_spcr(kernel):
    """plat_find_acpi on a minimal fake EFI system table, RSDP, XSDT and SPCR."""
    cpu = kernel.cpu
    base = SCRATCH
    system_table, config, rsdp, xsdt, spcr = (base + 0x100, base + 0x200, base + 0x300,
                                              base + 0x400, base + 0x500)
    guid = bytes(cpu.mem_read(kernel.address('acpi20_guid'), 16))
    cpu.mem_write(system_table + 104, (1).to_bytes(8, 'little'))
    cpu.mem_write(system_table + 112, config.to_bytes(8, 'little'))
    cpu.mem_write(config, guid + rsdp.to_bytes(8, 'little'))
    cpu.mem_write(rsdp, b'RSD PTR ')
    cpu.mem_write(rsdp + 15, bytes([2]))
    cpu.mem_write(rsdp + 24, xsdt.to_bytes(8, 'little'))
    cpu.mem_write(xsdt, b'XSDT')
    cpu.mem_write(xsdt + 4, (36 + 8).to_bytes(4, 'little'))
    cpu.mem_write(xsdt + 36, spcr.to_bytes(8, 'little'))
    cpu.mem_write(kernel.address('system_table'), system_table.to_bytes(8, 'little'))
    calls = 0
    for name, interface, space, width, access, expected in SPCR_CASES:
        cpu.mem_write(spcr, bytes(0x100))
        cpu.mem_write(spcr, b'SPCR')
        cpu.mem_write(spcr + 4, (80).to_bytes(4, 'little'))
        cpu.mem_write(spcr + 36, bytes([interface]))
        cpu.mem_write(spcr + 40, bytes([space, width, 0, access]))
        cpu.mem_write(spcr + 44, (0x9000000).to_bytes(8, 'little'))
        cpu.mem_write(kernel.address('plat_uart'), bytes(8))
        cpu.mem_write(kernel.address('plat_uart_type'), bytes(8))
        result = kernel.call('plat_find_acpi', results=1)[0]
        calls += 1
        got = (int.from_bytes(cpu.mem_read(kernel.address('plat_uart'), 8), 'little'),
               int.from_bytes(cpu.mem_read(kernel.address('plat_uart_type'), 8), 'little'))
        if result != 0 or got != expected:
            raise AssertionError(f'SPCR {name}: result {result}, got ({got[0]:#x}, {got[1]}), '
                                 f'expected ({expected[0]:#x}, {expected[1]})')
    return calls


def test_pe_loader(kernel):
    """pe_load with the file, allocator and copies stubbed (tools/fuzz_sys.py):
    a real program loads; regression images from fuzz-sys are rejected
    without touching memory outside their blocks."""
    import struct
    from fuzz_sys import LoaderHarness
    build = Path(kernel.build)
    harness = LoaderHarness(build, None, kernel)
    good = (build / 'NATIVE.EXE').read_bytes()
    pe = struct.unpack_from('<I', good, 60)[0]
    opt = pe + 24

    def patched(offset, fmt, value, data=good):
        data = bytearray(data)
        struct.pack_into(fmt, data, offset, value)
        return bytes(data)

    calls = 0
    for mode in (1, 3):
        problems = harness.load(good, mode, overlay=0x20000)
        calls += 1
        if problems:
            raise AssertionError(f'NATIVE.EXE mode {mode}: {problems}')
    padded = good + bytes(0x20000)
    bad = {
        # SizeOfHeaders above SizeOfImage overflowed the image block.
        'SizeOfHeaders > SizeOfImage': patched(opt + 60, '<I', 0x20000, padded),
        # The section table was read past the end of the file.
        'section table past EOF': patched(pe + 6, '<H', 0xffff),
        'optional header past EOF': patched(pe + 20, '<H', 0xfff0),
        'optional header too small': patched(pe + 20, '<H', 16),
        'e_lfanew at EOF': patched(60, '<I', len(good) - 26),
        'relocations outside image': patched(opt + 152, '<I', 0xfffffff0),
        'entry outside image': patched(opt + 16, '<I', 0x7fffffff),
    }
    for name, data in bad.items():
        for mode in (1, 3):
            problems = harness.load(data, mode, overlay=0x20000)
            calls += 1
            if problems:
                raise AssertionError(f'{name}, mode {mode}: {problems}')
    # Overlay mode zeroed SizeOfImage bytes at address SizeOfImage: the
    # write hook on kernel memory catches that in the good-image case above.
    return calls


def test_pcie_math(kernel):
    """BCM2711 PCIe address, window and size-code arithmetic (src/bcm2711_pcie.S)."""
    calls = 0
    for bus, dev, fn in itertools.product((0, 1, 255), (0, 1, 31), (0, 1, 7)):
        want = (bus << 20) | (dev << 15) | (fn << 12)
        if kernel.call('pcie_cfg_index', bus, dev, fn, results=1)[0] != want:
            raise AssertionError(f'pcie_cfg_index({bus},{dev},{fn})')
        calls += 1
    if kernel.call('pcie_cfg_index', 1, 0, 0, results=1)[0] != 0x100000:
        raise AssertionError('VL805 config index is not 100000h')
    for base, size in ((0x600000000, 0x4000000), (0x600000000, 0x100000),
                       (0x6fff00000, 0x100000), (0xc0000000, 0x40000000)):
        base_mb, last_mb = base >> 20, (base + size - 1) >> 20
        want = [((base_mb & 0xfff) << 4) | ((last_mb & 0xfff) << 20),
                base_mb >> 12, last_mb >> 12]
        if kernel.call('pcie_win_regs', base, size) != want:
            raise AssertionError(f'pcie_win_regs({base:#x},{size:#x})')
        calls += 1
    for shift in range(0, 48):
        want = shift - 15 if shift >= 15 else 0
        if kernel.call('pcie_size_code', 1 << shift, results=1)[0] != want:
            raise AssertionError(f'pcie_size_code(2^{shift})')
        calls += 1
    for bad in (0, 3, 0x40000001, 0xc0000000):
        if kernel.call('pcie_size_code', bad, results=1)[0] != 0:
            raise AssertionError(f'pcie_size_code({bad:#x}) accepted')
        calls += 1
    for bar, pci, cpu, size, want in ((0xf8000000, 0xf8000000, 0x600000000, 0x4000000, 0x600000000),
                                      (0xf8001000, 0xf8000000, 0x600000000, 0x4000000, 0x600001000),
                                      (0xf7ffffff, 0xf8000000, 0x600000000, 0x4000000, 0),
                                      (0xfc000000, 0xf8000000, 0x600000000, 0x4000000, 0)):
        if kernel.call('pcie_bar_cpu', bar, pci, cpu, size, results=1)[0] != want:
            raise AssertionError(f'pcie_bar_cpu({bar:#x})')
        calls += 1
    return calls


def test_sound(kernel):
    """E5h's queue and argument checks, a virtio-sound device that stops
    answering, and the Raspberry Pi PWM's registers (src/sound.S)."""
    cpu, calls = kernel.cpu, 0

    def service(*args, want=None, results=3):
        nonlocal calls
        calls += 1
        got = kernel.call('sound_services', *args, results=results)
        if want is not None and got[:len(want)] != list(want):
            raise AssertionError(f'E5h{args} = {got}, expected {want}')
        return got

    def word(address, value=None, size=4):
        if value is None:
            return int.from_bytes(cpu.mem_read(address, size), 'little')
        cpu.mem_write(address, value.to_bytes(size, 'little'))

    def variable(name, value=None):
        return word(kernel.address(name), value, 8)

    service(0, want=(0, 0, 64))
    for arguments in ((1, 440, 0), (1, 440, 4194305), (1, 1, 10), (1, 19, 10),
                      (1, 440, 1 << 32)):
        service(*arguments, want=(87, 1))
    service(4, want=(1, 1))
    # No device: one note is current, 64 wait, the next is refused.
    for hz in [0, 20, 20000, 32767] + [440] * 61:
        service(1, hz, 4194304, want=(0, 0))
    service(1, 440, 10, want=(170, 1))
    service(3, want=(65, 0, 1))
    service(2, want=(0, 0))
    service(3, want=(0, 0, 0))

    # A virtio-sound device that takes no buffers is given up after 3 s and
    # its remaining note goes on as a silent one.
    device = SCRATCH + 0x1000
    memory = SCRATCH + 0x10000
    cpu.mem_write(device, b'\xff' * 64)
    for name, value in (('snd_driver', 1), ('snd_mem', memory), ('snd_common', device),
                        ('snd_tx_notify', device + 0x100), ('snd_ctl_notify', device + 0x104),
                        ('snd_free', 0xff)):
        variable(name, value)
    service(1, 1000, 60000, want=(0, 0))
    if variable('snd_posted') != 8 or variable('snd_free') != 0:
        raise AssertionError('the slots were not all posted')
    pcm = [int.from_bytes(cpu.mem_read(memory + 0x1000 + 4 * n, 2), 'little', signed=True)
           for n in range(4096)]
    if max(pcm) != 6000 or min(pcm) != -6000 or abs(sum(pcm)) > 6000 * 24:
        raise AssertionError('1000 Hz was not rendered as a square wave')
    for tick in range(300):
        if variable('snd_driver') != 1:
            raise AssertionError(f'the device was given up after {tick} ticks')
        kernel.call('snd_tick', results=1)
        calls += 1
    if variable('snd_driver') != 0 or word(device + 20, size=1) != 0:
        raise AssertionError('a stuck device was not reset and given up')
    service(3, want=(1, 0, 1))
    service(2)

    # Pi 3B, 3B+, 3A+ and 4B have the jack; Zero 2 W, CM3, CM4, 400 and
    # old-style codes must leave the pins and the PWM alone.
    for peripherals in (0x3f000000, 0xfe000000):
        for page in (0x101000, 0x200000, 0x20c000):
            cpu.mem_map(peripherals + page, 0x1000)
    for model, revision, clock in ((3, 0xa02082, 9600000), (3, 0xa020d3, 9600000),
                                   (3, 0x9020e0, 9600000), (4, 0xc03111, 9000000),
                                   (3, 0x902120, 0), (3, 0xa020a0, 0), (4, 0xa03140, 0),
                                   (4, 0xc03130, 0), (3, 0x000010, 0)):
        base = 0x3f000000 if model == 3 else 0xfe000000
        pwm = base + (0x20c000 if model == 3 else 0x20c800)
        variable('snd_driver', 0)
        variable('snd_pwm', 0)
        word(base + 0x200010, 0x3fffffff)
        word(pwm, 0x1234)
        kernel.call('snd_pi_init', model, revision, results=1)
        calls += 1
        pins = word(base + 0x200010)
        if not clock:
            if (pins, word(pwm), variable('snd_driver')) != (0x3fffffff, 0x1234, 0):
                raise AssertionError(f'revision {revision:#x} was touched')
            continue
        divider = {9600000: 2, 9000000: 6}[clock]
        state = (pins, word(pwm), variable('snd_driver'), word(base + 0x1010a0),
                 word(base + 0x1010a4))
        if state != (0x3fffffe4, 0, 2, 0x5a000011, 0x5a000000 | divider << 12):
            raise AssertionError(f'revision {revision:#x}: {[hex(n) for n in state]}')
        for hz in (20, 440, 20000):
            service(1, hz, 1000)
            registers = [word(pwm + n) for n in (0, 0x10, 0x14, 0x20, 0x24)]
            period = clock // hz
            if registers != [0x8181, period, period // 8, period, period // 8]:
                raise AssertionError(f'PWM for {hz} Hz: {registers}')
            service(2)
            if word(pwm) != 0:
                raise AssertionError('the PWM was left on')
    return calls


def test_firmware_keys(kernel):
    """plat_poll_key in firmware mode: every EFI scan code against the bytes
    a VT220 (and the USB keyboard driver) sends."""
    cpu = kernel.cpu
    table, conin, code, keys = (SCRATCH + n * 0x100 for n in range(4))
    cpu.mem_write(kernel.address('platform_native'), bytes(8))
    cpu.mem_write(kernel.address('system_table'), table.to_bytes(8, 'little'))
    cpu.mem_write(table + 48, conin.to_bytes(8, 'little'))
    cpu.mem_write(conin + 8, code.to_bytes(8, 'little'))
    # ReadKeyStroke(this, x1 key): takes the u32 at `keys` once, then not ready.
    cpu.mem_write(code, b''.join(w.to_bytes(4, 'little') for w in (
        0xd2800002 | (keys & 0xffff) << 5,          # movz x2, #lo
        0xf2a00002 | (keys >> 16) << 5,             # movk x2, #hi, lsl #16
        0xb9400043,                                 # ldr w3, [x2]
        0x34000083,                                 # cbz w3, +16
        0xb900005f,                                 # str wzr, [x2]
        0xb9000023,                                 # str w3, [x1]
        0xd2800000, 0xd65f03c0,                     # mov x0, #0; ret
    )))
    # cbz lands on instruction 7 (ret): x0 is still `this`, nonzero.
    sequences = {0x01: b'\x1b[A', 0x02: b'\x1b[B', 0x03: b'\x1b[C', 0x04: b'\x1b[D',
                 0x05: b'\x1b[H', 0x06: b'\x1b[F', 0x07: b'\x1b[2~', 0x08: b'\x1b[3~',
                 0x09: b'\x1b[5~', 0x0a: b'\x1b[6~', 0x0b: b'\x1bOP', 0x0c: b'\x1bOQ',
                 0x0d: b'\x1bOR', 0x0e: b'\x1bOS', 0x0f: b'\x1b[15~', 0x10: b'\x1b[17~',
                 0x11: b'\x1b[18~', 0x12: b'\x1b[19~', 0x13: b'\x1b[20~', 0x14: b'\x1b[21~',
                 0x15: b'\x1b[23~', 0x16: b'\x1b[24~', 0x17: b'\x1b'}
    calls = 0
    cases = [(scan, 0, sequences.get(scan, b'')) for scan in range(1, 0x200)]
    cases += [(0, char, bytes([char])) for char in range(1, 0x7f)]
    for scan, char, want in cases:
        cpu.mem_write(keys, (scan | char << 16).to_bytes(4, 'little'))
        got = bytearray()
        while (key := kernel.call('plat_poll_key', results=1)[0]) and len(got) < 9:
            got.append(key)
            calls += 1
        if got != want:
            raise AssertionError(f'scan {scan:#x} char {char:#x}: {bytes(got)}, want {want}')
    return calls


TESTS = [test_wildcard_strings, test_dates, test_pack_efi_time, test_wildcard_bytes,
         test_dispatcher, test_fdt_console, test_pe_loader, test_unix_to_dos,
         test_efi_unix, test_rtc_pl031, test_pcie_math, test_uart_types,
         test_spcr, test_sound, test_firmware_keys]


def run_test(build, nm, test):
    """Run one test in a fresh emulator; return (name, calls, seconds, error)."""
    began = time.monotonic()
    try:
        calls = test(Kernel(build, nm))
    except (AssertionError, RuntimeError) as error:
        return test.__name__, 0, time.monotonic() - began, str(error)
    return test.__name__, calls, time.monotonic() - began, None


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--build', type=Path, default=Path('build'))
    parser.add_argument('--nm', default='aarch64-linux-gnu-nm')
    parser.add_argument('-k', dest='only', help='run tests whose name contains this text')
    parser.add_argument('-j', dest='jobs', type=int, default=os.cpu_count(),
                        help='tests to run in parallel (default: CPU count)')
    args = parser.parse_args()
    started = time.monotonic()
    tests = [test for test in TESTS if not args.only or args.only in test.__name__]
    if not tests:
        sys.exit(f'no unit test name contains {args.only!r}')
    with concurrent.futures.ProcessPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        results = list(pool.map(run_test, itertools.repeat(args.build),
                                itertools.repeat(args.nm), tests))
    failures = 0
    for name, calls, seconds, error in results:
        if error:
            failures += 1
            print(f'FAIL {name}: {error}')
        else:
            print(f'ok   {name}: {calls} calls, {seconds:.2f}s')
    if failures:
        sys.exit(f'{failures} unit test(s) failed')
    print(f'PASS: {len(results)} unit tests, {sum(r[1] for r in results)} routine calls, '
          f'{time.monotonic() - started:.2f}s')


if __name__ == '__main__':
    main()
