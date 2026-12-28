// Async — a hand-written Grappa extension cup (plans/fibers-async.md R.2,
// R.4). Fibers on mmap'ed stacks, switched through std.Io.fiber.contextSwitch;
// the script's own stack is the scheduler's home, and the scheduler runs only
// inside await/cancel and once after the script's last statement
// (`Context.at_end`), never in a thread and never with an Io implementation.
//
// Unfinished tasks run to completion before the script ends; a `pause` that no
// task awaits does not keep it open. A task that failed and was never awaited
// is then reported on stderr and the exit status is 1. A TUI session has no
// such end: there tasks go on only while something awaits.
//
// Two build routes:
//
// 1. Dynamic `.cup` loaded with dlopen. The cup is an ELF shared object
//    exporting two C-ABI symbols: `grappa_cup_abi` (the runtime ABI token)
//    and `grappa_cup_init` (which runs under the loader with the cup's fresh
//    map active). Stage the runtime SDK sources beside this file in a temp
//    dir, then build the shared library (note -dynamic):
//        mkdir build-async
//        cp src/*.zig examples/extensions/async.zig build-async/
//        cd build-async
//        zig build-lib async.zig -dynamic -lc -lncursesw -ltinfo \
//          -O ReleaseSafe -femit-bin=async.cup
//    Stage a copy of the current src/*.zig runtime sources: the cup embeds
//    its own runtime copy and must match the host's ABI token.
//
// 2. Static (--ext) linked into a generated executable. No shared object or
//    ABI token crossing: `grappa build driver.pn --ext async.zig` copies
//    this file beside the generated program, emits `rt.loadStaticCup`, and
//    calls `grappa_ext_register` under a fresh cup scope (single runtime copy,
//    shared Failure!Value errors). Also valid with `run-native` and `emit`.
//
// In both routes registration defines `Async`, `async`, `await`, `cancel`
// and `pause` (default-all exports).

const std = @import("std");
const builtin = @import("builtin");
const rt = @import("runtime.zig");
const cli = @import("cli.zig");
const terminal = @import("terminal.zig");

comptime {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .linux)
        @compileError("the async cup supports Linux x86-64 today");
}

const fiber = std.Io.fiber;
const posix = std.posix;
const heap = std.heap.c_allocator;
const page = std.heap.pageSize();
const stack_bytes: usize = 16 << 20;
const never: i128 = std.math.maxInt(i128);
const ms: i128 = std.time.ns_per_ms;
const max_reports = 20;

pub export fn grappa_cup_abi() c_int {
    return @bitCast(rt.abi_token);
}

pub export fn grappa_cup_init(ctx: *rt.Context) c_int {
    register(ctx) catch |err| return rt.status(err);
    return 0;
}

/// Static (--ext) entry point: plain Zig signature, no C-ABI shim on this path.
pub fn grappa_ext_register(ctx: *rt.Context) rt.Failure!void {
    return register(ctx);
}

const State = enum { ready, running, parked, done, failed, cancelled };
const Wait = union(enum) {
    task: *Task,
    process: *cli.Invocation,
    load: []const u8, // a path another evaluation is loading
};
const Wake = enum { event, cancelled };

/// A failure nobody has awaited, in copies that outlive the task's handle.
const Report = struct {
    message: []const u8,
    source: ?[]const u8,
    line: usize,
    column: usize,
};

/// Where a task's failure stands until an await takes it.
const Unreported = union(enum) {
    none,
    listed: *Report,
    counted, // beyond the first `max_reports`
};

const Task = struct {
    ctx: fiber.Context = undefined, // std.Io.fiber.Context
    map: []align(page) u8 = &.{}, // the whole mapping: guard page, then the stack
    state: State = .ready,
    kind: enum { call, timer } = .call,
    cancel_requested: bool = false,
    deadline: i128 = never,
    values: []rt.Value = &.{}, // heap: [callable, handle, result, raise, args...]
    args_len: usize = 0,
    roots: rt.Roots = .{}, // .values = the slice above; pushed at spawn, popped at publish
    rooted: bool = false, // whether `roots` is on the chain
    waiting: std.ArrayListUnmanaged(Wait) = .empty, // what a parked task awaits; reset at each park
    saved: rt.Evaluation = undefined,
    message: []const u8 = "", // the diagnostic
    owns_message: bool = false, // a heap copy, not a literal
    visited: u64 = 0, // the last `leadsBack` walk that saw this task
    cancelled: bool = false, // this task's own await park answered .cancelled
    raising: bool = false,
    line: usize = 0,
    column: usize = 0,
    source: ?[]const u8 = null,
    next: ?*Task = null, // ready-queue link
    unreported: Unreported = .none,
};

