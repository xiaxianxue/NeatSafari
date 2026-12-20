#!/usr/bin/env python3
"""Generate the NeatSafari icon source masters (requires Pillow)."""
from pathlib import Path
from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parent.parent
APP = ROOT / "App/Resources/Assets.xcassets/AppIcon.appiconset"
EXT = ROOT / "extension/icons"
MASTER = ROOT / "design/icon-1024.png"


def make_master(size: int = 1024) -> Image.Image:
    image = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    gradient = Image.new("RGBA", (size, size))
    px = gradient.load()
    for y in range(size):
        for x in range(size):
            t = (x * 0.35 + y * 0.65) / size
            px[x, y] = (
                int(35 + 30 * (1 - t)),
                int(128 - 36 * t),
                int(224 - 48 * t),
                255,
            )
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).rounded_rectangle([0, 0, size - 1, size - 1], radius=int(size * 0.22), fill=255)
    image.paste(gradient, (0, 0), mask)

    draw = ImageDraw.Draw(image)
    white = (247, 251, 255, 255)
    s = size / 1024

    # Down arrow: a broad stem, triangular head and a U-shaped landing tray.
    draw.rounded_rectangle((int(462*s), int(190*s), int(562*s), int(555*s)), radius=int(24*s), fill=white)
    draw.polygon([(int(310*s), int(500*s)), (int(714*s), int(500*s)), (int(512*s), int(720*s))], fill=white)
    draw.arc([int(255*s), int(680*s), int(769*s), int(880*s)], 0, 180, fill=white, width=int(56*s))
    cap = int(28*s)
    for cx in (int(255*s), int(769*s)):
        draw.ellipse((cx - cap, int(780*s) - cap, cx + cap, int(780*s) + cap), fill=white)

    return image


def main() -> None:
    APP.mkdir(parents=True, exist_ok=True)
    EXT.mkdir(parents=True, exist_ok=True)
    master = make_master()
    master.save(MASTER)

    app_sizes = {
        "icon_16x16.png": 16, "icon_16x16@2x.png": 32,
        "icon_32x32.png": 32, "icon_32x32@2x.png": 64,
        "icon_128x128.png": 128, "icon_128x128@2x.png": 256,
        "icon_256x256.png": 256, "icon_256x256@2x.png": 512,
        "icon_512x512.png": 512, "icon_512x512@2x.png": 1024,
    }
    for name, size in app_sizes.items():
        master.resize((size, size), Image.Resampling.LANCZOS).save(APP / name)
    for size in (16, 32, 48, 128):
        master.resize((size, size), Image.Resampling.LANCZOS).save(EXT / f"icon-{size}.png")


if __name__ == "__main__":
    main()
