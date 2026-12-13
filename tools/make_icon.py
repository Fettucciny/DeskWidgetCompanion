"""Draws the app icon (App/Assets.xcassets/AppIcon.appiconset/icon.png): three progress bars on dark blue.
Run with any Python that has numpy:  python tools/make_icon.py"""
import struct, sys, zlib
from pathlib import Path
import numpy as np

N, S = 1024, 4  # size, supersampling
n = N * S
y, x = np.mgrid[0:n, 0:n].astype(np.float32) / S
top, bottom = np.array([24, 32, 48]), np.array([10, 13, 20])
t = (y / N)[..., None]
img = top * (1 - t) + bottom * t

def bar(cy, frac, colour, h=92, x0=190, x1=834):
    r = h / 2
    def inside(xa, xb):
        cx = np.clip(x, xa + r, xb - r)
        return (x - cx) ** 2 + (y - cy) ** 2 <= r * r
    track = inside(x0, x1)
    fill = inside(x0, x0 + max(h, (x1 - x0) * frac))
    img[track] = img[track] * 0.55 + np.array([255, 255, 255]) * 0.45 * 0.35
    img[fill] = colour

bar(330, 0.82, np.array([92, 199, 245]))
bar(512, 0.55, np.array([92, 199, 245]))
bar(694, 1.0, np.array([107, 217, 133]))
small = img.reshape(N, S, N, S, 3).mean(axis=(1, 3))
px = np.clip(small.round(), 0, 255).astype(np.uint8)
raw = b"".join(b"\x00" + px[i].tobytes() for i in range(N))
def chunk(tag, data):
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", N, N, 8, 2, 0, 0, 0)) + \
      chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
out = Path(__file__).resolve().parent.parent / "App/Assets.xcassets/AppIcon.appiconset/icon.png"
out.write_bytes(png)
print(out, len(png))
