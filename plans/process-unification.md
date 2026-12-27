# Process unification (decided 24 Dec 2026)

**Status: step 1 (the runtime merge) landed 24 Dec 2026** — the
`.process` payload holds pid/start plus an optional controlled
`cli.Invocation`, the `.invocation` payload is gone, `CommandInvocation`
is a global alias of the `Process` class, both variants render
`<process {pid}>`, and on an observed process the four field reads
(`/stdin`, `/stdout`, `/stderr`, `/result`) answer `nil` (absent
fields, per the language's total reads) while the actions (`wait`,
`cancel`, `close`) fail `process is not controlled`. Fixtures
`test_csv_and_process` re-pinned; BOOK §13/§15/§20 and
shell-objects §8 rewritten to match. Steps 2 (pool rename) and 3
(book/spec rows beyond the above) remain; §20's `CommandPool` row
waits for step 2.

**Status: step 2 (the pool rename) landed 24 Dec 2026** — `Kind.CommandPool`
is `Kind.ProcessPool`, so the auto-created class and the pool's kind are
named `ProcessPool`; `CommandPool` is a global alias pointing at that class
in `Context.init` (the `CommandInvocation` pattern), so `CommandPool(n)`
still constructs a pool and both names answer `is` for each other. The
pool's misuse message is `a pool holds processes`, the other pool
diagnostics say `… expects a process pool`, and a pool renders
`<process pool {d}>`. Fixture `test_command_pool` is `test_process_pool`
with an alias case added; BOOK §20 carries the `ProcessPool(n)` row. The
file stays `src/command_pool.zig` — the language surface is the contract.
Step 3 (book/spec rows beyond the above) remains.

Decision: **`Process` is the single handle for an OS process** — one
value, two variants. `Process(pid)` observes (as today); a process
started by a CLI controls (streams, wait, cancel, result). The observer
and the invocation were always the same OS process; this makes them the
same value. `CommandInvocation` survives as an alias for the controlled
variant within the CLI context. The pool is renamed `ProcessPool`.

## 1. Semantics

| | observed (`Process(pid)`) | controlled (`cli start(Command…)`) |
| --- | --- | --- |
| `/pid`, `/start` | yes | yes |
| `snapshot`, `Process all` | yes | yes |
| `/stdin`, `/stdout`, `/stderr` | fails `process is not controlled` | yes |
| `wait`, `cancel`, `/result` | fails `process is not controlled` | yes |
| reaped | fails `no such process` / `pid was reused` | `/result` keeps the record |

`job /process` becomes identity — the job **is** the process — and is
kept during transition, answering the job itself. Only children can be
controlled, so the controlled variant exists solely through a CLI
receiver.

## 2. Seams

| File | Change |
| --- | --- |
| `src/runtime.zig` | `Kind.CommandInvocation` merges into `Kind.Process`; the payload holds pid/start plus an optional `cli.Invocation`; `CommandInvocation` stays a global alias value pointing at the same class, so `x is(CommandInvocation)` keeps answering true |
| `src/cli.zig` | `launch` builds a Process (controlled) instead of an invocation object; `cli.Invocation` stays as the internal struct |
| `src/command_pool.zig` | renamed `ProcessPool` semantics; `CommandPool` remains a global alias class for the transition |
| `src/runtime.zig` builtin table | `wait`/`cancel`/`/result`/`/stdin`/`/stdout`/`/stderr` accept a Process, guarded by the controlled check; `spawn`/`next`/`drain`/`running` likewise |
| `tests/compatibility.py` | `test_command_pool` → `test_process_pool` (same cases, new spelling); `test_csv_and_process`, `test_cli_streaming`, `test_bash_exit_read`, `test_grandchild_reaping`, `test_cli_pipelines` re-pinned where they name the kind or `/process` |
| `BOOK.md` | §13: `Process` is the handle, observed or controlled; §15: `start` answers a Process; §20 rows |
| `plans/shell-objects.md` §8 | "Process never controls anything" becomes the variant rule above |

The payload change moves the ABI token; cups rebuild with the host, as
always.

## 3. Order

1. Runtime merge + alias, fixtures re-pinned, gate.
2. Pool rename + alias, `test_process_pool`, gate.
3. Book and shell-objects spec rows, gate (book harness included).

Nothing here starts a thread; the pool's scheduler is untouched.
