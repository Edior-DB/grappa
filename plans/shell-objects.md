# Shell objects for Grappa

Status: **adopted**, 15 Dec 2026 — implemented after the spec-first pass
in §12's four steps, each gated by a green full `make test`
in both execution modes (`test_shell_objects` plus the path/process
unit tests; steps 1–3 and step 4 landed in that order the same day). This
document is normative for both execution backends (interpreter and native
emitter, which share the Zig runtime). Sections marked **preserved**
freeze current behavior; sections marked **new** took effect with their
implementation.
Companion specs: [errors](errors.md) for the failure record and `catch`,
[message resolution](message-resolution.md) for dynamic sends (shell
objects are ordinary builtin kinds resolved at step 2/4, not cup-filtered),
[object pipelines](object-pipelines.md) for the cursor contract, and
[cli.md](cli.md) for the command runner this document feeds.
[Runtime](../src/runtime.zig) [Directory source](../src/directory.zig)

## 1. Terminology

- **Byte string.** Grappa strings are byte sequences with no validation at
  the filesystem boundary. Filenames that are not valid UTF-8 become
  ordinary strings holding those bytes; `jsonLines` refuses them and line
  adapters pass them through (preserved).
- **Path-typed argument.** A position that accepts a path accepts a string
  or a `Path` value. A `Path` never alters the bytes it was given.
- **Snapshot.** A named-table record describing one OS object at a point
  in time. Snapshots are plain tables, so a collected tuple of them can
  `extend relalg` without any extra machinery.
- **Handle.** An owned OS resource — a file descriptor, a `DIR*`, or a
  child pid — held by exactly one runtime object.
- **Adapter.** A cursor layered over a byte source; it *borrows* the
  source's handle rather than owning it (§9).

## 2. Ownership and threads (preserved)

Every object that owns an OS resource lives on the thread that executes
the script — the only thread headless, the data thread under a TUI
session. [Thread model](tui.md) The UI thread only ever receives copied
display values. Handles close on three paths, all already implemented
and frozen: an explicit `close` message, cursor completion or truncation
(EOF, early `take`, downstream failure), and GC destruction of the
owning object (`File.release`, `Entries.close`, invocation cancel plus
reap). TUI close cancels script work and closes owned sources and child
processes; `Cancelled` and `OutOfMemory` are never catchable.

## 3. Failure model (preserved)

Failures use the runtime error channel: a `catch` at the call site
recovers, an uncaught failure reports `path:line:column: message` and
exits nonzero. The record exposes `/kind` (`"Runtime"`, `"Io"`, or
`"Raise"`), `/message`, `/path`, `/line`, `/column`, `/value`, `/cause`.
This specification adds only `Runtime` failures with the exact strings
given in each section; the `Io` kind stays reserved for the existing
write paths (`could not write file`, command stdin writes).

## 4. `Path` (new)

An immutable path **value**: it holds bytes, performs no I/O, and never
touches the filesystem at construction.

### 4.1 Construction

`Path(value)` takes exactly one positional or `path=` argument.

1. Wrong argument count → `Path expects one path`.
2. A non-string, non-`Path` argument → `path must be a string`.
3. Empty or containing a NUL byte → `invalid path`.

The bytes are stored verbatim: no normalization, no existence check,
trailing slashes, `.`, and `..` preserved. A `Path` argument copies its
bytes; the two values are thereafter independent.

### 4.2 Messages

| Message | Result |
| --- | --- |
| `name` | The final component as a *string*: trailing slashes are stripped, then the last component is taken; `Path("/")` `name` is `"/"`, `Path("a/b/")` `name` is `"b"`, `Path(".")` `name` is `"."`. |
| `parent` | A new `Path` holding everything above the final component (trailing slashes stripped). A path with nothing above it yields its root case: `Path("/")` `parent` is `Path("/")` itself, `Path("foo")` `parent` is `Path(".")`. Not normalized. |
| `join(other)` | A new `Path` appending one text-or-`Path` argument with a single `/` separator, omitted when one is already implied at the seam — the receiver ends in `/`, is `/`, or the argument begins with `/`. Nothing else about the argument is inspected and an absolute argument is never refused or substituted: `Path("/a") join("/b")` is `"/a/b"`. Wrong count → `join expects one path`; a non-string, non-`Path` argument → `join expects a string or Path`; empty or NUL argument → `invalid path`. |
| `normalize` | A new `Path`, lexical only, no filesystem access: resolve `.` components, resolve `..` against the previous component, collapse redundant separators, strip trailing slashes. Leading `..` components that cannot be resolved are kept. A relative path stays relative; an empty result is `"."`; `"/"` stays `"/"`. |
| `resolve` | With no argument, a new absolute `Path` equal to the receiver joined to the **process** working directory and normalized. With one path-typed argument, the same against that base. An absolute receiver just normalizes. No symlink resolution and no filesystem access. A non-string, non-`Path` base → `resolve expects a string or Path`. The process working directory is the Grappa process's own; a CLI receiver's Bash context never changes it. |

