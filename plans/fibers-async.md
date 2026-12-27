# Fibers for async/await: one importable cup (25 Dec 2026)

Opened by the maintainer
25 Dec — "plan for using the fibers from Zig for async/await in
Grappa, if possible at all" — and reshaped by their decision the same
day: **the library is one cup, written in Zig against the cup API and
imported only on need**, not a core feature behind a build flag. This
document supersedes the surface sketch in `plans/concurrency.md` §5;
the classic-`here` analysis stays in
`reports/original-potion-comparison.md` §4, and `here` keeps failing
`continuations are unavailable` regardless of everything below.

**Revised 26 Dec 2026.** Stage 0 ran and the maintainer committed to
implementation; section R is the plan of record wherever it differs from
§0–§5, and the earlier sections stay as the record of the reasoning.

## R. Revision, 26 Dec 2026: Stage 0 result and implementation plan

The maintainer committed to implementation on 26 Dec with one constraint
— no direct use of threads, if possible — and delegated the §5 decisions
to the lead. Everything below was measured in scratch
(`probes/async_fiber_runtime.zig` is the kept probe); the environment is
a podman container (Ubuntu 26.04, glibc 2.43) on the host's 7.3.9
kernel, with Zig 0.17.1 as the host's Homebrew build through the
`bwrap` wrapper, the cgroup memory limit unset and overcommit heuristic.

### R.1 Stage 0

- **P0-a failed at compile time, so the §2 design over `Io.Uring` is
  not available on this toolchain.** `std/Io/Uring.zig` lines 2405 and
  2528 switch on `Io.Operation.net_accept`, a tag the released
  `Io.Operation` union (`std/Io.zig:246`) does not have; a minimal
  program that calls `Io.Uring.init` fails with exactly those two
  errors. Per the Stage 0 gate in §3 the design takes **Stage 3's
  shape**: a scheduler of our own over the raw `Io.fiber.contextSwitch`.
- **The fallback was prototyped and works**, in ReleaseSafe and in
  Debug: 64 fibers each parking three times for 5 ms finished in 15 ms
  with correct results; a cancelled parked fiber resumed and unwound; a
  fiber waiting on another woke when it finished; a 600-frame deep
  recursion ran on a fiber's own stack between two parks; one OS thread
  at every sample; 64 stacks of 16 MiB cost 1027 MB of address space
  and about 1 MB of memory, both back at baseline after release.
- **P0-b** (`rt.call` on a fiber, across collections) **and P0-c** (two
  children read round-robin from two tasks) **need the real runtime.**
  They are the acceptance probes of units U1b and U2 (R.5).
- **P0-d (cost), measured on `build/grappa`:** a native closure needs
  1–2 MiB of Zig stack for 500 recursion levels (it fails at 1 MiB and
  passes at 2); an interpreted closure needs close to the whole default
  8 MiB main stack near its depth limit (at 8 MiB, depth 425–475 gets
  the `expression evaluation depth exceeded` diagnostic while depth 500
  dies with a segmentation fault; at 16 MiB depth 500 gets the
  diagnostic). **Decision: 16 MiB per task**, twice what the
  interpreter needs for its whole depth range.

### R.2 Design

**One Zig cup**, `async`, per the hand-written route in `ZIG-CUPS.md`,
and no `Io` implementation at all: no io_uring, no `Io.concurrent`, no
thread — the TUI invariant of `plans/tui.md` holds unamended. The §2
surface and its observable semantics stand; what changes is everything
underneath.

- **The scheduler** is a ready queue of fibers on `mmap`ed stacks (16
  MiB plus a guard page, committed only as used, recycled through a
  free list and never unmapped while the program runs) and **one
  wait**: the children's `poll(2)`, its timeout set by the nearest
  timer. The "two multiplexers" risk of §2 is gone. A fiber is entered
  through a `callconv(.naked)` stub that hands the fiber to a
  `callconv(.c)` trampoline; the probe's header lists the 0.17.1 traps
  this pinned.
