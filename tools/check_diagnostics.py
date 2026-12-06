#!/usr/bin/env python3

from pathlib import Path
import re
import sys
from typing import Callable, NamedTuple

import count_baseline
from source_lines import zig_files


SQLITE_RESULT = re.compile(r"\bc\.sqlite3_(?:exec|prepare_v2|step|reset|finalize|bind_\w+)\s*\(")
STANDARD_LOG = re.compile(r"\bstd\s*\.\s*log\s*\.")
# `|name|` may start on the next line.
CAUSE_DROP = re.compile(r"\bcatch\b(?!\s*\|\s*[A-Za-z_]\w*\s*\|)")
CATCH_CAPTURE = re.compile(r"\bcatch\s*\|\s*([A-Za-z_]\w*)\s*\|")
CATCH_BASELINE = "tools/diagnostic_catch_baseline.txt"
# An `errdefer |err|` runs only on an error return, so a record in it always propagates the error.
RECORDING_HANDLER = re.compile(r"\b(?:catch|errdefer)\s*\|\s*([A-Za-z_]\w*)\s*\|")
NESTED_CATCH = re.compile(r"\bcatch\b(?:\s*\|\s*[A-Za-z_]\w*\s*\|)?")
# exitFailure also records, but it never returns.
RECORD = re.compile(r"(?:\.\s*(?:failure|record)|\breportFailure)\s*\(")
RECORD_BASELINE = "tools/diagnostic_record_baseline.txt"
RETURN = re.compile(r"\breturn\b")
NO_NEW_ERROR = re.compile(r"(?:\.|-?\d|(?:null|true|false|undefined|try)\b|error\.Reported\b|(?!(?:if|switch)\b)[A-Za-z_][\w.]*\s*\()")
# A SQLite result call must be the first argument of a `native` call on any receiver.
NATIVE_WRAPPER = re.compile(r"\b\w+(?:\s*\.\s*\w+)*\s*\.\s*native\s*\(\s*$")
# The client returns each error through `noted`, so its record never takes stale evidence.
CLIENT = "src/bitbucket/client.zig"
# A test helper outside a `test` block returns a testing error, which no boundary records.
CLIENT_ERROR = re.compile(r"\berror\s*\.\s*(?!Test)\w+")
OPENS = "([{"
CLOSES = ")]}"


def production(lines):
    depth = 0
    test_depth = None
    for number, line in enumerate(lines, 1):
        if test_depth is None and re.match(r"\s*test\b", line):
            test_depth = depth
        if test_depth is None:
            yield number, line
        depth += line.count("{") - line.count("}")
        if test_depth is not None and depth <= test_depth:
            test_depth = None


def unnoted_client_returns(lines):
    """The line of each returned error outside the error argument of `noted`."""
    text, line_of = joined(lines)
    for returned in RETURN.finditer(text):
        start = returned.end()
        end = handler_end(text, start)
        expression = text[start:end]
        noted_arguments = set()
        for call in re.finditer(r"\bnoted\s*\(", expression):
            depth = 0
            for index in range(call.end(), len(expression)):
                char = expression[index]
                if char in OPENS:
                    depth += 1
                elif char in CLOSES:
                    if depth == 0:
                        break
                    depth -= 1
                elif char == "," and depth == 0:
                    argument = re.match(r"\s*(error\s*\.\s*\w+)\s*(?=,)", expression[index + 1:])
                    if argument:
                        noted_arguments.add(index + 1 + argument.start(1))
                    break
        for found in CLIENT_ERROR.finditer(expression):
            if re.match(r"(?:\s*,\s*error\s*\.\s*\w+)*\s*,?\s*=>", expression[found.end():]):
                continue
            if found.start() not in noted_arguments:
                yield line_of(start + found.start())


def unwrapped_sqlite_results(lines):
    """The line numbers of SQLite result calls that are not the first argument of a `native` call.

    The check reads the production code as one text, so a wrapper that opens on an
    earlier line still counts, and an unrelated `native` call on the same line does not.
    """
    text, line_of = joined(lines)
    for match in SQLITE_RESULT.finditer(text):
        if NATIVE_WRAPPER.search(text[: match.start()]):
            continue
        yield line_of(match.start())


