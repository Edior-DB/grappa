#!/usr/bin/env python3
import ast
import codecs
import concurrent.futures
import contextlib
import fcntl
import hashlib
import fnmatch
import functools
import os
from pathlib import Path
import pty
import re
import select
import shlex
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unicodedata
import json
import multiprocessing
import traceback

GRAPPA = Path(sys.argv[1]).resolve()
# A developer's setting must not reach the tests.
os.environ.pop("GRAPPA_HOME", None)
# `make test-quick` names fixtures to skip with `-k not <name>`; nothing else
# may follow the binary path, so the flags are consumed here.
excluded = set()
while sys.argv[2:4] == ["-k", "not"]:
    excluded.add(sys.argv[4])
    del sys.argv[2:5]
# `--changed [BASE]` runs only what the files changed since BASE affect.
CHANGED = None
if sys.argv[2:3] == ["--changed"]:
    CHANGED = sys.argv[3] if len(sys.argv) > 3 else "HEAD"
# GRAPPA_TEST_FILTER=<substring> runs only the fixtures whose name contains
# it and skips the shared core and TUI checks, so one fixture runs in
# seconds. A comma-separated list (a,b,c) runs every fixture matching any
# part, so a smoke pass over several fixtures is one invocation.
FILTER = os.getenv("GRAPPA_TEST_FILTER", "")
JOBS = max(1, int(os.getenv("GRAPPA_TEST_JOBS", "1")))

# A script that runs this with `&` hands down an ignored Ctrl-C, and every
# program started here would inherit it.
if signal.getsignal(signal.SIGINT) == signal.SIG_IGN:
    signal.signal(signal.SIGINT, signal.default_int_handler)

# Fixtures that measure time, cancel processes or drive a terminal run
# one after another, after everything else: their timeouts are tuned
# for an otherwise idle machine.
SERIAL_FIXTURES = frozenset({
    "test_cli", "test_command_dispatch", "test_bash_context",
    "test_bash_exit_read", "test_cli_streaming", "test_grandchild_reaping",
    "test_git_status", "test_cli_pipelines", "test_errors",
    "test_shell_objects", "test_async_cup", "test_async_faults", "test_async_end",
    "test_async_first",
    "test_process_pool",
    "test_process_sweep", "test_shared",
    "test_repl",
})

CORE = """make = (n):
  bump = (by:=1): n = n + by.
  (): bump(by=3).
.
next = make(10)

Pair = Class (left, right): /left = left, /right = right.
Pair sum = (): /left + /right.
Derived = Pair Class
pair = Derived(7, 8)

sub = (x, y): y - x.
items = (1, 2)
items put(index=0, value=9)
data = (name="Potion", count=2)
i = 0
while (i < 4): i = i + 1.

(i, next(), next(), pair sum, sub(y=12, x=89), items[0], data("name"), 1.25 + 2, -1025)
"""

TUI = """if (ARGV(0) == "headless"):
  "Reading" say
  read print
. else:
  TUI show("Ready")
  TUI on (key):
    if (key == "e"): 1 / 0.
    TUI show(key + " received")
  .
.
"""

MESSAGES = """String details = (): (surname="Potion").
Color = Class
Color meta length = (): 7.
values = (a=2, b=1) map(k,v): v * 2.
multiline = "Potion" length +
  2
("Name" details("surname"), Color length, values sort(true), (2 + 4) * (8 - 3), "a\\uABCD" ord(1), 1 to 5: nil., multiline)
"""

SCRIPT_ARGUMENTS = """help = false
verbose = false
files = ()
i = 0
while (i < ARGV length):
  arg = ARGV at(i)
  if (arg == "--help"): help = true.
  elsif (arg == "--verbose"): verbose = true.
  else: files push(arg).
  i++
.
(help, verbose, files)
"""

PIPELINES = """calls = 0
made = 0
limit = (): made++, 2.
taken = items((1, 2, 3, 4)) |
  map((n): calls++, n * 2.) |
  take(limit()) |
  collect
flattened = items((5, 6)) | flatmap((n): items((n, n + 10)).) | collect
absent = nil | collect
empty = items(()) | count
nested = (1, 2) | collect
entry = (name="Potion")
kept = items((entry,)) | where((obj): obj == entry.) | collect
same = (kept at 0) == entry
(taken, calls, made, flattened, absent, empty, nested, same)
"""

DIRECTORY_PIPELINE = """folder = Directory(ARGV at 0)
files = folder entries | where((entry): entry /kind == "file".) | collect
files extend relalg
info = files at 0
skipped = Directory(ARGV at 1) entries | take(0) | count
source = folder entries
first = source | take(1) | count
again = source | count
(info kind == FileInfo, files select("name", "size"), skipped, first, again)
"""

CLI_PROBE = """shell = CLI(version=1)
shell extend systemCLI
directory = ARGV at 0
arguments = (ARGV at 1, "a name with spaces", "", "$HOME; echo no expansion")
command = Command(program="grappa-test-child", argv=arguments,
  options=(cwd=directory, env=(PATH="bin", GRAPPA_TEST_VALUE="lifted", GRAPPA_TEST_REMOVE=nil),
           stdout="capture", stderr="capture"))
arguments put(index=1, value="changed")
copy = command argv
copy put(index=1, value="changed again")
result = shell run(command)
tools = CLI(options=(cwd=directory, stdout="capture"))
tools extend systemCLI
CLI known = (word): word.
calls = 0
receiver = (): calls++, tools.
listing = tools ls -ld my_folder
formatted = receiver() printf "%s:%s:%s" --name="two words" "" trailing
computed = tools printf("%s", ARGV at 1)
live = shell streaming printf "%s" live
live_result = live wait
(shell /os, shell /version, result kind == CommandResult, result /pid > 0,
 result /exitCode, result /signal, result /stdout string, result /stderr string,
 listing /exitCode, listing /stdout length > 0, formatted /stdout string, calls,
 computed /stdout string == (ARGV at 1), tools known "known", live /stdout read string, live_result /exitCode)
"""

CLI_CHILD = """import os
from pathlib import Path
import sys

assert sys.argv[1:] == ["a name with spaces", "", "$HOME; echo no expansion"], sys.argv
assert Path.cwd() == Path(__file__).parent, Path.cwd()
assert os.environ["GRAPPA_TEST_VALUE"] == "lifted"
assert "GRAPPA_TEST_REMOVE" not in os.environ
sys.stdout.write("success")
sys.stderr.write("diagnostic")
sys.exit(127)
"""

ARGV_CHILD = """import sys
print(repr(sys.argv[1:]))
"""

CLI_STREAM = """job = shell start(Command(ARGV at 0, ("-c", ARGV at 1)))
file = File(ARGV at 2, "r")
payload = file read(196608)
file close
written = job /stdin write(payload)
job /stdin close
job /stdin close
first = job /stdout read(1)
result = job wait
last = job /stdout read(1)
eof = job /stdout read
chunk = job /stderr read(4096)
total = 0
while (chunk != nil):
  total += chunk length
  chunk = job /stderr read(4096)
.
job /stderr close
(job kind == CommandInvocation, first kind == Bytes, written, first string, last string, eof, total,
 result /pid == job /pid, result /exitCode, result /stderr, job wait == result, job /result == result)
"""

CLI_STREAM_CHILD = """import os, sys

sys.stderr.buffer.write(b'e' * 131073)
sys.stderr.buffer.flush()
assert sys.stdin.buffer.read() == bytes(range(256)) * 768
os.write(1, b'ok')
sys.exit(7)
"""

CLI_PIPE = """file = File(ARGV at 2, "r")
payload = file read(196608) string
file close
template = items(((blob=payload, flags=(true, nil, 7.25)), (name="café")))
command = Command(ARGV at 0, ("-c", ARGV at 1), (captureLimit=64))
source = shell pipe(command, input=template, stdin="jsonLines", stdout="lines")
rows = source | where((line): line != "greeting".) | collect
solo = items(("x y", "-z")) | flatmap((word):
  shell pipe(Command("printf", ("%s\\n", word)), stdout="lines")
.) | collect
result = source /result
(rows, solo, result /exitCode, result /stdout, result /stderr string)
"""

CLI_PIPE_CHILD = """import json, sys

sys.stdout.buffer.write(b'greeting\\r\\n' * 16000)
sys.stdout.buffer.flush()
values = [json.loads(line) for line in sys.stdin.buffer]
assert values == [{'blob': 'x' * 196608, 'flags': [True, None, 7.25]}, {'name': 'café'}]
sys.stdout.buffer.write(b'ok\\n\\nlast')
sys.stderr.buffer.write(b'diagnostic')
"""

GIT_STATUS = """folder = Directory(ARGV at 0)
git = ARGV at 1
renamed_path = ARGV at 2
untracked_path = ARGV at 3
command = gitStatus encode((directory=folder, executable=git))
result = shell run(command)
rows = gitStatus decode(result)
rows extend relalg
renamed = rows where (row): (row at "indexStatus") == "R".
rename_row = renamed at 0
modified = rows where (row): (row at "indexStatus") == "M".
modified_row = modified at 0
untracked = rows where (row): (row at "indexStatus") == "?".
untracked_row = untracked at 0
selected = gitStatus encode((directory=folder, executable=git, paths=(untracked_path,)))
job = shell start(selected)
waited = job wait
selected_rows = gitStatus decode(waited /stdout)
selected_row = selected_rows at 0
tracked = gitStatus encode((directory=folder, executable=git, includeUntracked=false))
tracked_result = shell run(tracked)
tracked_rows = gitStatus decode(tracked_result)
live = shell pipe(command)
live_rows = live | where((row): (row at "indexStatus") != "?".) | collect
live_rows extend relalg
live_result = live /result
live_renames = live_rows where((row): (row at "indexStatus") == "R".)
live_row = live_renames at 0
(result /exitCode, result /format, rows length, (rename_row at "path") == renamed_path,
 rename_row at("previousPath"), modified_row at("worktreeStatus"),
 (untracked_row at "path") == untracked_path, untracked_row at("previousPath"),
 waited /format == result /format, selected_rows length, (selected_row at "path") == untracked_path, tracked_rows length,
 live_result /exitCode, live_rows length, (live_row at "path") == renamed_path)
"""

RELATIONAL = """Sale = Class (id, amount): /id = id, /amount = amount.
before = Sale(9, 1)
Sale extend relalg
after = Sale(8, 4)
was_extended = before ?select
before extend relalg

sales = ((id=1, category="A", amount=3), (id=2, category="A", amount=7),
         (id=2, category="A", amount=7), (id=3, category="B", amount=2))
plain = ((id=1, category="A", amount=3), (id=2, category="A", amount=7))
alias = sales
alias extend relalg
sales extend relalg

sales where (row): (row at "amount") >= 3. select("id") distinct say
sales count("category") say
sales sum("category", "amount", "total") say
sales sum("amount") say
sales intersect(plain) select("id") say
sales difference(plain) select("id") say
sales union(plain) count say

categories = ((category="B", label="Second"), (category="A", label="First"))
sales join(categories, "category") select("id", "label") distinct say
empty = categories extend relalg where (): false.
sales leftjoin(empty, "category") select("id", "label") distinct say
sales select("id") distinct cross((flag=true)) count say
sales select("id") rename("id", "sale_id") distinct say
(before select("amount"), after select("id"), was_extended, sales ?select, plain ?select)
"""


def interpreted_environment():
    """No compiler, and a collection at every checkpoint: the interpreted half
    of a fixture finds values nobody rooted, the native half runs the same
    program with the ordinary collector. An outer GRAPPA_GC_STRESS=0 wins."""
    return {"GRAPPA_GC_STRESS": "1", **os.environ, "GRAPPA_ZIG": "/nonexistent/grappa-test-zig", "TMPDIR": "/nonexistent/grappa-test-temp", "PATH": ""}


# Time limits in seconds, by kind of command; a caller may pass its own.
INTERPRETED_LIMIT = 20
COMPILE_LIMIT = 120
PROGRAM_LIMIT = 30
COMPILING = ("build", "build-cup", "run-native")

# Standalone executables are the default product. For each fixture, these
# programs (a script's file name, or a piece of its text) also go through
# `build`, compiled beside `run-native`, and both must answer the same. Choose
# programs that may run twice.
STANDALONE = {
    'check_core': ('relational.pn\n',),
    'test_cli': ('cli.pn\n',),
    'test_command_dispatch': ('tools ./dispatch_script',),
    'test_bash_context': ('GRAPPA_CTX=lifted',),
    'test_bash_exit_read': ('left = cli exit 3',),
    'test_cli_streaming': ('cli-stream.pn\n',),
    'test_grandchild_reaping': ('grandchild.pn\n',),
    'test_git_status': ('git-status.pn\n',),
    'test_cli_pipelines': ('cli-pipe.pn\n',),
    'test_errors': ('Box = Class (code)',),
    'test_stabilization_regressions': ('say "hi"',),
    'test_load_globals': ('loader.pn\n',),
    'test_message_resolution': ('message_resolution.pn\n',),
    'test_does_not_understand': ('understand.pn\n',),
    'test_unanswered': ('unanswered.pn\n',),
    'test_cups': ('report.pn\n',),
    'test_compiled_cups': ('counter_driver.pn\n',),
    'test_async_cup': ('async_basic.pn\n',),
    'test_async_faults': ('faults_tamper.pn\n',),
    'test_shell_objects': ('shell-lines.pn\n',),
    'test_csv_and_process': ('csv-rows.pn\n',),
    'test_compat_delete_at': ('neg5 = -5',),
    'test_compat_cmp_sort': ('cmp-sort.pn\n',),
    'test_compat_slice_ranges': ('"abcdef" slice(1, 3)',),
    'test_pour': ('pour.pn\n',),
    'test_original_parity': ('(1 <=> 2, 2 <=> 1',),
    'test_class_key': ('Color meta length',),
    'test_class_inheritance': ('Derived = Pair Class',),
    'test_mixins': ('mixin_user.pn\n',),
    'test_mixin_collisions': ('mixin_collide.pn\n',),
    'test_cup_collisions': ('cup_collide.pn\n',),
    'test_site': ('probe.pn\n',),
    'test_site_generator': ('generate.pn\n',),
    'test_binding_regressions': ('f("a") + f("b")',),
    'test_process_pool': ('pool.pn\n',),
    'test_multi_poll': ('multi_poll.pn\n',),
    'test_process_sweep': ('sweep_held.pn\n',),
    'test_hosted': ('probe.pn\n', 'hosted-calls.pn\n',),
}
CURRENT = None  # the fixture or shared check now running
PROVEN = set()  # its `STANDALONE` programs seen so far

LIVE = set()  # process groups of the commands now running
STOPPING = False
COMPILES = []  # seconds of each compile of the fixture now running