- **A switch saves and restores what belongs to one evaluation**:
  `ctx.globals` and `ctx.home` (the active globals map), `ctx.depth`,
  the diagnostic site (`line`, `column`, `source`) and the loader state
  (`recording`, `load_depth`, `loading`). Frames and roots stay on the
  runtime's single chains, so `collect` still sees a parked task's
  frames; the task's own values (callable, receiver, arguments, result
  and the handle) are rooted by one `Roots` node in cup-owned memory,
  pushed at creation and popped at completion.
- **The tick** is the only loop that services children while the
  scheduler runs: run ready fibers until none is ready; publish the
  results of finished tasks; wake the waiters whose handle is done,
  whose timer expired or whose cancellation was requested; if nothing
  is ready, wait on the children (at least 1 ms whenever a timer is
  pending — a zero wait is a busy loop); call `ctx.checkpoint()` once
  every pass, so a TUI cancellation ends the wait.
- **Eager start** means queued at once and begun at the first tick,
  that is, at the main script's next `await`. **Cancellation** is a
  request: a parked task resumes with `error.Cancelled`, which
  `catch` does not intercept, so the task unwinds, and `await` on it
  then fails `task cancelled`, which is catchable; a task that never
  awaits runs to completion. **A failure** is captured at the task
  boundary (message, raised value and flag, site) and raised again by
  `await` with the same state, so `catch` sees the record it would
  have seen without the task.

**Three small core changes**, approved by the maintainer on 26 Dec; a
cup cannot make them itself.

1. **Parser** (`src/frontend.zig`): a bare `async` or `await` at the
   head of an expression followed by a name takes that name as its
   argument, exactly as `extend` does. This gives the
   `plans/concurrency.md` §5 surface the maintainer asked for
   (`job = async work`, `result = await job`), and the name is resolved
   in the sender's scope, so locals work, in both backends. Away from
   that position, or before anything but a name, both stay ordinary
   names.
2. **Collector chains** (`src/runtime.zig`): `Frame.pop` and
   `Roots.pop` unlink their node wherever it is on the chain; the top
   stays the fast path. The chains assert last-in-first-out order
   today, and a parked task's frames sit above the main script's.
3. **Child service** (`src/cli_linux.zig`, `src/cli.zig`): one
   `poll(2)` over many children with a caller-chosen timeout, on the
   blessed cup surface; `ProcessPool` uses it too, which replaces its
   sequential 25 ms polls, one per member.

### R.3 The §5 questions, decided

| # | Question | Decision |
| --- | --- | --- |
| 1 | Eager or lazy start | Eager: queued at once, begun at the first tick. |
| 2 | Memoized re-await or single-shot failure | Memoized: one run, the same result again; a failed or cancelled task fails again with the same diagnostic. |
| 3 | `async` inside a TUI session | Allowed; the scheduler runs on the data thread and starts no thread; `ctx.checkpoint()` ends a wait on cancellation. |
| 4 | Ctrl-C and cancellation | Headless Ctrl-C is unchanged: the process dies as in any blocking wait today. `cancel` is a request (R.2). |
| 5 | The cup's name and home | Cup `async` in `examples/extensions/async.zig`, the second worked example; a home of its own waits for a second library cup. |
| 6 | With `ProcessPool` and `shell start` | One loop services a child at a time: the host's blocking loop or the async tick. A blocking runtime call inside a task blocks every fiber — documented semantics, like the unyielding CPU loop. |

Decided besides §5: the scheduler shape and the switch set (R.2), the
16 MiB stack (R.1), the bare-name parser form (R.2, change 1), and
`pause(ms)` for a timer.

### R.4 Surface

```grappa
load "async"
job = async work              # eager; async(work, n) passes arguments
result = await job            # blocks the script until the task is done
both = await (a, b)           # several arguments or one tuple: all, in order
p = shell start("sleep 1; echo hi")
r = await p                   # a Process: its CommandResult
job /done                     # also /result and /error
cancel(job)
t = pause(200)                # a handle that completes after 200 ms
```

- The names are cup globals; `load "async"` without `as` brings them
  into scope. A bare `async` or `await` followed by a name is always
  this form; no such identifiers exist in the corpus.
- Expressions keep the parentheses: `async(work, n)`, `await(f(x))`.
- `/result` and `/error` answer nil until the task is done; `/error` is
  the diagnostic of a failed or cancelled task.

