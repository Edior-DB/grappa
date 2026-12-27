# Session log

The session histories moved out of `NEXT_SESSION.md` on 18 Dec so the memo
stays to state, protocol, and idioms. Newest first.

## Session state (27 Dec 2026)

The maintainer resumed implementation with the standing rules unchanged
(flash workers from foreign providers). The async cup completed its two
core prerequisites and then the cup itself, each by a foreign flash
worker in a scratch clone, accepted only after the lead re-ran the named
checks and reviewed the diff. `a37bcf0` (U2b): a bare load of a compiled
cup now merges its names through `rt.mergeCup`, which publishes what a
send to the cup answers and skips seed-inherited names, with
`test_bare_cup_load` on the dynamic bare, dynamic aliased and static
routes; the worker caught a wrong expectation in the lead's task text
(counter.zig answers 10 twice). `f11f7c1` (U2): the cup,
`examples/extensions/async.zig`, over a scheduler of its own on
`Io.fiber.contextSwitch` (one thread, 16 MiB guarded stacks, recycled),
its driver and eight fixture programs. Two independent reviewers on
different foreign providers found six and eight defects — chiefly that
an error tag crossing `dlopen` was compared and stored, which made a
task's failure classification a numerical coincidence on the dynamic
route — and one worker repaired all of them in a single pass; the
maintainer's decision that a task cancelled before it starts never runs
was kept and pinned. `457a031` (T1): the parallel test runner
(`GRAPPA_TEST_JOBS`, `JOBS ?= 4`, twelve timing-sensitive fixtures
serial, a per-worker temporary root and Zig cache, `JOBS=1` restoring
the sequential gate), delivered with five smoke runs and a byte-identical
serial/parallel book comparison. **No full gate has passed for any of
the three**: the maintainer cancelled the cup's gate 25 minutes in
(`gate exit=2`), then stopped the first gate under the parallel runner
two minutes in for time (`/tmp/opencode/fa-gate3.log`, `gate exit=2`),
and asked for the continuation to be recorded rather than run; the memo's
"In flight: 27 Dec 2026" section names what that gate must show. Stopping
a gate leaves stray compiles behind (a `grappa build` for `tui.pn`
survived the 15:56 stop and was killed by hand). Separately, the project
was published as `Edior-DB/grappa`: a plain copy of the tree with every
personal path neutralized, one clean root commit `02577ae`, the remote
pruned to `master` and `gh-pages` (`6cf7755`, the book and a landing page
rendered by Jekyll on Pages).

## Session state (26 Dec 2026)

