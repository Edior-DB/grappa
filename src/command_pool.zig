//! Multiprocessing: a bounded pool of child commands serviced on one thread
//! (plans/concurrency.md P3). Nothing here starts a thread; the script's
//! thread polls every member through `Child.step`, the same loop a single
//! invocation uses, so the TUI threading invariant holds.

const std = @import("std");
const rt = @import("runtime.zig");
const cli = @import("cli.zig");
const os = @import("cli_linux.zig");

const Failure = rt.Failure;

/// One running member of a pool.
pub const Slot = struct {
    invocation: rt.Value,
    done: bool = false,
};

/// A pool of invocations, filled by `add` and drained by `next`. The pool
/// owns the slots, not the children: closing a pool cancels whatever still
/// runs, and a member that finished keeps its result readable.
pub const Pool = struct {
    slots: std.ArrayList(Slot) = .empty,
    limit: usize,

    pub fn init(limit: usize) Pool {
        return .{ .limit = if (limit == 0) 1 else limit };
    }

    pub fn deinit(pool: *Pool, ctx: *rt.Context) void {
        pool.close(ctx);
        pool.slots.deinit(ctx.a);
    }

    /// Add an invocation unless the pool is full. A full pool answers false
    /// and leaves the invocation to the caller.
    pub fn add(pool: *Pool, ctx: *rt.Context, invocation: rt.Value) Failure!bool {
        if (!rt.is(invocation, .process)) return ctx.fail("a pool holds processes");
        if (pool.running() >= pool.limit) return false;
        try pool.slots.append(ctx.a, .{ .invocation = invocation });
        return true;
    }

    pub fn running(pool: *Pool) usize {
        var count: usize = 0;
        for (pool.slots.items) |slot| if (!slot.done) {
            count += 1;
        };
        return count;
    }

    pub fn runningConst(pool: *const Pool) usize {
        var count: usize = 0;
        for (pool.slots.items) |slot| if (!slot.done) {
            count += 1;
        };
        return count;
    }

    pub fn empty(pool: *Pool) bool {
        return pool.running() == 0;
    }

    /// Service every running member until one finishes, and answer its
    /// `CommandResult`. Answers nil when the pool holds nothing that can
    /// finish. Each pass polls every member once, so several interactive
    /// children advance together instead of blocking one another.
    pub fn next(pool: *Pool, ctx: *rt.Context) Failure!rt.Value {
        return pool.waitFor(ctx, null);
    }

    /// `next` with an optional deadline in milliseconds; the bounded wait
    /// answers nil when the deadline passes with nothing finished.
    pub fn waitFor(pool: *Pool, ctx: *rt.Context, timeout_ms: ?u64) Failure!rt.Value {
        const start = try os.probeDeadline(ctx) - 5000;
        var waits: usize = 0;
        while (true) {
            var any = false;
            for (pool.slots.items) |*slot| {
                if (slot.done) continue;
                any = true;
                const invocation = cli.controlled(slot.invocation) orelse continue;
                if (invocation.result != .nil) {
                    slot.done = true;
                    return invocation.result;
                }
                // A member whose child has reaped and closed every stream is
                // finished; `wait` then collects its result without blocking.
                if (cli.finished(invocation)) {
                    const result = try invocation.wait(ctx);
                    slot.done = true;
                    return result;
                }
            }
            if (!any) return .nil;
            // Service every running member in one poll(2): the first batch
            // waits, the later batches do not, and a pass with nothing to
            // service still waits so the loop does not spin.
            var cursor: usize = 0;
            var first = true;
            while (cursor < pool.slots.items.len) {
                var children: [128]*os.Child = undefined;
                var count: usize = 0;
                while (cursor < pool.slots.items.len and count < children.len) : (cursor += 1) {
                    const slot = pool.slots.items[cursor];
                    if (slot.done) continue;
                    const invocation = cli.controlled(slot.invocation) orelse continue;
                    if (cli.finished(invocation)) continue;
                    children[count] = &invocation.child;
                    count += 1;
                }
                if (count == 0 and !first) continue;
                try os.pollMany(children[0..count], ctx, if (first) 25 else 0);
                first = false;
            }
            waits += 1;
            if (timeout_ms) |limit| {
                const spent = (try os.probeDeadline(ctx) - 5000) - start;
                if (spent >= @as(i64, @intCast(limit))) return .nil;
            }
        }
    }

    /// Drain every running member in completion order.
    pub fn drain(pool: *Pool, ctx: *rt.Context) Failure!rt.Value {
        const out = try rt.list(ctx);
        while (true) {
            const result = try pool.waitFor(ctx, 5000);
            if (result == .nil) break;
            try rt.push(ctx, out, result);
        }
        return out;
    }

    /// Cancel whatever still runs.
    pub fn close(pool: *Pool, ctx: *rt.Context) void {
        for (pool.slots.items) |*slot| {
            if (slot.done) continue;
            // The collector may already have destroyed a member's object, so
            // the tag is checked before the payload is read.
            if (slot.invocation == .object and rt.is(slot.invocation, .process)) {
                if (slot.invocation.object.payload.process.controlled) |controlled| controlled.cancel(ctx.a);
            }
            slot.done = true;
        }
    }
};