def joined(lines):
    """The `(number, line)` pairs as one text, and a function from an offset in it to its line number."""
    numbers = []
    text = ""
    for number, line in lines:
        numbers.append((len(text), number))
        text += line + "\n"
    return text, lambda offset: max(number for start, number in numbers if start <= offset)


def handler_end(text, start):
    """The index after the handler that begins at `start`."""
    depth = 0
    index = start
    block = text[start:].lstrip().startswith("{")
    while index < len(text):
        char = text[index]
        if char in OPENS:
            depth += 1
        elif char in CLOSES:
            if depth == 0:
                return index
            depth -= 1
            if depth == 0 and block:
                return index + 1
        elif char in ";," and depth == 0:
            return index
        index += 1
    return index


def switch_spans(handler, name):
    """The `(start, end)` of the body of each `switch (name) { ... }` in `handler`."""
    pattern = re.compile(r"\bswitch\s*\(\s*" + re.escape(name) + r"\s*\)\s*\{")
    for match in pattern.finditer(handler):
        depth = 1
        index = match.end()
        while index < len(handler) and depth:
            depth += handler[index] in OPENS
            depth -= handler[index] in CLOSES
            index += 1
        if depth == 0:
            yield match.end(), index - 1


def prongs(body):
    depth = 0
    start = 0
    for index, char in enumerate(body):
        if char in OPENS:
            depth += 1
        elif char in CLOSES:
            depth -= 1
        elif char == "," and depth == 0:
            yield body[start:index]
            start = index + 1
    yield body[start:]


def cause_drops(lines):
    """Each catch that drops its cause, as `(line, kind)`.

    The scan reads the lines as one text, so a handler on the next line stays
    inside the catch.
    """

    def else_drops(body, name):
        for prong in prongs(body):
            head, arrow, rest = prong.partition("=>")
            if not arrow or head.strip() != "else":
                continue
            payload = re.match(r"\s*\|\s*(\w+)\s*\|", rest)
            names = {name}
            used = rest
            if payload:
                names.add(payload[1])
                used = rest[payload.end() :]
            for item in names:
                used = re.sub(r"\b_\s*=\s*" + re.escape(item) + r"\s*;", "", used)
            if not any(re.search(r"\b" + re.escape(item) + r"\b", used) for item in names):
                return True
        return False

    text, line_of = joined(lines)
    for match in CAUSE_DROP.finditer(text):
        yield line_of(match.start()), "uncaptured"
    for match in CATCH_CAPTURE.finditer(text):
        name = match[1]
        handler = text[match.end() : handler_end(text, match.end())]
        if re.search(r"\b_\s*=\s*" + re.escape(name) + r"\s*;", handler):
            yield line_of(match.start()), "discarded"
        else:
            for start, end in switch_spans(handler, name):
                if not else_drops(handler[start:end], name):
                    continue
                outside = handler[:start] + handler[end:]
                outside = re.sub(r"\bswitch\s*\(\s*" + re.escape(name) + r"\s*\)", "", outside)
                if re.search(r"\b" + re.escape(name) + r"\b", outside) is None:
                    yield line_of(match.start()), "unchecked_else"
                    break


def returns_error(code):
    """Whether a `return` in `code` can return an error.

    `return;`, a literal, `null`, a function call, `try`, and `error.Reported` return no
    new error. Any other operand, such as the capture, `error.X`, `@as(T, err)`, an
    `if` or a `switch`, or a variable that holds an error, can.
    """
    for match in RETURN.finditer(code):
        operand = code[match.end() : handler_end(code, match.end())].strip()
        if operand and not NO_NEW_ERROR.match(operand):
            return True
    return False


