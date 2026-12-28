"""Expand NDS4MiSTer's generated SPI RAM into GuardianDS direct-boot flash."""

import hashlib
from pathlib import Path
import re

MIF = Path(__file__).resolve().parents[1] / "vendor/NDS4MiSTer/nds_nitro_firmware.mif"
MIF_SHA256 = "559c19d2c4dc87357aa39c9c81a54668e5d190915f4262a338fe0cc982aa6221"


def expand_mif() -> bytes:
    """Reproduce the 128 KiB addressed by nds_nitro_firmware.vhd at reset."""
    source = MIF.read_bytes()
    if hashlib.sha256(source).hexdigest() != MIF_SHA256:
        raise ValueError("Expected the generated NDS4MiSTer v1.1.5 firmware MIF")
    words = re.findall(rb"^([0-9A-F]{3}) : ([0-9A-F]{8});$", source, re.M)
    if [int(addr, 16) for addr, _ in words] != list(range(512)):
        raise ValueError("Expected 512 consecutive 32-bit words")
    packed = b"".join(int(value, 16).to_bytes(4, "little") for _, value in words)
    # The VHDL maps 128 header words at zero and 384 words at the end of
    # flash. Unmapped reads return FF, including address 02FF.
    flash = bytearray(b"\xff" * 0x20000)
    flash[:0x200] = packed[:0x200]
    flash[0x1FA00:] = packed[0x200:]
    return bytes(flash)


def page_checksum(data: bytes) -> bytes:
    """CRC16 over bytes 0..253 of each network page, initial value zero."""
    crc = 0
    for octet in data:
        crc ^= octet
        for _ in range(8):
            crc = (crc >> 1) ^ (0xA001 if crc & 1 else 0)
    return crc.to_bytes(2, "little")


def build_firmware() -> bytes:
    """Prepare the open settings image for the GuardianSoul SPI controller."""
    flash = bytearray(expand_mif())
    # GuardianDS only accepts runtime writes to the last two user pages.
    # Initialize the adjacent Wi-Fi pages for offline play before boot.
    # The same made-up identifier is used on every build and every game.
    for base in (0x1FA00, 0x1FB00):
        flash[base + 0xF0:base + 0xF6] = bytes.fromhex("11 22 33 44 55 01")
        flash[base + 0xFE:base + 0x100] = page_checksum(flash[base:base + 0xFE])
    # An empty fourth page has a valid CRC of 0000.
    flash[0x1FD00:0x1FE00] = bytes(256)
    return bytes(flash)