const Scheduler = struct {
    home: fiber.Context = undefined,
    home_eval: rt.Evaluation = undefined,
    current: ?*Task = null, // the fiber that is running, null on the script's stack
    ready_head: ?*Task = null,
    ready_tail: ?*Task = null,
    parked: std.ArrayListUnmanaged(*Task) = .empty,
    free_stacks: std.ArrayListUnmanaged([]align(page) u8) = .empty,
    kept: [2]rt.Value = .{ .nil, .nil }, // the Async class, then the sentinel
    roots: rt.Roots = .{}, // .values = &kept; linked for the process lifetime
    ctx: ?*rt.Context = null,
    walk: u64 = 0,
    evaluations: u64 = 0, // the last number given to a task's evaluation
    reports: std.ArrayListUnmanaged(*Report) = .empty, // in order of failure
    unlisted: usize = 0,
};

var sched: Scheduler = .{};

fn register(ctx: *rt.Context) rt.Failure!void {
    if (sched.ctx != null) return;
    const env = try rt.makeEnv(ctx, null, 0);
    const sentinel = try rt.list(ctx);
    sched.kept[1] = sentinel;
    const ctor = try rt.makeClosure(ctx, .{ .external = handleInit }, env, &.{});
    const class = try rt.class(ctx, .nil, ctor);
    sched.kept[0] = class;
    sched.roots = .{ .values = &sched.kept };
    sched.roots.push(ctx);
    errdefer {
        sched.roots.pop(ctx);
        sched.kept = .{ .nil, .nil };
    }

    const optional_names = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" };

    var async_params: [9]rt.Parameter = undefined;
    async_params[0] = .{ .name = "work", .optional = false, .default = .nil, .type_name = "" };
    for (optional_names, 0..) |name, i| {
        async_params[1 + i] = .{ .name = name, .optional = true, .default = sentinel, .type_name = "" };
    }

    var await_params: [8]rt.Parameter = undefined;
    for (optional_names, 0..) |name, i| {
        await_params[i] = .{ .name = name, .optional = true, .default = sentinel, .type_name = "" };
    }

    const cancel_params = [_]rt.Parameter{.{ .name = "task", .optional = false, .default = .nil, .type_name = "" }};
    const pause_params = [_]rt.Parameter{.{ .name = "ms", .optional = false, .default = .nil, .type_name = "" }};

    try rt.define(ctx, ctx.lobby, "Async", class);
    try rt.define(ctx, ctx.lobby, "async", try rt.makeClosure(ctx, .{ .external = asyncBody }, env, &async_params));
    try rt.define(ctx, ctx.lobby, "await", try rt.makeClosure(ctx, .{ .external = awaitBody }, env, &await_params));
    try rt.define(ctx, ctx.lobby, "cancel", try rt.makeClosure(ctx, .{ .external = cancelBody }, env, &cancel_params));
    try rt.define(ctx, ctx.lobby, "pause", try rt.makeClosure(ctx, .{ .external = pauseBody }, env, &pause_params));
    ctx.load_wait = loadWait;
    ctx.at_end = atEnd;
    sched.ctx = ctx;
}

// ---- Callbacks (C-ABI status, like counter.zig) ----

fn handleInit(ctx: *rt.Context, _: ?*rt.Env, self: *const rt.Value, _: [*]const rt.Value, _: usize, out: *rt.Value) callconv(.c) c_int {
    setHandleFields(ctx, self.*) catch |err| return rt.status(err);
    out.* = self.*;
    return 0;
}

fn setHandleFields(ctx: *rt.Context, handle: rt.Value) rt.Failure!void {
    try rt.setPath(ctx, handle, "done", .{ .boolean = false });
    try rt.setPath(ctx, handle, "result", .nil);
    try rt.setPath(ctx, handle, "error", .nil);
}

