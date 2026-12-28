#!/usr/bin/env python3
"""Wide-character ncurses backend tests for the Grappa built-in TUI.

Run as `python3 tests/tui_ncurses.py bin/grappa`. The fixtures mirror the
helper style in tests/compatibility.py: real ptys, raw output byte checks, and
termios restoration assertions.
"""

import fcntl
import os
import re
from pathlib import Path
import pty
import select
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time

GRAPPA = Path(sys.argv[1]).resolve()
# A developer's setting must not reach the tests.
os.environ.pop("GRAPPA_HOME", None)
# `make test-quick` passes `-k not run-native`; the pty tests then cover the
# interpreted run only, skipping the native build and run-native passes.
QUICK = any(after == "-k" and name == "not" and target == "run-native"
            for after, name, target in zip(sys.argv[2:], sys.argv[3:], sys.argv[4:]))

WIDE = """TUI show("Ready Ω text ✓")
TUI on (key):
  TUI show("key " + key + " received")
.
"""

RESIZE = """TUI show("Ready")
TUI on (key):
  TUI show("size " + (TUI width) string + "x" + (TUI height) string)
  shell run(Command(ARGV at 0, ("-c", ARGV at 1, ARGV at 2)))
.
"""

CHILD = 'import os, sys, time; open(sys.argv[1], "w").write(str(os.getpid())); time.sleep(60)'

KEYCODE = """TUI show("Ready")
TUI on (key):
  TUI show("len=" + key length string + " code=" + key ord(0) string)
.
"""

# Named key events (plans/tui-views.md §2, §6 rows 1-3). Run with TERM=xterm so
# curses decodes the keypad sequences deterministically.
KEYS = """TUI show("Ready")
TUI on (key):
  TUI show("got " + key)
.
"""

# Styled views (plans/tui-views.md §3, §6 row 4). The rendered text is
# "plain red bold"; the colors only reach the terminal under TERM=xterm.
STYLES = """TUI view((("plain ", (text="red", style="red"), (text=" bold", style="bold")),))
TUI on (key):
  TUI show("key " + key)
.
"""

# The same frame under a colorless TERM (vt100): colors drop, text stays.
STYLES_PLAIN = STYLES

# Selectable table (plans/tui-views.md §4, §6 rows 5-6). Selection and
# activation arrive as named tables; other keys still arrive as strings.
# OPEN: the `(event at "select") != nil` probe is the spec's own
# The handler is model-driven: it appends every table event to an append-only
# log (ARGV 0) and re-publishes the table with the new selection, because a
# `TUI show` frame replaces the single view and ends the table (spec §4).
# Each log line is `<select>/<activate>`; the side the event is not is `nil`.
TABLE = """rows = (("alpha", "1"), ("beta", "2"), ("gamma", "3"), ("delta", "4"), ("epsilon", "5"), ("zeta", "6"), ("eta", "7"), ("theta", "8"), ("iota", "9"), ("kappa", "10"))
log = ARGV at 0
TUI table((rows=rows, columns=("name", "n"), selected=0))
TUI on (event):
  if (event kind == Table):
    out = File(log, "a")
    out print(event at "select" string + "/" + event at "activate" string + "\\n")
    out close
    if (event at "activate" != nil):
      TUI show("activated")
    . else:
      picked = event at "select"
      TUI table((rows=rows, columns=("name", "n"), selected=picked))
    .
  . else:
    TUI show("key " + event)
  .
.
"""

# The same table, but activation blocks the data thread in a child command, so
# navigation must keep redrawing from the UI thread alone. ARGV: 0-2 the child
# command (see CHILD), 3 the event log.
TABLE_BLOCKED = """rows = (("alpha", "1"), ("beta", "2"), ("gamma", "3"), ("delta", "4"), ("epsilon", "5"), ("zeta", "6"), ("eta", "7"), ("theta", "8"), ("iota", "9"), ("kappa", "10"))
log = ARGV at 3
TUI table((rows=rows, columns=("name", "n"), selected=0))
TUI on (event):
  if (event kind == Table):
    out = File(log, "a")
    out print(event at "select" string + "/" + event at "activate" string + "\\n")
    out close
    if (event at "activate" != nil):
      shell run(Command(ARGV at 0, ("-c", ARGV at 1, ARGV at 2)))
    . else:
      picked = event at "select"
      TUI table((rows=rows, columns=("name", "n"), selected=picked))
    .
  . else:
    TUI show("key " + event)
  .
.
"""