def recorded_returns(lines):
    """The line of each handler that records a failure and then returns an error.

    A handler is the code after `catch |err|` or `errdefer |err|`. The scan leaves out
    the handlers of catches nested inside it, because those concern another failure.
    In a `switch (err)`, a prong that records and another prong that returns are not a
    record before a return. A record in an `errdefer` always comes before the return.
    """
    text, line_of = joined(lines)
    helpers = recording_helpers(text)
    for match in RECORDING_HANDLER.finditer(text):
        record = RECORD
        if helpers:
            record = re.compile(
                RECORD.pattern + r"|\b(?:" + "|".join(map(re.escape, helpers))
                + r")\s*\([^;{}]*\b" + re.escape(match[1]) + r"\b[^;{}]*\)"
            )
        handler = text[match.end() : handler_end(text, match.end())]
        own = ""
        index = 0
        for nested in NESTED_CATCH.finditer(handler):
            if nested.start() >= index:
                own += handler[index : nested.start()]
                index = handler_end(handler, nested.end())
        own += handler[index:]
        if match[0].startswith("errdefer"):
            if record.search(own):
                yield line_of(match.start())
            continue
        spans = []
        for start, end in switch_spans(own, match[1]):
            if not spans or start >= spans[-1][1]:
                spans.append((start, end))
        shared = own
        for start, end in reversed(spans):
            shared = shared[:start] + " " * (end - start) + shared[end:]
        units = [shared[:start] + prong + shared[end:] for start, end in spans for prong in prongs(own[start:end])] or [shared]
        if any(returns_error(unit[found.end():]) for unit in units for found in record.finditer(unit)):
            yield line_of(match.start())


def recording_helpers(text):
    helpers = {}
    for declaration in re.finditer(r"\bfn\s+(\w+)\s*\(", text):
        end = declaration.end()
        depth = 1
        while end < len(text) and depth:
            depth += text[end] in OPENS
            depth -= text[end] in CLOSES
            end += 1
        signature = re.match(r"\s*void\s*\{", text[end:])
        if signature:
            start = end + signature.end() - 1
            helpers[declaration[1]] = text[start:handler_end(text, start)]
    record = RECORD
    pending = dict(helpers)
    while pending:
        found = [name for name, body in pending.items() if record.search(body)]
        if not found:
            break
        record = re.compile(record.pattern + r"|\b(?:" + "|".join(map(re.escape, found)) + r")\s*\(")
        for name in found:
            del pending[name]
    return set(helpers) - set(pending)


OOM_SOURCES = "src/tui/"
# The worker boundary file, the only maker of a RecordedFailure.
RUNTIME = "src/tui/presentation_runtime.zig"
# The file that declares RecordedFailure.
PRESENTATION = "src/tui/presentation.zig"
TOKEN = re.compile(r"\bRecordedFailure\b")
# A write of the seal. A read, as in `recorded.seal == .sealed`, makes no token.
SEAL = re.compile(r"\.\s*seal\s*=(?!=)")
SEALER_CALL = re.compile(r"\b" + "sealRecordedFailure" + r"\s*\(|\bpub\s+fn\s+sealRecordedFailure\b")
SEALER = "sealRecordedFailure"
# The type of a field or a parameter: a name and a colon right after `(`, `,`,
# `{`, or a line start, so not a `const` or `var` declaration.
TOKEN_ANNOTATION = re.compile(r"(?:^|[(,{\n])\s*\w+\s*:\s*\??\s*(?:\w+\s*\.\s*)*$")
# A write of a token field with another value than `null` or a new seal, such
# as `undefined` or a copy of another token.
TOKEN_FIELD_WRITE = re.compile(r"\.\s*recorded\s*=(?!=)(?!\s*(?:null\b|" + SEALER + r"\s*\())")
DISCARDED_RECORD = re.compile(r"\b_\s*=\s*(?:\w+\s*\.\s*)*recordFailures\s*\(")
FORGED_TOKEN_FIX = (
    "A RecordedFailure proves that the worker boundary recorded a failure. Only sealRecordedFailure in "
    f"{RUNTIME} makes one, once, in recordFailures after it records the evidence. Name the type only "
    "as the parameter of showWorkerFailure or as a recorded field with no default other than null. "
    "Write a recorded field only with null, and take the token from the completion."
)
DISCARDED_RECORD_FIX = (
    "recordFailures returns the input with its RecordedFailure. Dispatch or post that input, "
    "not the one you passed in. Only an External Edit completion, which carries no token, can discard it."
)
# A call of the worker-boundary marker. Its declaration has no `.` before the name.
WORKER_MARKER = re.compile(r"\.\s*showWorkerFailure\s*\(")
# The token argument of a marker call: a plain name, not `undefined`.
TOKEN_ARGUMENT = re.compile(r"\s*([A-Za-z_]\w*)\s*,")


