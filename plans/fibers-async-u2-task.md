# Unit U2 task text: the `async` cup (ready to launch)

Task text for unit U2 of `plans/fibers-async.md` (section R.5), written
26 Dec 2026 against the tree at `f39fff6`, where U1a and U1b are landed
and gated. The maintainer paused the implementation there; the next
session resumes here.

Launch kit (standing rules: `AGENTS.md` at the workspace root):

1. `git clone <this repository> /tmp/opencode/fa-u2/tree`, then
   `date > /tmp/opencode/fa-u2/START`.
2. Launch the worker with the text below as its prompt, model
   `opencode-go/deepseek-v4.1-flash`, and the monitor with the brief at
   the end, model `opencode-go/minimax-m3.1-flash`.
3. On delivery, the lead accepts (re-runs the named checks in the clone,
   reviews the diff), then runs the two-provider review (brief at the
   end) before the full `make test`.

---

You are a worker on the Grappa language implementation (a Potion descendant written in Zig, in Grappa). I am the lead session. You implement one exactly specified unit, the `async` cup, in a scratch clone and deliver a patch plus a short report. You never commit.

## Where things are
- Scratch clone (yours to edit): `/tmp/opencode/fa-u2/tree` (a git clone).
- NEVER edit the repository itself (read-only reference at most) — work only in the scratch clone.
- Scratch dir for logs and deliverables: `/tmp/opencode/fa-u2/`.
- Zig 0.17.1 is on PATH as `zig`.
- The plan of record: `plans/fibers-async.md`, section R (read R.2 and R.4 first). The cup authoring guide: `ZIG-CUPS.md`; the worked example: `examples/extensions/counter.zig`. The scheduler this cup embeds was prototyped and measured: `probes/async_fiber_runtime.zig` (its header lists the Zig 0.17.1 traps; copy its entry stub, trampoline, stack allocation and switch code rather than rewriting them).

## Files you own (edit nothing else)
- `examples/extensions/async.zig` (new): the cup.
- `examples/extensions/jobs.pn` (new): a short driver program showing the surface (do NOT name it `async.pn`: the loader would take it for the cup).
- `tests/compatibility.py`: one new fixture `test_async_cup`, nothing else.
If you believe a file under `src/` must change, STOP and report; that is outside this unit.

## What the cup is
One importable Zig cup with no thread and no `Io` implementation. Tasks are fibers on `mmap`ed stacks, entered through `std.Io.fiber.contextSwitch`; the script's own stack is the scheduler's home. The runtime changes it needs are already in the tree: `Frame.pop` and `Roots.pop` unlink anywhere (`src/runtime.zig`), and `cli.controlled`, `cli.finished`, `cli.pollMany` are the child-service helpers (`src/cli.zig`).

