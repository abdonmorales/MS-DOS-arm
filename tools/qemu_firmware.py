#!/usr/bin/env python3
"""Fetch the AArch64 UEFI firmware that QEMU itself ships, pinned by SHA-256.

    qemu_firmware.py build/edk2-qemu-11.2.0.fd

Ubuntu 24.04's qemu-efi-aarch64 is EDK2 2024.02. QEMU 11.2 (Homebrew on a
Mac, for example) bundles edk2-stable202608, which behaves differently in
ExitBootServices, so `make new-firmware-test` boots ARM DOS on that one too.
It is a plain firmware image and runs on any QEMU. To move to a newer one,
change QEMU_VERSION and both checksums. Standard library only.
"""
import argparse
import bz2
import hashlib
import os
from pathlib import Path
import time
import urllib.request

QEMU_VERSION = '11.2.0'
EDK2_VERSION = 'edk2-stable202608'
ARCHIVE_SHA256 = '39f67ec7f4b02b821a513dea561b8c33218eb1cb6a081f4deb737809883934f2'
FIRMWARE_SHA256 = '67b319d14dc0d20333950b22df5732c8f1a5d39de22208783341be2f9052d3c0'
PATH = f'v{QEMU_VERSION}/pc-bios/edk2-aarch64-code.fd.bz2'
URLS = ['https://raw.githubusercontent.com/qemu/qemu/' + PATH,
        'https://gitlab.com/qemu-project/qemu/-/raw/' + PATH]
ATTEMPTS = 3


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def download():
    for attempt in range(ATTEMPTS):
        if attempt:
            time.sleep(5 * attempt)
        for url in URLS:
            try:
                with urllib.request.urlopen(url, timeout=45) as response:
                    archive = response.read(16 * 1024 * 1024)
            except OSError as error:
                print(f'{url}: {error}')
                continue
            if sha256(archive) == ARCHIVE_SHA256:
                return archive
            print(f'{url}: checksum mismatch')
    raise SystemExit('Could not download the QEMU firmware')


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    if args.output.exists() and sha256(args.output.read_bytes()) == FIRMWARE_SHA256:
        return
    firmware = bz2.decompress(download())
    if sha256(firmware) != FIRMWARE_SHA256:
        raise SystemExit('QEMU firmware checksum mismatch')
    args.output.parent.mkdir(parents=True, exist_ok=True)
    partial = args.output.with_name(args.output.name + '.part')
    partial.write_bytes(firmware)
    os.replace(partial, args.output)
    print(f'{args.output}: {EDK2_VERSION} from QEMU {QEMU_VERSION}')


if __name__ == '__main__':
    main()