All five messages take no other arguments (`normalize` and `resolve`
validate their shapes as listed). Results are new values; the receiver
never mutates.

### 4.3 Equality, kind, rendering

Two `Path` values are equal when their byte sequences are equal —
`Path("a") == Path("a")` is true, distinct from object identity.
`p kind == Path` and `p is Path` are true, and a `Path` renders as its
raw bytes, so `Path("a/b") say` prints `a/b` and `p string` yields the
bytes. `Path` is a value, not a table: it cannot `extend relalg`, but it
can be a column value in one that does.

### 4.4 Adoption

Every path-typed position accepts a `Path`: `File(path, mode)`,
`Directory(path)`, `Directory open` and `stat` names (§5), the `Command`
`cwd` option, and `gitStatus`'s `directory` field. The bytes are used
exactly as given; no implicit normalization is performed on the caller's
behalf at any of these seams.

## 5. `Directory` (preserved) and handle-relative access (new)

### 5.1 Construction (preserved)

`Directory(path)` takes exactly one path-typed argument: wrong count →
`Directory expects one path`; non-string, non-`Path` →
`directory path must be a string`; empty or NUL →
`invalid directory path`. No I/O; the directory is not touched until
enumeration or a handle-relative call.

### 5.2 Enumeration (preserved)

`Directory(path) entries` is a lazy one-shot cursor (§10).

- The directory opens on the first pull; `take(0)` opens nothing. An
  open failure raises `could not open directory`; a read failure raises
  `could not read directory`. Failures are not latched — the next pull
  retries the same operation (preserved wart).
- `.` and `..` are skipped. Entries arrive in filesystem order; sorting
  is a caller's job. Each entry's name is copied before the cursor
  advances, as bytes.
- Each entry becomes a `FileInfo` (§6). Metadata comes from
  handle-relative `statx` with `AT.SYMLINK_NOFOLLOW`: a snapshot
  describes the link itself, never its target. A `statx` failure is not
  an error; the entry is emitted with `kind` from the dirent type and
  unavailable fields `nil`.
- EOF, `cursor close`, early `take`, error, and GC all close the
  `DIR*`; close is idempotent and repeated enumeration starts over via
  a fresh cursor.

### 5.3 `Directory stat(name)` (new)

One path-typed entry name; wrong count → `stat expects one name`;
non-string, non-`Path` → `directory entry name must be a string`; empty
or NUL → `invalid directory entry name`. The call opens the directory
transiently, stats the name relative to that handle
(`AT.SYMLINK_NOFOLLOW`, as in enumeration), closes the handle, and
returns a `FileInfo` whose `/path` is the receiver's bytes joined with
the name. The name may contain separators; intermediate components
resolve relative to the directory and follow symlinks normally, only
the final component is stat without following. Failure to open the
directory → `could not open directory`; failure to stat →
`could not stat directory entry`. No handle is retained between calls.

### 5.4 `Directory open(name, mode)` (new)

Opens an entry relative to the directory handle and returns a `File`
(§7). The name follows §5.3's validation; the mode is required and
follows the shared grammar (§7.1). The call is transient like `stat`:
the directory handle exists only for the `openat`. Failure to open the
directory → `could not open directory`; failure to open the entry →
`could not open file`. The returned `File`'s path renders as the
joined path. The `File` is owned as if constructed directly; the
`Directory` keeps no record of it.

## 6. `FileInfo` (preserved)

A snapshot record, instance of the `FileInfo` class, so
`entry kind == FileInfo` and a collected tuple can `extend relalg`.

| Field | Kind | Contents |
| --- | --- | --- |
| `name` | string | the entry's name bytes, copied |
| `path` | string | the directory's bytes joined with the name — no normalization, so `Directory(".")` yields `"./foo"` |
| `kind` | string or nil | `"file"`, `"directory"`, `"symlink"`, or `"other"`; `nil` only when the dirent type is unknown and stat failed |
| `size` | integer or nil | bytes, only when `kind` is `"file"` and stat reported it |
| `modified` | integer or nil | mtime seconds since epoch; sub-second precision is not reported |

`FileInfo` has no methods: field reads, `kind`/`is`, `show`/`say`, and
`extend relalg` are its whole surface.

## 7. `File` (preserved)

