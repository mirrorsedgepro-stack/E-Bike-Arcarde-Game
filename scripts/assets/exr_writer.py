"""Minimal OpenEXR writer: one 32-bit float channel named "R", ZIP scan-line blocks (numpy + zlib only).

GDAL's EXR driver names a single band "Band1"; Godot's loader (tinyexr) requires a channel called R, so
height tiles are written here instead. Terrain3D and Image.load_from_file() read the result as FORMAT_RF.
"""
from __future__ import annotations

import struct
import zlib
from pathlib import Path

import numpy as np

_LINES_PER_BLOCK = 16          # ZIP_COMPRESSION


def _attr(name: str, kind: str, data: bytes) -> bytes:
    return name.encode() + b"\0" + kind.encode() + b"\0" + struct.pack("<i", len(data)) + data


def _zip_block(raw: bytes) -> bytes:
    a = np.frombuffer(raw, dtype=np.uint8)
    half = (len(a) + 1) // 2
    t = np.empty_like(a)
    t[:half] = a[0::2]                       # byte reorder, then delta predictor (OpenEXR "zip" pre-filter)
    t[half:] = a[1::2]
    d = t.astype(np.int16)
    d[1:] = (d[1:] - d[:-1] + 128) & 0xFF
    packed = zlib.compress(d.astype(np.uint8).tobytes(), 6)
    return packed if len(packed) < len(raw) else raw


def write_exr(path: Path, a: np.ndarray, channel: str = "R") -> int:
    """Write a 2-D array as a single-channel float EXR. Row 0 is the top scan line. -> bytes written."""
    a = np.ascontiguousarray(a, dtype="<f4")
    if a.ndim != 2:
        raise ValueError("write_exr expects a 2-D array")
    h, w = a.shape
    box = struct.pack("<4i", 0, 0, w - 1, h - 1)
    chlist = channel.encode() + b"\0" + struct.pack("<iBBBBii", 2, 0, 0, 0, 0, 1, 1) + b"\0"   # 2 = FLOAT
    header = b"".join([
        struct.pack("<II", 20000630, 2),
        _attr("channels", "chlist", chlist),
        _attr("compression", "compression", bytes([3])),
        _attr("dataWindow", "box2i", box),
        _attr("displayWindow", "box2i", box),
        _attr("lineOrder", "lineOrder", bytes([0])),
        _attr("pixelAspectRatio", "float", struct.pack("<f", 1.0)),
        _attr("screenWindowCenter", "v2f", struct.pack("<2f", 0.0, 0.0)),
        _attr("screenWindowWidth", "float", struct.pack("<f", 1.0)),
        b"\0",
    ])
    blocks = []
    for y in range(0, h, _LINES_PER_BLOCK):
        data = _zip_block(a[y:y + _LINES_PER_BLOCK].tobytes())
        blocks.append(struct.pack("<ii", y, len(data)) + data)
    offset = len(header) + 8 * len(blocks)
    table = []
    for b in blocks:
        table.append(offset)
        offset += len(b)
    out = header + struct.pack(f"<{len(table)}Q", *table) + b"".join(blocks)
    Path(path).write_bytes(out)
    return len(out)