fn asyncBody(ctx: *rt.Context, _: ?*rt.Env, _: *const rt.Value, args_ptr: [*]const rt.Value, args_len: usize, out: *rt.Value) callconv(.c) c_int {
    out.* = asyncStart(ctx, args_ptr[0..args_len]) catch |err| return rt.status(err);
    return 0;
}

fn awaitBody(ctx: *rt.Context, _: ?*rt.Env, _: *const rt.Value, args_ptr: [*]const rt.Value, args_len: usize, out: *rt.Value) callconv(.c) c_int {
    out.* = awaitStart(ctx, args_ptr[0..args_len]) catch |err| return rt.status(err);
    return 0;
}

fn cancelBody(ctx: *rt.Context, _: ?*rt.Env, _: *const rt.Value, args_ptr: [*]const rt.Value, args_len: usize, out: *rt.Value) callconv(.c) c_int {
    out.* = cancelTask(ctx, args_ptr[0..args_len]) catch |err| return rt.status(err);
    return 0;
}

fn pauseBody(ctx: *rt.Context, _: ?*rt.Env, _: *const rt.Value, args_ptr: [*]const rt.Value, args_len: usize, out: *rt.Value) callconv(.c) c_int {
    out.* = pauseStart(ctx, args_ptr[0..args_len]) catch |err| return rt.status(err);
    return 0;
}

/// `Context.load_wait`: let the other evaluations run until the one loading
/// this path may be done with it.
fn loadWait(ctx: *rt.Context, path: [*]const u8, len: usize) callconv(.c) c_int {
    waitOn(ctx, &.{.{ .load = path[0..len] }}) catch |err| return rt.status(err);
    return 0;
}

/// `Context.at_end`: finish what the script started, then report what failed
/// with nobody to tell.
fn atEnd(ctx: *rt.Context, path: [*]const u8, len: usize) callconv(.c) c_int {
    tick(ctx, null) catch |err| return rt.status(err);
    reportFailures(ctx, path[0..len]) catch |err| return rt.status(err);
    return 0;
}

// ---- Unreported failures ----

fn record(source: ?[]const u8, line: usize, column: usize, message: []const u8) Unreported {
    if (sched.reports.items.len < max_reports) {
        if (copyReport(source, line, column, message)) |report| return .{ .listed = report } else |_| {}
    }
    sched.unlisted += 1;
    return .counted;
}

fn copyReport(source: ?[]const u8, line: usize, column: usize, message: []const u8) !*Report {
    try sched.reports.ensureUnusedCapacity(heap, 1);
    const report = try heap.create(Report);
    errdefer heap.destroy(report);
    const text = try heap.dupe(u8, message);
    errdefer heap.free(text);
    report.* = .{ .message = text, .source = if (source) |name| try heap.dupe(u8, name) else null, .line = line, .column = column };
    sched.reports.appendAssumeCapacity(report);
    return report;
}

fn freeReport(report: *Report) void {
    heap.free(report.message);
    if (report.source) |name| heap.free(name);
    heap.destroy(report);
}

/// An await has the task's outcome now, so its failure is not ours to report.
fn observe(task: *Task) void {
    switch (task.unreported) {
        .none => {},
        .listed => |report| {
            const index = std.mem.indexOfScalar(*Report, sched.reports.items, report).?;
            _ = sched.reports.orderedRemove(index);
            freeReport(report);
        },
        .counted => sched.unlisted -= 1,
    }
    task.unreported = .none;
}

fn reportFailures(ctx: *rt.Context, path: []const u8) rt.Failure!void {
    if (sched.reports.items.len == 0 and sched.unlisted == 0) return;
    ctx.exit_status = 1;
    for (sched.reports.items) |report| {
        const line = try std.fmt.allocPrint(heap, "{s}:{d}:{d}: {s}\n", .{ report.source orelse path, report.line, report.column, report.message });
        defer heap.free(line);
        try terminal.writeAll(2, line);
    }
    if (sched.unlisted != 0) {
        var buffer: [64]u8 = undefined;
        try terminal.writeAll(2, std.fmt.bufPrint(&buffer, "and {d} more failed tasks\n", .{sched.unlisted}) catch unreachable);
    }
    for (sched.reports.items) |report| freeReport(report);
    sched.reports.clearRetainingCapacity();
    sched.unlisted = 0;
}

