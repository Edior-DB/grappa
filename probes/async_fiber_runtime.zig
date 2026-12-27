// Async fiber runtime probe — the Stage 0 evidence for
// plans/fibers-async.md (26 Dec 2026).
//
// std.Io.Uring does not compile on Zig 0.17.1 (Io/Uring.zig switches on an
// Io.Operation tag the release lacks), so the async cup rides a scheduler of
// its own over the raw std.Io.fiber.contextSwitch. This program is that
// scheduler in miniature, on one OS thread: it starts 64 fibers on mmap'ed
// stacks with a guard page, parks each three times on a timer, resumes a
// cancelled fiber, wakes a fiber that waits on another, and runs a deep
// recursion on a fiber's own stack. The OS thread count is read at every
// sample and must stay 1.
//
// Run from the repository root with Zig installed (ReleaseSafe, the project's
// build mode; the first line is the expected output, the rest is measurement):
//
//   probe_dir=$(mktemp -d)
//   zig build-exe probes/async_fiber_runtime.zig -lc -O ReleaseSafe \
//       --cache-dir "$probe_dir/cache" --global-cache-dir "$probe_dir/global" \
//       -femit-bin="$probe_dir/async_fiber_runtime"
//   "$probe_dir/async_fiber_runtime"
//
// Expected first line:
//   fibers=64 slices=3 ok=true cancelled=true waiter=true threads=1 PROBE OK
//
// What the probe pinned for the cup's task text (all were real failures
// on the way here):
//   * the fiber entry trampoline is callconv(.c): a function with the
//     default convention does not receive its argument in rdi, and the
//     first switch faults with a general-protection exception;
//   * mmap needs .ANONYMOUS = true, or the kernel answers EBADF and
//     std.posix.mmap turns it into a panic;
//   * std.posix has no mprotect, open, close or clock_gettime in 0.17.1:
//     use std.os.linux.mprotect, std.c.open/read/close and
//     std.c.clock_gettime(.MONOTONIC), the runtime's own idioms;
//   * std.posix.munmap panics on EINVAL and ENOMEM and refuses a range in
//     the middle of a merged mapping — keep the whole mapping in a field
//     and release exactly that.

const std = @import("std");
const fiber = std.Io.fiber;
const posix = std.posix;
const assert = std.debug.assert;

const page = std.heap.pageSize();
const stack_bytes: usize = 16 << 20;
const never: i128 = std.math.maxInt(i128);
const ms = std.time.ns_per_ms;

fn nowNs() i128 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return @as(i128, t.sec) * std.time.ns_per_s + t.nsec;
}

fn procKb(comptime name: []const u8, buf: []u8) usize {
    const fd = std.c.open("/proc/self/status", .{ .ACCMODE = .RDONLY });
    if (fd < 0) return 0;
    defer _ = std.c.close(fd);
    const n = std.c.read(fd, buf.ptr, buf.len);
    if (n <= 0) return 0;
    var it = std.mem.splitScalar(u8, buf[0..@intCast(n)], '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, name)) {
            const colon = std.mem.indexOfScalar(u8, line, ':').?;
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \tkB"), 10) catch 0;
        }
    }
    return 0;
}

const Sample = struct { threads: usize, vm_mb: usize, rss_mb: usize };

fn sample() Sample {
    var buf: [8192]u8 = undefined;
    return .{ .threads = procKb("Threads", &buf), .vm_mb = procKb("VmSize", &buf) / 1024, .rss_mb = procKb("VmRSS", &buf) / 1024 };
}

const Wake = enum { timer, event, cancelled };

const Fiber = struct {
    ctx: fiber.Context = undefined,
    map: []align(page) u8 = &.{}, // the whole mapping: guard page, then the usable stack
    stack: []align(page) u8 = &.{}, // usable region; the guard page sits just below
    body: *const fn (*Fiber) void,
    state: enum { ready, running, parked, done } = .ready,
    cancel_requested: bool = false,
    deadline: i128 = never,
    target: ?*Fiber = null,
    next: ?*Fiber = null,
    sched: *Scheduler = undefined,
    // probe payload
    id: u32 = 0,
    result: u64 = 0,
    wakes: u32 = 0,

    /// Suspend until the deadline (ns) passes, `target` completes, or a
    /// cancellation arrives. Returns the reason the fiber was resumed.
    fn park(f: *Fiber, deadline: i128, target: ?*Fiber) Wake {
        f.deadline = deadline;
        f.target = target;
        f.state = .parked;
        const s = f.sched;
        _ = fiber.contextSwitch(&.{ .old = &f.ctx, .new = &s.home });
        return if (f.cancel_requested) .cancelled else if (target != null) .event else .timer;
    }

    fn release(f: *Fiber) void {
        posix.munmap(f.map);
    }
};