`File(path, mode)` takes a path-typed `path` and a required string
`mode` (non-string → `file mode must be a string`; a bad path →
`invalid file path`). Opening uses `CLOEXEC` and `NOCTTY` always and
`NONBLOCK` in TUI mode; creation permission is `0o755`. A launch
failure → `could not open file`.

### 7.1 Mode grammar (preserved, shared with §5.4)

| Mode | Flags |
| --- | --- |
| `r` | read only |
| `w` | write only, create, truncate |
| `a` | write only, create, append |
| `r+` / `w+` / `a+` | read-write with the same create/truncate/append policy by first letter |

Any other spelling yields `nil` silently — a preserved wart, frozen
here so `Directory open` inherits the same grammar rather than a
divergent one.

### 7.2 Messages (preserved)

| Message | Result |
| --- | --- |
| `read(n)` | Up to `n` bytes as `Bytes` in one short read; `nil` at EOF or for `n == 0`; closed → `file is closed`; negative → `negative file read size`; error → `could not read file`. |
| `write(v)` | Writes text or `Bytes` (numbers and booleans encode as today), returns the accepted byte count, may be short. Closed → `file is closed`; other values → `expected a file write value`; failure is the preserved `Io` failure `could not write file`. |
| `print(x)` | Writes `x`'s inspect form; returns `""`. |
| `close` | Closes the descriptor; idempotent; returns `nil`. |

The fd is owned by the payload; GC destruction closes it. A `File`
redirected into a command is borrowed by the CLI and stays open
(preserved).

## 8. `Process` (new; unified 24 Dec 2026)

`Process` is the single handle for an OS process — one value, two
variants. `Process(pid)` **observes** an OS process; a child a CLI
receiver started **controls** it (streams, `wait`, `cancel`, `/result`).
The observer and the invocation were always the same OS process, so
they are one value and one class now —
[process-unification.md](process-unification.md) is the decision.
`CommandInvocation` survives as a global alias of `Process`: the same
class value, so `x is(CommandInvocation)` answers true for both
variants. Only children can be controlled, so the controlled variant
exists solely through a CLI receiver ([cli.md](cli.md)).

| | observed (`Process(pid)`) | controlled (`start`, `streaming`) |
| --- | --- | --- |
| `/pid`, `/start` | yes | yes |
| `snapshot`, `Process all` | yes | yes |
| `/stdin`, `/stdout`, `/stderr`, `/result` | `nil` — absent fields, consistent with the language's total path reads | yes |
| `wait`, `cancel`, `close` | fails `process is not controlled` | yes |
| reaped | fails `no such process` (or `process pid was reused`) | `/result` keeps the record; `snapshot` fails `no such process` |

### 8.1 Construction and fields

`Process(pid)` constructs the observed variant: it takes exactly one
nonnegative integer (wrong count →
`Process expects one pid`; other values →
`process pid must be a nonnegative integer`). Construction is lazy: no
I/O, and a dead pid constructs fine. A controlled `Process` is never
constructed by hand; a CLI receiver makes it.

Fields: `/pid` is the stored pid. `/start` is the process's start
identity — the kernel's `starttime` in clock ticks — captured by the
first successful `snapshot`; `nil` before that. A `Process` value
renders as `<process {pid}>`; its kind and `is` resolve to `Process`,
in both variants.

### 8.2 `snapshot`

Reads `/proc/<pid>/stat` now. A pid that no longer resolves, or whose
stat cannot be read, fails with `no such process`. If the value already
holds a captured `/start` and the current start identity differs, the
pid was reused; the refresh fails with `process pid was reused`. On
success the record's start identity is captured into the value.

The snapshot is a **named table** — a point-in-time record that can
enter a pipeline directly:

| Field | Kind | Contents |
| --- | --- | --- |
| `pid` | integer | the pid |
| `name` | string | the kernel's `comm`, truncated by the kernel to 15 bytes; may contain spaces or parentheses |
| `state` | string | the raw state characters (e.g. `"R"`, `"S"`, `"Z"`) |
| `parent` | integer | the parent pid as the kernel reports it now (a re-parented orphan reports `1`) |
| `start` | integer | the start identity, same value the capturing `Process` exposes as `/start` |

### 8.3 `Process all`

A message on the `Process` class taking no arguments
(`all takes no arguments`); returns a lazy one-shot cursor (§10). The
first pull lists the numeric pid entries under `/proc`, in ascending
pid order; the listing handle is transient and nothing is opened by
`take(0)`. Each pull snapshots the next pid; an entry that
vanished before its pull is skipped silently — enumeration is
live-tolerant where point lookup (§8.2) fails. Items are snapshot
tables; a tuple of them can `extend relalg`. EOF, `cursor close`,
early `take`, error, and GC release the cursor's pid list; no
`/proc` handle is retained between pulls.