def token_bound(text, start, end, name):
    """Whether `name` holds a token of a completion at the call at `end`.

    The function binds it as `if (x.recorded) |name|`, and the call is in that
    branch. Or it binds it as `const name = x.recorded orelse return`, also
    with `break`, `continue`, or a block that ends in one of them, and the
    call is in the same block or a nested one. Zig forbids a shadowing name in
    that scope. Any other value, such as an `undefined` local, proves nothing.
    """
    name = re.escape(name)
    for capture in re.finditer(r"\bif\s*\(\s*[\w.]+\s*\.\s*recorded\s*\)\s*\|\s*" + name + r"\s*\|\s*", text[:end]):
        if capture.start() < start:
            continue
        branch = capture.end()
        branch_end = group_end(text, branch) if text.startswith("{", branch) else text.find(";", branch)
        if branch < end < branch_end:
            return True
    for binding in re.finditer(r"\bconst\s+" + name + r"\s*=\s*[\w.]+\s*\.\s*recorded\s+orelse\s*", text[:end]):
        if binding.start() < start:
            continue
        rest = binding.end()
        if text.startswith("{", rest):
            if not re.search(r"\b(?:return|break|continue)\b[^;{}]*;\s*\}$", text[rest : group_end(text, rest)]):
                continue
        elif not re.match(r"(?:return|break|continue)\b", text[rest:]):
            continue
        depth = 0
        for char in text[rest:end]:
            depth += char in OPENS
            depth -= char in CLOSES
            if depth < 0:
                break
        else:
            return True
    return False


OOM_SITE = re.compile(r"(?:\b(?:\w+\s*\.\s*)*[A-Z]\w*\s*|(?<![\w.]))\.\s*out_of_memory\b")
# The rest of a prong pattern list after one of its names, up to its `=>`.
PRONG_PATTERN_REST = re.compile(r"(?:\s*,\s*(?:\w+\s*)?(?:\.\s*\w+)+)*\s*,?\s*=>")
# A worker stores its Failure as `evidence`, and the worker boundary records it.
OOM_RECORD = re.compile(RECORD.pattern + r"|\bevidence\s*=\s*[\w.]*\bFailure\s*\.\s*capture\s*\(")
# Text before a record call that runs it every time its block or prong runs. A
# bracket group of the receiver is `()`, as in `diagnostic.withLeaf().` or `items().`.
PLAIN_PREFIX = re.compile(
    r"\s*(?:return\s+|_\s*=\s*|(?:(?:const|var)\s+)?[\w.]+\s*(?::[^=;]*)?=\s*)?"
    r"(?:(?!(?:if|while|for|switch)\b)[\w.]+(?:\(\)[\w.]*)*(?:\s*\.\s*)?)?$"
)
BRACKET_GROUP = re.compile(r"\([^()\[\]]*\)|\[[^()\[\]]*\]")
OOM_FIX = (
    "Call failAction(operation, phase, err, @src()) for an Action that fails at once, failDroppedInput(err, @src()) "
    "for a dropped user input, failMaintenance(step, operation, err, @src()) for maintenance work, "
    "or reportFailure(operation, phase, err, @src()) before another message. "
    "A completion handler shows a failure that a worker boundary recorded through showWorkerFailure and its RecordedFailure."
)


def group_end(text, start):
    """The index after the bracket group that opens at `start`."""
    depth = 0
    for index in range(start, len(text)):
        depth += text[index] in OPENS
        depth -= text[index] in CLOSES
        if depth == 0:
            return index + 1
    return len(text)


def function_bodies(text):
    """`(name, body_start, body_end, return_type, parameters)` of each function, with `body_start` at its `{`.

    A `struct`, `enum`, `union`, `opaque`, or `error` set in the return type is
    not the body.
    """
    for declaration in re.finditer(r"\bfn\s+(\w+)\s*\(", text):
        end = group_end(text, declaration.end() - 1)
        start = end
        while True:
            brace = re.compile(r"[;{]").search(text, start)
            if brace is None or brace[0] == ";":
                break
            if re.search(r"\b(?:struct|enum|union|opaque|error)\s*(?:\([^()]*\))?\s*$", text[end : brace.start()]):
                start = group_end(text, brace.start())
                continue
            yield declaration[1], brace.start(), group_end(text, brace.start()), text[end : brace.start()], text[declaration.end() : end - 1]
            break