### R.5 Units, models, gates

| Unit | Files | Content | Verification in scratch | Worker | Monitor |
| --- | --- | --- | --- | --- | --- |
| U1a parser | `src/frontend.zig`, `src/binder.zig` | R.2 change 1, with a parser unit test | `zig test src/binder.zig` | `opencode-go/qwen3.8-flash` | `opencode-go/minimax-m3.1-flash` |
| U1b core hooks | `src/runtime.zig`, `src/cli_linux.zig`, `src/cli.zig`, `src/command_pool.zig`, `tests/compatibility.py` | R.2 changes 2 and 3 | `zig test src/runtime.zig -lc`, then `GRAPPA_TEST_FILTER=pool,multi_poll` | `abacus/abacusai/Smaug-Flash` | `opencode-go/qwen3.8-flash` |
| U2 cup | `examples/extensions/async.zig`, a driver, `tests/compatibility.py` (`test_async_cup`) | The scheduler and the R.4 surface, both spellings, both routes | `GRAPPA_TEST_FILTER=async_cup` | `opencode-go/deepseek-v4.1-flash` | `opencode-go/minimax-m3.1-flash` |
| U2 review | none | Two foreign reviewers read the cup patch; the lead reconciles | none | `opencode-go/minimax-m3.1-flash` and `abacus/abacusai/Smaug-Flash` | none |
| U3 book and docs | `BOOK.md`, `ZIG-CUPS.md`, `README.md`, this plan, `NEXT_SESSION.md` | A book section whose every example runs; the records | `python3 tests/book.py`, then `GRAPPA_TEST_FILTER=site` | `opencode-go/qwen3.8-flash` | `opencode-go/minimax-m3.1-flash` |

Order: U1a, then U1b (one build at a time), then U2, its review, then
U3. Each worker verifies once in a scratch clone and delivers
`code.patch`; a monitor watches each worker; the lead accepts — re-runs
the named checks and reviews the diff — and then the gate runs: one
full `make test` for U1a and U1b together, one for U2, one for U3, each
logged to a file and never piped.

**Status (27 Dec 2026, evening).** U2b landed as `a37bcf0` and U2 as
`f11f7c1` (two reviews, all their defects repaired in one pass); the
parallel test runner landed as `457a031`. No full gate has passed for
the three: the maintainer cancelled the cup's gate 25 minutes in and
stopped the runner's first gate two minutes in, and the continuation is
recorded in `NEXT_SESSION.md` ("In flight: 27 Dec 2026"). U3
(the book and the docs) is pending; its brief is held outside the tree
until it lands. Earlier record:

**Status (26 Dec, end of day).** U1a landed as `2b15bbf` and U1b as
`f39fff6` (in acceptance the lead repaired `pollMany`'s batch bound and
added its regression test); their gate ran green. The maintainer paused
the implementation there. U2, its review and U3 are pending; U2's launch
kit — the worker task text, the monitor brief and the review brief — is
`plans/fibers-async-u2-task.md`.

### R.6 Recorded, outside this unit

- The core `wait` of `plans/concurrency.md` P1 is not built; the cup's
  `await` covers the need for importers.
- **Interpreter stack hazard, pre-existing:** interpreted recursion of
  depth 500 dies with a segmentation fault on the default 8 MiB main
  stack while shallower recursion gets the depth diagnostic (R.1). It
  is the main thread's problem, not the cup's, and gets a plan of its
  own.
- The `Io.Uring` route is revisited only when the toolchain carries a
  std in which it compiles. It has a `thread_limit` option, so the
  one-thread constraint would have held there as well.

## 0. Verdict, on measured facts

Possible in both backends, with **no new runtime surface and no CPS
transform of either backend**. The facts, checked against the
installed 0.17.1 std and this tree:

1. Zig's public fiber surface is only the raw switch.
   `std/Io/fiber.zig:1-323` exports `supported`
   (x86_64/aarch64/riscv64), `Context` (`rsp/rbp/rip`), `Switch`, and
   `contextSwitch` — whose all-registers clobber forces the compiler
   to spill everything live at the switch point. No public suspend,
   no stack management, no scheduler.