## Surface (R.4), with exact diagnostics
The cup defines five globals with `rt.define(ctx, ctx.lobby, name, closure)` and the class `Async`:
- `async(work, args...)`: starts `work` eagerly (queued at once, begun at the first tick, that is, at the script's next `await`) and answers a handle. Fail `async expects a callable` when the first argument is neither a closure nor a bound method.
- `await(x...)`: blocks the script (or parks the calling task) until every argument is settled. One tuple argument means its items. Arguments are handles or controlled `Process` values; anything else fails `await expects a task or a controlled process`. Answers the single result, or a tuple of results in argument order. On a failed task it raises the task's failure again with the same state (message, raised value and flag, site) so `catch` sees the same record; on a cancelled task it fails `task cancelled`. Re-awaiting answers the same result again.
- `cancel(handle)`: requests cancellation. On the script's stack it also runs the scheduler until the task has stopped, so `/done` is true when it answers; inside a task it only sets the request (that task stops at its next await). Fail `cancel expects a task` otherwise. Answers the handle.
- `pause(ms)`: answers a handle that completes after `ms` milliseconds with nil. Fail `pause expects a number of milliseconds` otherwise.
- `Async`: the handle's class. A handle is an instance with fields `done` (boolean, false until the task stopped), `result` (nil until done), `error` (nil, or the diagnostic text of a failed or cancelled task), and two internal fields `id` (integer) and `raise` (the raised value, internal).

Semantics that the fixtures pin: a task that never awaits runs to completion and `cancel` cannot stop it; a failure or cancellation inside a task is not catchable there when it is `error.Cancelled`; the main script never runs tasks while it is not inside an `await`.

## Structure of `async.zig`
Same frame as `counter.zig`: header comment with the two build routes (dynamic `.cup` and static `--ext`), `grappa_cup_abi`, `grappa_cup_init` (C-ABI status), `grappa_ext_register` (plain Zig), a shared `register`. Use the runtime's blessed surface only (`ZIG-CUPS.md`, "The blessed surface", plus the three `cli` helpers above). Cup-owned memory comes from `std.heap.c_allocator` and is never freed; GC-managed values live in `rt.Roots`-rooted slots or in handle fields.

Compile-time guard: `comptime { if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux) @compileError("the async cup supports Linux x86-64 today"); }`.

### The evaluation-bound state (save and restore around every switch)
    const Eval = struct {
        globals: @TypeOf(@as(rt.Context, undefined).globals),
        home: @TypeOf(@as(rt.Context, undefined).home),
        depth: usize,
        line: usize,
        column: usize,
        source: ?[]const u8,
        recording: @TypeOf(@as(rt.Context, undefined).recording),
        load_depth: usize,
        loading: @TypeOf(@as(rt.Context, undefined).loading),
    };
with `saveEval(ctx) Eval` and `restoreEval(ctx, eval) void`. Frames and roots are not swapped: a parked task's stay linked on the runtime's chains (that is what the unlink-anywhere `pop` is for).

### Tasks
    const State = enum { ready, running, parked, done, failed, cancelled };
    const Wait = union(enum) { task: *Task, process: *cli.Invocation };
    const Task = struct {
        ctx: fiber.Context = undefined,   // std.Io.fiber.Context
        map: []align(page) u8 = &.{},     // the whole mapping: guard page, then the stack
        state: State = .ready,
        kind: enum { call, timer } = .call,
        cancel_requested: bool = false,
        deadline: i128 = never,
        values: []rt.Value = &.{},        // heap: [callable, handle, result, raise, args...]
        args_len: usize = 0,
        roots: rt.Roots = .{},            // .values = the slice above; pushed at spawn, popped at publish
        waiting: std.ArrayListUnmanaged(Wait) = .empty, // what a parked task awaits; reset at each park
        saved: Eval = undefined,
        message: []const u8 = "",         // heap copy of the diagnostic
        failure: rt.Failure = error.Runtime,
        raising: bool = false,
        line: usize = 0, column: usize = 0, source: ?[]const u8 = null,
        next: ?*Task = null,              // ready-queue link
    };

### The scheduler (one per process, in cup-owned static storage)
    const Scheduler = struct {
        home: fiber.Context = undefined,
        home_eval: Eval = undefined,
        current: ?*Task = null,                 // the fiber that is running, null on the script's stack
        ready_head: ?*Task = null, ready_tail: ?*Task = null,
        parked: std.ArrayListUnmanaged(*Task) = .empty,
        tasks: std.ArrayListUnmanaged(*Task) = .empty,   // every task; the handle's `id` indexes it
        free_stacks: std.ArrayListUnmanaged([]align(page) u8) = .empty,
        kept: [2]rt.Value = .{ .nil, .nil },    // the Async class, then the sentinel
        roots: rt.Roots = .{},                  // .values = &kept; linked for the process lifetime
        ctx: ?*rt.Context = null,
    };

Stacks: 16 MiB plus one guard page, `posix.mmap(null, stack_bytes + page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .STACK = true, .ANONYMOUS = true }, -1, 0)`, guard made with `std.os.linux.mprotect(map.ptr, page, .{})`; take a stack from `free_stacks` before mapping a new one; never unmap. A new fiber's context is `.{ .rsp = top - 8, .rbp = @intFromPtr(task), .rip = @intFromPtr(&entryStub) }` where `top` is the end of the usable stack. The stub, the `callconv(.c)` trampoline and the switch calls are those of the probe.

### Registration
`register(ctx)`: return at once if `sched.ctx != null`; set `sched.ctx = ctx`; `const env = try rt.makeEnv(ctx, null, 0)`; the sentinel is `try rt.list(ctx)` (a unique object, used as the default of the optional parameters so a supplied nil is distinguishable from an absent argument; `collect` marks parameter defaults); the class is `rt.class(ctx, .nil, ctor)` with `ctor` an external closure with no parameters that sets the five fields on `self` (`rt.setPath`: `done` false, `result` nil, `error` nil, `id` 0, `raise` nil); link `sched.roots`; then `rt.define` the names `Async`, `async`, `await`, `cancel`, `pause`.
Parameters: `async` has `work` (required) and eight optional parameters named `a` to `h`, default sentinel; `await` has the eight optional parameters; `cancel` and `pause` have one required parameter each. Count a call's arguments as the leading parameters whose value is not the sentinel object.

### Spawning (`async`, `pause`)
1. `const task = heap.create(Task)`; fill `values` with `[callable, handle, result, raise, args...]` (nil for `result` and `raise`), `args_len`.
2. The handle: `rt.call(ctx, sched.kept[0], .nil, &.{})` answers the instance; `rt.setPath(ctx, handle, "id", .{ .integer = <index in sched.tasks> })`; append the task to `sched.tasks`; store the handle in `values[1]`.
3. `task.roots = .{ .values = task.values }; task.roots.push(ctx);` and `task.saved = saveEval(ctx)`.
4. Take or map a stack and set the context; `state = .ready`; enqueue. For `pause`, `kind = .timer` and `deadline = now + ms` (ms must be a nonnegative integer or a nonnegative number; negative fails the diagnostic above).

### The fiber body
    fn runBody(task: *Task) void {
        const ctx = sched.ctx.?;
        if (task.cancel_requested) { task.state = .cancelled; return; }
        switch (task.kind) {
            .timer => {
                if (park(task, task.deadline) == .cancelled) { task.state = .cancelled; return; }
                task.state = .done;
            },
            .call => {
                // arguments as rt.Argument values, on this fiber's stack (at most eight)
                const result = rt.call(ctx, task.values[0], .nil, arguments) catch |err| return fail(task, err);
                task.values[2] = result;
                task.state = .done;
            },
        }
    }

`fail(task, err)`: `error.Cancelled` → `state = .cancelled`; `error.OutOfMemory` → `state = .failed`, `message = "out of memory"`; otherwise copy `ctx.message` to heap (it may point into the reused `ctx.message_buffer`), keep `ctx.raise_value` in `values[3]`, `ctx.raising`, the site (`ctx.line`, `ctx.column`, `ctx.source`), the error tag in `failure`, and set `state = .failed`.

The trampoline is `fn entryTrampoline(task: *Task) callconv(.c) void { runBody(task); <switch to home, never returning>; unreachable; }`.

### Switching
    fn park(task: *Task, deadline: i128) Wake {   // only ever called on that task's own fiber
        task.deadline = deadline;
        task.saved = saveEval(ctx);
        task.state = .parked;
        _ = fiber.contextSwitch(&.{ .old = &task.ctx, .new = &sched.home });
        restoreEval(ctx, task.saved);
        return if (task.cancel_requested) .cancelled else .event;
    }

    fn enter(ctx: *rt.Context, task: *Task) rt.Failure!void {   // only on the script's stack
        task.state = .running;
        sched.current = task;
        sched.home_eval = saveEval(ctx);
        restoreEval(ctx, task.saved);
        _ = fiber.contextSwitch(&.{ .old = &sched.home, .new = &task.ctx });
        sched.current = null;
        restoreEval(ctx, sched.home_eval);
        switch (task.state) {
            .parked => try sched.parked.append(heap, task),
            .done, .failed, .cancelled => try publish(ctx, task),
            else => unreachable,
        }
    }

### Publishing (on the script's stack, once)
Set the handle's fields with `rt.setPath`: `done` true; for `done` also `result = values[2]`; for `failed` also `error = rt.copyText(ctx, message)` and `raise = values[3]`; for `cancelled` `error = rt.copyText(ctx, "task cancelled")`. Then `task.roots.pop(ctx)` (the fields now keep the values alive) and push the stack onto `free_stacks`.

### Awaiting (`await`)
`awaitValues(ctx, items: []const rt.Value) rt.Failure!rt.Value`, where `items` is flattened (a single tuple argument becomes its items: `rt.send(ctx, value, "length", null)` then `rt.at(ctx, value, .{ .integer = i })`):
1. Classify each item into a `Wait`: an instance whose type equals the class (`value.object.payload.instance.type` compared by object pointer with `sched.kept[0].object`, then the task by its `id` field through `rt.getPath`) is a task; a value with `cli.controlled(value) != null` is a process; anything else fails the diagnostic above.
2. Loop: if all items are settled, stop. A task is settled when its state is `done`, `failed` or `cancelled`; a process when `cli.finished(invocation)` or `invocation.result != .nil`.
3. Not settled and `sched.current` is null (the script's stack): run `tick(ctx, items)` and loop.
4. Not settled and on a fiber (a task awaiting): store the `Wait`s in `sched.current.?.waiting`, `park(sched.current.?, never)`; if that answers `.cancelled`, return `error.Cancelled`; otherwise loop.
5. Result: for one item, the task's result or `invocation.wait(ctx)`; for several, a tuple built with `rt.list(ctx)` and `rt.push(ctx, out, value)` in order. A failed task raises again: restore `ctx.message`, `ctx.raise_value`, `ctx.raising`, `ctx.source`, `ctx.line`, `ctx.column` from the task and return `error.Runtime` (or `error.Io` when that was the tag); a cancelled task fails `task cancelled`; an uncaught `OutOfMemory` fails `out of memory`.

### The tick (only on the script's stack)
    while (true) {
        try ctx.checkpoint();                       // a TUI cancellation ends the wait; may collect
        while (dequeue()) |task| try enter(ctx, task);
        if (all settled) return;
        const now = nowNs();
        var nearest: i128 = never;
        for each parked task, in place: if its cancel was requested, or its deadline passed, or all of its `waiting` are settled, move it to the ready queue; otherwise nearest = @min(nearest, deadline);
        if (something is ready) continue;
        gather every process awaited by the script's items and by the parked tasks into a stack array of at most 128 `*cli.Invocation` (no duplicates: compare pointers), polling in batches like `cli.pollMany` does;
        const wait_ms: i32 = if (nearest == never) 25 else clamp((nearest - now) / ms, 1, 25);   // a zero wait is a busy loop
        if (processes were gathered) try cli.pollMany(batch, ctx, wait_ms) else _ = posix.poll(&.{}, wait_ms);
    }

`cancel(handle)` on the script's stack sets the request and then runs that same loop until the task is settled.

### What the fixture must not depend on
Wall-clock timing beyond what the existing fixtures already tolerate, and never the scheduler's order among tasks that wake in the same tick.

## Fixture (`tests/compatibility.py`): `test_async_cup`
Put it directly after `test_static_extensions`. Build the cup in the fixture like `test_compiled_cups` does (read it: it stages `src/*.zig` and the cup into a temporary directory and runs `zig build-lib ... -dynamic -lc -lncursesw -ltinfo -O ReleaseSafe -femit-bin=...` with `timeout=240`), copy the driver as `jobs.pn` beside `async.cup` in the fixture directory so the sibling lookup finds it, and check every program below with `invoke("-I", script)` and `invoke("run-native", "-I", script)`; for the static route check the first program with `invoke("run-native", script, "--ext", <async.zig>)` and with `invoke("build", script, "--ext", <async.zig>, "-o", binary)` followed by running the binary, as `test_static_extensions` does. Every program starts with `load "async"`. Derive each expected string from the semantics above and from the printing conventions the neighbouring fixtures pin (strings print bare inside tuples; use `/stdout lines | collect` for a child's output as `test_process_pool` does). Never copy an expected string from a run: if a run disagrees with the specification, STOP and report both.

1. Basics, both spellings, memoized:
       double = (n): n * 2.
       job = async(double, 21)
       before = (job /done, job /result)
       one = await job
       two = await job
       work = (): 7.
       plain = async work
       (before, one, two, job /done, job /result, await plain)
   The handle is not started before the first await: `((false, nil), 42, 42, true, 42, 7)`.
2. Processes and the tuple forms: a task whose body awaits a child that prints `hi`; a second task doubling 5; `await(a, b)` and `await (a, b)` answer `(CommandResult, 10)` in order; `await p` for a child that prints `lo` answers its `CommandResult`, whose `/stdout lines | collect` is `(lo)`.
3. Timers: `nap = (tag, ms): await(pause(ms)). tag.` with `quick = async(nap, "quick", 20)` and `slow = async(nap, "slow", 500)`; after `first = await quick`, `(first, slow /done)` is `(quick, false)`; then `await slow` answers `slow`.
4. Failures cross the task boundary intact: a task whose body divides by zero and one whose body raises the string `bang`; caught with `catch (err): ...`, the first answers `((err /kind string), (err /message string), err /line > 0)` = `(Runtime, division by zero, true)`, the second `err /value string` = `bang`; `(bad /done, bad /error string, loud /error string)` = `(true, division by zero, bang)`.
5. Cancellation: a task awaiting `pause(100000)`; `cancel(job)`; then `(job /done, job /error string, await job catch (err): err /message string)` is `(true, task cancelled, task cancelled)`.
6. Two children from two tasks (the round-robin probe): `pump = (p, text): p /stdin write(text), await(p).` as a two-statement closure; children `read x; echo A$x` and `read x; echo B$x` started with `shell start(Command(sh, ("-c", ...)))`; `ta = async(pump, a, "1\n")`, `tb = async(pump, b, "2\n")`; after both are awaited, `(first /stdout lines | collect, second /stdout lines | collect)` is `((A1), (B2))`.
7. Collections while tasks are parked: `churn = (n)` loops `n` times building `junk = (i, "transient", (i, i), (i, i, i))` and awaiting `pause(1)`; three such tasks with 200 each, awaited together, answer `(200, 200, 200)`.
8. Diagnostics: `async(1)` fails `async expects a callable`; `await(1)` fails `await expects a task or a controlled process`; `cancel(1)` fails `cancel expects a task`; `pause("x")` fails `pause expects a number of milliseconds` (nonzero exit, the text on stderr, as the neighbouring misuse checks do).

The driver `examples/extensions/jobs.pn` is a readable version of programs 1 to 3 with a header comment giving the build and run commands for both routes, like `examples/extensions/driver.pn`.

## Verify, exactly once, in this order
Log to files; never pipe a long run through tail or head.

    cd /tmp/opencode/fa-u2/tree
    make > /tmp/opencode/fa-u2/make.log 2>&1; echo "exit=$?"
    zig test src/runtime.zig -lc > /tmp/opencode/fa-u2/zig-test-runtime.log 2>&1; echo "exit=$?"
    GRAPPA_TEST_FILTER=async_cup ZIG_GLOBAL_CACHE_DIR=$(pwd)/build/zig-global python3 tests/compatibility.py build/grappa > /tmp/opencode/fa-u2/fixtures.log 2>&1; echo "exit=$?"

Expected: the fixture passes in both modes and on the static route. It builds one cup and compiles several native programs; it takes minutes. Do NOT run `make test`, `make test-quick` or the unfiltered suites; the lead runs those.

## Deliver

    cd /tmp/opencode/fa-u2/tree && git add -N examples/extensions/async.zig examples/extensions/jobs.pn && git diff --stat && git diff > /tmp/opencode/fa-u2/code.patch

`git diff --stat` must list exactly `examples/extensions/async.zig`, `examples/extensions/jobs.pn` and `tests/compatibility.py`. Then write `/tmp/opencode/fa-u2/REPORT.md` with exactly these headings:

    Status: DONE | PARTIAL | STOPPED
    Files changed: <list>
    What I did: <short>
    Verification: <each command, its exit code, and the output lines that prove it: the test summary line and the fixture log's lines for test_async_cup>
    Deviations from the task: <none, or exactly what and why>
    Notes for the lead: <anything surprising: a semantics you had to decide, a place where the text was wrong about the code>

## Stop conditions
Report STOPPED or PARTIAL with the evidence; do not improvise.
- A change under `src/` seems necessary.
- A fixture run disagrees with the specification above and two fix attempts do not resolve it.
- Any command runs longer than 20 minutes.
- You find the task text is wrong about the code (say exactly where).

Never commit, never push, never edit outside the owned files, never touch the real tree. Work for at most 4 hours.

---

# Monitor brief (U2)

You are a monitor agent for one worker on the Grappa implementation (a
Zig project). Your only job is to report whether the worker is alive and
making progress, and any possible failure. You change nothing: no builds,
no tests, no edits, no git commands that modify anything.

The worker (a separate agent) edits a scratch clone at
`/tmp/opencode/fa-u2/tree` and must deliver:

- `/tmp/opencode/fa-u2/code.patch` (its patch; must be non-empty), and
- `/tmp/opencode/fa-u2/REPORT.md` (its report, with a `Status:` line).

Expected along the way: the logs `make.log`, `zig-test-runtime.log` and
`fixtures.log` in `/tmp/opencode/fa-u2/`, and edits to
`examples/extensions/async.zig`, `examples/extensions/jobs.pn` and
`tests/compatibility.py` in the clone. Its whole job may take up to four
hours; its last verification step (a fixture run that builds a cup and
compiles several programs) takes several minutes on its own, and a Zig
build may run for minutes without a log growing.

## Procedure

1. First confirm your checks work. Run `ls -la /tmp/opencode/fa-u2
   /tmp/opencode/fa-u2/tree` and `cat /tmp/opencode/fa-u2/START`. The
   directory must exist. This is the known-good check of your artefact
   test; if it fails, say so and stop.
2. Then loop at most 160 times. Each loop: `sleep 90`, then run

       ls -la --time-style=full-iso /tmp/opencode/fa-u2
       ls -la --time-style=full-iso /tmp/opencode/fa-u2/tree/examples/extensions
       ls -la --time-style=full-iso /tmp/opencode/fa-u2/tree/tests/compatibility.py
       pgrep -af 'fa-u2' | head -5
       find /tmp/opencode/fa-u2 -maxdepth 2 -name 'core*'
       cd /tmp/opencode/fa-u2/tree && git status --short

   and, for every log file present in `/tmp/opencode/fa-u2/`, `tail -n 3`
   of it.

3. End with a final report as soon as one of these happens:
   - DELIVERED: both `code.patch` (size above 0 bytes) and `REPORT.md`
     exist. Include the report's `Status:` line and the patch size.
   - STALLED: for 30 minutes there is no change in the owned files, no log
     is growing and no process matches `fa-u2`, while the patch does not
     exist.
   - FLAILING: the same file is rewritten more than twelve times with the
     diff not growing, or per-iteration binaries pile up in the scratch
     directory. Report the evidence; the lead decides.
   - CRASHED: a `core*` file appears, or a log ends with `Segmentation
     fault`, `panic:` or `error:` and no process is running.
   - AMOK: `git status --short` in the clone shows paths other than the
     three owned files and the `build/` directory; or a process is running
     with the working directory or arguments under
     the repository itself (which the
     worker must never edit — all its work stays in the scratch clone).
   - TIMEOUT: 160 loops (about four hours) pass without a delivery.

Each report is a few lines: the time, the status word, and the evidence
(the relevant lines of command output). One short intermediate status
every 10 loops is welcome but not required.

The lead (the integrator) may also run processes elsewhere on this
machine. Activity outside `/tmp/opencode/fa-u2` is never the worker's; do
not report it as the worker's.

---

# Review brief (U2, two reviewers on different foreign providers)

You review one patch; you change nothing and build nothing. The patch is
at `/tmp/opencode/fa-u2/code.patch` (the `async` cup, a Zig extension for
the Grappa language), its specification is the task text above and
`plans/fibers-async.md` section R in the repository, and the scheduler it
embeds was prototyped in `probes/async_fiber_runtime.zig`.

Read the whole patch and the runtime it relies on (`src/runtime.zig`:
`Roots`, `Frame`, `Context`, `call`, `collect`, `Code.run`;
`src/cli_linux.zig`: `Child`, `pollMany`; `src/cli.zig`: `controlled`,
`finished`, `pollMany`). Report defects only in these areas, each with
the file and line, what is wrong, a concrete scenario that triggers it,
and a proposed fix, ranked by severity:

1. Garbage collection: every `rt.Value` the cup holds across a fiber
   switch is reachable through a linked `Roots` node or a handle field
   for as long as it is held; nothing is read after its root is popped.
2. Fiber and stack safety: the entry context, the stack alignment, a
   trampoline that never returns, no switch outside the two allowed
   places, no use of a stack after its task finished, no unmap.
3. The scheduler: every tick terminates or waits (no busy loop), a task
   is never entered twice, a parked task is always on exactly one list,
   the script's own stack is the only one that runs the tick.
4. Cancellation and failure: the evaluation-bound context state is saved
   and restored on every switch in both directions; a failure inside a
   task is captured before anything else can overwrite it and raised again
   with the same state; `error.Cancelled` is never swallowed.
5. The two build routes: the dynamic cup and the static `--ext` route
   register the same names exactly once.

End with a verdict: `CLEAN` (no defect that a program can trigger), or
`DEFECTS` followed by the list. Say explicitly which files you read in
full.