### 8.4 Control surface

The actions `wait`, `cancel`, and `close` belong to the controlled
variant and are specified with the CLI ([cli.md](cli.md)); on an
observed process they fail `process is not controlled`. The stream and
result fields `/stdin`, `/stdout`, `/stderr`, and `/result` exist only
on the controlled variant; on an observed process they read as `nil` —
absent fields, consistent with the language's total path reads, since a
process you did not start has no streams and no result. A controlled
process that has been reaped keeps `/result` — the record survives the
child — while its `snapshot` fails `no such process` like any dead pid.
There is still no `kill`, `signal`, or priority message on either
variant. `job /process` is identity — the job **is** the process —
while the `/process` field on command *results* stays trigger-gated and
out of scope here.

## 9. Byte streams and adapters (contract preserved, adapters new)

### 9.1 The byte-source contract (preserved)

`File` and the command pipe endpoints (`/stdin`, `/stdout`, `/stderr`)
already share one incremental byte interface: `read(n)` returns up to
`n` bytes as `Bytes` and `nil` at EOF or for `n == 0`; `write(v)`
accepts text or `Bytes` and returns the accepted count; `close` is
idempotent. Endpoint guards are preserved: reading `/stdin` →
`command stdin is write-only`; writing an output →
`command output is read-only`; limits stay (`unread command stream
limit exceeded`, `command capture limit exceeded`).

### 9.2 Adapters borrow

`lines` and `jsonLines` are messages on a byte source returning a lazy
one-shot cursor of decoded values. The adapter **borrows** the parent
handle; the parent keeps ownership through the adapter's whole life.

- EOF ends the cursor; it does not close a borrowed `File`. For command
  endpoints the preserved stream behavior stands: an endpoint that
  reads to EOF has already closed its own fd.
- `cursor close`, early `take`, or error discard the adapter's buffered
  bytes and leave the parent's state wherever the adapter's reads put
  it: read-ahead is consumed from the handle, so a caller mixing direct
  reads with an adapter loses the buffered bytes it never saw. Closing
  the parent under a live adapter makes later pulls fail with the
  parent's own closed diagnostic.
- Closing the TUI session cancels as for any cursor; the parent handle
  follows the parent's rules (a `File` closes at GC, a command endpoint
  at `wait`/`cancel`).

### 9.3 `lines`

No arguments (`lines takes no arguments`). Split on LF, dropping one
trailing CR (CRLF); a final unterminated segment is a line; empty input
emits nothing; `"\n"` alone emits one empty string. Lines are
byte-accurate strings — no transcoding and no validation, so a
non-UTF-8 byte passes through (§1). Available on `File` and the output
endpoints; on `/stdin` the preserved §9.1 guard answers. A line longer
than 8 MiB fails with `line exceeds the byte stream buffer limit`, the
same bound a command pipeline's default `captureLimit` gives a decoded
stdout line.

### 9.4 `jsonLines`

No arguments. One JSON value per `lines`-decoded line, including named
tables and tuples. The JSON grammar is the one the command pipeline's
`jsonLines` encoder already writes, so a value that encodes on that
side decodes here; the decoding direction is new to this step. A
malformed line fails with `invalid JSON in jsonLines at line {d}`,
counting from 1; invalid UTF-8 and nesting past 128 levels are
malformed input. Same borrow rules and the same line limit as `lines`.

### 9.5 CSV (landed)

`csv` takes no arguments (`csv takes no arguments`) and shares §9.3's
borrow rules, the `/stdin` guard, and the 8 MiB line limit. The field
grammar is an RFC 4180 subset: fields separated by `,`; a field starting
with `"` is quoted — it runs to the closing quote, `""` inside is one
literal quote, and embedded commas and line breaks are data; any other
field runs to the next comma or end of row. Rows end at LF with one
preceding CR dropped (CRLF); a final unterminated row is emitted like
`lines`, while a row that would end inside an unterminated quoted field
fails with `malformed CSV at line {d}`, counting the header as line 1.
Empty input emits nothing. The first row is the header: its field
strings name the columns verbatim, an empty header field fails
`malformed CSV header`, and no other header validation exists. Each
later row becomes a named table; a row with fewer fields fills missing
columns with nil and extra fields are ignored. *(Landed 15 Dec 2026 as a
`csv` flag on the `Lines` cursor state.)*

## 10. Pipeline integration (preserved contract, new sources)

