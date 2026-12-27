---
title: "Quick reference"
slug: "quick-reference"
order: 16
layout: default

---


Operators, by binding strength (tightest first):

| Operators | Notes |
| --- | --- |
| `.`, `/field`, `field(args)`, `[i]` | message, path, call, index |
| unary `-`, `not`, `**` | negation, boolean not, power |
| `*`, `/`, `%` | `3 / 2` is `1`; a decimal operand makes decimal |
| `+`, `-` | strings concatenate with `+` |
| `|>` | integer bitwise OR |
| `<`, `<=`, `>`, `>=`, `==`, `!=`, `<=>` | comparison; `5 <=> 3` is `-2` (right minus left) |
| `and`, `or` | short-circuit; **bind below `=`** |
| `\|` | object pipeline (below comparisons, above `=`) |
| `catch` | failure recovery, binds tighter than `=` |
| `=`, `+=`, `++`, `--` | assignment (rightmost bindings last) |

Builtins by receiver (all take call form unless noted):

- **anywhere**: `print`, `say`, `string`, `inspect`, `kind`, `is`, `vtable`,
  `clone`, `extend`, `def`
- **collections**: `length`, `at`, `put`, `push`, `pop`, `remove`,
  `delete`, `first`, `last`, `slice`, `reverse`, `join(sep)`, `each`,
  `map`, `filter`, `sort`, `count`, `keys`, `values`, `empty`. `delete`
  on a table answers `nil` and mutates; on a tuple it answers the
  trimmed tuple.
- **strings**: everything collections do, plus `ord`, `chr`, `number`,
  `integer`, `decimal`, `sqrt`, `abs`, `times`, `to`, `step`, `eval`.
  `at` answers `nil` on a string — index characters with `s(i)`.
- **numbers and strings**: `cmp(other)` is the spaceship — `-1`, `0`, or
  `1` — while `<=>` stays the numeric difference (right minus left);
  `sort` accepts only a boolean comparator.
- **lobby only**: `read` (stdin), `raise`, `items`, `load`, `here`,
  `list`, `table`
- **`TUI`**: `show`, `view`, `table`, `on`, `width`, `height`, `close`
- **classes**: `Class` is the kind; a class answers `is(Class)`,
  `is(VTable)`, `name`, `meta`, `def`
- **`Path`**: `name`, `parent`, `join(other)`, `normalize`, `resolve`
- **`Directory`**: `entries`, `stat(name)`, `open(name, mode)`
- **`Process`**: `/pid`, `/start`, `snapshot`; on a controlled child
  also `/stdin`, `/stdout`, `/stderr`, `wait`, `cancel`, `close`,
  `/result` — on an observed process those fields read as `nil` and
  those actions fail `process is not controlled`; the class answers
  `all`. `CommandInvocation` is an alias of `Process` —
  `x is(CommandInvocation)` is true for both variants
- **byte sources** (`File`, command outputs): `read(n)`, `write(v)`,
  `close`, `lines`, `jsonLines`, `csv`; files add `print`
- **`File`**: constructors take `(path, mode)`
- **cursors**: `close`, `/result` on command cursors
- **CLI receivers** (`shell` is the lobby's default `CLI`): `run`,
  `start`, `pipe`, `streaming`, `argv`, plus every command name
- **`ProcessPool(n)`**: a pool of controlled processes;
  `spawn(process)`, `next(timeout)`, `drain`, `running`;
  `CommandPool` is an alias for the same class

Failure strings worth memorizing: `could not open file`, `file is
closed`, `could not open directory`, `could not stat directory entry`,
`no such process`, `process pid was reused`, `process is not
controlled`, `invalid JSON in jsonLines at line N`, `line exceeds the
byte stream buffer limit`, and the language's own diagnostics like
`division by zero`.

That's the language. The repository's `plans/` directory holds the
normative specifications behind every chapter, and
`tests/compatibility.py` holds this book's executable form.