def covers(text, record, site, statement_only):
    """Whether `site` is after `record` in the block or prong of `record`.

    A depth-0 `,` ends a prong, and a close below depth 0 ends the block. A
    record that runs only when its statement takes a branch covers the rest of
    that branch only.
    """
    depth = 0
    for index in range(record, site):
        char = text[index]
        if char in OPENS:
            depth += 1
        elif char in CLOSES:
            depth -= 1
            if depth < 0:
                return False
        elif depth == 0 and char == ",":
            return False
        elif depth == 0 and statement_only and (char == ";" or re.match(r"\Welse\W", text[index - 1 : index + 5])):
            return False
    return True


def statement_start(text, position, floor):
    """The index after the last `;`, `{`, `}`, `,`, or `=>` before `position`."""
    index = max(text.rfind(mark, floor, position) for mark in (";", "{", "}", ","))
    arrow = text.rfind("=>", floor, position)
    return max(index + 1, arrow + 2 if arrow >= 0 else floor)


def prong_head(body):
    """The pattern list of the last prong in `body`, a `switch` body up to a point in that prong.

    The list starts after the value of the prong before it. A block value can
    end without a `,`.
    """
    depth = 0
    arrows = []
    for index, char in enumerate(body):
        depth += char in OPENS
        depth -= char in CLOSES
        if depth == 0 and body.startswith("=>", index):
            arrows.append(index)
    if not arrows:
        return ""
    if len(arrows) == 1:
        return body[: arrows[0]]
    value = body[arrows[-2] + 2 : arrows[-1]]
    stripped = value.lstrip()
    if stripped.startswith("{"):
        return stripped[group_end(stripped, 0) :]
    return ",".join(list(prongs(value))[1:])


def prong_pattern(text, match):
    """Whether the `.out_of_memory` of `match` is a name in a prong pattern list, such as `.out_of_memory => {`.

    A name of a pattern list follows the `{` of its `switch`, a `,`, or the `}`
    of a block prong. A value after `=>` or `else` is not a name.
    """
    index = match.start() - 1
    while index >= 0 and text[index].isspace():
        index -= 1
    return index >= 0 and text[index] in "{}," and PRONG_PATTERN_REST.match(text, match.end()) is not None


def out_of_memory_prong_switch(text, position, floor):
    """The start and the end of the `switch` when `position` is in a prong that names `error.OutOfMemory`.

    The prong is the expression after its `=>`, or the block there.
    """
    depth = 0
    for index in range(position - 1, floor, -1):
        char = text[index]
        if char in CLOSES:
            depth += 1
        elif char in OPENS:
            if depth:
                depth -= 1
                continue
            if char == "{" and re.search(r"=>\s*$", text[floor:index]):
                continue
            head = re.search(r"\bswitch\s*\([^{};]*\)\s*$", text[floor:index])
            if char != "{" or head is None:
                return None
            if not re.search(r"\berror\s*\.\s*OutOfMemory\b", prong_head(text[index + 1 : position])):
                return None
            return floor + head.start(), group_end(text, index)
    return None


def one_statement(body):
    """Whether `body` is one statement with no block, such as `self.showError(.out_of_memory);`."""
    return "{" not in body and body.count(";") == 1 and body.rstrip().endswith(";")


def on_branch(text, position, floor):
    """Whether the call at `position` runs only when its statement takes a branch, as after `if (on)`.

    A chain can break the line before the `.` of the call, as in `self.diagnostic\\n.failure(`.
    """
    prefix = text[statement_start(text, position, floor) : position]
    if text.startswith(".", position):
        prefix = prefix.rstrip()
    while BRACKET_GROUP.search(prefix):
        prefix = BRACKET_GROUP.sub("\0", prefix)
    return PLAIN_PREFIX.fullmatch(prefix.replace("\0", "()")) is None


def oom_recording_helpers(text, functions, record):
    """The void functions that take an `anyerror` cause and record on every path, such as failDroppedInput.

    A record covers the end of the body by the rule of `covers`, and no
    `return` comes before it. A name with more than one declaration is a
    helper only when each declaration records.
    """
    helpers = set()
    while True:
        pattern = record
        if helpers:
            pattern = re.compile(record.pattern + r"|\b(?:" + "|".join(sorted(helpers)) + r")\s*\(")
        records = {}
        for name, start, end, returned, parameters in functions:
            cause = re.search(r":\s*anyerror\b", parameters)
            records[name] = records.get(name, True) and bool(returned.strip() == "void" and cause and any(
                not re.search(r"\breturn\b", text[start + 1 : match.start()])
                and covers(text, match.start(), end - 1, on_branch(text, match.start(), start))
                for match in pattern.finditer(text, start + 1, end)
            ))
        found = {name for name, recorded in records.items() if recorded}
        if found <= helpers:
            return pattern
        helpers |= found


