#!/usr/bin/env python3
"""Compare bbr roles with Neovim captures for every file in files/.

Usage: compare.py <bbr checkout> <files directory> <output directory>
Needs the Neovim profile bbr-m27 from ticket 13, with nvim-treesitter and the vendored parsers.
Writes bbr.tsv, nvim.tsv, roles.tsv, and diff.tsv, and prints a summary for each file.
"""
import collections
import os
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = Path(sys.argv[1])
FILES = sorted(str(p.resolve()) for p in Path(sys.argv[2]).iterdir() if p.is_file())
OUT = Path(sys.argv[3])
env = dict(os.environ, NVIM_APPNAME="bbr-m27")


def zig_dump(args, stdin=None):
    return subprocess.run(["zig", "build", "capture-dump", "--"] + args, cwd=REPO, input=stdin,
                          capture_output=True, text=True, check=True).stdout


def read_dump(text):
    files = {}
    current = None
    for line in text.splitlines():
        parts = line.split("\t")
        if parts[0] == "file":
            current = files.setdefault(parts[1], {"lang": parts[2], "runs": []})
        else:
            current["runs"].append((int(parts[0]), int(parts[1]), int(parts[2]), parts[3:]))
    return files


bbr_text = zig_dump(FILES)
(OUT / "bbr.tsv").write_text(bbr_text)
bbr = read_dump(bbr_text)
pairs = []
for f in FILES:
    pairs += [bbr[f]["lang"], f]
subprocess.run(["nvim", "--headless", "-l", str(HERE / "nvim_dump.lua"), str(OUT / "nvim.tsv")] + pairs,
               env=env, check=True, capture_output=True)
nvim = read_dump((OUT / "nvim.tsv").read_text())
names = sorted({run[3][0] for f in nvim.values() for run in f["runs"]})
roles = dict(line.split("\t") for line in zig_dump(["--roles"], "\n".join(names) + "\n").splitlines())
(OUT / "roles.tsv").write_text("".join(f"{n}\t{r}\n" for n, r in roles.items()))

out = []
for f in FILES:
    lines = (Path(f).read_bytes().split(b"\n"))
    b = collections.defaultdict(dict)
    for line, start, end, rest in bbr[f]["runs"]:
        for col in range(start, end):
            b[line][col] = rest[0]
    n = collections.defaultdict(dict)
    for line, start, end, rest in nvim[f]["runs"]:
        for col in range(start, end):
            n[line][col] = (roles[rest[0]], rest[0], rest[1])
    groups = collections.OrderedDict()
    total = 0
    for row, text in enumerate(lines, 1):
        col = 0
        while col < len(text):
            if text[col:col + 1] in (b" ", b"\t", b"\r"):
                col += 1
                continue
            br = b[row].get(col, "unknown")
            nr, nname, nlang = n[row].get(col, ("unknown", "-", "-"))
            if br != nr:
                total += 1
                key = (nname, nlang, nr, br)
                if key not in groups:
                    groups[key] = [0, row, text.decode("utf-8", "replace").strip()[:100]]
                groups[key][0] += 1
            col += 1
    print(f"{Path(f).name}\t{bbr[f]['lang']}\tdiff_bytes={total}\tgroups={len(groups)}")
    for (nname, nlang, nr, br), (count, row, text) in groups.items():
        out.append(f"{Path(f).name}\t{nname}\t{nlang}\tnvim={nr}\tbbr={br}\t{count}\tL{row}\t{text}\n")
(OUT / "diff.tsv").write_text("".join(out))
