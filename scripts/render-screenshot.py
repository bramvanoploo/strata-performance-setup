#!/usr/bin/env python3
"""Render a tmux capture-pane -e -p dump to a terminal-style PNG.

Usage:
  tmux capture-pane -t <session> -e -p > capture.ansi
  scripts/render-screenshot.py capture.ansi out.png
"""
import re
import sys

from PIL import Image, ImageDraw, ImageFont

BG = (24, 26, 31)
FG_DEFAULT = (208, 212, 218)
REGULAR = "/usr/share/fonts/noto/NotoSansMono-Regular.ttf"
BOLD = "/usr/share/fonts/noto/NotoSansMono-Bold.ttf"
SIZE = 15
CW = 9
CH = 22
PAD = 12

SGR = re.compile(r"\x1b\[([0-9;]*)m")
OSC = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
OTHER_CSI = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]")


def brighten(c):
    return tuple(min(255, int(x * 1.35)) for x in c)


NORMAL = {
    30: (110, 116, 125), 31: (224, 108, 117), 32: (152, 195, 121),
    33: (229, 192, 123), 34: (97, 175, 239), 35: (198, 120, 221),
    36: (86, 182, 194), 37: (171, 178, 191),
}


def parse(line):
    cells = []
    fg, bg, bold, dim = FG_DEFAULT, None, False, False
    i = 0
    while i < len(line):
        ch = line[i]
        if ch == "\x1b":
            m = SGR.match(line, i)
            if m:
                for part in m.group(1).split(";"):
                    code = int(part) if part else 0
                    if code == 0:
                        fg, bg, bold, dim = FG_DEFAULT, None, False, False
                    elif code == 1:
                        bold = True
                    elif code == 2:
                        dim = True
                    elif 30 <= code <= 37:
                        fg = NORMAL[code]
                    elif code == 39:
                        fg = FG_DEFAULT
                    elif 40 <= code <= 47:
                        bg = NORMAL[code - 30]
                    elif code == 49:
                        bg = None
                    elif 90 <= code <= 97:
                        fg = brighten(NORMAL[code - 60])
                    elif 100 <= code <= 107:
                        bg = brighten(NORMAL[code - 70])
                i = m.end()
                continue
            m = OSC.match(line, i)
            if m:
                i = m.end()
                continue
            m = OTHER_CSI.match(line, i)
            i += m.end() if m else 1
            continue
        cells.append((ch, fg, bg, bold, dim))
        i += 1
    return cells


def main(src, dst):
    with open(src, encoding="utf-8") as fh:
        raw = fh.read().splitlines()
    rows = [parse(line) for line in raw]
    # trim trailing whitespace cells and trailing empty lines
    while rows and all(c[0].isspace() for c in rows[-1]):
        rows.pop()
    for row in rows:
        while row and row[-1][0].isspace():
            row.pop()
    cols = max((len(r) for r in rows), default=1)

    font = ImageFont.truetype(REGULAR, SIZE)
    boldfont = ImageFont.truetype(BOLD, SIZE)
    img = Image.new("RGB", (cols * CW + 2 * PAD, len(rows) * CH + 2 * PAD), BG)
    draw = ImageDraw.Draw(img)
    for r, row in enumerate(rows):
        for c, (ch, fg, bg, bold, dim) in enumerate(row):
            x = PAD + c * CW
            y = PAD + r * CH
            if bg is not None:
                draw.rectangle([x, y, x + CW - 1, y + CH - 1], fill=bg)
            if ch.strip():
                color = fg if not dim else tuple(int(v * 0.6) for v in fg)
                draw.text((x, y + CH // 2), ch, font=boldfont if bold else font,
                          fill=color, anchor="lm")
    img.save(dst)
    print(f"{dst}: {img.size[0]}x{img.size[1]}, {len(rows)} rows x {cols} cols")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])