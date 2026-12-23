#!/usr/bin/env python3
"""Stitch preview PNGs into one contact sheet: montage.py out.png in1.png in2.png ... [--cols N] [--label]"""
import sys
from pathlib import Path

from PIL import Image, ImageDraw

args = sys.argv[1:]
cols = 2
if "--cols" in args:
    i = args.index("--cols")
    cols = int(args[i + 1])
    del args[i:i + 2]
label = "--label" in args
args = [a for a in args if a != "--label"]
out, ins = args[0], args[1:]
ims = [Image.open(p).convert("RGB") for p in ins]
w = max(i.width for i in ims)
h = max(i.height for i in ims)
rows = (len(ims) + cols - 1) // cols
sheet = Image.new("RGB", (w * cols, h * rows), (30, 30, 30))
d = ImageDraw.Draw(sheet)
for k, im in enumerate(ims):
    x, y = (k % cols) * w, (k // cols) * h
    sheet.paste(im, (x, y))
    if label:
        d.text((x + 6, y + 4), Path(ins[k]).stem, fill=(255, 255, 0))
sheet.save(out)
