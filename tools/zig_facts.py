"""Load syntax facts from the host Zig parser. No Python syntax parser is used."""

from bisect import bisect_right
import json
import os
from pathlib import Path
from subprocess import TimeoutExpired, run as run_process


def executable():
    path = Path(os.environ.get("BBR_ZIG_FACTS", Path(__file__).resolve().parents[1] / "zig-out/bin/zig_facts"))
    if not path.is_file():
        raise SystemExit("Zig facts tool is missing. Run `zig build zig-facts` or set BBR_ZIG_FACTS.")
    return str(path.resolve())


def run(paths, source=None):
    fix = "Run `zig build zig-facts` to rebuild the host tool, then rerun the check."
    try:
        result = run_process([executable(), *map(str, paths)], input=source, encoding="utf-8", capture_output=True, timeout=120)
    except TimeoutExpired:
        raise SystemExit(f"Zig facts tool timed out after 120 seconds. {fix}") from None
    if result.returncode:
        raise SystemExit(f"Zig facts tool failed: {result.stderr}\n{fix}")
    return json.loads(result.stdout)


class Source(str):
    """A text view that owns its facts instead of sharing a source-cache key."""

    def __new__(cls, facts):
        value = super().__new__(cls, facts.source)
        value.facts = facts
        return value

    def __getitem__(self, key):
        if isinstance(key, slice) and key.step in (None, 1):
            start, end, _ = key.indices(len(self))
            return slice_source(self, start, end)
        return super().__getitem__(key)


class Facts:
    def __init__(self, data, source=None, offset=None, accept=None, raw_cache=None):
        self.data = data
        self.source = str(data["source"] if source is None else source)
        self._cache = {}
        self._raw_cache = {} if raw_cache is None else raw_cache
        self._group_source = None
        self.accept = accept or (lambda node: True)
        if offset is None:
            ends, extras = [], [0]
            byte = 0
            if not data.get("python_offsets"):
                for char in self.source:
                    width = len(char.encode())
                    byte += width
                    if width > 1:
                        ends.append(byte)
                        extras.append(extras[-1] + width - 1)
            self.offset = lambda pos: pos - extras[bisect_right(ends, pos)]
        else:
            self.offset = offset

    def mapped(self, value):
        if isinstance(value, list):
            return [self.mapped(item) for item in value]
        if not isinstance(value, dict):
            return value
        return {key: self.offset(item) if key in ("start", "end") else self.mapped(item)
                for key, item in value.items()}

    def select(self, key=None, *, tag=None):
        cache_key = (key, tag)
        if cache_key not in self._cache:
            if cache_key not in self._raw_cache:
                self._raw_cache[cache_key] = [node for node in self.data["nodes"] if
                                             not node.get("reference_only") and
                                             (key is None or key in node) and (tag is None or node["tag"] == tag)]
            selected = (node for node in self._raw_cache[cache_key] if self.accept(node))
            self._cache[cache_key] = [self.mapped(node) for node in selected]
        return self._cache[cache_key]

    @property
    def nodes(self):
        return self.select()

    @property
    def tests(self):
        return self.select(tag="test_decl")

    @property
    def functions(self):
        return [node for node in self.select("function") if node["function"].get("body") and
                node["function"]["body"]["start"] < node["function"]["body"]["end"]]

    @property
    def tokens(self):
        return self.mapped([token for token in self.data["tokens"] if self.accept(token)])

    @property
    def groups(self):
        if "groups" not in self._cache:
            if self._group_source is None:
                self._cache["groups"] = {self.offset(g["start"]): self.offset(g["end"]) for g in self.data["groups"]}
            else:
                parent, offset, kept = self._group_source
                self._cache["groups"] = {offset(start): offset(end) for start, end in parent.groups.items() if kept(start, end)}
        return self._cache["groups"]

    @property
    def by_id(self):
        return {node["id"]: node for node in self.nodes}

    def text(self, node):
        span = node.get("span", node)
        return self.source[span["start"]:span["end"]]

    def ref(self, index):
        if "by_id" not in self._raw_cache:
            self._raw_cache["by_id"] = {node["id"]: node for node in self.data["nodes"]}
        return self.mapped(self._raw_cache["by_id"][index])

    def unwrap(self, node):
        while node is not None and node["tag"] == "grouped_expression":
            node = self.ref(node["lhs"])
        return node


_files = {}
_texts = {}


