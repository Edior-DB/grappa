# Concurrency plan: processes only (19 Dec 2026)

Planning only; nothing here is implemented. Revised the same day as the
first draft: **multiprocessing only**, until a TUI session may run more
than two threads. Threads, fibers, coroutines and generators are out of
scope; if a deferred chain is ever needed, it is Twisted's model, built
on the existing poll loop, not a language feature.

Superseded decisions, recorded so they are not relitigated: T1
(shared-nothing threads) and T2 (shared heap) are dropped from this plan;
`std.Io.concurrent` and `Io.Group` stay unused for script concurrency.

## 1. The constraints we already have

- **`plans/tui.md` §"Threading invariant" is normative.** Headless is
  exactly one thread; a TUI session is exactly two (UI and data); only
  copied values cross; nothing may start a thread on its own. Process
  work never changes this.
- **Processes are already here**: `shell start`, `CommandInvocation`,
  `Child.step` services several children single-threadedly, and
  `Process` reads `/proc`. The comparison report records two real gaps:
  round-robin reads of several interactive children can deadlock, and
  `flatmap` over commands is sequential.
- **Continuations stay parked** (maintainer's 16 Dec lean). Nothing here
  needs them.

## 2. The three steps

### P1 — a multi-child `wait`

One primitive that services every open child through the existing poll
loop until each is done or the caller stops, returning results in
completion order. This is the await-point the memo already identified as
fillable without continuations, and it fixes the round-robin deadlock.

Shape: `wait(child… )` and `wait(children, limit)` where `children` is a
tuple of `CommandInvocation`s; the result is a tuple of
`CommandResult`s in completion order, with `/pid` still readable on each.
A child that fails to start fails the wait with its diagnostic.

### P2 — parallel `flatmap` and `filter` over commands

`rows | flatmap((row): shell start … .)` today runs sequentially. The
same bounded scheduler as P1 runs the blocks' children concurrently and
emits results as they complete, with a `limit` argument (default: one,
preserving today's behaviour) and the same ordering rules as P1.

### P3 — `CommandPool` → landed 24 Dec as `ProcessPool`

One thread services a pool of controlled processes; nothing here starts
a thread. Landed as `ProcessPool(n)` with `spawn(process)`,
`next(timeout)`, `drain`, `running`, and `CommandPool` as a global alias
(`test_process_pool`). P1 and P2 remain.

A first-class pool for fan-out that outlives one pipeline: `spawn`,
`next` (completion order), `close`, `count`, `/result`. Backed by the
same scheduler; the pool is a `Kind` with a payload, closed on scope
exit or explicitly, and reaped with `stopDescendants` on cancellation.

## 3. What each step needs

| Step | Runtime change | Invariant change | Fixture |
| --- | --- | --- | --- |
| P1 | poll loop over children | none | `test_multi_wait` |
| P2 | bounded scheduler in `pipeline.zig` | none | `test_parallel_flatmap` |
| P3 | new `Kind`/payload, `cli.zig` | none | `test_command_pool` |

All three keep the one-thread invariant: the script thread polls, the
children are processes, and nothing but copied results crosses.

## 4. Order and gates

P1, then P2, then P3, each gated by `make test`, each with its fixture in
both execution modes. P2 builds on P1's scheduler; P3 wraps it.

## 5. Deferred chains, sketched: `async` and `await` as receivers

**Superseded 25 Dec 2026:** the surface questions below are answered,
and the decision recorded, in `plans/fibers-async.md` — async/await as
ONE importable Zig cup over the public fiber APIs, `rt.call` already
blessed, no core entry changes. The readiness check that follows
stays as the record of why the default-on route was rejected.

Recorded 19 Dec 2026 as an idea to weigh, not adopted. This section is
about the surface only — what a program looks like. The questions the
surface raises cannot be answered until the internals are decided, so
they are listed here for that later step, not answered here.

### What it would look like

```grappa
job = async work
result = await job
```

`async name` keeps a handle named after the callable and answers it, so
the handle can be held, passed, and awaited later; `await handle` runs
it and answers its result. `async(name)` and `await(handle)` are the
computed spellings. A bare word after either is a message, as it is
after every receiver.

### Questions deferred to the internals

- Is a handle single-shot, or may it be awaited twice?
- Does `await` on a callable that was never started run it?
- What does a failing callable look like at `await` — a failure the
  program can `catch`, or a failed handle?
- Does the slot the name creates shadow the callable, so `await work`
  needs no intermediate handle?

### Zig fiber readiness (checked 24 Dec 2026)

The maintainer's condition: async/await depends on the Zig library being
ready for fiber invocation. Checked against the installed 0.17.1 std:

- `std.Io.fiber` provides the primitive — `contextSwitch` on
  x86_64/aarch64/riscv64 — and nothing public beyond it. There is no
  general "suspend this fiber" API.
- `std.Io.concurrent(io, fn, args)` is the public task API. On the
  **default** `Io.Threaded` it dispatches to a **thread pool** (its own
  docs: calls increase the pool); fibers appear only with `Io.Uring`,
  the Linux evented implementation, where tasks run as fibers on a stack
  pool.
- `std.process.Init.io` hands a program the Threaded default. Using
  fibers means constructing `std.Io.Uring` ourselves in `main` — and
  `Uring` is Linux-only (BSD is Kqueue, macOS Dispatch).
- An `Io.concurrent` task yields only at `Io` call boundaries, so a
  Grappa callable would yield only while doing I/O; CPU-bound work never
  yields.

Verdict: **not ready** for a default-on feature. Viable as an
opt-in Linux build later: `main` constructs `Uring`, the interpreter
runs the script as one task, and `await` becomes an `Io` boundary.
Until then the surface sketch above stays a sketch.


## 6. Open questions

- Does `wait` return completion order or argument order, and is there an
  argument for both?
- What is the default `limit` for P2 — one (today's behaviour) or the
  child count?
- Does `CommandPool` own its children's stdin, or does each
  `CommandInvocation` keep its own?
- Cancellation: does Ctrl-C in a TUI cancel the pool, or only the data
  thread?
