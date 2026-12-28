"""Draw the weekly databerlin.net numbers as one image (needs Pillow).

Called by databerlin-weekly inside the hermes container:
    python draw.py OUT.png < {"period": "...", "rows": [[label, now, before, change], ...]}
The first three rows are shown large. `before` and `change` may be null.
"""

import json
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

HERE = Path(__file__).parent
SANS = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"
BOLD = "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"

WHITE, PAGE, BORDER = "#ffffff", "#f0f2f5", "#e2e5e9"
TEAL, TEXT, MUTED = "#1e5b6e", "#111827", "#6b7280"
UP, DOWN = "#15803d", "#b91c1c"

WIDTH, MARGIN, HEAD, TILE, ROW = 1000, 40, 170, 190, 58


def font(path, size):
    return ImageFont.truetype(str(path), size)


def change_text(change):
    """The change with an arrow, so it doesn't depend on colour alone."""
    if change is None:
        return "", MUTED
    if change.startswith("+"):
        return f"▲ {change[1:]}", UP
    if change.startswith("-"):
        return f"▼ {change[1:]}", DOWN
    return {"=": "no change"}.get(change, change), MUTED


def draw(data):
    tiles, rows = data["rows"][:3], data["rows"][3:]
    table = 56 + ROW * len(rows) if rows else 0
    height = HEAD + TILE + (table + 10 if rows else 0) + MARGIN
    image = Image.new("RGB", (WIDTH, height), PAGE)
    pen = ImageDraw.Draw(image)

    pen.rectangle((0, 0, WIDTH, HEAD - 30), fill=WHITE)
    pen.line((0, HEAD - 30, WIDTH, HEAD - 30), fill=BORDER, width=2)
    logo = Image.open(HERE / "logo.png").convert("RGBA").resize((120, 120), Image.LANCZOS)
    image.paste(logo, (MARGIN - 6, 10), logo)
    pen.text((180, 34), "WEEKLY NUMBERS", font=font(HERE / "Lovelo-Black.woff", 42), fill=TEAL)
    pen.text((180, 88), data["period"], font=font(SANS, 27), fill=MUTED)

    gap = 20
    size = (WIDTH - 2 * MARGIN - 2 * gap) // 3
    for i, (label, now, before, change) in enumerate(tiles):
        x, y = MARGIN + i * (size + gap), HEAD
        pen.rounded_rectangle((x, y, x + size, y + TILE - 20), 18, fill=WHITE, outline=BORDER, width=2)
        pen.text((x + 22, y + 18), label, font=font(SANS, 24), fill=MUTED)
        pen.text((x + 22, y + 50), f"{now:,}", font=font(BOLD, 54), fill=TEXT)
        text, colour = change_text(change)
        pen.text((x + 22, y + 124), text, font=font(BOLD, 25), fill=colour)
        if before is not None:
            pen.text((x + size - 22, y + 127), f"was {before:,}", font=font(SANS, 21), fill=MUTED, anchor="ra")

    if rows:
        top = HEAD + TILE + 10
        pen.rounded_rectangle((MARGIN, top, WIDTH - MARGIN, top + table), 18, fill=WHITE, outline=BORDER, width=2)
        columns = (MARGIN + 24, 590, 750, WIDTH - MARGIN - 24)
        for x, text in zip(columns[1:], ("last week", "week before", "change"), strict=True):
            pen.text((x, top + 28), text, font=font(SANS, 21), fill=MUTED, anchor="rm")
        for i, (label, now, before, change) in enumerate(rows):
            y = top + 56 + i * ROW
            pen.line((MARGIN + 2, y, WIDTH - MARGIN - 2, y), fill=BORDER, width=1)
            middle = y + ROW // 2
            text, colour = change_text(change)
            pen.text((columns[0], middle), label, font=font(SANS, 27), fill=TEXT, anchor="lm")
            pen.text((columns[1], middle), f"{now:,}", font=font(BOLD, 27), fill=TEXT, anchor="rm")
            if before is not None:
                pen.text((columns[2], middle), f"{before:,}", font=font(SANS, 27), fill=MUTED, anchor="rm")
            pen.text((columns[3], middle), text, font=font(BOLD, 25), fill=colour, anchor="rm")
    return image


if __name__ == "__main__":
    draw(json.load(sys.stdin)).save(sys.argv[1], optimize=True)
