#!/usr/bin/env python3
"""Require inclusive byte limits because reader limits reject equality.

A file whose size equals the advertised maximum must still be readable.
Pass one more byte to the reader's exclusive limit.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files
from source_lines import block_end, test_blocks
from check_diagnostics import function_bodies


PLUS_ONE = re.compile(r"(.+?)(?<![+|%])\+\s*1", re.DOTALL)
# Only an overflow guard may branch: `if (n == std.math.maxInt(usize)) n else n + 1`.
GUARDED = re.compile(r"if\s*\(\s*([\w.]+)\s*==\s*std\s*\.\s*math\s*\.\s*maxInt\s*\(\s*usize\s*\)\s*\)\s*\1\s*else\s*\1\s*\+\s*1")


def inclusive(expression):
    """Whether the limit is the whole expression plus 1, or the maxInt guard of it."""
    expression = expression.strip()
    if GUARDED.fullmatch(expression):
        return True
    match = PLUS_ONE.fullmatch(expression)
    if not match:
        return False
    # Hide grouped operands before checking operators with lower precedence than +.
    operand = match[1]
    top = ""
    index = 0
    while index < len(operand):
        if operand[index] in "([{":
            opening = operand[index]
            index = block_end(operand, index, opening, {"(": ")", "[": "]", "{": "}"}[opening])
            top += "x"
        else:
            top += operand[index]
            index += 1
    return not re.search(r"\b(?:if|else|orelse|catch|and|or)\b|[<>=|^&;]", top)


def initializer(source, start):
    """Read through grouped expressions to the declaration's terminating semicolon."""
    index = start
    while index < len(source):
        if source[index] == ";":
            break
        if source[index] in "([{":
            opening = source[index]
            index = block_end(source, index, opening, {"(": ")", "[": "]", "{": "}"}[opening])
        else:
            index += 1
    return source[start:index]


def named_limit(source, position, name):
    """Resolve the declaration that the read sees: a local `const`, else a container-level one.

    A parameter shadows a container-level `const` and has no proven increment.
    """
    functions = list(function_bodies(source))
    owner = next((fn for fn in reversed(functions) if fn[1] < position < fn[2]), None)
    if owner is None:
        return container_limit(source, functions, name)
    scopes = [{}]
    before = source[owner[1] + 1:position]
    pattern = r"[{}]|\bconst\s+(\w+)\s*(?::[^=;{}]+)?=\s*"
    for token in re.finditer(pattern, before):
        if token[0] == "{":
            scopes.append({})
        elif token[0] == "}":
            scopes.pop()
        else:
            scopes[-1][token[1]] = initializer(before, token.end())
    local = next((scope[name] for scope in reversed(scopes) if name in scope), None)
    if local is not None:
        return local
    # A parameter has no proven increment. An unresolved name also fails.
    if re.search(rf"\b{re.escape(name)}\s*:", owner[4]):
        return ""
    return container_limit(source, functions, name)


def container_limit(source, functions, name):
    """The value of a `const` outside every function body, or "" when none exists."""
    for declaration in re.finditer(rf"\bconst\s+{re.escape(name)}\s*(?::[^=;{{}}]+)?=\s*", source):
        if not any(start < declaration.start() < end for _, start, end, *_ in functions):
            return initializer(source, declaration.end())
    return ""


def violations(root):
    for path, lines in zig_files(root, ("src",), literals=False):
        source = "\n".join(lines)
        tests = list(test_blocks(source))
        for match in re.finditer(r"\.\s*(?:readFileAlloc|allocRemaining)\s*\(", source):
            if any(start <= match.start() < end for start, end in tests):
                continue
            call = source[match.end():block_end(source, match.end() - 1) - 1]
            # Test helpers can live outside a test block.
            if re.search(r"\b(?:testing|std\s*\.\s*testing)\s*\.\s*(?:io|allocator)\b", call):
                continue
            for limit in re.finditer(r"\.limited\s*\(", call):
                value = call[limit.end():block_end(call, limit.end() - 1) - 1].strip()
                expression = value
                if re.fullmatch(r"\w+", value):
                    expression = named_limit(source, match.start(), value)
                if not inclusive(expression):
                    number = source.count("\n", 0, match.start()) + 1
                    yield (
                        f"{path}:{number}: bounded read has no inclusive byte limit. "
                        "Pass .limited(max_bytes + 1). A named limit must add 1 before this call. "
                        "The reader rejects a file whose size equals its limit."
                    )


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    found = list(violations(root))
    for message in found:
        print(message, file=sys.stderr)
    return bool(found)


if __name__ == "__main__":
    sys.exit(main())