// ---- The handle's native part ----

/// The collector reached a handle: its task's values live as long as it does,
/// whatever a script writes into the fields.
fn markTask(ctx: *rt.Context, ptr: *anyopaque) callconv(.c) void {
    const task: *Task = @ptrCast(@alignCast(ptr));
    for (task.values) |value| ctx.mark(value);
    // A task not finished yet goes back into its home.
    if (task.saved.home) |home| ctx.mark(.{ .object = home });
}

/// The handle is gone. Only teardown reaches a task that has not finished (its
/// roots keep the handle alive until then); nothing runs it afterwards.
fn destroyTask(ctx: *rt.Context, ptr: *anyopaque) callconv(.c) void {
    const task: *Task = @ptrCast(@alignCast(ptr));
    if (task.rooted) task.roots.pop(ctx);
    if (task.owns_message) {
        // `await` lends the context this text; do not leave it dangling.
        if (ctx.message.ptr == task.message.ptr) ctx.message = "";
        heap.free(task.message);
    }
    task.waiting.deinit(heap);
    heap.free(task.values);
    heap.destroy(task);
}

// ---- Argument helpers ----

fn countArgs(args: []const rt.Value) usize {
    const sentinel = sched.kept[1];
    var count: usize = 0;
    while (count < args.len) : (count += 1) {
        const value = args[count];
        if (sentinel == .object and value == .object and value.object == sentinel.object) break;
    }
    return count;
}

fn nowNs() i128 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return @as(i128, t.sec) * std.time.ns_per_s + t.nsec;
}

// ---- Spawning ----

fn takeStack(ctx: *rt.Context) rt.Failure![]align(page) u8 {
    if (sched.free_stacks.pop()) |mapping| return mapping;
    const mapping = posix.mmap(
        null,
        stack_bytes + page,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .STACK = true, .ANONYMOUS = true },
        -1,
        0,
    ) catch return ctx.fail("could not allocate a task stack");
    if (std.os.linux.mprotect(mapping.ptr, page, .{}) != 0) {
        posix.munmap(mapping);
        return ctx.fail("could not guard a task stack");
    }
    return mapping;
}

fn enqueue(task: *Task) void {
    task.next = null;
    if (sched.ready_tail) |tail| tail.next = task else sched.ready_head = task;
    sched.ready_tail = task;
}

fn dequeue() ?*Task {
    const task = sched.ready_head orelse return null;
    sched.ready_head = task.next;
    if (sched.ready_head == null) sched.ready_tail = null;
    task.next = null;
    return task;
}

/// `values` are the task's from here, or freed on failure.
fn spawnTask(ctx: *rt.Context, timer: bool, values: []rt.Value, args_len: usize, deadline: i128) rt.Failure!rt.Value {
    errdefer heap.free(values);
    const task = try heap.create(Task);
    errdefer heap.destroy(task);
    task.* = .{
        .kind = if (timer) .timer else .call,
        .deadline = deadline,
        .values = values,
        .args_len = args_len,
    };

    task.roots = .{ .values = task.values };
    task.roots.push(ctx);
    task.rooted = true;
    errdefer task.roots.pop(ctx);
    task.saved = ctx.saveEvaluation().fresh();
    sched.evaluations += 1;
    task.saved.evaluation = sched.evaluations;

    const mapping = try takeStack(ctx);
    task.map = mapping;
    errdefer sched.free_stacks.append(heap, mapping) catch {};

    const handle = try rt.call(ctx, sched.kept[0], .nil, &.{});
    values[1] = handle;
    // The last step that can fail: from here the handle owns the task.
    try rt.setNative(ctx, handle, .{ .ptr = task, .mark = markTask, .destroy = destroyTask });

    const top = @intFromPtr(mapping.ptr) + mapping.len;
    task.ctx = .{ .rsp = top - 8, .rbp = @intFromPtr(task), .rip = @intFromPtr(&entryStub) };
    task.state = .ready;
    enqueue(task);
    return handle;
}

