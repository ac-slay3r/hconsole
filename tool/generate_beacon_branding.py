#!/usr/bin/env python3
"""Render hconsole's Beacon assets. Requires Pillow for maintainer use only."""

import argparse
import hashlib
import io
from pathlib import Path

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / 'assets/branding/android-launcher-splash.sha256'
CHARCOAL = '#0B0B0B'
AMBER = '#E8821C'
LIGHT_AMBER = '#9A5300'  # The light theme's existing accentText token.
CELLS = ((0, 0), (0, 1), (1, 0), (1, 1), (2, 2), (2, 3), (3, 2), (3, 3))


def render(name, size, night):
    scale = 4
    w, h = (n * scale for n in size)
    im = Image.new('RGBA', (w, h))
    draw = ImageDraw.Draw(im)
    if name == 'ic_launcher_background.png':
        draw.rectangle((0, 0, w - 1, h - 1), fill=CHARCOAL)
    else:
        is_splash = name == 'splash_logo.png'
        adaptive = name == 'ic_launcher_foreground.png'
        if not is_splash and not adaptive:
            bounds = (0, 0, w - 1, h - 1)
            if name == 'ic_launcher_round.png':
                draw.ellipse(bounds, fill=CHARCOAL)
            else:
                draw.rounded_rectangle(bounds, radius=w * .23, fill=CHARCOAL)
        spacing = w * (.096 if is_splash else .116 if adaptive else .156)
        radius = spacing * .385
        color = LIGHT_AMBER if is_splash and not night else AMBER
        for row, col in CELLS:
            x = (w - 1) / 2 + (col - 1.5) * spacing
            y = (h - 1) / 2 + (row - 1.5) * spacing
            draw.ellipse((x - radius, y - radius, x + radius, y + radius), fill=color)
    buf = io.BytesIO()
    im.resize(size, Image.Resampling.LANCZOS).save(buf, format='PNG', optimize=True)
    return buf.getvalue()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--check', action='store_true')
    args = parser.parse_args()
    lines = []
    mismatches = []
    for line in MANIFEST.read_text().splitlines():
        _, name = line.split(maxsplit=1)
        path = ROOT / name
        with Image.open(path) as original:
            rendered = render(path.name, original.size, 'night' in path.parent.name)
        digest = hashlib.sha256(rendered).hexdigest()
        lines.append(f'{digest}  {name}')
        if args.check:
            if rendered != path.read_bytes():
                mismatches.append(name)
        else:
            path.write_bytes(rendered)
    manifest = '\n'.join(lines) + '\n'
    if args.check:
        if mismatches or MANIFEST.read_text() != manifest:
            raise SystemExit(f'Beacon artwork is out of date: {len(mismatches)} asset(s).')
    else:
        MANIFEST.write_text(manifest)
    print(f'{len(lines)} Beacon assets verified against the generator.')


if __name__ == '__main__':
    main()
