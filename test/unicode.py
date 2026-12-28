"""Writes src/unicode.bin: what NFC and graphemes need to know about characters.

    uv run test/unicode.py

Three lists, each after its length as u32. All integers are little endian.
1. (u24 character, u24 first, u24 second): canonical decompositions, by character. `second` is 0 if
   there is only one, and the highest bit of `character` says that it is never composed again.
2. (u24 from, u16 length, u8 class): combining classes that are not 0, by character.
3. (u24 from, u16 length): characters that belong to the one before them, by character.
"""
import pathlib
import struct
import sys
import unicodedata as u


def u24(x):
    return struct.pack("<I", x)[:3]


def ranges(pairs):
    out = []
    for c, k in pairs:
        if out and out[-1][0] + out[-1][1] == c and out[-1][2] == k:
            out[-1][1] += 1
        else:
            out.append([c, 1, k])
    return out


every = [c for c in range(sys.maxunicode + 1) if not 0xD800 <= c < 0xE000 and not 0xAC00 <= c < 0xD7A4]
parts = []
for c in every:
    d = u.decomposition(chr(c))
    if d and not d.startswith("<"):
        x = [int(p, 16) for p in d.split()]
        never = u.normalize("NFC", chr(c)) != chr(c)
        parts.append(u24(c | never << 23) + u24(x[0]) + u24(x[1] if len(x) > 1 else 0))
classes = ranges((c, u.combining(chr(c))) for c in every if u.combining(chr(c)))
extend = ranges((c, 0) for c in every if u.category(chr(c)) in ("Mn", "Me", "Mc") or 0x1F3FB <= c <= 0x1F3FF or c == 0x200C)
data = struct.pack("<I", len(parts)) + b"".join(parts)
data += struct.pack("<I", len(classes)) + b"".join(u24(a) + struct.pack("<HB", n, k) for a, n, k in classes)
data += struct.pack("<I", len(extend)) + b"".join(u24(a) + struct.pack("<H", n) for a, n, _ in extend)
(pathlib.Path(__file__).parent.parent / "src/unicode.bin").write_bytes(data)
print(len(parts), len(classes), len(extend), len(data), "bytes")
