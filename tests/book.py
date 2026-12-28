"""Runs every ```grappa example in BOOK.md and checks the value named after it.

BOOK.md promises that every example runs. This harness holds it to that: each
fenced `grappa` block is executed with `-I` in both execution modes, and where
the prose right after the block names a literal value — "is `(6, 3)`",
"prints `yes`, then `both`" — the output must match it. An example that needs
files or arguments of its own is marked `<!-- book: needs a filesystem -->`;
one that needs a terminal is marked `<!-- book: tui -->` and is only checked
for a successful parse and bind.

Usage: python3 tests/book.py bin/grappa
"""

import os
import re
import shlex
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path
import multiprocessing

GRAPPA = Path(sys.argv[1]).resolve()
# A developer's setting must not reach the tests.
os.environ.pop("GRAPPA_HOME", None)
BOOK = Path(__file__).resolve().parent.parent / "BOOK.md"
JOBS = max(1, int(os.getenv("GRAPPA_BOOK_JOBS", os.getenv("GRAPPA_TEST_JOBS", "1"))))

FENCE = re.compile(r"^(?:<!-- book: ([a-z-]+) -->\n)?^```(\w*)[ \t]*\n(.*?)^```[ \t]*$",
                   re.S | re.M)
NAMED = re.compile(r"\b(?:is|prints|answers|yields|returns)\s+`([^`]+)`")
CLAUSE = re.compile(r"\bthen\s+`([^`]+)`")
# Time limits in seconds: interpreting, and compiling then running.
LIMITS = {None: 20, "run-native": 150}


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
        # As in the fixtures, the interpreter collects at every checkpoint.
        stress = {} if mode else {"GRAPPA_GC_STRESS": "1"}
        env = {**stress, **os.environ, "PATH": f"{Path(sys.executable).parent}:{os.environ.get('PATH', '')}"}
        with subprocess.Popen(args, text=True, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=env, process_group=0) as proc:
            try:
                stdout, stderr = proc.communicate(timeout=LIMITS[mode])
            except BaseException as error:
                # A group of its own gets no Ctrl-C: kill it on any way out.
                os.killpg(proc.pid, signal.SIGKILL)
                if isinstance(error, subprocess.TimeoutExpired):
                    raise AssertionError(f"killed after the {LIMITS[mode]} s limit: {shlex.join(args)}\n{source}") from None
                raise
        return subprocess.CompletedProcess(args, proc.returncode, stdout, stderr)


def _task(pair):
    """Run one example in a worker; the result travels back as a plain tuple."""
    result = run(*pair)
    return (result.returncode, result.stdout, result.stderr)


def _worker_init(counter):
    """Pool initializer: one private Zig global cache directory per worker
    process (index from 0, one per worker), like tests/compatibility.py:
    concurrent native compiles never share one cache directory."""
    with counter.get_lock():
        index = counter.value
        counter.value += 1
    cache = Path(__file__).resolve().parent.parent / "build/zig-global" / f"w{index}"
    cache.mkdir(parents=True, exist_ok=True)
    os.environ["ZIG_GLOBAL_CACHE_DIR"] = str(cache)


def main():
    # `--interpreted` leaves out `run-native`: for a change to the interpreter.
    modes = (None,) if "--interpreted" in sys.argv[2:] else (None, "run-native")
    text = BOOK.read_text()
    examples = []
    for fence in FENCE.finditer(text):
        if fence.group(2) != "grappa":
            continue
        examples.append((fence.group(3), fence.group(1), literals(text[fence.end():])))
    results = None
    if JOBS > 1:
        tasks = [(source, mode)
                 for source, mark, expected in examples
                 if mark != "filesystem"
                 for mode in modes]
        if tasks:
            context = multiprocessing.get_context("spawn")
            counter = context.Value("i", 0)
            with ProcessPoolExecutor(max_workers=min(JOBS, len(tasks)), mp_context=context,
                                     initializer=_worker_init, initargs=(counter,)) as pool:
                results = list(pool.map(_task, tasks))
    checked = named = skipped = 0
    failures = []
    outcomes = iter(results) if results is not None else None
    for source, mark, expected in examples:
        checked += 1
        if mark == "filesystem":
            skipped += 1
            continue
        for mode in modes:
            if outcomes is not None:
                # The pool keeps input order; replay today's checks in the
                # original order of the examples on the collected results.
                returncode, stdout, stderr = next(outcomes)
                result = subprocess.CompletedProcess([GRAPPA], returncode, stdout, stderr)
            else:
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
