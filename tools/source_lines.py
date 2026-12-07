"""Shared Zig source views. The host Zig parser supplies every syntax span."""

from zig_facts import files, for_source, remap


class Lines(list):
    def __init__(self, values, facts):
        super().__init__(values)
        self.facts = facts


class CodeLine(str):
    pass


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
    lines = text.splitlines()
    lines.extend([""] * (len(facts.source.splitlines()) - len(lines)))
    result = []
    for line in lines:
        value = CodeLine(line)
        value.facts = view
        result.append(value)
    return Lines(result, view)


def register_joined(lines, text):
    if not lines or not hasattr(lines[0][1], "facts"):
        return
    facts = lines[0][1].facts
    selected = {number for number, _ in lines}
    edits, offset = [], 0
    for number, line in enumerate(facts.source.splitlines(keepends=True), 1):
        if number not in selected:
            edits.append((offset, offset + len(line), ""))
        offset += len(line)
    if facts.source and not facts.source.endswith("\n"):
        edits.append((len(facts.source), len(facts.source), "\n"))
    remap(facts, text, edits)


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


def production(lines):
    facts = line_facts(lines)
    tests = [(n["span"]["line"], n["span"]["end_line"]) for n in facts.tests]
    for number, line in enumerate(lines, 1):
        if not any(start <= number <= end for start, end in tests):
            yield number, line


def line_facts(lines):
    return getattr(lines, "facts", None) or for_source("\n".join(lines))