const Scheduler = struct {
    home: fiber.Context = undefined,
    current: ?*Fiber = null,
    ready_head: ?*Fiber = null,
    ready_tail: ?*Fiber = null,
    waiters: std.ArrayListUnmanaged(*Fiber) = .empty,
    gpa: std.mem.Allocator,
    ticks: usize = 0,
    target_of_waiter: ?*Fiber = null,

    fn spawn(s: *Scheduler, f: *Fiber) !void {
        f.sched = s;
        const map = try posix.mmap(
            null,
            stack_bytes + page,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .PRIVATE, .STACK = true, .ANONYMOUS = true },
            -1,
            0,
        );
        if (std.os.linux.mprotect(map.ptr, page, .{}) != 0) return error.GuardPageFailed;
        f.map = map;
        f.stack = map[page..];
        // Entered by the stub with rsp = top - 8 and the fiber in rbp.
        const top = @intFromPtr(f.stack.ptr) + f.stack.len;
        f.ctx = .{ .rsp = top - 8, .rbp = @intFromPtr(f), .rip = @intFromPtr(&entryStub) };
        s.enqueue(f);
    }

    fn enqueue(s: *Scheduler, f: *Fiber) void {
        f.next = null;
        if (s.ready_tail) |tail| tail.next = f else s.ready_head = f;
        s.ready_tail = f;
    }

    fn dequeue(s: *Scheduler) ?*Fiber {
        const f = s.ready_head orelse return null;
        s.ready_head = f.next;
        if (s.ready_head == null) s.ready_tail = null;
        f.next = null;
        return f;
    }

    fn enter(s: *Scheduler, f: *Fiber) !void {
        assert(f.state == .ready);
        s.current = f;
        f.state = .running;
        _ = fiber.contextSwitch(&.{ .old = &s.home, .new = &f.ctx });
        s.current = null;
        if (f.state == .parked) try s.waiters.append(s.gpa, f);
        assert(f.state == .parked or f.state == .done);
    }

    /// Run fibers until every fiber in `group` is done; the caller's stack is the home context.
    fn runUntil(s: *Scheduler, group: []const *Fiber) !void {
        while (true) {
            while (s.dequeue()) |f| try s.enter(f);
            var all_done = true;
            for (group) |f| if (f.state != .done) {
                all_done = false;
            };
            if (all_done) break;
            const now: i128 = nowNs();
            var next_deadline: i128 = never;
            var i: usize = 0;
            while (i < s.waiters.items.len) {
                const f = s.waiters.items[i];
                const expired = f.deadline <= now;
                const completed = f.target != null and f.target.?.state == .done;
                if (f.cancel_requested or expired or completed) {
                    _ = s.waiters.swapRemove(i);
                    f.state = .ready;
                    f.wakes += 1;
                    s.enqueue(f);
                    continue;
                }
                next_deadline = @min(next_deadline, f.deadline);
                i += 1;
            }
            if (s.ready_head != null) continue;
            s.ticks += 1;
            // A pending deadline always waits at least a millisecond: a
            // zero wait here is a busy loop (8607 ticks in 15 ms before
            // the clamp).
            const remaining = @divTrunc(next_deadline -| now, ms);
            const wait_ms: i32 = if (next_deadline == never) 25 else @intCast(@max(@min(remaining, 25), 1));
            _ = posix.poll(&.{}, wait_ms) catch {};
        }
    }
};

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

/// The default calling convention is not the C one: without callconv(.c)
/// the argument is not in rdi and the first switch faults.
fn entryTrampoline(f: *Fiber) callconv(.c) void {
    f.body(f);
    f.state = .done;
    const s = f.sched;
    _ = fiber.contextSwitch(&.{ .old = &f.ctx, .new = &s.home });
    unreachable; // a finished fiber is never resumed
}

// A task with many live locals across a park: the switch must spill and
// restore all of them, three times.
fn sliceBody(f: *Fiber) void {
    const start = nowNs();
    var a: u64 = f.id;
    var b: u64 = 1;
    var c: u64 = 2;
    var d: u64 = 3;
    var e: u64 = 4;
    var g: u64 = 5;
    var h: u64 = 6;
    var i: u64 = 7;
    var j: u64 = 8;
    var k: u64 = 9;
    var l: u64 = 10;
    var m: u64 = 11;
    var n: u64 = 12;
    var round: u32 = 0;
    while (round < 3) : (round += 1) {
        const w = f.park(start + (round + 1) * 5 * ms, null);
        assert(w == .timer);
        a += b;
        b += c;
        c += d;
        d += e;
        e += g;
        g += h;
        h += i;
        i += j;
        j += k;
        k += l;
        l += m;
        m += n;
        n += round;
        // A plain blocking syscall from a fiber, as the child service will make.
        _ = posix.poll(&.{}, 0) catch {};
    }
    f.result = a +% b +% c +% d +% e +% g +% h +% i +% j +% k +% l +% m +% n;
}

