#!/usr/bin/env python3
"""Grade one ablation replicate on the canonical tree of condition A.

Usage: grade.py REPO OUT RUN_ID

It copies the canonical template, applies the code part of the replicate diff,
appends the hidden tests, and runs the probe step, `zig build test`, and `zig fmt`.
It writes OUT/grades/RUN_ID.json and the blinded diff OUT/blind/<token>.diff.
"""
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

REPO, OUT, RUN = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
TASK = RUN.split("-")[0]
BASE = {"T1": "0f1cc446^", "T2": "8c6ce87d^"}
HIDDEN = {"T1": ("0f1cc446", "Review recovery", "test-review-recovery"),
          "T2": ("8c6ce87d", "M21 kernel", "test-search-kernel")}
CODE_PATHS = ["src", "build.zig", "tests", "tools"]


def sh(args, cwd, timeout=3600):
    p = subprocess.run(args, cwd=cwd, capture_output=True, text=True, timeout=timeout)
    return p.returncode, p.stdout + p.stderr


def hidden_tests():
    commit, prefix, _ = HIDDEN[TASK]
    _, diff = sh(["git", "show", commit, "--", "src/tui/presentation.zig"], REPO)
    added = [l[1:] for l in diff.splitlines() if l.startswith("+") and not l.startswith("+++")]
    text = "\n".join(added)
    helpers = re.findall(r"^(?:fn|const) (\w+)", text, re.M)
    for helper in helpers:
        text = re.sub(rf"\b{helper}\b", helper + "Hidden", text)
    names = [f"{prefix} hidden {m}" for m in re.findall(r'^test "' + re.escape(prefix) + r' (.*)" \{', text, re.M)]
    text = re.sub(r'^test "' + re.escape(prefix) + " ", f'test "{prefix} hidden ', text, flags=re.M)
    return names, "\n\n" + text + "\n"


def main():
    run_dir = OUT / "runs" / RUN
    sh(["git", "add", "-A"], run_dir)
    _, stat = sh(["git", "diff", "--cached", "--stat", "HEAD"], run_dir)
    _, patch = sh(["git", "diff", "--cached", "--binary", "HEAD", "--", *CODE_PATHS, ":(exclude)*.md"], run_dir)
    grade_dir = OUT / "grade" / RUN
    if grade_dir.exists():
        shutil.rmtree(grade_dir)
    grade_dir.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["/bin/cp", "-cR", str(OUT / "templates" / f"{TASK}-A"), str(grade_dir)], check=True)
    # tests/convert_drops_test.py reads a script under .scratch, which the conditions remove.
    archive = subprocess.run(["git", "-C", str(REPO), "archive", BASE[TASK], ".scratch/error-handling-discipline"], capture_output=True, check=True).stdout
    subprocess.run(["tar", "-x", "-C", str(grade_dir)], input=archive, check=True)
    result = {"run": RUN, "task": TASK, "cond": RUN.split("-")[1], "stat": stat, "patch_bytes": len(patch)}
    token = hashlib.sha256(("blind-salt-7" + RUN).encode()).hexdigest()[:10]
    result["token"] = token
    (OUT / "blind").mkdir(exist_ok=True)
    (OUT / "blind" / f"{token}.diff").write_text(patch)
    if not patch.strip():
        result.update(applied=False, hidden_pass=0, hidden_total=0, test_ok=False, fmt_ok=False)
    else:
        (grade_dir / "replicate.patch").write_text(patch)
        rc, msg = sh(["git", "apply", "--whitespace=nowarn", "replicate.patch"], grade_dir)
        result["applied"] = rc == 0
        result["apply_log"] = msg[-2000:]
        rc, log = sh(["zig", "fmt", "--check", "src", "build.zig", "tests"], grade_dir)
        result["fmt_ok"] = rc == 0
        (grade_dir / "replicate.patch").unlink()
        names, tests = hidden_tests()
        with open(grade_dir / "src/tui/presentation.zig", "a") as f:
            f.write(tests)
        sh(["zig", "fmt", "src/tui/presentation.zig"], grade_dir)
        _, _, step = HIDDEN[TASK]
        rc, log = sh(["zig", "build", step], grade_dir)
        failed = [n for n in names if n in log]
        compile_error = re.search(r"\.zig:\d+:\d+: error:", log) is not None
        result["probe_rc"] = rc
        result["compile_error"] = compile_error
        result["hidden_total"] = len(names)
        result["hidden_pass"] = 0 if compile_error else len(names) - len(failed)
        result["hidden_failed"] = failed
        result["probe_log"] = log[-4000:]
        rc, log = sh(["zig", "build", "test"], grade_dir)
        result["test_ok"] = rc == 0
        result["test_log"] = log[-3000:]
    (OUT / "grades").mkdir(exist_ok=True)
    (OUT / "grades" / f"{RUN}.json").write_text(json.dumps(result, indent=2))
    shutil.rmtree(grade_dir / ".zig-cache", ignore_errors=True)


if __name__ == "__main__":
    main()
