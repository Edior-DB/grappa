"""Runs every ```grappa example in BOOK.md and checks the value named after it.

BOOK.md promises that every example runs. This harness holds it to that: each
fenced `grappa` block is executed with `-I` in both execution modes, and where
the prose right after the block names a literal value — "is `(6, 3)`",
"prints `yes`, then `both`" — the output must match it. An example that needs
files or arguments of its own is marked `<!-- book: needs a filesystem -->`;
one that needs a terminal is marked `<!-- book: tui -->` and is only checked
for a successful parse and bind.

Usage: python3 tests/book.py build/grappa
"""

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

GRAPPA = Path(sys.argv[1]).resolve()
BOOK = Path(__file__).resolve().parent.parent / "BOOK.md"

FENCE = re.compile(r"^(?:<!-- book: ([a-z-]+) -->\n)?^```(\w*)[ \t]*\n(.*?)^```[ \t]*$",
                   re.S | re.M)
NAMED = re.compile(r"\b(?:is|prints|answers|yields|returns)\s+`([^`]+)`")
CLAUSE = re.compile(r"\bthen\s+`([^`]+)`")


def literals(block):
    """The backticked literals the prose after a block names, in order."""
    found = []
    for line in block.split("\n"):
        line = line.strip()
        if not line:
            continue
        if not line.startswith(("is ", "prints ", "answers ", "yields ",
                                "returns ", "then ")):
            break
        found.extend(match.group(1) for match in NAMED.finditer(line))
        found.extend(match.group(1) for match in CLAUSE.finditer(line))
    return found


def run(source, mode):
    with tempfile.TemporaryDirectory(prefix="grappa-book.") as directory:
        script = Path(directory) / "example.pn"
        script.write_text(source)
        # The mode comes first: `grappa run-native -I script`, as README and
        # the fixtures spell it.
        args = [str(GRAPPA), *([mode] if mode else []), "-I", str(script)]
        env = {**os.environ, "PATH": f"{Path(sys.executable).parent}:{os.environ.get('PATH', '')}"}
        return subprocess.run(args, text=True, capture_output=True, timeout=240, env=env)


def main():
    text = BOOK.read_text()
    checked = named = skipped = 0
    failures = []
    for fence in FENCE.finditer(text):
        if fence.group(2) != "grappa":
            continue
        checked += 1
        source = fence.group(3)
        mark = fence.group(1)
        expected = literals(text[fence.end():])
        if mark == "filesystem":
            skipped += 1
            continue
        for mode in (None, "run-native"):
            result = run(source, mode)
            label = f"{mode or 'interpreted'} example {checked}"
            if mark == "tui":
                # A TUI example cannot run without a terminal; it must at
                # least parse and bind before failing on that.
                if "requires --tui" not in result.stderr:
                    failures.append(f"{label}: {result.stderr}\n{source}")
                continue
            if result.returncode != 0:
                failures.append(f"{label}: exit {result.returncode}\n{source}\n{result.stderr}")
                continue
            if not expected:
                continue
            named += 1
            # An example may print more than the prose names — the prose
            # stops at "then" — so the named literals are a prefix.
            lines = result.stdout.rstrip("\n").split("\n")
            if lines[:len(expected)] != expected:
                failures.append(f"{label}: expected {expected}, got {lines}\n{source}")
    for failure in failures:
        print(failure)
    print(f"book: {checked} grappa examples, {named} named values checked, "
          f"{skipped} filesystem examples skipped, {len(failures)} failures")
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
