#!/usr/bin/env python3
"""Fail when a benchmark measures cells with CellMetrics.bytes.

CellMetrics.bytes counts one cell per byte. The app measures each grapheme
through vaxis, so a benchmark on bytes misses the cost of the real measurement.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files
from source_lines import line_facts

SOURCES = ("src/benchmark", "src/benchmark_buffer_search.zig")
BYTES_METRICS = re.compile(r"(?:\bCellMetrics|(?<![\w)\]]))\.bytes\b(?!\s*(?:\(|=(?![=>])))")


def violations(root):
    for relative, lines in zig_files(root, SOURCES, literals=False):
        facts = line_facts(lines)
        calls = facts.select("call")
        for node in calls:
            chain = node["call"]["chain"]
            if len(chain) < 2 or chain[-2] not in ("buffer", "buffer_mod", "Buffer") or chain[-1] not in ("build", "buildWithComments"):
                continue
            arguments = " ".join(facts.text(facts.ref(arg)) for arg in node["call"]["args"])
            if chain[-1] == "build" or not re.search(r"\.cell_metrics\s*=", arguments):
                number = node["span"]["line"]
                yield (
                    f"{relative}:{number}: Buffer build omits cell_metrics. "
                    "Use buildWithComments with .cell_metrics = tui.terminal_cell_metrics in its options. Byte metrics miss the app's grapheme cost."
                )
        for node in calls:
            chain = node["call"]["chain"]
            if chain[-2:] != ["vaxis", "gwidth"] and chain[-3:] != ["vaxis", "gwidth", "gwidth"]:
                continue
            position = node["call"]["members"][-2 if chain[-2:] == ["vaxis", "gwidth"] else -3]["start"]
            number = facts.source.count("\n", 0, position) + 1
            yield (
                f"{relative}:{number}: benchmark copies the terminal width adapter. "
                "Use tui.terminal_cell_metrics instead of vaxis.gwidth so the benchmark shares the app's measurement."
            )
        for number, line in enumerate(lines, 1):
            if BYTES_METRICS.search(line):
                yield (
                    f"{relative}:{number}: measures cells with CellMetrics.bytes. "
                    "Use tui.terminal_cell_metrics from src/tui/terminal_cell_metrics.zig, the vaxis measurement the app uses."
                )


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("Benchmarks measure cells with the terminal cell metrics.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
