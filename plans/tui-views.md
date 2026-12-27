# TUI library views specification

Status: **adopted**, 15 Dec 2026 — implemented after the spec-first pass and
gated by a green full `make test` (the pty suite
`tui_ncurses.py` gained seven tests: named keys in all three execution
modes, styled views with SGR assertions under `TERM=xterm` and the
colorless `vt100` fallback, table navigation and activation in
interpreted and native-built sessions, selection supersession,
navigation while the data thread blocks in a child command, and the
`newterm` startup failure). Companion to the
[TUI plan](tui.md), whose two-thread invariant this document preserves:
every curses call, the selection cursor, and all drawing stay on the UI
thread; Grappa values, callbacks, and the GC stay on the data thread;
only copied bytes cross. Normative for both execution backends (the
emitter lowers every TUI message to `rt.send`, so nothing here needs
emitter changes). Sections marked **preserved** freeze current behavior.
[Terminal backend](../src/terminal.zig) [curses bindings](../src/ncurses.zig)
[Runtime arms](../src/runtime.zig) [Conformance suite](../tests/tui_ncurses.py)

## 1. Preserved baseline

- `TUI show(value)` publishes the rendered text as one plain frame;
  `TUI on (key): …` receives each key as a string on the data thread;
  `TUI width`/`TUI height` report the terminal; `TUI close`, `q`, Ctrl-C,
  and Ctrl-D end the session. Headless sends fail `TUI requires --tui`.
- The frame is `'\n'`-separated lines; control bytes render as spaces;
  content stops one row above the bottom; the status line
  `[q to close]` (or `[Busy · q to close]` while the key queue is full)
  follows the content. UTF-8 text renders with `wcwidth` clipping.
- Printable characters arrive as their UTF-8 string; Enter, Tab, and
  Escape arrive as their control-byte strings; `KEY_BACKSPACE` arrives as
  `\b`; resize never reaches the script.
- A publish replaces the whole frame. There is exactly one view.

## 2. Named key events (new)

Curses key codes in `KEY_MIN..KEY_MAX` post a stable name instead of
being ignored. Names are at most 8 bytes (the key slot size). Key
recognition is the terminal's: with `keypad` enabled, curses puts an
xterm into application mode, where the arrow and home/end keys send
`\x1bOA`… sequences, so a pty test drives them with those.

| Curses key | Posted string |
| --- | --- |
| `KEY_UP`, `KEY_DOWN`, `KEY_LEFT`, `KEY_RIGHT` | `up`, `down`, `left`, `right` |
| `KEY_HOME`, `KEY_END` | `home`, `end` |
| `KEY_PPAGE`, `KEY_NPAGE` | `pageup`, `pagedown` |
| `KEY_IC`, `KEY_DC` | `insert`, `delete` |
| `KEY_F0 + n` | `f{n}` (`f1` … `f{n}` for every n the terminal reports) |
| `KEY_ENTER` | `\n` — Enter is always the newline byte, whichever way the terminal reports it |
| `KEY_BACKSPACE`, `KEY_RESIZE` | preserved (§1) |
| any other code in the range | ignored (preserved) |

`q`, Ctrl-C, and Ctrl-D keep their session meaning (preserved). While a
table view is active, the navigation keys are consumed by the view
instead of being posted (§4).

## 3. Styled views (new)

`TUI view(model)` publishes a styled frame. The model is a **tuple of
lines**; each line is a string (plain) or a **tuple of spans**; each
span is a string (plain) or a named table with `text` (required, a
string) and optional `style` (a string). A named table with a `text`
field as the whole model is one line holding that span; any other
non-tuple model is one plain line.

`style` is a space-separated list of tokens:

- attributes: `bold`, `dim`, `underline`, `reverse`, `standout`
- one foreground color: `black`, `red`, `green`, `yellow`, `blue`,
  `magenta`, `cyan`, `white`, or `default`
- one background, written `on <color>` with the same names

An unknown token fails `unknown style token '<token>'` (a `Runtime`
failure, catchable like any other); a second color of the same kind
replaces the first. The `on` token without a following color fails the
same way.

Rendering follows §1 for text (wide characters, clipping, control bytes
as spaces — a newline inside a span is a space). Attributes apply per
span. Colors resolve to curses color pairs on the UI thread, created on
first use. When the terminal reports no colors, color tokens are
dropped and only attributes apply; the plain-text look is the fallback.
`TUI show` keeps publishing unstyled frames, and either message
replaces the whole frame.

## 4. Selectable tables (new)

`TUI table(model)` publishes a table view and makes it the active view.
The model is a named table:

