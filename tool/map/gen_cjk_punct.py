#!/usr/bin/env python3
"""補上手機字型不會處理的中日文標點（々、「」、（）等）的地圖字型檔。

中日韓文字由 MapLibre 用手機字型畫；但標點 U+3000–303F 與全形 U+FF00–FFEF 要從樣式的字型檔讀。
需要 pillow、numpy、scipy 和 Noto Sans CJK（SIL OFL 1.1）。
"""
import os
import sys

import numpy as np
from PIL import Image, ImageDraw, ImageFont
from scipy.ndimage import distance_transform_edt as edt

FONT = sys.argv[1] if len(sys.argv) > 1 else "/usr/share/fonts/opentype/noto/NotoSansCJK-Medium.ttc"
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "assets", "map", "fonts", "opview")
SIZE, BUF, RADIUS, CUT, UP = 24, 3, 8, .25, 8
ASC = 25  # 和 Noto Sans 字型檔相同的基準（top = 字頂高度 − 25）


def vi(n):
    o = b""
    while True:
        b, n = n & 127, n >> 7
        o += bytes([b | (128 if n else 0)])
        if not n:
            return o


def num(f, n):
    return vi(f << 3) + vi(n)


def blob(f, b):
    return vi(f << 3 | 2) + vi(len(b)) + b


def zz(n):
    return n * 2 if n >= 0 else -n * 2 - 1


font = ImageFont.truetype(FONT, SIZE * UP, index=3)


def glyph(cp):
    ch = chr(cp)
    adv = round(font.getlength(ch) / UP)
    x0, y0, x1, y1 = font.getbbox(ch, anchor="ls")
    if x1 <= x0 or y1 <= y0:
        return num(1, cp) + num(3, 0) + num(4, 0) + num(5, 0) + num(6, zz(-ASC)) + num(7, adv)
    l, t = int(np.floor(x0 / UP)), int(np.floor(y0 / UP))
    w, h = int(np.ceil(x1 / UP)) - l, int(np.ceil(y1 / UP)) - t
    im = Image.new("L", ((w + 2 * BUF) * UP, (h + 2 * BUF) * UP))
    ImageDraw.Draw(im).text(((BUF - l) * UP, (BUF - t) * UP), ch, font=font, fill=255, anchor="ls")
    a = np.asarray(im) > 127
    d = (edt(~a) - edt(a)) / UP  # 外正內負（像素）
    d = d.reshape(h + 2 * BUF, UP, w + 2 * BUF, UP).mean(axis=(1, 3))
    v = np.clip(255 - 255 * (d / RADIUS + CUT), 0, 255).astype(np.uint8)
    return (num(1, cp) + blob(2, v.tobytes()) + num(3, w) + num(4, h) + num(5, zz(l)) + num(6, zz(-t - ASC)) + num(7, adv))


for start, cps in ((0x3000, range(0x3000, 0x3040)), (0xFF00, [*range(0xFF01, 0xFF5F), *range(0xFFE0, 0xFFE7)])):
    name = f"{start}-{start + 255}"
    st = blob(1, b"opview") + blob(2, name.encode())
    for cp in cps:
        if font.getmask(chr(cp)).getbbox() is not None or cp == 0x3000:
            st += blob(3, glyph(cp))
    with open(os.path.join(OUT, name + ".pbf"), "wb") as f:
        f.write(blob(1, st))
    print(name, len(st))
