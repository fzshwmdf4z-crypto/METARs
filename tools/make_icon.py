#!/usr/bin/env python3
"""AeroPulse app icon: the app's own map symbol for W57 (Round Lake, NY) — non-towered (magenta),
runways 140° and 129° true (drawn rounded to 10°, as on the map) — on a dark sky background."""
import math, sys
from PIL import Image, ImageDraw, ImageFilter

S = 4096                       # supersample, downscaled to 1024
unit = S * 0.80 / 27           # symbol is drawn in a 27-point box in the app
cx = cy = S / 2
MAGENTA = (237, 26, 217)
HDGS = [140, 130]              # W57 runways rounded to 10° like AeroSymbol.airport

def rot(pts, ang, ox, oy):
    c, s = math.cos(ang), math.sin(ang)
    return [(ox + x * c - y * s, oy + x * s + y * c) for x, y in pts]

# Background: deep navy → near-black radial gradient
bg = Image.new("RGB", (S, S))
px = bg.load()
for y in range(0, S, 4):
    for x in range(0, S, 4):
        d = math.hypot(x - cx, y - cy * 0.85) / (S * 0.75)
        t = min(1, d)
        col = (int(18 + (6 - 18) * t), int(32 + (10 - 32) * t), int(64 + (22 - 64) * t))
        for yy in range(y, min(y + 4, S)):
            for xx in range(x, min(x + 4, S)):
                px[xx, yy] = col

def symbol_layer(color, grow=0.0):
    im = Image.new("L", (S, S), 0)
    d = ImageDraw.Draw(im)
    r = (8.6 + grow) * unit
    d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=255)
    h = (3.0 + grow) * unit
    for k in range(4):
        ang = k * math.pi / 2 + math.pi / 4
        ox, oy = cx + 8.7 * unit * math.cos(ang), cy + 8.7 * unit * math.sin(ang)
        d.polygon(rot([(-h, -h), (h, -h), (h, h), (-h, h)], ang, ox, oy), fill=255)
    return im

# Soft shadow, then the magenta badge
shadow = symbol_layer(255, grow=0.6).filter(ImageFilter.GaussianBlur(S * 0.012))
bg.paste((0, 0, 0), mask=shadow.point(lambda v: int(v * 0.8)))
bg.paste(MAGENTA, mask=symbol_layer(255))

# White runway bars (13 x 3 points, rounded ends), true headings, north up
d = ImageDraw.Draw(bg)
for hdg in HDGS:
    a = math.radians(hdg)
    w, L = 3.0 * unit / 2, 6.5 * unit
    d.polygon(rot([(-w, -L), (w, -L), (w, L), (-w, L)], a, cx, cy), fill=(255, 255, 255))
    for sgn in (-1, 1):
        ex, ey = cx + sgn * L * math.sin(a), cy - sgn * L * math.cos(a)
        d.ellipse([ex - w, ey - w, ex + w, ey + w], fill=(255, 255, 255))

out = sys.argv[1] if len(sys.argv) > 1 else "Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
bg.resize((1024, 1024), Image.LANCZOS).save(out)
print("wrote", out)
