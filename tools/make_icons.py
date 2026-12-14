#!/usr/bin/env python3
"""Generate LilinMac app-icon PNGs + contact sheet (v0.4.9).

Design follows the Chrome extension icon (extension-v7/public/icon.svg):
beamed sixteenth notes (U+266C motif), original geometry, thick stems,
note heads touching the right edge of their stem, rounded-square
background. Extension knocks the glyph out transparent; for the Mac
app icon the glyph foreground is fixed white on the extension purple
#8a7cf5 (a single .icns cannot switch with light/dark appearance
without an asset catalog / actool, and white-on-purple reads in both).
The menu-bar icon is drawn in code as a template image instead
(main.swift), so macOS tints it black in light mode / white in dark.

Geometry is on a 16x16 grid, identical to icon.svg.
Usage: python3 tools/make_icons.py
Writes Resources/AppIcon.iconset/*.png and, if the screenshots dir
exists next to the repo, a contact sheet there.
"""
import math
import os
from PIL import Image, ImageDraw

PURPLE = (0x8A, 0x7C, 0xF5, 255)
WHITE = (255, 255, 255, 255)
BLACK = (0, 0, 0, 255)

STEMS = [(5.98, 3.55, 1.12, 8.5), (12.48, 2.55, 1.12, 8.5)]
BEAMS = [
    [(5.98, 3.55), (13.60, 2.55), (13.60, 4.05), (5.98, 5.05)],
    [(5.98, 6.10), (13.60, 5.10), (13.60, 6.60), (5.98, 7.60)],
]
HEADS = [(5.185, 12.05, 1.95, 1.42), (11.685, 11.05, 1.95, 1.42)]
HEAD_ROT_DEG = -16.0  # SVG rotate(-16), y-down coordinates


def draw_glyph(draw, scale, color, offset=(0.0, 0.0)):
    ox, oy = offset
    def pt(x, y):
        return ((x + ox) * scale, (y + oy) * scale)
    for (x, y, w, h) in STEMS:
        draw.rectangle([pt(x, y), pt(x + w, y + h)], fill=color)
    for beam in BEAMS:
        draw.polygon([pt(x, y) for (x, y) in beam], fill=color)
    theta = math.radians(HEAD_ROT_DEG)
    cos_t, sin_t = math.cos(theta), math.sin(theta)
    for (cx, cy, rx, ry) in HEADS:
        points = []
        for i in range(72):
            t = 2.0 * math.pi * i / 72.0
            ex, ey = rx * math.cos(t), ry * math.sin(t)
            px = cx + ex * cos_t - ey * sin_t
            py = cy + ex * sin_t + ey * cos_t
            points.append(pt(px, py))
        draw.polygon(points, fill=color)


def app_icon(size, bg=PURPLE, fg=WHITE):
    ss = 4  # supersample
    img = Image.new("RGBA", (size * ss, size * ss), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    s = size * ss / 16.0
    draw.rounded_rectangle(
        [0.6 * s, 0.6 * s, 15.4 * s, 15.4 * s],
        radius=3.4 * s, fill=bg)
    draw_glyph(draw, s, fg)
    return img.resize((size, size), Image.LANCZOS)


def menubar_glyph(size, color):
    """Glyph only, transparent background (template-image look)."""
    ss = 4
    img = Image.new("RGBA", (size * ss, size * ss), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)
    s = size * ss / 16.0
    draw_glyph(draw, s, color)
    return img.resize((size, size), Image.LANCZOS)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    iconset = os.path.join(here, "..", "Resources", "AppIcon.iconset")
    os.makedirs(iconset, exist_ok=True)
    sizes = [(16, "icon_16x16.png"), (32, "icon_16x16@2x.png"),
             (32, "icon_32x32.png"), (64, "icon_32x32@2x.png"),
             (128, "icon_128x128.png"), (256, "icon_128x128@2x.png"),
             (256, "icon_256x256.png"), (512, "icon_256x256@2x.png"),
             (512, "icon_512x512.png"), (1024, "icon_512x512@2x.png")]
    for size, name in sizes:
        app_icon(size).save(os.path.join(iconset, name))
        print("wrote", name)
    contact_sheet(here)


def contact_sheet(here):
    out_dir = os.path.join(here, "..", "..", "macos-icon-screenshots")
    os.makedirs(out_dir, exist_ok=True)
    cell, pad, label_h = 176, 16, 28
    cols, rows = 4, 3
    sheet = Image.new("RGB", (cols * cell + pad, rows * (cell + label_h) + pad),
                      (240, 240, 240))
    draw = ImageDraw.Draw(sheet)
    items = []
    for size in (16, 32, 64, 128):
        items.append((app_icon(size), f"app {size}px", (240, 240, 240)))
    for size in (16, 22, 32, 64):
        items.append((menubar_glyph(size, BLACK),
                      f"menubar light {size}px", (236, 236, 236)))
    for size in (16, 22, 32, 64):
        items.append((menubar_glyph(size, WHITE),
                      f"menubar dark {size}px", (48, 48, 52)))
    for idx, (img, label, bg) in enumerate(items):
        col, row = idx % cols, idx // cols
        x = pad + col * cell
        y = pad + row * (cell + label_h)
        draw.rectangle([x, y, x + cell - pad, y + cell - pad], fill=bg)
        # Show small icons enlarged (nearest) so geometry is judgeable,
        # plus the true size in the corner.
        big = img.resize((128, 128), Image.NEAREST) if img.width <= 32 \
            else img.resize((128, 128), Image.LANCZOS)
        sheet.paste(big, (x + 16, y + 8), big)
        sheet.paste(img, (x + cell - pad - img.width - 4,
                          y + cell - pad - img.height - 4), img)
        draw.text((x + 4, y + cell - pad + 6), label, fill=(30, 30, 30))
    path = os.path.join(out_dir, "icon_contact_sheet.png")
    sheet.save(path)
    print("wrote", path)


if __name__ == "__main__":
    main()