def bare_out_of_memory(text):
    """The offset and the function of each site that shows `out_of_memory` without a record.

    A site is an `.out_of_memory` value, or a use of a wrapper. A wrapper is a
    function with a bare site that returns an ActionError, or whose body is one
    statement with no block, and that the file uses. A wrapper body is not a
    site, so each use of it counts once. A record covers a later site in its block or prong. A record
    in an `error.OutOfMemory` prong covers the sites after its switch.
    """
    functions = list(function_bodies(text))

    def owner(position):
        inside = [function for function in functions if function[1] < position < function[2]]
        return max(inside, key=lambda function: function[1]) if inside else None

    def declared(position):
        return re.search(r"\bfn\s+$", text[max(0, position - 8) : position]) is not None

    record = oom_recording_helpers(text, functions, OOM_RECORD)
    # The RecordedFailure argument of showWorkerFailure proves the record. An
    # `undefined` or computed argument proves nothing.
    worker_failures = []
    for match in WORKER_MARKER.finditer(text):
        argument = TOKEN_ARGUMENT.match(text, match.end())
        function = owner(match.start())
        if argument and function and token_bound(text, function[1], match.start(), argument[1]):
            worker_failures.append((match.end() - 1, group_end(text, match.end() - 1)))
    starts = []
    for match in record.finditer(text):
        function = owner(match.start())
        if function is None or declared(match.start()):
            continue
        branch = on_branch(text, match.start(), function[1])
        starts.append((function[1], match.start(), match.start(), branch))
        switch = None if branch else out_of_memory_prong_switch(text, match.start(), function[1])
        if switch is not None:
            starts.append((function[1], switch[0], switch[1], on_branch(text, switch[0], function[1])))

    def recorded(position, function):
        return any(
            body == function[1] and after <= position and covers(text, start, position, branch)
            for body, start, after, branch in starts
        )

    def bare(pattern):
        for match in pattern.finditer(text):
            if prong_pattern(text, match):
                continue
            function = owner(match.start())
            statement = text[max(text.rfind(mark, 0, match.start()) for mark in ";{}") : match.start()]
            if any(start < match.start() < end for start, end in worker_failures):
                continue
            if function and not declared(match.start()) and not re.search(r"\btesting\s*\.", statement) and not recorded(match.start(), function):
                yield match.start(), function

    wrappers = set()
    while True:
        site = OOM_SITE.pattern
        if wrappers:
            site += r"|(?<!\w)(?:" + "|".join(sorted(wrappers)) + r")\b(?!\s*:)"
        sites = list(bare(re.compile(site)))
        found = {
            function[0]
            for position, function in sites
            if re.search(r"\bActionError\b", function[3]) or one_statement(text[function[1] + 1 : function[2] - 1])
            if len(re.findall(r"(?<!\w)" + function[0] + r"\b(?!\s*:)", text)) > 1
        }
        if found <= wrappers:
            return [(position, function[0]) for position, function in sites if function[0] not in wrappers]
        wrappers |= found


def bare_out_of_memory_sites(root):
    """Each site that shows `out_of_memory` without a record, and each misplaced worker-boundary marker."""
    for path, lines in zig_files(root, ("src",), literals=False):
        if not path.as_posix().startswith(OOM_SOURCES):
            continue
        text, line_of = joined(production(lines))
        for position, function in bare_out_of_memory(text):
            yield f"{path}:{line_of(position)}: {function} shows out_of_memory without a record. {OOM_FIX}"


