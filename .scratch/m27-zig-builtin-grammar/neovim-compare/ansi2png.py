#!/usr/bin/env python3
"""ansi2png.py <capture.ansi> <out.png>: render a tmux `capture-pane -e` dump with headless Chrome."""
import html
import os
import re
import subprocess
import sys
from pathlib import Path

CHROME = os.environ.get("CHROME", "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary")
src, out = Path(sys.argv[1]), Path(sys.argv[2])
rows = src.read_text(encoding="utf-8").split("\n")
fg, bg, bold, dim = None, None, False, False
lines = []
for row in rows:
    parts = re.split(r"(\x1b\[[0-9;:]*m)", row)
    cells = []
    for part in parts:
        m = re.fullmatch(r"\x1b\[([0-9;:]*)m", part)
        if m:
            codes = [int(c) if c else 0 for c in m.group(1).replace(":", ";").split(";")]
            i = 0
            while i < len(codes):
                c = codes[i]
                if c == 0:
                    fg, bg, bold, dim = None, None, False, False
                elif c == 1:
                    bold = True
                elif c == 2:
                    dim = True
                elif c == 22:
                    bold = dim = False
                elif c in (38, 48) and i + 4 < len(codes) and codes[i + 1] == 2:
                    color = "rgb(%d,%d,%d)" % tuple(codes[i + 2:i + 5])
                    if c == 38:
                        fg = color
                    else:
                        bg = color
                    i += 4
                elif c == 39:
                    fg = None
                elif c == 49:
                    bg = None
                i += 1
        elif part:
            style = []
            if fg:
                style.append(f"color:{fg}")
            if bg:
                style.append(f"background:{bg}")
            if bold:
                style.append("font-weight:bold")
            if dim:
                style.append("opacity:0.8")
            cells.append(f'<span style="{";".join(style)}">{html.escape(part)}</span>')
    lines.append("".join(cells))
width, height = 160 * 8.4 + 20, len(rows) * 17 + 20
page = src.with_suffix(".html")
page.write_text(
    "<!doctype html><meta charset=utf-8><body style='margin:0;background:rgb(30,30,46)'>"
    "<pre style=\"margin:10px;font:14px/17px Menlo,monospace;color:rgb(205,214,244)\">"
    + "\n".join(lines) + "</pre>", encoding="utf-8")
subprocess.run([CHROME, "--headless", "--disable-gpu", "--hide-scrollbars", f"--window-size={int(width)},{int(height)}",
                f"--screenshot={out}", page.as_uri()], check=True, capture_output=True)
print(out)