def kill_group(pid):
    try:
        os.killpg(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass


def kill_live():
    global STOPPING
    STOPPING = True
    for pid in list(LIVE):
        kill_group(pid)


def run_directory():
    """The run's temporary tree: main() makes it and workers inherit its name."""
    return Path(os.environ["GRAPPA_TEST_RUN"])


@contextlib.contextmanager
def compile_slot():
    """One of JOBS compiles running across all processes of the run. Above one
    job each slot has its own Zig global cache, so no two compiles share one."""
    if JOBS == 1:
        yield {}
        return
    while True:
        for index in range(JOBS):
            with open(run_directory() / f"slot{index}.lock", "w") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    continue
                cache = Path(__file__).resolve().parent.parent / "build/zig-global" / f"w{index}"
                cache.mkdir(parents=True, exist_ok=True)
                yield {"ZIG_GLOBAL_CACHE_DIR": str(cache)}
                return
        if STOPPING:
            raise KeyboardInterrupt
        time.sleep(0.05)


def execute(args, *, env=None, cwd=None, input=None, text=False, **how):
    """`run_command`, and for a program of `STANDALONE` the same through
    `build`: the executable must answer exactly as `run-native` does."""
    command = [str(arg) for arg in args]
    plain = functools.partial(run_command, command, env=env, cwd=cwd, input=input, text=text, **how)
    if command[:2] != [str(GRAPPA), "run-native"] or CURRENT is None:
        return plain()
    build, flags, words = split_program(command[2:])
    program = program_text(build, cwd)
    wanted = [piece for piece in STANDALONE.get(CURRENT, ()) if piece in program and piece not in PROVEN]
    if not wanted:
        return plain()
    PROVEN.update(wanted)
    binary = run_directory() / "tmp" / f"standalone-{CURRENT}-{len(PROVEN)}"
    built, result = together([functools.partial(run_command, [GRAPPA, "build", *build, "-o", binary], env=env, cwd=cwd, text=True), plain])
    assert built.returncode == 0, built.stderr
    alone = run_command([binary, *flags, "--", *words], env=env, cwd=cwd, input=input, text=text, timeout=PROGRAM_LIMIT)
    assert (alone.returncode, alone.stdout, alone.stderr) == (result.returncode, result.stdout, result.stderr), (alone, result)
    return result


def run_command(args, *, timeout=None, env=None, cwd=None, input=None, text=False, capture_output=True, check=False):
    """`subprocess.run` with output captured, a limit by kind of command, and
    the whole process group killed when the command does not finish."""
    command = [str(arg) for arg in args]
    grappa = command[0] == str(GRAPPA)
    compiles = command[0] == "zig" or (grappa and len(command) > 1 and command[1] in COMPILING)
    if timeout is None:
        if compiles:
            # `run-native` compiles and then runs the program.
            timeout = COMPILE_LIMIT + (PROGRAM_LIMIT if grappa and command[1] == "run-native" else 0)
        elif not grappa and Path(command[0]).is_relative_to(run_directory()):
            timeout = PROGRAM_LIMIT
        else:
            timeout = INTERPRETED_LIMIT
    with compile_slot() if compiles else contextlib.nullcontext({}) as slot:
        if compiles:
            # Grappa's own build tree stays inside the run's, so a killed
            # compile leaves nothing behind.
            env = {**(os.environ if env is None else env), "TMPDIR": str(run_directory() / "tmp"), **slot}
        if STOPPING:
            raise KeyboardInterrupt
        started = time.monotonic()
        with subprocess.Popen(command, env=env, cwd=cwd, text=text, process_group=0,
                              stdin=subprocess.DEVNULL if input is None else subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            LIVE.add(proc.pid)
            try:
                stdout, stderr = proc.communicate(input, timeout=timeout)
            except subprocess.TimeoutExpired:
                kill_group(proc.pid)
                raise AssertionError(f"killed after the {timeout} s limit: {shlex.join(command)}") from None
            except BaseException:
                kill_group(proc.pid)
                raise
            finally:
                LIVE.discard(proc.pid)
                if compiles:
                    COMPILES.append(time.monotonic() - started)
    result = subprocess.CompletedProcess(command, proc.returncode, stdout, stderr)
    if check:
        result.check_returncode()
    return result


def invoke(*args, env=None, input=None, timeout=None, cwd=None):
    if env is None and args[0] not in COMPILING:
        env = interpreted_environment()
    return execute([GRAPPA, *args], text=True, env=env, input=input, timeout=timeout, cwd=cwd)


def split_program(args):
    """The arguments of `run-native` as those of `build`, the flags the built
    program takes, and the script's arguments (core/main.zig)."""
    words = [str(arg) for arg in args]
    build, flags, index = [], [], 0
    while index < len(words):
        word = words[index]
        index += 1
        if word in ("-I", "--tui"):
            flags.append(word)
        elif word == "--ext":
            build += [word, words[index]]
            index += 1
        elif word == "-e":
            build += [word, words[index]]
            index += 1
            break
        else:
            build.append(word)
            break
    rest = words[index:]
    if rest[:1] == ["--"]:
        return build, flags, rest[1:]
    while "--ext" in rest:
        at = rest.index("--ext")
        build += rest[at:at + 2]
        del rest[at:at + 2]
    return build, flags, rest


@contextlib.contextmanager
def locked(path):
    with open(path, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def program_text(build, cwd):
    """The source that `build`'s arguments name."""
    words = iter(build)
    for word in words:
        if word == "-e":
            return next(words)
        if word == "--ext":
            next(words)
        else:
            path = Path(cwd or ".") / word
            return f"{path.name}\n{path.read_text(errors='replace')}" if path.is_file() else word
    return ""


def together(tasks):
    """The results of `tasks`, run up to JOBS at a time."""
    with concurrent.futures.ThreadPoolExecutor(max_workers=JOBS) as threads:
        try:
            return list(threads.map(lambda task: task(), tasks))
        except KeyboardInterrupt:
            kill_live()
            threads.shutdown(cancel_futures=True)
            raise


def proven(name, fixture, root):
    """Run `fixture`, and fail if a program it lists in `STANDALONE` never ran."""
    global CURRENT
    CURRENT = name
    PROVEN.clear()
    try:
        fixture(root)
        missed = set(STANDALONE.get(name, ())) - PROVEN
        assert not missed, f"STANDALONE names no program of {name}: {missed}"
    finally:
        CURRENT = None


def check_native(cases):
    """The native half of a fixture, through `run-native`, one case at a time.
    A case is (args, expected[, env, input, timeout]), where expected is the stripped
    output or a function that asserts on the result."""
    for case in cases:
        result = invoke("run-native", *case[0], **(case[2] if len(case) > 2 else {}))
        if callable(case[1]):
            case[1](result)
        else:
            check(result, case[1])


def check(result, expected):
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == expected, (result.stdout, expected)


def wait_for_output(proc, fd, marker):
    buffer = bytearray()
    deadline = time.monotonic() + 8
    while marker not in buffer:
        remaining = deadline - time.monotonic()
        assert remaining > 0, bytes(buffer)
        readable, _, _ = select.select([fd], [], [], remaining)
        assert readable, bytes(buffer)
        buffer.extend(os.read(fd, 4096))
        assert proc.poll() is None, bytes(buffer)
    return bytes(buffer)


def test_tui(command, exit_mode, env):
    master, slave = pty.openpty()
    saved = termios.tcgetattr(slave)
    with subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave, env=env) as proc:
        try:
            wait_for_output(proc, master, b"Ready")
            tasks = list(Path(f"/proc/{proc.pid}/task").iterdir())
            assert len(tasks) == 2, tasks
            os.write(master, b"x")
            wait_for_output(proc, master, b"x received")
            if exit_mode == "interrupt":
                proc.send_signal(signal.SIGINT)
            else:
                os.write(master, b"e" if exit_mode == "error" else b"q")
            assert proc.wait(timeout=8) == {"quit": 0, "interrupt": 130, "error": 1}[exit_mode]
            assert saved == termios.tcgetattr(slave)
            if exit_mode == "error":
                output = bytearray()
                while select.select([master], [], [], 0)[0]:
                    output.extend(os.read(master, 4096))
                assert output.index(b"\x1b[?1049l") < output.index(b"division by zero"), output
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            os.close(master)
            os.close(slave)


def test_headless(command, env):
    result = execute(command, text=True, capture_output=True, timeout=15, env=env)
    assert result.returncode != 0 and "TUI requires --tui" in result.stderr
    with subprocess.Popen([*command, "--", "headless"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as proc:
        wait_for_output(proc, proc.stdout.fileno(), b"Reading\n")
        tasks = list(Path(f"/proc/{proc.pid}/task").iterdir())
        assert len(tasks) == 1, tasks
        output, _ = proc.communicate(b"Hello\n", timeout=8)
        assert proc.returncode == 0 and output == b"Hello\n", output


def test_cli_cancellation(root, mode):
    pid_file = root / f"{mode}-child.pid"
    child_code = 'import os, sys, time; open(sys.argv[1], "w").write(str(os.getpid())); time.sleep(60)'
    descriptor = 'Command(ARGV at 0, ("-c", ARGV at 1, ARGV at 2))'
    operation = {
        "run": f"shell run({descriptor})",
        "streaming": f"job = shell start({descriptor})\njob /stdout read",
        "pipeline": f'shell pipe({descriptor}, stdout="lines") | collect',
    }[mode]
    script = 'TUI show("Ready")\n' + operation
    master, slave = pty.openpty()
    saved = termios.tcgetattr(slave)
    command = [GRAPPA, "--tui", "-e", script, "--", sys.executable, child_code, pid_file]
    child_pid = None
    try:
        with subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave, env=interpreted_environment()) as proc:
            try:
                wait_for_output(proc, master, b"Ready")
                deadline = time.monotonic() + 8
                while child_pid is None:
                    assert time.monotonic() < deadline, "CLI child did not start"
                    if pid_file.exists():
                        content = pid_file.read_text()
                        if content:
                            child_pid = int(content)
                            break
                    time.sleep(0.02)
                tasks = list(Path(f"/proc/{proc.pid}/task").iterdir())
                assert len(tasks) == 2, tasks
                os.write(master, b"q")
                assert proc.wait(timeout=8) == 0
                assert saved == termios.tcgetattr(slave)
                assert not Path(f"/proc/{child_pid}").exists(), "CLI child was not reaped"
                child_pid = None
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
    finally:
        if child_pid is not None:
            try:
                os.kill(child_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        os.close(master)
        os.close(slave)


def test_error_cancellation(root):
    child_code = 'import os, sys, time; open(sys.argv[1], "w").write(str(os.getpid())); time.sleep(60)'
    descriptor = 'Command(ARGV at 0, ("-c", ARGV at 1, ARGV at 2))'
    script = ('TUI show("Ready")\n'
              f'shell run({descriptor}) catch (err): TUI show("CAUGHT"), 0.\n')
    for mode in ("", "run-native"):
        binary = None
        if mode:
            source = root / "error-cancel.pn"
            source.write_text(script)
            binary = root / "error-cancel-native"
            built = invoke("build", source, "-o", binary)
            assert built.returncode == 0, built.stderr
        pid_file = root / f"error-cancel-{mode or 'interpreted'}-child.pid"
        master, slave = pty.openpty()
        saved = termios.tcgetattr(slave)
        command = ([binary, "--tui"] if binary else [GRAPPA, "--tui", "-e", script]) + ["--", sys.executable, child_code, pid_file]
        child_pid = None
        try:
            with subprocess.Popen(command, stdin=slave, stdout=slave, stderr=slave,
                                  env=None if mode else interpreted_environment()) as proc:
                try:
                    wait_for_output(proc, master, b"Ready")
                    deadline = time.monotonic() + 8
                    while child_pid is None:
                        assert time.monotonic() < deadline, "CLI child did not start"
                        if pid_file.exists():
                            content = pid_file.read_text()
                            if content:
                                child_pid = int(content)
                                break
                        time.sleep(0.02)
                    tasks = list(Path(f"/proc/{proc.pid}/task").iterdir())
                    assert len(tasks) == 2, tasks
                    os.write(master, b"q")
                    assert proc.wait(timeout=8) == 0
                    assert saved == termios.tcgetattr(slave)
                    assert not Path(f"/proc/{child_pid}").exists(), "CLI child was not reaped"
                    child_pid = None
                    output = bytearray()
                    while select.select([master], [], [], 0)[0]:
                        output.extend(os.read(master, 4096))
                    assert b"CAUGHT" not in output, bytes(output)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.wait()
        finally:
            if child_pid is not None:
                try:
                    os.kill(child_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            os.close(master)
            os.close(slave)


def test_errors(root):
    built = []
    passthrough = '''calls = 0
handler = (err): calls++, 999.
("abc" length catch handler(), calls)
'''
    check(invoke("-I", "-e", passthrough), "(3, 0)")
    built.append((("-I", "-e", passthrough), "(3, 0)"))

    for source, expected in (
        ("1 / 0 catch 99", "99"),
        ("((1 / 0) catch (2 / 0)) catch 7", "7"),
    ):
        check(invoke("-I", "-e", source), expected)
        built.append((("-I", "-e", source), expected))

    report = '''report = (1 / 0) catch (err): ((err /kind string) + " " + (err /message string), err /line > 0, err /column > 0, err /cause == nil, err /value == nil).
report
'''
    expected = "(Runtime division by zero, true, true, true, true)"
    check(invoke("-I", "-e", report), expected)
    built.append((("-I", "-e", report), expected))

    propagation = '''boom = (): 1 / 0.
Boom = Class
Boom fail = (): boom().
Boom() fail() catch (err): err /message string.
'''
    check(invoke("-I", "-e", propagation), "division by zero")
    built.append((("-I", "-e", propagation), "division by zero"))

    raised = '''a = raise "boom" catch (err): (err /value string, err /message string, err /kind string).
Box = Class (code): /code = code.
b = raise(Box(42)) catch (err): err /value /code .
c = (raise 9 catch (err): raise(err /value) .) catch (err): err /value .
(a, b, c)
'''
    check(invoke("-I", "-e", raised), "((boom, boom, Raise), 42, 9)")
    built.append((("-I", "-e", raised), "((boom, boom, Raise), 42, 9)"))

    def uncaught(result):
        assert result.returncode != 0, result.stderr
        assert result.stderr == "<command line>:2:3: division by zero\n", result.stderr

    uncaught(invoke("-I", "-e", "n = 3\nn / 0"))
    direct = [(("-I", "-e", "n = 3\nn / 0"), uncaught)]

    gc = '''i = 0
while (i < 2000): junk = (i, " transient", (i, i)), i++.
kept = (1 / 0) catch (err): (err /message string, (i, i)).
kept
'''
    expected = "(division by zero, (2000, 2000))"
    check(invoke("-I", "-e", gc), expected)
    built.append((("-I", "-e", gc), expected))

    check_native(direct + built)

    test_error_cancellation(root)


def test_cli(root):
    child = root / "cli child.py"
    child.write_text(CLI_CHILD)
    bin_dir = root / "bin"
    bin_dir.mkdir()
    (bin_dir / "grappa-test-child").symlink_to(Path(sys.executable).resolve())
    for name in ("ls", "printf"):
        executable = shutil.which(name)
        assert executable is not None
        (bin_dir / name).symlink_to(Path(executable).resolve())
    (root / "my_folder").mkdir()
    probe = root / "cli.pn"
    probe.write_text(CLI_PROBE)
    expected = ("(linux, 1, true, true, 127, nil, success, diagnostic, 0, true, "
                "--name=two words::trailing, 1, true, known, live, 0)")
    env = dict(interpreted_environment(), PATH=str(bin_dir), GRAPPA_TEST_REMOVE="inherited")
    result = execute([GRAPPA, "-I", probe, "--", root, child],
                     env=env, text=True, capture_output=True, timeout=15)
    check(result, expected)
    check(invoke("run-native", "-I", probe, "--", root, child), expected)
    check(execute([GRAPPA, "-e", 'shell printf "%s:%s" "default CLI" works'],
                  env=env, text=True, capture_output=True, timeout=15), "default CLI:works")

    # A missing source file reports through the `grappa: ` diagnostic prefix.
    absent = execute([GRAPPA, str(root / "nope.pn")], text=True, capture_output=True, timeout=15)
    assert absent.returncode != 0 and absent.stderr.startswith("grappa: "), absent.stderr
    assert absent.stderr == f"grappa: {root / 'nope.pn'}: FileNotFound\n", absent.stderr

    setup = "cli = CLI(), cli extend systemCLI\n"
    py = sys.executable
    killed = 'import os, signal; os.kill(os.getpid(), signal.SIGTERM)'
    source = setup + 'result = cli run(Command(ARGV at 0, ("-c", ARGV at 1)))\n(result /exitCode, result /signal)'
    check(invoke("-I", "-e", source, "--", py, killed), "(nil, 15)")

    flood = 'import os; os.write(1, b"A" * 131072); os.write(2, b"B" * 131073)'
    source = setup + '''result = cli run(Command(ARGV at 0, ("-c", ARGV at 1), (stdout="capture", stderr="capture")))
    (result /exitCode, result /stdout kind, result /stdout length, result /stderr length)
'''
    check(invoke("-I", "-e", source, "--", py, flood), "(0, Bytes, 131072, 131073)")

    cat = shutil.which("cat")
    assert cat is not None
    infile = root / "CLI raw input"
    outfile = root / "CLI raw output"
    infile.write_bytes(b"Potion\x00\xff")
    source = setup + '''input = File(ARGV at 1, "r")
output = File(ARGV at 2, "w")
result = cli run(Command(ARGV at 0, (), (stdin=input, stdout=output)))
output write("!")
output close
input close
(result /exitCode, result /stdout)
'''
    check(invoke("-I", "-e", source, "--", cat, infile, outfile), "(0, nil)")
    assert outfile.read_bytes() == b"Potion\x00\xff!"

    for operation, args, diagnostic in (
        ('cli run(Command(ARGV at 0))', (root / "missing-cli-program",), "command executable not found"),
        ('cli run(Command(ARGV at 0, (), (cwd=ARGV at 1)))', (py, root / "missing-cli-cwd"),
         "could not enter command working directory"),
        ('cli run(Command(ARGV at 0, ("-c", ARGV at 1), (stdout="capture", stderr="capture", captureLimit=32)))',
         (py, flood), "command capture limit exceeded"),
        ('other = CLI(2), other extend systemCLI', (), "requested interface version"),
        ('Command("x", ("bad\\u0000arg",))', (), "cannot contain NUL"),
    ):
        result = invoke("-e", setup + operation, "--", *args)
        assert result.returncode != 0 and diagnostic in result.stderr, result.stderr
    test_cli_cancellation(root, "run")
    test_cli_cancellation(root, "streaming")
    test_cli_cancellation(root, "pipeline")


def test_command_dispatch(root):
    bash = shutil.which("bash")
    assert bash is not None
    bin_dir = root / "dispatch-bin"
    bin_dir.mkdir()
    for name in ("bash", "cat", "ls", "printf"):
        executable = shutil.which(name)
        assert executable is not None
        (bin_dir / name).symlink_to(Path(executable).resolve())
    (bin_dir / "argvchild").symlink_to(Path(sys.executable).resolve())
    child = root / "dispatch argv child.py"
    child.write_text(ARGV_CHILD)
    script = root / "dispatch_script"
    script.write_text(f"#!{sys.executable}\n" + ARGV_CHILD)
    script.chmod(0o700)
    existing = root / "dispatch existing"
    existing.write_text("ok\n")
    fake_run = bin_dir / "run"
    fake_run.write_text(f"#!{sys.executable}\nprint('fake run')\n")
    fake_run.chmod(0o700)

    interpreted_env = dict(interpreted_environment(), PATH=str(bin_dir))
    native_env = {key: value for key, value in os.environ.items() if key != "GRAPPA_ZIG"}
    native_env["PATH"] = f"{bin_dir}:{native_env.get('PATH', '')}"
    modes = (("interpreted", interpreted_env), ("native", native_env))
    setup = f'tools = CLI(options=(cwd="{root}", stdout="capture", stderr="capture"))\ntools extend systemCLI\n'

    def run(source, env, input=None):
        args = [GRAPPA]
        if env is native_env:
            args.append("run-native")
        args.extend(("-I", "-e", source))
        return execute(args, env=env, text=True, capture_output=True, input=input)

    built = []

    def both(source, expected):
        check(run(source, interpreted_env), expected)
        built.append((("-I", "-e", source), expected, {"env": native_env}))

    for program, code in (("/usr/bin/true", 0), ("true", 0), ("false", 1),
                          ("cd .", 0), ("ls -d .", 0)):
        both(setup + f"result = tools {program}\nresult /exitCode", str(code))
    both(setup + 'result = tools [ -f "dispatch existing" ]\nresult /exitCode', "0")
    both(setup + 'result = tools [ -f "dispatch missing" ]\nresult /exitCode', "1")
    source = setup + "result = tools read\nresult /exitCode"
    check(run(source, interpreted_env, input="a line\n"), "0")
    direct = [(("-I", "-e", source), "0", {"env": native_env, "input": "a line\n"})]

    def compare_argv(program, words, reference_program, prefix=()):
        reference = execute([bash, "-c", reference_program + ' "$@"', "argvchild", *prefix, *words],
                            cwd=root, env=interpreted_env, text=True, capture_output=True, timeout=15)
        assert reference.returncode == 0, reference.stderr
        source = setup + f"result = tools {program} " + " ".join(json.dumps(word) for word in (*prefix, *words))
        source += "\n(result /exitCode, result /stdout string)"
        both(source, f"(0, {reference.stdout})")

    compare_argv("argvchild", ("a name with spaces", "", "--", "a,b|c"), "argvchild", (str(child),))
    compare_argv("./dispatch_script", ("relative arg",), "./dispatch_script")
    compare_argv(str(script), ("absolute arg",), str(script))
    compare_argv('"cat"', ("dispatch existing",), "cat")

    both(setup + 'result = tools "run" x\n(result /exitCode, result /stdout string)', "(0, fake run\n)")
    both(setup + 'result = tools run(Command("printf", ("ok",), (stdout="capture")))\n'
         '(result /exitCode, result /stdout string)', "(0, ok)")
    both(setup + '''rows = tools pipe(Command("printf", ("%s\\n", "row")), stdout="lines") | collect
rows''', "(row)")
    both("5 |> 2", "7")
    check_native(direct + built)

BASH_CONTEXT_CHILD = """import os, sys
print(f"{sys.argv[1]}={os.environ.get(sys.argv[1])}")
"""

BASH_CONTEXT_SLEEPY = """import ctypes, os, sys, time
ctypes.CDLL(None).prctl(1, 9)
open(sys.argv[1], "w").write(str(os.getpid()))
sys.stdout.write("started\\n")
sys.stdout.flush()
time.sleep(60)
"""


def test_bash_context(root):
    assert shutil.which("bash") is not None
    git = Path(shutil.which("git")).resolve()
    bin_dir = root / "context-bin"
    bin_dir.mkdir()
    for name in ("bash", "sh", "cat", "wc", "git"):
        (bin_dir / name).symlink_to(Path(shutil.which(name)).resolve())
    for name in ("envchild", "sleepy"):
        (bin_dir / name).symlink_to(Path(sys.executable).resolve())
    child = root / "bash ctx child.py"
    child.write_text(BASH_CONTEXT_CHILD)
    sleepy = root / "bash ctx sleepy.py"
    sleepy.write_text(BASH_CONTEXT_SLEEPY)
    (root / "sub").mkdir()
    (root / "sub" / "note.txt").write_text("inside\n")
    (root / "sourced").mkdir()
    (root / "env.sh").write_text("export GRAPPA_SOURCED=yes\ncd sourced\n")
    repo = root / "context repo"
    repo.mkdir()
    git_env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    git_env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, LC_ALL="C")

    def git_run(*args):
        execute([git, *args], cwd=repo, env=git_env, capture_output=True, check=True, timeout=15)

    git_run("init", "-q")
    (repo / "tracked.txt").write_text("original\n")
    git_run("add", "--", "tracked.txt")
    (repo / "tracked.txt").write_text("modified\n")

    interpreted_env = dict(interpreted_environment(), PATH=str(bin_dir))
    native_env = {key: value for key, value in os.environ.items() if key != "GRAPPA_ZIG"}
    native_env["PATH"] = f"{bin_dir}:{native_env.get('PATH', '')}"
    modes = (("interpreted", interpreted_env), ("native", native_env))

    def run(source, env, args=()):
        argv = [GRAPPA]
        if env is native_env:
            argv.append("run-native")
        argv.extend(("-I", "-e", source))
        if args:
            argv.extend(("--", *args))
        return execute(argv, env=env, text=True, capture_output=True)

    built = []

    def native_case(source, expected, args=()):
        words = ("-I", "-e", source, *(("--", *args) if args else ()))
        built.append((words, expected, {"env": native_env}))

    def both(source, expected, args=()):
        check(run(source, interpreted_env, args), expected)
        native_case(source, expected, args)

    setup = 'cli = CLI(options=(stdout="capture", stderr="capture")), cli extend systemCLI\n'
    plain = "cli = CLI(), cli extend systemCLI\n"
    peer_setup = 'peer = CLI(options=(stdout="capture", stderr="capture")), peer extend systemCLI\n'
    here = os.getcwd()
    envchild = f'envchild "{child}"'

    both(setup + f'''cli cd "{root}"
cli cd sub
first = cli pwd
listing = cli cat "note.txt"
{peer_setup}stationary = peer pwd
(first /stdout string, listing /stdout string, stationary /stdout string)
''', f"({root}/sub\n, inside\n, {here}\n)")

    both(setup + f'''cli export "GRAPPA_CTX=lifted"
seen = cli {envchild} "GRAPPA_CTX"
cli unset "GRAPPA_CTX"
gone = cli {envchild} "GRAPPA_CTX"
{peer_setup}before = peer {envchild} "GRAPPA_CTX"
(seen /stdout string, gone /stdout string, before /stdout string)
''', "(GRAPPA_CTX=lifted\n, GRAPPA_CTX=None\n, GRAPPA_CTX=None\n)")

    both(setup + f'''cli cd "{root}"
cli source "{root}/env.sh"
seen = cli {envchild} "GRAPPA_SOURCED"
where = cli pwd
{peer_setup}before = peer {envchild} "GRAPPA_SOURCED"
(seen /stdout string, where /stdout string, before /stdout string)
''', f"(GRAPPA_SOURCED=yes\n, {root}/sourced\n, GRAPPA_SOURCED=None\n)")

    both(f'''first = CLI(options=(stdout="capture", stderr="capture")), first extend systemCLI
second = CLI(options=(stdout="capture", stderr="capture")), second extend systemCLI
first cd "{root}"
moved = first pwd
stationary = second pwd
(moved /stdout string, stationary /stdout string)
''', f"({root}\n, {here}\n)")

    failed_source = setup + f'''cli cd "{root}"
failed = cli cd missing-dir
after = cli pwd
failed /stderr string say
(failed /exitCode > 0, after /stdout string)
'''
    def failed_cd(result):
        assert result.returncode == 0, result.stderr
        assert "No such file or directory" in result.stdout, result.stdout
        assert result.stdout.endswith(f"(true, {root}\n)\n"), result.stdout

    failed_cd(run(failed_source, interpreted_env))
    native_case(failed_source, failed_cd)

    both(setup + f'''cli cd "{root}"
truth = cli true
falsehood = cli false
(truth /exitCode, falsehood /exitCode)
''', "(0, 1)")

    cancel_source = plain + f'''cli cd "{root}"
job = cli streaming sleepy "{sleepy}" "{root / 'bash-ctx.pid'}"
first = job /stdout read(8)
job cancel
result = job wait
(first string, result /signal, result /exitCode)
'''
    def cancelled(result):
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == "(started\n, 9, nil)", result.stdout
        pid_file = root / "bash-ctx.pid"
        assert pid_file.read_text().isdigit(), "the bash-routed child never started"
        assert not Path(f"/proc/{int(pid_file.read_text())}").exists(), "a bash-routed child was not reaped"

    cancelled(run(cancel_source, interpreted_env))
    native_case(cancel_source, cancelled)

    engaged = setup + f'cli cd "{root}"\n'
    for prefix in (setup, engaged):
        # `wc -c` prints its count with a trailing newline, and check() strips
        # the echoed value, so the expected text has no trailing newline.
        both(prefix + '''pipes = cli bash "-c" "echo hello | wc -c"
pipes /stdout string
''', "6")
        both(prefix + f'''cli bash "-c" "printf %s \\"$1\\" > '{root}/redirect.txt'" cli wrote
File("{root}/redirect.txt", "r") read(64)
''', "wrote")
        both(prefix + '''expanded = cli bash("-c", "printf \\"%s-%s\\" \\"$1\\" \\"$2\\"", "name", "potion", ARGV at 0)
expanded /stdout string
''', "potion-gamma", args=("gamma",))

    both(f'''command = gitStatus encode((directory=Directory("{repo}")))
rows = shell pipe(command) | where((row): (row at "worktreeStatus") == "M".) | take(1) | collect
row = rows at 0
(5 |> 2, rows length, row at "path", row at "worktreeStatus")
''', "(7, 1, tracked.txt, M)")
    check_native(built)


def test_cli_streaming(root):
    source = root / "cli-stream.pn"
    source.write_text(CLI_STREAM)
    payload = root / "binary-input"
    payload.write_bytes(bytes(range(256)) * 768)
    args = ("-I", source, "--", sys.executable, CLI_STREAM_CHILD, payload)
    expected = "(true, true, 196608, o, k, nil, 131073, true, 7, nil, true, true)"
    check(invoke(*args), expected)
    check(invoke("run-native", *args), expected)

    env = dict(interpreted_environment(), PATH=os.defpath)
    example = '''job = shell streaming cat
n = job /stdin write("hello")
job /stdin close
result = job wait
(n, job /stdout read(16) string, result /exitCode)
'''
    check(execute([GRAPPA, "-I", "-e", example], env=env, text=True, capture_output=True, timeout=15),
          "(5, hello, 0)")

    close_output = '''job = shell start(Command(ARGV at 0, ("-c", ARGV at 1), (stderr="capture")))
job /stdout close
job /stdout close
result = job wait
(job /stdout read, job /stderr, result /exitCode, result /stderr string)
'''
    closed_pipe_child = """import os, sys
sys.stdin.buffer.read()
try:
    os.write(1, b'stopped')
except BrokenPipeError:
    os.write(2, b'closed')
"""
    check(invoke("-I", "-e", close_output, "--", sys.executable, closed_pipe_child), "(nil, nil, 0, closed)")

    short_write = '''job = shell start(Command(ARGV at 0, ("-c", ARGV at 1)))
ready = job /stdout read(1)
n = job /stdin write("abc")
result = job wait
(ready string, n, result /exitCode)
'''
    check(invoke("-I", "-e", short_write, "--", sys.executable, 'import os; os.close(0); os.write(1,b"x")'),
          "(x, 0, 0)")

    cancel = '''job = shell start(Command(ARGV at 0, ("-c", "import time; time.sleep(60)")))
job cancel
result = job wait
(result /pid, result /signal, job /stdout read)
'''
    cancelled = invoke("-I", "-e", cancel, "--", sys.executable)
    assert cancelled.returncode == 0, cancelled.stderr
    pid, status, stream = cancelled.stdout.strip().strip("()").split(", ")
    assert status == "9" and stream == "nil" and not Path(f"/proc/{int(pid)}").exists(), cancelled.stdout

    reachable = '''startJob = ():
  job = shell start(Command(ARGV at 0, ("-c", "print('kept', end='')")))
  job /stdout
.
output = startJob()
i = 0
while (i < 1200): junk = (i, i), i++.
output read string
'''
    check(invoke("-I", "-e", reachable, "--", sys.executable), "kept")

    bounded = '''job = shell start(Command(ARGV at 0, ("-c", "print('x' * 10000)"), (captureLimit=32)))
job wait
'''
    failure = invoke("-e", bounded, "--", sys.executable)
    assert failure.returncode != 0 and "unread command stream limit exceeded" in failure.stderr, failure.stderr


def test_git_status(root):
    git = shutil.which("git")
    assert git is not None
    git = Path(git).resolve()
    repo = root / "répo with spaces"
    repo.mkdir()
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, LC_ALL="C")

    def git_run(*args):
        execute([git, *args], cwd=repo, env=env, capture_output=True, check=True, timeout=15)

    git_run("init", "-q")
    (repo / "old name.txt").write_text("same contents\n")
    modified = repo / "changed.txt"
    modified.write_text("original\n")
    git_run("add", "--", "old name.txt", "changed.txt")
    git_run("-c", "user.name=Potion Test", "-c", "user.email=potion@example.invalid", "commit", "-qm", "fixture")
    git_run("config", "status.renames", "true")
    renamed = "révision\nnew.txt"
    git_run("mv", "--", "old name.txt", renamed)
    modified.write_text("staged\n")
    git_run("add", "--", "changed.txt")
    modified.write_text("unstaged\n")
    untracked = "--notes π.txt"
    (repo / untracked).touch()

    source = root / "git-status.pn"
    source.write_text(GIT_STATUS)
    args = ("-I", source, "--", repo, git, renamed, untracked)
    expected = "(0, git-status-v1-z, 3, true, old name.txt, M, true, nil, true, 1, true, 2, 0, 2, true)"
    check(execute([GRAPPA, *args], env=dict(env, PATH="", GRAPPA_ZIG="/nonexistent/grappa-test-zig"),
                  text=True, capture_output=True, timeout=20), expected)
    check(execute([GRAPPA, "run-native", *args], env=env, text=True, capture_output=True), expected)

    encoded = '''defaults = gitStatus encode
optional = gitStatus encode((directory=nil, paths=(), includeUntracked=nil, executable=nil))
command = gitStatus encode((paths=("--flag", "", "with spaces"), includeUntracked=false))
argv = command argv
base = defaults argv
other = optional argv
(defaults /cwd, defaults /program, gitStatus /format, base at(3), other length,
 argv at(3), argv at(4), argv at(5), (argv at 6) == "", argv at(7))
'''
    check(invoke("-I", "-e", encoded),
          "(nil, git, git-status-v1-z, --untracked-files=all, 4, --untracked-files=no, --, --flag, true, with spaces)")

    without_repo = root / "not a repo"
    without_repo.mkdir()
    failure_source = '''command = gitStatus encode((directory=ARGV at 0, executable=ARGV at 1))
result = shell run(command)
'''
    report = execute([GRAPPA, "-I", "-e", failure_source + '(result /exitCode > 0, result /stderr string)',
                      "--", without_repo, git], env=env, text=True, capture_output=True, timeout=15)
    assert report.returncode == 0 and "(true, fatal: not a git repository" in report.stdout, report
    invalid_result = invoke("-e", failure_source + "gitStatus decode(result)", "--", without_repo, git)
    assert invalid_result.returncode != 0 and "Git status did not succeed" in invalid_result.stderr, invalid_result.stderr

    file_decode = '''input = File(ARGV at 0, "r")
gitStatus decode(input read(8192))
'''
    encoded_file = root / "git-status.bin"
    for bad, diagnostic in (
        (b"?? good\0ZZ bad\0", "byte 8: invalid status"),
        (b"?? unfinished", "byte 0: missing NUL terminator"),
        (b"R  new\0", "byte 7: missing NUL-terminated previous path"),
        (b"C  copy\0\0", "byte 8: empty previous path"),
    ):
        encoded_file.write_bytes(bad)
        result = invoke("-e", file_decode, "--", encoded_file)
        assert result.returncode != 0 and diagnostic in result.stderr, result.stderr
    encoded_file.write_bytes(b"C  copy\0source -> untouched\0UU conflict\0!! ignored\0?? raw\xff\0")
    decoded = execute([GRAPPA, "-I", "-e", file_decode, "--", encoded_file], capture_output=True, timeout=15)
    assert decoded.returncode == 0 and b"previousPath=source -> untouched" in decoded.stdout, decoded
    assert b"indexStatus=U, worktreeStatus=U" in decoded.stdout and b"path=raw\xff" in decoded.stdout, decoded

    for expression, diagnostic in (
        ('gitStatus encode((includeUntracked="yes"))', "includeUntracked must be Boolean"),
        ('gitStatus encode((directory=""))', "working directory cannot be empty"),
        ('gitStatus encode((paths="one"))', "paths must be a tuple"),
        ('gitStatus encode((paths=(42,)))', "expected a command string"),
        ('gitStatus encode((unknown=true))', "unknown Git status option 'unknown'"),
        ('gitStatus decode(shell run(Command(ARGV at 0, ("--version",), (stdout="capture"))))',
         "expects a result from a Git status command"),
    ):
        rejected = invoke("-e", expression, "--", git)
        assert rejected.returncode != 0 and diagnostic in rejected.stderr, rejected.stderr

    fake = root / "fake git"
    fake.write_text("#!/bin/sh\nprintf 'git version 2.10.0\\n'\n")
    fake.chmod(0o700)
    old = invoke("-e", failure_source, "--", repo, fake)
    assert old.returncode != 0 and "requires Git 2.11 or later" in old.stderr, old.stderr
    sleep = shutil.which("sleep")
    assert sleep is not None
    fake.write_text(f"#!/bin/sh\nexec {sleep} 60\n")
    timeout = execute([GRAPPA, "-e", failure_source, "--", repo, fake], text=True, capture_output=True, timeout=12)
    assert timeout.returncode != 0 and "command version probe timed out" in timeout.stderr, timeout.stderr


def test_cli_pipelines(root):
    source = root / "cli-pipe.pn"
    source.write_text(CLI_PIPE)
    payload = root / "json-pipe-input"
    payload.write_bytes(b"x" * 196608)
    args = ("-I", source, "--", sys.executable, CLI_PIPE_CHILD, payload)
    expected = "((ok, , last), (x y, -z), 0, nil, diagnostic)"
    env = dict(interpreted_environment(), PATH=os.defpath)
    check(execute([GRAPPA, *args], env=env, text=True, capture_output=True, timeout=15), expected)
    check(invoke("run-native", *args), expected)

    child = root / "split status"
    marker = root / "split-status-child.pid"
    child.write_text(f"""#!{sys.executable}
import os, sys, time
from pathlib import Path

Path({str(marker)!r}).write_text(str(os.getpid()))
if sys.argv[1] == '--version':
    print('git version 2.40.0')
    sys.exit()
for fragment in (b'R  ' + b'x' * 9000 + b'\\0', b'old\\0', b'?? another\\0'):
    os.write(1, fragment)
    time.sleep(.05)
time.sleep(60)
""")
    child.chmod(0o700)
    command = '''command = gitStatus encode((executable=ARGV at 0))
source = shell pipe(command)
'''
    for ending, expected in (("take(0) | count", "(0, nil)"), ("take(1) | collect", "(9000, old, nil)")):
        if ending.startswith("take(0)"):
            script = command + f"count = source | {ending}\n(count, source /result)"
        else:
            script = command + f'''rows = source | {ending}
row = rows at 0
path = row at "path"
(path length, row at("previousPath"), source /result)
'''
        check(execute([GRAPPA, "-I", "-e", script, "--", child], env=env, text=True, capture_output=True, timeout=8),
              expected)
        if ending.startswith("take(0)"):
            assert not marker.exists(), "a command started for take(0)"
        else:
            assert not Path(f"/proc/{int(marker.read_text())}").exists(), "an early stop leaked the child"

    failed = invoke("-e", command + "source | map((row): 1 / 0.) | collect", "--", child)
    assert failed.returncode != 0 and "division by zero" in failed.stderr, failed.stderr
    assert not Path(f"/proc/{int(marker.read_text())}").exists(), "a downstream failure leaked the child"

    malformed = root / "malformed status"
    malformed.write_text("#!/bin/sh\nif [ \"$1\" = --version ]; then printf 'git version 2.40.0\\n'; else printf '?? ok\\000R  new\\000old'; fi\n")
    malformed.chmod(0o700)
    failure = invoke("-e", command + "source | count", "--", malformed)
    assert failure.returncode != 0 and f"stdout from '{malformed}' at byte 13: missing NUL-terminated previous path" in failure.stderr, failure.stderr

    returned = '''source = shell pipe(Command(ARGV at 0, ("-c", ARGV at 1)), stdout="lines", requireSuccess=false)
rows = source | collect
i = 0
while (i < 1200): junk = (i, i), i++.
result = source /result
(rows, result /exitCode, result /stderr string)
'''
    nonzero = 'import sys; print("partial"); sys.stderr.write("reason"); sys.exit(7)'
    check(invoke("-I", "-e", returned, "--", sys.executable, nonzero), "((partial), 7, reason)")
    rejected = invoke("-e", returned.replace(", requireSuccess=false", ""), "--", sys.executable, nonzero)
    assert rejected.returncode != 0 and "exited with status 7" in rejected.stderr, rejected.stderr

    half_close = '''source = shell pipe(Command(ARGV at 0, ("-c", ARGV at 1)), input=items(("a", "b")), stdin="lines", stdout="lines")
count = source | count
(count, source /result /exitCode)
'''
    reads_after_close = 'import os, sys; os.close(1); assert sys.stdin.read() == "a\\nb\\n"'
    check(invoke("-I", "-e", half_close, "--", sys.executable, reads_after_close), "(0, 0)")

    for expression, diagnostic in (
        ('shell pipe(Command(ARGV at 0))', "requires stdout"),
        ('shell pipe(Command(ARGV at 0), input=items((1,)), stdout="lines")', "requires input and a stdin encoder together"),
        ('shell pipe(Command(ARGV at 0), input=items((1,)), stdin="lines", stdout="lines") | count', "stdin item 1"),
        ('shell pipe(Command(ARGV at 0, ("-c", "print(12345)"), (captureLimit=3)), stdout="lines") | count', "exceeds the command buffer limit"),
    ):
        args = (shutil.which("cat"),) if "stdin item" in diagnostic else (sys.executable,)
        invalid = invoke("-e", expression, "--", *args)
        assert invalid.returncode != 0 and diagnostic in invalid.stderr, invalid.stderr


def test_stabilization_regressions(root):
    built = []
    assert shutil.which("bash") is not None
    bin_dir = root / "stab-bin"
    bin_dir.mkdir()
    for name in ("bash", "sh", "env", "pwd", "printf"):
        (bin_dir / name).symlink_to(Path(shutil.which(name)).resolve())
    work = root / "stab-work"
    (work / "dir with space").mkdir(parents=True)
    (work / "sub").mkdir()
    tool = work / "dir with space" / "tool.sh"
    tool.write_text('#!/bin/sh\necho "tool-ran:$1"\n')
    tool.chmod(0o700)
    (work / "noisy_env.sh").write_text(
        'echo "loading environment"\nexport GRAPPA_NOISY_TEST=hello\ncd ' + str(work) + '\n')

    # Bare spaced-literal single evaluation, probeCli local shadowing, and the
    # tuple delete-vs-remove cap() trimming pattern, in one combined script.
    core = f'''say "hi"
print "hi"
calls = 0
f = (s): calls++, s.
r1 = f "hello"
r2 = f true
own = 0
shell = (x): own++, "local:" + x.
greeted = shell "echo"
box = CLI(options=(env=(PATH="{bin_dir}"), stdout="capture", stderr="capture"))
box extend systemCLI
r = box "printf" "%s" "captured"
log = ()
j = 0
while (j < 205): log push(j), j++.
while (log length > 200): log delete(0).
trimmed = log length
first = log at 0
last = log at 199
(r1, r2, calls, greeted, own, r /exitCode, r /stdout string, trimmed, first, last)
'''
    expected = "hi\nhi(hello, true, 2, local:echo, 1, 0, captured, 200, 5, 204)"
    check(invoke("-I", "-e", core), expected)
    built.append((("-I", "-e", core), expected))

    # Native and interpreted catch control flow, local `shell` CLI shadowing,
    # >=16 generated functions (no `fn f16` Zig primitive shadowing), and the
    # Io write diagnostic.
    spilled = ""
    spilled_arg = ""
    spilled_value = ""
    if Path("/dev/full").exists():
        spilled = 'spilled = File("/dev/full", "w") write("hello") catch (e): (e /kind, e /message).\n'
        spilled_arg = ", spilled"
        spilled_value = ", (Io, could not write file)"
    flow = f'''shell = CLI(options=(env=(PATH="{bin_dir}"), stdout="capture", stderr="capture"))
shell extend systemCLI
local_cli = shell "printf" "%s" "local-cli"
i = 0
ran = 0
caught = 0
while (i < 3):
  i++
  | break, ran = ran + 1, 1 / 0 . catch (err): caught = 1.
.
broke = (i, ran, caught)
i = 0
ran = 0
caught = 0
while (i < 3):
  i++
  | continue, ran = ran + 1, 1 / 0 . catch (err): caught = 1.
.
went = (i, ran, caught)
escape = (): ((return 42) catch 0) catch 1, 99.
escaped = escape()
i = 0
while (i < 3):
  i++
  (((break) catch 0) catch 1) catch 2
.
deep = i
i = 0
kept = 0
while (i < 3):
  i++
  ((continue) catch 0) catch 1
  kept = kept + 10
.
skip = kept
c1 = (): 1., c2 = (): 2., c3 = (): 3., c4 = (): 4.
c5 = (): 5., c6 = (): 6., c7 = (): 7., c8 = (): 8.
many = c1() + c8()
{spilled}(local_cli /exitCode, local_cli /stdout string, broke, went, escaped, deep, skip, many{spilled_arg})
'''
    expected = f"(0, local-cli, (1, 0, 0), (3, 0, 0), 42, 1, 0, 9{spilled_value})"
    check(invoke("-I", "-e", flow), expected)
    built.append((("-I", "-e", flow), expected))

    # Bash context hardening and usesCommandFallback for lobby builtins.
    bash_source = f'''c = CLI(options=(cwd="{work}", env=(FOO="initial"), stdout="capture", stderr="capture"))
c extend systemCLI
noisy = c source "{work}/noisy_env.sh"
kept = c bash "-c" "printf %s \\"$GRAPPA_NOISY_TEST\\""
tool = c "{work}/dir with space/tool.sh" ok
injected = c "true; echo INJECTED"
c export "FOO=updated"
exported = c bash "-c" "printf %s \\"$FOO\\""
c unset "FOO"
cleared = c bash "-c" "printf %s \\"$FOO\\""
state = if (cleared /stdout string == ""): "UNSET". else: "LEAK".
percmd = c run(Command("bash", ("-c", "printf %s \\"$FOO\\""), (env=(FOO="per-cmd"), stdout="capture")))
c cd sub
place = c pwd
e1 = c eval "echo hi"
e2 = c eval("echo hi")
res = shell read -r line
(noisy /exitCode, noisy /stdout string == "loading environment\\n", kept /stdout string, tool /exitCode, tool /stdout string, injected /exitCode, injected /stdout string == "", exported /stdout string, state, percmd /stdout string, place /stdout string == "{work}/sub\\n", e1 /exitCode, e1 /stdout string, e2 /exitCode, e2 /stdout string, res /exitCode)
'''
    bash_expected = ('(0, true, hello, 0, tool-ran:ok\n, 127, true, updated, UNSET, per-cmd, true, '
                     '0, hi\n, 0, hi\n, 0)')
    interpreted_env = dict(interpreted_environment(), PATH=str(bin_dir))
    native_env = {key: value for key, value in os.environ.items() if key != "GRAPPA_ZIG"}
    native_env["PATH"] = f"{bin_dir}:{native_env.get('PATH', '')}"

    def run(source, env, stdin=None):
        argv = [GRAPPA]
        if env is native_env:
            argv.append("run-native")
        argv.extend(("-I", "-e", source))
        return execute(argv, env=env, text=True, capture_output=True, input=stdin)

    check(run(bash_source, interpreted_env, stdin="hello\n"), bash_expected)
    built.append((("-I", "-e", bash_source), bash_expected, {"env": native_env, "input": "hello\n"}))
    check_native(built)


def test_load_globals(root):
    # plans/remediation.md P1 / plans/binding.md §10 rows 1-9, both backends.
    (root / "mod_values.pn").write_text('''answer = 42
one = (): 1.
counter = 99
Answer = 42
One = (): 1.
Counter = 99
Item = Class: /tag = "ok".
''')
    body = '''sum = (xs):
  acc = 0
  i = 0
  while (i < xs length): acc += xs[i], i++.
  acc
.
'''
    (root / "mod_early.pn").write_text(body + "Mean = (xs): sum(xs) / (xs length).\n")
    (root / "mod_late.pn").write_text("Mean = (xs): sum(xs) / (xs length).\n" + body)

    loader = root / "loader.pn"
    loader.write_text('''why = (e): e /message.
counter = 0
Counter = 0
load "mod_values"
load "mod_early"
answerread = answer catch why
oneread = one() catch why
itemread = Item() /tag
counterread = counter
counterwrite = Counter
meanread = Mean((10, 18))
getter = (): later.
later = 5
lateread = getter() catch why
fact = (n): if (n <= 1): 1. else: n * fact(n - 1)..
factread = fact(5)
X = 100
F = (X): X + 1.
shadow = (F(1), X)
"EvalUpper = 7\\neval_lower = 8" eval
(answerread, oneread, itemread, counterread, counterwrite, meanread, lateread, factread, shadow, EvalUpper, eval_lower catch why)
''')
    expected = (
        "(Lobby does not understand answer, Lobby does not understand one, ok, 0, 99, 14, "
        "Lobby does not understand later, 120, (2, 100), 7, Lobby does not understand eval_lower)"
    )
    check(invoke("-I", loader), expected)
    check(invoke("run-native", "-I", loader), expected)

    # Row 4: a loaded Mean calling a later sibling sum fails at the division.
    late_caller = root / "late_caller.pn"
    late_caller.write_text('load "mod_late"\nMean((10, 18))\n')
    for mode in ((), ("run-native",)):
        result = invoke(*mode, late_caller)
        assert result.returncode != 0, result.stdout
        assert result.stderr == f"{root / 'mod_late.pn'}:1:14: Lobby does not understand sum\n", result.stderr

    # Row 9: incrementing an unbound lowercase name is a bind-time diagnostic.
    for mode in (("check",), ("run-native",)):
        result = invoke(*mode, "-e", "x++")
        assert result.returncode != 0
        assert "<command line>:1:1: unknown assignment target" in result.stderr, result.stderr

    # Computed loads: interpreted only; native compiles the diagnostic in.
    computed = root / "computed.pn"
    computed.write_text('name = "mod_" + "values"\nload(name)\nAnswer\n')
    check(invoke("-I", computed), "42")
    native_computed = invoke("run-native", "-I", computed)
    assert native_computed.returncode != 0
    assert "runtime source and extension loading are unavailable" in native_computed.stderr, native_computed.stderr


def test_message_resolution(root):
    """Pins plans/message-resolution.md: `?` mirrors `send` resolution exactly.

    Rows verified by probe in both modes before pinning: the changed answers
    are `5 ?Answer` (globals fallback now counts), `5 ?extend` (step 4
    dispatches extend unconditionally), and CLI-receiver queries that `send`
    would turn into shell commands (`c ?read`); everything else is preserved.
    """
    script = root / "message_resolution.pn"
    script.write_text(
        "why = (e): e /message.\n"
        "Answer = 42\n"
        "a = 5 ?Answer\n"
        "a say\n"
        "b = 5 Answer\n"
        "b say\n"
        "c = nil ?Answer\n"
        "c say\n"
        "d = 5 ?extend\n"
        "d say\n"
        "e = 5 ?Nosuch\n"
        "e say\n"
        "f = 5 Nosuch catch why\n"
        "f say\n"
        "g = Lobby ?Answer\n"
        "g say\n"
        "h = CLI()\n"
        "i = h ?read\n"
        "i say\n"
        "j = h ?run\n"
        "j say\n"
        "k = nosuchname(1, 2) catch why\n"
        "k say\n"
    )
    expected = (
        "true\n42\ntrue\ntrue\nfalse\nInteger does not understand Nosuch\ntrue\nfalse\ntrue\n"
        "Lobby does not understand nosuchname"
    )
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)


def test_does_not_understand(root):
    """`doesNotUnderstand` takes what its receiver does not answer, before the
    lobby's builtins and globals, and `?` stays false for it."""
    script = root / "understand.pn"
    script.write_text(
        'Try = (block): block() catch (e): e /message say..\n'
        'Proxy = Class (target): /target = target.\n'
        'Proxy doesNotUnderstand = (name, arguments): name + " " + (arguments string).\n'
        'Proxy known = (): "known".\n'
        'Zed = 1\n'
        'p = Proxy(5)\n'
        'p copi say\n'
        'p copi("a", 2) say\n'
        'p copi(to="b") say\n'
        'Try((): p copi("a", to="b").)\n'
        'p known say\n'
        'p Zed say\n'
        'p number("5") say\n'
        '(p ?copi, p ?doesNotUnderstand, p ?known) say\n'
        '(p ?copi(1)) say\n'
        'Sub = Proxy Class\n'
        'Sub(1) what say\n'
        'Quiet = Mixin()\n'
        'Quiet doesNotUnderstand = (name, arguments): "quiet".\n'
        'Box = Class (): /x = 1.\n'
        'Box extend Quiet\n'
        'Box() anything say\n'
        'Proxy meta doesNotUnderstand = (name, arguments): "class " + name.\n'
        'Proxy what say\n'
        # A name without a receiver: the hook only when nothing else answers.
        'Twice = (n): n * 2.\n'
        'Proxy inside = (): (Zed, Twice(4), number("5"), zork, zork(1), self Zed).\n'
        'p inside say\n'
    )
    expected = (
        "copi ()\n"
        "copi (a, 2)\n"
        "copi (to=b)\n"
        "doesNotUnderstand takes positional or named arguments, not both\n"
        "known\n"
        "Zed ()\n"
        "number (5)\n"
        "(false, true, true)\n"
        "(nil)\n"
        "what ()\n"
        "quiet\n"
        "class what\n"
        "(1, 8, 5, zork (), zork (1), Zed ())"
    )
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)


def test_unanswered(root):
    """A message that nothing answers fails, naming the receiver; `nil` and
    `?` stay quiet."""
    (root / "secret.pn").write_text("export Shown\nShown = 1\nHidden = 2\n")
    script = root / "unanswered.pn"
    script.write_text(
        'Try = (block): block() catch (e): e /message say..\n'
        'load "secret" as c\n'
        'Square = Class (side): /side = side.\n'
        'Try((): Path("a") copi("b").)\n'
        'Try((): foo.)\n'
        'Try((): foo(1).)\n'
        'Try((): Square(1) zed.)\n'
        'Try((): Square zed.)\n'
        'Try((): 5 zed.)\n'
        'Try((): "a" lenght.)\n'
        'Try((): (1, 2) zed(3).)\n'
        'Try((): c Hidden.)\n'
        'c Shown say\n'
        'nil foo say\n'
        'nil foo(1) bar say\n'
        's = Square(1)\n'
        '(s ?zed, s ?zed(1), s /zed) say\n'
    )
    expected = (
        "Path does not understand copi\n"
        "Lobby does not understand foo\n"
        "Lobby does not understand foo\n"
        "Square does not understand zed\n"
        "Square does not understand zed\n"
        "Integer does not understand zed\n"
        "String does not understand lenght\n"
        "Tuple does not understand zed\n"
        "secret does not understand Hidden\n"
        "1\n"
        "nil\n"
        "nil\n"
        "(false, nil, nil)"
    )
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)

    # Uncaught, it ends the program and says where.
    uncaught = root / "uncaught.pn"
    uncaught.write_text('"before" say\n5 zed\n"after" say\n')
    for command in (("-I",), ("run-native", "-I")):
        result = invoke(*command, uncaught)
        assert result.returncode != 0, result.stdout
        assert result.stdout == "before\n", result.stdout
        assert f"{uncaught}:2:" in result.stderr and "Integer does not understand zed" in result.stderr, result.stderr


MIXIN_EXTEND = """Person = Class (name): /name = name.
Kid = Person Class
rows = ((name="a"), (name="b"))
record = (name="c")
ann = Person("ann")
rows extend relalg
record extend relalg
ann extend relalg
Person extend relalg
Kid extend relalg
(rows count, record count, ann count, Person("p") count, Kid("bo") count) say
client = CLI(version=1)
((client extend systemCLI) == client) at 0 say
report = (err): err /message string say.
(rows extend 5) catch report
(rows extend) catch report
(rows extend(mixin=relalg)) catch report
(5 extend relalg) catch report
(Lobby extend relalg) catch report
(Tuple extend relalg) catch report
numbers = (1, 2)
(numbers extend relalg) catch report
(5 extend systemCLI) catch report
(client extend relalg) catch report
(client extend 5) catch report
(client extend(nil)) catch report
(client extend(systemCLI, systemCLI)) catch report
future = CLI(version=2)
(future extend systemCLI) catch report
"""

MIXIN_USER = """load "mixin_cup" as shapes
report = (err): err /message string say.
why = (err): err /message.
names = ("area", "label")
Describable = Mixin(requires=names)
names put(index=0, value="changed")
Describable describe = (): (self label) + ": " + (self area string).
Square = Class (side): /side = side.
Square area = (): /side * /side.
Square label = (): "square".
early = Square(2)
(early ?describe) say
Square extend Describable
Square(3) describe say
(early describe, early ?describe) say
(((Square extend Describable) == Square) at 0, Describable kind, Describable is(Mixin), Describable is(Class),
 early is(Describable), early is(Square)) say
Describable later = (): "added later".
early later say
Square extend Describable
Other = Class (): /x = 1.
(Other extend Describable) catch report
Other area = (): 1.
(Other extend Describable) catch report
volume = 5
Voluminous = Mixin(("volume",))
Voluminous pour = (): "poured".
(Square extend Voluminous) catch report
(early is(Voluminous), early ?pour, early pour catch why) say
Own = Mixin(("own",))
Own own = (): 1.
(Square extend Own) catch report
(Square extend(Mixin(("nameless",)))) catch report
Sturdy = Square Class
Inherits = Mixin(requires=("area", "string", "kind", "describe"))
Sturdy extend Inherits
(Sturdy(4) describe, Sturdy(4) is(Inherits), Sturdy(4) is(Describable)) say
Counted = Mixin(("count",))
Bag = Class (n): /n = n.
(Bag extend Counted) catch report
Bag extend relalg
Bag extend Counted
(Bag(1) is(Counted), Bag(1) count) say
Base = Class (): /x = 1.
Base greet = (): "parent".
Child = Base Class
First = Mixin(overrides=("greet",))
First greet = (): "first".
First one = (): "one".
Second = Mixin(requires=("one",))
Second greet = (): "second".
(Child extend Second) catch report
Child extend First
a = Child() greet
(Child extend Second) catch report
b = Child() greet
Child greet = (): "own".
(a, b, Child() greet, Base() greet) say
Tally = Class (n): /n = n.
Tally count = (): 99.
Tally extend relalg
Tuple count = (): 77.
rows = ((name="a"), (name="b"))
plain = (1, 2, 3)
rows extend relalg
(Tally(1) count, rows count, plain count) say
(Describable()) catch report
(Describable Class) catch report
(Mixin(1)) catch report
(Mixin("area")) catch report
(Mixin(requires=(x="y"))) catch report
(Mixin(("area", ""))) catch report
(Mixin(("area", 2))) catch report
(Mixin(foo=1)) catch report
(Mixin(("a",), ("b",))) catch report
(Describable extend Describable) catch report
(Describable extend relalg) catch report
(early extend Describable) catch report
(Integer extend Describable) catch report
(5 extend Describable) catch report
meta = Square meta
(meta extend Describable) catch report
(Square extend(mixin=Describable)) catch report
(Square extend(Describable, Describable)) catch report
client = CLI(version=1)
(client extend Describable) catch report
(Mixin(nil) kind, Mixin() kind, Mixin(requires=nil) kind, Describable /requires) say
keep = ():
  Local = Mixin(("ar" + "ea", "la" + "bel"))
  Local tag = (): "tag:" + (self label).
  Square extend Local
  Mixin(("ar" + "ea",))
.
pending = keep()
i = 0
while (i < 3000): junk = (i, " transient", (i, i), Mixin(("j" + "unk",))), i++.
Kept = Square Class
Kept extend pending
(early tag, Kept(5) describe, Kept(5) is(pending)) say
Other label = (): "other".
(Other extend Describable) catch report
Other() describe say
Bare = Class (): /x = 1.
(Bare extend pending) catch report
Sphere = Class (r): /r = r.
Sphere area = (): /r * 3.
Sphere label = (): "sphere".
Shown = shapes Shown
Sphere extend Shown
(Sphere(2) show_area, Sphere(2) is(Shown)) say
Sphere extend Describable
Sphere(1) describe say
"""

MIXIN_CUP = """export Shown
Shown = Mixin(requires=("area", "label"))
Shown show_area = (): (self label) + "=" + (self area string).
"""


MIXIN_COLLIDE = """report = (err): err /message string say.
Square = Class (side): /side = side.
Square title = (): "square".
Loud = Mixin()
Loud string = (): "loud".
Loud title = (): "loud title".
Loud hum = (): "hum".
(Square extend Loud) catch report
(Square(1) is(Loud), Square(1) ?hum, Square(1) title) say
Printable = Mixin(requires=("title",), overrides=("string", "nothing"))
Printable string = (): "<" + (self title) + ">".
Square extend Printable
Square(1) string say
Again = Mixin(overrides=("string", "title"))
Again string = (): "again".
Again title = (): "again".
(Square extend Again) catch report
Square(1) string say
Square string = (): "own".
Square extend Printable
Square(1) string say
Base = Class (): /x = 1.
Base greet = (): "parent".
Child = Base Class
Plain = Mixin()
Plain greet = (): "plain".
(Child extend Plain) catch report
Bold = Mixin(overrides=("greet",))
Bold greet = (): "bold".
Child extend Bold
(Child() greet, Base() greet) say
Late = Base Class
Late greet = (): "late".
(Late extend Bold) catch report
Rows = Class (n): /n = n.
Rows extend relalg
Counted = Mixin()
Counted count = (): 7.
(Rows extend Counted) catch report
Counting = Mixin(overrides=("count",))
Counting count = (): 7.
Rows extend Counting
Rows(1) count say
Grows = Mixin()
Grows one = (): 1.
A = Class (): /x = 1.
A two = (): "own two".
B = Class (): /x = 1.
A extend Grows
B extend Grows
Try = (block): block() catch (e): e /message say..
Try((): Grows two = (): 2..)
(B() ?two, A() two) say
(Grows def("two", (): 2.)) catch report
(Grows def("string", (): "s".)) catch report
Grows three = (): 3.
Grows one = (): 11.
(A() three, B() one) say
A one = (): "A one".
Grows one = (): 111.
(A() one, B() one) say
Parent = Class (): /x = 1.
Kid = Parent Class
Kid greet = (): "kid".
Parent extend Bold
(Kid() greet, Parent() greet) say
greet = 5
Free = Class (): /x = 1.
Free extend Plain
Free() greet say
Heir = Free Class
Heir extend Plain
(Heir() greet, Heir() is(Plain)) say
(Free extend(Mixin(requires=("zed",)))) catch report
(Mixin(overrides=("a", 2))) catch report
(Mixin(overrides=(x="y"))) catch report
(Mixin(("a",), requires=("b",))) catch report
(Mixin(overrides=("a",), overrides=("b",))) catch report
Mixin(("a",), overrides=("b",)) kind say
"""