| Field | Required | Contents |
| --- | --- | --- |
| `rows` | yes | a tuple of rows; each row a tuple of cells, rendered as `show` would render them |
| `columns` | no | a tuple of header names, drawn as a `bold` line above the rows |
| `selected` | no | the initial cursor row, `0` when omitted; values outside the rows clamp |

Failures: `TUI table requires a rows tuple` when `rows` is missing or
not a tuple; `TUI table requires a columns tuple`; `selected` must be an
integer (`TUI table selected must be an integer`).

Layout: every column is as wide as its widest cell or header, cells are
left-aligned, and two spaces separate columns. The cursor row renders
`reverse`.

**The UI thread owns the cursor.** It moves instantly on navigation
keys even while the data thread is busy, and the UI thread never runs
script code. While a table is active:

| Key | Effect |
| --- | --- |
| `up` / `down` | cursor ±1, clamped to the rows |
| `pageup` / `pagedown` | cursor ± (the number of rows that fit on screen − 1), clamped |
| `home` / `end` | first / last row |
| Enter (`\n`, `\r`, or `KEY_ENTER`) | activate the cursor row |
| any other key | posted as usual (§1, §2) — including `q`, which still closes the session |

Each cursor move redraws immediately and posts a **selection event**;
Enter posts an **activation event**. Both reach the script through the
same `TUI on` handler, as a named table instead of a string:

- `(select=index)` — the cursor now rests on `index` (zero-based).
- `(activate=index)` — Enter was pressed on `index`.

Handler arity and receiver are unchanged (zero or one parameter,
receiver `Lobby`). A pending selection event is **superseded** by a
newer one before the data thread takes it: the script sees the index it
rests on, not every intermediate step. Activation events are never
coalesced. Both follow the preserved queue policy — a full queue drops
the event and raises the busy status. Re-publishing a table resets the
cursor to its `selected`; publishing a `show` or `view` frame ends the
table (navigation keys post as names again).

Because a session shows one view, a table handler is **model-driven**:
it records the event wherever the script keeps its state and re-publishes
the table with the new selection rather than replacing the frame with
status text.

## 5. Startup with `newterm` (new)

`newterm(NULL, stdout, stdin)` replaces `initscr`: a terminal whose
`TERM` has no terminfo entry fails the session cleanly with the
existing `NotATerminal` diagnostic instead of aborting inside curses.
The non-tty pre-check, locale setup, raw-mode configuration, alternate
screen, `endwin` restoration, and the exit codes (130 on an interrupt,
1 on a TUI error) are preserved; the screen is released with
`delscreen` after `endwin`.

## 6. Normative examples

All rows hold in both execution modes unless marked; the pty suite
(`tests/tui_ncurses.py`) pins them with `TERM` set to `xterm` where
names or colors matter.

| # | Script | Drive | Result |
| --- | --- | --- | --- |
| 1 | `TUI on (key): TUI show("got " + key).` | write `\x1bOA` (Up, application mode) | screen shows `got up` |
| 2 | same | write `\x1bOP` | `got f1` |
| 3 | same | write `\x1b[5~` | `got pageup` |
| 4 | `TUI view((("plain ", (text="red", style="red"), (text=" bold", style="bold")),))` — one line, three spans | — | `\x1b[31m` and `\x1b[1m` appear in the output |
| 5 | `TUI table((rows=(("a", "1"), ("b", "2")), columns=("n", "v")))` with a handler that records `(select=n)` events | write `\x1bOB` (Down) | one `select=1` event, and `\x1b[7m` (reverse) on the cursor row |
| 6 | same | write `\r` | one `activate=1` event |
| 7 | `TUI table(())` | — | failure `TUI table requires a rows tuple` |
| 8 | `(text="x", style="blink")` via `TUI view` | — | failure `unknown style token 'blink'` |
| 9 | `--tui` with `TERM=nonexistent-term-xyz` | — | exit nonzero, `NotATerminal`, no curses abort |

## 7. Acceptance

1. Named keys: rows 1–3 in interpreted, native-built, and `run-native`
   sessions; the thread count stays two during and one after.
2. Styles: row 4 with `TERM=xterm`, asserting the SGR sequences; the
   same frame under a colorless `TERM` renders plain text without
   failures.
3. Tables: rows 5–6 — navigation redraws immediately while the data
   thread is blocked in a child command, the selection event reaches the
   handler once per resting place, Enter activates, and `q` still
   closes and reaps.
4. Startup: rows 7–9 plus the preserved startup-failure test.
5. The full `make test` stays green; the existing
   TUI fixtures are unchanged.

## 8. Non-goals

Multiple simultaneous views, mouse events, scrolling buffers beyond the
screen, 256-color or true-color palettes, text input widgets, focus
routing between widgets, and any thread beyond the two the plan allows.