def token_mention_allowed(path, text, match):
    """Whether this mention of RecordedFailure cannot make a token.

    The declaration, the return type of the sealer, the parameter of
    `showWorkerFailure`, and a `recorded` field with no default other than
    `null` are allowed. A parameter of another function could take
    `undefined` from its caller.
    """
    prefix = text[max(0, match.start() - 200) : match.start()]
    suffix = text[match.end() :]
    if path.as_posix() == PRESENTATION and re.search(r"\bconst\s+$", prefix) and re.match(r"\s*=\s*struct\b", suffix):
        return True
    if path.as_posix() == RUNTIME and re.search(r"\bfn\s+" + SEALER + r"\s*\(\s*\)\s*(?:\w+\s*\.\s*)*$", prefix):
        return True
    annotation = TOKEN_ANNOTATION.search(prefix)
    if not annotation:
        return False
    before = text[: match.start()]
    if before.count("(") > before.count(")"):
        functions = re.findall(r"\bfn\s+(\w+)\s*\(", before)
        return path.as_posix() == PRESENTATION and bool(functions) and functions[-1] == "showWorkerFailure"
    if re.match(r"(?:^|[(,{\n])\s*recorded\s*:", annotation[0]) is None:
        return False
    return not re.match(r"\s*=", suffix) or re.match(r"\s*=\s*null\b", suffix) is not None


def sealer_calls_after_a_record(text):
    """The offsets of the `sealRecordedFailure` calls that are not the one call that a `record` call covers in `recordFailures`.

    The record runs every time its block runs, and the seal is later in that block.
    """
    functions = list(function_bodies(text))
    calls = [match for match in re.finditer(r"\b" + SEALER + r"\s*\(", text) if not re.search(r"\bfn\s+$", text[max(0, match.start() - 8) : match.start()])]
    for match in calls:
        inside = [function for function in functions if function[1] < match.start() < function[2]]
        owner = max(inside, key=lambda function: function[1])[0] if inside else None
        start = max(inside, key=lambda function: function[1])[1] if inside else 0
        recorded = any(
            not on_branch(text, record.start(), start) and covers(text, record.start(), match.start(), False)
            for record in re.finditer(r"(?<![\w.])record\s*\(", text[: match.start()])
            if record.start() > start
        )
        if owner != "recordFailures" or not recorded or len(calls) > 1:
            yield match.start()


def forged_tokens(root):
    """Each line that can make a RecordedFailure outside `sealRecordedFailure`, also in a test."""
    for path, lines in zig_files(root, ("src",), literals=False):
        text, line_of = joined(enumerate(lines, 1))
        functions = list(function_bodies(text))
        found = {line_of(match.start()) for match in TOKEN.finditer(text) if not token_mention_allowed(path, text, match)}
        found.update(line_of(match.start()) for match in TOKEN_FIELD_WRITE.finditer(text))
        if path.as_posix() != RUNTIME:
            found.update(line_of(match.start()) for match in SEALER_CALL.finditer(text))
        else:
            found.update(line_of(match.start()) for match in re.finditer(r"\bpub\s+fn\s+sealRecordedFailure\b", text))
            found.update(line_of(position) for position in sealer_calls_after_a_record(text))
        seals = list(SEAL.finditer(text))
        for match in seals:
            inside = [function for function in functions if function[1] < match.start() < function[2]]
            owner = max(inside, key=lambda function: function[1])[0] if inside else None
            if path.as_posix() != RUNTIME or owner != SEALER or len(seals) > 1:
                found.add(line_of(match.start()))
        for line in sorted(found):
            yield f"{path}:{line}: do not make a RecordedFailure here. {FORGED_TOKEN_FIX}"
        production_text, production_line_of = joined(production(lines))
        for match in DISCARDED_RECORD.finditer(production_text):
            arguments = production_text[match.end() - 1 : group_end(production_text, match.end() - 1)]
            if not re.search(r"\.\s*external_edit_completed\b", arguments):
                yield f"{path}:{production_line_of(match.start())}: do not discard the result of recordFailures. {DISCARDED_RECORD_FIX}"


class Ratchet(NamedTuple):
    baseline: str
    write_flag: str
    scan: Callable
    finding: str
    fix: str
    header: str


RATCHETS = (
    Ratchet(
        CATCH_BASELINE,
        "--write-catch-baseline",
        cause_drops,
        "`catch` sites drop their cause",
        "Name each dropped error in a switch prong with no `else`, or record the cause through a diagnostics.Handle or Presentation.reportFailure. "
        f"For an expected outcome, raise the count in {CATCH_BASELINE} in the same change and say why in the commit.",
        "Production `catch` sites that drop their cause (uncaptured, discarded, or unchecked `else`), per file. tools/check_diagnostics.py fails when a count changes.",
    ),
    Ratchet(
        RECORD_BASELINE,
        "--write-record-baseline",
        recorded_returns,
        "`catch` or `errdefer` handlers record a failure and then return an error",
        "Return `diagnostic.fail(phase, cause, @src())` on the diagnostics.Handle. It records once and returns error.Reported, which callers propagate with `try`. "
        "Otherwise return the error without recording it, so the boundary records it once.",
        "Production `catch` and `errdefer` handlers that record a failure and then return an error, per file. tools/check_diagnostics.py fails when a count changes.",
    ),
)


