"""Validate a GuardianDS MiSTer slot without modifying it or loading a game."""
from pathlib import Path
from struct import iter_unpack, unpack_from
import argparse


def validate(blob, game=None):
    if len(blob) < 8 + 0xd000 or len(blob) > 8 + 0x400000:
        raise ValueError("File is outside the supported size range")
    counter, words, magic, version, used, expected, code, memory = unpack_from('<II4sIII4sI', blob)
    if words * 4 + 8 != len(blob) or words % 512:
        raise ValueError("Truncated or unaligned MiSTer slot")
    if magic != b'NDSS' or version not in (1, 2, 3):
        raise ValueError("Unknown state format")
    if game and code != game:
        raise ValueError("Game ID mismatch")
    if memory != 0x400000:
        raise ValueError("Main RAM size mismatch")
    if used <= 0xc800 or used % 32 or (used + 2047) // 2048 != words // 512:
        raise ValueError("Invalid NDSS payload size")
    crc = 0
    for word, in iter_unpack('<I', memoryview(blob)[8+0x800:8+used]):
        crc = ((crc << 1) & 0xffffffff) ^ (crc >> 31) ^ word
    if crc != expected:
        raise ValueError("NDSS checksum mismatch")
    return code, version, used


if __name__ == '__main__':
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("slot", type=Path)
    args.add_argument("--game", type=Path, help="Optional matching local cartridge")
    opt = args.parse_args()
    game = None
    if opt.game:
        with opt.game.open('rb') as rom:
            rom.seek(12)
            game = rom.read(4)
        if len(game) != 4:
            args.error("Incomplete cartridge header")
    try:
        with opt.slot.open('rb') as slot:
            code, version, used = validate(slot.read(0x400009), game)
    except ValueError as exc:
        args.error(str(exc))
    print(f"Valid GuardianDS state for {code!r}, version {version}, {used:,} bytes used")