2. The safe scheduler is reached through public APIs, not its
   internals: `std.Io.Evented` (`std/Io.zig:31-36`) is Uring on
   Linux, Kqueue on BSD, Dispatch on Apple; `Io.Uring.init` is
   public and standalone-constructible; `Io.concurrent` plus
   groups/futures are the task API; the per-fiber stack floor is
   60 MiB (`std/Io/Uring.zig:256`), lazily committed.
   **Superseded 26 Dec:** `Io.Uring` does not compile on 0.17.1 (R.1).
3. `Io.concurrent` on the default `Io.Threaded` is a **thread pool** —
   it would violate the normative threading invariant
   (`plans/tui.md:14-20`: headless is exactly one thread, a TUI
   session exactly two). The cup never touches it: fibers are
   context switches on the calling thread, so the invariant holds
   unamended.
4. A cup can already run Grappa code from Zig: `rt.call`
   (`src/runtime.zig:1860`) is on the blessed surface (`ZIG-CUPS.md`).
   A cup embeds the ABI-tokened runtime copy, so it may also call the
   child-machinery service hooks (`Child.poll`,
   `src/cli_linux.zig:405`). **No SDK additions anywhere in this
   plan.**
5. Both backends load cups identically: dlopen `.cup` for
   `run`/`run-native`, the `--ext` static route for `build` (the cups
   program shipped 14 Dec; `examples/extensions/counter.zig` is the
   worked example).
6. The GC is precise through the explicit `Roots` chain
   (`src/runtime.zig:229-235`, mark/collect `410-450`) and never scans
   machine stacks. Parked eval frames keep their pushed roots linked,
   so `collect` already sees them; the async handle roots its
   callable and arguments as an ordinary heap object. **No per-fiber
   root registry is needed.**
   **Corrected 26 Dec:** the frames do stay linked, but the chains
   assert last-in-first-out order, so `pop` must unlink anywhere (R.2,
   change 2).
7. This box: kernel 7.3.9, `/proc/sys/kernel/io_uring_disabled` = 0,
   Zig 0.17.1 (the brew install is visible at
   `/run/host/var/home/linuxbrew` inside this container; the
   `~/.local/bin/zig` wrapper bwraps it to `/home/linuxbrew`). Grappa
   programs run unsandboxed, so io_uring is a host-kernel question;
   the probes confirm it end to end anyway.
8. Classic `here` is not the target: its live continuations hang
   upstream (comparison report §4) — only the escape/goto idioms ever
   worked. `here` stays a recorded divergence.

## 1. The rejected variant, recorded so it is not relitigated

A core `--evented` flag — `rt.runStatic` constructs `Io.Uring`, the
script rides a fiber, `await` is a park. Rejected 25 Dec: it puts an
experimental scheduler in the default binary's entry chain
(`src/runtime.zig:3183-3227`), needs a per-fiber GC registry the cup
route does not, and makes opt-in a build decision instead of an
import. Cups are the extension mechanism Grappa already shipped; the
maintainer's decision is to use it.

## 2. The design

**One Zig cup**, `async`, written per the hand-written route in
`ZIG-CUPS.md` (embed the runtime sources, export
`grappa_cup_abi`/`grappa_cup_init`, register through `rt.*`):

- `async work` — **eager**: spawn a fiber task whose body is
  `rt.call(ctx, callable, receiver, args)`; answer the handle at
  once. Handles are a cup-registered `Async` kind with `/done`,
  `/result`, `await`, `cancel`.
- `await handle` — from the main script: **cooperative
  service-blocking** — the cup's scheduler tick runs inside the call
  until the handle completes. From a fiber: a true park (switch to
  the scheduler). Observably identical in both cases.
- Re-await is **memoized**: single execution, the same result again.
- A failing callable fails `await` with the callable's diagnostic,
  catchable — the same shape as shell/command failures today.
- Explicit binding only (`job = async work`); no implicit slot
  shadowing (the §5 sketch's wrinkle is dropped).
- The scheduler tick interleaves **two multiplexers**: the cup's
  `Io.Uring` completions and the host's child machinery (Stage 1's
  service hook). This is the plan's chief engineering risk; the
  Stage 0 probes exist to prove it.
  **Superseded 26 Dec:** one wait, the children's `poll(2)` (R.2).
