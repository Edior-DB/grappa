---
title: "The terminal UI"
slug: "the-terminal-ui"
order: 14
layout: default

---


Run with `--tui`:

```sh
grappa run --tui app.pn
./compiled-app --tui
```

<!-- book: tui -->
```grappa
TUI show("Press a key")
TUI on (key):
  TUI show("Received " + key)
.
```

The main thread owns the terminal and redraws the latest view; one data
thread runs your script, objects, and callbacks. `TUI show` coalesces —
publish once per callback with the final view. `q`, Ctrl-C, and Ctrl-D
close the session before the handler ever sees them, as does `TUI close`;
every other key arrives in the handler as a whole UTF-8 string. `TUI
width` and `TUI height` report the current size (they fail with `TUI
requires --tui` headless). Resizes take effect during a session,
including while a command is blocked, and the terminal is restored after
quitting, an interrupt, an error, or a lost pty. The session enters
through `newterm`, so a `TERM` with no terminfo entry fails cleanly.
TUI cancellation is never catchable — closing always unwinds pipelines,
files, and children.

Headless execution is one thread, a TUI session exactly two; the data
thread closes owned sources and reaps children on exit. The plan is
[plans/tui.md](https://github.com/Edior-DB/grappa/blob/master/plans/tui.md).

**Named keys.** Function and navigation keys arrive by name instead of
being ignored: `up`, `down`, `left`, `right`, `home`, `end`, `pageup`,
`pagedown`, `insert`, `delete`, and `f1` onward. Enter, Tab, and Escape
stay their control-byte strings, and backspace is `\b`.

**Styled views.** `TUI view` publishes a frame of lines, where a line is a
string or a tuple of spans and a span is a string or a `(text=…, style=…)`
table:

<!-- book: tui -->
```grappa
TUI view(("heading", ("count: ", (text="42", style="bold"))))
```

A style is space-separated tokens — `bold`, `dim`, `underline`,
`reverse`, `standout`, one of the eight color names or `default`, and `on
<color>` for the background — resolved to terminal colors and attributes,
with plain text as the fallback on a colorless terminal. An unknown token
fails `unknown style token '…'`. `TUI show` keeps publishing unstyled
frames; either message replaces the whole view.

**Tables.** `TUI table` publishes a selectable table and makes it the
active view:

<!-- book: tui -->
```grappa
rows = (("alpha", "1"), ("beta", "2"), ("gamma", "3"))
TUI table((rows=rows, columns=("name", "n"), selected=0))
TUI on (event):
  if (event kind == Table):
    picked = event at "select"
    TUI table((rows=rows, columns=("name", "n"), selected=picked))
  . else:
    TUI show("key " + event)
  .
.
```

`rows` is a tuple of rows, `columns` an optional bold header, and
`selected` the initial cursor. The UI thread owns the cursor: arrows,
page, home, and end move the highlight instantly — even while your script
is busy — and post `(select=index)` events; Enter posts
`(activate=index)`. Both reach the same `TUI on` handler as named
tables. Because a session shows one view, a table handler records the
event and re-publishes the table; a `TUI show` would replace it and end
the table. [plans/tui-views.md](https://github.com/Edior-DB/grappa/blob/master/plans/tui-views.md) has the full contract.

