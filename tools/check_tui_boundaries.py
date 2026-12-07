#!/usr/bin/env python3
"""Keep Presentation independent of paint and bound work on frequent paths.

Full projections cost a whole Review scan. Holds protect cached File content
until its reader finishes. LineOwner distinguishes gap Lines from Hunk Lines.
A source scan start takes a lease without allocation so it can always queue.
"""

from pathlib import Path
import re
import sys

from check_diagnostics import function_bodies, joined, production
from source_lines import zig_files
from source_lines import line_facts
from zig_facts import for_source

PRESENTATION = "src/tui/presentation.zig"
PROJECTIONS = {
    (PRESENTATION, "buildFallible"): "one full projection for a Buffer build",
    (PRESENTATION, "prepareBufferControlForFile"): "one projection for a File control build",
    (PRESENTATION, "projectReviewRanges"): "the Review Search projection boundary",
    (PRESENTATION, "benchmarkBufferSearch"): "the benchmark measures full projection",
}
HOLDS = {
    (PRESENTATION, "holdReviewSearchFiles"): "needsScanHold selects the Files with a due scan",
    (PRESENTATION, "undoReviewSourceScan"): "reviewSearchHolds restores a due scan after rollback",
    (PRESENTATION, "reviewSourceScanFailed"): "the first failed scan keeps its File for its retry",
    (PRESENTATION, "holdReviewSearchPreview"): "the shown Preview keeps its File, independent of scans",
    (PRESENTATION, "acceptViewBuild"): "enriched.hold carries the needsScanHold decision that admission checks again",
    (PRESENTATION, "testCacheSession"): "a test fixture holds an inactive File to exercise cache eviction",
}
CALLS = (
    (("projectRanges",), PROJECTIONS, "PROJECTIONS",
     "Use the existing range projection boundary. A frequent path must not add a full projection."),
    (("enrichment", "hold"), HOLDS, "HOLDS",
     "A scan hold must use needsScanHold, directly or through reviewSearchHolds or enriched.hold. "
     "A Preview hold protects only the shown File."),
)
ALLOCATION = re.compile(
    r"\b\w*allocator\w*\b|\.\s*(?:alloc\w*|create|dupe\w*)\s*\(|"
    r"\b(?:stageCacheBuild|queueCacheBuild)\s*\(",
    re.IGNORECASE,
)


def functions(text):
    """The name and body bounds of each function, including a split signature."""
    for name, body, end, _, _ in function_bodies(text):
        yield name, body, body, end


def container_body(text, name):
    for node in sorted(for_source(text).select("container"), key=lambda node: node["span"]["start"]):
        if node["container"] == name and node.get("boundary_owner"):
            return node["span"]["start"], node["span"]["end"]
    return -1, -1


def violations(root):
    # This is a direct-import check, not a walk through the import graph.
    sources = list(zig_files(root, ("src/tui",), literals=True))
    for path, lines in sources:
        if path.as_posix() != PRESENTATION:
            continue
        facts = line_facts(lines)
        for node in facts.select("builtin"):
            if node["builtin"] != "@import" or node["in_test"] or len(node["args"]) != 1:
                continue
            imported = facts.text(facts.ref(node["args"][0])).strip('"')
            if imported == "vaxis" or imported.split("/")[-1] == "theme.zig":
                yield f"{path}:{node['span']['line']}: Presentation imports terminal paint code. Remove this import. Pass ThemeId, not Theme or vaxis, to Presentation so state stays independent of terminal paint."

    seen = {name: {} for _, _, name, _ in CALLS}
    for path, lines in zig_files(root, ("src/tui",), literals=False):
        if path.name.endswith("_test.zig"):
            continue
        text, line_of = joined(production(lines))
        facts = for_source(text)
        spans = list(functions(text))
        for chain, allowed, name, fix in CALLS:
            for node in facts.select("call"):
                call = node["call"]
                if node["in_test"] or tuple(call["chain"][-len(chain):]) != chain:
                    continue
                if len(chain) > 1 and len(call["chain"]) <= len(chain):
                    continue
                owner = node.get("owner_fn")
                key = (path.as_posix(), owner)
                counts = seen[name]
                counts[key] = counts.get(key, 0) + 1
                if key not in allowed or counts[key] > 1:
                    position = node["span"]["start"] + (call["callee"].rfind(chain[0]) if len(chain) == 1 else call["callee"].rfind(".", 0, call["callee"].rfind(chain[0])))
                    yield (f"{path}:{line_of(position)}: {owner} adds an unreviewed {name.lower()} call. "
                           f"{fix} Add an entry with its reason to {name} in tools/check_tui_boundaries.py only after review.")

        line_owner = container_body(text, "LineOwner") if path.name == "frame.zig" else (-1, -1)
        source_scan = container_body(text, "ScanReviewSource") if path.as_posix() == PRESENTATION else (-1, -1)
        for match in re.finditer(r"\.\s*hunk_line\s*=(?!=|>)", text):
            if not any(fn == "of" and line_owner[0] < start < line_owner[1] and body <= match.start() < end
                       for fn, start, body, end in spans):
                yield f"{path}:{line_of(match.start())}: constructs a Hunk Line identity outside LineOwner.of. Call LineOwner.of(file, line) so gap Lines use File, side, and line number."
        for fn, start, body, end in spans:
            if not (path.as_posix() == PRESENTATION and
                    (fn == "maybeQueueReviewSourceScan" or (fn == "create" and source_scan[0] < start < source_scan[1]))):
                continue
            for match in ALLOCATION.finditer(text, body, end):
                # This constructor retains the Session and takes a lease without allocation.
                if re.fullmatch(r"\.\s*create\s*\(", match.group()) and text[max(body, match.start() - 16):match.start()] == "ScanReviewSource":
                    continue
                yield f"{path}:{line_of(match.start())}: {fn} allocates or stages a cache build at source scan start. Retain the Session and take a ReadLease through ScanReviewSource.create. Do not allocate or stage a cache build here. The scan must queue without an allocation failure."
    for _, allowed, name, _ in CALLS:
        for key in allowed.keys() - seen[name].keys():
            yield f"{key[0]}: {key[1]} no longer calls {name.lower()}. Remove its stale {name} entry from tools/check_tui_boundaries.py."


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("TUI direct imports, projection callers, hold callers, Line identities, and source scan starts pass.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
