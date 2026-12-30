# Next session

Read this memo fully before editing anything. On 14 Dec 2026 we completed
the whole cups program — **P3 (unified message resolution), P4 (source
cups), P5 (closeout), compiled cups (`build-cup` + the `dlopen` ABI), and
the static `--ext` bundling variant** — every step gated with a green full
`make test`. `plans/` has no remaining cups work.
What is left are the standing library tracks. The session histories now
live in `reports/session-log.md`; this memo keeps state, protocol, and
idioms.

## Start here (state at the end of 31 Dec 2026)

Everything below is committed and pushed; no work is in flight and no worker is
running. The full suite passed on this state: 53 of 53 fixtures, the unit
tests, the terminal and the book, by `book.py` and by `book.pn`. The editors
were tested too, without Vim and VS Code. The sections "In flight"
further down are older records, already settled.

**Next: the cups `json`, `test` and `pty`**, in that order, in
`~/sources/potion/grappa-cups`, not in the core. They are for our own scripts:
Grappa programs that stand beside the Python tests. Each gets a folder with
the source, a README and a `test.pn`, like `text`. Not designed yet; to settle
first, in `plans/`:

- `json`: what a JSON `null`, an object's key order and a large number become;
  what is shared with the core's `jsonLines`.
- `test`: the `check(name, got, want)` that every `test.pn` in the collection
  now writes for itself is the start; how a failed run reports its status (a
  script cannot choose its exit status, see below).
- `pty`: what `tests/tui_ncurses.py` and the REPL fixtures need of a terminal.

A cup and `test.pn` find their files by name: test an installed cup in a copy
of its folder, without renaming `test.pn`.

**Done: the source layout** (`plans/layout.md`). `core/` was `src/`;
executables go to `bin/`, `libgrappa.so` and the compiled cups to `lib/`,
`build/` holds only caches. `GRAPPA_HOME`, or grappa's own location, is the
home (`core/home.zig`). `load` looks there after the program's own folders
(`SourceLoader`), and a compiled cup counts only while its sources are
unchanged. `make` compiles every cup of `cups/`, `ext/` and `core/cups/` into
`lib/` (`core/cups_build.zig`); `make bin/grappa` is the quick build.
`grappa NAME` runs `bin/grappa-NAME`; `grappa site` is the first.

**Done: `grappa install`, `list`, `remove`, `update`** (`plans/install.md`,
README "Installing cups"): `core/install.zig` and `core/install_git.zig`, with
`cups.lock`. `load` also looks in `cups/` of the project and in the user's data
folder. There is no default collection address: `default_address` in
`core/install.zig` is null (TODO); `--address` or `GRAPPA_CUPS` gives one.

**Done: the cups `regex`, `text` and `fs`**, the start of the collection, in
`~/sources/potion/grappa-cups`: a local Git repository without a remote or a licence
file; where to host it is open, but not under Edior-DB. Each has a README and a
`test.pn`.
Positions in `regex` and `text` count characters, as `slice` does. `fs` adds
its messages to `Path` and `Directory` and publishes no names:
`Path "a" copy to "b"`, `Directory temporary (d): ... .`.

**Decided: a named argument always counts**, also past the number of arguments
given, where classic Potion drops it.

**Done, 30 Dec: `pour`** fills named slots in a string:
`"Say :this" pour(this="hello")` (`plans/pour.md`, BOOK chapter 6, fixture
`test_pour`). It is a builtin because a cup's functions cannot take arbitrary
argument names.

**Done, 30 Dec: mixins never collide silently** (`plans/mixins.md`, fixture
`test_mixin_collisions`). `extend` refuses a mixin whose message the class
already answers, unless `Mixin(overrides=(...))` names it; a mixin knows the
classes that took it and checks later definitions against them.

The same rule holds for a cup that adds messages to a built-in kind, and for
`extend relalg` after a mixin (fixture `test_cup_collisions`).

**Done, 30 Dec: `check` warns about a message that nothing answers** (fixture
`test_check_unknown`), also behind a compiled cup, through the source beside it.

**Done, 30 Dec: a message that nothing answers fails** (`Path does not
understand copi`), also an unknown bare name or a cup's private name; a
message to `nil` still answers `nil`. A class takes unknown messages with
`doesNotUnderstand` (`plans/message-resolution.md`, BOOK chapters 3 and 8,
fixtures `test_unanswered` and `test_does_not_understand`).

**Done, 31 Dec: `and`, `or` and `if ((x))` look inside parentheses.** Before,
`(a == 1) or (b == 2)` tested the one-element tuple, which is always true.
Found while porting `tests/book.py`.