fn asyncStart(ctx: *rt.Context, args: []const rt.Value) rt.Failure!rt.Value {
    const count = countArgs(args);
    if (count == 0) return ctx.fail("async expects a callable");
    const work = args[0];
    if (!rt.is(work, .closure) and !rt.is(work, .bound)) return ctx.fail("async expects a callable");
    const args_len = count - 1;
    const values = try heap.alloc(rt.Value, 4 + args_len);
    values[0] = work;
    values[1] = .nil;
    values[2] = .nil;
    values[3] = .nil;
    @memcpy(values[4..], args[1..count]);
    return spawnTask(ctx, false, values, args_len, never);
}

fn pauseStart(ctx: *rt.Context, args: []const rt.Value) rt.Failure!rt.Value {
    const count = countArgs(args);
    if (count == 0) return ctx.fail("pause expects a number of milliseconds");
    const delay_ns: i128 = switch (args[0]) {
        .integer => |value| if (value < 0)
            return ctx.fail("pause expects a number of milliseconds")
        else
            @as(i128, value) * ms,
        .decimal => |value| blk: {
            if (!(value >= 0) or std.math.isNan(value) or std.math.isInf(value))
                return ctx.fail("pause expects a number of milliseconds");
            const scaled = value * @as(f64, @floatFromInt(ms));
            if (!std.math.isFinite(scaled) or scaled >= @as(f64, @floatFromInt(never)))
                return ctx.fail("pause expects a number of milliseconds");
            break :blk @intFromFloat(scaled);
        },
        else => return ctx.fail("pause expects a number of milliseconds"),
    };
    const now = nowNs();
    const deadline = if (delay_ns > never - now) never - 1 else now + delay_ns;
    const values = try heap.alloc(rt.Value, 4);
    values[0] = .nil;
    values[1] = .nil;
    values[2] = .nil;
    values[3] = .nil;
    return spawnTask(ctx, true, values, 0, deadline);
}

// ---- Fibers ----

fn entryStub() callconv(.naked) void {
    asm volatile (
        \\ movq %%rbp, %%rdi
        \\ subq $8, %%rsp
        \\ callq %[entry:P]
        \\ ud2
        :
        : [entry] "X" (&entryTrampoline),
    );
}

fn entryTrampoline(task: *Task) callconv(.c) void {
    runBody(task);
    _ = fiber.contextSwitch(&.{ .old = &task.ctx, .new = &sched.home });
    unreachable; // a finished fiber is never resumed
}

fn runBody(task: *Task) void {
    const ctx = sched.ctx.?;
    if (task.cancel_requested) {
        task.state = .cancelled;
        return;
    }
    switch (task.kind) {
        .timer => {
            if (park(task, task.deadline) == .cancelled) {
                task.state = .cancelled;
                return;
            }
            task.state = .done;
        },
        .call => {
            var arguments: [8]rt.Argument = undefined;
            for (0..task.args_len) |i| arguments[i] = .{ .value = task.values[4 + i] };
            const result = rt.call(ctx, task.values[0], .nil, arguments[0..task.args_len]) catch {
                fail(task);
                return;
            };
            task.values[2] = result;
            task.state = .done;
        },
    }
}

fn fail(task: *Task) void {
    const ctx = sched.ctx.?;
    // Never trust the tag of an error that crossed from host code on the
    // dynamic route: cancellation is recorded by our own request flag or by
    // the task's await when its park answered .cancelled.
    if (task.cancel_requested or task.cancelled) {
        task.state = .cancelled;
        return;
    }
    if (ctx.message.len == 0) {
        task.message = "task failed";
    } else if (heap.dupe(u8, ctx.message)) |copy| {
        task.message = copy;
        task.owns_message = true;
    } else |_| task.message = "out of memory";
    task.values[3] = ctx.raise_value;
    task.raising = ctx.raising;
    task.line = ctx.line;
    task.column = ctx.column;
    task.source = ctx.source;
    task.state = .failed;
}

