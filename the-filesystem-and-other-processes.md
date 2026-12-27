---
title: "The filesystem and other processes"
slug: "the-filesystem-and-other-processes"
order: 11
layout: default

---


`Directory(path)` is a lazy directory. Its `entries` message is a
pipeline source of `FileInfo` records in filesystem order:

```grappa
files = Directory(".") entries |
  where((entry): entry /kind == "file".) |
  take(5) |
  collect
files extend relalg
files select("name", "size") say
```

Each `FileInfo` is a snapshot: `/name`, `/path` (the directory's own
bytes joined with the name — `Directory(".")` yields `"./f.txt"`),
`/kind` (`"file"`, `"directory"`, `"symlink"`, `"other"`, or `nil`),
`/size` (bytes, regular files only), and `/modified` (Unix seconds).
Unavailable metadata is `nil`. Enumeration skips `.` and `..`, copies
every name before advancing, and states the link itself, never its
target. `Directory("missing") entries | take(0) | count` is `0` —
nothing is opened until the first real pull.

Handle-relative access goes through the directory itself:

<!-- book: filesystem -->
```grappa
entry = Directory(".") stat("f.txt")
file = Directory(".") open("f.txt", "r")
first = file read(5)
```

`stat(name)` returns the same `FileInfo` shape (never following the
final symlink) and fails `could not stat directory entry` for a missing
name; `open(name, mode)` returns a `File` with the shared mode grammar.
Both open the directory only for the duration of the call — nothing is
retained between calls.

`Process` is the handle for an OS process, in two variants of one
value: `Process(pid)` observes a process, and a child a CLI receiver
started controls it ([§15](running-commands.html)). The observer and the
invocation were always the same OS process, so both variants are the
same class, and `CommandInvocation` survives as an alias of `Process`:

<!-- book: filesystem -->
```grappa
live = Process(pid)
snap = live snapshot
(snap at "pid", snap at "name", snap at "state", snap at "parent")
```

`snapshot` reads `/proc/<pid>/stat` and returns a named table with
`pid`, `name` (the kernel's `comm`), `state`, `parent`, and `start` (the
kernel start identity, which the `Process` value captures as `/start`
for reuse detection). A pid that no longer exists fails `no such
process`; a reused pid fails `process pid was reused`. `/pid`, `/start`,
`snapshot`, and `Process all` work on both variants. A process you did
not start has no streams and no result: `/stdin`, `/stdout`, `/stderr`,
and `/result` read as `nil` on an observed process, and the actions
fail — `wait`, `cancel`, and `close` fail `process is not controlled`.
A controlled process
that has been reaped keeps `/result` — the record survives the child —
while its `snapshot` fails `no such process` like any dead pid.
Sending a control message to an observed process fails, and `catch`
recovers it:

```grappa
p = Process(1)
note = p wait catch (err): err /message.
note
```

prints `process is not controlled`.

`Process all`
is a lazy cursor of snapshot tables in ascending pid order, skipping
processes that vanish mid-walk:

```grappa
rows = Process all | take(50) | collect
rows extend relalg
rows select("pid", "name") say
```

## 14. Byte streams: lines and jsonLines

A `File` and a command's pipe endpoints share one incremental byte
interface, and two adapters decode it lazily:

<!-- book: filesystem -->
```grappa
file = File("log.txt", "r")
first_two = file lines | take(2) | collect
rows = File("events.jsonl", "r") jsonLines | collect
```

`lines` splits on LF, drops one trailing CR (CRLF), emits a final
unterminated line, and yields byte-accurate strings — invalid UTF-8
passes through untouched. `"\n"` alone is one empty line. `jsonLines`
decodes one JSON value per line — named tables, tuples, numbers,
strings, booleans, `nil` — using the same grammar the command pipeline's
encoder writes, so what one side writes the other reads. A malformed
line fails `invalid JSON in jsonLines at line N` (counting from 1); a
line over 8 MiB fails either adapter.

`csv` decodes comma-separated rows the same way: the first row is the
header, and every later row becomes a named table keyed by its fields.
A quoted field may contain commas, line breaks, and doubled quotes;
a short row fills missing columns with `nil` and extra fields are
ignored. An unterminated quoted field fails `malformed CSV at line N`.

<!-- book: filesystem -->
```grappa
rows = File("people.csv", "r") csv | collect
rows at 1 at "score"
```

The adapters **borrow** their parent handle. Closing the cursor early
discards its read-ahead but leaves the file open (wherever the adapter's
reads positioned it); an endpoint that reaches EOF follows the stream's
own close rules. On a command invocation:

```grappa
job = shell streaming printf("one\ntwo\n")
lines = job /stdout lines | take(2) | collect
result = job wait
```

`wait` still drains and reaps; `/stdin` answers `command stdin is
write-only`. The full contract is
[plans/shell-objects.md](https://github.com/Edior-DB/grappa/blob/master/plans/shell-objects.md) §9.

