#!/usr/bin/env python3
"""Build the macOS icon family from custom artwork or draw the fallback at 2x."""
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
try:
    from PIL import Image, ImageDraw, ImageFilter, ImageOps
except ImportError:
    env = ROOT / ".build/icons-env"
    interpreter = env / "bin/python3"
    if interpreter.exists() and Path(sys.prefix).resolve() != env.resolve():
        os.execv(str(interpreter), [str(interpreter), *sys.argv])
    sys.exit("Pillow is required. Run Scripts/build-app.sh to set up the icon environment.")

SOURCE = ROOT / "Assets/AppIconSource.png"
BUILD = ROOT / ".build/icons"
ICONSET = BUILD / "AppIcon.iconset"


def fallback():
    scale = 2
    size = 1024 * scale

    def empty():
        return Image.new("RGBA", (size, size))

    def points(*coords):
        return tuple(round(n * scale) for n in coords)

    def gradient(box, radius, top, bottom, circle=False):
        layer = empty()
        rect = points(*box)
        w, h = rect[2] - rect[0], rect[3] - rect[1]
        mask = Image.new("L", (w, h))
        draw = ImageDraw.Draw(mask)
        if circle:
            draw.ellipse((0, 0, w - 1, h - 1), fill=255)
        else:
            draw.rounded_rectangle((0, 0, w - 1, h - 1), radius * scale, fill=255)
        ramp = Image.linear_gradient("L").resize((w, h))
        layer.paste(ImageOps.colorize(ramp, top, bottom), rect, mask)
        return layer

    canvas = empty()

    def place(layer, shadow=0, dy=0, alpha=80):
        if shadow:
            shade = empty()
            mask = layer.getchannel("A").filter(ImageFilter.GaussianBlur(shadow * scale))
            shade.paste((22, 42, 80, alpha), (0, 0, size, size), mask)
            canvas.alpha_composite(shade, dest=points(0, dy))
        canvas.alpha_composite(layer)

    place(gradient((92, 88, 932, 928), 194, "#ffffff", "#b0b9ca"), 15, 17, 78)
    place(gradient((97, 92, 927, 918), 188, "#fcfdff", "#d6ddea"))
    # Back cover, paper and front pocket.
    back = gradient((197, 315, 767, 753), 45, "#ffb31c", "#ed7800")
    ImageDraw.Draw(back).rounded_rectangle(points(197, 263, 448, 432), 44 * scale, "#ffb31c")
    place(back, 13, 14)
    paper = gradient((300, 198, 690, 692), 35, "#ffffff", "#e8edff")
    pen = ImageDraw.Draw(paper)
    for y, end in [(266, 511), (315, 617), (363, 596), (411, 554)]:
        pen.rounded_rectangle(points(348, y, end, y + 16), 8 * scale,
                              "#719be3" if y == 266 else "#c1cfe6")
    paper = paper.rotate(-8, resample=Image.Resampling.BICUBIC, center=points(495, 445))
    place(paper, 10, 7, 73)
    place(gradient((192, 425, 783, 763), 46, "#fff4a3", "#e48000"), 10, 13, 51)
    place(gradient((194, 433, 781, 753), 43, "#ffe777", "#ffb018"))
    # Rounded diagonal handle with inset highlight.
    handle = empty()
    pen = ImageDraw.Draw(handle)
    for width, start, end, color in [
        (103, (656, 640), (810, 794), "#123a94"),
        (92, (654, 630), (809, 785), "#1860da"),
        (67, (668, 638), (813, 783), "#338afb"),
        (16, (698, 647), (823, 772), "#86caff"),
    ]:
        pen.line(points(*start, *end), fill=color, width=width * scale)
        for x, y in (start, end):
            r = width / 2
            pen.ellipse(points(x - r, y - r, x + r, y + r), fill=color)
    place(handle, 12, 15, 115)
    place(gradient((366, 342, 764, 740), 0, "#5cbcff", "#103eaf", True), 17, 18, 105)
    place(gradient((372, 348, 758, 728), 0, "#69ceff", "#1464e5", True))
    place(gradient((411, 385, 719, 693), 0, "#174cb9", "#91dbff", True))
    glass = gradient((419, 397, 711, 685), 0, "#94dbff", "#edfcff", True)
    pen = ImageDraw.Draw(glass)
    pen.arc(points(449, 427, 681, 657), 197, 265, fill="#ffffff", width=16 * scale)
    place(glass)
    return canvas.resize((1024, 1024), Image.Resampling.LANCZOS)


def main():
    ICONSET.mkdir(parents=True, exist_ok=True)
    SOURCE.parent.mkdir(parents=True, exist_ok=True)
    if not SOURCE.is_file():
        fallback().save(SOURCE)
    with Image.open(SOURCE) as image:
        source = ImageOps.pad(image.convert("RGBA"), (1024, 1024), method=Image.Resampling.LANCZOS)
    # Export only pixels, without EXIF, comments or other source metadata.
    source.info.clear()
    source.save(BUILD / "AppIcon-preview.png")
    for n in (16, 32, 128, 256, 512):
        for factor in (1, 2):
            suffix = "@2x" if factor == 2 else ""
            pixels = n * factor
            output = ICONSET / f"icon_{n}x{n}{suffix}.png"
            source.resize((pixels, pixels), Image.Resampling.LANCZOS).save(output)
    subprocess.run(["iconutil", "-c", "icns", str(ICONSET), "-o", str(BUILD / "AppIcon.icns")],
                   check=True)


if __name__ == "__main__":
    main()