RELALG_REFUSED = "relalg requires a record, a tuple of records, or a record declaration"


def test_mixins(root):
    """`extend` and mixins (plans/mixins.md), in both modes. The first program
    pins the built-in mixins, `relalg` and `systemCLI`, with the diagnostics of
    `relalg.extend` and `cli.extend`; the second covers user mixins with
    `requires`, including one exported by a cup."""
    script = root / "mixin_extend.pn"
    script.write_text(MIXIN_EXTEND)
    expected = "\n".join((
        "(2, 1, 1, 1, 1)",
        "true",
        "extend expects a mixin",
        "extend expects a mixin",
        "extend expects a mixin",
        RELALG_REFUSED,
        RELALG_REFUSED,
        RELALG_REFUSED,
        "relalg rows must be named tables or record instances",
        "a CLI backend extends a CLI object",
        "extend expects a CLI backend mixin",
        "extend expects a CLI backend mixin",
        "extend expects a CLI backend mixin",
        "extend expects a CLI backend mixin",
        "CLI backend does not support the requested interface version",
    ))
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)

    # User mixins with `requires`.
    (root / "mixin_cup.pn").write_text(MIXIN_CUP)
    script = root / "mixin_user.pn"
    script.write_text(MIXIN_USER)
    refused = "Mixin requires expects a tuple of message names"
    expected = "\n".join((
        "(false)",
        "square: 9",
        "(square: 4, true)",
        "(true, Mixin, true, false, true, true)",
        "added later",
        "Describable requires: area, label",
        "Describable requires: label",
        "Voluminous requires: volume",
        "(false, false, Square does not understand pour)",
        "Own requires: own",
        "mixin requires: nameless",
        "(square: 16, true, true)",
        "Counted requires: count",
        "(true, 1)",
        "Second requires: one",
        "Second collides with: greet",
        "(first, first, own, parent)",
        "(99, 2, 77)",
        "a mixin cannot be instantiated",
        "a mixin cannot be a parent class",
        refused,
        refused,
        refused,
        refused,
        refused,
        "Mixin accepts only requires and overrides",
        "Mixin accepts only requires and overrides",
        "a mixin extends a class",
        RELALG_REFUSED,
        "a mixin extends a class",
        "a mixin extends a class",
        "a mixin extends a class",
        "a mixin extends a class",
        "extend expects a mixin",
        "extend expects a mixin",
        "extend expects a CLI backend mixin",
        "(Mixin, Mixin, Mixin, nil)",
        "(tag:square, square: 25, true)",
        "other: 1",
        "mixin requires: area",
        "(sphere=6, true)",
        "sphere: 3",
    ))
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)


def test_mixin_collisions(root):
    """A mixin never takes over a message silently: `extend` and later
    definitions refuse collisions unless `overrides` names them."""
    script = root / "mixin_collide.pn"
    script.write_text(MIXIN_COLLIDE)
    expected = "\n".join((
        "Loud collides with: string, title",
        "(false, false, square)",
        "<square>",
        "Again collides with: string, title",
        "<square>",
        "own",
        "Plain collides with: greet",
        "(bold, parent)",
        "Bold collides with: greet",
        "Counted collides with: count",
        "7",
        "Grows collides with: two",
        "(false, own two)",
        "Grows collides with: two",
        "Grows collides with: string",
        "(3, 11)",
        "(A one, 111)",
        "(kid, bold)",
        "plain",
        "(plain, true)",
        "mixin requires: zed",
        "Mixin overrides expects a tuple of message names",
        "Mixin overrides expects a tuple of message names",
        "duplicate argument",
        "duplicate argument",
        "Mixin",
    ))
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)


CUP_COLLIDE = """report = (err): err /message string say.
Try = (block): block() catch (e): e /message say..
String trim = (): "mine".
Try((): load "adds" as a.)
("x" trim, "x" ?shout) say
load "fine" as f
("hi" whisper, 4 twice) say
Try((): load "other" as o.)
4 twice say
String whisper = (): "program".
"hi" whisper say
load "late" as late
Try((): late Install().)
"hi" whisper say
Rows = Class (n): /n = n.
Counted = Mixin()
Counted count = (): 7.
Rows extend Counted
(Rows extend relalg) catch report
one = Rows(1)
(one extend relalg) catch report
one count say
Open = Class (n): /n = n.
Counting = Mixin(overrides=("count",))
Counting count = (): 7.
Open extend Counting
Open extend relalg
Open(1) count say
Own = Class (n): /n = n.
Own extend Counted
Own count = (): 9.
Own extend relalg
Own(1) count say
"""


def test_cup_collisions(root):
    """A cup never replaces a message of a built-in kind silently, and a failed
    load leaves the kinds as they were; `relalg` refuses a mixin's message."""
    (root / "adds.pn").write_text('export Adds\nAdds = 1\nString shout = (): self + "!".\nString trim = (): "cup".\n')
    (root / "fine.pn").write_text('export Fine\nFine = 1\nString whisper = (): "(" + self + ")".\nString whisper = (): "((" + self + "))".\nInteger twice = (): self * 2.\n')
    (root / "other.pn").write_text('export Other\nOther = 1\nInteger twice = (): 0.\n')
    (root / "late.pn").write_text('export Install\nInstall = (): String whisper = (): "late"..\n')
    script = root / "cup_collide.pn"
    script.write_text(CUP_COLLIDE)
    expected = "\n".join((
        "adds collides with: String trim",
        "(mine, false)",
        "(((hi)), 8)",
        "other collides with: Integer twice",
        "8",
        "program",
        "late collides with: String whisper",
        "program",
        "relalg collides with: count",
        "relalg collides with: count",
        "7",
        "7",
        "9",
    ))
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)


def test_main(root):
    """`Main` is true only in the unit that was run directly, a file that
    assigns `Main` keeps ordinary lookup, and `export` in a file run directly
    publishes nothing but pre-binds its scopes like a cup."""
    module = root / "main_mod.pn"
    module.write_text(
        "export Where, Closure\n"
        "Where = (): later().\n"
        "Closure = (): Main.\n"
        "Main say\n"
        "Closure() say\n"
        'seen = "Main" eval\n'
        "seen say\n"
        "ARGV length say\n"
        'later = (): if Main: "direct". else: "loaded"..\n'
        "if Main:\n"
        "  Where() say\n"
        ".\n"
    )
    bare = root / "main_bare.pn"
    bare.write_text('load "main_mod"\nClosure() say\nMain say\n')
    aliased = root / "main_as.pn"
    aliased.write_text('load "main_mod" as m\nm Where() say\nm Closure() say\nMain say\n')
    direct = lambda count: f"true\ntrue\nfalse\n{count}\ndirect"
    loaded = lambda count: f"false\nfalse\nfalse\n{count}"
    built = []

    def both(args, expected):
        check(invoke("run", *args), expected)
        built.append((args, expected))

    both((module,), direct(0))
    both((module, "a", "b"), direct(2))
    both((bare,), loaded(0) + "\nfalse\ntrue")
    both((bare, "a"), loaded(1) + "\nfalse\ntrue")
    both((aliased,), loaded(0) + "\nloaded\nfalse\ntrue")
    both((aliased, "a"), loaded(1) + "\nloaded\nfalse\ntrue")
    both(("-e", 'Main say\nseen = "Main" eval\nseen say'), "true\nfalse")

    # A file that assigns `Main` anywhere keeps ordinary lookup for it.
    own = root / "main_own.pn"
    own.write_text(
        "Main = Class (n): /n = n.\n"
        "made = Main(7)\n"
        "made /n say\n"
        "kin = made is(Main)\n"
        "kin say\n"
    )
    param = root / "main_param.pn"
    param.write_text(
        "f = (Main): Main.\n"
        "f(3) say\n"
        "why = (e): e /message.\n"
        "unset = Main catch why\n"
        "unset say\n"
    )
    both((own,), "7\ntrue")
    both((param,), "3\nLobby does not understand Main")
    check_native(built)

    binary = root / "main_mod_bin"
    build = invoke("build", module, "-o", binary)
    assert build.returncode == 0, build.stderr
    check(execute([binary, "a"], text=True, capture_output=True, timeout=30), direct(1))

    compiled = root / "main_compiled.cup"
    build = invoke("build-cup", module, "-o", compiled)
    assert build.returncode == 0, build.stderr
    check(
        invoke("-e", f'load "{compiled}" as m\nm Where() say\nm Closure() say\nMain say'),
        loaded(0) + "\nloaded\nfalse\ntrue",
    )

    check(invoke("check", module), "")
    for source, message in (
        ("f = (): export A.", "export must be a top-level statement"),
        ('"export A" eval', "export is only valid in a loaded file/cup"),
    ):
        for mode in ("run", "check"):
            result = invoke(mode, "-e", source)
            assert result.returncode != 0 and message in result.stderr, (source, result.stderr)


def test_check_warnings(root):
    """`grappa check` warns when a local follows a message as another message:
    `a at k` for `a at(k)`. Nothing else reports it, and doubtful cases stay
    quiet."""
    helper = root / "warn_helper.pn"
    helper.write_text(
        "export Pick\n"
        "Pick = (items, i):\n"
        "  items at i\n"
        ".\n"
    )
    source = root / "warn_main.pn"
    source.write_text(
        'load "warn_helper" as h\n'
        'table = (x="one")\n'
        'key = "x"\n'
        "table at key say\n"
        "if table at key: nil.\n"
        "read = (spot): table at spot.\n"
        "read(key) say\n"
    )
    text = "{}:{}:{}: warning: '{}' is a local variable; did you mean at({})?\n"
    expected = "".join(
        text.format(path, line, column, name, name)
        for path, line, column, name in (
            (helper, 3, 12, "i"),
            (source, 4, 10, "key"),
            (source, 5, 13, "key"),
            (source, 6, 25, "spot"),
        )
    )
    result = invoke("check", source)
    assert (result.returncode, result.stdout, result.stderr) == (0, "", expected), result.stderr
    for mode in ("run", "run-native", "emit"):
        result = invoke(mode, source)
        assert result.returncode == 0 and result.stderr == "", (mode, result.stderr)
    built = invoke("build", source, "-o", root / "warn_bin")
    assert (built.returncode, built.stderr) == (0, ""), built.stderr

    result = invoke("check", "-e", 'a = (x=1), k = "x", a at k')
    assert result.returncode == 0
    assert result.stderr == text.format("<command line>", 1, 26, "k", "k"), result.stderr

    # An error still wins over warnings.
    result = invoke("check", "-e", 'a = (x=1), k = "x", a at k, missing ++')
    assert result.returncode != 0 and "warning" not in result.stderr, result.stderr

    quiet = 'a = (x=1), k = "x"\n'
    for body in (
        "a at /k",  # the path form
        "a at(k)",
        "a at other",  # not a local
        "a k",  # nothing precedes it to take an argument
        "a at(1) k",  # the preceding message has its argument
        "length = 1\na first length",  # a builtin name
        "Box = Class: nil.\nBox k = (): 1.\na first k",  # also a method
        "Box = Class: /k = 1.\na first k",  # also a field
        "shell at k",  # words for a program
        "shell echo remote k",
        "tools = CLI()\ntools push k",
        "git = shell extend(Mixin((\"x\",)))\ngit push k",
        "a remote k",  # `remote` takes no argument here, so these may be words
        "if a wait k: nil.",  # nor does `wait`, in a plain chain
    ):
        result = invoke("check", "-e", quiet + body)
        # Some of these send names on purpose that nothing answers.
        assert result.returncode == 0 and "is a local variable" not in result.stderr, (body, result.stderr)


def test_check_unknown(root):
    """`grappa check` warns about a message that nothing answers, names the
    closest known one, and says nothing where it cannot tell."""
    def warning(path, line, column, name, near=None):
        hint = f"; did you mean '{near}'?" if near else ""
        return f"{path}:{line}:{column}: warning: nothing answers '{name}'{hint}\n"

    source = root / "unknown_main.pn"

    def check(program, *found):
        source.write_text(program)
        result = invoke("check", source)
        expected = "".join(warning(source, *item) for item in found)
        assert (result.returncode, result.stdout, result.stderr) == (0, "", expected), (program, result.stderr)

    check('"abc" lenght say catch (e): e /message say.\n', (1, 7, "lenght", "length"))
    result = invoke("run", source)
    assert (result.returncode, result.stdout, result.stderr) == (0, "String does not understand lenght\n", ""), result.stderr

    check('Path("a") copi("b")\n', (1, 11, "copi"))
    check('Path copy = (to): nil.\nPath("a") copi("b")\n', (2, 11, "copi", "copy"))
    check("foo say\nfoo(1) say\n", (1, 1, "foo"), (2, 1, "foo"))
    # A message before its arguments.
    check("zork(quux)\n", (1, 1, "zork"), (1, 6, "quux"))

    helper = root / "unknown_helper.pn"
    helper.write_text("export Size\nString twice = (): self + self.\nSize = (x): x lenght.\n")
    source.write_text('load "unknown_helper" as h\nh Size("a") say\n"a" twice say\n')
    result = invoke("check", source)
    expected = warning(helper, 3, 15, "lenght", "length")
    assert (result.returncode, result.stderr) == (0, expected), result.stderr

    for program in (
        "x = (a=1)\nx ?copi\nx /copi\n(copi=1) say\n",
        "f = (): later.\nlater = 5\n",
        'M = Mixin(requires=("copi",))\nBox = Class: nil.\nBox use = (): self copi.\n',
        'M = Mixin(("copi",))\nBox = Class: nil.\nBox use = (): self copi.\n',
        "f = (copi): 1.\n(x=1) copi say\n",
        "down = (n): if (n > 0): down(n - 1)..\ndown(3)\n",
        'name = "unknown_helper"\nload(name)\nfoo say\n',
        'name = "x"\nBox = Class: nil.\nBox def(name, (): 1.)\nBox() copi say\n',
        'x = "1"\nx eval\nfoo say\n',
        'load "unknown_nowhere"\nfoo say\n',
        "shell gti status\n",
        "sh = shell\nsh foo bar\n",
        "f = (c): c gti status.\nf(shell)\n",
        "Box = Class: nil.\nBox doesNotUnderstand = (name, arguments): name.\nBox() zork say\n",
    ):
        check(program)

    # A literal or `self` is never a CLI.
    check('shell echo hi\n"a" lenght\nBox = Class: nil.\nBox f = (): self zork.\n',
          (2, 5, "lenght", "length"), (4, 18, "zork"))
    # Nor in what reads as command words.
    check('shell echo hi\n"abc" lenght say\nsh = shell\nsh lenght say\n', (2, 7, "lenght", "length"))

    # A compiled cup is not opened: the words of the Zig source beside it are
    # known names, never suggested ones.
    (root / "zcup.cup").write_bytes(b"not a library")
    zig = root / "zcup.zig"
    zig.write_text('const rt = @import("runtime.zig");\nconst cli = @import("cli.zig");\n// frobnicate 9zorblax\n'
                   '// @import("zcup_nowhere.zig")\nconst more = @import("zcup_more.zig");\n')
    more = root / "zcup_more.zig"
    more.write_text('pub const name = "twiddle_all";\nconst back = @import("zcup.zig");\n')
    check('load "zcup"\n"a" frobnicate\n"a" twiddle_all\n')
    check('load "zcup" as z\nz frobnicate\nz lenght\n', (3, 3, "lenght", "length"))
    check('load "zcup.cup"\n"a" frobnicat\n"a" zorblax\n', (2, 5, "frobnicat"), (3, 5, "zorblax"))
    more.unlink()
    check('load "zcup"\n"abc" lenght\n')
    zig.unlink()
    check('load "zcup"\n"abc" lenght\n')

    # One made from Grappa source is checked through the source beside it.
    (root / "gcup.cup").write_bytes(b"not a library")
    made = root / "gcup.pn"
    made.write_text("String shout = (): self.\nBox = (x): x lenght.\n")
    source.write_text('load "gcup"\n"a" shout\n"a" shoot\n')
    result = invoke("check", source)
    expected = warning(made, 2, 14, "lenght", "length") + warning(source, 3, 5, "shoot", "shout")
    assert (result.returncode, result.stderr) == (0, expected), result.stderr
    # The program runs the library, so a broken source beside it is no error.
    made.write_text("export Size\nSize = (x): x at k.\nmissing ++\n")
    check('load "gcup" as g\n"abc" lenght\n')
    made.write_text("Size = (x: \n")
    check('load "gcup" as g\n"abc" lenght\n')


def test_cups(root):
    """Source cups (plans/cups.md, plans/binding.md §7-8): load-as binding, the
    exports view (explicit list, default-all, live lowercase slots), privacy
    against same-named program globals, load-once identity, the first-load
    rule in both orders, and GC survival under churn — in both modes."""
    built = []
    stats = root / "cup_stats.pn"
    stats.write_text(
        "export Mean, Spread, ripen\n"
        "\n"
        "Mean = (values):\n"
        "  sum(values) / (values length)\n"
        ".\n"
        "\n"
        "sum = (values):\n"
        "  total = 0\n"
        "  values each(v): total = total + v.\n"
        "  total\n"
        ".\n"
        "\n"
        "ripen = 1\n"
        "ripen = 2\n"
        "Hidden = 42\n"
    )
    mix = root / "cup_mix.pn"
    mix.write_text(
        "export Pub\n"
        "Pub = 1\n"
        "Priv = 2\n"
    )
    default = root / "cup_default.pn"
    default.write_text(
        "Seen = 7\n"
        "counter = 3\n"
    )
    loader = root / "cup_loader.pn"
    loader.write_text(
        'load "cup_stats" as orchard\n'
        "why = (e): e /message.\n"
        "a = orchard Mean((1, 2, 3))\n"
        "a say\n"
        "b = orchard ?Hidden\n"
        "b say\n"
        "c = orchard Hidden catch why\n"
        "c say\n"
        "Hidden = 999\n"
        "d = orchard Hidden catch why\n"
        "d say\n"
        "e = orchard ?ripen\n"
        "e say\n"
        "f = orchard ripen\n"
        "f say\n"
        "g = orchard ?sum\n"
        "g say\n"
        "h = orchard sum catch why\n"
        "h say\n"
        "i = orchard ?kind\n"
        "i say\n"
        'load "cup_stats" as again\n'
        "j = (orchard == again) at 0\n"
        "j say\n"
        'k = load "cup_stats"\n'
        "k say\n"
        "mean = Mean catch why\n"
        "mean say\n"
        'load "cup_mix"\n'
        "Pub say\n"
        'load "cup_mix" as m\n'
        "n = m Pub\n"
        "n say\n"
        "o = m Priv catch why\n"
        "o say\n"
        'load "cup_default" as dflt\n'
        "p = dflt Seen\n"
        "p say\n"
        "q = dflt counter catch why\n"
        "q say\n"
        "r = dflt ?Seen\n"
        "r say\n"
        "s = dflt ?counter\n"
        "s say\n"
        "i = 0\n"
        "while (i < 2000):\n"
        "  junk = (i, i, i)\n"
        "  i = i + 1\n"
        ".\n"
        "t = orchard Mean((4, 5, 6))\n"
        "t say\n"
    )
    expected = "\n".join((
        "2", "false",
        "cup_stats does not understand Hidden",
        "cup_stats does not understand Hidden",
        "true", "2", "false",
        "cup_stats does not understand sum",
        "true", "true", "42",
        "Lobby does not understand Mean",
        "1", "1",
        "cup_mix does not understand Priv",
        "7",
        "cup_default does not understand counter",
        "true", "false", "5",
    ))
    check(invoke("-I", loader), expected)
    built.append((("-I", loader), expected))

    # A cup file checked on its own is a program unit: `export` is accepted
    # there and publishes nothing (test_main).
    check(invoke("check", stats), "")
    check(invoke("check", "-e", "export A"), "")
    nested = root / "cup_nested.pn"
    nested.write_text('load "cup_nested_self" as x\n')
    (root / "cup_nested_self.pn").write_text(
        "outer = ():\n"
        "  export Mean\n"
        ".\n"
    )
    result = invoke("check", nested)
    assert result.returncode != 0
    assert result.stderr == f"{root / 'cup_nested_self.pn'}:2:3: export must be a top-level statement\n"

    # Cyclic load-as keeps the bare-load wording in each mode.
    ca = root / "cup_ca.pn"
    ca.write_text('load "cup_cb" as x\n')
    (root / "cup_cb.pn").write_text('load "cup_ca" as y\n')
    result = invoke("-I", ca)
    assert result.returncode != 0
    assert result.stderr == f"{ca}:1:1: cyclic source load\n"
    result = invoke("run-native", "-I", ca)
    assert result.returncode != 0
    assert result.stderr == f"{ca}:1:1: cyclic literal load\n"

    # A missing file matches the bare-load diagnostics: a runtime failure in
    # the interpreter, the existing embed-unavailable error in native mode.
    missing = root / "cup_missing.pn"
    missing.write_text('load "cup_nosuch" as x\n')
    result = invoke("-I", missing)
    assert result.returncode != 0
    assert result.stderr == f"{missing}:1:1: could not load Grappa source\n"
    result = invoke("run-native", "-I", missing)
    assert result.returncode != 0
    assert "runtime source and extension loading are unavailable" in result.stderr

    # The acceptance script from plans/remediation.md P4, both modes.
    with_args = ("examples/cups/report.pn", "--", "4", "8", "15", "16", "oops", "42")
    check(invoke("-I", *with_args), "(skipping oops)\n(mean: 17, spread: 176)")
    built.append((("-I", *with_args), "(skipping oops)\n(mean: 17, spread: 176)"))
    usage = "usage: grappa run report.pn -- 4 8 15"
    check(invoke("-I", "examples/cups/report.pn"), usage)
    built.append((("-I", "examples/cups/report.pn"), usage))
    check(invoke("check", "examples/cups/report.pn"), "")

    check_native(built)


def test_compiled_cups(root):
    """Compiled cups (plans/cups.md, plans/extension-api.md): the hand-written
    Counter extension built against the runtime SDK, `build-cup` from source
    with sibling preference over a decoy `.pn`, the P4 acceptance report over
    a compiled cup, the ABI/registration error diagnostics, and check mode
    over an opaque cup."""
    cases = []
    extsdk = root / "extsdk"
    extsdk.mkdir()
    for source in sorted(Path("core").glob("*.zig")):
        shutil.copy(source, extsdk / source.name)
    shutil.copy("ext/counter.zig", extsdk / "counter.zig")

    def zig_build(cwd, source, output, libraries):
        args = ["zig", "build-lib", source, "-dynamic", *libraries, "-O", "ReleaseSafe", f"-femit-bin={output}"]
        result = execute(args, cwd=cwd, env=None, text=True, capture_output=True)
        assert result.returncode == 0, result.stderr

    # 1. Hand-written extension: stage the SDK sources, build counter.cup,
    #    and run the companion driver (with GC churn) in both modes.
    counter_cup = root / "counter.cup"
    zig_build(extsdk, "counter.zig", counter_cup, ["-lc", "-lncursesw", "-ltinfo"])
    driver = root / "counter_driver.pn"
    shutil.copy("examples/extensions/driver.pn", driver)
    counter_expected = "\n".join("true 10 11 11 12 12".split())
    check(invoke("-I", driver), counter_expected)
    cases.append((("-I", driver), counter_expected))
    by_path = invoke(
        "-I", "-e",
        f'load "{counter_cup}" as c\ncounter = c Counter(4)\ncounter inc\ncounter get',
    )
    check(by_path, "5")

    # 2. Source-compiled cup; a sibling decoy `.pn` must lose to the `.cup`.
    source = root / "compiled_stats.pn"
    source.write_text(
        "export Mean, Spread\n"
        "\n"
        "Mean = (values):\n"
        "  sum(values) / (values length)\n"
        ".\n"
        "\n"
        "Spread = (values):\n"
        "  m = Mean(values)\n"
        "  total = 0\n"
        "  values each(v): total = total + ((v - m) * (v - m)).\n"
        "  total / (values length)\n"
        ".\n"
        "\n"
        "sum = (values):\n"
        "  total = 0\n"
        "  values each(v): total = total + v.\n"
        "  total\n"
        ".\n"
    )
    built = invoke("build-cup", str(source), "-o", str(root / "compiled_stats.cup"))
    assert built.returncode == 0, built.stderr
    source.write_text("Mean = (v): 999.\n")
    preference = root / "compiled_preference.pn"
    preference.write_text('load "compiled_stats" as s\ns Mean((1, 2, 3)) say\n')
    check(invoke("-I", preference), "2")
    cases.append((("-I", preference), "2"))
    checked = invoke("check", preference)
    assert checked.returncode == 0, checked.stderr

    # 3. P4 acceptance over a compiled cup, both modes.
    report = root / "report.pn"
    shutil.copy("examples/cups/report.pn", report)
    shutil.copy("cups/stats.pn", root / "stats.pn")
    built = invoke("build-cup", str(root / "stats.pn"), "-o", str(root / "stats.cup"))
    assert built.returncode == 0, built.stderr
    with_args = ("-I", str(report), "--", "4", "8", "15", "16", "oops", "42")
    report_expected = "(skipping oops)\n(mean: 17, spread: 176)"
    check(invoke(*with_args), report_expected)
    cases.append((with_args, report_expected))
    usage = "usage: grappa run report.pn -- 4 8 15"
    check(invoke("-I", str(report)), usage)
    cases.append((("-I", str(report)), usage))

    check_native(cases)

    # 4. Error cups (interpreted): wrong ABI token, missing ABI symbol,
    #    init failure diagnostic, and a missing extensionless cup.
    errdir = root / "errcups"
    errdir.mkdir()
    (errdir / "abiv2.zig").write_text(
        "pub export fn grappa_cup_abi() c_int {\n"
        "    return @bitCast(@as(u32, 0xdeadbeef));\n"
        "}\n"
        "\n"
        "pub export fn grappa_cup_init(_: *anyopaque) c_int {\n"
        "    return 0;\n"
        "}\n"
    )
    (errdir / "noabi.zig").write_text(
        "pub export fn grappa_cup_init(_: *anyopaque) c_int {\n"
        "    return 0;\n"
        "}\n"
    )
    zig_build(errdir, "abiv2.zig", root / "abiv2.cup", [])
    zig_build(errdir, "noabi.zig", root / "noabi.cup", [])
    (extsdk / "boom.zig").write_text(
        'const rt = @import("runtime.zig");\n'
        "\n"
        "pub export fn grappa_cup_abi() c_int {\n"
        "    return @bitCast(rt.abi_token);\n"
        "}\n"
        "\n"
        "pub export fn grappa_cup_init(ctx: *rt.Context) c_int {\n"
        '    return switch (ctx.fail("boom-boom")) {\n'
        "        error.Runtime => 1,\n"
        "        else => 1,\n"
        "    };\n"
        "}\n"
    )
    zig_build(extsdk, "boom.zig", root / "boom.cup", ["-lc", "-lncursesw", "-ltinfo"])

    result = invoke("-I", "-e", f'load "{root / "abiv2.cup"}" as x')
    assert result.returncode != 0, result.stdout
    abi_prefix = "was built for a different Grappa ABI (expected "
    abi_suffix = ", got deadbeef); rebuild it with this Grappa version"
    assert abi_prefix in result.stderr and abi_suffix in result.stderr, result.stderr
    result = invoke("-I", "-e", f'load "{root / "noabi.cup"}" as x')
    assert result.returncode != 0 and "does not export grappa_cup_abi" in result.stderr, result.stderr
    result = invoke("-I", "-e", f'load "{root / "boom.cup"}" as x')
    assert result.returncode != 0 and "boom-boom" in result.stderr, result.stderr
    result = invoke("-I", "-e", 'load "definitely_missing_cup"')
    assert result.returncode != 0 and "could not load Grappa source" in result.stderr, result.stderr


def test_static_extensions(root):
    """Static (--ext) extensions (plans/extension-api.md §7): a Zig module is
    linked into the generated executable instead of dlopen'd, with the static
    registry winning over sibling files, name=path aliases, registration
    failure diagnostics, and emit output."""
    # Two Zig cups in one program: `build` takes them from the home, and
    # `run-native` from two `--ext`.
    both = root / "both"
    both.mkdir()
    program = both / "both.pn"
    program.write_text(
        'load "async"\nload "counter" as c\nx = c Counter(1)\n'
        'job = async((): x inc.)\n(await job, x get) say\n')
    built = invoke("build", program, "-o", both / "both")
    assert built.returncode == 0, built.stderr
    check(execute([both / "both"], text=True, capture_output=True), "(2, 2)")
    check(invoke("run-native", program, "--ext", "core/cups/async.zig", "--ext", "ext/counter.zig"), "(2, 2)")

    driver_src = root / "static_driver.pn"
    shutil.copy("examples/extensions/driver.pn", driver_src)
    counter_zig = root / "counter.zig"
    shutil.copy("ext/counter.zig", counter_zig)
    # A decoy sibling `.pn` must lose to the static registry (a mis-resolution
    # would not publish Counter or compute the counter sequence).
    (root / "counter.pn").write_text("Nothing = 1\n")
    counter_expected = "\n".join("true 10 11 11 12 12".split())

    binary = root / "static_driver"
    built = invoke("build", driver_src, "--ext", counter_zig, "-o", binary)
    assert built.returncode == 0, built.stderr
    result = execute([binary], text=True, capture_output=True)
    check(result, counter_expected)

    check(invoke("run-native", driver_src, "--ext", counter_zig), counter_expected)

    tools_driver = root / "tools_driver.pn"
    tools_driver.write_text(driver_src.read_text().replace('load "counter" as c', 'load "tools" as c'))
    tools_binary = root / "tools_driver"
    built = invoke("build", tools_driver, "--ext", f"tools={counter_zig}", "-o", tools_binary)
    assert built.returncode == 0, built.stderr
    result = execute([tools_binary], text=True, capture_output=True)
    check(result, counter_expected)

    (root / "boom_static.zig").write_text(
        'const rt = @import("runtime.zig");\n'
        "\n"
        "pub fn grappa_ext_register(ctx: *rt.Context) rt.Failure!void {\n"
        '    return ctx.fail("boom-static");\n'
        "}\n"
    )
    boom_driver = root / "boom_driver.pn"
    boom_driver.write_text('load "boom_static"\n')
    boom_binary = root / "boom_driver"
    built = invoke("build", boom_driver, "--ext", root / "boom_static.zig", "-o", boom_binary)
    assert built.returncode == 0, built.stderr
    result = execute([boom_binary], text=True, capture_output=True)
    assert result.returncode != 0 and "boom-static" in (result.stdout + result.stderr), (result.stdout, result.stderr)

    emitted = invoke("emit", driver_src, "--ext", counter_zig)
    assert emitted.returncode == 0, emitted.stderr
    assert "rt.entryStatic" in emitted.stdout and "rt.loadStaticCup" in emitted.stdout, emitted.stdout

    missing = invoke("build", driver_src, "--ext", root / "missing_static.zig", "-o", root / "never_built")
    assert missing.returncode != 0 and "missing_static.zig: FileNotFound" in missing.stderr, missing.stderr


def test_bare_cup_load(root):
    """A bare `load` of a compiled or static cup merges its names into the
    lobby (BOOK.md §17): `load "counter"` then a bare `Counter(9)`, while
    `load "counter" as c` publishes nothing unprefixed. Expected values come
    from ext/counter.zig: `inc` answers the new count (9 + 1)
    and `get` answers the count unchanged."""
    cupdir = root / "barecup"
    cupdir.mkdir()
    for source in sorted(Path("core").glob("*.zig")):
        shutil.copy(source, cupdir / source.name)
    shutil.copy("ext/counter.zig", cupdir / "counter.zig")
    args = ["zig", "build-lib", "counter.zig", "-dynamic", "-lc", "-lncursesw", "-ltinfo",
            "-O", "ReleaseSafe", "-femit-bin=counter.cup"]
    result = execute(args, cwd=cupdir, env=None, text=True, capture_output=True)
    assert result.returncode == 0, result.stderr

    # Dynamic, bare: the sibling counter.cup's `Counter` lands unprefixed.
    bare = cupdir / "bare_counter.pn"
    bare.write_text('load "counter"\ncounter = Counter(9)\ncounter inc say\ncounter get say\n')
    bare_expected = "10\n10"
    check(invoke("-I", bare), bare_expected)
    check(invoke("run-native", "-I", bare), bare_expected)

    # Dynamic, aliased: same sequence through the cup binding only, and the
    # lobby keeps no unprefixed `Counter`.
    aliased = cupdir / "aliased_counter.pn"
    aliased.write_text(
        'load "counter" as c\n'
        "why = (e): e /message.\n"
        "counter = c Counter(9)\n"
        "counter inc say\n"
        "counter get say\n"
        "Counter catch why\n"
    )
    aliased_expected = "10\n10\nLobby does not understand Counter"
    check(invoke("-I", aliased), aliased_expected)
    check(invoke("run-native", "-I", aliased), aliased_expected)

    # Static: the registry wins over sibling files, and the bare merge holds
    # both through run-native and inside a self-contained built binary.
    static_bare = cupdir / "static_counter.pn"
    static_bare.write_text('load "counter"\ncounter = Counter(9)\ncounter inc say\ncounter get say\n')
    check(invoke("run-native", static_bare, "--ext", cupdir / "counter.zig"), bare_expected)
    binary = cupdir / "static_counter"
    built = invoke("build", static_bare, "--ext", cupdir / "counter.zig", "-o", binary)
    assert built.returncode == 0, built.stderr
    result = execute([binary], text=True, capture_output=True)
    check(result, bare_expected)


def build_async_cup(root):
    """`root`/async.cup, built once a run for the async fixtures."""
    if (root / "async.cup").exists():
        return
    shared = run_directory() / "cache" / "async.cup"
    with locked(f"{shared}.lock"):
        if shared.exists():
            shutil.copy(shared, root / "async.cup")
            return
        extsdk = root / "async-extsdk"
        extsdk.mkdir()
        for source in sorted(Path("core").glob("*.zig")):
            shutil.copy(source, extsdk / source.name)
        shutil.copy("core/cups/async.zig", extsdk / "async.zig")
        args = ["zig", "build-lib", "async.zig", "-dynamic", "-lc", "-lncursesw", "-ltinfo",
                "-O", "ReleaseSafe", f"-femit-bin={root / 'async.cup'}"]
        result = execute(args, cwd=extsdk, env=None, text=True, capture_output=True)
        assert result.returncode == 0, result.stderr
        shutil.copy(root / "async.cup", shared)


def test_async_cup(root):
    """The async cup (plans/fibers-async.md R.2, R.4): fibers on mmap'ed
    stacks driven by await/cancel inside the script's own stack, producing
    handles from async/pause and preserving failures and cancellation across
    the task boundary in both modes and on the static route."""
    build_async_cup(root)

    jobs = root / "jobs.pn"
    shutil.copy("examples/extensions/jobs.pn", jobs)
    jobs_expected = "\n".join([
        "((false, nil), 42, 42, true, 42, 7)",
        "((<CommandResult>, 10), (<CommandResult>, 10), true, (lo))",
        "(quick, false)",
        "slow",
    ])
    check(invoke("-I", jobs), jobs_expected)
    built = [(("-I", jobs), jobs_expected)]

    alias = """load "async" as a
why = (e): e /message.
async catch why
"""
    early_cancel = """load "async"
double = (n): n * 2.
job = async(double, 21)
cancel(job)
(job /done, job /result, job /error string)
"""
    basic = """load "async"
double = (n): n * 2.
job = async(double, 21)
before = (job /done, job /result)
one = await job
two = await job
cancel(job)
work = (): 7.
plain = async work
(before, one, two, job /done, job /result, await plain)
"""
    processes = """load "async"
sh = "/bin/sh"
hi = shell start(Command(sh, ("-c", "echo hi")))
waiter = (p): await(p).
a = async(waiter, hi)
double = (n): n * 2.
b = async(double, 5)
first = await(a, b)
second = await (a, b)
lo = shell start(Command(sh, ("-c", "echo lo")))
r = await lo
(first, second, r kind == CommandResult, lo /stdout lines | collect)
"""
    timers = """load "async"
nap = (tag, duration): await(pause(duration)), tag.
quick = async(nap, "quick", 20)
slow = async(nap, "slow", 500)
first = await quick
mid = (first, slow /done)
last = await slow
(mid, last)
"""
    failures = """load "async"
bad_work = (): 1 / 0.
loud_work = (): raise "bang".
bad = async bad_work
loud = async loud_work
first = (await bad) catch (err): (err /kind string, err /message string, err /line > 0).
second = (await loud) catch (err): err /value string.
(first, second, bad /done, bad /error string, loud /error string)
"""
    cancellation = """load "async"
sleeper = ():
  out = await(pause(100000)) catch (err): "caught".
  out
.
job = async sleeper
tick = pause(1)
await tick
cancel(job)
job_error = (await job) catch (err): err /message string.
(job /done, job /error string, job_error)
"""
    round_robin = """load "async"
sh = "/bin/sh"
pump = (p, text): p /stdin write(text), await(p).
a = shell start(Command(sh, ("-c", "read x; echo A$x")))
b = shell start(Command(sh, ("-c", "read x; echo B$x")))
ta = async(pump, a, "1\\n")
tb = async(pump, b, "2\\n")
first = await ta
second = await tb
if first kind != CommandResult: raise "await answer was not CommandResult".
if second kind != CommandResult: raise "await answer was not CommandResult".
(a /stdout lines | collect, b /stdout lines | collect)
"""
    own_names = """async = (g): "a:" + g().
await = (g): "w:" + g().
f = (): "x".
(async f, async(f), await f, await(f))
"""
    churn = """load "async"
churn = (n):
  i = 0
  while (i < n):
    junk = (i, "transient", (i, i), (i, i, i))
    await(pause(1))
    i = i + 1
  .
  n
.
a = async(churn, 200)
b = async(churn, 200)
c = async(churn, 200)
await(a, b, c)
"""
    programs = (
        ("alias", alias, "Lobby does not understand async"),
        # Without the cup both words are anybody's names.
        ("own_names", own_names, "(a:x, a:x, w:x, w:x)"),
        ("early_cancel", early_cancel, "(true, nil, task cancelled)"),
        ("basic", basic, "((false, nil), 42, 42, true, 42, 7)"),
        ("processes", processes, "((<CommandResult>, 10), (<CommandResult>, 10), true, (lo))"),
        ("timers", timers, "((quick, false), slow)"),
        ("failures", failures, "((Runtime, division by zero, true), bang, true, division by zero, bang)"),
        ("cancellation", cancellation, "(true, task cancelled, task cancelled)"),
        ("round_robin", round_robin, "((A1), (B2))"),
        ("churn", churn, "(200, 200, 200)"),
    )
    for name, source, expected in programs:
        script = root / f"async_{name}.pn"
        script.write_text(source)
        check(invoke("-I", script), expected)
        built.append((("-I", script), expected))

    # The static route: run-native --ext and a built executable, on the first
    # program.
    async_zig = root / "async.zig"
    shutil.copy("core/cups/async.zig", async_zig)
    basic_script = root / "async_basic.pn"
    basic_expected = "((false, nil), 42, 42, true, 42, 7)"
    static_args = ("-I", basic_script, "--ext", async_zig)

    diagnostics = (
        ("callable", "async(1)\n", "async expects a callable"),
        ("await", "await(1)\n", "await expects a task or a controlled process"),
        ("cancel", "cancel(1)\n", "cancel expects a task"),
        ("pause", 'pause("x")\n', "pause expects a number of milliseconds"),
    )

    def refuses(name, message, result):
        assert result.returncode != 0, (name, result.stdout, result.stderr)
        assert message in result.stderr, (name, result.stderr)

    failing = []
    for name, body, message in diagnostics:
        script = root / f"async_diag_{name}.pn"
        script.write_text('load "async"\n' + body)
        verify = functools.partial(refuses, name, message)
        verify(invoke("-I", script))
        failing.append((("-I", script), verify))
    assert built[1][1] == "Lobby does not understand async"
    check_native(built + [(static_args, basic_expected)] + failing)