def counts(root, scan):
    """The number of findings of `scan` in the production code of each Zig file under src/."""
    found = {}
    for path, lines in zig_files(root, ("src",), literals=False):
        count = sum(1 for _ in scan(production(lines)))
        if count:
            found[str(path)] = count
    return found


def ratchet_changes(root, ratchet):
    """A file may not gain a finding, and a removed finding lowers the baseline."""
    baseline = count_baseline.read(root / ratchet.baseline)
    found_counts = counts(root, ratchet.scan)
    for name in sorted(set(baseline) | set(found_counts)):
        allowed = baseline.get(name, 0)
        found = found_counts.get(name, 0)
        if found > allowed:
            yield f"{name}: {found} {ratchet.finding}, {allowed} allowed. {ratchet.fix}"
        elif found < allowed:
            yield f"{name}: {found} {ratchet.finding}, {allowed} allowed. Lower the count in {ratchet.baseline} to {found}."


def violations(root):
    for path, lines in zig_files(root, ("src",), literals=False):
        owner = None
        production_lines = list(production(lines))
        for number, line in production_lines:
            declaration = re.search(r"\bfn\s+(\w+)\s*\(", line)
            if declaration:
                owner = declaration[1]
            if STANDARD_LOG.search(line):
                yield f"{path}:{number}: use a diagnostic Handle or a pure diagnostic Failure, not std.log."
            cli_site = (
                str(path) in ("src/main.zig", "src/completion.zig")
                or str(path).startswith("src/api/")
                or (str(path) == "src/highlight/user_grammar.zig" and owner in ("validateQuery", "failTranslated"))
            )
            if cli_site:
                for call in re.finditer(r"\.\s*fail\s*\(", line):
                    if not line[:call.start()].endswith("bbr.cli_failure"):
                        yield (
                            f"{path}:{number}: use bbr.cli_failure.fail to record the cause, print its message, "
                            "record a failed stderr write once, and return error.Reported."
                        )
            if declaration and declaration[1].endswith("WithDiagnostics") and declaration[1] != "WithDiagnostics":
                base = declaration[1][: -len("WithDiagnostics")]
                yield (
                    f"{path}:{number}: do not add {declaration[1]} beside {base}. "
                    f"Give {base} a required diagnostics.Handle parameter, so no caller can drop it with a silent `.{{}}`."
                )
            if str(path) == "src/main.zig" and re.search(r"\bstd\.process\.exit\s*\(", line) and owner != "exitFailure":
                yield f"{path}:{number}: use exitFailure with the real cause and @src() before an error exit."
        if str(path) == CLIENT:
            for number in unnoted_client_returns(production_lines):
                yield (
                    f"{path}:{number}: return a client error through `noted(diagnostic, error.X, phase, cause)`. "
                    "It notes fresh evidence, so the boundary record does not take the evidence of an earlier failure."
                )
        if str(path) == "src/persist/sqlite_store.zig":
            for number in unwrapped_sqlite_results(production_lines):
                yield f"{path}:{number}: pass the SQLite result through SqliteStore.native before conversion or disposal."
    for ratchet in RATCHETS:
        yield from ratchet_changes(root, ratchet)
    yield from bare_out_of_memory_sites(root)
    yield from forged_tokens(root)
    for path, lines in zig_files(root, ("src",), literals=True):
        for number, line in enumerate(lines, 1):
            if "bbr-submit-response.log" in line:
                yield f"{path}:{number}: remove the unconditional Submission log. Use the opt-in diagnostic Sink."


def main():
    for ratchet in RATCHETS:
        if len(sys.argv) > 1 and sys.argv[1] == ratchet.write_flag:
            root = Path(sys.argv[2]) if len(sys.argv) > 2 else Path(__file__).resolve().parents[1]
            count_baseline.write(root / ratchet.baseline, ratchet.header, counts(root, ratchet.scan))
            return 0
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1]
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    if found:
        return 1
    print("Diagnostic bypass and SQLite result checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