**Started: Grappa beside Python for our own scripts.** The Python suite stays
as the independent check; Grappa equivalents grow beside it and become
tutorial material. `tests/book.pn` is the twin of `tests/book.py`
(`make test-book`).

What the port missed in the language: an exit status of the script's choosing
(it raises instead), the script's own path (it reads `/path` of a caught
failure), handling a signal, and a chapter on the `async` cup in the book.
A `run-native` child killed by a signal leaves `/tmp/grappa-scripting.*`.
A `Command` ignores the stream settings of the `CLI` that runs it; the book
says so, but it could take them as defaults.

**Ideas of the maintainer's in the plans, not started:** `grappa project`
(`plans/project.md`), `grappa install --source` (`plans/install.md`).

**Small things left open**

- The REPL's behaviour under Ctrl-Z and `fg`, after an abort signal, and on
  Ctrl-C against a command that ignores it was never tested. The test needs
  the maintainer's approval: it signals a REPL that it starts itself.
- `editors/vscode` was never seen in a running VS Code, only its colours and
  its code were tested. Vim was tested as Neovim 0.13, not Vim 8.
- `build --shared` is Linux only. A `,` or `:` in the path of the folder
  holding `libgrappa.so` is untested and probably breaks the run path.
- `.cup` files made before 30 Dec must be rebuilt (the ABI token changed).
- The API for Zig cups lacks an accessor for the contents of `Bytes`, a way to
  raise an `Io` failure with a long message, and a hook at exit; `fs` works
  around all three (`value.object.payload.bytes` is not API).
- A cup may still replace a builtin silently (`String length`): it has no
  `overrides` to say that it means to (`plans/mixins.md`). Decided 30 Dec: leave
  it until a real cup needs it.
- `grappa install` was not tested over ssh or https, only with `file://` and
  local folders; nor were Git's credential questions.
- A command run as `grappa NAME` inherits the 16 MB stack limit that Zig's
  start-up sets for grappa.
- Ideas offered, not requested: an async chapter in the book, `pause`
  without a stack of its own, `cancel` also ending the tasks a job started,
  a language server and a Tree-sitter grammar.

## Done: 28 Dec 2026

The full gate owed by the 27 Dec units (async cup, bare-load merge,
parallel runner) ran to the end on `f812296` with `JOBS=12`: green, 26
minutes. The "tests to be continued" note below is settled; the rest of
that section is a record.

Landed on top of it:

- **Process cleanup.** A swept controlled `Process` cancels, reaps and
  frees its child; a pool owns only its slots; `Pool.drain` roots its
  results; the async cup roots what it awaits. Children still running
  when a script ends are stopped. Fixture `test_process_sweep`.
- **User mixins.** `Mixin(requires=("a", "b"))`, `extend` through
  `core/mixin.zig`, a class's own methods before `relalg` on instances
  (`plans/mixins.md`, `plans/message-resolution.md` step 1). Fixture
  `test_mixins`.
- **`Main` and `export`.** `Main` is a bind-time constant, true only in
  the file run directly; a program accepts a top-level `export` and then
  pre-binds like a cup. Fixture `test_main`.
- **`grappa check` warning** for `a at k` with a local `k`. Fixture
  `test_check_warnings`.
- `plans/`, `probes/`, `research/` and `reports/` are local notes now:
  ignored and untracked, so public documents must not link to them.

- **Async cup, seven faults repaired.** The handle owns its task through
  an instance's native part (`rt.setNative`), so handles cannot be forged
  and finished tasks are freed; `rt.Evaluation` holds what belongs to one
  task; a process error reaches only who awaits that process; two tasks
  loading one file share the load; a wait that cannot end fails with
  `await would never finish`. `async`/`await` stay ordinary names with
  parser sugar. Fixture `test_async_faults`; `plans/fibers-async.md` R.7.

- **A script finishes its tasks.** Unfinished tasks run to completion
  when the script ends; a failure nobody awaited is reported on stderr
  with exit status 1. A `pause` nobody awaits, a script that failed and a
  TUI session do not run them. Fixture `test_async_end`; R.8.
- **Test runner.** Native programs compile together, then run one at a
  time; each program compiles once a run; hard limits; a table of times;
  `make test-changed`. The interpreted half of every fixture collects at
  every checkpoint (`GRAPPA_GC_STRESS=1`). Full suite with 12 jobs: 14
  minutes, from 29. Of those the 15 serial fixtures take 8: next would be
  to compile their programs during the concurrent phase.