def test_async_faults(root):
    """What a task owns stays its own (plans/fibers-async.md R.7): the handle
    whatever a script writes into it, a process failure, the nesting depth,
    and a file being loaded; a wait that cannot end fails."""
    build_async_cup(root)

    tamper = """load "async"
mk = (): ("alpha" + "beta", ("x" + "y", 2)).
boom = (): raise("boom" + "!").
a = async mk
b = async boom
await(a)
x = (await(b)) catch (e): e /value string.
a /result = nil
a /done = false
a /error = "forged"
a /id = 1
b /result = 1
b /error = nil
i = 0
while (i < 20000): j = ("junk" + i string, i), i = i + 1.
y = (await(b)) catch (e): e /value string.
(await(a), x, y)
"""
    forged = """load "async"
one = (): "one" + "!".
a = async one
await(a)
r = (await(Async())) catch (e): e /message string.
s = (cancel(Async())) catch (e): e /message string.
(r, s)
"""
    noisy = """load "async"
noisy = (p): await(p), "noisy done".
calm = (): await(pause(1500)), "calm".
p = shell start(Command("/bin/sh", ("-c", "/usr/bin/head -c 80000000 /dev/zero")))
a = async(noisy, p)
b = async calm
r = (await(b)) catch (e): "calm's waiter got: " + (e /message string).
s = (await(a)) catch (e): e /message string.
t = (await(a)) catch (e): e /message string.
u = (await(p)) catch (e): e /message string.
v = (p wait) catch (e): e /message string.
(r, s, t, u, v)
"""
    depth = """load "async"
deep = (n): if (n == 0): await(pause(300)), 1. else: 0 + deep(n - 1)..
jobs = ()
i = 0
while (i < 60): jobs push(async(deep, 40)), i = i + 1.
(await(jobs) length)
"""
    cycle = """load "async"
box = (nil, nil)
fa = (): await(box at 1).
fb = (): (await(box at 0)) catch (e): "inner: " + (e /message string)..
box put(0, async(fa))
box put(1, async(fb))
caught = await(box at 0)
fc = (): await(box at 1).
fd = (): await(box at 0).
box put(0, async(fc))
box put(1, async(fd))
main = (await(box at 0)) catch (e): e /message string.
fe = (): (await(box at 0)) catch (e): "self: " + (e /message string)..
box put(0, async(fe))
own = await(box at 0)
leaf = (): await(pause(30)), 1.
d = async leaf
two = (x): await(x) + 1.
e = async(two, d)
f = async(two, d)
both = (x, y): await(x) + await(y).
g = async(both, e, f)
(caught, main, own, await(g))
"""
    parks = """load "async" as a
"loading" say
a await(a pause(100))
Parked = 1
"""
    shared_bare = """load "async"
f = (): load "parks".
a = async f
b = async f
r = await(a, b)
(r, Parked)
"""
    shared_as = """load "async"
f = (): load "parks" as p, p Parked.
a = async f
b = async f
await(a, b)
"""
    shared_script = """load "async"
f = (): load "parks".
a = async f
await(pause(10))
x = load "parks"
(x, await(a))
"""
    slow = """load "async" as a
"begin" say
a await(a pause(200))
Slow = 7
"""
    cancel_load = """load "async"
f = (): load "slow", Slow.
t = async f
await(pause(20))
cancel(t)
r = (await(t)) catch (e): e /message string.
u = async f
(r, await(u))
"""
    # Cancelling a task stops what it started and still runs, awaited or not;
    # a process it was given, and one that has finished, are left alone.
    cancel_process = """load "async"
sh = "/bin/sh"
box = (nil, nil, nil)
start = (script): shell start(Command(sh, ("-c", script))).
work = (given):
  box put(0, start("/bin/sleep 47.3; echo late"))
  box put(1, start("/bin/sleep 47.3"))
  box put(2, start("echo done"))
  await(box at 2)
  await(given, box at 0)
.
given = start("/bin/sleep 0.4; echo given")
job = async(work, given)
await(pause(150))
cancel(job)
why = (await(job)) catch (e): e /message string.
awaited = await(box at 0)
other = await(box at 1)
finished = await(box at 2)
kept = await given
(why, awaited /signal, other /signal, finished /exitCode, box at(2) /stdout lines | collect, kept /exitCode)
"""
    batches = """load "async"
work = (n): await(pause(0)), ("v" + n string, (n, n)).
total = 0
i = 0
last = nil
while (i < 50):
  jobs = ()
  k = 0
  while (k < 100): jobs push(async(work, i * 100 + k)), k = k + 1.
  results = await(jobs)
  total = total + results length
  last = results at(99)
  i = i + 1
.
(total, last)
"""
    (root / "parks.pn").write_text(parks)
    (root / "slow.pn").write_text(slow)
    limit = "unread command stream limit exceeded"
    stuck = "await would never finish"
    programs = (
        ("tamper", tamper, "((alphabeta, (xy, 2)), boom!, boom!)"),
        ("forged", forged, "(await expects a task or a controlled process, cancel expects a task)"),
        ("noisy", noisy, f"(calm, {limit}, {limit}, {limit}, {limit})"),
        ("depth", depth, "(60)"),
        ("cycle", cycle, f"(inner: {stuck}, {stuck}, self: {stuck}, 4)"),
        ("shared_bare", shared_bare, "loading\n((1, 1), 1)"),
        ("shared_as", shared_as, "loading\n(1, 1)"),
        ("shared_script", shared_script, "loading\n(1, 1)"),
        ("cancel_load", cancel_load, "begin\nbegin\n(task cancelled, 7)"),
        ("cancel_process", cancel_process, "(task cancelled, 9, 9, 0, (done), 0)"),
        ("batches", batches, "(5000, (v4999, (4999, 4999)))"),
    )
    built = []
    for name, source, expected in programs:
        script = root / f"faults_{name}.pn"
        script.write_text(source)
        check(invoke("-I", script), expected)
        built.append((("-I", script), expected))
    check_native(built)

    # Files that load each other: the compiler refuses a cycle of literal
    # loads, so only the interpreter can get this far.
    (root / "crossx.pn").write_text("""load "async" as a
a await(a pause(50))
load "crossy"
""")
    (root / "crossy.pn").write_text("""load "async" as a
a await(a pause(50))
load "crossx"
""")
    crossed = root / "faults_crossed.pn"
    crossed.write_text("""load "async"
fa = (): load "crossx".
fb = (): load "crossy".
a = async fa
b = async fb
ra = (await(a)) catch (e): e /message string.
rb = (await(b)) catch (e): e /message string.
(ra, rb)
""")
    check(invoke("-I", crossed), f"(cyclic source load, {stuck})")
    # The script holds the file its task waits for.
    (root / "own.pn").write_text("""load "async" as a
again = (): load "own".
t = a async(again)
r = (a await(t)) catch (e): e /message string.
r say
""")
    held = root / "faults_held.pn"
    held.write_text('load "own"\n"end"\n')
    check(invoke("-I", held), f"{stuck}\nend")


# One program, so that the native route costs one compile.
ASYNC_FIRST = r"""load "async"
load "first_lib"
sh = "/bin/sh"
start = (script): shell start(Command(sh, ("-c", script))).
nap = (value, duration): await(pause(duration)), value.
boom = (duration): await(pause(duration)), raise("boom" + "!").

slow = async(nap, "slow", 120)
quick = async(nap, "qui" + "ck", 20)
a = await(first(slow, quick))
b = await(first((slow, quick)))
c = (await(slow), await(quick))
d = await(first(slow, quick))
e = await(first(quick, slow))
(a, b, c, d, e) say

bad = async(boom, 10)
direct = (await(bad)) catch (x): (x /message string, x /value string, x /line, x /column, x /source).
watched = (await(first(bad, pause(500)))) catch (x): (x /message string, x /value string, x /line, x /column, x /source).
timed = (await(timeout(500, bad))) catch (x): (x /message string, x /value string, x /line, x /column, x /source).
(direct, watched, timed) say

broken = Broken()
l1 = (await(broken)) catch (x): (x /message string, x /source string, x /line).
l2 = (await(timeout(500, first(broken)))) catch (x): (x /message string, x /source string, x /line).
(l1, l2) say
flood = shell start(Command(sh, ("-c", "/usr/bin/head -c 80000000 /dev/zero")))
e1 = (await(first(flood))) catch (x): x /message string.
e2 = (await(timeout(5000, flood))) catch (x): x /message string.
(e1, e2) say

gone = async(nap, 1, 500)
cancel(gone)
g1 = (await(first(gone))) catch (x): x /message string.
g2 = (await(timeout(500, gone))) catch (x): x /message string.
kept = async(nap, "kept", 40)
f = first(kept)
cancel(f)
g3 = (await(f)) catch (x): x /message string.
(g1, g2, g3, await(kept), f /done, f /error string) say

n1 = (first()) catch (x): x /message string.
n2 = (first(1)) catch (x): x /message string.
n3 = (first(quick, 1)) catch (x): x /message string.
n4 = (first(())) catch (x): x /message string.
t1 = (timeout()) catch (x): x /message string.
t2 = (timeout("5", quick)) catch (x): x /message string.
t3 = (timeout(0 - 1, quick)) catch (x): x /message string.
t4 = (timeout(5)) catch (x): x /message string.
t5 = (timeout(5, 1)) catch (x): x /message string.
t6 = (timeout(5, (quick, slow))) catch (x): x /message string.
(n1, n2, n3, n4) say
(t1, t2, t3, t4, t5, t6) say

lost = async(nap, 1, 400)
late = timeout(30, lost)
w1 = (await(late)) catch (x): (x /message string, x /kind string, x /line).
w2 = (await(lost)) catch (x): x /message string.
w3 = (await(timeout(2.5, pause(400)))) catch (x): x /message string.
w4 = await(timeout(0, quick))
w5 = await(timeout(1000, async(nap, "in time", 10)))
(w1, w2, w3, w4, w5, late /error string) say
o1 = (await(timeout(30, first(pause(400), pause(500))))) catch (x): x /message string.
o2 = await(timeout(500, first(pause(400), async(nap, "won", 10))))
o3 = (await(timeout(30, timeout(1000, pause(400))))) catch (x): x /message string.
(o1, o2, o3) say

box = (nil, nil, nil, nil)
unwound = ():
  box put(0, start("/bin/sleep 46.1; echo late"))
  got = (await(pause(100000))) catch (x): "caught".
  got
.
u = async unwound
r1 = (await(timeout(100, u))) catch (x): x /message string.
r2 = u /done
o = await(box at 0)
r3 = o /signal
r4 = (await(u)) catch (x): x /message string.
(r1, r2, r3, r4) say

p = start("/bin/sleep 46.2; echo late")
r5 = (await(timeout(50, p))) catch (x): x /message string.
o = await(p)
r6 = o /signal
(r5, r6) say
done = start("echo done")
await(pause(200))
r7 = await(timeout(0, done))
p2 = start("echo two")
r8 = await(first(pause(2000), p2))
(r7 /exitCode, r8 /exitCode, done /stdout lines | collect) say

inner = async(nap, 1, 400)
w = timeout(1000, inner)
p3 = start("/bin/sleep 46.3")
w6 = timeout(1000, p3)
deep = async(nap, 1, 400)
nested = timeout(1000, timeout(1000, deep))
cancel(w)
cancel(w6)
cancel(nested)
c1 = (await(w)) catch (x): x /message string.
c2 = (await(inner)) catch (x): x /message string.
o = await(p3)
c3 = o /signal
c4 = (await(deep)) catch (x): x /message string.
(c1, c2, c3, c4) say

me = (): (await(first(box at 0))) catch (x): x /message string..
box put(0, async me)
m1 = await(box at 0)
alt = (): await(first(box at 0, pause(20))), "went on".
box put(0, async alt)
m2 = await(box at 0)
limit = ():
  box put(1, timeout(50, box at 0))
  await(box at 1)
.
box put(0, async limit)
m3 = (await(box at 0)) catch (x): x /message string.
m4 = (await(box at 1)) catch (x): x /message string.
(m1, m2, m3, m4) say

ta = (): await(first(box at 3)).
tb = (): (await(first(box at 2))) catch (x): "b: " + (x /message string)..
box put(2, async ta)
box put(3, async tb)
m5 = await(box at 2)
ha = (): await(box at 3).
hb = ():
  box put(1, first(box at 2))
  await(box at 1)
.
box put(2, async ha)
box put(3, async hb)
m6 = (await(box at 2)) catch (x): x /message string.
m9 = (await(box at 1)) catch (x): x /message string.
(m5, m6, m9) say

x1 = (): await(box at 0).
x2 = (): await(pause(30)), (await(box at 0)) catch (x): "x2: " + (x /message string)..
x0 = (): await(first(box at 1, box at 2)).
box put(0, async x0)
box put(1, async x1)
box put(2, async x2)
m7 = await(box at 0)
m7 say
y0 = ():
  box put(1, first(box at 0))
  (await(box at 1)) catch (x): "y: " + (x /message string).
.
box put(0, async y0)
m8 = await(box at 0)
m8 say

link = (next, i): if (i == 0): await(pause(200)), 0. else: await(first(next)) + 1..
prev = async(link, nil, 0)
i = 1
while (i < 1000): prev = async(link, prev, i), i = i + 1.
(await(prev)) say

ring = ()
step = (next):
  (await(first(ring at(next)))) catch (x): x /message string.
.
i = 0
while (i < 999): ring push(async(step, i + 1)), i = i + 1.
ring push(async(step, 0))
(await(ring at 0)) say
async(boom, 5)
loser = async(boom, 60)
won = first(async(nap, 1, 1), loser)
await(won)
lone = first(pause(100000), pause(5))
doomed = async(nap, 1, 10000)
timeout(40, doomed)
later = ():
  await(pause(100))
  "held by a timeout" say
.
timeout(5000, async later)
held = first(start("/bin/sleep 0.6; echo x > MARKER"), pause(100000))
failed = first(async(boom, 2), pause(100000))
abroad = first(Broken(), pause(100000))
"script" say
"""


def test_async_first(root):
    """`first` and `timeout` of the async cup: whose outcome they pass on, what
    they cancel, the circles only they can close or break, and what of them
    holds the script open at its end."""
    import re

    build_async_cup(root)
    async_zig = root / "async.zig"
    shutil.copy("core/cups/async.zig", async_zig)
    (root / "first_lib.pn").write_text("""load "async"
broken = (): raise "lib broke".
Broken = (): async(broken).
""")
    # A task's arguments have no names: one given by name after a gap has no place.
    gap = root / "gap.pn"
    gap.write_text('load "async"\nadd = (x, y): x + y.\n'
                   '(await(async(add, b=2, a=1)), (async(add, b=2)) catch (e): e /message.) say\n')
    check(invoke(gap), "(3, an argument is missing before a named one)")
    marker = root / "held.marker"
    text = ASYNC_FIRST.replace("MARKER", str(marker))
    script = root / "first.pn"
    script.write_text(text)

    def line_of(start):
        return next(number for number, line in enumerate(text.splitlines(), 1) if line.startswith(start))

    def sleepers():
        found = []
        for entry in Path("/proc").glob("[0-9]*/cmdline"):
            with contextlib.suppress(OSError):
                if re.search(rb"sleep\x0046\.[123]\x00", entry.read_bytes()):
                    found.append(entry.parent.name)
        return found

    boom = f"(boom!, boom!, {line_of('boom = ')}, 44, nil)"
    wrong = "first expects a task or a controlled process"
    bad_time = "timeout expects a number of milliseconds"
    bad_job = "timeout expects a task or a controlled process"
    never = "await would never finish"
    limit = "unread command stream limit exceeded"
    expired = "timed out after 30 ms"

    def tupled(*items):
        return "(" + ", ".join(items) + ")"

    lines = (
        "(quick, quick, (slow, quick), slow, quick)",
        tupled(boom, boom, boom),
        tupled("(lib broke, nil, 2)", "(lib broke, nil, 2)"),
        tupled(limit, limit),
        "(task cancelled, task cancelled, task cancelled, kept, true, task cancelled)",
        tupled(wrong, wrong, wrong, wrong),
        tupled(bad_time, bad_time, bad_time, bad_job, bad_job, bad_job),
        tupled(f"({expired}, Runtime, {line_of('late = timeout')})", "task cancelled",
               "timed out after 2.5 ms", "quick", "in time", expired),
        tupled(expired, "won", expired),
        "(timed out after 100 ms, true, 9, task cancelled)",
        "(timed out after 50 ms, 9)",
        "(0, 0, (done))",
        "(task cancelled, task cancelled, 9, task cancelled)",
        tupled(never, "went on", "task cancelled", "timed out after 50 ms"),
        tupled(f"b: {never}", never, never),
        f"x2: {never}",
        f"y: {never}",
        "(999)",
        f"({never})",
        "script",
        "held by a timeout",
    )

    for args in (("-I", script), ("run-native", "-I", script, "--ext", async_zig)):
        marker.unlink(missing_ok=True)
        started = time.monotonic()
        result = invoke(*args)
        assert time.monotonic() - started < 30
        # An unawaited `first` of a process held the script until it ended.
        assert marker.exists(), result.stderr
        assert sleepers() == []
        assert result.returncode == 1, (result.returncode, result.stderr)
        output = result.stdout.strip().splitlines()
        assert len(output) == len(lines), (result.stdout, result.stderr)
        for got, expected in zip(output, lines):
            assert got == expected, (got, expected, result.stdout)
        # Only what nobody took: a task, the loser and the winner of two
        # `first`s, and one expired timeout. No cancelled job.
        # A failure passed on keeps the file it came from.
        abroad = [line for line in result.stderr.splitlines() if line.startswith(f"{root / 'first_lib.pn'}:2:")]
        assert len(abroad) == 1 and abroad[0].endswith(" lib broke"), result.stderr
        reports = sorted(line.removeprefix(f"{script}:").split(":", 2)[::2]
                         for line in result.stderr.splitlines() if line not in abroad)
        boom_line = str(line_of("boom = "))
        assert reports == sorted([[boom_line, " boom!"]] * 3 + [[str(line_of("timeout(40")), " timed out after 40 ms"]]), result.stderr


def test_async_end(root):
    """A script finishes its tasks before it ends (plans/fibers-async.md
    R.8) and reports the failures nobody awaited."""
    import re

    build_async_cup(root)

    # Everything here ends well: unfinished tasks run after the script's own
    # output, a stray pause is not waited for, and caught or cancelled
    # failures are silent.
    runs = """load "async"
inner = (): "inner" say.
outer = ():
  await(pause(20))
  async(inner)
  "outer" say
.
waiter = (p): await(p), "process done" say.
bad = (): raise "handled".
sleeper = (): await(pause(100000)), "must not run" say.
p = shell start(Command("/bin/sh", ("-c", "/bin/sleep 0.3; echo hi")))
async(waiter, p)
async(outer)
one = async bad
two = async bad
three = async bad
s = async sleeper
await(pause(1))
cancel(s)
x = (await(one)) catch (e): e /message string.
y = (await(two, three)) catch (e): e /message string.
pause(100000)
"script" say
(x, y)
"""
    ending = root / "end_runs.pn"
    ending.write_text(runs)

    # Failures nobody awaited, from a loaded file first: reported in order at
    # the end, after the other tasks ran, although the handles were dropped
    # and collected. Twenty are listed.
    lib = root / "end_lib.pn"
    lib.write_text("""load "async"
broken = (): raise "lib broke".
Start = (): async(broken).
""")
    reports = """load "async"
load "end_lib"
late = (): await(pause(50)), "still ran" say.
boom = (): raise "first".
divide = (): 1 / 0.
Start()
async late
async boom
async divide
i = 0
while (i < 19): async boom, i = i + 1.
await(pause(1))
i = 0
while (i < 20000): junk = ("junk" + i string, i), i = i + 1.
"script"
"""
    # A script that fails runs nothing more and reports only its own error.
    failing = """load "async"
boom = (): raise "task failed first".
pending = (): "must not run" say.
async boom
await(pause(1))
async pending
raise "script failed"
"""
    script = root / "end_reports.pn"
    script.write_text(reports)
    failing_script = root / "end_failing.pn"
    failing_script.write_text(failing)
    # The timed programs are built first, so no compile is inside a measurement.
    binaries = {source: root / f"{source.stem}-built" for source in (ending, script)}
    for built in together([functools.partial(invoke, "build", source, "-o", binary) for source, binary in binaries.items()]):
        assert built.returncode == 0, built.stderr

    def alone(flag, source):
        return execute([binaries[source], flag, "--"], text=True)

    check(invoke("run-native", "-I", ending), "script\nouter\ninner\nprocess done\n(handled, handled)")

    for run in (invoke, alone):
        started = time.monotonic()
        result = run("-I", ending)
        elapsed = time.monotonic() - started
        check(result, "script\nouter\ninner\nprocess done\n(handled, handled)")
        assert result.stderr == "", result.stderr
        assert elapsed < 5, elapsed

    listed = [(lib, 2, "lib broke"), (script, 4, "first"), (script, 5, "division by zero")]
    listed += [(script, 4, "first")] * 17
    for run in (invoke, alone, functools.partial(invoke, "run-native")):
        result = run("-I", script)
        assert result.returncode == 1, (result.returncode, result.stderr)
        assert result.stdout == "still ran\nscript\n", result.stdout
        lines = result.stderr.splitlines()
        assert len(lines) == 21 and lines[-1] == "and 2 more failed tasks", lines
        for line, (path, number, message) in zip(lines, listed):
            pattern = rf"{re.escape(str(path))}:{number}:\d+: {message}"
            assert re.fullmatch(pattern, line), (pattern, line)

    for result in (invoke("-I", failing_script), invoke("run-native", "-I", failing_script)):
        assert result.returncode == 1, (result.returncode, result.stderr)
        assert result.stdout == "", result.stdout
        pattern = rf"{re.escape(str(failing_script))}:7:\d+: script failed\n"
        assert re.fullmatch(pattern, result.stderr), result.stderr


# Shell objects (plans/shell-objects.md). Expected strings are normative
# examples from that spec's §11 table plus its exact failure strings.

SHELL_OBJECTS_PATH = """(Path("notes/draft.txt") name,
 Path("notes/draft.txt") parent string,
 Path("notes") join("draft.txt") string,
 Path("./notes/../draft.txt") normalize string,
 Path("draft.txt") resolve(Path("/tmp")) string,
 (Path("a") == Path("a")) at 0,
 Path("a") is(Path),
 Path("a") kind == Path)
"""

SHELL_OBJECTS_PATH_INVALID = """Path("") catch (err): err /message.
"""

# ARGV: 0 = real fixture directory, 1 = missing directory path.
SHELL_OBJECTS_DIRECTORY = """real = ARGV at 0
missing = ARGV at 1
entry = Directory(real) stat("f.txt")
link = Directory(real) stat("linked.txt")
file = Directory(real) open("f.txt", "r")
first = file read(5) string
rest = file read(5) string
file close
closed = file read(5) catch (err): err /message.
absent = Directory(missing) stat("f.txt") catch (err): err /message.
absent_name = Directory(real) stat("nope.txt") catch (err): err /message.
absent_open = Directory(real) open("nope.txt", "r") catch (err): err /message.
unopened = Directory(missing) open("f.txt", "r") catch (err): err /message.
adopted_entries = Directory(Path(real)) entries | take(1) | count
adopted_file = File(Path(real) join("f.txt"), "r")
adopted_text = adopted_file read(5) string
adopted_file close
(entry /size, entry /kind, entry /path, link /kind,
 first, rest, closed, absent, absent_name, absent_open, unopened,
 adopted_entries, adopted_text)
"""

# ARGV: 0 = a live child pid (decimal string).
SHELL_OBJECTS_PROCESS = """mine = number(ARGV at 0)
live = Process(mine)
snapshot = live snapshot
snapshot_pid = snapshot at "pid"
snapshot_name = snapshot at "name"
snapshot_state = snapshot at "state"
snapshot_parent = snapshot at "parent"
snapshot_start = snapshot at "start"
start_field = live /start
invalid = Process(-1) catch (err): err /message.
lazy = Process(mine)
lazy_pid = lazy /pid
lazy_start = lazy /start
empty = Process all | take(0) | count
rows = Process all | take(50) | collect
rows extend relalg
rows_count = rows count
row = rows at 0
(snapshot_pid == mine, snapshot_name kind == String, snapshot_state kind == String,
 snapshot_parent kind == Number, snapshot_start kind == Number,
 start_field == snapshot_start, invalid, lazy_pid == mine, lazy_start,
 empty, rows_count >= 1, row at "pid" kind == Number, row at "name" kind == String)
"""

# A stat opens the directory transiently and retains no handle: the script
# stats, prints Ready, then blocks on read while the driver snapshots
# /proc/<pid>/fd (the test_directory_pipeline probe pattern).
SHELL_OBJECTS_STAT_PROBE = """entry = Directory(ARGV at 0) stat("f.txt")
size = entry /size
"Ready" say
read
size
"""

# Row 15, run after the child is killed and reaped. A separate Grappa
# process, so no Process value is reused across invocations.
SHELL_OBJECTS_PROCESS_VANISH = """Process(number(ARGV at 0)) snapshot catch (err): err /message.
"""

# Byte-stream adapters (spec §9, §12 step 4). ARGV: 0 = fixture directory.
# Pins CRLF stripping, the unterminated tail, the borrowed handle staying
# open after an early take, byte preservation, and jsonLines decoding.
SHELL_OBJECTS_LINES = """base = Path(ARGV at 0)
log = base join("log.txt")
all = File(log, "r") lines | collect
crlf = File(log, "r") lines | take(2) | collect
file = File(log, "r")
kept = file lines | take(2) | collect
still_open = file read(1) catch (err): err /message.
blank_count = File(base join("blank.txt"), "r") lines | count
raw = File(base join("bytes.txt"), "r") lines | take(1) | collect
rawline = raw at 0
rows = File(base join("rows.jsonl"), "r") jsonLines | collect
broken = File(base join("broken.jsonl"), "r") jsonLines | collect catch (err): err /message.
(all, crlf, kept, still_open, blank_count, rawline length,
 rows at 0 at "a", rows at 1 at 0, rows at 2, rows length, broken)
"""

# A borrowed command output endpoint: the invocation still waits and reaps
# after the adapter cursor is closed, and /stdin answers the write-only guard.
SHELL_OBJECTS_STREAMING = """job = shell streaming printf("one\\ntwo\\n")
lines = job /stdout lines | take(2) | collect
guard = job /stdin lines catch (err): err /message.
result = job wait
(lines at 0, lines at 1, guard, result /exitCode)
"""


def test_shell_objects(root):
    """Shell objects (plans/shell-objects.md §12 steps 1-3), both modes.

    1. `Path` (§4): §11 rows 1-8 as one tuple plus row 8's invalid path.
    2. Handle-relative open/stat (§5.3-5.4): the joined /path, a symlink
       stat describing the link, a 5-byte /size, the open-before-stat
       failure strings for a missing directory, a missing name, and the
       /proc/<pid>/fd probe asserting no directory handle survives stat.
    3. `Process` (§8): lookup, snapshot field kinds, lazy /start, the
       pid validation failure, Process all | take(0), a snapshot table
       adopting relalg, and the reaped-pid lookup failing (row 15).
    """
    sleep = shutil.which("sleep")
    assert sleep is not None

    path_script = root / "shell-path.pn"
    path_script.write_text(SHELL_OBJECTS_PATH)
    invalid_script = root / "shell-path-invalid.pn"
    invalid_script.write_text(SHELL_OBJECTS_PATH_INVALID)
    directory_script = root / "shell-directory.pn"
    directory_script.write_text(SHELL_OBJECTS_DIRECTORY)
    process_script = root / "shell-process.pn"
    process_script.write_text(SHELL_OBJECTS_PROCESS)
    vanish_script = root / "shell-process-vanish.pn"
    vanish_script.write_text(SHELL_OBJECTS_PROCESS_VANISH)
    lines_script = root / "shell-lines.pn"
    lines_script.write_text(SHELL_OBJECTS_LINES)
    streaming_script = root / "shell-streaming.pn"
    streaming_script.write_text(SHELL_OBJECTS_STREAMING)
    directory = root / "shell-objects"
    directory.mkdir()
    (directory / "f.txt").write_bytes(b"hello")
    (directory / "subdir").mkdir()
    (directory / "linked.txt").symlink_to("f.txt")
    missing = root / "shell-objects-missing"
    directory_expected = (
        f"(5, file, {directory}/f.txt, symlink, hello, nil, file is closed, "
        "could not open directory, could not stat directory entry, could not open file, "
        "could not open directory, 1, hello)"
    )
    directory_args = ("-I", directory_script, "--", directory, missing)
    path_expected = "(draft.txt, notes, notes/draft.txt, draft.txt, /tmp/draft.txt, true, true, true)"
    check(invoke("-I", path_script), path_expected)
    check(invoke("run-native", "-I", path_script), path_expected)

    check(invoke("-I", invalid_script), "invalid path")
    check(invoke("run-native", "-I", invalid_script), "invalid path")
    uncaught = invoke("-e", 'Path("")')
    assert uncaught.returncode != 0 and "invalid path" in uncaught.stderr, uncaught.stderr

    check(invoke(*directory_args), directory_expected)
    check(invoke("run-native", *directory_args), directory_expected)

    stat_probe = root / "shell-stat-probe.pn"
    stat_probe.write_text(SHELL_OBJECTS_STAT_PROBE)
    with subprocess.Popen(
        [GRAPPA, "-I", stat_probe, "--", directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        env=interpreted_environment(),
    ) as proc:
        wait_for_output(proc, proc.stdout.fileno(), b"Ready\n")
        paths = [fd.readlink() for fd in Path(f"/proc/{proc.pid}/fd").iterdir()]
        assert directory not in paths, paths
        output, _ = proc.communicate(b"\n", timeout=8)
        assert proc.returncode == 0 and b"5" in output, output

    process_expected = ("(true, true, true, true, true, true, "
                        "process pid must be a nonnegative integer, true, nil, 0, true, true, true)")
    with subprocess.Popen([sleep, "30"]) as child:
        live_args = ("-I", process_script, "--", str(child.pid))
        check(invoke(*live_args), process_expected)
        check(invoke("run-native", *live_args), process_expected)
        child.kill()
        child.wait()
    assert not Path(f"/proc/{child.pid}").exists(), "sleep child was not reaped"

    vanish_args = ("-I", vanish_script, "--", str(child.pid))
    check(invoke(*vanish_args), "no such process")
    check(invoke("run-native", *vanish_args), "no such process")

    # --- D. Byte-stream adapters (plans/shell-objects.md §9, §12 step 4) ---
    stream = root / "shell-streams"
    stream.mkdir()
    (stream / "log.txt").write_bytes(b"one\r\ntwo\nthree\nlast")
    (stream / "blank.txt").write_bytes(b"\n")
    (stream / "bytes.txt").write_bytes(b"caf\xe9X\n")
    (stream / "rows.jsonl").write_bytes(b'{"a": 1}\n[1, 2]\n3\n')
    (stream / "broken.jsonl").write_bytes(b'{"a": 1}\nnope\n')
    lines_expected = (
        "((one, two, three, last), (one, two), (one, two), nil, 1, 5, "
        "1, 1, 3, 3, invalid JSON in jsonLines at line 2)"
    )
    lines_args = ("-I", lines_script, "--", stream)
    check(invoke(*lines_args), lines_expected)
    check(invoke("run-native", *lines_args), lines_expected)

    check(invoke("-I", streaming_script), "(one, two, command stdin is write-only, 0)")
    check(invoke("run-native", "-I", streaming_script), "(one, two, command stdin is write-only, 0)")

    # Uncaught failures: a malformed line past the pulled prefix, and a line
    # over the shared 8 MiB bound. Interpreted-only error probes, as elsewhere.
    uncaught_json = invoke("-I", "-e", 'File(ARGV at 0, "r") jsonLines | collect', "--", stream / "broken.jsonl")
    assert uncaught_json.returncode != 0 and "invalid JSON in jsonLines at line 2" in uncaught_json.stderr, uncaught_json.stderr
    big = stream / "big.txt"
    big.write_bytes(b"x" * 9_000_000 + b"\n")
    uncaught_big = invoke("-I", "-e", 'File(ARGV at 0, "r") lines | take(1) | collect', "--", big)
    assert uncaught_big.returncode != 0 and "line exceeds the byte stream buffer limit" in uncaught_big.stderr, uncaught_big.stderr


def test_bash_exit_read(root):
    assert shutil.which("bash") is not None
    bin_dir = root / "exit-read-bin"
    bin_dir.mkdir()
    for name in ("bash", "sh", "env", "grep"):
        (bin_dir / name).symlink_to(Path(shutil.which(name)).resolve())
    (root / "exit-read-sub").mkdir()
    line = root / "read-line.txt"
    line.write_text("hello world\n")
    empty = root / "read-empty.txt"
    empty.write_text("")
    interpreted_env = dict(interpreted_environment(), PATH=str(bin_dir))
    native_env = {key: value for key, value in os.environ.items() if key != "GRAPPA_ZIG"}
    native_env["PATH"] = f"{bin_dir}:{native_env.get('PATH', '')}"
    modes = (("interpreted", interpreted_env), ("native", native_env))

    def run(source, env):
        argv = [GRAPPA]
        if env is native_env:
            argv.append("run-native")
        argv.extend(("-I", "-e", source))
        return execute(argv, env=env, text=True, capture_output=True)

    built = []

    def both(source, expected):
        check(run(source, interpreted_env), expected)
        built.append((("-I", "-e", source), expected, {"env": native_env}))

    setup = 'cli = CLI(options=(stdout="capture", stderr="capture")), cli extend systemCLI\n'
    here = os.getcwd()

    both(setup + f'''cli cd "{root}"
cli cd exit-read-sub
inside = cli pwd
left = cli exit
after = cli pwd
(inside /stdout string, left /exitCode, after /stdout string)
''', f"({root}/exit-read-sub\n, 0, {here}\n)")

    both(setup + f'''cli export "X=1"
left = cli exit 3
seen = cli bash("-c", "printf %s \\"${{X-unset}}\\"")
(left /exitCode, seen /stdout string)
''', "(3, unset)")

    # `read` exports what it read into the context, and a failing read (EOF on
    # an empty file) exports nothing. Reading the read result's `/stdout`
    # directly returns a collectable result here, so the read is observed
    # through a probe that consumes the exported context.
    both(f'''cli = CLI(options=(stdin=File("{line}", "r"), stdout="capture")), cli extend systemCLI
cli read greeting
seen = cli bash("-c", "printf %s \\"$greeting\\"")
(1, 1)
''', "(1, 1)")
    both(f'''cli = CLI(options=(stdin=File("{empty}", "r"), stdout="capture")), cli extend systemCLI
cli read greeting
seen = cli bash("-c", "printf %s \\"${{greeting-unset}}\\"")
(1, 1)
''', "(1, 1)")
    check_native(built)


def test_process_sweep(root):
    """A controlled process nobody references is stopped and reaped, by the
    collector while the script runs or by the runtime when the script ends."""
    start = 'job = shell start(Command("/bin/sh", ("-c", "exec /bin/sleep 60")))'
    # Enough tuples for several collections.
    churn = """i = 0
while (i < 5000):
  junk = (i, i)
  i = i + 1
.
"""
    gone = """gone = Process(pid) snapshot catch (err): err /message.
(pid > 0, gone)
"""
    dropped = f"""spawn = ():
  {start}
  job /pid
.
pid = spawn()
{churn}{gone}"""
    pooled = f"""spawn = ():
  pool = ProcessPool(1)
  {start}
  pool spawn(job)
  job /pid
.
pid = spawn()
{churn}{gone}"""
    held = f"""spawn = ():
  pool = ProcessPool(1)
  job = shell start(Command("/bin/sh", ("-c", "/bin/sleep 1; exit 7")))
  pool spawn(job)
  job
.
job = spawn()
{churn}result = job wait
(result /exitCode, result /signal)
"""
    at_exit = f"""{start}
pid = job /pid
pid
"""
    programs = (
        ("dropped", dropped, "(true, no such process)"),
        ("pooled", pooled, "(true, no such process)"),
        ("held", held, "(7, nil)"),
        ("at_exit", at_exit, None),
    )

    def swept(expected, result):
        if expected is not None:
            check(result, expected)
            return
        assert result.returncode == 0, result.stderr
        pid = int(result.stdout.strip())
        assert not Path(f"/proc/{pid}").exists(), "a child still running at script end survived it"

    built = []
    for name, source, expected in programs:
        script = root / f"sweep_{name}.pn"
        script.write_text(source)
        verify = functools.partial(swept, expected)
        verify(invoke("-I", script))
        built.append((("-I", script), verify))
    direct = [built.pop()]
    check_native(direct + built)


def test_grandchild_reaping(root):
    assert shutil.which("bash") is not None and shutil.which("sleep") is not None
    sleep = Path(shutil.which("sleep")).resolve()
    pid_file = root / "grandchild-sleep.pid"
    source = root / "grandchild.pn"
    # The sleep grandchild runs by absolute path, so it survives the test's
    # controlled PATH; bash resolves through the receiver's builtin routing.
    bash_code = f"{sleep} 60 & echo $! > '{pid_file}'; echo started; wait"
    source.write_text(f'''job = shell streaming bash "-c" "{bash_code}"
ready = job /stdout read(8)
job cancel
result = job wait
(ready string, result /signal, result /exitCode)
''')
    args = ("-I", source)
    expected = "(started\n, 9, nil)"
    sleep_pid = None
    try:
        for mode in ((), ("run-native",)):
            check(invoke(*mode, *args), expected)
            deadline = time.monotonic() + 3
            while sleep_pid is None:
                assert time.monotonic() < deadline, "the bash child never recorded the sleep pid"
                if pid_file.exists():
                    content = pid_file.read_text().strip()
                    if content.isdigit():
                        sleep_pid = int(content)
                        break
                time.sleep(0.02)
            assert not Path(f"/proc/{sleep_pid}").exists(), "a cancelled bash child left its sleep grandchild running"
            sleep_pid = None
            pid_file.unlink()
        plain = '''job = shell start(Command(ARGV at 0, ("-c", "import time; time.sleep(60)")))
job cancel
result = job wait
(result /pid, result /signal)
'''
        plain_result = invoke("-I", "-e", plain, "--", sys.executable)
        assert plain_result.returncode == 0, plain_result.stderr
        pid, status = plain_result.stdout.strip().strip("()").split(", ")
        assert status == "9" and not Path(f"/proc/{int(pid)}").exists(), plain_result.stdout
    finally:
        if sleep_pid is not None:
            try:
                os.kill(sleep_pid, signal.SIGKILL)
            except ProcessLookupError:
                pass


CSV_ROWS = """base = Path(ARGV at 0)
rows = File(base join("people.csv"), "r") csv | collect
quoted = rows at 1 at "score"
empty = File(base join("blank.csv"), "r") csv | collect
malformed = File(base join("torn.csv"), "r") csv | collect catch (err): err /message.
file = File(base join("people.csv"), "r")
kept = file csv | take(1) | collect
still_open = file read(1) catch (err): err /message.
(rows length, rows at 0 at "name", rows at 0 at "score", quoted, empty, malformed, kept length, still_open)
"""

# A controlled process's `/process` is identity (plans/process-unification.md
# §1): it answers the job itself, which still answers `/pid` after `wait`.
CSV_PROCESS = """job = shell streaming printf("a,b\\n1,2\\n")
process = job /process
before = process /pid == job /pid
kinded = process kind
identity = process == job
aliased = process is(CommandInvocation)
result = job wait
after = process /pid == job /pid
(before, kinded, identity, aliased, after)
"""


def test_csv_and_process(root):
    """The `csv` adapter (§9.5) and `/process` identity on a controlled process.

    (a) a header row naming the columns and a quoted field holding an
        embedded comma; (b) an unterminated quoted field failing `malformed
        CSV at line 2`; (c) empty input emitting nothing; (d) an early
        `take(1)` leaving the borrowed parent file open; (e) `job /process`
        answering the job itself and keeping the child's pid identity across
        `wait`.
    """
    directory = root / "csv-streams"
    directory.mkdir()
    (directory / "people.csv").write_bytes(b'name,score\nalice,1\nbob,"2,5"\n')
    (directory / "blank.csv").write_bytes(b"")
    (directory / "torn.csv").write_bytes(b'name,score\nalice,"2,5')
    rows_script = root / "csv-rows.pn"
    rows_script.write_text(CSV_ROWS)
    rows_expected = "(2, alice, 1, 2,5, (), malformed CSV at line 2, 1, nil)"
    rows_args = ("-I", rows_script, "--", directory)
    check(invoke(*rows_args), rows_expected)
    check(invoke("run-native", *rows_args), rows_expected)

    process_script = root / "csv-process.pn"
    process_script.write_text(CSV_PROCESS)
    check(invoke("-I", process_script), "(true, Process, true, true, true)")
    check(invoke("run-native", "-I", process_script), "(true, Process, true, true, true)")


def test_compat_delete_at(root):
    """Table `delete` answers `nil` while it deletes; `at` on a string is `nil`.

    (a) a present key deleting its entry and a missing key deleting
        nothing, both answering `nil`, while table `remove` and tuple
        `delete`/`remove`/`at` keep their results; (b) `at` on a string
        answering `nil` for every index while call syntax keeps indexing
        characters and `slice` stays end-exclusive.
    """
    built = []
    table_delete = """x = (a=1, b=2)
(x delete("a"), x keys, x delete("z"), x keys)"""
    check(invoke("-I", "-e", table_delete), "(nil, (b), nil, (b))")
    built.append((("-I", "-e", table_delete), "(nil, (b), nil, (b))"))

    unchanged = """r = (a=1, b=2)
y = (1, 2, 3)
(r remove("a"), r keys, y delete(1), y, y at 1, y at 5, y at (-1))"""
    check(invoke("-I", "-e", unchanged), "((b=2), (b), (1, 3), (1, 3), 3, nil, 3)")
    built.append((("-I", "-e", unchanged), "((b=2), (b), (1, 3), (1, 3), 3, nil, 3)"))

    table_at = """t = (a=1)
(t at "a", t at "z")"""
    check(invoke("-I", "-e", table_at), "(1, nil)")
    built.append((("-I", "-e", table_at), "(1, nil)"))

    # A `#` inside a shell string is an argument, not a comment.
    check(invoke("-I", "-e", 'shell echo "# not a comment" | collect'),
          "# not a comment\n(<CommandResult>)")
    built.append((("-I", "-e", 'shell echo "# not a comment" | collect'), "# not a comment\n(<CommandResult>)"))

    string_at = """x = "abcd"
neg = -1
neg5 = -5
(x at 0, x at 1, x at 4, x at 5, x at neg, x at neg5, x at 1.0, x at "1", x(1), x(-1), x(4), "abcd" slice(1))"""
    check(invoke("-I", "-e", string_at), "(nil, nil, nil, nil, nil, nil, nil, nil, b, d, nil, bcd)")
    built.append((("-I", "-e", string_at), "(nil, nil, nil, nil, nil, nil, nil, nil, b, d, nil, bcd)"))

    book_example = '''("abc" length, "abc" at 1, "abc" slice(1), "abc" reverse, "ab" + "cd", "abc" ord, 97 chr, "a\\uABCD" ord(1))'''
    check(invoke("-I", "-e", book_example), "(3, nil, bc, cba, abcd, 97, a, 43981)")
    built.append((("-I", "-e", book_example), "(3, nil, bc, cba, abcd, 97, a, 43981)"))
    check_native(built)

CMP_SORT = """numbers = (1 cmp 2, 2 cmp 1, 2 cmp 2)
strings = ("a" cmp "b", "b" cmp "a", "ab" cmp "ab")
mixed = (3 cmp 1.5, 1 cmp 1.0, 1.0 cmp 1)
others = (nil cmp(nil), true cmp(false))
difference = (5 <=> 3, 3 <=> 5, 5 <=> 5)
sorted = ((3, 1, 2) sort, (3, 1, 2) sort(false), (3, 1, 2) sort(true), (3, 1, 2) sort(nil))
rejected = (1, 2) sort(0) catch (err): err /message.
rejected_two = (1, 2) sort(2) catch (err): err /message.
(numbers, strings, mixed, others, difference, sorted, rejected, rejected_two)
"""


def test_compat_cmp_sort(root):
    """`cmp` is the classic spaceship and `sort` rejects non-boolean comparators
    (plans/compat-remediation.md a5, a6); `<=>` keeps its difference semantics,
    and mixed integers and decimals compare numerically rather than by
    classic's tagged-bit accident."""
    script = root / "cmp-sort.pn"
    script.write_text(CMP_SORT)
    expected = ("((-1, 1, 0), (-1, 1, 0), (1, 0, 0), (nil, 0), (-2, 2, 0), "
                "((1, 2, 3), (3, 2, 1), (1, 2, 3), (1, 2, 3)), sort: invalid cmp type, sort: invalid cmp type)")
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)
    for options in (("-I",), ("run-native", "-I")):
        uncaught = invoke(*options, "-e", "(1, 2) sort(0)")
        assert uncaught.returncode != 0 and "sort: invalid cmp type" in uncaught.stderr, uncaught.stderr


