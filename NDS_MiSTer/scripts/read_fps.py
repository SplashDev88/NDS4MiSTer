# SPDX-License-Identifier: GPL-3.0-or-later
"""Decode the detailed GuardianDS counter strip from the MiSTer scaler."""

# Each octal digit describes three pixels on one row of a 3x5 glyph in
# rtl/guardian_overlay.sv. Column four is black and rows are repeated twice.
_DIGITS = (0o75557, 0o26227, 0o71747, 0o71717, 0o55711,
           0o74717, 0o74757, 0o71111, 0o75757, 0o75717)
_LABELS = {
    8: (0o57755, 0o75755, 0o72227, 0o57775),             # MAIN
    40: (0o72222, 0o75557, 0o55557, 0o74447, 0o55755),    # TOUCH
    76: (0o71717, 0o65556),                               # 3D
}


def _pattern(glyphs):
    return bytes(255 if bit >= 0 and glyph & (1 << bit) else 0
                 for row in range(12, -1, -3)
                 for glyph in glyphs
                 for bit in (row + 2, row + 1, row, -1))


_FIELDS = {_pattern((_DIGITS[n // 10] if n >= 10 else 0, _DIGITS[n % 10])): n
           for n in range(100)}
_FIELDS[_pattern((0o00700, 0o00700))] = None
_HEADINGS = [(x, len(glyphs) * 4, _pattern(glyphs)) for x, glyphs in _LABELS.items()]


def decode(buf, stride):
    """Return (main changes, touch changes, 3D swaps) per 60 DS frames.

    Pass the first 12 unscaled RGB888 rows and byte stride. A '--' field
    (startup or three idle windows) returns None. Zero remains numeric.
    A missing, simple, damaged or incomplete strip raises ValueError.
    """
    if stride < 288 or len(buf) < stride * 11 + 288:
        raise ValueError("Need 12 rows with at least 96 RGB pixels")
    rows = []
    for start in range(0, stride * 12, stride * 2):
        row = bytes(buf[start:start + 288])
        if (row != buf[start + stride:start + stride + 288] or
                row[0::3] != row[1::3] or row[0::3] != row[2::3]):
            raise ValueError("Invalid RGB or mismatched HUD rows")
        rows.append(row[0::3])
    if any(rows.pop()) or any(any(r[:8] + r[24:28] + r[36:40] + r[60:64] +
                                 r[72:76] + r[84:88]) for r in rows):
        raise ValueError("Invalid HUD spacing")

    def field(x, width):
        return b''.join(r[x:x + width] for r in rows)

    if any(field(x, width) != expected for x, width, expected in _HEADINGS):
        raise ValueError("Missing detailed HUD labels")
    try:
        values = tuple(_FIELDS[field(x, 8)] for x in (28, 64, 88))
    except KeyError:
        raise ValueError("Unknown HUD digits") from None
    if any(n is not None and n > 60 for n in values[:2]):
        raise ValueError("Invalid screen activity count")
    return values


def decode_audio(buf, stride):
    """Read all eight BCD measurements from a native RGB Audio strip."""
    if stride < 384 or len(buf) < 12*stride:
        raise ValueError("Short audio strip")
    labels = (0o75571, 0o55557, 0o75557, 0o74447,
              0o75744, 0o25755, 0o44447, 0o55575)
    rows = []
    for start in range(0, stride*12, stride*2):
        data = bytes(buf[start:start+384])
        if (data != buf[start+stride:start+stride+384] or
                data[::3] != data[1::3] or data[::3] != data[2::3]):
            raise ValueError("Inconsistent audio strip")
        rows.append(data[0::3])
    if any(rows.pop()):
        raise ValueError("Invalid final audio row")
    glyphs = {_pattern((g,)): i for i, g in enumerate(_DIGITS)}
    def field(x):
        return b''.join(r[x:x+4] for r in rows)
    result = {}
    for x, key, glyph in zip(range(0,128,16), 'QUOCPALW', labels):
        if field(x) != _pattern((glyph,)) or any(field(x+12)):
            raise ValueError(f"Expected {key} field in the audio strip")
        try:
            result[key] = glyphs[field(x+4)] * 10 + glyphs[field(x+8)]
        except KeyError as exc:
            raise ValueError("Invalid diagnostic digits") from exc
    return result