fn rec(n: usize) usize {
    var buf: [4096]u8 = undefined;
    @memset(&buf, @intCast(n % 251));
    var sum: usize = 0;
    for (buf) |v| if (v == 255) {
        sum += 1;
    };
    if (n == 0) return sum;
    return sum + rec(n - 1);
}

fn deepBody(f: *Fiber) void {
    // 600 frames of 4 KiB and more: the stack really is the fiber's own,
    // and a park before and after the recursion keeps working.
    const start = nowNs();
    const w = f.park(start + 1 * ms, null);
    assert(w == .timer);
    f.result = rec(600);
    const again = f.park(start + 2 * ms, null);
    assert(again == .timer);
}

fn eternalBody(f: *Fiber) void {
    const w = f.park(never, null);
    f.result = switch (w) {
        .cancelled => 99,
        else => 0,
    };
}

fn waiterBody(f: *Fiber) void {
    const target = f.sched.target_of_waiter;
    const w = f.park(never, target);
    f.result = if (w == .event and target.?.state == .done) 1 else 0;
}

fn echoBody(f: *Fiber) void {
    const start = nowNs();
    const w = f.park(start + 10 * ms, null);
    f.result = if (w == .timer) 7 else 0;
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    var s: Scheduler = .{ .gpa = gpa };
    var threads_max: usize = 0;
    var detail: [4]Sample = undefined;
    detail[0] = sample();
    threads_max = @max(threads_max, detail[0].threads);

    const n = 64;
    const fibers = try gpa.alloc(Fiber, n);
    defer gpa.free(fibers);
    const ptrs = try gpa.alloc(*Fiber, n);
    defer gpa.free(ptrs);
    for (fibers, 0..) |*f, idx| {
        f.* = .{ .body = sliceBody, .id = @intCast(idx + 1) };
        try s.spawn(f);
        ptrs[idx] = f;
    }
    detail[1] = sample();
    threads_max = @max(threads_max, detail[1].threads);

    const t0 = nowNs();
    try s.runUntil(ptrs);
    const elapsed_ms: i128 = @divTrunc(nowNs() - t0, ms);
    const ticks = s.ticks;
    var ok = true;
    for (fibers) |*f| {
        if (f.wakes != 3 or f.result == 0) ok = false;
        f.release();
    }
    detail[2] = sample();
    threads_max = @max(threads_max, detail[2].threads);

    // Cancellation: a parked fiber is resumed with .cancelled and unwinds;
    // a deep recursion runs on the fiber's own stack; a timer fires.
    var eternal: Fiber = .{ .body = eternalBody };
    var deep: Fiber = .{ .body = deepBody };
    var echo: Fiber = .{ .body = echoBody };
    try s.spawn(&eternal);
    try s.spawn(&deep);
    try s.spawn(&echo);
    eternal.cancel_requested = true;
    const group = [_]*Fiber{ &eternal, &deep, &echo };
    try s.runUntil(&group);
    const cancelled = eternal.result == 99;
    deep.release();
    echo.release();
    eternal.release();

    // One fiber waits on another and wakes exactly when it completes.
    var target: Fiber = .{ .body = echoBody };
    var waiter: Fiber = .{ .body = waiterBody };
    s.target_of_waiter = &target;
    try s.spawn(&target);
    try s.spawn(&waiter);
    const pair = [_]*Fiber{ &target, &waiter };
    try s.runUntil(&pair);
    const waiter_ok = target.result == 7 and waiter.result == 1;
    target.release();
    waiter.release();
    detail[3] = sample();
    threads_max = @max(threads_max, detail[3].threads);

    s.waiters.deinit(gpa);
    const one_thread = threads_max == 1;
    std.debug.print("fibers={d} slices=3 ok={} cancelled={} waiter={} threads={d} {s}\n", .{
        n, ok, cancelled, waiter_ok, threads_max, if (ok and cancelled and waiter_ok and one_thread) "PROBE OK" else "PROBE FAILED",
    });
    for (detail) |d| std.debug.print("detail: threads={d} vmSize={d}MB rss={d}MB\n", .{ d.threads, d.vm_mb, d.rss_mb });
    std.debug.print("detail: elapsed_ms={d} ticks={d}\n", .{ elapsed_ms, ticks });
    if (!(ok and cancelled and waiter_ok and one_thread)) return error.ProbeFailed;
}