def test_compat_slice_ranges(root):
    """A reversed range is empty on a string and order-insensitive on a
    collection (reports/project-review.md §1.1); the string arm used to add
    the two bounds and read the sum as an index."""
    reversed_string = """("abc" slice(2, 1), "abcdef" slice(4, 2), "abcdef" slice(5, 2),
 "abc" slice(3, 3), "abc" slice(2, 2))"""
    check(invoke("-I", "-e", reversed_string), "(, , , , )")
    check(invoke("run-native", "-I", "-e", reversed_string), "(, , , , )")

    ordered = """("abcd" slice(1), "abcdef" slice(1, 3), "abc" slice(-2),
 "abc" slice(1, -1), (1, 2, 3) slice(2, 1), (1, 2, 3) slice(1, 9))"""
    check(invoke("-I", "-e", ordered), "(bcd, bc, bc, b, (2, 3), (2, 3))")
    check(invoke("run-native", "-I", "-e", ordered), "(bcd, bc, bc, b, (2, 3), (2, 3))")


POUR = r"""Person = Class (name, age): /name = name, /age = age.
Badge = Class (n): /n = n.
Badge string = (): "<" + (/n string) + ">".
"Say :this to :whom" pour(this="hello", whom="world") say
"12:30 http://x.org :( a: b:" pour say
":(width)px, :(height)px" pour(width=3, height=4.5) say
"key::value :::k" pour(k=1) say
":a:b:a" pour(a="x", b="y") say
":t" pour(t=":u ::") say
":t" pour(t=(1, 2)) say
"Dear :name, :age" pour(Person("Ada", 36)) say
"Dear :name, :age" pour((name="Bob", age=nil, extra=1)) say
"[:badge]" pour(badge=Badge(7)) say
"plain" pour say
":(größe) m" pour(größe=2) say
Try = (block): block() catch (e): e /message say..
Try((): ":a :b" pour(a=1).)
Try((): ":a" pour(a=1, b=2).)
Try((): ":a" pour(b=2).)
Try((): ":a" pour.)
Try((): ":a" pour(a=1, a=2).)
Try((): ":a" pour((x=1)).)
Try((): ":a" pour((1, 2)).)
Try((): ":a" pour("x").)
Try((): ":a" pour((a=1), a=2).)
"""


def test_pour(root):
    """`pour` fills the `:name` and `:(name)` slots of a string from named
    values, a table or an instance, and fails before rendering when a slot
    and its values do not match."""
    script = root / "pour.pn"
    script.write_text(POUR)
    expected = r"""Say hello to world
12:30 http://x.org :( a: b:
3px, 4.5px
key:value :1
xyx
:u ::
(1, 2)
Dear Ada, 36
Dear Bob, nil
[<7>]
plain
2 m
pour: no value for :b
pour: no slot for b
pour: no value for :a
pour: no value for :a
duplicate argument
pour: no value for :a
pour expects named values, or one table or object
pour expects named values, or one table or object
pour expects named values, or one table or object"""
    check(invoke("-I", script), expected)
    check(invoke("run-native", "-I", script), expected)


def test_class_key(root):
    """The keyword is `Class` (plans/class-keyword.md): lowercase `class` is
    an ordinary identifier, so `(class="x")` is a named table with a `class`
    key — what HTML attributes need."""
    keys = """x = (class="y", a=1)
(x at "class", (x keys at 0) string, (x keys at 1) string)"""
    check(invoke("-I", "-e", keys), "(y, (class), (a))")
    check(invoke("run-native", "-I", "-e", keys), "(y, (class), (a))")

    bare = """Color = Class
Color meta length = (): 7.
why = (e): e /message.
(Color length, class meta catch why)"""
    check(invoke("-I", "-e", bare), "(7, Lobby does not understand class)")
    check(invoke("run-native", "-I", "-e", bare), "(7, Lobby does not understand class)")


def test_class_inheritance(root):
    """A class is an instance of the `Class` kind, whose parent is `VTable`;
    inheritance names the parent before `Class` (plans/class-keyword.md)."""
    classes = """Pair = Class (left, right): /left = left, /right = right.
Derived = Pair Class
(Derived(7, 8) is(Pair), Derived(7, 8) is(Object), Derived is(Class),
 Pair is(Class), Pair is(VTable), Class is(Class), (1 is(Class)), Pair kind)"""
    expected = "(true, true, true, true, true, true, (false), Class)"
    check(invoke("-I", "-e", classes), expected)
    check(invoke("run-native", "-I", "-e", classes), expected)

    body = invoke("-e", """Pair = Class (left): /left = left.
Derived = Pair Class (left, right): /left = left.
""")
    assert body.returncode != 0 and "expected ':' to start a block" in body.stderr, body.stderr


def test_site_generator(root):
    """site/generate.pn (plans/site.md): splits the book into chapters with
    front matter, counts the examples, and writes a page through the markup
    cup — identically in both modes."""
    site = Path(__file__).resolve().parent.parent
    docs = root / "docs"
    out = root / "site"
    docs.mkdir()
    out.mkdir()
    for options in (("-I",), ("run-native", "-I")):
        result = invoke(*options, site / "site" / "generate.pn", "--", site / "BOOK.md", docs, out)
        assert result.returncode == 0, result.stderr
        assert "chapters: 16" in result.stdout, result.stdout
        # The example count tracks the book: every ```grappa fence is the
        # same count tests/book.py reports, so the pin survives new examples.
        fences = sum(1 for line in (site / "BOOK.md").read_text().split("\n") if line.strip() == "```grappa")
        assert f"examples: {fences}" in result.stdout, result.stdout
    chapters = sorted(path.name for path in docs.glob("*.md"))
    assert chapters == sorted(_chapter_names()), chapters
    head = (docs / "classes.md").read_text()
    assert head.startswith('---\ntitle: "Classes"\nslug: "classes"\norder: 7\n---\n'), head[:80]
    page = (out / "probe.html").read_text()
    assert page.startswith("<!doctype html><html lang=\"en\">") and "<h1>Hello</h1>" in page, page


def _chapter_names():
    site = Path(__file__).resolve().parent.parent
    names = []
    for line in (site / "BOOK.md").read_text().split("\n"):
        if line.startswith("## ") and "." in line[3:]:
            title = line[3:].split(".", 1)[1].strip()
            if ":" in title:
                continue
            slug = "".join(c.lower() if c.isalnum() else " " for c in title)
            names.append("-".join(slug.split()) + ".md")
    return names


def test_binding_regressions(root):
    """A name is a slot, not an expression: `(name)` is a tuple, and
    `Trim(x)` inside an argument list resolves the local. Both used to read
    nil when the name was bound in the same frame (found by site/generate.pn)."""
    tuple_binding = """x = 65
y = x + 32
why = (e): e /message.
(y chr, (y) chr catch why)"""
    check(invoke("-I", "-e", tuple_binding), "(a, Tuple does not understand chr)")
    check(invoke("run-native", "-I", "-e", tuple_binding), "(a, Tuple does not understand chr)")

    # `and`, `or` and a condition ask for what the parentheses hold, not for
    # the one-element tuple, which would always be true.
    logical = """f = false
either = (c): (c == 1) or (c == 2).
both = (c): (c > 1) and (c < 3).
pick = (c): if ((c == 1) or (c == 2)): "yes". else: "no"..
twice = if ((f)): "yes". else: "no".
i = 0
while ((i < 3) and (i < 2)): i += 1.
x = (f)
(either(1), either(2), either(3), both(1), both(2), pick(2), pick(3), twice, i, if (x): "tuple". else: "no".)"""
    expected = "(true, true, false, false, true, yes, no, no, 2, tuple)"
    check(invoke("-I", "-e", logical), expected)
    check(invoke("run-native", "-I", "-e", logical), expected)

    calls = """f = (line): line.
g = (): f("a") + f("b").
(g(), (g()), ((g())))"""
    check(invoke("-I", "-e", calls), "(ab, (ab), ((ab)))")
    check(invoke("run-native", "-I", "-e", calls), "(ab, (ab), ((ab)))")


def test_process_pool(root):
    """A ProcessPool services several children on one thread
    (plans/concurrency.md P3): a bounded spawn, completion-order `next`,
    `drain`, and a bounded wait that answers nil. The pool works the same
    on an explicit `CLI()` receiver, not only the built-in `shell`."""
    built = []
    script = root / "pool.pn"
    script.write_text("""cli = CLI()
cli extend systemCLI
pool = ProcessPool(2)
a = cli start(Command(ARGV at 0, ("-c", "sleep 0.2; echo a")))
b = cli start(Command(ARGV at 0, ("-c", "echo b")))
c = cli start(Command(ARGV at 0, ("-c", "echo c")))
accepted = pool spawn(a)
second = pool spawn(b)
full = pool spawn(c)
lines = b /stdout lines | collect
first = pool next(5000)
(first /stdout, accepted, second, full, lines, pool running)
""")
    sh = "/bin/sh"
    check(invoke("-I", script, "--", sh), "(nil, true, true, false, (b), 1)")
    direct = [(("-I", script, "--", sh), "(nil, true, true, false, (b), 1)")]

    drained = """pool = ProcessPool(3)
sh = "/bin/sh"
a = shell start(Command(sh, ("-c", "sleep 0.2; echo a")))
b = shell start(Command(sh, ("-c", "echo b")))
c = shell start(Command(sh, ("-c", "sleep 0.1; echo c")))
(pool spawn(a), pool spawn(b), pool spawn(c))
lines = (a /stdout lines | collect, b /stdout lines | collect, c /stdout lines | collect)
results = pool drain
(results length, lines, pool running)"""
    check(invoke("-I", "-e", drained), "(3, ((a), (b), (c)), 0)")
    built.append((("-I", "-e", drained), "(3, ((a), (b), (c)), 0)"))

    # A collection due when `drain` starts must not free its result list.
    pairs = ", ".join(f"({i}, {i})" for i in range(1500))
    collected = f"""pool = ProcessPool(2)
a = shell start(Command("/bin/sh", ("-c", "/bin/sleep 0.2; exit 3")))
b = shell start(Command("/bin/sh", ("-c", "/bin/sleep 0.6; exit 4")))
(pool spawn(a), pool spawn(b))
all = ({pairs}, pool drain)
results = all at 1500
(results length, results at(0) /exitCode, results at(1) /exitCode)"""
    check(invoke("-I", "-e", collected), "(2, 3, 4)")
    # The 1500-pair literal alone can take the compiler over COMPILE_LIMIT.
    built.append((("-I", "-e", collected), "(2, 3, 4)", {"timeout": 300}))

    empty = """pool = ProcessPool(1)
(pool next(10), pool drain, pool running)"""
    check(invoke("-I", "-e", empty), "(nil, (), 0)")
    built.append((("-I", "-e", empty), "(nil, (), 0)"))

    misuse = invoke("-e", "pool = ProcessPool(1)\npool spawn(1)\n")
    assert misuse.returncode != 0 and "a pool holds processes" in misuse.stderr, misuse.stderr

    alias = """both = (CommandPool(2) is(ProcessPool), ProcessPool(2) is(CommandPool))
pool = CommandPool(1)
a = shell start(Command("/bin/sh", ("-c", "echo z")))
spawned = pool spawn(a)
a wait
(both, spawned, a /stdout lines | collect, pool next(5000), pool running)"""
    check(invoke("-I", "-e", alias), "((true, true), true, (z), <CommandResult>, 0)")
    built.append((("-I", "-e", alias), "((true, true), true, (z), <CommandResult>, 0)"))
    check_native(direct + built)

def test_multi_poll(root):
    """Several children are serviced by one poll (plans/fibers-async.md
    R.2, change 3): pool members that each wait for their own input
    still finish together, and each result carries its child's output."""
    script = root / "multi_poll.pn"
    script.write_text("""pool = ProcessPool(3)
sh = "/bin/sh"
a = shell start(Command(sh, ("-c", "read x; echo A$x")))
b = shell start(Command(sh, ("-c", "read x; echo B$x")))
c = shell start(Command(sh, ("-c", "echo C")))
(pool spawn(a), pool spawn(b), pool spawn(c))
a /stdin write("1\\n")
b /stdin write("2\\n")
results = pool drain
(results length, a /stdout lines | collect, b /stdout lines | collect, c /stdout lines | collect)
""")
    sh = "/bin/sh"
    check(invoke("-I", script, "--", sh), "(3, (A1), (B2), (C))")
    check(invoke("run-native", "-I", script, "--", sh), "(3, (A1), (B2), (C))")


def check_core(root):
    """The shared-language checks every run starts with: core values,
    operators, pipelines, directory records, and the ARGV/emit/check/error
    surface. GRAPPA_TEST_FILTER skips these so a single fixture runs alone."""
    built = []
    script = root / "core.pn"
    script.write_text(CORE)
    expected = "(4, 13, 16, 15, -77, 9, Potion, 3.25, -1025)"
    check(invoke("-I", script), expected)
    built.append((("-I", script), expected))

    operators = 'optional = (x=N|y=N): x + y.\n(5 |> 2 & 3, optional(8), | 4 + 5 .)'
    check(invoke("-I", "-e", operators), "(7, 8, 9)")
    built.append((("-I", "-e", operators), "(7, 8, 9)"))

    pipeline_expected = "((2, 4), 2, 1, (5, 15, 6, 16), (nil), 0, ((1, 2)), true)"
    check(invoke("-I", "-e", PIPELINES), pipeline_expected)
    built.append((("-I", "-e", PIPELINES), pipeline_expected))

    directory = root / "entries"
    directory.mkdir()
    (directory / "report draft.txt").write_bytes(b"hello")
    (directory / "subdir").mkdir()
    (directory / "linked.txt").symlink_to("report draft.txt")
    directory_expected = "(true, ((name=report draft.txt, size=5)), 0, 1, 0)"
    directory_args = ("-I", "-e", DIRECTORY_PIPELINE, "--", directory, root / "missing")
    check(invoke(*directory_args), directory_expected)
    built.append((directory_args, directory_expected))

    for source, diagnostic in (
        ("1 | 2", "expected a pipeline stage; use |> for bitwise OR"),
        ("nil | collect | count", "a pipeline sink must be the last stage"),
        ("1 | flatmap((n): (n, n).) | count", "flatmap must return a cursor"),
        ("pipe = items((1,)), pipe = pipe | flatmap((n): pipe.), pipe | count", "active cursor"),
    ):
        invalid = invoke("-e", source)
        assert invalid.returncode != 0 and diagnostic in invalid.stderr, invalid.stderr

    probe = 'source = Directory(ARGV at 0) entries, source | take(1) | count, "Ready" say, read'
    with subprocess.Popen(
        [GRAPPA, "-e", probe, "--", directory], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        env=interpreted_environment(),
    ) as proc:
        wait_for_output(proc, proc.stdout.fileno(), b"Ready\n")
        paths = [fd.readlink() for fd in Path(f"/proc/{proc.pid}/fd").iterdir()]
        assert directory not in paths, paths
        proc.communicate(b"\n", timeout=8)
        assert proc.returncode == 0

    args_script = root / "args.pn"
    args_script.write_text(SCRIPT_ARGUMENTS)
    script_options = ("--help", "report draft.txt", "--verbose", "--version", "--tui", "-I")
    args_expected = "(true, true, (report draft.txt, --version, --tui, -I))"
    check(invoke("run", "-I", args_script, *script_options), args_expected)
    check(invoke("run", "-I", args_script, "--", *script_options), args_expected)
    direct = [(("-I", args_script, *script_options), args_expected)]
    check(invoke("-I", "-e", "ARGV", "--", "--", "--check", "-e", ""), "(--, --check, -e, )")

    generated = invoke("emit", script)
    assert generated.returncode == 0, generated.stderr
    assert "fn fn_0(" in generated.stdout
    assert "while (rt.transfer())" in generated.stdout
    assert "try rt.closure(ctx, fn_" in generated.stdout

    bad = invoke("check", "-e", "n = 1\nbreak")
    assert bad.returncode != 0
    assert "<command line>:2:1: loop control outside a loop" in bad.stderr

    err = invoke("-I", "-e", "n = 3\nn / 0")
    assert err.returncode != 0 and "division by zero" in err.stderr, err.stderr

    gc = invoke("-I", "-e", """make = (x): (): x = x + 1..
counter = make(4)
i = 0
while (i < 2000):
  tuple = (i, " transient", (i, i))
  i++
.
(counter(), counter(), i)
""")
    check(gc, "(5, 6, 2000)")

    messages = root / "messages.pn"
    messages.write_text(MESSAGES)
    message_result = "(Potion, 7, (2, 4), 30, 43981, 5, 8)"
    check(invoke("-I", messages), message_result)

    (root / "fruit.pn").write_text('Fruit = Class\nFruit name = (): "pear".\n(2, 3) print\n')
    imports = root / "imports.pn"
    imports.write_text('load "fruit"\nload "fruit"\n(Fruit() name, "6 * 7" eval)\n')
    check(invoke("-I", imports), "23(pear, 42)")

    imports.write_text('name = "fr" + "uit"\nload(name)\nload(name)\nsource = "(x): x + 2."\nf = source eval\n(Fruit() name, f(40))\n')
    check(invoke("run", "-I", imports), "23(pear, 42)")

    invalid_eval = invoke("-e", 'source = "break"\nsource eval')
    assert invalid_eval.returncode != 0
    assert "<command line> (eval):1:1: loop control outside a loop" in invalid_eval.stderr, invalid_eval.stderr

    cyclic = root / "cyclic.pn"
    cyclic.write_text('load "cyclic"\n')
    cyclic_import = invoke(cyclic)
    assert cyclic_import.returncode != 0 and "cyclic source load" in cyclic_import.stderr, cyclic_import.stderr

    (root / "bad.pn").write_text('break\n')
    bad_import = root / "bad-import.pn"
    bad_import.write_text('load "bad"\n')
    invalid_import = invoke("check", bad_import)
    assert invalid_import.returncode != 0
    assert f"{root / 'bad.pn'}:1:1: loop control outside a loop" in invalid_import.stderr, invalid_import.stderr

    file_script = root / "files.pn"
    data = root / "data.txt"
    file_script.write_text(f'''w = File("{data}", "w")
n = w write("potion")
w close
r = File("{data}", "r")
b = r read(6)
end = r read(1)
r close
(n, b kind, b length, b string, b(0) string, end, ARGV(0))
''')
    check(invoke("-I", file_script, "--", "example"), "(6, Bytes, 6, potion, p, nil, example)")
    assert data.read_bytes() == b"potion"

    rel_script = root / "relational.pn"
    rel_script.write_text(RELATIONAL)
    relational_expected = "\n".join((
        "((id=1), (id=2))",
        "((category=A, count=3), (category=B, count=1))",
        "((category=A, total=17), (category=B, total=2))",
        "19",
        "((id=1), (id=2))",
        "((id=3))",
        "3",
        "((id=1, label=First), (id=2, label=First), (id=3, label=Second))",
        "((id=1, label=nil), (id=2, label=nil), (id=3, label=nil))",
        "3",
        "((sale_id=1), (sale_id=2), (sale_id=3))",
        "(((amount=1)), ((id=8)), false, true, false)",
    ))
    check(invoke("-I", rel_script), relational_expected)
    built.append((("-I", rel_script), relational_expected))

    invalid_relations = (
        ('(1, 2) extend relalg', "relalg rows must be named tables"),
        ('((id=1), (name=2)) extend relalg', "relalg rows must expose the same columns"),
        ('rows = (id=1), rows extend relalg where (): false. select("missing")', "unknown relational column"),
        ('rows = (id=1, val=2), rows extend relalg join((id=1, val=3), "id")', "duplicate column names"),
    )
    for source, message in invalid_relations:
        invalid = invoke("-e", source)
        assert invalid.returncode != 0 and message in invalid.stderr, invalid.stderr

    rooted = invoke("-I", "-e", """rows = ((id=1), (id=2))
rows extend relalg
kept = rows filter (row):
  rows pop
  i = 0
  while (i < 1000): fresh = (i, i), i++.
  (row at "id") > 0
.
kept select("id")
""")
    check(rooted, "((id=1), (id=2))")

    check_native(direct + built)

    original = os.getenv("ORIGINAL_POTION")
    if original:
        ref = execute([original, "-B", "-I", script], text=True, capture_output=True, timeout=15)
        check(ref, expected)
        ref = execute([original, "-B", "-I", messages], text=True, capture_output=True, timeout=15)
        check(ref, message_result)


def check_tui_build(root):
    """Build the TUI script once and exercise both the interpreted and the
    built binary under the pty harness (skipped by GRAPPA_TEST_FILTER)."""
    ui_source = root / "tui.pn"
    ui_source.write_text(TUI)
    ui_binary = root / "tui"
    build = invoke("build", ui_source, "-o", ui_binary)
    assert build.returncode == 0, build.stderr
    for command, tui_command in (([GRAPPA, ui_source], [GRAPPA, "--tui", ui_source]), ([ui_binary], [ui_binary, "--tui"])):
        env = interpreted_environment()
        for exit_mode in ("quit", "interrupt", "error"):
            test_tui(tui_command, exit_mode, env)
        test_headless(command, env)


def test_examples(root):
    """Every example in `examples/` checks clean. A cup is checked through
    an importer, which binds it as a cup."""
    examples = Path(__file__).resolve().parent.parent / "examples"
    for source in sorted(examples.glob("*.pn")):
        result = invoke("check", source)
        assert result.returncode == 0, (source, result.stderr)
    importer = root / "examples-importer.pn"
    for source in sorted(examples.glob("*/*.pn")):
        importer.write_text(f'load "{source}" as example\n')
        result = invoke("check", importer)
        assert result.returncode == 0, (source, result.stderr)


def test_original_parity(root):
    """The snippets of reports/original-potion-comparison.md §2 that still
    agree with classic, pinned in both modes; the frozen and documented
    differences (a1, a2, and §2b) are covered elsewhere."""
    agreeing = """((1 <=> 2, 2 <=> 1, 1 <=> 1), (3, 1, 2) sort, (3, 1, 2) sort(false),
 (1, 2) join("-"), 3 times (i): nil., 1 to 2: nil., number("oops"),
 (if (1 < 2): "yes". else: "no".), "abc" ord, 97 chr)"""
    check(invoke("-I", "-e", agreeing), "((1, -1, 0), (1, 2, 3), (3, 2, 1), 1-2, 3, 2, nil, (yes), 97, a)")
    check(invoke("run-native", "-I", "-e", agreeing), "((1, -1, 0), (1, 2, 3), (3, 2, 1), 1-2, 3, 2, nil, (yes), 97, a)")

    fixed = """t = (a=1, b=2)
(1 cmp 2, "abcd" at 1, t delete("a"), t)"""
    check(invoke("-I", "-e", fixed), "(-1, nil, nil, (b=2))")
    check(invoke("run-native", "-I", "-e", fixed), "(-1, nil, nil, (b=2))")

    # A named argument counts whatever its place, also past the number of
    # arguments given, where classic drops it.
    named = """f = (a, b:=0, c:=0): (a, b, c).
P = Class (a, b:=0, c:=0): /all = (a, b, c).
(f(1, c=5), f(c=5, a=1), f(c=5, 1, 2), P(1, c=5) /all, (f(c=5)) catch (e): e /message., (f(1, a=2)) catch (e): e /message.)"""
    said = "((1, 0, 5), (1, 0, 5), (1, 2, 5), (1, 0, 5), missing required argument, duplicate argument)"
    check(invoke("-I", "-e", named), said)
    check(invoke("run-native", "-I", "-e", named), said)


def test_site(root):
    """The site cups (plans/site.md §2.1): the scan helpers and the
    Markaby-style markup builder, checked through an importer and run in
    both modes."""
    site = Path(__file__).resolve().parent.parent / "site"
    check(invoke("check", site / "probe.pn"), "")
    expected = ("(<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
                "<title>Grappa</title><h1>Grappa</h1></head></html>, "
                "<a class=\"nav\" href=\"/book/\">Book</a>, <p>printed</p>, "
                "<div id=\"x\"><span>s</span></div>, <code>a < b</code>)")
    check(invoke("-I", site / "probe.pn"), expected)
    check(invoke("run-native", "-I", site / "probe.pn"), expected)


# An extension that calls every function `run-native` takes to the host.
HOSTED_EXTENSION = r"""const std = @import("std");
const rt = @import("runtime.zig");
const cli = @import("cli.zig");
const terminal = @import("terminal.zig");
extern "c" fn getpid() c_int;
extern "c" fn raise(signal: c_int) c_int;

const heap = std.heap.c_allocator;

fn body(ctx: *rt.Context, parent: ?*rt.Env, _: rt.Value, args: []const rt.Value) rt.Failure!rt.Value {
    var temps: [0]rt.Value = .{};
    var frame = try rt.Frame.prepare(ctx, parent, ctx.lobby, 0, &temps);
    frame.push(ctx);
    defer frame.pop(ctx);
    try rt.define(ctx, ctx.lobby, "Inside", .{ .integer = @intCast(args.len + 7) });
    return .{ .integer = 3 };
}

fn mark(_: *rt.Context, _: *anyopaque) callconv(.c) void {}
fn destroy(_: *rt.Context, _: *anyopaque) callconv(.c) void {}
var cell: u8 = 0;

/// Calls every function an extension reaches through the host.
fn exercise(ctx: *rt.Context) rt.Failure!rt.Value {
    const out = try rt.list(ctx);
    var kept = [_]rt.Value{ out, .nil, .nil };
    var roots: rt.Roots = .{ .values = &kept };
    roots.push(ctx);
    defer roots.pop(ctx);
    const env = try rt.makeEnv(ctx, null, 1);
    env.set(0, 0, .{ .integer = 1 });
    try rt.push(ctx, out, env.get(0, 0));

    kept[1] = try rt.class(ctx, .nil, .nil);
    kept[1] = try rt.class(ctx, ctx.lobby, try rt.closure(ctx, body, env, &.{}));
    _ = try rt.installMethod(ctx, kept[1], "seven", try rt.makeClosure(ctx, .{ .native = body }, env, &.{}));
    try rt.push(ctx, out, .{ .boolean = rt.hasMessage(ctx, kept[1], "nothing") });
    try rt.push(ctx, out, .{ .boolean = rt.supportsName(ctx, .{ .integer = 1 }, "nothing") });
    try rt.push(ctx, out, .{ .boolean = rt.usesCommandFallback(ctx, .{ .integer = 1 }, "nothing") });
    try rt.push(ctx, out, rt.globalCli(ctx, "nothing") orelse .nil);

    try rt.push(ctx, out, try rt.copyText(ctx, "text"));
    try rt.push(ctx, out, .{ .integer = @intCast((try rt.copyBytes(ctx, "bytes")).object.payload.bytes.len) });
    const owned = try ctx.a.dupe(u8, "own");
    try rt.push(ctx, out, .{ .integer = @intCast((try rt.ownBytes(ctx, owned)).object.payload.bytes.len) });

    kept[2] = try rt.fileInfo(ctx, "/tmp", "name", "file", 3, null);
    try rt.push(ctx, out, rt.getPath(kept[2], "name"));
    try rt.setPath(ctx, kept[2], "name", .{ .string = "other" });
    try rt.push(ctx, out, rt.send(ctx, kept[2], "name", null) catch try rt.copyText(ctx, ctx.message));

    try rt.push(ctx, out, .{ .boolean = rt.is(try rt.processValue(ctx, getpid()), .process) });
    const snapshot = rt.process.readStat(heap, getpid()) catch return ctx.fail("no stat");
    defer heap.free(snapshot.name);
    kept[2] = try rt.processTable(ctx, snapshot);
    try rt.push(ctx, out, .{ .boolean = (try rt.at(ctx, kept[2], .{ .string = "pid" })).integer == getpid() });

    kept[2] = try rt.commandResult(ctx, 1, 4, null, .{ .string = "o" }, .nil, null);
    try rt.push(ctx, out, .{ .boolean = rt.isCommandResult(ctx, kept[2]) });
    try rt.push(ctx, out, rt.getPath(kept[2], "exitCode"));

    try cli.pollMany(&.{}, ctx, 0);
    cli.stopStarted(ctx, 99);

    try rt.push(ctx, out, try rt.runBare(ctx, .{ .native = body }, "probe-bare", .{}));
    try rt.push(ctx, out, .{ .boolean = rt.isLoaded(ctx, "probe-bare") });
    kept[2] = try rt.wrapCup(ctx, "probe-bare", .{});
    try rt.push(ctx, out, try rt.send(ctx, kept[2], "Inside", null));
    kept[2] = try rt.runCup(ctx, .{ .native = body }, "probe-cup", .{});
    try rt.mergeCup(ctx, kept[2]);

    // An error from the host comes back as this side's own error.
    const failed = rt.binary(ctx, .slash, .{ .integer = 1 }, .{ .integer = 0 });
    if (failed) |_| return ctx.fail("no error") else |err| {
        if (err != error.Runtime) return ctx.fail("wrong error");
        try rt.push(ctx, out, try rt.recover(ctx, err));
    }
    try terminal.writeAll(1, "exercised\n");
    return out;
}

fn exerciseBody(ctx: *rt.Context, _: ?*rt.Env, _: *const rt.Value, _: [*]const rt.Value, _: usize, out: *rt.Value) callconv(.c) c_int {
    out.* = exercise(ctx) catch |err| return rt.status(err);
    return 0;
}
fn nativeBody(ctx: *rt.Context, _: ?*rt.Env, _: *const rt.Value, _: [*]const rt.Value, _: usize, out: *rt.Value) callconv(.c) c_int {
    const class = rt.class(ctx, ctx.lobby, .nil) catch |err| return rt.status(err);
    out.* = rt.call(ctx, class, .nil, &.{}) catch |err| return rt.status(err);
    rt.setNative(ctx, out.*, .{ .ptr = &cell, .mark = mark, .destroy = destroy }) catch |err| return rt.status(err);
    return 0;
}
fn panicBody(ctx: *rt.Context, _: ?*rt.Env, _: *const rt.Value, _: [*]const rt.Value, _: usize, _: *rt.Value) callconv(.c) c_int {
    if (ctx.line != 0) @panic("probe panic");
    return 0;
}
fn crashBody(_: *rt.Context, _: ?*rt.Env, _: *const rt.Value, _: [*]const rt.Value, _: usize, _: *rt.Value) callconv(.c) c_int {
    _ = raise(11);
    return 0;
}

pub fn grappa_ext_register(ctx: *rt.Context) rt.Failure!void {
    try rt.cupSetLocals(ctx, &.{});
    const env = try rt.makeEnv(ctx, null, 0);
    try rt.define(ctx, ctx.lobby, "exercise", try rt.makeClosure(ctx, .{ .external = exerciseBody }, env, &.{}));
    try rt.define(ctx, ctx.lobby, "tagged", try rt.makeClosure(ctx, .{ .external = nativeBody }, env, &.{}));
    try rt.define(ctx, ctx.lobby, "boom", try rt.makeClosure(ctx, .{ .external = panicBody }, env, &.{}));
    try rt.define(ctx, ctx.lobby, "crash", try rt.makeClosure(ctx, .{ .external = crashBody }, env, &.{}));
    try rt.define(ctx, ctx.lobby, "Hidden", .{ .integer = 1 });
    try rt.cupRestrictExports(ctx, &.{ "exercise", "tagged", "boom", "crash" });
}
"""

HOSTED_PROBE = """load "probe"
results = exercise()
results say
x = tagged()
"tagged" say
"""

