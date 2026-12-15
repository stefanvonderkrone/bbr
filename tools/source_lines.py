"""Shared Zig source views. The host Zig parser supplies every syntax span."""

from zig_facts import Source, files, for_source, remap


class Lines(list):
    def __init__(self, values, facts):
        super().__init__(values)
        self.facts = facts


class CodeLine(str):
    pass


def physical_lines(text):
    if not text:
        return []
    lines = text.split("\n")
    if text.endswith("\n"):
        lines.pop()
    return lines


def _lines(facts, count=0):
    lines = physical_lines(facts.source)
    lines.extend([""] * (count - len(lines)))
    result = []
    for line in lines:
        value = CodeLine(line)
        value.facts = facts
        result.append(value)
    return Lines(result, facts)


def zig_files(root, sources, *, literals, comments=False):
    for path, facts in files(root, sources):
        yield path, _code(facts, literals=literals, comments=comments)


def zig_code(text):
    return _code(for_source(text), literals=True)


def zig_code_without_literals(text):
    return _code(for_source(text), literals=False)


def _code(facts, *, literals, comments=False):
    if "\r\n" in facts.source:
        edits = [(index, index + 1, "") for index, char in enumerate(facts.source)
                 if char == "\r" and facts.source[index:index + 2] == "\r\n"]
        facts = remap(facts, facts.source.replace("\r\n", "\n"), edits)
    edits = []
    raw = facts.source
    for token in facts.tokens:
        tag, span = token["tag"], token["span"]
        start, end = span["start"], span["end"]
        if tag in ("line_comment", "doc_comment", "container_doc_comment") and not comments:
            while start and raw[start - 1:start] in (" ", "\t"):
                start -= 1
            edits.append((start, end, ""))
        elif not literals and tag in ("string_literal", "char_literal", "multiline_string_literal_line"):
            replacement = {"string_literal": '""', "char_literal": "''", "multiline_string_literal_line": "\\\\"}[tag]
            replacement += "\n" * raw[start:end].count("\n")
            edits.append((start, end, replacement))
    edits.sort()
    pieces, previous = [], 0
    for start, end, replacement in edits:
        pieces.extend((raw[previous:start], replacement))
        previous = end
    pieces.append(raw[previous:])
    text = "".join(pieces)
    view = remap(facts, text, edits)
    return _lines(view, len(physical_lines(facts.source)))


def register_joined(lines, text):
    if not lines or not hasattr(lines[0][1], "facts"):
        return Source(for_source(text))
    facts = lines[0][1].facts
    selected = {number for number, _ in lines}
    edits, offset = [], 0
    raw_lines = physical_lines(facts.source)
    for number, line in enumerate(raw_lines, 1):
        size = len(line) + (number < len(raw_lines) or facts.source.endswith("\n"))
        if number not in selected:
            edits.append((offset, offset + size, ""))
        offset += size
    if facts.source and not facts.source.endswith("\n") and len(raw_lines) in selected:
        edits.append((len(facts.source), len(facts.source), "\n"))
    return Source(remap(facts, text, edits, removed=[(a, b) for a, b, _ in edits if a < b]))


def group_end(source, start):
    return for_source(source).groups.get(start, len(source))


def function_bodies(text):
    facts = for_source(text)
    for node in facts.functions:
        fn = node["function"]
        body = fn["body"]
        params = fn["parameters"]
        returned = fn.get("returns")
        yield (fn["name"], body["start"], body["end"],
               text[returned["start"]:returned["end"]] if returned else "",
               text[params["start"]:params["end"]])


def production_code(lines):
    """Mask test declarations, but keep production text on mixed lines."""
    facts = line_facts(lines)
    ranges = []
    for node in sorted(facts.tests, key=lambda node: (node["span"]["start"], -node["span"]["end"])):
        start, end = node["span"]["start"], node["span"]["end"]
        if ranges and start <= ranges[-1][1]:
            ranges[-1] = ranges[-1][0], max(end, ranges[-1][1])
        else:
            ranges.append((start, end))
    if not ranges:
        return lines
    edits, parts, previous = [], [], 0
    for start, end in ranges:
        replacement = "".join("\n" if char == "\n" else " " for char in facts.source[start:end])
        edits.append((start, end, replacement))
        parts.extend((facts.source[previous:start], replacement))
        previous = end
    parts.append(facts.source[previous:])
    return _lines(remap(facts, "".join(parts), edits, removed=ranges), len(lines))


def production(lines):
    yield from enumerate(production_code(lines), 1)


def line_facts(lines):
    return getattr(lines, "facts", None) or for_source("\n".join(lines))