fn park(task: *Task, deadline: i128) Wake {
    const ctx = sched.ctx.?;
    task.deadline = deadline;
    task.saved = ctx.saveEvaluation();
    task.state = .parked;
    _ = fiber.contextSwitch(&.{ .old = &task.ctx, .new = &sched.home });
    ctx.restoreEvaluation(task.saved);
    return if (task.cancel_requested) .cancelled else .event;
}

fn enter(ctx: *rt.Context, task: *Task) rt.Failure!void {
    task.state = .running;
    sched.current = task;
    sched.home_eval = ctx.saveEvaluation();
    ctx.restoreEvaluation(task.saved);
    _ = fiber.contextSwitch(&.{ .old = &sched.home, .new = &task.ctx });
    sched.current = null;
    ctx.restoreEvaluation(sched.home_eval);
    switch (task.state) {
        .parked => {
            sched.parked.append(heap, task) catch {
                task.message = "out of memory"; // the task parked, so it owns none yet
                task.state = .failed;
                publish(ctx, task) catch {};
            };
        },
        .done, .failed, .cancelled => try publish(ctx, task),
        else => unreachable,
    }
}

fn publish(ctx: *rt.Context, task: *Task) rt.Failure!void {
    const handle = task.values[1];
    // Nobody is left to use what a cancelled task started.
    if (task.state == .cancelled) cli.stopStarted(ctx, task.saved.evaluation);
    if (task.state == .failed) task.unreported = record(task.source, task.line, task.column, task.message);
    // The callable and its arguments are done with; the result stays.
    task.values[0] = .nil;
    @memset(task.values[4..], .nil);
    try rt.setPath(ctx, handle, "done", .{ .boolean = true });
    switch (task.state) {
        .done => try rt.setPath(ctx, handle, "result", task.values[2]),
        .failed => try rt.setPath(ctx, handle, "error", try rt.copyText(ctx, task.message)),
        .cancelled => try rt.setPath(ctx, handle, "error", try rt.copyText(ctx, "task cancelled")),
        else => unreachable,
    }
    task.roots.pop(ctx);
    task.rooted = false;
    try sched.free_stacks.append(heap, task.map);
}

// ---- Awaiting ----

fn taskOf(value: rt.Value) ?*Task {
    const native = rt.nativeOf(value) orelse return null;
    if (native.destroy != &destroyTask) return null;
    return @ptrCast(@alignCast(native.ptr));
}

fn waitOf(value: rt.Value) ?Wait {
    if (taskOf(value)) |task| return .{ .task = task };
    if (cli.controlled(value)) |invocation| return .{ .process = invocation };
    return null;
}

fn taskSettled(task: *Task) bool {
    return switch (task.state) {
        .done, .failed, .cancelled => true,
        else => false,
    };
}

fn processSettled(invocation: *cli.Invocation) bool {
    return cli.finished(invocation) or invocation.result != .nil;
}

fn waitSettled(wait: Wait) bool {
    return switch (wait) {
        .task => |task| taskSettled(task),
        .process => |invocation| processSettled(invocation),
        .load => |path| !sched.ctx.?.in_flight.contains(path),
    };
}

fn allWaitsSettled(waits: []const Wait) bool {
    for (waits) |wait| if (!waitSettled(wait)) return false;
    return true;
}

/// The parked task that is loading `path`, or null: the script or nobody.
fn loaderOf(path: []const u8) ?*Task {
    for (sched.parked.items) |task| {
        for (task.saved.loading[0..task.saved.load_depth]) |active| {
            if (std.mem.eql(u8, active, path)) return task;
        }
    }
    return null;
}

/// Whether waiting for `waits` is waiting for `current` itself: follow what
/// each awaited task awaits, looking at every task once.
fn leadsBack(waits: []const Wait, current: *Task) rt.Failure!bool {
    var pending: std.ArrayListUnmanaged(Wait) = .empty;
    defer pending.deinit(heap);
    try pending.appendSlice(heap, waits);
    sched.walk += 1;
    while (pending.pop()) |wait| {
        const task = switch (wait) {
            .task => |task| task,
            // The running task's own stack is the live context's, not a saved one.
            .load => |path| if (sched.ctx.?.isLoading(path)) current else loaderOf(path) orelse continue,
            .process => continue,
        };
        if (task == current) return true;
        // A settled, woken or cancelled task is going to run again.
        if (task.visited == sched.walk or task.state != .parked or task.cancel_requested) continue;
        task.visited = sched.walk;
        try pending.appendSlice(heap, task.waiting.items);
    }
    return false;
}

