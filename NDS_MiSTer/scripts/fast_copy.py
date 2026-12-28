#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Prepare a verified launch copy of a padded 512 MiB cartridge for GuardianDS.

Run once on storage, never during play. No ROM database or header length
is trusted. The DS cartridge controller returns FF for every page past EOF.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path

MIB = 1 << 20
FULL = 512 * MIB
DIRECT = 384 * MIB
MIN_KEEP = 257 * MIB  # Same 512 MiB chip ID even if the rest is erased
FILL = b'\xff' * MIB


def inspect(file):
    """Scan all input bytes, preserving every non-erased block."""
    size = os.fstat(file.fileno()).st_size
    if size != FULL:
        raise ValueError("Expected a full 512 MiB file")
    digest = hashlib.sha256()
    used = MIN_KEEP
    for pos in range(0, size, MIB):
        buf = file.read(MIB)
        if len(buf) != MIB:
            raise ValueError("Incomplete read of source")
        digest.update(buf)
        if buf != FILL:
            used = max(used, pos + MIB)
    if file.read(1):
        raise ValueError("Source grew during read")
    if used > DIRECT:
        raise ValueError("Cartridge data extends beyond 384 MiB. Use the original .nds file.")
    return used, digest.hexdigest()


def verify(copy, count, original):
    """Recreate the full contents in the digest, using the exact FPGA fill value."""
    if copy.is_symlink() or not copy.is_file() or copy.stat().st_size != count:
        raise ValueError("Unexpected destination")
    digest = hashlib.sha256()
    with copy.open('rb') as f:
        for _ in range(count // MIB):
            data = f.read(MIB)
            if len(data) != MIB:
                raise ValueError("Short read of launch copy")
            digest.update(data)
        if f.read(1):
            raise ValueError("Wrong output length")
    prefix = digest.hexdigest()
    for _ in range((FULL - count) // MIB):
        digest.update(FILL)
    if digest.hexdigest() != original:
        raise ValueError("Reconstructed image does not match source")
    return prefix


def prepare(path, directory, expected=None):
    path, directory = Path(path), Path(directory)
    if path.suffix.lower() != '.nds' or not path.is_file():
        raise ValueError("Select an existing .nds cartridge")
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("Choose an existing separate directory")
    dest = directory / path.name
    if os.path.lexists(dest):
        raise FileExistsError(str(dest))
    tmp = directory / ('.guardian-' + os.urandom(8).hex() + '.partial')
    with path.open('rb') as source:
        used, original = inspect(source)
        if expected and original != expected:
            raise ValueError("Source fingerprint changed")
        source.seek(0)
        with tmp.open('xb') as out:
            stat = os.fstat(out.fileno())
            try:
                for _ in range(used // MIB):
                    data = source.read(MIB)
                    if len(data) != MIB or out.write(data) != MIB:
                        raise IOError("Incomplete copy")
                out.flush()
                os.fsync(out.fileno())
                prefix = verify(tmp, used, original)
                # Exclusive creation also works on FAT where hard links are unavailable.
                with dest.open('xb') as placeholder:
                    if not os.path.samestat(os.fstat(placeholder.fileno()), dest.lstat()):
                        raise FileExistsError(str(dest))
                    os.replace(tmp, dest)
            finally:
                if tmp.exists() and os.path.samestat(stat, tmp.lstat()):
                    tmp.unlink()
    return dict(source_bytes=FULL, copy_bytes=used, source_sha256=original,
                copy_sha256=prefix, fill_byte=255, verified=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('directory', type=Path, help='Separate output directory')
    args = parser.parse_args()
    try:
        result = prepare(args.source, args.directory)
    except (OSError, ValueError) as e:
        parser.error(str(e))
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