def files(root, sources):
    paths = []
    for source in sources:
        path = root / source
        if not path.exists():
            raise SystemExit(f"Zig source path is missing: {path}. Restore the path or fix the check's source list.")
        paths.extend(sorted(path.rglob("*.zig")) if path.is_dir() else [path])
    stale = []
    stamps = {}
    for path in paths:
        stat = path.stat()
        key = (stat.st_mtime_ns, stat.st_size)
        if path.resolve() not in _files or _files[path.resolve()][0] != key:
            stale.append(path)
            stamps[path.resolve()] = key
    if stale:
        for data in run(stale):
            path = Path(data["path"])
            facts = Facts(data)
            if data["parse_errors"]:
                raise SystemExit(f"{path}:{data['parse_error_line']}: Zig parse failed. Fix the source syntax and rerun the check.")
            _files[path.resolve()] = (stamps[path.resolve()], facts)
            _texts[facts.source] = facts
    for path in paths:
        yield path.relative_to(root), _files[path.resolve()][1]


def _shift(value, amount, id_offset=0):
    if isinstance(value, list):
        return [_shift(item, amount, id_offset) for item in value]
    if not isinstance(value, dict):
        return value
    result = {}
    for key, item in value.items():
        if key in ("start", "end"):
            result[key] = max(0, item + amount)
        elif key in ("id", "node", "lhs", "rhs", "init", "type", "operand", "body", "condition", "then", "otherwise") and isinstance(item, int):
            result[key] = item + id_offset
        elif key in ("args", "prongs", "items") and isinstance(item, list):
            result[key] = [ref + id_offset for ref in item]
        else:
            result[key] = _shift(item, amount, id_offset)
    return result


def with_fragment(facts):
    """Old fixtures include statements without a containing function.

    Parse those statements as a Zig block, then map the AST back to the file.
    The normal AST still owns all valid declarations and tokenizer facts.
    """
    prefix = "fn __facts_fragment() void {"
    fragment = Facts(run(["-"], prefix + facts.source + "\n}")[0])
    wrapped = fragment.nodes
    offset = max(facts.by_id, default=0) + 1
    seen = {(n["tag"], n["span"]["start"], n["span"]["end"]) for n in facts.nodes}
    additions = []
    for node in wrapped:
        span = node["span"]
        if span["start"] < len(prefix) or span["end"] > len(prefix) + len(facts.source):
            continue
        node = _shift(node, -len(prefix), offset)
        if node.get("owner_fn") == "__facts_fragment":
            node.pop("owner_fn")
        if node.get("block", {}).get("start") == 0:
            node.pop("block")
        key = (node["tag"], node["span"]["start"], node["span"]["end"])
        if key not in seen:
            additions.append(node)
    # Keep duplicate referenced nodes from the fragment AST so its IDs remain valid.
    data = dict(facts.data, nodes=facts.nodes + additions, tokens=facts.tokens,
                groups=[dict(start=start, end=end) for start, end in facts.groups.items()], python_offsets=True)
    referenced = {n["id"] for n in additions}
    for node in wrapped:
        shifted = _shift(node, -len(prefix), offset)
        if shifted["id"] not in referenced and node["span"]["start"] >= len(prefix):
            shifted["reference_only"] = True
            data["nodes"].append(shifted)
    return Facts(data)


def for_source(source):
    if isinstance(source, Source):
        return source.facts
    if source not in _texts:
        facts = Facts(run(["-"], source)[0])
        _texts[source] = with_fragment(facts) if facts.data["parse_errors"] else facts
    return _texts[source]


def remap(facts, source, edits, *, removed=()):
    """Register a masked view with the original AST and adjusted byte offsets."""
    if not edits and not removed and source == facts.source:
        return facts
    starts = [start for start, _, _ in edits]
    deltas = [0]
    for start, end, replacement in edits:
        deltas.append(deltas[-1] + len(replacement) - (end - start))

    def offset(pos):
        i = bisect_right(starts, pos)
        if i and pos < edits[i - 1][1]:
            start, _, replacement = edits[i - 1]
            return start + deltas[i - 1] + min(pos - start, len(replacement))
        return pos + deltas[i]

    # Merge the removed spans once, so a containment test is one binary search.
    merged = []
    for a, b in sorted(removed):
        if merged and a < merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], b)
        else:
            merged.append([a, b])
    merged_starts = [a for a, _ in merged]

    def kept(start, end):
        i = bisect_right(merged_starts, start)
        return not (i and end <= merged[i - 1][1])

    view = Facts(
        facts.data, source, lambda pos: offset(facts.offset(pos)),
        lambda node: facts.accept(node) and kept(facts.offset(node["span"]["start"]), facts.offset(node["span"]["end"])),
        facts._raw_cache,
    )
    view._group_source = (facts, offset, kept)
    return view


def slice_source(source, start, end=None):
    facts = for_source(source)
    if end is None:
        end = len(source)
    text = str.__getitem__(source, slice(start, end))
    view = Facts(
        facts.data, text, lambda pos: facts.offset(pos) - start,
        lambda node: facts.accept(node) and start <= facts.offset(node["span"]["start"])
        and facts.offset(node["span"]["end"]) <= end,
        facts._raw_cache,
    )
    view._group_source = (facts, lambda pos: pos - start, lambda a, b: start <= a < b <= end)
    return Source(view)
