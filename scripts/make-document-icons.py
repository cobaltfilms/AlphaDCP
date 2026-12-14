#!/usr/bin/env python3
"""Render the document icon for .alphadcp files.

A document icon is NOT the app icon. macOS uses the app icon for the
application and a page-shaped icon carrying the app's mark for its documents,
and the distinction is load-bearing: in a Finder list a project file wearing
the app icon is indistinguishable from the app itself, which is exactly the
confusion this is meant to remove.

So: a white page with the folded top-right corner, the app icon inset in the
lower half, and the extension across the middle. At 16 pt only the page
silhouette and the mark's colour survive — cyan for AlphaDCP, amber for
AlphaSUB's own .alphasub icon, which AlphaSUB ships — which is enough to tell
the two apart in a folder holding both.

Run:  python3 scripts/make-document-icons.py
Writes Resources/AlphaDCPDocument.icns.
"""

import os
import subprocess
import sys
import tempfile

from PIL import Image, ImageDraw, ImageFont

SIZE = 1024

PAGE = (252, 252, 253, 255)
PAGE_EDGE = (198, 201, 208, 255)
FOLD = (222, 226, 233, 255)
FOLD_EDGE = (176, 180, 189, 255)

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# (app icon source, output icns, label, label colour)
DOCUMENTS = [
    ("AlphaDCP.icns", "AlphaDCPDocument.icns", "ALPHADCP", (86, 199, 214, 255)),
]

FONT_CANDIDATES = [
    "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
    "/Library/Fonts/Arial Bold.ttf",
    "/System/Library/Fonts/Supplemental/Helvetica.ttc",
]


def load_font(size):
    for path in FONT_CANDIDATES:
        if os.path.exists(path):
            try:
                return ImageFont.truetype(path, size)
            except OSError:
                continue
    print("warning: no candidate font found, using PIL's default", file=sys.stderr)
    return ImageFont.load_default()


def page(fold: int):
    """The document sheet: a portrait page with the corner turned down."""
    image = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    draw = ImageDraw.Draw(image)

    # Portrait proportions, centred, with room for the fold.
    margin_x = int(SIZE * 0.17)
    margin_y = int(SIZE * 0.06)
    left, right = margin_x, SIZE - margin_x
    top, bottom = margin_y, SIZE - margin_y
    radius = int(SIZE * 0.035)

    # Body first, then the fold is painted over its top-right corner.
    draw.rounded_rectangle([left, top, right, bottom], radius=radius,
                           fill=PAGE, outline=PAGE_EDGE, width=max(2, SIZE // 340))

    # Mask the square corner the fold occupies, so the page reads as folded
    # rather than as a page with a triangle stuck on it.
    draw.polygon([(right - fold, top), (right, top), (right, top + fold)], fill=(0, 0, 0, 0))
    draw.polygon([(right - fold, top), (right, top + fold), (right - fold, top + fold)],
                 fill=FOLD, outline=FOLD_EDGE)
    return image, (left, top, right, bottom)


def compose(app_icns: str, label: str, colour, with_label: bool) -> Image.Image:
    """One master. `with_label` is off for the small renditions.

    Below about 64 pt the extension is not readable — it is four grey smudges
    where the mark should be. Dropping it there and growing the mark instead
    is what makes the small sizes legible, and it is why this renders two
    masters rather than scaling one.
    """
    fold = int(SIZE * 0.20)
    image, (left, top, right, bottom) = page(fold)
    draw = ImageDraw.Draw(image)

    mark_frac = 0.42 if with_label else 0.60
    mark = Image.open(app_icns).convert("RGBA")
    mark = mark.resize((int(SIZE * mark_frac), int(SIZE * mark_frac)), Image.LANCZOS)
    mx = (SIZE - mark.width) // 2
    my = (int(bottom - mark.height - SIZE * 0.075) if with_label
          else int(top + (bottom - top - mark.height) * 0.56))
    image.alpha_composite(mark, (mx, my))

    if with_label:
        # Fit the tracked label inside the page rather than trusting a fixed
        # point size: "ALPHADCP" is a character wider than "ALPHASUB", and at
        # a fixed size it ran off the edge of the sheet.
        spaced = " ".join(label)
        usable = (right - left) * 0.82
        size = int(SIZE * 0.095)
        while size > 8:
            font = load_font(size)
            box = draw.textbbox((0, 0), spaced, font=font)
            if (box[2] - box[0]) <= usable:
                break
            size -= 4
        box = draw.textbbox((0, 0), spaced, font=font)
        tx = (SIZE - (box[2] - box[0])) // 2 - box[0]
        ty = int(top + (my - top) * 0.40)
        draw.text((tx, ty), spaced, font=font, fill=colour)

    return image


def write_icns(labelled: Image.Image, plain: Image.Image, out_path: str, name: str):
    """Assemble the iconset, picking the master by rendered size."""
    with tempfile.TemporaryDirectory() as tmp:
        iconset = os.path.join(tmp, f"{name}.iconset")
        os.makedirs(iconset)
        for base in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                px = base * scale
                suffix = "" if scale == 1 else "@2x"
                # The threshold is the RENDERED size, not the pixel count: a
                # 32@2x icon is 64 px but is drawn at 32 pt, where the label
                # is just as unreadable as it is at 32@1x.
                master = labelled if base >= 128 else plain
                master.resize((px, px), Image.LANCZOS).save(
                    os.path.join(iconset, f"icon_{base}x{base}{suffix}.png"))
        subprocess.run(["iconutil", "-c", "icns", iconset, "-o", out_path], check=True)


def main():
    for source, output, label, colour in DOCUMENTS:
        app_icns = os.path.join(REPO, "Resources", source)
        if not os.path.exists(app_icns):
            print(f"error: {app_icns} is missing — build the app icons first",
                  file=sys.stderr)
            return 1
        out = os.path.join(REPO, "Resources", output)
        write_icns(compose(app_icns, label, colour, with_label=True),
                   compose(app_icns, label, colour, with_label=False),
                   out, output[:-5])
        print(f"wrote {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