const never_finishes = "await would never finish";

/// Run the scheduler (on the script's stack) or park the running task until
/// `waits` may have settled.
fn waitOn(ctx: *rt.Context, waits: []const Wait) rt.Failure!void {
    const current = sched.current orelse return tick(ctx, waits);
    if (!current.cancel_requested and try leadsBack(waits, current)) return ctx.fail(never_finishes);
    current.waiting.clearRetainingCapacity();
    try current.waiting.appendSlice(heap, waits);
    const wake = park(current, never);
    // The pointers are only good while the awaiting frame holds them.
    current.waiting.clearRetainingCapacity();
    if (wake == .cancelled) {
        current.cancelled = true;
        return error.Cancelled;
    }
}

fn isTuple(value: rt.Value) bool {
    return rt.is(value, .collection) and !value.object.payload.collection.table;
}

fn awaitStart(ctx: *rt.Context, args: []const rt.Value) rt.Failure!rt.Value {
    const count = countArgs(args);
    const given = args[0..count];
    var items: []const rt.Value = given;
    var owned: ?[]rt.Value = null;
    defer if (owned) |slice| heap.free(slice);
    if (count == 1 and isTuple(given[0])) {
        const tuple = given[0];
        const length_value = try rt.send(ctx, tuple, "length", null);
        const len: usize = if (length_value == .integer and length_value.integer > 0)
            @intCast(length_value.integer)
        else
            0;
        if (len != 0) {
            const flat = try heap.alloc(rt.Value, len);
            owned = flat;
            for (0..len) |i| flat[i] = try rt.at(ctx, tuple, .{ .integer = @intCast(i) });
            items = flat;
        } else items = &.{};
    }
    if (items.len == 0) return ctx.fail("await expects a task or a controlled process");
    return awaitValues(ctx, items);
}

fn awaitValues(ctx: *rt.Context, items: []const rt.Value) rt.Failure!rt.Value {
    // `waits` holds raw pointers across parks: rooting the items keeps their
    // processes, and so their invocations, alive.
    var held: rt.Roots = .{ .values = items };
    held.push(ctx);
    defer held.pop(ctx);
    const waits = try heap.alloc(Wait, items.len);
    defer heap.free(waits);
    for (items, 0..) |item, index| {
        waits[index] = waitOf(item) orelse return ctx.fail("await expects a task or a controlled process");
    }
    while (!allWaitsSettled(waits)) try waitOn(ctx, waits);
    for (waits) |wait| switch (wait) {
        .task => |task| observe(task),
        .process, .load => {},
    };
    if (items.len == 1) return resolveWait(ctx, waits[0]);
    const out = try rt.list(ctx);
    var kept = [_]rt.Value{out};
    var roots: rt.Roots = .{ .values = &kept };
    roots.push(ctx);
    defer roots.pop(ctx);
    for (waits) |wait| {
        const result = try resolveWait(ctx, wait);
        try rt.push(ctx, out, result);
    }
    return out;
}

fn resolveWait(ctx: *rt.Context, wait: Wait) rt.Failure!rt.Value {
    return switch (wait) {
        .task => |task| switch (task.state) {
            .done => task.values[2],
            .failed => raiseTask(ctx, task),
            .cancelled => ctx.fail("task cancelled"),
            else => unreachable,
        },
        .process => |invocation| try invocation.wait(ctx),
        .load => unreachable, // only `loadWait` waits for one
    };
}

fn raiseTask(ctx: *rt.Context, task: *Task) rt.Failure!rt.Value {
    ctx.message = task.message;
    ctx.raise_value = task.values[3];
    ctx.raising = task.raising;
    ctx.source = task.source;
    ctx.line = task.line;
    ctx.column = task.column;
    return error.Runtime;
}