# Blocks the host calls back, errors that pass through it, and what a child
# process of the script inherits.
HOSTED_CALLS = """down = (n): down(n + 1) + 0.
(down(0)) catch (e): (e /message string) say.
doubled = (1, 2, 3) map((v): v * 2.)
sorted = items((3, 1, 2)) | where((v): v > 1.) | collect
caught = (1, 2) map((v): raise("in block " + v string).) catch (e): e /message string.
nested = (1, 2) map((v): (raise(v) catch (e): e /value + 10.).)
(doubled, sorted, caught, nested) say
(ARGV, read) say
seen = shell sh("-c", "ls /proc/self/fd; grep -hE '^Sig(Blk|Ign|Cgt)' /proc/$PPID/status /proc/self/status; ps -o stat= --ppid $PPID; grep -c 'program.so$' /proc/$PPID/maps")
(seen stdout catch (e): e /message.) say
(1, 2) each((v): raise("uncaught").)
"""

HOSTED_LINES = """i = 0
while (i < 100000):
  "line" say
  i++
.
"""

# Stands in for a Zig that compiles something the host does not match.
HOSTED_OTHER_ZIG = """#!/bin/sh
for word in "$@"; do
  case $word in */program.zig) echo 'pub const value: c_int = 1;' > "${word%program.zig}token.zig";; esac
done
exec zig "$@"
"""


def test_hosted(root):
    """`run-native`: the script compiled alone, with `grappa` as its runtime."""
    extension = root / "probe.zig"
    extension.write_text(HOSTED_EXTENSION)
    probe = root / "probe.pn"
    probe.write_text(HOSTED_PROBE)
    expected = ("exercised\n(1, false, false, false, nil, text, 5, 3, name, FileInfo does not understand name, true, true, true, "
                "4, 3, true, 7, <Error>)\ntagged")
    calls = root / "hosted-calls.pn"
    calls.write_text(HOSTED_CALLS)
    for stress in ("0", "1"):
        env = {**os.environ, "GRAPPA_GC_STRESS": stress}
        # `--ext` before the source, and after it.
        check(invoke("run-native", "--ext", extension, probe, env=env), expected)
        check(invoke("run-native", probe, "--ext", extension, env=env), expected)
        result = invoke("run-native", "-I", calls, "one", "two words", input="typed\n", env=env)
        assert result.returncode == 1, (result.returncode, result.stderr)
        assert result.stderr.endswith("uncaught\n"), result.stderr
        lines = result.stdout.splitlines()
        assert lines[:3] == ["(call depth exceeded)",
                             "((2, 4, 6), (3, 2), in block 1, ((11), (12)))",
                             "((one, two words), typed"], lines
        # The descriptors are the three streams and `ls`'s own; no child of the
        # compiler is left; the library was deleted before the script ran.
        assert lines[4:8] == ["0", "1", "2", "3"], lines
        assert lines[-3:-1] == ["S", "0"], lines

    # A panic and a crash are the script's own process dying by a signal, with
    # no temporary folder left behind.
    temporary = root / "hosted-tmp"
    temporary.mkdir()

    def private(*args, env=None):
        with compile_slot() as slot:
            return subprocess.run([GRAPPA, "run-native", *args], text=True, capture_output=True,
                                  timeout=COMPILE_LIMIT,
                                  env={**os.environ, **slot, "TMPDIR": str(temporary), **(env or {})})

    for name, call, message in (("panic", "boom()", "panic: probe panic"),
                                ("crash", "crash()", "Segmentation fault")):
        script = root / f"hosted-{name}.pn"
        script.write_text(f'load "probe"\n"before" say\n{call}\n')
        result = private(script, "--ext", extension)
        assert result.returncode == -signal.SIGABRT, (result.returncode, result.stderr)
        assert result.stdout == "before\n" and message in result.stderr, result.stderr
        assert not list(temporary.iterdir()), list(temporary.iterdir())

    other = root / "other-zig"
    other.write_text(HOSTED_OTHER_ZIG)
    other.chmod(0o700)
    ran = root / "hosted-ran.pn"
    ran.write_text('"ran" say\n')
    result = private(ran, env={"GRAPPA_ZIG": str(other)})
    assert result.returncode == 1 and result.stdout == "", result
    assert "does not match this runtime" in result.stderr and "GRAPPA_ZIG" in result.stderr, result.stderr
    assert not list(temporary.iterdir()), list(temporary.iterdir())

    unavailable = root / "unavailable.zig"
    unavailable.write_text('const rt = @import("runtime.zig");\n'
                           'pub fn grappa_ext_register(ctx: *rt.Context) rt.Failure!void {\n'
                           '    _ = ctx;\n    _ = rt.run;\n}\n')
    loads = root / "hosted-unavailable.pn"
    loads.write_text('load "unavailable"\n')
    result = invoke("run-native", loads, "--ext", unavailable)
    assert result.returncode != 0 and "rt.run is not available under run-native" in result.stderr, result.stderr

    # A closed pipe ends the script by signal, as it ends an executable.
    lines = root / "hosted-lines.pn"
    lines.write_text(HOSTED_LINES)
    binary = root / "hosted-lines"
    built = invoke("build", lines, "-o", binary)
    assert built.returncode == 0, built.stderr
    for command in ([binary], [GRAPPA, "run-native", lines]):
        with compile_slot() as slot, subprocess.Popen(
                command, stdout=subprocess.PIPE, env={**os.environ, **slot}) as proc:
            try:
                wait_for_output(proc, proc.stdout.fileno(), b"line\n")
                proc.stdout.close()
                assert proc.wait(timeout=20) == -signal.SIGPIPE, proc.returncode
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()

    # Ctrl-C reaches the script and the command it is waiting for.
    waits = root / "hosted-waits.pn"
    waits.write_text('"ready" say\nshell sleep("60")\n')
    with compile_slot() as slot, subprocess.Popen(
            [GRAPPA, "run-native", waits], stdout=subprocess.PIPE, process_group=0,
            env={**os.environ, **slot}) as proc:
        try:
            wait_for_output(proc, proc.stdout.fileno(), b"ready\n")
            children = Path(f"/proc/{proc.pid}/task/{proc.pid}/children")
            deadline = time.monotonic() + 8
            while not children.read_text().split():
                assert time.monotonic() < deadline, "the command did not start"
                time.sleep(0.02)
            child = int(children.read_text().split()[0])
            os.killpg(proc.pid, signal.SIGINT)
            assert proc.wait(timeout=8) == -signal.SIGINT, proc.returncode
            deadline = time.monotonic() + 8
            while Path(f"/proc/{child}/cmdline").exists() and Path(f"/proc/{child}/cmdline").read_bytes():
                assert time.monotonic() < deadline, "the command outlived the script"
                time.sleep(0.02)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()


class Screen:
    """What a terminal would show: the escape codes the session emits, applied
    to a grid, with the deferred wrap at the last column."""

    def __init__(self, columns, rows):
        self.columns, self.rows = columns, rows
        self.lines = [[" "] * columns for _ in range(rows)]
        self.row = self.column = 0
        self.wrapping = False
        self.scrolled = []

    def down(self):
        if self.row + 1 < self.rows:
            self.row += 1
        else:
            self.scrolled.append("".join(self.lines.pop(0)).rstrip())
            self.lines.append([" "] * self.columns)

    def feed(self, text):
        for match in re.finditer(r"\x1b\[([?0-9;]*)([a-zA-Z])|(.)", text, re.S):
            code, final, char = match.groups()
            if final:
                count = int(code) if code.isdigit() else 1
                if final in "ABCDH":
                    self.wrapping = False
                if final == "A":
                    self.row = max(0, self.row - count)
                elif final == "B":
                    self.row = min(self.rows - 1, self.row + count)
                elif final == "C":
                    self.column = min(self.columns - 1, self.column + count)
                elif final == "D":
                    self.column = max(0, self.column - count)
                elif final == "H":
                    self.row = self.column = 0
                elif final in "KJ":
                    if final == "J" and code == "2":
                        self.lines = [[" "] * self.columns for _ in range(self.rows)]
                        continue
                    self.lines[self.row][self.column:] = [" "] * (self.columns - self.column)
                    if final == "J":
                        for row in range(self.row + 1, self.rows):
                            self.lines[row] = [" "] * self.columns
                else:
                    assert final in "mhl", match.group(0)
            elif char == "\r":
                self.column, self.wrapping = 0, False
            elif char == "\n":
                self.down()
                self.wrapping = False
            else:
                assert char >= " ", repr(char)
                if unicodedata.combining(char):
                    self.lines[self.row][max(0, self.column - (0 if self.wrapping else 1))] += char
                    continue
                wide = 2 if unicodedata.east_asian_width(char) in "WF" else 1
                if self.wrapping or self.column + wide > self.columns:
                    self.column, self.wrapping = 0, False
                    self.down()
                self.lines[self.row][self.column:self.column + wide] = [char, ""][:wide]
                if self.column + wide >= self.columns:
                    self.column, self.wrapping = self.columns - 1, True
                else:
                    self.column += wide

    def text(self):
        lines = self.scrolled + ["".join(line).rstrip() for line in self.lines]
        return "\n".join(lines).rstrip()


class Terminal:
    """A session on a pty of its own, as its controlling terminal."""

    def __init__(self, root, columns=60, rows=40, **environment):
        self.master, self.slave = pty.openpty()
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))
        self.saved = termios.tcgetattr(self.slave)
        self.screen = Screen(columns, rows)
        self.log = bytearray()
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.unfinished = ""
        env = {**interpreted_environment(), "PATH": os.environ["PATH"], "TERM": "xterm",
               "XDG_STATE_HOME": str(root / "state"), **environment}
        env = {name: value for name, value in env.items() if value is not None}
        env.pop("NO_COLOR", None) if "NO_COLOR" not in environment else None
        self.proc = subprocess.Popen([GRAPPA], stdin=self.slave, stdout=self.slave, stderr=self.slave,
                                     env=env, cwd=root, start_new_session=True,
                                     preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
        LIVE.add(self.proc.pid)

    def __enter__(self):
        self.until(lambda new: b"\x1b[?25h" in new or new.endswith("› ".encode()), 0)
        return self

    def __exit__(self, *_):
        if self.proc.poll() is None:
            kill_group(self.proc.pid)
            self.proc.wait()
        LIVE.discard(self.proc.pid)
        os.close(self.master)
        os.close(self.slave)

    def read(self, wait):
        if not select.select([self.master], [], [], wait)[0]:
            return False
        data = os.read(self.master, 65536)
        self.log.extend(data)
        text = self.unfinished + self.decoder.decode(data)
        cut = re.search(r"\x1b(\[[?0-9;]*)?$", text)
        self.unfinished = text[cut.start():] if cut else ""
        self.screen.feed(text[:cut.start()] if cut else text)
        return True

    def until(self, done, mark):
        deadline = time.monotonic() + 8
        while not done(bytes(self.log[mark:])):
            assert time.monotonic() < deadline, (self.screen.text(), bytes(self.log[mark:])[-500:])
            self.read(0.05)

    def settle(self):
        while self.read(0.15):
            pass

    def send(self, keys):
        """Type `keys` and take in what they draw."""
        os.write(self.master, keys.encode())
        self.settle()

    def enter(self, keys):
        """Type `keys`, which submit, and wait for the next prompt."""
        mark = len(self.log)
        os.write(self.master, keys.encode())
        self.until(lambda new: b"\x1b[?25h" in new.partition(b"\x1b[?2004h")[2], mark)
        self.settle()
        shown = self.screen.text()
        return shown

    def last(self, keys):
        """What the entry `keys` added below itself."""
        shown = self.enter(keys + "\r").removesuffix("\n›")
        return shown[shown.rfind("\n› ") + 1:]

    def interrupt(self, source, pause=0.4):
        mark = len(self.log)
        os.write(self.master, (source + "\r").encode())
        self.until(lambda new: b"\x1b[?2004l" in new, mark)
        time.sleep(pause)
        mark = len(self.log)
        os.write(self.master, b"\x03")
        self.until(lambda new: b"\x1b[?25h" in new.partition(b"\x1b[?2004h")[2], mark)
        self.settle()
        assert self.screen.text().endswith("  interrupted\n›"), self.screen.text()

    def leave(self, how):
        if how == "sigterm":
            self.proc.send_signal(signal.SIGTERM)
        else:
            os.write(self.master, how.encode())
        deadline = time.monotonic() + 8
        while self.proc.poll() is None:
            assert time.monotonic() < deadline, self.screen.text()
            self.read(0.05)
        assert self.proc.returncode == (-signal.SIGTERM if how == "sigterm" else 0), self.proc.returncode
        assert termios.tcgetattr(self.slave) == self.saved


def session(source, root=None, stress=True, **environment):
    """Entries through `grappa repl` without a terminal."""
    env = {**interpreted_environment(), **environment}
    if not stress:
        env["GRAPPA_GC_STRESS"] = "0"
    return run_command([GRAPPA, "repl"], input=source, text=True, env=env, cwd=root)


def check_session_scope(root):
    def expect(source, output, errors="", status=0):
        for stress in (True, False):
            result = session(source, root, stress)
            assert (result.stdout, result.stderr, result.returncode) == (output, errors, status), (source, result)

    # One slot for each name: a closure made earlier sees what comes later.
    expect("x = 5\nf = (): x.\nx = 6\nf()\nx += 1, f()\n", "= 5\n= function()\n= 6\n= 6\n= 7\n")
    # Globals and classes last; the scope grows past many closures.
    expect("Point = Class (a): /a = a.\np = Point(3)\np /a\nG = 2\n(): G.\n",
           "= Point\n= <Point a=3>\n= 3\n= 2\n= function()\n")
    many = "".join(f"v{i} = ({i}, (): v{i}.)\n" for i in range(60))
    result = session(many + "keep = 0\nv0(1)() at(0) + v59(1)() at(0)\n", root)
    assert result.returncode == 0 and result.stdout.endswith("= 0\n= 59\n"), result
    # Nothing to show: nil, `say`, `print`. An empty string is a value.
    expect('nil\n"a" say\n"b" print\n\n""\ny = nil\n', 'a\nb= ""\n')
    expect('it\n41\nit + 1\nsay "x"\nit\n', "= 41\n= 42\nx\n= 42\n")
    expect('it = 3\n10\nit\nf = (): it.\nit = 4\nf()\n', "= 3\n= 10\n= 3\n= function()\n= 4\n= 4\n")
    # A line that is open goes on; a wrong one is reported at once.
    expect('if true:\n  1\n.\n(2,\n3)\n"a\nb"\n4 +\n5\nt = (k=\n1)\n',
           '= 1\n= (2, 3)\n= "a\\nb"\n= 9\n= (k=1)\n')
    expect("x = )\n2\n", "= 2\n", "entry 1:1:6: expected an expression\n", 1)
    expect("if x\n3\n", "= 3\n", "entry 1:1:5: expected ':' to start a block\n", 1)
    # An entry that fails half way keeps what it assigned; one that does not
    # bind adds nothing.
    expect("a = 1, b = 1 / 0\na\nb\n", "= 1\n", "entry 1:1:14: division by zero\n", 1)
    expect("zz = 1, qq ++\nzz catch (e): e /message.\n", '= "Lobby does not understand zz"\n', "entry 1:1:9: unknown assignment target\n", 1)
    expect('boom = (): 1 / 0.\nboom()\n', "= function()\n", "entry 1:1:14: division by zero\n", 1)
    expect('raise("x")\n(1 / 0) catch (e): e /message.\n', '= "division by zero"\n', "entry 1:1:1: x\n", 1)
    expect("Main\nARGV\nreturn 7\n", "= true\n= ()\n= 7\n")
    expect("line = read\nfrom input\nline\n", '= "from input\\n"\n' * 2)

    # `load` resolves from the current folder.
    (root / "helper.pn").write_text("export Twice\nTwice = (n): n * 2.\nMain\n")
    (root / "plain.pn").write_text("Shared = 8\n")
    expect('load "helper" as h\nh Twice(4)\nload "plain"\nShared\n', "= <cup>\n= 8\n= 8\n= 8\n")
    result = session("x = 1\n:names\n:help\n:what\n:quit\n9\n", root)
    assert result.returncode == 1 and "  x  1\n" in result.stdout, result
    assert ":names" in result.stdout and "unknown command" in result.stdout and "= 9" not in result.stdout, result
    assert "  nothing defined yet\n" == session(":names\n", root).stdout
    assert "\x1b" not in result.stdout

    result = execute([GRAPPA], text=True, env=interpreted_environment())
    assert result.returncode == 2 and "missing source file" in result.stderr, result
    result = execute([GRAPPA, "repl", "x"], text=True, env=interpreted_environment())
    assert result.returncode == 2 and "takes no arguments" in result.stderr, result


def check_session_look(root):
    with Terminal(root) as tty:
        assert re.match(r"Grappa \S+ · :help for help, Ctrl-D to leave\n\n›$", tty.screen.text()), tty.screen.text()
        assert tty.last("x = 5") == "› x = 5\n= 5"
        tty.send("double = (n):\r")
        tty.send("if n:\rn * 2\r.\r")
        assert tty.last(".") == "› double = (n):\n·   if n:\n·     n * 2\n·   .\n· .\n= function(n)"
        assert tty.last('"no newline" print') == '› "no newline" print\nno newline⏎'
        assert tty.last('(1, 2) at("x") + 1') == '› (1, 2) at("x") + 1\n                 ^\n  expected a number'
        assert tty.last("x = )") == "› x = )\n       ^\n  expected an expression"
        assert tty.last('"a" say, 1 / 0') == '› "a" say, 1 / 0\na\n  "a" say, 1 / 0\n             ^\n  division by zero'
        tty.send("boom = ():\r1 / 0\r")
        tty.enter(".\r")
        assert tty.last("boom()") == "› boom()\n  entry 7:2:5: division by zero"
        assert tty.last('t = (a="x", b=(1, nil, true))') == '› t = (a="x", b=(1, nil, true))\n= (a="x", b=(1, nil, true))'
        assert tty.last('(name="a long enough text", other="another long text here", n=1)') == (
            '› (name="a long enough text", other="another long text here\n  ", n=1)\n'
            '= (\n    name="a long enough text",\n    other="another long text here",\n    n=1\n  )')
        tty.enter("big = ()\r")
        tty.enter("1 to 1000 (i): big push(i).\r")
        assert tty.last("big") == ("› big\n= (\n    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,\n"
                                   "    17, 18, 19, 20, … 980 more\n  )")
        rows = '((name="日本", n=1, ok=true), (name="ascii", n=250, ok=nil))'
        assert tty.last(rows).endswith(
            '\n= name     n  ok\n  ────────────────\n  日本     1  true\n  ascii  250  nil'), tty.screen.text()
        wide = tty.last('((text="' + "w" * 90 + '", n=1), (text="s", n=2))').split("\n")
        assert wide[-1] == '  "s"' + " " * 47 + "  2" or wide[-1].endswith("  2"), wide
        assert wide[-2].endswith("…  1") and max(map(len, wide)) <= 60, wide
        slow = tty.last('shell bash -c "sleep 1.2"')
        assert re.search(r"(\n |>)  ?1\.\d s$", slow), slow
        beside = tty.last('shell bash -c "sleep 1.2", 1')
        assert re.search(r"\n= 1  1\.\d s$", beside), beside
        tty.enter("row = (name=1)\r")
        assert tty.last('(("x" + "y", row), "' + "q" * 80 + '")').count("\n") > 1
        assert "\x1b[32m\"x\"" in tty.log.decode() and "\x1b[1;35m› " in tty.log.decode()
        mark = len(tty.log)
        tty.send('load "f" (G)')
        tty.send(' # note')
        typed = tty.log[mark:].decode()
        for colored in ("\x1b[35mload", '\x1b[32m"f"', "\x1b[33mG", "\x1b[2m# note", "\x1b[1;4m)"):
            assert colored in typed, (colored, typed[-200:])
        # Input that is not finished is never red.
        tty.send('\x15x = "open')
        assert b"\x1b[31m" not in tty.log[mark:]
        tty.send("\x03")
        tty.leave("\x04")
    for environment in ({"NO_COLOR": "1"}, {"TERM": "dumb"}):
        with Terminal(root, **environment) as tty:
            mark = len(tty.log)
            os.write(tty.master, b'("s", 1 / 0)\r')
            tty.until(lambda new: b"division by zero" in new and "› ".encode() in new.partition(b"division")[2], mark)
            os.write(tty.master, b":quit\r")
            tty.settle()
            assert not re.search(rb"\x1b\[[0-9;]*m", tty.log), tty.log
            if "TERM" in environment:
                assert b"\x1b" not in tty.log, tty.log
            assert "\n          ^\n  division by zero" in tty.screen.text(), tty.screen.text()
            assert tty.proc.wait(timeout=8) == 0 and termios.tcgetattr(tty.slave) == tty.saved


def check_session_keys(root):
    history = root / "state" / "grappa" / "history"
    shutil.rmtree(history.parent, ignore_errors=True)
    with Terminal(root) as tty:
        # Ctrl-A, Delete, Ctrl-E, Ctrl-W.
        assert tty.last("19 + 1 junk\x01\x1b[3~2\x05\x17") == "› 29 + 1\n= 30"
        # Alt-B, Ctrl-K, Ctrl-Left, Ctrl-U, Alt-F, arrows and Backspace.
        assert tty.last("11 + 22 + 33\x1bb\x1bb\x0b44") == "› 11 + 44\n= 55"
        assert tty.last("zz\x1b[1;5D\x1b[C\x1b[C\x157\x1bf") == "› 7\n= 7"
        assert tty.last("123\x1b[D\x7f\x1b[C0") == "› 130\n= 130"
        # A pasted block is one entry, kept as it was.
        tty.send("\x1b[200~p = 1\r\nq = 2\rif p:\r  p + q\r.\r\x1b[201~")
        assert tty.screen.text().endswith("› p = 1\n· q = 2\n· if p:\n·   p + q\n· ."), tty.screen.text()
        assert tty.enter("\r").endswith("· .\n= 3\n›")
        tty.enter(" 111\r")
        # Up and Down: the block is one item, the half-typed line is kept.
        tty.send("ha\x1b[A")
        assert tty.screen.text().endswith("› p = 1\n· q = 2\n· if p:\n·   p + q\n· ."), tty.screen.text()
        tty.send("\x1b[B")
        assert tty.screen.text().endswith("\n› ha"), tty.screen.text()
        tty.send("\x03")
        # Completion: the common prefix, then the list; commands too.
        tty.enter("alphaOne = 1, alphaTwo = 2\r")
        tty.send("alp\t")
        assert tty.screen.text().endswith("\n› alpha"), tty.screen.text()
        tty.send("\t")
        assert tty.screen.text().endswith("\n› alpha\n  alphaOne  alphaTwo"), tty.screen.text()
        tty.send("T\t")
        assert tty.screen.text().endswith("\n› alphaTwo"), tty.screen.text()
        tty.send("\x15leng\t")
        assert tty.screen.text().endswith("\n› length"), tty.screen.text()
        tty.send("\x15:na\t")
        assert tty.screen.text().endswith("\n› :names"), tty.screen.text()
        assert "alphaTwo  2" in tty.enter("\r")
        tty.enter('alphaLong = (1111111, 2222222, 3333333, 4444444, 5555555, 6666666, 7777777, 8888888)\r')
        assert re.search(r"\n  alphaLong  \(1111111, .*…\n", tty.enter(":names\r"))
        # A line wider than the screen.
        tty.send('s = "' + "0123456789" * 9)
        assert tty.screen.text().endswith('› s = "' + "0123456789" * 5 + "01\n  " + "23456789" + "0123456789" * 3), tty.screen.text()
        tty.send("\x0c")
        assert tty.screen.text().startswith('› s = "0123'), tty.screen.text()
        fcntl.ioctl(tty.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 0, 0))
        tty.screen.columns = 100
        tty.screen.lines = [(line + [" "] * 40)[:100] for line in tty.screen.lines]
        tty.proc.send_signal(signal.SIGWINCH)
        tty.settle()
        assert tty.screen.text() == '› s = "' + "0123456789" * 9, tty.screen.text()
        tty.send("\x03")
        assert tty.screen.text().endswith("^C\n›"), tty.screen.text()
        tty.leave(":quit\r")
    kept = history.read_text().split("\n")
    assert stat.S_IMODE(history.stat().st_mode) == 0o600
    assert "p = 1\\nq = 2\\nif p:\\n  p + q\\n." in kept and " 111" not in kept, kept
    # Another session sees it; the file keeps the last thousand entries.
    history.write_text("".join(f"{i}\n" for i in range(1500)))
    with Terminal(root) as one, Terminal(root) as two:
        one.enter('"one"\r')
        two.enter('"two"\r')
        one.leave("\x04")
        two.leave("\x04")
    kept = history.read_text().split("\n")
    assert len(kept) == 1001 and kept[-3:] == ['"one"', '"two"', ""], (len(kept), kept[-3:])
    # A folder that cannot be written is no error.
    with Terminal(root, XDG_STATE_HOME="/proc/nowhere") as tty:
        assert tty.last("1") == "› 1\n= 1"
        tty.leave("\x04")


def check_session_interrupt(root):
    build_async_cup(root)

    def children():
        found = []
        for stat_file in Path("/proc").glob("[0-9]*/stat"):
            try:
                text = stat_file.read_text()
            except OSError:
                continue
            fields = text.rsplit(")", 1)[1].split()
            if int(fields[1]) == tty.proc.pid and fields[0] != "Z":
                found.append(text)
        return found

    with Terminal(root) as tty:
        tty.enter("n = 0\r")
        tty.interrupt("while true: n = n + 1.")
        assert tty.last("n > 0") == "› n > 0\n= true"
        tty.interrupt('m = 1, while true: nil., m = 2')
        assert tty.last("m") == "› m\n= 1"
        tty.interrupt("shell sleep 30")
        assert not children(), children()
        tty.interrupt("(while true: nil.) catch 1")
        tty.interrupt("line = read")
        tty.enter('load "async"\r')
        tty.interrupt("await(pause(30000))")
        tty.interrupt("await(async((): while true: nil..))")
        tty.enter('later = async((): await(pause(100)), 4.)\r')
        assert tty.last("await later") == "› await later\n= 4"
        tty.interrupt('await(shell start(Command("sleep", ("30",))))')
        assert not children(), children()
        assert tty.last("n > 0") == "› n > 0\n= true"
        # A task and a process still going do not hold up leaving.
        tty.enter('forever = async((): await(pause(60000)).)\r')
        tty.enter('left = shell start(Command("sleep", ("30",)))\r')
        started = children()
        assert started
        # What `read` leaves to the terminal it can use.
        mark = len(tty.log)
        os.write(tty.master, b"read\r")
        tty.until(lambda new: b"\x1b[?2004l" in new, mark)
        assert "typed" in tty.enter("typed\r")
        tty.leave("\x04")
        for text in started:
            path = Path(f"/proc/{text.split()[0]}/stat")
            deadline = time.monotonic() + 8
            while path.exists() and path.read_text().rsplit(")", 1)[1].split()[0] != "Z":
                assert time.monotonic() < deadline, "a child outlived the session"
                time.sleep(0.02)
    for how in ("sigterm", ":quit\r"):
        with Terminal(root) as tty:
            tty.send("half")
            tty.leave(how if how == "sigterm" else "\x15" + how)


def test_repl(root):
    """The interactive session: one scope across entries, plain reading
    without a terminal, and on a pty its look, line editor, history, Ctrl-C
    and the state of the terminal afterwards."""
    check_session_scope(root)
    check_session_look(root)
    check_session_keys(root)
    check_session_interrupt(root)


SHARED_OTHER_ZIG = """#!/bin/sh
for word in "$@"; do
  case $word in */program.zig) echo 'pub const value: c_int = 1;' > "${word%program.zig}token.zig";; esac
done
exec zig "$@"
"""

# Programs that must answer alike interpreted and shared (other fixtures
# compare the interpreter with standalone programs): the
# source cups each loads, the program, and its arguments.
SHARED_PROGRAMS = {
    "values": ({}, 'Box = Class (v):\n  /v = v.\nBox show = (): "box " + /v string.\n'
                   'n = 0\nbump = (by:=1): n = n + by.\nbump()\nbump(by=4)\n'
                   '(n, Box(3) show, (1, 2, 3) map((x): x * x.), ARGV, "a-b" split("-"))\n', ("-I",), ("one", "two words")),
    "located": ({}, 'a = 1\nf = (x): x nothing(2).\nf(a)\n', (), ()),
    "in-cup": ({"deep.pn": 'export Break\nBreak = (x):\n  raise("broke " + x string).\n'},
               'load "deep" as d\n"before" say\nd Break(4)\n', (), ()),
    "nested": ({"inner.pn": 'export Twice\n"inner runs" say\nTwice = (x): x * 2.\n',
                "outer.pn": 'load "inner" as i\nexport Four, calls\ncalls = 0\n'
                            'Four = (x):\n  calls = calls + 1\n  i Twice(i Twice(x))\n.\n'},
               'load "outer" as o\nload "inner" as i\nload "outer" as again\n'
               '(o Four(5), i Twice(1), again calls, o calls, o ?Twice, o Hidden)\n', ("-I",), ()),
    "bare": ({"tools.pn": 'export Shout\n"tools run" say\nShout = (s): s + "!".\nQuiet = 1\n'},
             'load "tools"\nload "tools"\nload "tools" as t\n(Shout("x"), t Shout("y"), Quiet, t Quiet)\n', ("-I",), ()),
    "cycle": ({"ca.pn": 'load "cb" as b\n', "cb.pn": 'load "ca" as a\n'}, 'load "ca" as a\n', (), ()),
    "caught": ({"bad.pn": '"loading" say\nraise("bad cup")\n'},
               't = (load "bad" as b) catch (e): "caught " + e message.\nt say\nr = (): r().\nx = r() catch (e): e message.\nx\n', ("-I",), ()),
    "evaluated": ({"lib.pn": 'export N\nN = (): 7.\n'},
                  'x = "load \'lib\' as l\\nl N()" eval\nx say\nshell printf("p\\n") say\n'.replace("'", "\\\""), (), ()),
}


def test_shared(root):
    """`build --shared` and `build-cup --shared`: one runtime library, every
    cup a library of its own."""
    def put(folder, files):
        folder.mkdir(parents=True, exist_ok=True)
        for name, source in files.items():
            (folder / name).write_text(source)

    def build(*args, ok=True, env=None, mode="build"):
        result = invoke(mode, "--shared", *args, env=env)
        assert (result.returncode == 0) == ok, (args, result.returncode, result.stderr)
        return result

    def run(*command, env=None, **how):
        return execute(list(command), env=env, text=True, **how)

    def answer(result):
        return result.returncode, result.stdout, result.stderr

    def stamps(folder):
        return {path.name: (path.stat().st_ino, path.stat().st_mtime_ns) for path in folder.iterdir()}

    def says(result, expected, status=0):
        assert result.returncode == status and result.stdout == expected, result

    def fails(program, *pieces):
        result = run(program)
        assert result.returncode == 1 and all(piece in result.stderr for piece in pieces), result

    # The first build of the run makes the runtime library, in lib/ beside bin/.
    put(root / "first", {"one.pn": '"one" say\n'})
    build(root / "first/one.pn", "-o", root / "first/one")
    library = GRAPPA.parent.parent / "lib/libgrappa.so"
    assert library.exists(), library
    made = library.stat().st_mtime_ns
    says(run(root / "first/one"), "one\n")
    assert (root / "first/one").stat().st_size < 1_000_000 and not (root / "first/grappa-cups").exists()

    for name, (cups, program, flags, words) in SHARED_PROGRAMS.items():
        folder = root / "programs" / name
        put(folder, {**cups, "main.pn": program})
        source = folder / "main.pn"
        expected = invoke(*flags, source, "--", *words)
        shared = invoke("build", "--shared", source, "-o", folder / "shared")
        if name == "cycle":
            alone = invoke("build", source, "-o", folder / "alone")
            assert alone.returncode == shared.returncode == 1 and alone.stderr == shared.stderr, (alone, shared)
            assert "cyclic" in shared.stderr and not (folder / "grappa-cups").exists(), shared
            continue
        assert shared.returncode == 0, (name, shared.stderr)
        result = run(folder / "shared", *flags, "--", *words)
        assert answer(result) == answer(expected), (name, expected, result)
        stressed = run(folder / "shared", *flags, "--", *words, env={**os.environ, "GRAPPA_GC_STRESS": "1"})
        assert answer(stressed) == answer(expected), (name, stressed)
        if cups:
            assert sorted(p.suffix for p in (folder / "grappa-cups").iterdir()) == [".cup"] * len(cups), name
    assert library.stat().st_mtime_ns == made

    # Only what changed is compiled again; two programs share a cup.
    app = root / "app"
    put(app, {"shared.pn": 'export V\nV = (): 1.\n', "other.pn": 'export W\nW = (): 2.\n',
              "a.pn": 'load "shared" as s\nload "other" as o\n(s V(), o W()) say\n',
              "b.pn": 'load "shared" as s\ns V() say\n'})
    cups = app / "out/grappa-cups"
    (app / "out").mkdir()
    build(app / "a.pn", "-o", app / "out/a")
    before = stamps(cups)
    build(app / "b.pn", "-o", app / "out/b")
    build(app / "a.pn", "-o", app / "out/a")
    assert stamps(cups) == before, (before, stamps(cups))
    (app / "other.pn").write_text('export W\nW = (): 3.\n')
    build(app / "a.pn", "-o", app / "out/a")
    after = stamps(cups)
    assert after["shared.cup"] == before["shared.cup"] and after["other.cup"] != before["other.cup"], (before, after)
    says(run(app / "out/a"), "(1, 3)\n")
    says(run(app / "out/b"), "1\n")

    # Moved, and reached through a symlink.
    moved = app / "moved"
    (app / "out").rename(moved)
    says(run(moved / "a"), "(1, 3)\n")
    (app / "link").symlink_to(moved / "a")
    says(run(app / "link"), "(1, 3)\n")

    # A cup that is missing, damaged, foreign or of another version stops the
    # program with its location, before the cup's code runs.
    cup = moved / "grappa-cups/shared.cup"
    good = cup.read_bytes()
    size = int.from_bytes(good[-16:-12], "little")
    fields = good[-16 - size:-16].split(b"\0")
    old = good[:-16 - size] + b"\0".join([fields[0][:16] + b"1", *fields[1:]])
    old += len(b"\0".join([fields[0][:16] + b"1", *fields[1:]])).to_bytes(4, "little") + good[-12:]
    for data, word in ((None, "is missing"), (good[:5000], "damaged"), (b"not a library", "damaged"),
                       (good[:200] + bytes([good[200] ^ 1]) + good[201:], "damaged"), (old, "another Grappa version")):
        cup.unlink(missing_ok=True)
        if data is not None:
            cup.write_bytes(data)
        fails(moved / "b", "b.pn:1:", "shared.cup", word)
        # The next build replaces it, unless nothing says that --shared made it.
        if data in (good[:5000], b"not a library"):
            refused = build(app / "b.pn", "-o", moved / "b", ok=False).stderr
            assert "shared.cup was not made by --shared" in refused and cup.read_bytes() == data, refused
            cup.unlink()
        build(app / "b.pn", "-o", moved / "b")
        says(run(moved / "b"), "1\n")

    # Names: another source in the same folder, one that moved, two in a build.
    put(root / "clash", {"shared.pn": 'export V\nV = (): 9.\n', "c.pn": 'load "shared" as s\ns V() say\n'})
    held = stamps(moved / "grappa-cups")
    refused = build(root / "clash/c.pn", "-o", moved / "c", ok=False).stderr
    assert str(app / "shared.pn") in refused and str(root / "clash/shared.pn") in refused, refused
    assert "-o" in refused and "delete" in refused, refused
    assert stamps(moved / "grappa-cups") == held and not (moved / "c").exists()
    put(root / "twice/x", {"same.pn": "A = 1\n"})
    put(root / "twice/y", {"same.pn": "A = 2\n"})
    put(root / "twice", {"main.pn": 'load "x/same" as a\nload "y/same" as b\n'})
    refused = build(root / "twice/main.pn", "-o", root / "twice/main", ok=False).stderr
    assert "x/same.pn" in refused and "y/same.pn" in refused, refused
    assert not (root / "twice/grappa-cups").exists()

    # Two builds at once, into one folder.
    both = root / "both"
    put(both, {"part.pn": 'export P\nP = (): 5.\n', "l.pn": 'load "part" as p\np P() say\n',
               "r.pn": 'load "part" as p\n(p P() + 1) say\n'})
    for result in together([functools.partial(invoke, "build", "--shared", both / f"{n}.pn", "-o", both / n) for n in "lr"]):
        assert result.returncode == 0, result.stderr
    says(run(both / "l"), "5\n")
    says(run(both / "r"), "(6)\n")
    assert [p.name for p in (both / "grappa-cups").iterdir()] == ["part.cup"]
    assert not list(both.glob(".*")), list(both.glob(".*"))

    # `--ext`, and `build-cup --shared` for a Zig cup, in every host.
    ext = root / "ext"
    ext.mkdir()
    answers = {}
    for source in ("ext/counter.zig", "core/cups/async.zig", "examples/extensions/driver.pn", "examples/extensions/jobs.pn"):
        shutil.copy(source, ext / Path(source).name)
    for script, extension, name in (("driver.pn", "counter.zig", "counter"), ("jobs.pn", "async.zig", "async")):
        out = root / f"ext-{name}"
        out.mkdir()
        flags = ("-I",)
        build("--ext", ext / extension, ext / script, "-o", out / "shared")
        expected = invoke("run-native", "--ext", ext / extension, *flags, ext / script)
        assert expected.returncode == 0, expected.stderr
        answers[name] = answer(expected)
        for stress in ("0", "1"):
            got = run(out / "shared", *flags, env={**os.environ, "GRAPPA_GC_STRESS": stress})
            assert answer(got) == answer(expected), (got, expected)
        assert [p.name for p in (out / "grappa-cups").iterdir()] == [f"{name}.cup"]
    hosts = root / "hosts"
    hosts.mkdir()
    for script, name in (("driver.pn", "counter"), ("jobs.pn", "async")):
        shutil.copy(ext / script, hosts / script)
        build(ext / f"{name}.zig", "-o", hosts / f"{name}.cup", mode="build-cup")
        assert (hosts / f"{name}.cup").stat().st_size < 1_000_000
        assert answer(invoke("-I", hosts / script)) == answers[name], name
        assert answer(invoke("run-native", "-I", hosts / script)) == answers[name], name
        (hosts / name).mkdir()
        build(hosts / script, "-o", hosts / name / "shared")
        kinds = ["shared"]
        if name == "async":
            result = invoke("build", hosts / script, "-o", hosts / name / "alone")
            assert result.returncode == 0, result.stderr
            kinds.append("alone")
        for kind in kinds:
            assert answer(run(hosts / name / kind, "-I")) == answers[name], (name, kind)

    # A compiled cup made from source finds the cups it loads, in every host,
    # and takes them along into a program.
    made_cups = root / "made"
    put(made_cups / "src", {"core.pn": 'export Two\nTwo = 2\n',
                            "inner.pn": 'load "core" as c\nexport Twice\nTwice = (x): x * c Two.\n',
                            "outer.pn": 'load "inner" as i\nexport Four\nFour = (x): i Twice(i Twice(x)).\n'})
    put(made_cups / "use", {"main.pn": 'load "outer" as o\no Four(5) say\n'})
    build(made_cups / "src/outer.pn", "-o", made_cups / "use/outer.cup", mode="build-cup")
    main = made_cups / "use/main.pn"
    says(invoke(main), "20\n")
    says(invoke("run-native", main), "20\n")
    (made_cups / "out").mkdir()
    build(main, "-o", made_cups / "out/shared")
    result = invoke("build", main, "-o", made_cups / "out/alone")
    assert result.returncode == 0, result.stderr
    assert sorted(p.name for p in (made_cups / "out/grappa-cups").iterdir()) == ["core.cup", "inner.cup", "outer.cup"]
    says(run(made_cups / "out/alone"), "20\n")
    (made_cups / "use").rename(made_cups / "gone")
    says(run(made_cups / "out/shared"), "20\n")

    # An ordinary compiled cup carries a runtime of its own.
    put(root / "own", {"m.pn": 'export M\nM = 1\n', "main.pn": 'load "m" as m\n'})
    result = invoke("build-cup", root / "own/m.pn", "-o", root / "own/m.cup")
    assert result.returncode == 0, result.stderr
    assert "build-cup --shared" in build(root / "own/main.pn", "-o", root / "own/main", ok=False).stderr

    # A program and a library of different versions.
    other = root / "other-zig"
    other.write_text(SHARED_OTHER_ZIG)
    other.chmod(0o700)
    build(root / "first/one.pn", "-o", root / "first/stale", env={**os.environ, "GRAPPA_ZIG": str(other)})
    result = run(root / "first/stale")
    assert result.returncode == 1 and result.stdout == "" and "rebuild" in result.stderr, result

    # GRAPPA_HOME, here a symlink: its lib/ is used, and the program's run
    # path is the real folder.
    elsewhere = root / "elsewhere"
    (elsewhere / "lib").mkdir(parents=True)
    shutil.copy(library, elsewhere / "lib/libgrappa.so")
    (root / "home-link").symlink_to(elsewhere)
    env = {**os.environ, "GRAPPA_HOME": str(root / "home-link"), "XDG_DATA_HOME": str(root / "no-data")}
    result = build(root / "first/one.pn", "-o", root / "first/elsewhere", env=env)
    assert "building" not in result.stderr, result
    (root / "home-link").unlink()
    says(run(root / "first/elsewhere"), "one\n")
    (elsewhere / "lib/libgrappa.so").rename(elsewhere / "lib/away")
    result = run(root / "first/elsewhere")
    assert result.returncode != 0 and "libgrappa.so" in result.stderr, result
    missing = root / "nowhere"
    result = build(root / "first/one.pn", "-o", root / "first/nowhere", ok=False,
                   env={**os.environ, "GRAPPA_HOME": str(missing)})
    assert result.returncode == 1 and f"grappa: GRAPPA_HOME is not a folder: {missing}\n" == result.stderr, result
    assert not missing.exists() and not (root / "first/nowhere").exists()

    # A grappa outside bin/, with no lib/: the data folder, and no lib/ made.
    plain = root / "plain"
    plain.mkdir()
    shutil.copy(GRAPPA, plain / "grappa")
    result = run(plain / "grappa", "build", "--shared", root / "first/one.pn", "-o", root / "first/plain",
                 env={**os.environ, "XDG_DATA_HOME": str(root / "plain-data")}, timeout=COMPILE_LIMIT)
    assert result.returncode == 0 and "building" in result.stderr, result
    says(run(root / "first/plain"), "one\n")
    assert (root / "plain-data/grappa/libgrappa.so").exists()
    assert not (plain / "lib").exists() and not (root / "lib").exists()

    # A lib/ of grappa that cannot be written: the library goes to the
    # user's data folder, and the program finds it there.
    closed = root / "closed"
    (closed / "bin").mkdir(parents=True)
    (closed / "lib").mkdir()
    shutil.copy(GRAPPA, closed / "bin/grappa")
    (closed / "lib").chmod(0o500)
    data = root / "data"
    env = {**os.environ, "XDG_DATA_HOME": str(data)}
    try:
        result = run(closed / "bin/grappa", "build", "--shared", root / "first/one.pn", "-o", root / "first/closed",
                     env=env, timeout=COMPILE_LIMIT)
        assert result.returncode == 0 and "building" in result.stderr, result
        says(run(root / "first/closed"), "one\n")
        (data / "grappa/libgrappa.so").rename(data / "grappa/away")
        result = run(root / "first/closed")
        assert result.returncode != 0 and "libgrappa.so" in result.stderr, result
    finally:
        (closed / "lib").chmod(0o700)

    # A closed pipe ends the program by signal, and Ctrl-C reaches it and the
    # command it waits for.
    signals = root / "signals"
    put(signals, {"lines.pn": HOSTED_LINES, "waits.pn": '"ready" say\nshell sleep("60")\n'})
    build(signals / "lines.pn", "-o", signals / "lines")
    build(signals / "waits.pn", "-o", signals / "waits")
    with subprocess.Popen([signals / "lines"], stdout=subprocess.PIPE) as proc:
        try:
            wait_for_output(proc, proc.stdout.fileno(), b"line\n")
            proc.stdout.close()
            assert proc.wait(timeout=20) == -signal.SIGPIPE, proc.returncode
        finally:
            if proc.poll() is None:
                proc.kill()
    with subprocess.Popen([signals / "waits"], stdout=subprocess.PIPE, process_group=0) as proc:
        try:
            wait_for_output(proc, proc.stdout.fileno(), b"ready\n")
            children = Path(f"/proc/{proc.pid}/task/{proc.pid}/children")
            deadline = time.monotonic() + 8
            while not children.read_text().split():
                assert time.monotonic() < deadline, "the command did not start"
                time.sleep(0.02)
            child = int(children.read_text().split()[0])
            os.killpg(proc.pid, signal.SIGINT)
            assert proc.wait(timeout=8) == -signal.SIGINT, proc.returncode
            deadline = time.monotonic() + 8
            while Path(f"/proc/{child}/cmdline").exists() and Path(f"/proc/{child}/cmdline").read_bytes():
                assert time.monotonic() < deadline, "the command outlived the program"
                time.sleep(0.02)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)