- **`cancel(job)` stops what the task started.** Its running processes end
  with it; those it was given or that finished do not (R.9).

- **`first(...)` and `timeout(ms, job)`.** Handles, so they combine under
  `await`. `first` only watches; `timeout` cancels its job (R.10).

- **`build --shared` and `build-cup --shared`.** A small executable over
  `libgrappa.so`, with every cup a library in `grappa-cups/`; standalone
  `build` stays the default. `core/shared_build.zig` (steps),
  `core/cup_library.zig` (trailer, checks, loading), `core/shared_lib.zig`.
  Fixture `test_shared`. Linux only so far.
- **Editors.** `editors/vscode` and `editors/vim`, plain folders;
  `make test-editors` compares their colours with the lexer. It is not part
  of `make test`.

- **`run-native` compiles only the script** (`core/host.zig`,
  `core/host_api.zig`, `core/hosted/`): the library is loaded into the running
  `grappa`, which is its runtime. A one-line script takes 0.3 s instead of
  15 s. Only C functions and plain data cross, checked at compile time; the
  one exception is the allocator an extension reaches through `ctx.a`. The
  tests' `STANDALONE` table keeps a `build` beside it for each fixture.
- **`Roots.pop` and `Frame.pop` take constant time**, through a back link:
  10,000 tasks awaiting each other take 0.5 s.

- **The REPL** (`core/repl.zig`, `core/line_editor.zig`, `core/show.zig`):
  each entry binds as a `session` unit whose root scope already holds the
  earlier names, and runs in one `Env` that grows between entries. An
  `else` on a line of its own comes too late: write `. else:`. Not checked:
  Ctrl-Z and `fg`, the terminal after an abort, Ctrl-C against a command
  that ignores it.

Open for the cup: a `pause` without its own stack, a book chapter. A failed direct `p wait` is not recorded
on the process, as an awaited one is. The full
suite takes 10 minutes with 10 jobs (14 before `run-native` changed).

Testing: `build` costs about 15 s, `run-native` 0.3 s or more and the
interpreter 2 ms. Give every probe a hard limit, count compiles, and run
the full suite once per push (see the testing protocol below).

Open: user mixins on built-in kinds or single instances, an `each`
pipeline sink, a byte-aware GC threshold and a bound on the `eval` cache.
U3 (the async docs), the `gh-pages` regeneration and the static site are
unchanged.

## In flight: 27 Dec 2026

The cup's full gate was **cancelled by the maintainer** at 15:18, 25
minutes in, to make room for the parallel test runner; it is not to be
repeated by hand. The gate reached the end of the unit tests and part of
the fixture suite (log `/tmp/opencode/fa-gate2.log`, `gate exit=2`,
`make: *** [Makefile:19: test] Terminated`).

