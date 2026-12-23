#!/usr/bin/env python3
"""Procedural application icon: a stylised e-bike silhouette on a rounded tile.

    scripts/gen_icon.py OUT.png [--size 256] [--svg OUT.svg]

Pure Python (zlib only): signed-distance shapes with analytic anti-aliasing.
No fonts, no logos, no brand marks; deterministic output.
"""
from __future__ import annotations

import argparse
import math
import struct
import zlib
from pathlib import Path

BG_TOP = (28, 38, 54)
BG_BOTTOM = (14, 18, 28)
TYRE = (236, 240, 244)
FRAME = (255, 190, 40)
BOLT = (80, 220, 255)
GROUND = (70, 84, 104)

# Geometry in a 0..1 box, y down.
REAR = (0.28, 0.66)
FRONT = (0.74, 0.66)
WHEEL_R = 0.145
TYRE_W = 0.030
SEAT = (0.36, 0.40)
HEAD = (0.64, 0.36)
BB = (0.47, 0.62)
BAR = (0.60, 0.27)
TAIL = (0.22, 0.42)
FRAME_SEGMENTS = [
    (REAR, BB, 0.020), (BB, SEAT, 0.022), (SEAT, HEAD, 0.024), (BB, HEAD, 0.026),
    (HEAD, FRONT, 0.020), (HEAD, BAR, 0.016), (SEAT, TAIL, 0.022), (REAR, SEAT, 0.014),
    ((0.555, 0.262), (0.665, 0.262), 0.016),
]
BOLT_POLY = [(0.535, 0.405), (0.470, 0.515), (0.512, 0.515), (0.488, 0.600),
             (0.565, 0.480), (0.520, 0.480), (0.552, 0.405)]


def seg_dist(px: float, py: float, a: tuple[float, float], b: tuple[float, float]) -> float:
    ax, ay = a
    bx, by = b
    dx, dy = bx - ax, by - ay
    t = ((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy)
    t = max(0.0, min(1.0, t))
    return math.hypot(px - (ax + t * dx), py - (ay + t * dy))


def poly_dist(px: float, py: float, pts: list[tuple[float, float]]) -> float:
    """Signed distance to a simple polygon (negative inside)."""
    best = 1e9
    inside = False
    n = len(pts)
    for i in range(n):
        a, b = pts[i], pts[(i + 1) % n]
        best = min(best, seg_dist(px, py, a, b))
        if (a[1] > py) != (b[1] > py):
            x_at = a[0] + (py - a[1]) / (b[1] - a[1]) * (b[0] - a[0])
            if px < x_at:
                inside = not inside
    return -best if inside else best


def rounded_box(px: float, py: float, half: float, radius: float) -> float:
    qx = abs(px - 0.5) - (half - radius)
    qy = abs(py - 0.5) - (half - radius)
    return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - radius


def render(size: int) -> bytes:
    aa = 1.0 / size
    rows = bytearray()

    def cover(dist: float) -> float:
        return max(0.0, min(1.0, 0.5 - dist / aa))

    for y in range(size):
        rows.append(0)
        py = (y + 0.5) / size
        for x in range(size):
            px = (x + 0.5) / size
            alpha = cover(rounded_box(px, py, 0.47, 0.11))
            if alpha <= 0.0:
                rows.extend((0, 0, 0, 0))
                continue
            t = py
            col = [BG_TOP[i] + (BG_BOTTOM[i] - BG_TOP[i]) * t for i in range(3)]

            def over(colour: tuple[int, int, int], amount: float) -> None:
                if amount > 0.0:
                    for i in range(3):
                        col[i] += (colour[i] - col[i]) * amount

            over(GROUND, cover(abs(py - (REAR[1] + WHEEL_R + 0.012)) - 0.006) * (0.12 < px < 0.88))
            for centre in (REAR, FRONT):
                d = math.hypot(px - centre[0], py - centre[1])
                over(TYRE, cover(abs(d - (WHEEL_R - TYRE_W / 2)) - TYRE_W / 2))
                over(TYRE, cover(d - 0.026))
            for a, b, width in FRAME_SEGMENTS:
                over(FRAME, cover(seg_dist(px, py, a, b) - width / 2))
            over(BG_BOTTOM, cover(poly_dist(px, py, BOLT_POLY) - 0.012))
            over(BOLT, cover(poly_dist(px, py, BOLT_POLY)))
            rows.extend((int(col[0] + 0.5), int(col[1] + 0.5), int(col[2] + 0.5), int(alpha * 255 + 0.5)))
    return bytes(rows)


def write_png(path: Path, size: int, raw: bytes) -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(raw, 9))
    png += chunk(b"IEND", b"")
    path.write_bytes(png)


def write_svg(path: Path) -> None:
    def rgb(c: tuple[int, int, int]) -> str:
        return "#%02x%02x%02x" % c

    s = 256
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {s} {s}" width="{s}" height="{s}">',
           f'<defs><linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{rgb(BG_TOP)}"/>'
           f'<stop offset="1" stop-color="{rgb(BG_BOTTOM)}"/></linearGradient></defs>',
           f'<rect x="{0.03 * s:.1f}" y="{0.03 * s:.1f}" width="{0.94 * s:.1f}" height="{0.94 * s:.1f}" rx="{0.11 * s:.1f}" fill="url(#g)"/>']
    gy = (REAR[1] + WHEEL_R + 0.012) * s
    out.append(f'<line x1="{0.12 * s:.1f}" y1="{gy:.1f}" x2="{0.88 * s:.1f}" y2="{gy:.1f}" stroke="{rgb(GROUND)}" stroke-width="{0.012 * s:.1f}"/>')
    for cx, cy in (REAR, FRONT):
        out.append(f'<circle cx="{cx * s:.1f}" cy="{cy * s:.1f}" r="{(WHEEL_R - TYRE_W / 2) * s:.1f}" fill="none" stroke="{rgb(TYRE)}" stroke-width="{TYRE_W * s:.1f}"/>')
        out.append(f'<circle cx="{cx * s:.1f}" cy="{cy * s:.1f}" r="{0.026 * s:.1f}" fill="{rgb(TYRE)}"/>')
    for (ax, ay), (bx, by), width in FRAME_SEGMENTS:
        out.append(f'<line x1="{ax * s:.1f}" y1="{ay * s:.1f}" x2="{bx * s:.1f}" y2="{by * s:.1f}" stroke="{rgb(FRAME)}" stroke-width="{width * s:.1f}" stroke-linecap="round"/>')
    pts = " ".join(f"{x * s:.1f},{y * s:.1f}" for x, y in BOLT_POLY)
    out.append(f'<polygon points="{pts}" fill="{rgb(BOLT)}" stroke="{rgb(BG_BOTTOM)}" stroke-width="{0.024 * s:.1f}" paint-order="stroke"/>')
    out.append("</svg>")
    path.write_text("\n".join(out) + "\n", encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("png", type=Path)
    parser.add_argument("--size", type=int, default=256)
    parser.add_argument("--svg", type=Path)
    args = parser.parse_args()
    if not 16 <= args.size <= 1024:
        parser.error("--size must be 16..1024")
    args.png.parent.mkdir(parents=True, exist_ok=True)
    write_png(args.png, args.size, render(args.size))
    if args.svg:
        write_svg(args.svg)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
