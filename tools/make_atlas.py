"""Step 7a.1: procedural roof atlas. Run from the project root:
    python tools\make_atlas.py
Layout: 8 columns (variants 0-7) x 5 rows (categories 0-4), 64 px tiles.
Tiles are light grey so Godot's vertex colors still tint them.
"""
import os
import random
from PIL import Image, ImageDraw

TILE = 64
COLS = 8
ROWS = 5
OUT = os.path.join("art", "atlas.png")


def g(v):
    v = max(0, min(255, int(v)))
    return (v, v, v, 255)


def tile_other(rng, var):
    # rough concrete: speckle noise
    img = Image.new("RGBA", (TILE, TILE), g(220))
    d = ImageDraw.Draw(img)
    for _ in range(160):
        d.point((rng.randrange(TILE), rng.randrange(TILE)), fill=g(rng.randint(190, 238)))
    return img


def tile_residential(rng, var):
    # corrugated zinc: stripes, plus a ridge line
    img = Image.new("RGBA", (TILE, TILE), g(228))
    d = ImageDraw.Draw(img)
    step = 4 + (var % 3) * 2
    vertical = (var % 2 == 0)
    for p in range(0, TILE, step):
        if vertical:
            d.line([(p, 0), (p, TILE)], fill=g(192), width=1)
        else:
            d.line([(0, p), (TILE, p)], fill=g(192), width=1)
    mid = TILE // 2
    if vertical:
        d.line([(0, mid), (TILE, mid)], fill=g(170), width=2)
    else:
        d.line([(mid, 0), (mid, TILE)], fill=g(170), width=2)
    return img


def tile_commercial(rng, var):
    # flat roof: panel grid and a few rooftop units
    img = Image.new("RGBA", (TILE, TILE), g(232))
    d = ImageDraw.Draw(img)
    for p in range(0, TILE, 16):
        d.line([(p, 0), (p, TILE)], fill=g(196), width=1)
        d.line([(0, p), (TILE, p)], fill=g(196), width=1)
    for _ in range(2 + var % 3):
        x, y = rng.randrange(6, TILE - 18), rng.randrange(6, TILE - 18)
        d.rectangle([x, y, x + 10, y + 8], fill=g(170), outline=g(140))
    return img


def tile_worship(rng, var):
    # dome look: concentric rings and a cross
    img = Image.new("RGBA", (TILE, TILE), g(240))
    d = ImageDraw.Draw(img)
    c = TILE // 2
    for i, r in enumerate(range(30, 2, -4)):
        d.ellipse([c - r, c - r, c + r, c + r], fill=g(236 - i * 5), outline=g(180))
    d.line([(c, 6), (c, TILE - 6)], fill=g(150), width=1)
    d.line([(6, c), (TILE - 6, c)], fill=g(150), width=1)
    return img


def tile_civic(rng, var):
    # clay tiles: diagonal pattern
    img = Image.new("RGBA", (TILE, TILE), g(226))
    d = ImageDraw.Draw(img)
    step = 8 + (var % 2) * 4
    for p in range(-TILE, TILE * 2, step):
        d.line([(p, 0), (p + TILE, TILE)], fill=g(194), width=1)
        d.line([(p, TILE), (p + TILE, 0)], fill=g(206), width=1)
    d.rectangle([0, 0, TILE - 1, TILE - 1], outline=g(175))
    return img


MAKERS = [tile_other, tile_residential, tile_commercial, tile_worship, tile_civic]


def main():
    atlas = Image.new("RGBA", (COLS * TILE, ROWS * TILE), g(255))
    for cat, maker in enumerate(MAKERS):
        for var in range(COLS):
            rng = random.Random(cat * 100 + var)
            atlas.paste(maker(rng, var), (var * TILE, cat * TILE))
    os.makedirs("art", exist_ok=True)
    atlas.save(OUT)
    print(f"Wrote {OUT}: {atlas.width} x {atlas.height} px, {COLS} variants x {ROWS} categories")


if __name__ == "__main__":
    main()