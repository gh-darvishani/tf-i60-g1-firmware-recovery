#!/usr/bin/env python3
"""Read-only verification of the exact device-specific public profile."""
import argparse
import hashlib
import pathlib
import struct
import sys

SOURCES = {
    'mtd9': (4194304, 'c6d4f3a26666db2b422d0fa87060730a32a35fecdfda1c281bb4126ca3d1ab0f'),
    'mtd11': (31457280, '22a16bf94b75681e0091154e142c09925cb0aac1465aa4fb216da4cd39998831'),
    'mtd13': (5242880, '807fc4eb0f3b8111654baf9cec5a76167d6654b8972dad94e3e674ee74cb52b5'),
}
LOGICAL_HASH = '31f8e580423c21d1b7ffcb683197787f5510e03fa7fac9e31001069fda01cf14'

def sha(data):
    return hashlib.sha256(data).hexdigest()

def check(directory):
    raw = None
    for name, (size, expected) in SOURCES.items():
        path = directory / name
        if path.stat().st_size != size:
            raise ValueError(f'{name}: wrong size')
        data = path.read_bytes()
        if len(data) != size or sha(data) != expected:
            raise ValueError(f'{name}: SHA256 mismatch')
        print(f'{name}: verified ({size} bytes)')
        if name == 'mtd11':
            raw = data
    leb = 126976
    logical = bytearray(b'\xff') * (216 * leb)
    seen = set()
    for offset in range(0, len(raw), 131072):
        if raw[offset + 2048:offset + 2052] != b'UBI!':
            continue
        vol, lnum = struct.unpack_from('>II', raw, offset + 2056)
        if vol != 0:
            continue
        if lnum >= 216 or lnum in seen:
            raise ValueError('Invalid UBI block mapping')
        seen.add(lnum)
        logical[lnum * leb:(lnum + 1) * leb] = raw[offset + 4096:offset + 4096 + leb]
    if len(seen) != 189 or sha(logical) != LOGICAL_HASH:
        raise ValueError('Logical UBI image mismatch')
    print(f'Logical UBI image: verified ({len(logical)} bytes, {len(seen)} mapped blocks)')
    print('Local files match the reference profile. This does not verify a connected modem.')

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=pathlib.Path, help='Local directory containing mtd9, mtd11, mtd13')
    args = parser.parse_args()
    try:
        check(args.directory)
    except (OSError, ValueError, struct.error) as error:
        print(f'STOP: {error}', file=sys.stderr)
        sys.exit(1)