**The tests to be continued (27 Dec, 15:56).** The first gate under the
parallel runner was stopped by the maintainer two minutes in, for time;
it is **not** to be repeated from the start by hand either. Log
`/tmp/opencode/fa-gate3.log`, `gate exit=2`,
`make: *** [Makefile:21: test] Terminated`; it had passed 27 binder and
31 runtime tests and was in the fixture suite's parallel group. The
verification owed by `a37bcf0`, `f11f7c1` and `457a031` is one full
`make test JOBS=4` (about 25-35 minutes by the runner's own smokes),
which must reach the end: the fixture summary line `fixtures: 19 in 4
jobs, 12 one at a time`, the terminal suite and the book (49 examples,
24 values, 0 failures). Two things to watch: `test_multi_poll` is the
natural candidate to move onto the serial list if it flakes under
four-way load, and a stopped gate leaves stray compiles behind (the
15:56 stop left a `grappa build` compiling `tui.pn`; it was killed by
hand), so after any interruption check `ps` for `grappa run-native`,
`grappa build` and `zig build-exe /tmp/grappa` before trusting the
machine. **The first full gate after
T1 lands is the verification for `a37bcf0`, `f11f7c1` and T1 together.**

Landed today in Grappa (each accepted by the lead after
re-running its named checks in the worker's clone):

- `a37bcf0` — **U2b, bare loads of compiled cups merge**: `rt.mergeCup`
  publishes what a send to the cup answers, skips names inherited from
  the start-up seed unchanged, and is called by both backends' bare
  loaders only; fixture `test_bare_cup_load` covers the dynamic bare,
  dynamic aliased (nothing merged) and static routes. Worker
  `opencode-go/qwen3.8-flash` under `opencode-go/minimax-m3.1-flash`.
- `f11f7c1` — **U2, the async cup**: `core/cups/async.zig`
  (a scheduler over `Io.fiber.contextSwitch`, one thread, 16 MiB guarded
  stacks), `examples/extensions/jobs.pn`, and `test_async_cup` with eight
  programs. Two independent reviews (`opencode-go/minimax-m3.1-flash` and
  `abacus/abacusai/Smaug-Flash`) found six and eight defects; the worker
  `opencode-go/deepseek-v4.1-flash` repaired all of them in one pass: no
  error tag that crossed `dlopen` is compared or stored, the program-map
  mirror is gone, registration and spawn are atomic, roots are pushed
  before the first call, a parked task is never lost, an empty `await`
  fails instead of parking, two per-call slices are freed. Decision kept:
  a task cancelled before it starts never runs.

In progress: **T1, the parallel test runner** (`GRAPPA_TEST_JOBS`,
`JOBS ?= 4`, the twelve timing-sensitive fixtures serial, a per-worker
temporary root and Zig cache; `JOBS=1` restores today's gate). The
maintainer's go-ahead stands for one test run using several cores; the
rule against two builds at once still governs separate workers. Worker
`opencode-go/qwen3.8-flash` under `opencode-go/minimax-m3.1-flash`.
Landed as `457a031`; its first full gate was stopped two minutes in (see
the tests-to-be-continued note above).

**Published separately (27 Dec):** `Edior-DB/grappa` now holds Grappa as
a fork of `perl11/potion`: `master` is one clean root commit of the
Grappa tree at `5359034` with every personal path removed
(`02577ae`), and `gh-pages` is the book and a landing page (`6cf7755`);
21 branches and 11 tags were pruned. The snapshot predates the cup, so
the cup, the docs unit (U3) and T1 must be carried into `Grappa` and
`gh-pages` regenerated once they land.

## In flight: async/await (26 Dec 2026)

**Update, 27 Dec 2026 (evening):** U2b and U2 landed and are unverified
by a full gate, which the maintainer cancelled part-way; the parallel
test runner (T1) is in progress and its first full gate covers them. See
"In flight: 27 Dec 2026" below. The rest of this section is the 26 Dec
record.

The maintainer committed the plan to implementation on 26 Dec, then
stopped after its first gate. **U1a and U1b are landed and gated green;
U2, the cup itself, is not started.** `plans/fibers-async.md` §R is the
plan of record.

Landed, each by a foreign flash worker in a scratch clone and accepted
only after the lead re-ran the named checks and reviewed the diff:

- `2b15bbf` — **U1a, the parser clause**: a bare `async` or `await` at
  the head of an expression followed by a name takes that name as its
  argument, as `extend` does (`job = async work`, `result = await
  job`), and the name resolves in the sender's scope. Worker
  `opencode-go/qwen3.8-flash`, monitor `opencode-go/minimax-m3.1-flash`,
  8 minutes.
- `f39fff6` — **U1b, the core hooks**: `Frame.pop` and `Roots.pop`
  unlink anywhere, so a parked task's frames stay linked for the
  collector while the script unwinds past them; one `poll(2)` over many
  children (`cli_linux.pollMany`) behind the blessed `cli.controlled`,
  `cli.finished` and `cli.pollMany`; `ProcessPool` uses it (one 25 ms
  wait per pass instead of one per member); fixture `test_multi_poll`.
  Worker `abacus/abacusai/Smaug-Flash`, monitor `opencode-go/qwen3.8-flash`,
  7.5 minutes. **The lead repaired one defect in acceptance:** the batch
  bound counted descriptors instead of children, so a mix of one-stream
  and two-stream children could write past the 256-entry arrays (no
  caller could reach it); the repair carries a regression test that
  panics without it.

The gate ran green end to end on `f39fff6` (57 minutes): 27 binder
tests, 30 runtime tests, the interpreter, native, runtime, CLI and
terminal suites, the ncurses pty suite, and the book (49 examples, 24
values, 0 failures).

**To resume:** U2's complete launch kit is saved as
`plans/fibers-async-u2-task.md` — the worker's task text with the
scheduler structure and eight fixture programs, the monitor brief and
the two-provider review brief, written against `f39fff6`. Then U3 (book
and docs; it also puts `cli.controlled`, `cli.finished` and
`cli.pollMany` on the blessed-surface lists in `ZIG-CUPS.md` and
`plans/extension-api.md`), with one full `make test` each.

Standing notes from 26 Dec: OpenCode Go is `opencode-go` in the model
list and appears only past the first 100 entries, so search by name
(`qwen3.8-flash`, `deepseek-v4.1-flash`, `minimax-m3.1-flash`); Gemini
is excluded on every provider and `github-copilot` is unavailable
(workspace `AGENTS.md`). The workers' and monitors' reports live in
`/tmp/opencode/fa-u1a/` and `/tmp/opencode/fa-u1b/` and are ephemeral.

## Done: the Grappa rename (25 Dec 2026)

The language rename (`plans/language-name.md`) is **complete —
committed `c45d1c4` and gated green**. The 24 Dec evening unit (the
worker patch, the integrator follow-ups, and the `GRAPPA_TEST_FILTER`
comma-list change) is exactly what landed; no rollback was needed, and
the old `/tmp/opencode/gr-a/code.patch` backup died with the tmp it
lived in (moot once committed).

How the lost smoke resolved: re-run with output kept on disk (never
piped), the combined filter `cli,cups,bash,site,examples` passed 10
fixtures and `tests/book.py` passed (49 grappa examples, 24 named
values, 0 failures) — the 24 Dec failure did not reproduce and almost
certainly ran against the mid-rename binary or the stopped filter
loop's contention. Nothing needed fixing.

The gate took two tries, both recorded in the plan. The first full
`make test` timed out in `test_command_dispatch` when a foreign
compile storm (another session's saga/ldc2 work, load average 31 on
this 12-core box) stalled a fresh `run-native` compile past
`timeout=90`; the same program measured 27.9s healthy under the same
load, so the lead hardened the harness — `aa15fc6` raises the
compile-bearing subprocess timeouts to 240s (ten `timeout=90` sites
in `tests/compatibility.py`, `timeout=120` in `tests/book.py`, the
pty-tuned `timeout=8`/`15` values untouched), implemented by a
Smaug-Flash worker on abacus under a Qwen3.8-flash monitor, patch
reviewed and re-verified in the lead. The gate then ran green end to
end (~80 min): 28/28 Zig unit tests, all 29 fixtures, the ncurses pty
suite, the book.

Standing notes from this session: the huggingface provider cannot
serve sub-agents here (bad credentials — do not pick it for foreign
workers); `AGENTS.md` (the workspace standing-rules pointer) stays local —
gitignored per the maintainer's decision, 25 Dec; the timeout-bump worker and
monitor reports live in `/tmp/opencode/tb-a/` and are ephemeral.

## 0. Next up: the standing library tracks

- [x] **Process unification** (`plans/process-unification.md`) — DECIDED
      24 Dec, COMPLETE 24 Dec. **Step 1 (the runtime merge)**: the
      `.process` payload carries pid, start, and an optional controlled
      `cli.Invocation`; `CommandInvocation` is a global alias of the
      `Process` class; both variants render `<process {pid}>`; on an
      observed process the field reads (`/stdin`, `/stdout`, `/stderr`,
      `/result`) answer `nil` while `wait`, `cancel`, `close` fail
      `process is not controlled`; `job /process` answers the job
      itself. **Step 2 (the pool rename)**: `ProcessPool(n)` with
      `CommandPool` as a global alias, `a pool holds processes`,
      `<process pool N>`, `test_process_pool` with an alias case. The
      book and shell-objects rows landed alongside (steps 1-2), so the
      plan's step 3 is absorbed and the track is done. Both steps were
      implemented by flash sub-agents under a monitor, per the standing
      protocol; the integrator's fixture sweep includes everything
      pinning book-derived numbers (`test_site_generator` caught a
      stale 47 after the book grew to 49 examples).
- [x] **Language rename to Grappa** (`plans/language-name.md`) —
      complete 25 Dec: committed `c45d1c4`, gated green after
      `aa15fc6` raised the compile-bearing harness timeouts to 240s
      (the first gate stalled on a foreign compile storm; see "Done"
      above). No language of that name exists (the collisions are a
      C++ research runtime, a Python assertion library, a Java parser
      library, a graph-parsing tool — none in this domain).
- [x] **`class` → `Class`** (`plans/class-keyword.md`) — complete 19 Dec:
      the keyword is `Class` at all six frontend sites, lowercase `class`
      is an ordinary identifier (`(class="x")` is a named table), a
      parentless class is the `Class` kind's own object so `x is(Class)`
      answers true, and a class is an instance of `Class` whose parent is
      `VTable`. `Pair Class (l, r):` now fails `expected ':' to start a
      block` instead of reading the parentheses as a call. Fixtures:
      `test_class_key`, `test_class_inheritance`, both modes. The markup
      cup keeps `Attrs` only for computed keys. Recorded as divergence
      b11 in `reports/original-potion-comparison.md`.
- [ ] **Static site** (`plans/site.md`) — in progress 18 Dec, postponed
      by the maintainer with the generator ready. The plan
      is adopted: a GitHub Pages project site, text only, landing page
      plus the book as HTML, examples verified at build time, and the
      generated `docs/` editable in Publii. The generator is Potion
      itself (`site/generate.pn`), with cups first and Zig builtins only
      when a cup proves the need. Landed: `site/cups/scan.pn`
      (Index/Split/Replace/Count/Starts/Trim) and `site/cups/markup.pn`
      (Markaby-style elements that return markup; blocks may print
      through a capture CLI), pinned by `test_site`. Then
      `site/generate.pn` (chapters, front matter, example counts, a
      rendered page), `make site`/`site-preview`, and the Pages workflow
      (`.github/workflows/pages.yml`), all landed and green; fixtures
      `test_site_generator` and `test_binding_regressions`. Next: the
      chapter bodies as HTML and the Publii theme.
- [x] **TUI library views** (`plans/tui.md`, `plans/tui-views.md`) —
      complete 15 Dec: selectable table, function keys, `newterm`
      startup, and colors, all landed and green against the pty suite.
- [x] **Shell objects** (`plans/shell-objects.md`) — complete 15 Dec:
      spec-first pass, then §12 steps 1–4 all landed and green
      (`Path`, handle-relative `open`/`stat`, `Process`, and the §9
      `lines`/`jsonLines` borrowing adapters).
- [x] **Bash context refinements** — complete 15 Dec: `shell exit [n]`
      ends the receiver's context (status `n`); `shell read name…` reads
      from the receiver's stdin policy and exports the names (EOF → status
      1, context unchanged); cancellation reaps the process tree
      (`cli_linux.zig` `stopDescendants`: SIGSTOP the child, kill every
      `/proc` descendant, then kill and reap the child — deliberately not
      a process-group kill, which would break inherited-terminal stdin);
      `exec` documented (per-call; redirections cannot persist). Fixtures:
      `test_bash_exit_read`, `test_grandchild_reaping`, both modes. Still
      open per `plans/cli.md`: variables/functions are not inspectable
      from Potion, and a truly persistent shell would need a long-lived
      Bash process per receiver.
- [x] **Deferred features round** — complete 16 Dec: the `csv` adapter
      (RFC-4180 subset, `plans/shell-objects.md` §9.5) and `/process` on
      live `CommandInvocation`s (`plans/cli.md` item 3; identity-stable,
      deliberately absent from reaped results). Fixture:
      `test_csv_and_process`, both modes.
- [x] **Original-Potion comparison** — complete 16 Dec
      (`reports/original-potion-comparison.md`): the original builds
      cleanly; the suite passes with `ORIGINAL_POTION` set; a
      65-snippet differential found 24 divergences, categorized as
      **6 candidate bugs** (structural tuple equality, table field
      order, `String at`, table `delete`, numeric `<=>`, non-boolean
      `sort` comparators), 10 documented incompatibilities, 6
      original-only gaps, and several harness artifacts — including that
      the original's own `-B`/`-X` backends disagree and its lexer
      poisons a file after one syntax error.
- [x] **Continuations / async** — **the cup is done (28 Dec, see above);
      only its documentation, U3, is open. The older record:** **paused by the maintainer on 26 Dec
      after the first gate: U1a and U1b are landed, the cup (U2) is not
      started; see "In flight" above and `plans/fibers-async.md` §R.**
      The 25 Dec plan, kept for context: async/await as ONE importable Zig cup
      (the `ZIG-CUPS.md` program — `rt.call` is already blessed), the
      scheduler inside the cup over a self-constructed `Io.Uring` and
      the public `Io.concurrent` task API, main-script `await` as
      cooperative service-blocking, fiber `await` as a park, and the
      multi-child `wait` (concurrency.md P1) as the one core
      prerequisite. The 24 Dec readiness check (`plans/concurrency.md`
      §5) stands as the record of why the default-on route was
      rejected. Next concrete step: the Stage 0 probes. The earlier
      analysis, kept for context:
      the original's `here` is full call/cc over its own VM stack and is
      half-working upstream (re-entry hangs, x86-only, its own `compile.c`
      guards against "possible stack overwrites by callcc"); the entire
      classic corpus uses it twice. Matching it here would require
      CPS-transforming BOTH backends — the native emitter lowers closures
      to compiled Zig functions on the real call stack, so there is
      nothing to capture. Zig's std offers no fibers, by design.
      The demonstrable concurrency gaps are narrower: round-robin reads
      of several interactive children can deadlock, and `flatmap` over
      commands is sequential. Both are fillable WITHOUT continuations as
      await-points at statement boundaries over the existing poll loop
      (`Child.step` already services all streams single-threadedly) —
      a multi-job `wait`/`all` primitive that works identically in both
      backends. Options kept open: await-points (no continuations),
      compat-only escape/goto subset, or full CPS async (language-scale
      rewrite). Decide with a concrete workload in view; until then,
      `here` keeps failing `continuations are unavailable` and the
      research stays in the comparison report's §4. **Reopened 25 Dec** —
      the plan is recorded in `plans/fibers-async.md` and the Stage 0
      probes are the first concrete step; treat everything beyond the
      probes as unpromised until the maintainer commits to Stage 1+.
- [x] **Compatibility remediation** — complete 16 Dec: a1 (collection
      `==` stays identity) and a2 (table key order stays insertion) are
      FROZEN as documented incompatibilities; a3 (`String at` answers
      nil — and `first`/`last` follow, as in classic), a4 (table
      `delete` answers nil), a5 (`cmp` is the classic −1/0/1 spaceship
      message; `<=>` keeps its difference semantics — note `cmp` was
      never an operator, only a message without a builtin), and a6
      (non-boolean `sort` comparators fail `sort: invalid cmp type`)
      all landed. Two classic accidents were deliberately not copied
      (its `sort(1)` segfault; its tagged-bit mixed-type `cmp`).
      Fixtures: `test_compat_delete_at`, `test_compat_cmp_sort`, both
      modes. Plan and rationale: `plans/compat-remediation.md`.

All three standing tracks (TUI library views, shell objects, Bash context
refinements) are now complete; `plans/` holds no open milestones beyond the
documented follow-ups.

No cups work remains; `plans/extension-api.md` phase 2 is landed and its
§8 ABI-v2 sketch stays trigger-gated (only if cross-toolchain cups
become a real requirement).

## Sub-agent protocol (maintainer's standing instruction, 16 Dec 2026)

When launching working sub-agents, **also launch one monitor agent** whose
only job is to report on the workers: whether each is alive and making
progress, and any possible failure — a crashed build, a test that will
not pass, a session wedged on a lost tool result. Lessons that motivated
this, from 15–16 Dec:

- A worker can look alive while flailing: the a6/a5 remediation agent
  rebuilt 17+ times over 2h40m with a net diff of zero lines outside one
  file, editing a lexer that needed no change. Signals of that state:
  repeated rebuilds with no patch produced, per-iteration binaries
  piling up in the scratch directory, and edits that are reverted. A
  monitor watching the scratch directory would have caught it in
  minutes; the maintainer had to ask.
- Give workers isolated scratch copies and have them deliver patches,
  not publish — except that a worker's "full suite in scratch" is
  usually redundant when a real-tree gate follows: three 40-minute
  reruns (cwd artifacts, a missing `examples/`) bought nothing.
- Never run two gates at once (they rebuild the same binary and share
  the Zig cache — that produced a phantom run-native failure), and
  never publish into the tree while a gate runs.
- After a server restart the harness loses background-shell records;
  the processes keep running and their output stays readable through
  `/proc/<pid>/fd/1` until the writer exits.
- Prefer `make test-quick` (interpreter-only) and
  `GRAPPA_TEST_FILTER=<substring>` (one fixture, ~40 s; comma-separated
  parts for a one-invocation smoke) while iterating — but follow the
  testing protocol below, not layer upon layer of the same runs.
- `pkill -f` with a pattern that appears in your own command line kills
  your own shell; match with a bracketed first letter (`[r]m-a43`).

## Testing protocol (maintainer's standing instruction, 24 Dec 2026)

Adopted after the Grappa rename exposed triple-layered redundancy (the
worker's scratch runs, then the integrator re-running the same eight
filters sequentially, then a full gate that re-ran all of it — the
maintainer stopped it). Three layers become one:

1. **The worker verifies once, in its scratch copy** — its filtered set,
   its probes, its build. That layer exists and is not repeated.
2. **The integrator's smoke is ONE invocation.** `GRAPPA_TEST_FILTER`
   takes comma-separated parts (`cli,cups,bash,site,examples`), so the
   smoke over everything the integrator hand-edited beyond the worker's
   patch is a single suite run, plus `tests/book.py` when the book
   changed. Never re-run the worker's verified set wholesale on the real
   tree.
3. **The full `make test` runs ONCE before a push** (maintainer, 28 Dec
   2026; until then it ran once per landed unit). It covers every commit
   since the last push. A commit needs only the checks its change
   affects: `make test-changed`, or a `GRAPPA_TEST_FILTER` list.
   A change to the core also runs the `test.pn` of each cup in
   `grappa-cups`, the repository for cups that are not part of the core.
   Programs get those through `grappa install`, compiled: try that route too.
4. **A failure does not restart the suite.** Fix it, rerun the failing
   fixture and what the fix affects, and push. Only a fix in the shared
   core (`runtime`, `interpreter`, `frontend`, `binder`, `main`) that
   changes behavior beyond the failing case earns a second full run.
5. **Refactoring, documents and tests never trigger a full run** by
   themselves; the affected checks do.

Two mechanics that cost us output twice:

- **Never pipe a long test run through `tail`.** On interruption or
  timeout the pipe swallows everything and the traceback is lost — the
  1-hour gate timeout and the rename smoke both lost their evidence
  that way. Redirect to a log file (`> /tmp/opencode/<name>.log 2>&1`)
  and tail the file afterwards.
- **The monitor's stop-condition check must be verified.** The rename
  monitor reported "code.patch never appeared" while the patch sat in
  place since 21:21 — its check was broken, so it burned its whole
  100-minute window — and it attributed the integrator's real-tree test
  processes to the worker ("worker is running suites in the original
  repo"). Future monitors are told: the integrator also runs processes
  in the real tree, and real-tree activity is never the worker's; and
  their artifact check is confirmed once against a known-good listing.
- The integrator's filtered-fixture list must cover every fixture that
  pins a book-derived number, not only the files the code worker touched:
  the 24 Dec merge added two book examples, `test_site_generator`'s
  hand-pinned 47 became 49, and only the full gate caught it. The pin now
  derives its count from the book.
- Every feature brief must name `BOOK.md` alongside the plan docs: the
  `csv`/`/process` round landed with its specs amended but no book text,
  and the gap surfaced only on review. The book's rule is that every
  example runs — verify a new example before writing it down.
- A cup cannot be instrumented: `std.debug.print` inside a cup is not
  visible through `load`, so debugging a cup means a copy in a program
  file. And repeated rebuild-and-probe loops burned an hour on the
  `class`-keyword question on 18 Dec; the fixture now records today's
  behavior (`test_class_key`) and the fix stays a separate decision.
- `bin/grappa` is rebuilt by `make` only when `core/*.zig` is newer; a
  probe that runs after `make` reports "Nothing to be done" is running
  the previous binary. Check `ls -la bin/grappa` before concluding.

Two lessons from the 26 Dec units:

- **Task texts state bounds as code, not prose.** "Batches of 128
  children" was read as a descriptor count; the lead's review caught an
  overflow the fixtures could not reach. Give the worker the exact
  expression where a bound matters, and when repairing, add the
  regression test that fails without the fix.
- **Exactness is what makes flash workers cheap.** Both delivered in
  under ten minutes on task texts that carried the code and the expected
  outputs, and both monitors confirmed delivery in under one loop each.

## Language idioms that keep biting (read before writing fixtures)

- `(expr)` is always a tuple. Render identity checks as `(a == b) at 0`,
  and render style as `value /field string`, not `(value /field) string`.
- A spaced identifier after a message chains; only literals are consumed
  as bare arguments. Computed arguments need contiguous parens:
  `raise(r)`, not `raise r`.
- Path syntax (`/code`) does not resolve named-table fields — use
  `at "code"` or call syntax.
- The conversion builtins are `number`, `integer`, `decimal` — there is
  no `int`, and `number("oops")` returns nil rather than failing.
- Statements after a block-closing `.` on the same line change the parse —
  keep block terminators on their own lines in tests.
- `TUI show` coalesces: publish once per callback with the final view.
- Verify probe results on **both** a file and `-e`, and never conclude
  from a single spelling — most false alarms are probe-method artifacts.
- `grappa check` on a cup file alone binds it as a program (`export` is
  accepted, scopes pre-bind, `Main` is true); check its importer to bind it
  as a cup. `export is only valid in a loaded file/cup` now means `eval`.
- `async name` and `await name` are parser forms only at the head of an
  expression (the `extend` clause): two spaced words after a receiver go
  through the command probe, so `x await job` is a command send of
  `await` to `x`, and away from that position both words stay ordinary
  names. Expressions take the call spelling: `async(work, n)`,
  `await(f(x))`, `await (a, b)`.