- Yields happen only where the cup drives them: a task's own awaits
  and whatever I/O the cup routes through its Uring. Ordinary
  blocking runtime calls inside a task still block the thread (as
  today); CPU-bound loops never yield. Documented semantics, stated
  in the book chapter verbatim — not a bug to fix.

## 3. Stages and gates

### Stage 0 — probes, no tree changes

Scratch directory only; each probe is a throwaway program or cup.

- **P0-a cup lift-off.** A minimal Zig cup whose init constructs
  `Io.Uring` and runs one `Io.concurrent` task to completion; load it
  from a Grappa program in both modes (`run`, `run-native`); ABI
  token passes; the task result returns.
- **P0-b rt.call on a fiber.** A Grappa closure evaluated via
  `rt.call` on a fiber, with allocation churn while parked, repeated
  across `collect`s — result correct, no GC corruption.
- **P0-c dual-multiplexer tick.** The scheduler tick services the
  host's children (`Child.poll`) alongside Uring completions: two
  children read round-robin from two fibers without the deadlock the
  comparison report records.
- **P0-d cost.** Per-fiber address-space cost at the 60 MiB floor;
  the task count worth documenting in the book.

Gate: all four green on this box, or the design reverts to Stage 3's
shape and the failure is recorded here. **Outcome (26 Dec):** P0-a
failed at compile time; the design reverted to Stage 3's shape (R.1).

### Stage 1 — core: the multi-child `wait` (unchanged)

`plans/concurrency.md` §2 P1, as planned: the cup needs the
non-blocking "service every open child" hook, and the round-robin
deadlock fix benefits everyone. P2 (parallel `flatmap`) is demoted:
it falls out of async handles, so no second core scheduler is built;
if async stalls, P2 may still land alone per its original plan.

### Stage 2 — the cup

| Piece | Where | Notes |
| --- | --- | --- |
| the cup | one new Zig source, staged-built per `ZIG-CUPS.md` | examples/extensions layout; `--ext`-able like `counter.zig` |
| core changes | **none expected** | any that surface come back to this plan first |
| fixture | `test_async_cup` | the `test_compiled_cups` `zig_build` pattern: build in-test, load, both modes, plus the static `--ext` route |
| book | `BOOK.md` chapter | every example runs; the yield-semantics paragraph verbatim |
| docs | `ZIG-CUPS.md`, README row | `async.cup` as the second worked example |
| divergences | none new | `here` stays as recorded |

One full `make test` gate per landed unit; workers are foreign flash
sub-agents with a monitor per the standing protocol; probes and
acceptance run in the lead.

### Stage 3 — a DIY mini-scheduler (parked)

Only if the 60 MiB floor or Linux-only-ness becomes a real constraint:
our own ready queue and 1-4 MiB guard-paged stacks over the raw
`Io.fiber.contextSwitch`, the poll loop as the tick. We would own
overflow safety; do not start without a workload that demands it.

## 4. Toolchain pin

`Io.concurrent`/`Evented` are new in 0.17.x and moving. The cup rides
the existing ABI-token discipline (rebuilt per Grappa version, the
loader diagnosing mismatch); any toolchain bump re-runs the Stage 0
probes before the cup is trusted again. **Moot since 26 Dec:** the cup
uses nothing from `Io.Evented` (R.2).

## 5. Open questions (maintainer decides; the recommendations in §2
stand unless overridden before Stage 2 starts)

All six were decided on 26 Dec; R.3 is the record.

1. Eager vs lazy start (recommended: eager).
2. Memoized re-await vs single-shot failure (recommended: memoized).
3. `async` inside a TUI session — the data thread hosts the scheduler
   (recommended: yes; the invariant holds unamended).
4. Ctrl-C/cancellation semantics through the scheduler; CPU-bound
   fibers stop at their next boundary (needs one design note).
5. The cup's name and home directory (`async`, under
   `examples/extensions/` as today, or a dedicated cup home).
6. The double-service rule with `ProcessPool`/`shell start`: one
   scheduler owns child service per context; the pool stays a
   separate mechanism (one design note).