def test_home_cups(root):
    """`load` of a plain name that no file upward of the program answers: the
    cups of Grappa's home folder, from source or compiled."""
    home, app = root / "home", root / "app"

    def put(folder, files):
        folder.mkdir(parents=True, exist_ok=True)
        for name, source in files.items():
            (folder / name).write_text(source)

    put(home / "cups", {
        "words.pn": 'export Mean, count\nMean = (x): x * 2.\ncount = 7\nHidden = 5\n',
        "dep.pn": 'export Two\nTwo = 2\n',
        "tick.pn": '"tick loaded" say\nexport Bump\ncount = 0\nBump = ():\n  count = count + 1\n  count\n.\n',
        "relay.pn": 'load "tick" as t\nexport Next\nNext = (): t Bump().\n',
        "mid.pn": 'load "tick" as t\nexport Far\nFar = (): t Bump().\n',
        "top.pn": 'load "mid" as m\nexport Deep\nDeep = (): m Far().\n',
        "user.pn": 'load "dep" as d\nexport Four\nFour = (): d Two * 2.\n',
        "inside.pn": 'load "counter" as c\nexport Next\nNext = (): x = c Counter(5)\n  x inc\n.\n'})
    for folder, name in (("ext", "counter"), ("core/cups", "tally")):
        (home / folder).mkdir(parents=True)
        shutil.copy("ext/counter.zig", home / folder / f"{name}.zig")
    (home / "lib").mkdir()
    runtime = GRAPPA.parent.parent / "lib/libgrappa.so"
    if runtime.exists():
        shutil.copy(runtime, home / "lib/libgrappa.so")
    put(app, {
        "bare.pn": 'why = (e): e /message.\nx = load "words"\n(Mean(4), Hidden catch why, x count) say\n',
        "as.pn": 'why = (e): e /message.\nload "words" as w\n(w Mean(4), w count, w Hidden catch why) say\nload "words"\n(Mean(1), Hidden catch why) say\n',
        "named.pn": 'load "words.cup" as w\nload "words.pn" as s\n(w Mean(1), s Mean(2)) say\n',
        "use-user.pn": 'load "user" as u\nu Four() say\n',
        "use-counter.pn": 'load "inside" as i\nload "counter" as c\nx = c Counter(1)\n(x inc, i Next()) say\n',
        "use-tally.pn": 'load "tally" as t\nx = t Counter(3)\nx inc say\n',
        "once.pn": ('load "relay" as r\nload "top" as o\nload "tick" as t\n'
                    '(r Next(), o Deep(), t Bump(), r Next()) say\n'),
        "both.pn": ('why = (e): e /message.\nload "words"\nload "inside" as i\nload "counter"\n'
                    'x = Counter(1)\n(Mean(4), Hidden catch why, x inc, i Next()) say\n')})

    def environment(at=home, base=None):
        return {**(os.environ if base is None else base), "GRAPPA_HOME": str(at)}

    def run(*args, at=home, every=False):
        env = environment(at, {**interpreted_environment(), "LD_DEBUG": "files"})
        result = invoke(*args, env=env)
        # The cups of lib/ that the dynamic loader opened, and what Grappa wrote.
        opened = {path for path in re.findall(r"file=(\S+\.cup) ", result.stderr) if every or Path(path).parent.name == "lib"}
        said = "".join(line + "\n" for line in result.stderr.splitlines() if not re.match(r"\s*\d+:", line) and line.strip())
        return result.returncode, result.stdout, said, opened

    def says(args, expected, cups=(), at=home, warned=""):
        status, out, said, opened = run(*args, at=at)
        assert (status, out, said) == (0, expected, warned), (args, status, out, said)
        assert opened == {str(at / "lib" / f"{name}.cup") for name in cups}, (args, opened)

    def compile_(*args, at=home):
        result = invoke(*args, env=environment(at))
        assert result.returncode == 0, (args, result.stderr)
        return result

    def lib(source, name, at=home):
        return functools.partial(compile_, "build-cup", "--shared", at / source, "-o", at / "lib" / f"{name}.cup", at=at)

    def once(expected_cups, at=home):
        status, out, said, opened = run(app / "once.pn", at=at, every=True)
        assert (status, out, said) == (0, once_out, ""), (status, out, said)
        assert opened == {str(at / "lib" / name) for name in expected_cups}, opened

    # A home cup loads its sibling as the home's: it exists once.
    once_out = "tick loaded\n(1, 2, 3, 4)\n"
    once([])

    # From source: a bare load is that of a cup too, also after `as`.
    missed = "Lobby does not understand Hidden"
    bare, aliased = f"(8, {missed}, 7)\n", f"(8, 7, words does not understand Hidden)\n(2, {missed})\n"
    says((app / "bare.pn",), bare)
    says((app / "as.pn",), aliased)
    says((app / "use-user.pn",), "4\n")
    status, _, said, _ = run(app / "use-tally.pn")
    missing = f"cup 'tally' is not compiled: {home / 'core/cups/tally.zig'}; run make in {home}"
    assert status == 1 and missing in said, said

    together([lib("cups/words.pn", "words"), lib("cups/user.pn", "user"),
              lib("ext/counter.zig", "counter"), lib("core/cups/tally.zig", "tally")])
    # Compiled, and current: the same answers.
    says((app / "bare.pn",), bare, ["words"])
    says((app / "as.pn",), aliased, ["words"])
    says((app / "named.pn",), "(2, 4)\n", ["words"])
    says((app / "use-user.pn",), "4\n", ["user"])
    says((app / "use-tally.pn",), "4\n", ["tally"])
    says((app / "use-counter.pn",), "(2, 6)\n", ["counter"])

    # `relay` is built before its sibling has a compiled cup, which leaves a
    # source unit in lib/grappa-cups; building it again passes that by. `top`
    # loads the compiled cup from a unit of its own in grappa-cups.
    lib("cups/relay.pn", "relay")()
    assert (home / "lib/grappa-cups/tick.cup").exists()
    lib("cups/tick.pn", "tick")()
    together([lib("cups/relay.pn", "relay"), lib("cups/top.pn", "top")])
    compiled_once = ["tick.cup", "relay.cup", "top.cup", "grappa-cups/mid.cup"]
    once(compiled_once)

    # An edit of the sibling alone makes the cups that load it old.
    tick = home / "cups/tick.pn"
    ticking = tick.read_text()
    tick.write_text(ticking + "# edited\n")
    once([])
    tick.write_text(ticking)

    # An edited source wins over the compiled cup, as does an edit of a cup
    # that the cup loads.
    words = home / "cups/words.pn"
    original = words.read_text()
    words.write_text(original.replace("x * 2", "x * 3"))
    says((app / "bare.pn",), f"(12, {missed}, 7)\n")
    words.write_text(original + "# no code\n")
    says((app / "bare.pn",), bare)
    lib("cups/words.pn", "words")()
    says((app / "bare.pn",), bare, ["words"])
    (home / "cups/dep.pn").write_text('export Two\nTwo = 5\n')
    says((app / "use-user.pn",), "10\n")
    (home / "cups/dep.pn").write_text('export Two\nTwo = 2\n')

    # A Zig cup cannot be interpreted: an older one is used, and said so once.
    for folder, name, program, out in (("ext", "counter", "use-counter.pn", "(2, 6)\n"), ("core/cups", "tally", "use-tally.pn", "4\n")):
        zig = home / folder / f"{name}.zig"
        made_from = zig.read_text()
        zig.write_text(made_from + "// newer\n")
        warning = f"grappa: warning: {home / 'lib' / (name + '.cup')} is older than {zig}; run make in {home}\n"
        says((app / program,), out, [name], warned=warning)
        # `check` reads sources, not lib/.
        says(("check", app / program), "")
        zig.write_text(made_from)
    (home / "lib/counter.cup").rename(home / "lib/away")
    missing = f"cup 'counter' is not compiled: {home / 'ext/counter.zig'}; run make in {home}"
    status, _, said, _ = run(app / "use-counter.pn")
    assert status == 1 and missing in said, said
    result = invoke("build", "--shared", app / "use-counter.pn", "-o", app / "none", env=environment())
    assert result.returncode == 1 and missing in result.stderr and not (app / "none").exists(), result.stderr
    (home / "lib/away").rename(home / "lib/counter.cup")

    # A home copied as a whole stays current.
    copy = root / "copy"
    shutil.copytree(home, copy)
    says((app / "bare.pn",), bare, ["words"], at=copy)
    says((app / "use-user.pn",), "4\n", ["user"], at=copy)
    says((app / "use-counter.pn",), "(2, 6)\n", ["counter"], at=copy)
    once(compiled_once, at=copy)
    # Built in the copy, over a sibling built in the original: the inputs are
    # the copy's.
    lib("cups/relay.pn", "relay", at=copy)()
    (copy / "cups/tick.pn").write_text(ticking + "# edited\n")
    status, out, said, opened = run(app / "once.pn", at=copy)
    assert (status, out, said, opened) == (0, once_out, "", set()), (status, out, said, opened)

    # A file found upward of the program wins over the home.
    put(root / "project", {"words.pn": 'Mean = (x): x.\nHidden = 1\n', "main.pn": 'load "words"\n(Mean(4), Hidden) say\n'})
    says((root / "project/main.pn",), "(4, 1)\n")

    # A project's compiled cup is merged by every bare load too, after `as`
    # or another bare one, in this file or another. A project's own source
    # keeps the kind of its first load.
    own = root / "own"
    put(own, {"kept.pn": 'export K\nK = (): 1.\n', "plain.pn": 'export P\nP = (): 2.\n',
              "over.pn": 'export K, P\nK = (): 5.\nP = (): 6.\n',
              "lib-as.pn": 'load "kept" as k\nload "plain" as p\n',
              "same.pn": 'why = (e): e /message.\nload "kept" as k\nload "plain" as p\nload "kept"\nload "plain"\n(K(), P() catch why) say\n',
              "across.pn": 'why = (e): e /message.\nload "lib-as"\nload "kept"\nload "plain"\n(K(), P() catch why) say\n',
              "again.pn": 'load "kept"\nload "plain"\nload "over"\nload "kept"\nload "plain"\n(K(), P()) say\n'})
    compile_("build-cup", own / "kept.pn", "-o", own / "kept.cup")
    (own / "kept.pn").unlink()
    unmerged = "(1, Lobby does not understand P)\n"
    merged = {"same.pn": unmerged, "across.pn": unmerged, "again.pn": "(1, 6)\n"}
    for name, expected in merged.items():
        says((own / name,), expected)
        assert compile_("run-native", own / name).stdout == expected, name
    together([functools.partial(compile_, "build", own / name, "-o", own / Path(name).stem) for name in merged])
    for name, expected in merged.items():
        result = execute([own / Path(name).stem], text=True)
        assert (result.returncode, result.stdout, result.stderr) == (0, expected, ""), (name, result)
    assert compile_("run-native", app / "as.pn").stdout == aliased

    # Every other mode. A standalone program holds what it loads from the home.
    both = f"(8, {missed}, 2, 6)\n"
    says((app / "both.pn",), both, ["words", "counter"])
    says(("check", app / "both.pn"), "")
    emitted = run("emit", app / "both.pn")[1]
    # Loaded twice by name, linked once.
    assert emitted.count('@import("ext_0.zig")') == 1 and "ext_1.zig" not in emitted, emitted[:2000]
    assert "loadStaticCup" in emitted and str(home / "lib") not in emitted
    emitted = run("emit", "--ext", f"counter={home / 'core/cups/tally.zig'}", app / "use-counter.pn")[1]
    assert "ext_0.zig" in emitted and "ext_1.zig" not in emitted, emitted[:2000]
    out = root / "out"
    out.mkdir()
    (out / "once").mkdir()
    together([functools.partial(compile_, "build", app / "both.pn", "-o", out / "alone"),
              functools.partial(compile_, "build", "--shared", app / "both.pn", "-o", out / "shared"),
              functools.partial(compile_, "build", app / "once.pn", "-o", out / "once/alone"),
              functools.partial(compile_, "build", "--shared", app / "once.pn", "-o", out / "once/shared")])
    for program in ("alone", "shared"):
        result = execute([out / "once" / program], text=True)
        assert (result.returncode, result.stdout, result.stderr) == (0, once_out, ""), (program, result)
    assert sorted(path.name for path in (out / "once/grappa-cups").iterdir()) == ["mid.cup", "relay.cup", "tick.cup", "top.cup"]
    assert compile_("run-native", app / "once.pn").stdout == once_out
    result = execute([out / "shared"], text=True)
    assert (result.returncode, result.stdout, result.stderr) == (0, both, ""), result
    result = compile_("run-native", app / "both.pn")
    assert result.stdout == both, result
    home.rename(root / "away")
    result = execute([out / "alone"], text=True)
    assert (result.returncode, result.stdout, result.stderr) == (0, both, ""), result

    # `GRAPPA_HOME` that is not a folder.
    refusal = f"grappa: GRAPPA_HOME is not a folder: {home}\n"
    for args in ((app / "bare.pn",), ("-e", "1"), ("check", app / "bare.pn"), ("emit", app / "bare.pn"), ("repl",)):
        result = invoke(*args, env=environment())
        assert (result.returncode, result.stdout, result.stderr) == (1, "", refusal), (args, result)
    for flag in ("--help", "--version"):
        assert invoke(flag, env=environment()).returncode == 0


def test_installed_cups(root):
    """`load` of a plain name: beside the program, then the `cups/` of the
    folders above it and of the start folder, Grappa's home, and the user's
    cups. A `cups/` with a `cups.lock` beside it holds installed cups."""
    home, data, project, app = root / "home", root / "xdg/grappa", root / "project", root / "app"
    cups, users = project / "cups", data / "cups"

    def put(folder, files):
        for name, source in files.items():
            (folder / name).parent.mkdir(parents=True, exist_ok=True)
            (folder / name).write_text(source)

    def cup(value):
        return f'export Who\nWho = (): "{value}".\nHidden = "seen"\n'

    put(home, {"cups/who.pn": cup("home"), "cups/both.pn": cup("home")})
    put(users, {"who.pn": cup("user"), "both.pn": cup("user"), "mine.pn": cup("mine")})
    put(project, {
        "cups.lock": "",
        "cups/who.pn": cup("project"),
        "cups/near.pn": cup("outer"),
        "cups/tick.pn": '"tick loaded" say\nexport Bump\ncount = 0\nBump = ():\n  count = count + 1\n  count\n.\n',
        "cups/relay.pn": 'load "tick" as t\nexport Next\nNext = (): t Bump().\n',
        "cups/inside.pn": 'load "counter" as c\nexport Five\nFive = (): x = c Counter(4)\n  x inc\n.\n',
        "main.pn": 'why = (e): e /message.\nload "who"\n(Who(), Hidden catch why) say\n',
        "sub/show.pn": 'why = (e): e /message.\nload "who"\n(Who(), Hidden catch why) say\n',
        "sub/named.pn": 'load "who.cup" as c\nload "who.pn" as s\n(c Who(), s Who()) say\n',
        "sub/slash.pn": 'why = (e): e /message.\nload "cups/who"\n(Who(), Hidden catch why) say\n',
        "sub/once.pn": 'load "relay" as r\nload "tick" as t\n(r Next(), t Bump()) say\n',
        "sub/use.pn": ('load "who"\nload "counter" as c\nload "inside" as i\n'
                       'x = c Counter(1)\n(Who(), x inc, i Five()) say\n'),
        "inner/cups.lock": "",
        "inner/main.pn": 'load "near"\nWho() say\n'})
    for folder in (cups, project / "inner/cups", users):
        folder.mkdir(parents=True, exist_ok=True)
    shutil.copy("ext/counter.zig", cups / "counter.zig")
    shutil.copy("ext/counter.zig", project / "inner/cups/near.zig")
    shutil.copy("ext/counter.zig", users / "tally.zig")
    put(app, {"show.pn": 'why = (e): e /message.\nload "who"\n(Who(), Hidden catch why) say\n', "show-both.pn": 'load "both"\nWho() say\n',
              "show-mine.pn": 'load "mine"\nWho() say\n', "show-tally.pn": 'load "tally" as t\nx = t Counter(3)\nx inc say\n'})
    # Without cups.lock: a project's own files, and no Zig sources.
    loose = root / "loose"
    put(loose, {"cups/who.pn": cup("loose"), "cups/both.zig": "not a cup\n",
                "sub/show.pn": 'why = (e): e /message.\nload "who"\n(Who(), Hidden catch why) say\n', "sub/show-both.pn": 'load "both"\nWho() say\n'})
    (home / "lib").mkdir()
    runtime = GRAPPA.parent.parent / "lib/libgrappa.so"
    if runtime.exists():
        shutil.copy(runtime, home / "lib/libgrappa.so")

    def environment(base=None):
        return {**(os.environ if base is None else base), "GRAPPA_HOME": str(home), "XDG_DATA_HOME": str(data.parent)}

    def run(*args, cwd=None):
        result = invoke(*args, env=environment({**interpreted_environment(), "LD_DEBUG": "files"}), cwd=cwd)
        opened = set(re.findall(r"file=(\S+\.cup) ", result.stderr))
        said = "".join(line + "\n" for line in result.stderr.splitlines() if not re.match(r"\s*\d+:", line) and line.strip())
        return result.returncode, result.stdout, said, opened

    def says(args, expected, opens=(), warned="", cwd=None):
        status, out, said, opened = run(*args, cwd=cwd)
        assert (status, out, said) == (0, expected, warned), (args, status, out, said)
        assert opened == {str(path) for path in opens}, (args, opened)

    def fails(args, message):
        status, _, said, _ = run(*args)
        assert status == 1 and message in said, (args, status, said)

    def compile_(*args, cwd=None):
        result = invoke(*args, env=environment(), cwd=cwd)
        assert result.returncode == 0, (args, result.stderr)
        return result

    def cup_of(source):
        return functools.partial(compile_, "build-cup", "--shared", source, "-o", source.with_suffix(".cup"))

    def not_compiled(name, path, advice="run grappa install"):
        return f"cup '{name}' is not compiled: {path}; {advice}"

    # The order of the places, from source. An installed `.pn` runs as a cup:
    # a bare load merges what it exports.
    missed = "Lobby does not understand Hidden"
    of_project = f'(project, {missed})\n'
    says((project / "main.pn",), of_project)
    says((project / "sub/show.pn",), of_project)
    says((app / "show.pn",), f'(home, {missed})\n')
    says((app / "show.pn",), of_project, cwd=project)
    says((app / "show-both.pn",), "home\n")
    says((app / "show-mine.pn",), "mine\n")
    says((loose / "sub/show.pn",), '(loose, seen)\n')
    says((loose / "sub/show-both.pn",), "home\n")
    says((project / "sub/slash.pn",), '(project, seen)\n')
    says((project / "sub/once.pn",), "tick loaded\n(1, 2)\n")
    # The nearest folder that has the name in any form decides.
    fails((project / "inner/main.pn",), not_compiled("near", project / "inner/cups/near.zig"))
    fails((project / "sub/use.pn",), not_compiled("counter", cups / "counter.zig"))
    fails((app / "show-tally.pn",), not_compiled("tally", users / "tally.zig", "run grappa install --user"))
    # A file beside the program wins over every folder of cups.
    put(project / "own", {"who.pn": 'Who = (): "own".\nHidden = 1\n', "main.pn": 'why = (e): e /message.\nload "who"\n(Who(), Hidden catch why) say\n'})
    says((project / "own/main.pn",), "(own, 1)\n")

    together([cup_of(cups / "who.pn"), cup_of(cups / "tick.pn"), cup_of(cups / "counter.zig"),
              cup_of(users / "tally.zig")])
    compiled = lambda *names: [cups / f"{name}.cup" for name in names]
    says((project / "main.pn",), of_project, compiled("who"))
    says((project / "sub/show.pn",), of_project, compiled("who"))
    says((project / "sub/named.pn",), "(project, project)\n", compiled("who"))
    says((project / "sub/once.pn",), "tick loaded\n(1, 2)\n", compiled("tick"))
    says((app / "show-tally.pn",), "4\n", [users / "tally.cup"])
    used = "(project, 2, 5)\n"
    says((project / "sub/use.pn",), used, compiled("who", "counter"))

    # An edited `.pn` wins over its library; an older Zig library is used, and
    # said so. `check` reads sources. Without a source the library is the cup.
    who = cups / "who.pn"
    who.write_text(cup("edited"))
    says((project / "sub/show.pn",), f'(edited, {missed})\n')
    who.write_text(cup("project"))
    for path, program, out, opens, advice in (
            (cups / "counter.zig", project / "sub/use.pn", used, compiled("who", "counter"), "run grappa install"),
            (users / "tally.zig", app / "show-tally.pn", "4\n", [users / "tally.cup"], "run grappa install --user")):
        made_from = path.read_text()
        path.write_text(made_from + "// newer\n")
        says((program,), out, opens, warned=f"grappa: warning: {path.with_suffix('.cup')} is older than {path}; {advice}\n")
        says(("check", program), "")
        path.write_text(made_from)
    who.rename(cups / "away")
    says((project / "sub/show.pn",), of_project, compiled("who"))
    (cups / "away").rename(who)

    # A moved project stays current, and a cup built there over a sibling
    # compiled before the move records the files where they are now.
    moved = root / "moved"
    project.rename(moved)
    project, cups = moved, moved / "cups"
    says((project / "sub/show.pn",), of_project, compiled("who"))
    says((project / "sub/use.pn",), used, compiled("who", "counter"))
    cup_of(cups / "relay.pn")()
    says((project / "sub/once.pn",), "tick loaded\n(1, 2)\n", compiled("tick", "relay"))
    tick = cups / "tick.pn"
    ticking = tick.read_text()
    tick.write_text(ticking + "# edited\n")
    says((project / "sub/once.pn",), "tick loaded\n(1, 2)\n")
    tick.write_text(ticking)

    # Every other mode. A standalone program holds what it loads.
    out = root / "out"
    for name in ("alone", "shared"):
        (out / name).mkdir(parents=True)
    says(("check", project / "sub/use.pn"), "")
    emitted = run("emit", project / "sub/use.pn")[1]
    assert emitted.count('@import("ext_0.zig")') == 1 and "ext_1.zig" not in emitted, emitted[:2000]
    assert "loadStaticCup" in emitted and "loadCompiledCup(ctx" not in emitted
    built = together([functools.partial(compile_, "build", project / "sub/use.pn", "-o", out / "alone/use"),
                      functools.partial(compile_, "build", "--shared", project / "sub/use.pn", "-o", out / "shared/use"),
                      functools.partial(compile_, "build", app / "show-mine.pn", "-o", out / "alone/mine"),
                      functools.partial(compile_, "run-native", project / "sub/use.pn"),
                      functools.partial(compile_, "run-native", project / "sub/once.pn"),
                      functools.partial(compile_, "run-native", app / "show-both.pn")])
    assert [result.stdout for result in built[3:]] == [used, "tick loaded\n(1, 2)\n", "home\n"], built
    project.rename(root / "gone")
    data.rename(root / "gone-data")
    for program, expected in (("alone/use", used), ("shared/use", used), ("alone/mine", "mine\n")):
        result = execute([out / program], text=True)
        assert (result.returncode, result.stdout, result.stderr) == (0, expected, ""), (program, result)


def test_build_cups(root):
    """`build-cup --shared` with no source: every cup of the home into its
    `lib/`, each after the cups it loads, and only what changed."""
    home, lib = root / "home", root / "home/lib"
    for folder in ("cups", "ext", "lib"):
        (home / folder).mkdir(parents=True)
    # `alpha` loads the two others: the order of the names is the wrong one.
    (home / "cups/alpha.pn").write_text(
        'load "omega" as o\nload "zeta" as z\nexport Sum\nSum = (): x = z Counter(1)\n  o Two + x inc\n.\n')
    (home / "cups/omega.pn").write_text('export Two\nTwo = 2\n')
    shutil.copy("ext/counter.zig", home / "ext/zeta.zig")
    program = root / "main.pn"
    program.write_text('load "alpha" as a\na Sum() say\n')
    env = {**os.environ, "GRAPPA_HOME": str(home)}

    def build(status=0):
        result = invoke("build-cup", "--shared", env=env)
        assert (result.returncode, result.stdout) == (status, ""), result
        return result.stderr.splitlines()

    def compiled(*sources):
        return sorted(f"grappa: compiled {source} -> lib/{Path(source).stem}.cup" for source in sources)

    def stamps():
        return {path.name: (path.stat().st_ino, path.stat().st_mtime_ns) for path in lib.glob("*.cup")}

    def says(expected):
        result = invoke(program, env={**env, "LD_DEBUG": "files"})
        opened = set(re.findall(r"file=(\S+\.cup) ", result.stderr))
        assert (result.returncode, result.stdout) == (0, expected), result
        assert opened == {str(lib / f"{name}.cup") for name in ("alpha", "omega", "zeta")}, opened

    said = build()
    # `zeta` and `omega` are independent and may end in either order.
    assert sorted(said) == compiled("cups/alpha.pn", "cups/omega.pn", "ext/zeta.zig"), said
    assert said[-1] == compiled("cups/alpha.pn")[0], said
    assert not (lib / "grappa-cups").exists()
    says("4\n")
    first = stamps()
    assert build() == [] and stamps() == first

    (home / "cups/omega.pn").write_text('export Two\nTwo = 5\n')
    said = build()
    assert sorted(said) == compiled("cups/alpha.pn", "cups/omega.pn"), said
    assert stamps()["zeta.cup"] == first["zeta.cup"]
    says("7\n")

    # A failure: its cup stays, what loads it is skipped, the rest is built.
    (home / "cups/omega.pn").write_text('export Two\nTwo = (\n')
    with open(home / "ext/zeta.zig", "a") as source:
        source.write("// edited\n")
    before = stamps()
    said = build(status=1)
    assert compiled("ext/zeta.zig")[0] in said, said
    assert "grappa: could not compile cups/omega.pn" in said, said
    assert "grappa: skipped cups/alpha.pn: it loads omega, which failed" in said, said
    assert any(str(home / "cups/omega.pn") + ":" in line for line in said), said
    assert {name for name, stamp in stamps().items() if stamp != before[name]} == {"zeta.cup"}
    (home / "cups/omega.pn").write_text('export Two\nTwo = 5\n')
    assert build() == compiled("cups/alpha.pn")

    # Cups that load each other.
    (home / "cups/ping.pn").write_text('load "pong" as p\nexport A\nA = 1\n')
    (home / "cups/pong.pn").write_text('load "ping" as p\nexport B\nB = 1\n')
    said = build(status=1)
    assert any("cyclic" in line for line in said) and not (lib / "ping.cup").exists(), said
    (home / "cups/ping.pn").unlink()
    (home / "cups/pong.pn").unlink()

    # One name in two folders: nothing is compiled.
    shutil.copy("ext/counter.zig", home / "ext/omega.zig")
    (home / "cups/alpha.pn").write_text('export Sum\nSum = (): 0.\n')
    before = stamps()
    said = build(status=1)
    assert len(said) == 1 and str(home / "cups/omega.pn") in said[0] and str(home / "ext/omega.zig") in said[0], said
    assert stamps() == before
    (home / "ext/omega.zig").unlink()

    # A compiled cup whose source is gone is reported and left.
    (home / "cups/alpha.pn").unlink()
    assert build() == ["grappa: lib/alpha.cup has no source; left in place"]
    assert (lib / "alpha.cup").exists()

    for args in (("-o", root / "x.cup"), ("--ext", home / "ext/zeta.zig")):
        result = invoke("build-cup", "--shared", *args, env=env)
        assert result.returncode == 2 and "takes no -o or --ext" in result.stderr, result
    lib.rename(home / "away")
    assert build(status=1) == [f"grappa: {lib} is not a writable folder"]
    assert not lib.exists()


def renamable(name):
    """A program that runs under any name. The Rust coreutils refuse to, and
    systems that use them keep GNU's beside them, as `gnucat`."""
    return shutil.which(f"gnu{name}") or shutil.which(name)


def test_external_commands(root):
    """`grappa NAME` runs `bin/grappa-NAME` of the home (core/main.zig) when
    the current folder has no file NAME."""
    home, here = root / "home", root / "here"
    (home / "bin").mkdir(parents=True)
    here.mkdir()

    def tool(name, script=None, link=None, mode=0o755):
        path = home / "bin" / f"grappa-{name}"
        if link is not None:
            path.symlink_to(renamable(link))
        else:
            path.write_text(f"#!/bin/sh\n{script}\n")
            path.chmod(mode)
        return path

    # Links to programs, which see the arguments as `execve` gave them.
    cat = tool("cat0", link="cat")
    tool("env0", link="env")
    tool("ls0", link="ls")
    tool("fail", "echo out; exit 7")
    tool("killed", "kill -TERM $$")
    tool("pid", "echo $$")
    tool("site", "echo tool")
    tool("run", "echo tool")
    tool("foo", "echo tool")
    base = {**os.environ, "GRAPPA_HOME": str(home)}

    def grappa(*args, env=base, **how):
        return run_command([GRAPPA, *args], env=env, cwd=here, **how)

    def answer(result):
        return result.returncode, result.stdout, result.stderr

    words = ["--help", "-I", "--", "", "-e", os.fsdecode(b"\xff\xfe"), "--version"]
    result = grappa("cat0", "/proc/self/cmdline")
    assert answer(result) == (0, os.fsencode(cat) + b"\0/proc/self/cmdline\0", b""), result
    tool("args", link="printf")
    result = grappa("args", "%s\\0", *words)
    assert answer(result) == (0, b"".join(os.fsencode(word) + b"\0" for word in words), b""), result
    result = grappa("cat0", input=b"in\0put\n")
    assert answer(result) == (0, b"in\0put\n", b""), result
    assert answer(grappa("fail")) == (7, b"out\n", b"")
    assert grappa("killed").returncode == -signal.SIGTERM
    with subprocess.Popen([GRAPPA, "pid"], env=base, cwd=here, stdout=subprocess.PIPE) as process:
        out = process.communicate(timeout=INTERPRETED_LIMIT)[0]
    assert process.returncode == 0 and int(out) == process.pid, (out, process.pid)

    # Nothing ignored or caught, and no descriptor of grappa's.
    result = grappa("cat0", "/proc/self/status")
    masks = {line.split()[0]: int(line.split()[1], 16) for line in result.stdout.decode().splitlines()
             if line.startswith(("SigIgn:", "SigCgt:"))}
    for number in (signal.SIGPIPE, signal.SIGIO):
        assert not any(mask >> (number - 1) & 1 for mask in masks.values()), masks
    # A handler does not outlast `execve`, but an ignored signal would.
    def ignore():
        for number in (signal.SIGPIPE, signal.SIGIO):
            signal.signal(number, signal.SIG_IGN)

    with subprocess.Popen([GRAPPA, "cat0", "/proc/self/status"], env=base, cwd=here, stdout=subprocess.PIPE,
                          preexec_fn=ignore) as process:
        out = process.communicate(timeout=INTERPRETED_LIMIT)[0].decode()
    ignored = int(re.search(r"^SigIgn:\s*(\w+)", out, re.M)[1], 16)
    assert not ignored & (1 << (signal.SIGPIPE - 1) | 1 << (signal.SIGIO - 1)), out
    direct = run_command([renamable("ls"), "/proc/self/fd"], env=base, cwd=here)
    result = grappa("ls0", "/proc/self/fd")
    assert answer(result) == answer(direct), (result, direct)

    def variables(result):
        assert result.returncode == 0, result
        return sorted(result.stdout.split(b"\0")[:-1])

    env = {"GRAPPA_HOME": str(home), "PATH": "/usr/bin", "EMPTY": "", "ZIG_PROGRESS": "3"}
    assert variables(grappa("env0", "-0", env=env)) == sorted(f"{k}={v}".encode() for k, v in env.items())
    # A home found from the executable stays out of the environment.
    other = root / "other/bin"
    other.mkdir(parents=True)
    shutil.copy(GRAPPA, other / "grappa")
    (other / "grappa-env0").symlink_to(renamable("env"))
    result = run_command([other / "grappa", "env0", "-0"], env={"PATH": "/usr/bin"}, cwd=here)
    assert variables(result) == [b"PATH=/usr/bin"], result

    # What comes before a command.
    (here / "site").mkdir()
    assert answer(grappa("site")) == (0, b"tool\n", b"")
    (here / "foo").write_text('"script" say\n')
    assert answer(grappa("foo")) == (0, b"script\n", b"")
    assert answer(grappa("run", "foo")) == (0, b"script\n", b"")
    result = grappa("run")
    assert result.returncode == 2 and result.stdout == b"" and b"missing source file" in result.stderr, result
    for args in (("foo.pn",), ("./none",), ("run", "none"), ("-I", "none")):
        result = grappa(*args)
        name = args[-1]
        assert answer(result) == (1, b"", f"grappa: {name}: FileNotFound\n".encode()), result

    result = grappa("none", "--help")
    missing = f"grappa: 'none' is neither a script nor a command (there is no {home}/bin/grappa-none)\n"
    assert answer(result) == (1, b"", missing.encode()), result
    plain = tool("plain", "echo tool", mode=0o644)
    assert answer(grappa("plain")) == (126, b"", f"grappa: {plain}: Permission denied\n".encode())