fn addUnique(batch: *[128]*cli.Invocation, count: *usize, overflow: *std.ArrayListUnmanaged(*cli.Invocation), invocation: *cli.Invocation) rt.Failure!void {
    if (overflow.items.len != 0) {
        for (overflow.items) |existing| if (existing == invocation) return;
        try overflow.append(heap, invocation);
        return;
    }
    for (batch[0..count.*]) |existing| if (existing == invocation) return;
    if (count.* < batch.len) {
        batch[count.*] = invocation;
        count.* += 1;
        return;
    }
    try overflow.appendSlice(heap, batch[0..count.*]);
    try overflow.append(heap, invocation);
}

/// A parked task other than a bare timer: work the script still owes.
fn unfinished() ?*Task {
    for (sched.parked.items) |task| if (task.kind == .call) return task;
    return null;
}

/// The first deadline among the timers a parked task awaits.
fn awaitedDeadline() i128 {
    var nearest: i128 = never;
    for (sched.parked.items) |task| {
        for (task.waiting.items) |wait| if (wait == .task and !taskSettled(wait.task)) {
            nearest = @min(nearest, wait.task.deadline); // `never` unless a timer
        };
    }
    return nearest;
}

/// Run tasks until `goal` is settled, or with no goal until only timers that
/// nobody awaits are left, on the script's stack.
fn tick(ctx: *rt.Context, goal: ?[]const Wait) rt.Failure!void {
    while (true) {
        try ctx.checkpoint();
        while (dequeue()) |task| try enter(ctx, task);
        if (goal) |waits| {
            if (allWaitsSettled(waits)) return;
        } else if (unfinished() == null) return;
        const now = nowNs();
        var nearest: i128 = never;
        var index: usize = 0;
        while (index < sched.parked.items.len) {
            const task = sched.parked.items[index];
            const expired = task.deadline <= now;
            const waits_ready = task.waiting.items.len != 0 and allWaitsSettled(task.waiting.items);
            if (task.cancel_requested or expired or waits_ready) {
                _ = sched.parked.swapRemove(index);
                task.state = .ready;
                enqueue(task);
                continue;
            }
            if (task.deadline != never) nearest = @min(nearest, task.deadline);
            index += 1;
        }
        if (sched.ready_head != null) continue;
        // At the end a timer nobody awaits is not worth sleeping for.
        if (goal == null) nearest = awaitedDeadline();

        var batch: [128]*cli.Invocation = undefined;
        var process_count: usize = 0;
        var overflow: std.ArrayListUnmanaged(*cli.Invocation) = .empty;
        defer overflow.deinit(heap);
        for (goal orelse &.{}) |wait| switch (wait) {
            .process => |invocation| if (!processSettled(invocation))
                try addUnique(&batch, &process_count, &overflow, invocation),
            .task, .load => {},
        };
        for (sched.parked.items) |task| {
            for (task.waiting.items) |wait| switch (wait) {
                .process => |invocation| if (!processSettled(invocation))
                    try addUnique(&batch, &process_count, &overflow, invocation),
                .task, .load => {},
            };
        }
        const processes: []const *cli.Invocation = if (overflow.items.len != 0) overflow.items else batch[0..process_count];
        // No task can run, no timer or child can wake one: sleeping would be forever.
        if (processes.len == 0 and nearest == never) {
            if (goal != null) return ctx.fail(never_finishes);
            const stuck = unfinished().?.saved;
            _ = record(stuck.source, stuck.line, stuck.column, never_finishes);
            return;
        }
        const wait_ms: i32 = if (nearest == never) 25 else @intCast(@max(@min(@divTrunc(nearest - now, ms), 25), 1));
        if (processes.len != 0) {
            try cli.pollMany(processes, ctx, wait_ms);
        } else {
            _ = posix.poll(&.{}, wait_ms) catch {};
        }
    }
}

// ---- Cancellation ----

fn cancelTask(ctx: *rt.Context, args: []const rt.Value) rt.Failure!rt.Value {
    const count = countArgs(args);
    if (count == 0) return ctx.fail("cancel expects a task");
    const handle = args[0];
    const task = taskOf(handle) orelse return ctx.fail("cancel expects a task");
    task.cancel_requested = true;
    if (sched.current == null) {
        if (!taskSettled(task)) try tick(ctx, &.{.{ .task = task }});
    }
    return handle;
}
