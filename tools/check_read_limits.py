#!/usr/bin/env python3
"""Require inclusive byte limits because reader limits reject equality.

A file whose size equals the advertised maximum must still be readable.
Pass one more byte to the reader's exclusive limit.
"""

from pathlib import Path
import re
import sys

from source_lines import zig_files, line_facts


def inclusive(facts, expression):
    """The root must add one, or use the maxInt overflow guard."""
    def text(node):
        return "".join(facts.text(facts.unwrap(node)).split())

    def plus_one(node, operand=None):
        node = facts.unwrap(node)
        if node["tag"] != "add":
            return False
        left, right = text(facts.ref(node["lhs"])), text(facts.ref(node["rhs"]))
        return ((right == "1" and (operand is None or left == operand))
                or (left == "1" and (operand is None or right == operand)))

    if expression is None:
        return False
    expression = facts.unwrap(expression)
    if plus_one(expression):
        return True
    branch = expression.get("conditional")
    if not branch or "otherwise" not in branch:
        return False
    condition = facts.unwrap(facts.ref(branch["condition"]))
    if condition["tag"] != "equal_equal":
        return False
    operands = facts.unwrap(facts.ref(condition["lhs"])), facts.unwrap(facts.ref(condition["rhs"]))
    for operand, maximum in (operands, operands[::-1]):
        call = maximum.get("call", {})
        if (operand["tag"] in ("identifier", "field_access")
                and call.get("chain") == ["std", "math", "maxInt"]
                and len(call["args"]) == 1 and text(facts.ref(call["args"][0])) == "usize"
                and text(facts.ref(branch["then"])) == text(operand)
                and plus_one(facts.ref(branch["otherwise"]), text(operand))):
            return True
    return False


def named_limit(facts, position, name):
    """Resolve the nearest visible declaration, without crossing a block."""
    owner = next((node for node in sorted(facts.functions, key=lambda n: n["span"]["start"], reverse=True)
                  if node["function"]["body"]["start"] < position < node["function"]["body"]["end"]), None)
    declarations = [node for node in facts.select("variable") if node["variable"]["name"] == name]
    local = [node for node in declarations if not node["container_level"]
             and node["span"]["start"] < position
             and node.get("block", {}).get("start", position) < position < node.get("block", {}).get("end", position)]
    if owner and any(param.get("name") == name for param in owner["function"]["params"]):
        body = owner["function"]["body"]
        local = [node for node in local if body["start"] < node["span"]["start"] < body["end"]]
        if not local:
            return None
    if local:
        declaration = max(local, key=lambda n: (n["block"]["start"], n["span"]["start"]))
    else:
        visible = []
        containers = facts.select("container")
        for node in declarations:
            if not node["container_level"]:
                continue
            scopes = [scope for scope in containers if scope["span"]["start"] < node["span"]["start"] < scope["span"]["end"]]
            scope = min(scopes, key=lambda n: n["span"]["end"] - n["span"]["start"]) if scopes else None
            if scope is None or scope["span"]["start"] < position < scope["span"]["end"]:
                visible.append((scope["span"]["start"] if scope else -1, node))
        if not visible:
            return None
        declaration = max(visible, key=lambda pair: pair[0])[1]
    variable = declaration["variable"]
    return facts.ref(variable["init"]) if variable["constant"] and "init" in variable else None


def resolve(facts, expression):
    seen = set()
    expression = facts.unwrap(expression)
    while expression is not None and expression["tag"] == "identifier":
        if expression["id"] in seen:
            return None
        seen.add(expression["id"])
        expression = facts.unwrap(named_limit(facts, expression["span"]["start"], facts.text(expression)))
    return expression


def violations(root):
    for path, lines in zig_files(root, ("src",), literals=False):
        facts = line_facts(lines)
        calls = facts.select("call")
        for node in calls:
            call = node["call"]
            if node["in_test"] or call["chain"][-1] not in ("readFileAlloc", "allocRemaining"):
                continue
            if len(call["chain"]) < 2 and not facts.text(call["callee"]).startswith("."):
                continue
            source = facts.text(node)
            if re.search(r"\b(?:testing|std\s*\.\s*testing)\s*\.\s*(?:io|allocator)\b", source):
                continue
            if not call["args"]:
                continue
            argument = facts.unwrap(facts.ref(call["args"][-1]))
            indirect = argument["tag"] == "identifier"
            original_name = facts.text(argument)
            argument = resolve(facts, argument)
            bounded = [limit for limit in calls if argument is not None
                       and limit["call"]["chain"][-1] == "limited" and limit["call"]["args"]
                       and argument["span"]["start"] <= limit["span"]["start"]
                       and limit["span"]["end"] <= argument["span"]["end"]]
            number = call["accesses"][-1]["line"]
            if indirect and not bounded and (argument is None or argument["tag"] != "enum_literal"):
                yield (f"{path}:{number}: bounded read has unresolved limit indirection `{original_name}`. "
                       "Resolve it to a const .limited(max_bytes + 1) before this call.")
                continue
            for limit in bounded:
                expression = resolve(facts, facts.ref(limit["call"]["args"][0]))
                if not inclusive(facts, expression):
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