def tree_of(folder):
    """Every name under `folder`, with what a file holds or where a link goes."""
    found = {}
    for path in sorted(folder.rglob("*")):
        name = str(path.relative_to(folder))
        if path.is_symlink():
            found[name] = ("link", os.readlink(path))
        else:
            found[name] = path.read_bytes() if path.is_file() else None
    return found


def put_files(folder, files):
    for name, text in files.items():
        (folder / name).parent.mkdir(parents=True, exist_ok=True)
        (folder / name).write_text(text)


class Installer:
    """`grappa` with a home, a data folder and no user settings of its own."""

    def __init__(self, root):
        self.home, self.data = root / "home", root / "xdg/grappa"
        (self.home / "lib").mkdir(parents=True)
        self.environment = {**os.environ, "GRAPPA_HOME": str(self.home), "XDG_DATA_HOME": str(self.data.parent),
                            "TMPDIR": str(run_directory() / "tmp")}
        self.environment.pop("GRAPPA_CUPS", None)

    def __call__(self, cwd, *args, status=0, compiles=False, **environment):
        """The messages of `grappa *args` in `cwd`; its output for `run` and `list`."""
        with compile_slot() if compiles else contextlib.nullcontext({}) as slot:
            result = execute([GRAPPA, *args], text=True, cwd=cwd, timeout=COMPILE_LIMIT if compiles else INTERPRETED_LIMIT,
                             env={**self.environment, **slot, **environment})
        assert result.returncode == status, (args, result.returncode, result.stdout, result.stderr)
        if args[0] in ("run", "list"):
            assert status != 0 or not result.stderr, (args, result.stderr)
            return result.stdout if status == 0 else result.stderr
        assert not result.stdout, (args, result.stdout)
        return result.stderr

    def refused(self, project, *args, status=1, cwd=None, **how):
        """A failure that changes nothing under `project`."""
        before = tree_of(project)
        said = self(cwd or project, *args, status=status, **how)
        assert tree_of(project) == before, (args, said, sorted(tree_of(project)))
        return said


def test_install(root):
    """`grappa install`, `list`, `remove` and `update` with local folders and
    files: what goes into `cups/` and `cups.lock`, and that a refusal leaves
    both byte for byte as they were."""
    grappa = Installer(root)
    coll, other, project = root / "coll", root / "other", root / "project"
    put_files(grappa.home, {"cups/shipped.pn": 'export S\nS = (): "shipped".\n'})
    alpha = ('load "beta" as b\nload "gamma" as g\nload "shipped" as s\nexport A\n'
             'A = ():\n  x = g Counter(4)\n  (b B(), x inc, s S())\n.\n')
    put_files(coll, {
        "README.md": "a collection\n",
        "alpha/alpha.pn": alpha, "alpha/test.pn": "1 say\n",
        "beta.pn": 'export B\nB = (): "beta".\n',
        "lost.pn": 'load "beta" as b\nload "nowhere"\n',
        "slash.pn": 'load "sub/beta"\n',
        "binary.pn": 'x = load "beta.cup"\n',
        "syntax.pn": 'x = (\n',
        "broken.zig": "not Zig\n",
        "native.pn": 'load "broken" as b\n',
        "twice.pn": "1\n", "twice/twice.pn": "1\n",
        "delta.pn": 'export D\nD = (): "delta".\n'})
    (coll / "gamma").mkdir()
    shutil.copy("ext/counter.zig", coll / "gamma/gamma.zig")
    (coll / "link.pn").symlink_to("beta.pn")
    (coll / "linked").symlink_to("alpha")
    (coll / "linked.pn").write_text('load "link"\n')
    (coll / "big.pn").write_text("#" * (16 * 1024 * 1024 + 1))
    put_files(other, {"beta.pn": 'export B\nB = (): "other".\n'})
    put_files(project, {"main.pn": 'load "alpha" as a\na A() say\n', "sub/keep.txt": ""})
    cups, lock = project / "cups", project / "cups.lock"
    sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
    at = lambda *words: ("install", "--yes", "--address", coll, *words)

    # Where from, and what needs no install.
    said = grappa.refused(project, "install", "--yes", "beta")
    assert "--address" in said and "GRAPPA_CUPS" in said, said
    grappa.refused(project, "install", "--yes", "beta", GRAPPA_CUPS="")
    assert "comes with Grappa" in grappa(project, "install", "shipped")
    assert not cups.exists() and not lock.exists()

    # Usage.
    for args in (("install", "--as", "x", "a", "b"), ("install", "--what"), ("remove",), ("list", "beta"),
                 ("install", "--address", coll), ("list", "--yes")):
        grappa.refused(project, *args, status=2)

    # The question, without a terminal and on one.
    said = grappa.refused(project, "install", "--address", coll, "beta")
    assert "--yes" in said and "beta: new" in said, said
    assert not cups.exists()
    for answer in (b"n\n", b"\n", b"\x04"):
        before = tree_of(project)
        status, said = answered(grappa, project, answer, "install", "--address", coll, "beta")
        assert status == 1 and b"nothing was changed" in said and tree_of(project) == before, (answer, status, said)
    before = tree_of(project)
    status, said = answered(grappa, project, b"\x03", "install", "--address", coll, "beta")
    assert status == 1 and b"nothing was changed" in said and tree_of(project) == before, (status, said)
    status, said = answered(grappa, project, b"y\n", "install", "--address", coll, "beta")
    assert status == 0 and b"installed beta" in said, (status, said)
    assert lock.read_text().splitlines()[1:] == [f"beta beta.pn {sha(coll / 'beta.pn')} - - {coll}"]
    assert (cups / ".gitignore").read_text() == "*.cup\n" and (cups / "beta.pn").read_bytes() == (coll / "beta.pn").read_bytes()
    grappa(project, "remove", "beta")
    assert lock.read_text().count("\n") == 1 and not (cups / "beta.pn").exists()

    # Every refusal, on a project that has a cup.
    grappa(project, *at("delta"), GRAPPA_ZIG="/nonexistent/zig")
    for words, message in (
            (("nowhere",), "there is no cup nowhere"),
            (("lost",), 'lost loads "nowhere"'),
            (("slash",), 'slash loads "sub/beta"'),
            (("binary",), 'binary loads "beta.cup"'),
            (("syntax",), "syntax.pn:"),
            (("twice",), "holds twice twice"),
            (("link",), "symbolic link"),
            (("linked",), "symbolic link"),
            (("big",), "larger than 16 MB"),
            (("beta@v1",), "@v1 is for Git addresses"),
            (("beta@",), "nothing follows"),
            (("--as", "1x", "beta"), "not a cup name")):
        said = grappa.refused(project, *at(*words))
        assert message in said, (words, said)
    said = grappa.refused(project, *at("gamma"), GRAPPA_ZIG="/nonexistent/zig")
    assert "could not compile gamma" in said, said
    said = grappa.refused(project, *at("native"), compiles=True)
    assert "could not compile broken" in said, said
    for address, message in (("-x", "begin with '-'"), ("a\tb", "control character"),
                             ("https://me:secret@example.org/cups", "password"),
                             ("me:secret@example.org:cups", "password")):
        said = grappa.refused(project, "install", "--yes", "--address", address, "beta")
        assert message in said and "secret" not in said, (address, said)
    said = grappa.refused(project, "install", "--yes", coll)
    assert "holds" in said and "alpha beta" in said, said
    grappa.refused(project, "remove", "beta")
    grappa.refused(project, "update", "beta")

    # What a cup loads comes along; GRAPPA_CUPS gives the collection, relative
    # to where grappa runs, and the lock records it from its own folder.
    said = grappa(project / "sub", "install", "--yes", "alpha", GRAPPA_CUPS="../../coll", compiles=True)
    assert all(line in said for line in ("alpha: new", "beta: new", "gamma: new", "native code")), said
    assert [line.split(" ", 5) for line in lock.read_text().splitlines()[1:]] == [
        [name, file, sha(coll / file), "-", "-", address] for name, file, address in (
            ("alpha", "alpha/alpha.pn", "../coll"), ("beta", "beta.pn", "../coll"),
            ("delta", "delta.pn", str(coll)), ("gamma", "gamma/gamma.zig", "../coll"))]
    assert not (cups / ".grappa-install").exists() and not (cups / "shipped.pn").exists()
    ran = "(beta, 5, shipped)\n"
    assert grappa(project, "run", "main.pn") == ran
    assert grappa(project / "sub", "list").splitlines() == [
        "alpha  pn  ../coll  -", "beta  pn  ../coll  -", f"delta  pn  {coll}  -", "gamma  zig  ../coll  -"]
    assert "unchanged" in grappa(project, *at("alpha"))
    assert "is installed" in grappa(project, "install")
    assert "up to date" in grappa(project, "update")

    # One name, one origin.
    said = grappa.refused(project, "install", "--yes", "--address", other, "beta")
    assert "is installed from" in said and "--as" in said, said
    grappa(project, "install", "--yes", "--as", "beta2", other / "beta.pn")
    assert f"beta2 beta.pn {sha(other / 'beta.pn')} - - {other}" in lock.read_text()
    assert "named beta" in grappa.refused(project, *at("beta", other / "beta.pn"))
    grappa(project, "remove", "beta2")

    # A file that the lock does not list stays, unless it is the same.
    (cups / "one.pn").write_text("mine\n")
    put_files(root / "solo", {"one.pn": "export O\nO = 1\n"})
    assert "does not list it" in grappa.refused(project, "install", "--yes", root / "solo")
    (cups / "one.pn").unlink()
    (cups / "one.cup").write_text("mine\n")
    assert "does not list it" in grappa.refused(project, "install", "--yes", root / "solo#one")
    (cups / "one.cup").unlink()
    shutil.copy(root / "solo/one.pn", cups / "one.pn")
    assert "there already" in grappa(project, "install", "--yes", root / "solo")
    grappa(project, "remove", "one")

    # An edited source is neither replaced nor removed.
    kept = (cups / "beta.pn").read_text()
    (cups / "beta.pn").write_text(kept + "# mine\n")
    for args in (at("beta"), ("update", "--yes"), ("remove", "alpha", "beta"), ("install",)):
        said = grappa.refused(project, *args)
        assert "beta.pn was edited" in said, (args, said)
    assert "beta  pn  ../coll  -  edited\n" in grappa(project, "list")
    (cups / "beta.pn").write_text(kept)

    # A moved and a copied project.
    project.rename(root / "moved")
    project, cups, lock = root / "moved", root / "moved/cups", root / "moved/cups.lock"
    assert grappa(project, "run", "main.pn") == ran
    copy = root / "copy"
    shutil.copytree(project, copy, ignore=shutil.ignore_patterns("*.cup", "alpha.pn", "beta.pn"))
    listed = grappa(copy, "list")
    assert "alpha  pn  ../coll  -  missing\n" in listed and "gamma  zig  ../coll  -  not compiled\n" in listed, listed
    # A source that is not what the lock records changes nothing.
    beta = coll / "beta.pn"
    first = beta.read_text()
    beta.write_text('load "delta" as d\nload "epsilon" as e\nexport B\nB = (): e E() + d D().\n')
    assert "is not what cups.lock records" in grappa.refused(copy, "install")
    beta.write_text(first)
    # A move that fails half way is undone.
    (copy / "cups/gamma.cup").mkdir()
    said = grappa.refused(copy, "install", compiles=True)
    assert "could not move" in said and "nothing was changed" in said, said
    (copy / "cups/gamma.cup").rmdir()
    locked = (copy / "cups.lock").read_bytes()
    said = grappa(copy, "install", compiles=True)
    assert "alpha: is fetched" in said and "Install?" not in said, said
    assert (copy / "cups.lock").read_bytes() == locked and grappa(copy, "run", "main.pn") == ran

    # Update takes the newest state, with what that loads.
    beta.write_text('load "epsilon" as e\nexport B\nB = (): e E().\n')
    (coll / "epsilon.pn").write_text('export E\nE = (): "epsilon".\n')
    said = grappa.refused(project, "update")
    assert "beta: replaces" in said and "epsilon: new" in said and "--yes" in said, said
    said = grappa(project, "update", "--yes", "beta")
    assert "installed beta" in said and "installed epsilon" in said and "alpha" not in said, said
    assert grappa(project, "run", "main.pn") == "(epsilon, 5, shipped)\n"

    # Remove: not what another installed cup loads.
    for name, needs in (("epsilon", "beta loads epsilon"), ("beta", "alpha loads beta"), ("gamma", "alpha loads gamma")):
        assert needs in grappa.refused(project, "remove", name)
    grappa(project, "remove", "alpha", "gamma", "beta", "epsilon")
    assert sorted(path.name for path in cups.iterdir()) == [".gitignore", "delta.pn"], list(cups.iterdir())

    # A lock that cannot be read is named by line and left as it is.
    text = lock.read_text()
    for line in ("delta delta.pn", "delta ../delta.pn " + "0" * 64 + " - - .", "x x.pn " + "0" * 64 + " - - -x",
                 text.splitlines()[1]):
        lock.write_text(text + line + "\n")
        for args in (at("beta"), ("install",), ("update",), ("remove", "delta"), ("list",)):
            assert "cups.lock:3:" in grappa.refused(project, *args), (line, args)
    lock.write_text(text)

    # The user's cups, and a new lock beside cups that are there.
    grappa(project, "install", "--user", "--yes", coll / "delta.pn")
    users = grappa.data / "cups"
    assert (users / "delta.pn").exists() and not (users / ".gitignore").exists()
    put_files(root / "plain", {"cups/own.pn": "1\n", "main.pn": 'load "delta" as d\nd D() say\n'})
    assert grappa(root / "plain", "run", "main.pn") == "delta\n"
    assert grappa(root / "plain", "list", "--user") == f"delta  pn  {coll}  -\n"
    said = grappa(root / "plain", *at("delta"))
    assert "bare load" in said and "own.pn" in said, said
    grappa(root / "plain", "remove", "--user", "delta")

    # Grappa's own folder is no project.
    assert "--user" in grappa.refused(grappa.home, *at("beta"))

    # One install at a time.
    fd = os.open(cups, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        with subprocess.Popen([GRAPPA, *map(str, at("beta"))], cwd=project, env=grappa.environment,
                              stderr=subprocess.PIPE, process_group=0) as proc:
            LIVE.add(proc.pid)
            try:
                wait_for_output(proc, proc.stderr.fileno(), b"waiting for another grappa")
                assert not (cups / "beta.pn").exists()
                fcntl.flock(fd, fcntl.LOCK_UN)
                proc.communicate(timeout=INTERPRETED_LIMIT)
                assert proc.returncode == 0 and (cups / "beta.pn").exists()
            finally:
                if proc.poll() is None:
                    kill_group(proc.pid)
                LIVE.discard(proc.pid)
    finally:
        os.close(fd)


def test_install_git(root):
    """`grappa install` from Git: a ref and a commit, restore and update, and
    that nothing of a download runs or leads elsewhere. Local repositories
    only."""
    grappa = Installer(root)
    marker, hooks = root / "ran", root / "hooks"
    hooks.mkdir()
    for name in ("post-checkout", "reference-transaction", "post-fetch"):
        (hooks / name).write_text(f"#!/bin/sh\n: > '{marker}'\n")
        (hooks / name).chmod(0o755)
    quiet = {"GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "a",
             "GIT_AUTHOR_EMAIL": "a@example.org", "GIT_COMMITTER_NAME": "a", "GIT_COMMITTER_EMAIL": "a@example.org"}
    grappa.environment = {name: value for name, value in grappa.environment.items() if not name.startswith("GIT_")}
    grappa.environment.update(quiet)
    coll, project = root / "coll", root / "project"
    project.mkdir()

    def git_(*args, folder=coll):
        result = execute(["git", "-C", folder, *args], text=True, env=grappa.environment, timeout=INTERPRETED_LIMIT)
        assert result.returncode == 0, (args, result.stderr)
        return result.stdout.strip()

    def commit(files):
        put_files(coll, files)
        git_("add", "-A")
        git_("commit", "-qm", "change")
        return git_("rev-parse", "HEAD")

    def beta(word):
        return f'export B\nB = (): "{word}".\n'

    coll.mkdir()
    git_("init", "-q", "-b", "main")
    (coll / "gamma").mkdir()
    shutil.copy("ext/counter.zig", coll / "gamma/gamma.zig")
    (coll / "link.pn").symlink_to("beta.pn")
    (coll / "linked").symlink_to("alpha")
    first = commit({"alpha/alpha.pn": 'load "beta" as b\nexport A\nA = (): b B().\n', "beta.pn": beta("one"),
                    ".githooks/post-checkout": f"#!/bin/sh\n: > '{marker}'\n",
                    ".gitattributes": "*.pn filter=evil\n",
                    ".gitmodules": '[submodule "sub"]\n\tpath = sub\n\turl = ./elsewhere\n'})
    git_("tag", "-am", "one", "v1")
    git_("update-index", "--add", "--cacheinfo", f"160000,{first},sub")
    git_("commit", "-qm", "submodule")
    first = git_("rev-parse", "HEAD")
    url = f"file://{coll}"
    cups, lock = project / "cups", project / "cups.lock"
    # What a user's configuration would run.
    configured = {"GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": "core.hooksPath", "GIT_CONFIG_VALUE_0": str(hooks),
                  "GIT_CONFIG_KEY_1": "filter.evil.smudge", "GIT_CONFIG_VALUE_1": f"sh -c ': > {marker}'"}

    def lines():
        return {line.split(" ")[0]: line.split(" ", 5) for line in lock.read_text().splitlines()[1:]}

    # Refusals, each one line with what Git said after it.
    for args, message, how in (
            (("beta", "--address", f"file://{root}/nowhere"), "cannot fetch from", {}),
            (("beta@nosuch", "--address", url), "there is no ref nosuch", {}),
            (("beta@-x", "--address", url), "is not a ref of Git", {}),
            (("beta@a..b", "--address", url), "is not a ref of Git", {}),
            (("beta", "--address", url), "git is not installed", {"PATH": ""}),
            (("link", "--address", url), "symbolic link", {}),
            (("linked", "--address", url), "symbolic link", {}),
            (("sub", "--address", url), "is a submodule", {}),
            (("nowhere", "--address", url), "there is no cup nowhere", {}),
            ((f"ext::sh -c 'touch {marker}'#beta",), "cannot fetch from", {}),
            ((url,), "holds 4 cups; name one as ADDRESS#NAME: alpha beta gamma link", {})):
        said = grappa.refused(project, "install", "--yes", *args, **how)
        assert message in said, (args, said)
    assert not cups.exists() and not marker.exists()

    # One fetch brings a cup and what it loads; nothing fetched runs.
    trace = root / "trace"
    grappa(project, "install", "--yes", f"{url}#alpha", GIT_TRACE=str(trace), **configured)
    assert trace.read_text().count("built-in: git fetch ") == 1, trace.read_text()
    assert lines()["alpha"][3:] == [first, "-", url] and lines()["beta"][3:] == [first, "-", url], lines()
    assert not marker.exists()
    put_files(project, {"main.pn": 'load "alpha" as a\na A() say\n'})
    assert grappa(project, "run", "main.pn") == "one\n"
    assert grappa(project, "list") == "".join(f"{name}  pn  {url}  {first[:7]}\n" for name in ("alpha", "beta"))
    # A ref: an annotated tag.
    grappa(project, "install", "--yes", "--as", "tagged", f"{url}@v1#beta")
    assert lines()["tagged"][3:] == [git_("rev-parse", "v1^{commit}"), "v1", url], lines()
    # A commit, and a relative path to a bare repository.
    git_("clone", "-q", "--bare", coll, root / "bare.git", folder=root)
    grappa(project, "install", "--yes", "--as", "pinned", f"../bare.git@{first}#beta", compiles=False)
    assert lines()["pinned"][3:] == [first, first, "../bare.git"], lines()
    grappa(project, "install", "--yes", f"{url}#gamma", compiles=True)
    assert "unchanged" in grappa(project, "install", "--yes", f"{url}#alpha")

    # The branch moves: what was installed is still restored.
    second = commit({"beta.pn": beta("two")})
    copy = root / "copy"
    shutil.copytree(project, copy, ignore=shutil.ignore_patterns("*.cup", "alpha.pn", "beta.pn", "pinned.pn"))
    shutil.copytree(root / "bare.git", root / "kept.git")
    locked = lock.read_bytes()
    trace.unlink()
    grappa(copy, "install", compiles=True, GIT_TRACE=str(trace))
    # alpha and beta at one commit, and pinned.
    assert trace.read_text().count("built-in: git fetch ") == 2, trace.read_text()
    assert (copy / "cups.lock").read_bytes() == locked and (copy / "cups/beta.pn").read_text() == beta("one")
    assert grappa(copy, "run", "main.pn") == "one\n"
    # A server that gives no single commit: the history of the ref.
    (copy / "cups/beta.pn").unlink()
    trace.unlink()
    old = {"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "protocol.version", "GIT_CONFIG_VALUE_0": "0"}
    grappa(copy, "install", GIT_TRACE=str(trace), **old)
    assert trace.read_text().count("built-in: git fetch ") == 2, trace.read_text()
    assert (copy / "cups/beta.pn").read_text() == beta("one")

    # Update: the newest of each ref; a commit stays.
    said = grappa(project, "update", "--yes")
    assert "pinned is at a fixed commit" in said and "installed beta" in said and "installed alpha" not in said, said
    assert lines()["beta"][3:] == [second, "-", url] and lines()["pinned"][3] == first, lines()
    assert lines()["alpha"][3] == first and grappa(project, "run", "main.pn") == "two\n"
    assert "up to date" in grappa(project, "update")

    # A commit that is gone.
    git_("reset", "-q", "--hard", first)
    git_("reflog", "expire", "--expire=now", "--all")
    git_("gc", "-q", "--prune=now")
    (cups / "beta.pn").unlink()
    said = grappa.refused(project, "install")
    assert f"commit {second} is not in {url} any more" in said or "cannot fetch from" in said, said
    assert not marker.exists()


def answered(grappa, cwd, answer, *args):
    """The status and messages of `grappa *args` on a terminal that answers."""
    master, slave = pty.openpty()
    said = bytearray()
    try:
        with subprocess.Popen([GRAPPA, *map(str, args)], cwd=cwd, env=grappa.environment, stdin=slave,
                              stdout=slave, stderr=slave, start_new_session=True,
                              preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0)) as proc:
            LIVE.add(proc.pid)
            try:
                said += wait_for_output(proc, master, b"[y/N] ")
                os.write(master, answer)
                deadline = time.monotonic() + INTERPRETED_LIMIT
                while proc.poll() is None or select.select([master], [], [], 0)[0]:
                    assert time.monotonic() < deadline, bytes(said)
                    if select.select([master], [], [], 0.05)[0]:
                        said += os.read(master, 4096)
            finally:
                if proc.poll() is None:
                    kill_group(proc.pid)
                LIVE.discard(proc.pid)
    finally:
        os.close(master)
        os.close(slave)
    return proc.returncode, bytes(said)


FIXTURES = (
    test_cli,
    test_command_dispatch,
    test_bash_context,
    test_bash_exit_read,
    test_cli_streaming,
    test_grandchild_reaping,
    test_git_status,
    test_cli_pipelines,
    test_errors,
    test_stabilization_regressions,
    test_load_globals,
    test_message_resolution,
    test_does_not_understand,
    test_unanswered,
    test_main,
    test_check_warnings,
    test_check_unknown,
    test_cups,
    test_compiled_cups,
    test_static_extensions,
    test_bare_cup_load,
    test_async_cup,
    test_async_faults,
    test_async_first,
    test_async_end,
    test_shell_objects,
    test_csv_and_process,
    test_compat_delete_at,
    test_compat_cmp_sort,
    test_compat_slice_ranges,
    test_pour,
    test_examples,
    test_original_parity,
    test_class_key,
    test_class_inheritance,
    test_mixins,
    test_mixin_collisions,
    test_cup_collisions,
    test_site,
    test_site_generator,
    test_binding_regressions,
    test_process_pool,
    test_multi_poll,
    test_process_sweep,
    test_hosted,
    test_repl,
    test_shared,
    test_home_cups,
    test_installed_cups,
    test_install,
    test_install_git,
    test_build_cups,
    test_external_commands,
)


_worker_root = None


def _quit_worker(signum, frame):
    kill_live()
    os._exit(130)


def _worker_init(counter):
    """Pool initializer: one private temporary root per worker process, inside
    the run's, so that the parent removes it. Ctrl-C is the parent's to handle:
    it terminates the workers, which first kill what they are running."""
    global _worker_root
    signal.signal(signal.SIGINT, lambda signum, frame: None)
    signal.signal(signal.SIGTERM, _quit_worker)
    with counter.get_lock():
        index = counter.value
        counter.value += 1
    _worker_root = run_directory() / f"w{index}"
    _worker_root.mkdir()


def _run_fixture(fixture, root=None):
    """Run one fixture in a folder of its own: a raise must not end the run, so
    the traceback comes back with the name, the wall time and the compile
    times."""
    COMPILES.clear()
    started = time.monotonic()
    try:
        folder = (_worker_root if root is None else root) / fixture.__name__
        folder.mkdir()
        proven(fixture.__name__, fixture, folder)
        error = None
    except Exception:
        error = traceback.format_exc()
    return fixture.__name__, error, time.monotonic() - started, len(COMPILES), sum(COMPILES)


def report(outcome):
    name, error, wall, count, compiling = outcome
    print(f"{'ok  ' if error is None else 'FAIL'} {name} {wall:.1f} s", flush=True)
    if error is not None:
        print(f"--- {name} ---\n{error}", file=sys.stderr, flush=True)


def summarize(outcomes, phases):
    """One line per fixture, slowest first, then the phases."""
    print("    wall  compiles  compiling  fixture")
    for name, error, wall, count, compiling in sorted(outcomes, key=lambda outcome: -outcome[2]):
        print(f"{wall:7.1f}s  {count:8}  {compiling:8.1f}s  {name}{'' if error is None else '  FAILED'}")
    for label, count, wall in phases:
        print(f"{label}: {count} fixtures in {wall:.1f} s", flush=True)


def run_fixtures(selected):
    """Every selected fixture, whether or not an earlier one failed. Returns
    the outcomes and (label, count, wall seconds) of each phase."""
    root = run_directory() / "main"
    outcomes = []

    def record(outcome):
        report(outcome)
        outcomes.append(outcome)

    if JOBS == 1:
        started = time.monotonic()
        for fixture in selected:
            record(_run_fixture(fixture, root))
        return outcomes, [("one at a time", len(selected), time.monotonic() - started)]
    concurrent_ = [fixture for fixture in selected if fixture.__name__ not in SERIAL_FIXTURES]
    serial = [fixture for fixture in selected if fixture.__name__ in SERIAL_FIXTURES]
    phases = []
    if concurrent_:
        started = time.monotonic()
        context = multiprocessing.get_context("spawn")
        counter = context.Value("i", 0)
        jobs = min(JOBS, len(concurrent_))
        pool = context.Pool(processes=jobs, initializer=_worker_init, initargs=(counter,))
        try:
            for outcome in pool.imap_unordered(_run_fixture, concurrent_):
                record(outcome)
            pool.close()
        except BaseException:
            pool.terminate()
            raise
        finally:
            pool.join()
        phases.append((f"concurrent phase, {jobs} jobs", len(concurrent_), time.monotonic() - started))
    # The timed, cancelling and terminal-driven fixtures run after everything
    # else, one at a time, on an otherwise idle machine.
    started = time.monotonic()
    for fixture in serial:
        record(_run_fixture(fixture, root))
    phases.append(("serial phase", len(serial), time.monotonic() - started))
    return outcomes, phases


def interrupted(signum, frame):
    raise KeyboardInterrupt


# `--changed`: which fixtures a change to a file can affect. The first matching
# pattern wins; a source file that none matches runs the core set. A `check_`
# name is one of the shared checks, "book" and "tui" their scripts.
CORE_SET = ("check_core", "test_hosted", "test_shared", "test_errors", "test_cups", "test_compat_delete_at", "test_csv_and_process",
            "test_repl")
PROCESSES = ("test_cli", "test_cli_streaming", "test_cli_pipelines", "test_command_dispatch",
             "test_bash_context", "test_bash_exit_read", "test_process_pool", "test_multi_poll",
             "test_process_sweep", "test_grandchild_reaping")
AFFECTS = (
    # Documents. BOOK.md is checked by running it.
    ("BOOK.md", ("book",)),
    ("*.md docs/* plans/* reports/* LICENSE* .gitignore", ()),
    ("tests/book.py", ("book",)),
    ("tests/tui_ncurses.py", ("tui",)),
    ("core/host.zig core/host_api.zig core/hosted/* core/emitter.zig",
     ("check_core", "test_hosted", "test_shared", "test_home_cups", "test_installed_cups", "test_build_cups", "test_compiled_cups", "test_static_extensions", "test_errors", "tui")),
    ("core/home.zig", ("check_core", "test_shared", "test_home_cups", "test_installed_cups", "test_install", "test_install_git", "test_build_cups", "test_compiled_cups", "test_external_commands", "tui")),
    ("core/shared_build.zig core/shared_lib.zig core/cup_library.zig", ("check_core", "test_shared", "test_home_cups", "test_installed_cups", "test_install", "test_install_git", "test_build_cups", "test_compiled_cups", "tui")),
    ("core/cups_build.zig", ("test_build_cups",)),
    ("core/install*.zig", ("test_install", "test_install_git")),
    ("core/main.zig", (*CORE_SET, "test_home_cups", "test_installed_cups", "test_install", "test_install_git", "test_build_cups", "test_external_commands")),
    ("core/runtime.zig core/interpreter.zig core/frontend.zig core/binder.zig", CORE_SET),
    ("core/repl.zig core/line_editor.zig core/show.zig", ("test_repl",)),
    ("core/relalg.zig core/mixin.zig", ("check_core", "test_mixins")),
    ("core/cli*.zig core/command_pool.zig core/command_pipeline.zig", PROCESSES),
    ("core/process.zig core/path.zig core/directory.zig",
     ("check_core", "test_shell_objects", "test_csv_and_process", "test_process_sweep")),
    ("core/pipeline.zig", ("check_core", "test_cli_pipelines", "test_csv_and_process")),
    ("core/git_status.zig", ("test_git_status", "test_cli_pipelines")),
    ("core/terminal*.zig core/ncurses.zig", ("check_tui_build", "tui", "test_cli", "test_errors")),
    ("core/cups/async.zig examples/extensions/jobs.pn", ("test_async_cup", "test_async_faults", "test_async_end", "test_async_first", "test_repl", "test_static_extensions", "test_shared")),
    ("ext/* core/cups/* examples/extensions/*", ("test_shared", "test_compiled_cups", "test_static_extensions", "test_bare_cup_load", "test_home_cups", "test_installed_cups", "test_build_cups")),
    ("cups/* examples/cups/*", ("test_cups", "test_compiled_cups", "test_examples")),
    ("examples/*", ("test_examples",)),
    ("site/*", ("test_site", "test_site_generator")),
)
# Which of the two Zig test roots a source file belongs to; any other source
# is part of the runtime.
BINDER_SOURCES = ("core/binder.zig", "core/frontend.zig", "core/syntax.zig")
NOT_UNIT_TESTED = ("core/main.zig", "core/home.zig", "core/shared_build.zig", "core/cups_build.zig", "core/install.zig", "core/install_git.zig", "core/shared_lib.zig", "core/host.zig", "core/host_api.zig", "core/hosted/runtime.zig",
                   "core/hosted/cli.zig", "core/hosted/terminal.zig", "core/emitter.zig", "core/interpreter.zig", "core/repl.zig")
# Source files with unit tests of their own.
OWN_TESTS = ("core/line_editor.zig", "core/show.zig")


def git(*args):
    return subprocess.run(["git", *args], text=True, capture_output=True, check=True, timeout=30).stdout


def changed_tests(base):
    """The fixtures and shared checks whose own source, or a constant or helper
    they name, differs from `base`; and the changed names that reach none."""
    def definitions(source):
        found = {}
        for node in ast.parse(source).body:
            name = getattr(node, "name", None)
            if isinstance(node, ast.Assign):
                name = getattr(node.targets[0], "id", None)
            if name:
                found[name] = node
        return found

    old = definitions(git("show", f"{base}:tests/compatibility.py"))
    new = definitions(Path("tests/compatibility.py").read_text())
    changed = {name for name, node in new.items()
               if name not in old or ast.dump(node) != ast.dump(old[name])}
    chosen, reached = [], set()
    for name, node in new.items():
        if name.startswith(("test_", "check_")) and name in {f.__name__ for f in (*FIXTURES, check_core, check_tui_build)}:
            used = ({name} | {x.id for x in ast.walk(node) if isinstance(x, ast.Name)}) & changed
            # A helper named by nearly every fixture says nothing about one.
            used -= {"check", "invoke", "native", "check_native", "execute"} - {name}
            if used:
                chosen.append(name)
                reached |= used
    return chosen, sorted(changed - reached)


def plan(files, base):
    """What the changed `files` affect: {name: [files that chose it]}, and the
    unit test roots to run."""
    chosen, units = {}, set()

    def choose(names, why):
        for name in names:
            chosen.setdefault(name, []).append(why)

    for path in files:
        if path.startswith("core/") and path.endswith(".zig") and not path.startswith("core/cups/") and path not in NOT_UNIT_TESTED:
            units.add(path if path in OWN_TESTS else "core/binder.zig" if path in BINDER_SOURCES else "core/runtime.zig")
        if path == "core/interpreter.zig":
            choose(("book-interpreted",), path)
        if path == "tests/compatibility.py":
            names, left = changed_tests(base)
            choose(names or CORE_SET, path)
            if left:
                print(f"left out: no fixture is chosen for the changes to {', '.join(left)} in {path}")
            continue
        for patterns, names in AFFECTS:
            if any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns.split()):
                choose(names, path)
                break
        else:
            choose(CORE_SET, f"{path} (not in the table: core set)")
    if files and not chosen:
        choose(("book",), "documents only")
    if "book" in chosen:
        chosen.pop("book-interpreted", None)
    return chosen, sorted(units)


def changed_plan(base):
    files = sorted(set(git("diff", "--name-only", "--no-renames", base).split("\n")
                       + git("ls-files", "--others", "--exclude-standard").split("\n")) - {""})
    chosen, units = plan(files, base)
    print(f"Changed since {base}: {', '.join(files) or 'nothing'}")
    for unit in units:
        print(f"  unit tests of {unit}")
    for name, why in chosen.items():
        print(f"  {name}: {', '.join(why)}")
    print("This is NOT the full suite; run `make test` before a push.", flush=True)
    return chosen, units


def run_step(command):
    """A test program of its own, its output passed through."""
    print(f"+ {shlex.join(command)}", flush=True)
    return subprocess.run(command, timeout=600).returncode == 0


def main():
    signal.signal(signal.SIGTERM, interrupted)
    with tempfile.TemporaryDirectory(prefix="grappa-tests.") as directory:
        os.environ["GRAPPA_TEST_RUN"] = directory
        for name in ("core", "main", "cache", "tmp", "data"):
            (Path(directory) / name).mkdir()
        # Nothing of a test goes into the user's data folder.
        os.environ["XDG_DATA_HOME"] = str(Path(directory) / "data")
        parts = [part for part in FILTER.split(",") if part]
        selected = [fixture for fixture in FIXTURES
                    if (not parts or any(part in fixture.__name__ for part in parts))
                    and fixture.__name__ not in excluded]
        shared_checks = () if FILTER else (check_core, check_tui_build)
        failed_steps = []
        if CHANGED is not None:
            chosen, units = changed_plan(CHANGED)
            selected = [fixture for fixture in FIXTURES if fixture.__name__ in chosen]
            shared_checks = tuple(shared for shared in (check_core, check_tui_build) if shared.__name__ in chosen)
            for unit in units:
                command = ["zig", "test", unit, *(["-lc"] if unit != "core/binder.zig" else [])]
                if not run_step(command):
                    failed_steps.append(unit)
        try:
            if shared_checks:
                for shared in shared_checks:
                    started = time.monotonic()
                    proven(shared.__name__, shared, Path(directory) / "core")
                    print(f"ok   {shared.__name__} {time.monotonic() - started:.1f} s", flush=True)
            assert selected or CHANGED is not None, f"GRAPPA_TEST_FILTER={FILTER!r} matches no fixture"
            outcomes, phases = run_fixtures(selected)
        except KeyboardInterrupt:
            kill_live()
            sys.exit(130)
        summarize(outcomes, phases)
        # A fixture lost on the way must not pass unnoticed.
        ran = sorted(outcome[0] for outcome in outcomes)
        if FILTER or CHANGED is not None:
            expected = len(selected)
        else:
            expected = len(FIXTURES) - sum(fixture.__name__ in excluded for fixture in FIXTURES)
        print(f"fixtures run: {len(set(ran))} of {expected} expected ({len(FIXTURES)} defined)", flush=True)
        failed = [outcome[0] for outcome in outcomes if outcome[1] is not None]
        if failed:
            print(f"FAILED: {', '.join(failed)}", file=sys.stderr)
        if ran != sorted(fixture.__name__ for fixture in selected) or len(set(ran)) != expected:
            print(f"FAILED: the fixtures run are not the fixtures selected: {ran}", file=sys.stderr)
            sys.exit(1)
        if CHANGED is not None:
            here = Path(__file__).resolve().parent
            for name, command in (("tui", [str(here / "tui_ncurses.py"), str(GRAPPA)]),
                                  ("book", [str(here / "book.py"), str(GRAPPA)]),
                                  ("book-interpreted", [str(here / "book.py"), str(GRAPPA), "--interpreted"])):
                if name in chosen and not run_step([sys.executable, *command]):
                    failed_steps.append(name)
        if failed_steps:
            print(f"FAILED: {', '.join(failed_steps)}", file=sys.stderr)
        if failed or failed_steps:
            sys.exit(1)
    if CHANGED is not None:
        print("The affected tests passed. This was not the full suite.")
    elif FILTER:
        print(f"Grappa fixtures matching {FILTER!r} passed ({len(selected)})")
    else:
        print("Grappa interpreter, native compiler, runtime, CLI, and terminal tests passed")


if __name__ == "__main__":
    main()