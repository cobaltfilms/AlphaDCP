#!/usr/bin/env python3
"""Render AlphaDCP's app icon.

Same family as AlphaSub's — dark rounded square, white "A" — so the two read as
one suite in the Dock. The accent differs, and that is the whole job: at 32 pt
in a Dock the letterforms are unreadable and only the colour and silhouette
survive, so AlphaSub's amber and AlphaDCP's cyan are what actually tell them
apart. Anything subtler would produce two icons a user cannot distinguish
without hovering.

Run:  python3 scripts/make-alphadcp-icon.py
Writes Resources/AlphaDCP.icns (and a 1024 PNG beside it for the website).
"""

import os
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw, ImageFont

SIZE = 1024
BACKGROUND = (34, 37, 43, 255)      # matches AlphaSub's plate
HAIRLINE = (58, 62, 70, 255)        # the inner stroke AlphaSub has
WHITE = (255, 255, 255, 255)
ACCENT = (86, 199, 214, 255)        # cyan — AlphaSub is amber (245,190,80)

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_ICNS = os.path.join(REPO, "Resources", "AlphaDCP.icns")
OUT_PNG = os.path.join(REPO, "Resources", "AlphaDCP-1024.png")

# The system serif AlphaSub's mark uses. Fall back rather than fail: an icon
# built with a substitute font is far better than no icon.
FONT_CANDIDATES = [
    "/System/Library/Fonts/Supplemental/Times New Roman Bold.ttf",
    "/System/Library/Fonts/Supplemental/Georgia Bold.ttf",
    "/Library/Fonts/Arial Bold.ttf",
    "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
]


def load_font(size):
    for path in FONT_CANDIDATES:
        if os.path.exists(path):
            return ImageFont.truetype(path, size)
    print("warning: no candidate font found, using PIL's default", file=sys.stderr)
    return ImageFont.load_default()


def rounded_plate():
    image = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)
    radius = int(SIZE * 0.225)          # macOS Big Sur-ish squircle approximation
    inset = int(SIZE * 0.02)
    draw.rounded_rectangle([inset, inset, SIZE - inset, SIZE - inset],
                           radius=radius, fill=BACKGROUND)
    # The inner hairline, inset like AlphaSub's.
    pad = int(SIZE * 0.055)
    draw.rounded_rectangle([pad, pad, SIZE - pad, SIZE - pad],
                           radius=radius - int(SIZE * 0.03),
                           outline=HAIRLINE, width=max(2, int(SIZE * 0.004)))
    return image


def draw_mark(image):
    draw = ImageDraw.Draw(image)

    # The wordmark is laid out as one unit and then centred, rather than each
    # part being positioned by eye. Sharing a baseline is what makes "A" and
    # "DCP" read as one word instead of two overlapping marks.
    a_font = load_font(int(SIZE * 0.52))
    d_font = load_font(int(SIZE * 0.20))

    a_box = draw.textbbox((0, 0), "A", font=a_font)
    d_box = draw.textbbox((0, 0), "DCP", font=d_font)
    a_w = a_box[2] - a_box[0]
    d_w = d_box[2] - d_box[0]

    kern = int(SIZE * 0.015)
    total_w = a_w + kern + d_w
    left = (SIZE - total_w) // 2
    baseline = int(SIZE * 0.62)

    # textbbox's y1 is the descent below the origin; subtracting the box top
    # puts the glyph's baseline exactly on `baseline` for both sizes.
    draw.text((left - a_box[0], baseline - a_box[3]), "A", font=a_font, fill=WHITE)
    draw.text((left + a_w + kern - d_box[0], baseline - d_box[3]),
              "DCP", font=d_font, fill=ACCENT)

    # A projector-beam rule under the whole wordmark: a light path at large
    # sizes, and the accent that survives when the letters stop being legible
    # in the Dock.
    bar_y = baseline + int(SIZE * 0.055)
    bar_h = int(SIZE * 0.030)
    draw.rounded_rectangle([left, bar_y, left + total_w, bar_y + bar_h],
                           radius=bar_h // 2, fill=ACCENT)
    return image


def main():
    icon = draw_mark(rounded_plate())
    icon.save(OUT_PNG)

    # iconutil wants a .iconset of the exact expected names.
    with tempfile.TemporaryDirectory() as tmp:
        iconset = os.path.join(tmp, "AlphaDCP.iconset")
        os.makedirs(iconset)
        for base in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                px = base * scale
                suffix = "" if scale == 1 else "@2x"
                icon.resize((px, px), Image.LANCZOS).save(
                    os.path.join(iconset, f"icon_{base}x{base}{suffix}.png"))
        subprocess.run(["iconutil", "-c", "icns", iconset, "-o", OUT_ICNS],
                       check=True)

    print(f"wrote {OUT_ICNS}")
    print(f"wrote {OUT_PNG}")


if __name__ == "__main__":
    main()