The maintainer committed the async plan to implementation with one
constraint (no direct use of threads) and delegated the open design
questions to the lead. Stage 0 rewrote the plan's premise:
`std.Io.Uring` does not compile on the installed Zig 0.17.1
(`Io/Uring.zig:2405,2528` switch on an `Io.Operation` tag the release
lacks), so by the plan's own gate the design took its fallback shape, a
scheduler of our own over `std.Io.fiber.contextSwitch`. The lead
prototyped it in scratch and kept it as
`probes/async_fiber_runtime.zig`: 64 fibers on guarded 16 MiB stacks
overlap on one OS thread (three 5 ms parks each in 15 ms), a cancelled
fiber unwinds, and a waiter wakes on its target. Two runtime facts the
plan had missed: the collector's `Frame`/`Roots` chains assert
last-in-first-out order, so a parked task's frames need a `pop` that
unlinks anywhere; and the child-read helpers are private to the
runtime, so one `poll(2)` over many children is a core hook. Stack cost
measured: native 1–2 MiB for 500 recursion levels, interpreted close to
the whole default 8 MiB stack (a pre-existing hazard of the main
thread, recorded in the plan's R.6). The bare surface the maintainer
asked for (`job = async work`, `result = await job`) is a six-line
parser clause modelled on `extend`. `plans/fibers-async.md` §R holds
the decisions, the three core changes (approved 26 Dec), the units and
the models. Since 26 Dec the Gemini exclusion is a standing rule in the
workspace `AGENTS.md`, `github-copilot` is unavailable, and the Qwen,
DeepSeek and MiniMax flashes come from OpenCode Go.

Implementation then ran to its first gate and stopped there at the
maintainer's word. U1a, the parser clause for the bare form
(`job = async work`, `result = await job`, modelled on `extend`),
landed as `2b15bbf` — an `opencode-go/qwen3.8-flash` worker in a
scratch clone under an `opencode-go/minimax-m3.1-flash` monitor,
8 minutes, accepted after the lead re-ran its checks: 27 binder tests,
and a program that had answered `nil` twice before printing `1007` and
`2014` in both backends. U1b, the core hooks — `pop` unlinks anywhere,
one `poll(2)` over many children behind `cli.controlled`, `cli.finished`
and `cli.pollMany`, `ProcessPool` using it, fixture `test_multi_poll` —
landed as `f39fff6` — an `abacus/abacusai/Smaug-Flash` worker under an
`opencode-go/qwen3.8-flash` monitor, 7.5 minutes. In acceptance the lead
found and repaired one defect: `pollMany`'s batch bound counted
descriptors, not children, so a mix of one-stream and two-stream
children could write past the 256-entry arrays (no caller could reach
it); the repair carries a regression test that panics without it. The
full gate on `f39fff6` ran green end to end (57 minutes): 27 binder
tests, 30 runtime tests, the interpreter, native, runtime, CLI and
terminal suites, the ncurses pty suite, and the book (49 examples, 24
values, 0 failures). The cup itself (U2) is not started; its complete
launch kit — the worker task text, the monitor brief and the
two-provider review brief — is saved as `plans/fibers-async-u2-task.md`,
and the memo's "In flight" section is the resume point.

## Session state (25 Dec 2026)

The Grappa rename (`plans/language-name.md`) landed and the full gate
is green. Recovery of the 24 Dec evening state: the memo's undiagnosed
combined-smoke failure did not reproduce — re-run with output on
disk, `GRAPPA_TEST_FILTER=cli,cups,bash,site,examples` passed 10
fixtures and `tests/book.py` passed 49 examples / 24 values / 0
failures. The unit committed as `c45d1c4` (binary `build/grappa`,
`Grappa 0.1.0`, `grappa: ` diagnostics, the `grappa_cup_*` ABI
symbols, `GRAPPA_*` environment, grappa fences; the ABI token moved
as planned). The first full gate then failed environmental:
`test_command_dispatch`'s fresh `run-native` compile crossed
`timeout=90` during a foreign compile storm (another session's
saga/ldc2 work, load average 31 on this 12-core box) while the same
program measured 27.9s healthy under the same load. The lead's
hardening decision: compile-bearing subprocess timeouts to 240s —
landed as `aa15fc6` (ten `timeout=90` sites in
`tests/compatibility.py`, `timeout=120` in `tests/book.py`, the
pty-tuned `timeout=8`/`15` values untouched), implemented by an
abacus Smaug-Flash worker in scratch (`/tmp/opencode/tb-a/`,
counts re-verified by the lead) under an abacus Qwen3.8-flash
monitor; the huggingface provider could not serve the first monitor
(bad credentials — do not pick it for foreign sub-agents here). The
gate then ran green end to end (~80 min): 28/28 Zig unit tests, all
29 fixtures, the ncurses pty suite, the book. Leftovers: `AGENTS.md`
stays local (the maintainer's workspace-rules pointer, gitignored per
their decision, 25 Dec).

After the gate, the maintainer reopened the parked continuations
question and asked for a fiber-based async/await plan. The lead
measured Zig 0.17.1's fiber surface (`Io/fiber.zig` is only the raw
switch; `Io.Evented`/`Uring` holds the scheduler; `Io.concurrent` on
`Threaded` is a thread pool) and Grappa's cup/GC/entry facts
(`rt.call` at `runtime.zig:1860` is already on the blessed cup
surface; the GC's explicit Roots chain covers parked frames), then
recorded `plans/fibers-async.md` per the maintainer's decision:
async/await as ONE importable Zig cup — no new runtime surface, no
core entry changes — with Stage 0 probes as the next concrete step
and `plans/concurrency.md` §5 superseded.

## Session state (15 Dec 2026)

The standing library tracks started with **shell objects**, spec-first:
`plans/shell-objects.md` was rewritten as a normative specification
(binding.md style), then all four §12 steps landed, the whole change gated
by green full `make test` runs (28 runtime tests —
including the new path/process unit tests — plus `test_shell_objects` in
both execution modes). **The shell-objects track is complete; the spec is
adopted.**

- **`Path`** (spec §4) — a new `Kind`/payload value. `Path(s)` stores
  string bytes as given and *copies* the bytes of a `Path` argument;
  messages `name`, `parent`, `join`, `normalize`, `resolve` (no base →
  the process cwd via `extern getcwd`); byte equality added to `equal`
  (never equal to a plain string); renders as raw bytes. Adoption at
  `File`, `Directory`, CLI `cwd` (a new `cwdString` helper), and
  `gitStatus`'s `directory`, all via the new `rt.pathText`. Note:
  `join` and `name` are *widened existing builtin arms*, not new
  message names.
- **Handle-relative access** (§5.3–5.4) — `Directory stat(name)` and
  `Directory open(name, mode)` via a transient dirfd (`statx`
  `AT.SYMLINK_NOFOLLOW` / `openat`), the shared mode grammar extracted
  into `rt.fileFlags`, `rt.fileInfo` reused for the record; nothing is
  retained between calls (the fd probe asserts it).
- **`Process`** (§8) — a lazy payload with `/pid` and `/start`;
  `snapshot` builds a named table (`rt.processTable`) and fails
  `no such process` / `process pid was reused`; `Process all` is a new
  `pipeline.Cursor` state over a transient, sorted `/proc` listing that
  skips vanished pids. The listing uses the plain C API (`opendir`) —
  `std.Io.Threaded` would violate tui.md's no-new-threads invariant.
- **Byte-stream adapters** (§9, step 4) — `lines` and `jsonLines` as a
  new borrowing `Lines` cursor state: LF split with one trailing CR
  dropped and an unterminated EOF tail; an 8 MiB shared line limit
  (`line exceeds the byte stream buffer limit`); `jsonLines` decodes
  via `std.json` in `pipeline.zig` (grammar = the command pipeline
  encoder's; `invalid JSON in jsonLines at line {d}`, nesting past 128
  is malformed). Read plumbing: `Endpoint.readInto`/`Child.readInto`
  fill a caller buffer so no unrooted `Bytes` value crosses an
  allocation. Close discards read-ahead and never closes a borrowed
  `File`; command endpoints keep their own EOF-close rules, and
  `/stdin` answers the write-only guard.
- New modules `src/path.zig` + `src/process.zig`: pure helpers with
  their own zig tests, added to **both** `computeAbiToken`'s embed list
  and `main.zig`'s copy list (those two lists must stay identical).
- **The Potion Book** (`BOOK.md`) — an example-driven language guide
  written from the fixtures plus a probe pass; every sample was
  verified against the interpreter (a sub-agent ran each fenced
  block). README links to it as the on-ramp.
- Fixture lessons: `x is Klass` needs contiguous parens (`is(Path)`) —
  a bare class name chains instead of passing; `kind` reports `Number`
  (not `Integer`) for integers; `(expr)` is a tuple, so
  `(row at "pid") kind` asks a 1-tuple — spell it `row at "pid" kind`;
  an uncaught malformed-JSON probe must drain *past* the bad line —
  `take(1)` before it never fails (lazy contract).

## Session state (15 Dec 2026, TUI library views)

The second standing track, also spec-first: `plans/tui-views.md` is a
new adopted specification (companion to `tui.md`'s threading invariant)
and all four milestones landed, gated by a green full
`make test`; `tests/tui_ncurses.py` gained eight
tests (the suite's first `TERM` pinning and SGR assertions).

- **Named keys** — the `KEY_MIN..KEY_MAX` range posts names (`up`,
  `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`,
  `insert`, `delete`, `f{n}`; `KEY_ENTER` posts `\n`) instead of being
  ignored; backspace (`\b`), resize, and the `q`/Ctrl-C/Ctrl-D session
  keys are preserved. Tested in all three execution modes.
- **Styled views** — `TUI view(model)`: a tuple of lines, each a string
  or a tuple of spans (`(text=…, style=…)`); style tokens `bold dim
  underline reverse standout`, a color, `on <color>`. The runtime
  (`runtime.zig`: `ModelWriter`, `parseStyle`, `encodeView`) encodes a
  little-endian record the UI thread (`terminal.zig`: `Reader`,
  `drawStyled`, `resolvePair` with a 64-entry pair cache) decodes;
  colors drop on a colorless terminal (`TERM=vt100` fixture).
- **Selectable tables** — `TUI table((rows=…, columns=…, selected=n))`;
  the lobby's `table` builtin is widened by receiver (`is(recv, .tui)`).
  The UI thread owns the cursor (`Session.cursor/table/table_rows/
  table_header`), navigation posts `Event.select`/`.activate` through
  the `Event` ring (a pending `.select` is superseded in place), and
  `Job.execute` delivers them as `(select=n)`/`(activate=n)` tables to
  the same `on` handler. A table handler is model-driven: it re-publishes
  the table, because `TUI show`/`TUI view` replace the single view and
  end the table.
- **`newterm`** replaces `initscr` (an unknown `TERM` now fails
  `NotATerminal` instead of aborting inside curses); `delscreen` after
  `endwin`. `ncurses.zig` grew colors, attributes (`chtype` is `c_uint`
  on this LP64 install), `newterm`/`delscreen`, and the key constants.
- Lessons: curses puts xterm in application mode, so pty tests must
  drive arrows as `\x1bOA`… (the `\x1b[A` form splits into three keys);
  SGR arrives merged (`\x1b[0;1m` is bold, `\x1b[0;7m` reverse), so
  assert by parameter; text markers need escapes stripped
  (`plain_text`); the header *line* count is 0/1, not the number of
  columns; five Downs from row 0 rest on row 5; and `(x at "k") string`
  is a 1-tuple — spell `x at "k" string`.

## Session state (14 Dec 2026)

Everything below is verified in both execution modes unless noted.

- **P3** — one private `resolve()` in `src/runtime.zig` consumed by
  `rt.send` and `rt.hasMessage` (`plans/message-resolution.md`). Pinned
  changes: `5 ?Answer` true, `5 ?extend` true, CLI queries that `send`
  turns into shell commands (`c ?read`) false.
- **P4/P5 source cups** — `load "x" as y` / `export A, B`, cup
  pre-binding, the `.cup` payload with home-map stack,
  `runBare`/`runCup`/`wrapCup`, first-load rule both orders,
  `test_message_resolution` + `test_cups` fixtures, README section,
  acceptance via `examples/cups/report.pn -- 4 8 15 16 oops 42`
  (`(skipping oops)` / `(mean: 17, spread: 176)`).
- **Compiled cups** (`plans/extension-api.md`, adopted; `plans/cups.md`
  acceptance #3) — one ABI, two producers:
  - Runtime: `rt.abi_token` (comptime Wyhash over the ten embedded
    runtime modules + zig version), `rt.status` + the `Code.external`
    C-ABI callback variant (no Zig error union crosses `dlopen`),
    `rt.makeEnv`, `rt.argValue`, `rt.cupSetLocals`,
    `rt.cupRestrictExports`, `rt.installMethod`, and
    `rt.loadCompiledCup` (raw `std.c.dlopen` `RTLD_LOCAL|RTLD_NOW` —
    `std.DynLib` is unusable: hardcoded lazy loading, collapsed errors;
    token check before init, cup-scope init, path-keyed cache, never
    `dlclose`).
  - Wiring: `potion build-cup foo.pn -o foo.cup` (root unit bound
    `.cup`; generated `potion_cup_abi`/`potion_cup_init`; the loader
    owns the record, init declares binder meta via
    `cupSetLocals`/`cupRestrictExports` and runs `fn_0`);
    `front.Loader.cup` + `SourceLoader.resolveCup` (extensionless names
    prefer a sibling `<name>.cup`; explicit `.cup`/absolute load exactly
    that file) wired into both interpreter loaders, binder check mode
    (opaque libraries are skipped), and the emitter's literal paths.
  - SDK: `examples/extensions/counter.zig` + `driver.pn`.
  - `test_compiled_cups`, both modes: hand-written and source-compiled
    cups, sibling preference over a decoy `.pn`, the P4 acceptance over
    a compiled `stats.cup`, GC churn, and the error cups (ABI mismatch
    `expected <token>, got deadbeef`, missing `potion_cup_abi`, failing
    init).
- **Static `--ext` bundling** (`plans/extension-api.md` §7, now landed):
  repeatable `potion build|run-native|emit … --ext PATH|--ext name=PATH`
  (default name = file stem; missing file exits 1; `run`/`check`/
  `build-cup` reject it). The extension source is staged as
  `ext_{d}.zig` beside the shared runtime copy; generated programs gain
  `const ext_{d} = @import("ext_{d}.zig")` and call
  `rt.entryStatic(init, fn_N, path, &.{ .{ .name = …, .register =
  ext_{d}.potion_ext_register } })` (plain-Zig `Failure!void` — no C-ABI
  shim on this path; `rt.entry` stays byte-identical without `--ext`).
  The extension contract: `pub fn potion_ext_register(ctx: *rt.Context)
  rt.Failure!void`; `counter.zig` serves both routes (its shared
  `register(ctx)` is wrapped by the C-ABI `potion_cup_init` for `.cup`
  builds). Literal loads matching a registry name emit
  `rt.loadStaticCup(ctx, "name")` — precedence: static registry, then
  sibling `.cup`, then sibling `.pn` (generated executables only; the
  interpreter never sees static cups). `test_static_extensions`:
  built-binary + `run-native` tracks, decoy-`.pn` precedence,
  `name=path`, a failing registration surfacing its `ctx.fail` message,
  and emit-substring assertions (~4 compiles, 0 build-lib).
- **Probe-verified mechanics** (header of `plans/extension-api.md`):
  `-dynamic` mandatory for a real ELF; only `export fn` lands in
  `.dynsym`; cups link the same libs as programs (the loader dedups
  `libncursesw` by soname; `Session.cancelled` reads the host object's
  `stopped` field so cancellation crosses the boundary; the duplicated
  terminal module-global is never read by a cup).

The `emit`-fixture assertions pin generated-code shapes; when changing
emitted scaffolding (`entry`, `entryStatic`, closure prologues), re-run
`tests/compatibility.py` before trusting a local build.