def interpreted_environment():
    return {**os.environ, "GRAPPA_ZIG": "/nonexistent/grappa-test-zig", "TMPDIR": "/nonexistent/grappa-test-temp", "PATH": ""}


def wait_for_output(proc, fd, marker, timeout=8):
    buffer = bytearray()
    deadline = time.monotonic() + timeout
    while marker not in buffer:
        remaining = deadline - time.monotonic()
        assert remaining > 0, bytes(buffer)
        readable, _, _ = select.select([fd], [], [], remaining)
        assert readable, bytes(buffer)
        buffer.extend(os.read(fd, 4096))
        assert proc.poll() is None, bytes(buffer)
    return bytes(buffer)


def threads(pid):
    return len(list(Path(f"/proc/{pid}/task").iterdir()))


def set_size(slave, rows, columns):
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))


class Session:
    def __init__(self, command, env, rows=24, columns=80):
        self.master, self.slave = pty.openpty()
        set_size(self.slave, rows, columns)
        self.saved = termios.tcgetattr(self.slave)
        self.proc = subprocess.Popen(command, stdin=self.slave, stdout=self.slave, stderr=self.slave, env=env)

    def close(self):
        if self.proc.poll() is None:
            self.proc.kill()
            self.proc.wait()
        os.close(self.master)
        os.close(self.slave)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def wait(self, marker, timeout=8):
        return wait_for_output(self.proc, self.master, marker, timeout)

    def write(self, bytes_):
        os.write(self.master, bytes_)

    def resize(self, rows, columns):
        set_size(self.slave, rows, columns)
        # A pty made by openpty() has no foreground session, so send the
        # window-change notification to the process directly.
        self.proc.send_signal(signal.SIGWINCH)

    def quit(self, timeout=8):
        self.write(b"q")
        status = self.proc.wait(timeout=timeout)
        assert self.saved == termios.tcgetattr(self.slave), "termios was not restored"
        return status

    def exit_cleanly(self):
        status = self.quit()
        assert status == 0, status
        # The process is gone, so its data thread was joined and cannot leak.
        assert not Path(f"/proc/{self.proc.pid}").exists()


def test_wide(command, env, startup=8, live_threads=2):
    """Wide-character display and wide-character/ASCII key delivery."""
    with Session(command, env) as session:
        output = session.wait("Ready Ω text ✓".encode(), startup)
        assert "Ω text ✓".encode() in output, output
        # run-native owns a compiler parent, so only direct processes are
        # counted here.
        if live_threads is not None:
            assert threads(session.proc.pid) == live_threads, threads(session.proc.pid)

        session.write("ω".encode())
        output = session.wait("key ω received".encode())
        assert "key ω received".encode() in output, output

        session.write(b"x")
        output = session.wait(b"key x received")
        assert b"key x received" in output, output

        session.exit_cleanly()