The cursor contract is frozen from
[object-pipelines.md](object-pipelines.md): a pull returns an item, an
end (which closes the cursor), or a failure; `close` is idempotent;
`take(0)` acquires nothing and pulls upstream zero times; cancellation
is checked between pulls; the sink runs on the script thread. New
sources adopt it unchanged: `Process all` (§8.3) and the §9 adapters.
`lines`/`jsonLines` cursors work with `where`, `map`, `flatmap`,
`take`, `collect`, and `count` like any other cursor.

## 11. Normative examples

All rows must hold in both backends. Rows 1–8 are new semantics; rows
9–12 pin preserved ones the new work must not disturb.

| # | Program | Result |
|---|---|---|
| 1 | `Path("notes/draft.txt") name` | `draft.txt` |
| 2 | `Path("notes/draft.txt") parent string` | `notes` |
| 3 | `Path("notes") join("draft.txt") string` | `notes/draft.txt` |
| 4 | `Path("./notes/../draft.txt") normalize string` | `draft.txt` |
| 5 | `Path("draft.txt") resolve(Path("/tmp")) string` | `/tmp/draft.txt` |
| 6 | `(Path("a") == Path("a")) at 0` | `true` |
| 7 | `Path("a") is Path` | `true` |
| 8 | `Path("")` | failure `invalid path` |
| 9 | `Directory(".") stat("f.txt") /size` | the file's size (its `/kind` is `"file"`, `/path` is `"./f.txt"`) |
| 10 | `Directory(".") open("f.txt", "r") read(5)` | the first five bytes as `Bytes` |
| 11 | `Directory("missing") entries \| take(0) \| count` | `0`, no error, no open |
| 12 | `Process all \| take(0) \| count` | `0`, no open of `/proc` |
| 13 | `Process(-1)` | failure `process pid must be a nonnegative integer` |
| 14 | `File("log.txt") lines \| take(2) \| collect` | the first two lines; the file stays open |
| 15 | a vanished pid's `snapshot` | failure `no such process` |

Row 15's fixture uses a child that exits before the lookup; the
`process pid was reused` failure shares the code path and cannot be
forced deterministically, so it is pinned by unit test, not fixture.

## 12. Implementation and acceptance

Each step lands with a green full `make test` in
both execution modes; fixtures live in
[tests/compatibility.py](../tests/compatibility.py) following its
both-modes `check` idiom.

1. **`Path`** (§4): kind, payload, constructor, the five messages,
   byte equality in `equal`, rendering, and adoption at `File`,
   `Directory`, CLI `cwd`, and `gitStatus`. Fixtures: §11 rows 1–8
   plus a non-UTF-8 path round trip and a `relalg` column value.
   *(Landed 15 Dec 2026; note that `join` and `name` widen existing
   builtin arms rather than adding new message names, and `kind`
   reports `Number` for integer fields, so row fixtures compare
   against `Number`.)*
2. **Handle-relative `open`/`stat`** (§5.3–5.4): reuse the enumeration
   stat path. Fixtures: rows 9–10, names with whitespace and non-UTF-8
   bytes, symlink stat describing the link, and the `/proc/<pid>/fd`
   probe pattern asserting no directory handle survives a `stat`.
   *(Landed 15 Dec 2026.)*
3. **`Process`** (§8): lookup, `snapshot`, `Process all`. Fixtures:
   rows 12–13 and 15 (a `sleep` child passed by pid, then reaped), a
   snapshot table adopting `relalg`, and enumeration skipping a pid
   that exits between listing and pull. *(Landed 15 Dec 2026; the
   vanished-pid skip is covered by the reaped-child fixture, and the
   reuse failure shares the code path.)*
4. **Adapters** (§9): `lines`/`jsonLines` over `File` and a command
   endpoint. Fixtures: row 14, CRLF and unterminated tails, byte
   preservation, early `take` leaving the parent open, malformed
   JSON diagnostics. *(Landed 15 Dec 2026: a new `Lines` cursor state
   borrowing the parent, `Endpoint.readInto`/`Child.readInto` filling a
   caller buffer instead of building rooted Bytes values, and a
   `std.json`-based decode in `pipeline.zig`.)*

## 13. Non-goals

Recursive walks and symlink-following traversal (explicit opt-in only,
later), sorted enumeration, file watching, process control beyond the
CLI's own children (signals, priorities — a `Process` controls only the
child a CLI receiver started, per
[process-unification.md](process-unification.md)), a `/process` field
on command results (trigger-gated in cli.md), transcoding or encodings beyond the byte and
UTF-8 policies declared in §9, changing the preserved silent-`nil` mode
grammar (§7.1), changing preserved enumeration behavior including the
non-latched failure retry, and any non-Linux backend.