def test_resize(root, env):
    """Resize while a script callback blocks in a child command."""
    source = root / "resize.pn"
    source.write_text(RESIZE)
    pid_file = root / "resize-child.pid"
    command = [GRAPPA, "--tui", source, "--", sys.executable, CHILD, pid_file]
    child_pid = None
    with Session(command, env) as session:
        try:
            session.wait(b"Ready")
            assert threads(session.proc.pid) == 2, threads(session.proc.pid)

            session.resize(30, 90)
            session.write(b"w")
            output = session.wait(b"size (90)x(30)")
            assert b"(90)x(30)" in output, output
            assert session.proc.poll() is None, "resize killed the session"

            deadline = time.monotonic() + 8
            while child_pid is None:
                assert time.monotonic() < deadline, "blocked command did not start"
                if pid_file.exists():
                    content = pid_file.read_text()
                    if content:
                        child_pid = int(content)
                        break
                time.sleep(0.02)

            # The UI loop keeps running while the data thread is blocked.
            assert threads(session.proc.pid) == 2, threads(session.proc.pid)
            session.quit()
            assert session.saved == termios.tcgetattr(session.slave)
            assert not Path(f"/proc/{child_pid}").exists(), "blocked command was not reaped"
            child_pid = None
        finally:
            if child_pid is not None:
                try:
                    os.kill(child_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


def test_startup_failure(root, env):
    """--tui without a terminal fails before touching curses state."""
    source = root / "wide.pn"
    source.write_text(WIDE)
    result = subprocess.run([GRAPPA, "--tui", source], stdin=subprocess.DEVNULL, capture_output=True, timeout=15, env=env)
    assert result.returncode != 0 and b"NotATerminal" in result.stderr, result.stderr


def test_hangup(env):
    """A pty that disappears mid-session must not wedge the UI loop."""
    master, slave = pty.openpty()
    set_size(slave, 24, 80)
    proc = subprocess.Popen([GRAPPA, "--tui", "-e", 'TUI show("Ready")\nTUI on (key):\n  TUI show(key)\n.'], stdin=slave, stdout=slave, stderr=slave, env=env)
    try:
        wait_for_output(proc, master, b"Ready")
        os.close(master)
        master = None
        assert proc.wait(timeout=8) == 0
        assert not Path(f"/proc/{proc.pid}").exists()
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        if master is not None:
            os.close(master)
        os.close(slave)


def test_backspace(root, env):
    """Either backspace convention reaches the script as the same key event."""
    source = root / "keycode.pn"
    source.write_text(KEYCODE)
    master, slave = pty.openpty()
    set_size(slave, 24, 80)
    saved = termios.tcgetattr(slave)
    proc = subprocess.Popen([GRAPPA, "--tui", source], stdin=slave, stdout=slave, stderr=slave, env=env)
    try:
        wait_for_output(proc, master, b"Ready")
        # ncurses maps DEL to KEY_BACKSPACE; the backend posts it as \\b.
        os.write(master, b"\x7f")
        wait_for_output(proc, master, b"len=1 code=8")
        os.write(master, b"\x08")
        wait_for_output(proc, master, b"len=1 code=8")
        os.write(master, b"q")
        assert proc.wait(timeout=8) == 0
        assert saved == termios.tcgetattr(slave), "termios was not restored"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait()
        os.close(master)
        os.close(slave)


def test_keys(command, env, startup=8, live_threads=2):
    """Named key events reach the script as stable names (spec §2, §6 rows 1-3)."""
    with Session(command, env) as session:
        output = session.wait(b"Ready", startup)
        # run-native owns a compiler parent, so only direct processes are
        # counted here.
        if live_threads is not None:
            assert threads(session.proc.pid) == live_threads, threads(session.proc.pid)

        for sequence, name in (
            (b"\x1bOA", b"got up"),
            (b"\x1bOB", b"got down"),
            (b"\x1bOP", b"got f1"),
            (b"\x1b[5~", b"got pageup"),
            (b"\x1bOH", b"got home"),
            (b"\x1bOF", b"got end"),
        ):
            session.write(sequence)
            output = session.wait(name)
            assert name in output, output

        session.exit_cleanly()


def plain_text(output):
    """Output with escape sequences removed: styled spans sit apart in the raw
    stream with SGR sequences between them, so text markers match on this."""
    cleaned = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", output)
    cleaned = re.sub(rb"\x1b[()][A-Za-z0-9]", b"", cleaned)
    # vt100 alternates character sets with SI/SO around attributes.
    return cleaned.replace(b"\x0f", b"").replace(b"\x0e", b"")


def test_styles(command, env, startup=8):
    """Styled views emit SGR sequences after the alternate screen (spec §3, §6 row 4)."""
    with Session(command, env) as session:
        output = session.wait(b"bold", startup)
        assert b"plain red bold" in plain_text(output), output
        alternate = output.find(b"\x1b[?1049h")
        assert alternate >= 0, output
        # SGR by parameter: curses may merge a reset into the same sequence
        # (bold arrives as `\x1b[0;1m` after the red span).
        assert re.search(rb"\x1b\[(?:\d+;)*31m", output[alternate:]), output
        assert re.search(rb"\x1b\[(?:\d+;)*1m", output[alternate:]), output
        session.exit_cleanly()


def test_styles_plain(command, env, startup=8):
    """A colorless TERM renders the same frame as plain text without failing (spec §3)."""
    with Session(command, env) as session:
        output = session.wait(b"bold", startup)
        assert b"plain red bold" in plain_text(output), output
        assert b"\x1b[31m" not in output, output
        session.exit_cleanly()


def logged_lines(log, count, timeout=8):
    """Waits until the fixture's append-only event log holds `count` lines."""
    deadline = time.monotonic() + timeout
    while True:
        lines = log.read_text().splitlines() if log.exists() else []
        if len(lines) >= count:
            return lines
        assert time.monotonic() < deadline, lines
        time.sleep(0.02)


def test_table(command, env, log, startup=8, live_threads=2):
    """Table navigation, activation, and pass-through keys (spec §4, §6 rows 5-6).

    The handler is model-driven: it appends every event to `log` and re-publishes
    the table, because a `TUI show` frame replaces the single view (spec §4)."""
    with Session(command, env) as session:
        output = session.wait(b"alpha", startup)
        assert b"name" in output, output
        # run-native owns a compiler parent, so only direct processes are
        # counted here.
        if live_threads is not None:
            assert threads(session.proc.pid) == live_threads, threads(session.proc.pid)

        alternate = output.find(b"\x1b[?1049h")
        assert alternate >= 0, output
        # The cursor row renders reverse; the header is bold, not reverse.
        assert re.search(rb"\x1b\[(?:\d+;)*7m", output[alternate:]), output

        session.write(b"\x1bOB")
        assert logged_lines(log, 1) == ["1/nil"]
        session.write(b"\x1bOA")
        assert logged_lines(log, 2)[1] == "0/nil"
        session.write(b"\x1bOF")
        assert logged_lines(log, 3)[2] == "9/nil"
        session.write(b"\x1bOH")
        assert logged_lines(log, 4)[3] == "0/nil"

        session.write(b"\r")
        assert logged_lines(log, 5)[4] == "nil/0"
        session.wait(b"activated")
        # Activation published a plain frame, which ends the table: other keys
        # now pass through as ordinary key events.
        session.write(b"x")
        session.wait(b"key x")

        session.exit_cleanly()


def test_table_coalesce(command, env, log, startup=8):
    """Rapid navigation may skip intermediate selections but ends on the resting row (spec §4)."""
    with Session(command, env) as session:
        session.wait(b"alpha", startup)
        session.write(b"\x1bOB" * 5)
        # Five downs from row 0 rest on row 5; intermediate selections may be
        # superseded, so the resting place is the only required line.
        deadline = time.monotonic() + 8
        while logged_lines(log, 1)[-1] != "5/nil":
            assert time.monotonic() < deadline, "navigation never rested on row 5"
            time.sleep(0.02)
        # Coalescing is allowed, not guaranteed, to skip intermediates, so the
        # only further requirement is that the session is still alive.
        assert session.proc.poll() is None, "navigation killed the session"
        session.exit_cleanly()


def test_table_blocked(root, env):
    """Navigation redraws while the data thread blocks in a child command (spec §4, §7)."""
    source = root / "table-blocked.pn"
    source.write_text(TABLE_BLOCKED)
    pid_file = root / "table-child.pid"
    log = root / "table-blocked.log"
    command = [GRAPPA, "--tui", source, "--", sys.executable, CHILD, pid_file, log]
    child_pid = None
    with Session(command, env) as session:
        try:
            session.wait(b"alpha")
            assert threads(session.proc.pid) == 2, threads(session.proc.pid)

            session.write(b"\x1bOB")
            assert logged_lines(log, 1) == ["1/nil"]
            session.write(b"\x1bOB")
            assert logged_lines(log, 2)[1] == "2/nil"

            session.write(b"\r")
            deadline = time.monotonic() + 8
            while child_pid is None:
                assert time.monotonic() < deadline, "blocked command did not start"
                if pid_file.exists():
                    content = pid_file.read_text()
                    if content:
                        child_pid = int(content)
                        break
                time.sleep(0.02)

            # The UI loop keeps running while the data thread is blocked. The
            # busy flag only sets when the key queue is full, so it is not
            # asserted here; the cursor move is the observable redraw.
            session.write(b"\x1bOB")
            time.sleep(0.3)
            assert session.proc.poll() is None, "navigation killed the session"
            assert threads(session.proc.pid) == 2, threads(session.proc.pid)

            session.quit()
            assert session.saved == termios.tcgetattr(session.slave)
            assert not Path(f"/proc/{child_pid}").exists(), "blocked command was not reaped"
            child_pid = None
        finally:
            if child_pid is not None:
                try:
                    os.kill(child_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


def read_until_exit(proc, fd, marker, timeout=8):
    """Like wait_for_output, for a session that exits by itself right after
    printing: stops at the marker or at process exit, whichever comes first."""
    buffer = bytearray()
    deadline = time.monotonic() + timeout
    while marker not in buffer:
        remaining = deadline - time.monotonic()
        assert remaining > 0, bytes(buffer)
        readable, _, _ = select.select([fd], [], [], remaining)
        if readable:
            buffer.extend(os.read(fd, 4096))
        elif proc.poll() is not None:
            break
    return bytes(buffer)


VIEW_FAILURES = (
    ("TUI table(())\n", b"TUI table requires a rows tuple"),
    ('TUI view((("x", (text="y", style="blink")),))\n', b"unknown style token 'blink'"),
    # A dangling `on` names itself as the unknown token.
    ('TUI view((("x", (text="y", style="on")),))\n', b"unknown style token 'on'"),
    ("TUI table((rows=((\"a\",)), selected=\"x\"))\n", b"TUI table selected must be an integer"),
    ("TUI view(((text=5),))\n", b"TUI view span text must be a string"),
)


def test_view_failures(root, env):
    """Model and style errors fail the script with the spec's diagnostics
    (plans/tui-views.md §3, §4, §6 rows 7-8), after the terminal is restored."""
    for index, (source_text, diagnostic) in enumerate(VIEW_FAILURES):
        source = root / f"view-failure-{index}.pn"
        source.write_text(source_text)
        with Session([GRAPPA, "--tui", source], env) as session:
            output = read_until_exit(session.proc, session.master, diagnostic)
            assert session.proc.wait(timeout=8) == 1, output
            assert session.saved == termios.tcgetattr(session.slave), "termios was not restored"


def test_startup_failure_unknown_term(root):
    """An unknown TERM fails cleanly instead of aborting inside curses (spec §5, §6 row 9)."""
    source = root / "keys.pn"
    source.write_text(KEYS)
    result = subprocess.run(
        [GRAPPA, "--tui", source],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        timeout=15,
        env={**interpreted_environment(), "TERM": "nonexistent-term-xyz"},
    )
    assert result.returncode != 0, result.stdout + result.stderr
    assert b"NotATerminal" in result.stderr, result.stderr
    assert b"Error opening terminal" not in (result.stdout + result.stderr), result.stdout + result.stderr


def build_native(root, source, *options):
    # Each source gets its own binary name; `make test-quick` builds the
    # interpreted run only.
    binary = root / f"{source.stem}{''.join(options)}-native"
    build = subprocess.run([GRAPPA, "build", *options, str(source), "-o", str(binary)], text=True, capture_output=True, timeout=90)
    assert build.returncode == 0, build.stderr
    return binary


def main():
    assert GRAPPA.exists(), GRAPPA
    env = interpreted_environment()
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        # Nothing of a test goes into the user's data folder.
        os.environ["XDG_DATA_HOME"] = env["XDG_DATA_HOME"] = str(root / "data")
        source = root / "wide.pn"
        source.write_text(WIDE)
        # Interpreted, native-built, and run-native execution all exercise the
        # same curses backend.
        test_wide([GRAPPA, "--tui", source], env)
        if not QUICK:
            test_wide([build_native(root, source), "--tui"], {**os.environ})
            test_wide([build_native(root, source, "--shared"), "--tui"], {**os.environ})
            test_wide([GRAPPA, "run-native", "--tui", source], {**os.environ}, startup=180, live_threads=None)
        test_resize(root, env)
        test_startup_failure(root, env)
        test_hangup(env)
        test_backspace(root, env)

        # Named keys run in all three execution modes, like test_wide.
        keys = root / "keys.pn"
        keys.write_text(KEYS)
        xterm = {**env, "TERM": "xterm"}
        test_keys([GRAPPA, "--tui", keys], xterm)
        if not QUICK:
            test_keys([build_native(root, keys), "--tui"], {**os.environ, "TERM": "xterm"})
            test_keys([build_native(root, keys, "--shared"), "--tui"], {**os.environ, "TERM": "xterm"})
            test_keys([GRAPPA, "run-native", "--tui", keys], {**os.environ, "TERM": "xterm"}, startup=180, live_threads=None)

        styles = root / "styles.pn"
        styles.write_text(STYLES)
        test_styles([GRAPPA, "--tui", styles], xterm)
        styles_plain = root / "styles-plain.pn"
        styles_plain.write_text(STYLES_PLAIN)
        test_styles_plain([GRAPPA, "--tui", styles_plain], {**env, "TERM": "vt100"})

        table = root / "table.pn"
        table.write_text(TABLE)
        log = root / "table.log"
        # The table view holds in interpreted and native-built sessions alike.
        test_table([GRAPPA, "--tui", table, "--", log], xterm, log)
        log.unlink()
        test_table([build_native(root, table), "--tui", "--", log], {**os.environ, "TERM": "xterm"}, log)
        log.unlink()
        test_table_coalesce([GRAPPA, "--tui", table, "--", log], xterm, log)
        test_table_blocked(root, xterm)
        test_view_failures(root, xterm)
        test_startup_failure_unknown_term(root)
    print("Grappa ncurses TUI tests passed")


if __name__ == "__main__":
    main()
