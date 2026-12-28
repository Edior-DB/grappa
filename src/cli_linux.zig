const std = @import("std");
const rt = @import("runtime.zig");
const cli = @import("cli.zig");
const process = @import("process.zig");
const Stream = cli.Stream;
const posix = std.posix;
const Context = rt.Context;
const Failure = rt.Failure;
const Value = rt.Value;
const Fd = posix.fd_t;

extern "c" fn isatty(fd: Fd) c_int;

const Pipe = struct {
    reader: Fd = -1,
    writer: Fd = -1,

    fn open(ctx: *Context) Failure!Pipe {
        var fds: [2]Fd = undefined;
        if (std.c.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return ctx.fail("could not create a command pipe");
        var pipe: Pipe = .{ .reader = fds[0], .writer = fds[1] };
        errdefer pipe.close();
        try promote(ctx, &pipe.reader);
        try promote(ctx, &pipe.writer);
        return pipe;
    }

    fn close(pipe: *Pipe) void {
        closeFd(&pipe.reader);
        closeFd(&pipe.writer);
    }
};

fn closeFd(fd: *Fd) void {
    if (fd.* >= 0) {
        _ = std.c.close(fd.*);
        fd.* = -1;
    }
}

fn duplicate(ctx: *Context, fd: Fd) Failure!Fd {
    const copy = std.c.fcntl(fd, posix.F.DUPFD_CLOEXEC, @as(c_int, 3));
    if (copy < 0) return ctx.fail("could not duplicate a command descriptor");
    return copy;
}

fn promote(ctx: *Context, fd: *Fd) Failure!void {
    if (fd.* < 3) {
        const copy = try duplicate(ctx, fd.*);
        closeFd(fd);
        fd.* = copy;
    }
}

fn executablePaths(a: std.mem.Allocator, executable: [*:0]const u8, path: ?[]const u8) std.mem.Allocator.Error![]const [*:0]const u8 {
    const name = std.mem.span(executable);
    if (std.mem.indexOfScalar(u8, name, '/') != null) return a.dupe([*:0]const u8, &.{executable});
    var candidates: std.ArrayList([*:0]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, path orelse "/bin:/usr/bin", ':');
    while (parts.next()) |dir| {
        const candidate: [*:0]const u8 = if (dir.len == 0) executable else candidate: {
            const joined = try std.fs.path.join(a, &.{ dir, name });
            break :candidate try a.dupeSentinel(u8, joined, 0);
        };
        try candidates.append(a, candidate);
    }
    // Bash builtin routing needs Bash even when a caller narrows PATH to the
    // programs under test; keep the usual PATH candidates ahead of these.
    if (std.mem.eql(u8, name, "bash")) for ([_][]const u8{ "/bin/bash", "/usr/bin/bash" }) |fallback| {
        try candidates.append(a, try a.dupeSentinel(u8, fallback, 0));
    };
    return candidates.items;
}

const Fault = enum(c_int) { cwd, redirect, exec };
const FaultPacket = [2]c_int;

fn launchFailure(ctx: *Context, packet: FaultPacket) Failure {
    const stage: Fault = switch (packet[0]) {
        @backingInt(Fault.cwd) => .cwd,
        @backingInt(Fault.redirect) => .redirect,
        else => .exec,
    };
    if (stage == .cwd) return ctx.fail("could not enter command working directory");
    if (stage == .redirect) return ctx.fail("could not redirect command stream");
    return ctx.fail(switch (packet[1]) {
        @backingInt(posix.E.NOENT), @backingInt(posix.E.NOTDIR) => "command executable not found",
        @backingInt(posix.E.ACCES), @backingInt(posix.E.PERM) => "permission denied executing command",
        @backingInt(posix.E.NOEXEC) => "invalid command executable format",
        @backingInt(posix.E.TXTBSY) => "command executable is busy",
        @backingInt(posix.E.@"2BIG") => "command arguments or environment are too large",
        else => "could not execute command",
    });
}

fn childFail(report: Fd, stage: Fault, code: c_int) noreturn {
    const packet: FaultPacket = .{ @backingInt(stage), code };
    var remaining: []const u8 = std.mem.asBytes(&packet);
    while (remaining.len != 0) {
        const length = std.c.write(report, remaining.ptr, remaining.len);
        if (length > 0) {
            remaining = remaining[@intCast(length)..];
        } else if (posix.errno(length) != .INTR) break;
    }
    std.c._exit(127);
}

// The forked child calls only async-signal-safe libc functions until execve.
fn execChild(report: Fd, fds: [3]Fd, cwd: ?[:0]const u8, paths: []const [*:0]const u8, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8) noreturn {
    if (cwd) |path| {
        if (std.c.chdir(path.ptr) != 0) childFail(report, .cwd, std.c._errno().*);
    }
    for (fds, 0..) |fd, i| {
        if (fd == -1) continue;
        while (std.c.dup2(fd, @intCast(i)) < 0) {
            const code = std.c._errno().*;
            if (code != @backingInt(posix.E.INTR)) childFail(report, .redirect, code);
        }
    }
    var last_error: c_int = @backingInt(posix.E.NOENT);
    for (paths) |path| {
        _ = std.c.execve(path, argv, env);
        const code = std.c._errno().*;
        switch (code) {
            @backingInt(posix.E.NOENT), @backingInt(posix.E.NOTDIR) => {},
            @backingInt(posix.E.ACCES) => last_error = code,
            else => childFail(report, .exec, code),
        }
    }
    childFail(report, .exec, last_error);
}

/// Kills the descendants of `pid` (not `pid` itself) before the direct child
/// dies, so a cancelled `bash -c` cannot leave the grandchildren it started
/// running. The child is frozen with SIGSTOP first: it can no longer spawn
/// while we walk /proc. This is a tree kill rather than a process-group kill
/// because the children share the inherited terminal's process group; putting
/// them in a new group would make their terminal reads raise SIGTTIN and take
/// terminal Ctrl-C delivery away from the caller. Every /proc failure falls
/// back to the plain child kill, so cancellation itself never fails.
fn stopDescendants(a: std.mem.Allocator, pid: posix.pid_t) void {
    _ = std.c.kill(pid, .STOP);
    const pids = process.listPids(a) catch return;
    defer a.free(pids);
    var tree: std.ArrayList(i64) = .empty;
    defer tree.deinit(a);
    tree.append(a, @intCast(pid)) catch return;
    var grown = true;
    while (grown) {
        grown = false;
        for (pids) |candidate| {
            if (candidate == pid) continue;
            if (std.mem.indexOfScalar(i64, tree.items, candidate) != null) continue;
            const snapshot = process.readStat(a, candidate) catch continue;
            defer a.free(snapshot.name);
            defer a.free(snapshot.state);
            if (std.mem.indexOfScalar(i64, tree.items, snapshot.parent) == null) continue;
            tree.append(a, candidate) catch return;
            grown = true;
        }
    }
    for (tree.items[1..]) |descendant| _ = std.c.kill(@intCast(descendant), .KILL);
}

fn stop(a: std.mem.Allocator, pid: *posix.pid_t) ?u32 {
    if (pid.* < 0) return null;
    stopDescendants(a, pid.*);
    _ = std.c.kill(pid.*, .KILL);
    defer pid.* = -1;
    var status: c_int = undefined;
    while (std.c.waitpid(pid.*, &status, 0) < 0) {
        if (std.c._errno().* != @backingInt(posix.E.INTR)) return null;
    }
    return @bitCast(status);
}

fn tryWait(ctx: *Context, pid: *posix.pid_t) Failure!?u32 {
    var status: c_int = undefined;
    const result = std.c.waitpid(pid.*, &status, posix.W.NOHANG);
    if (result == 0) return null;
    if (result > 0) {
        const bits: u32 = @bitCast(status);
        if (posix.W.IFSTOPPED(bits)) return null;
        pid.* = -1;
        return bits;
    }
    return switch (posix.errno(result)) {
        .INTR => null,
        .CHILD => {
            pid.* = -1;
            return ctx.fail("command exit status is unavailable");
        },
        else => ctx.fail("could not wait for command"),
    };
}

fn monotonicMilliseconds(ctx: *Context) Failure!i64 {
    var now: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &now) != 0) return ctx.fail("could not read the monotonic clock");
    return @as(i64, now.sec) * 1000 + @divTrunc(now.nsec, 1_000_000);
}

pub fn probeDeadline(ctx: *Context) Failure!i64 {
    return (try monotonicMilliseconds(ctx)) + 5000;
}

fn checkProgress(ctx: *Context, deadline: ?i64) Failure!void {
    try ctx.checkpoint();
    if (deadline) |until| {
        if ((try monotonicMilliseconds(ctx)) >= until) return ctx.fail("command version probe timed out");
    }
}

fn checkLaunch(ctx: *Context, report: Fd, deadline: ?i64) Failure!void {
    var packet: FaultPacket = undefined;
    const bytes = std.mem.asBytes(&packet);
    var reported: usize = 0;
    var watched = [_]posix.pollfd{.{ .fd = report, .events = posix.POLL.IN, .revents = 0 }};
    while (reported < bytes.len) {
        try checkProgress(ctx, deadline);
        if ((posix.poll(&watched, 25) catch return ctx.fail("could not poll command launch")) == 0) continue;
        const amount = posix.read(report, bytes[reported..]) catch return ctx.fail("could not read command launch report");
        if (amount == 0) {
            if (reported == 0) return;
            return ctx.fail("truncated command launch report");
        }
        reported += amount;
    }
    return launchFailure(ctx, packet);
}

const Buffer = struct {
    data: std.ArrayList(u8) = .empty,
    offset: usize = 0,

    fn pending(buffer: Buffer) []const u8 {
        return buffer.data.items[buffer.offset..];
    }

    fn append(buffer: *Buffer, a: std.mem.Allocator, contents: []const u8) !void {
        if (buffer.offset > 0 and buffer.data.unusedCapacitySlice().len < contents.len) {
            const remainder = buffer.pending();
            std.mem.copyForwards(u8, buffer.data.items, remainder);
            buffer.data.items.len = remainder.len;
            buffer.offset = 0;
        }
        try buffer.data.appendSlice(a, contents);
    }

    fn skip(buffer: *Buffer, n: usize) void {
        buffer.offset += n;
        if (buffer.offset == buffer.data.items.len) {
            buffer.data.clearRetainingCapacity();
            buffer.offset = 0;
        }
    }

    fn clear(buffer: *Buffer, a: std.mem.Allocator) void {
        buffer.data.deinit(a);
        buffer.* = .{};
    }
};

pub const Channel = enum(usize) { stdin, stdout, stderr };

pub const Child = struct {
    id: posix.pid_t,
    pid: posix.pid_t,
    status: ?u32 = null,
    fds: [3]Fd,
    buffers: [2]Buffer = @splat(.{}),
    captured: [2]bool,
    limit: usize,
    deadline: ?i64,
    /// Why `pollManyIsolated` stopped this child: an owned copy of the
    /// diagnostic, which every later wait raises.
    fault: ?[]u8 = null,

    pub fn closeStream(child: *Child, a: std.mem.Allocator, channel: Channel) void {
        const index = @backingInt(channel);
        closeFd(&child.fds[index]);
        if (channel != .stdin) child.buffers[index - 1].clear(a);
    }

    /// Stop the child and keep `message` as the reason.
    fn abandon(child: *Child, ctx: *Context, message: []const u8) Failure!void {
        child.cancel(ctx.a);
        child.fault = try ctx.a.dupe(u8, message);
    }

    pub fn cancel(child: *Child, a: std.mem.Allocator) void {
        for (std.enums.values(Channel)) |channel| child.closeStream(a, channel);
        if (child.status == null) child.status = stop(a, &child.pid);
    }

    const Read = struct { index: usize, destination: []u8 };
    pub const Progress = struct { received: usize = 0, sent: usize = 0, input_ready: bool = false };

    pub fn stdinOpen(child: Child) bool {
        return child.fds[0] >= 0;
    }

    pub fn stdoutOpen(child: Child) bool {
        return child.fds[1] >= 0;
    }

    pub fn exchange(child: *Child, ctx: *Context, stdin: []const u8, stdout: []u8) Failure!Progress {
        const target: ?Read = if (stdout.len > 0) .{ .index = 1, .destination = stdout } else null;
        return child.step(ctx, stdin, target);
    }

    fn step(child: *Child, ctx: *Context, input: ?[]const u8, target: ?Read) Failure!Progress {
        try checkProgress(ctx, child.deadline);
        if (child.status == null) child.status = try tryWait(ctx, &child.pid);
        var progress: Progress = .{};
        var watched = [_]posix.pollfd{
            .{ .fd = if (input != null) child.fds[0] else -1, .events = posix.POLL.OUT, .revents = 0 },
            .{ .fd = child.fds[1], .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = child.fds[2], .events = posix.POLL.IN, .revents = 0 },
        };
        if (child.status != null and watched[0].fd < 0 and watched[1].fd < 0 and watched[2].fd < 0) return progress;
        _ = posix.poll(&watched, 25) catch return ctx.fail("could not poll command streams");
        for (watched[1..], 1..) |fd, index| {
            if (fd.revents == 0) continue;
            const direct = if (target) |request| request.index == index else false;
            const destination = if (direct) target.?.destination else null;
            const received = try child.drain(ctx, index, fd.revents, destination);
            if (direct) progress.received = received;
        }
        const stdin = watched[0];
        if (stdin.revents & posix.POLL.NVAL != 0) return ctx.fail("invalid command descriptor");
        if (stdin.revents & (posix.POLL.ERR | posix.POLL.HUP) != 0) {
            closeFd(&child.fds[0]);
        } else if (stdin.revents & posix.POLL.OUT != 0) {
            const bytes = input.?;
            if (bytes.len == 0) {
                progress.input_ready = true;
            } else {
                progress.sent = try writePipe(ctx, &child.fds[0], bytes);
            }
        }
        return progress;
    }

    /// One read of stream `index` (1 = stdout, 2 = stderr) that poll found
    /// ready. A direct read fills `destination` and answers the byte count;
    /// otherwise the bytes go to the stream's capture buffer and it answers 0.
    /// Nothing to read, end of file, or a stream already closed answers 0.
    fn drain(child: *Child, ctx: *Context, index: usize, revents: i16, destination: ?[]u8) Failure!usize {
        if (revents == 0) return 0;
        if (revents & posix.POLL.NVAL != 0) return ctx.fail("invalid command descriptor");
        const buffer = &child.buffers[index - 1];
        const room = child.limit - buffer.pending().len;
        var scratch: [8192]u8 = undefined;
        const dest = if (destination) |direct| direct else scratch[0..@min(scratch.len, room +| 1)];
        const amount = std.c.read(child.fds[index], dest.ptr, dest.len);
        if (amount < 0) switch (posix.errno(amount)) {
            .AGAIN, .INTR => return 0,
            else => return ctx.fail("could not read command stream"),
        };
        if (amount == 0) {
            closeFd(&child.fds[index]);
            return 0;
        }
        const size: usize = @intCast(amount);
        if (destination != null) return size;
        if (size > room) return ctx.fail(if (child.captured[index - 1]) "command capture limit exceeded" else "unread command stream limit exceeded");
        try buffer.append(ctx.a, dest[0..size]);
        return 0;
    }

    pub fn read(child: *Child, ctx: *Context, channel: Channel, count: usize) Failure!Value {
        const index = @backingInt(channel);
        const buffer = &child.buffers[index - 1];
        const queued = buffer.pending();
        if (queued.len != 0) {
            const n = @min(count, queued.len);
            const result = try rt.copyBytes(ctx, queued[0..n]);
            buffer.skip(n);
            return result;
        }
        var scratch: [8192]u8 = undefined;
        errdefer child.cancel(ctx.a);
        while (child.fds[index] >= 0) {
            const progress = try child.step(ctx, null, .{ .index = index, .destination = scratch[0..@min(count, scratch.len)] });
            if (progress.received != 0) return rt.copyBytes(ctx, scratch[0..progress.received]);
        }
        return .nil;
    }

    /// One read filling `out`, for the borrowing line adapters
    /// (shell-objects.md §9): the same queue-drain and poll path as `read`
    /// without building a Bytes value the adapter would have to keep rooted.
    pub fn readInto(child: *Child, ctx: *Context, channel: Channel, out: []u8) rt.Failure!usize {
        const index = @backingInt(channel);
        const buffer = &child.buffers[index - 1];
        const queued = buffer.pending();
        if (queued.len != 0) {
            const n = @min(out.len, queued.len);
            @memcpy(out[0..n], queued[0..n]);
            buffer.skip(n);
            return n;
        }
        errdefer child.cancel(ctx.a);
        while (child.fds[index] >= 0) {
            const progress = try child.step(ctx, null, .{ .index = index, .destination = out });
            if (progress.received != 0) return progress.received;
        }
        return 0;
    }

    pub fn write(child: *Child, ctx: *Context, bytes: []const u8) Failure!usize {
        var sent: usize = 0;
        errdefer child.cancel(ctx.a);
        while (sent < bytes.len and child.fds[0] >= 0) {
            sent += (try child.step(ctx, bytes[sent..], null)).sent;
        }
        return sent;
    }

    /// One poll of the child's streams and status; a pool calls it for every
    /// member so several children advance together.
    pub fn poll(child: *Child, ctx: *Context) Failure!void {
        _ = try child.step(ctx, null, null);
    }

    pub fn wait(child: *Child, ctx: *Context, format: ?cli.Format) Failure!Value {
        // Copied: the process may be swept while the diagnostic is in flight.
        if (child.fault) |message| return ctx.failFmt("{s}", .{message});
        closeFd(&child.fds[0]);
        errdefer child.cancel(ctx.a);
        if (child.status == null and child.pid < 0) return ctx.fail("command exit status is unavailable");
        while (child.status == null or child.fds[1] >= 0 or child.fds[2] >= 0) {
            _ = try child.step(ctx, null, null);
        }
        const status = child.status.?;
        const exit_code = if (posix.W.IFEXITED(status)) posix.W.EXITSTATUS(status) else null;
        const signal = if (posix.W.IFSIGNALED(status)) posix.W.TERMSIG(status) else null;
        const stdout = if (child.captured[0]) try rt.ownBytes(ctx, try child.buffers[0].data.toOwnedSlice(ctx.a)) else Value.nil;
        const stderr = if (child.captured[1]) try rt.ownBytes(ctx, try child.buffers[1].data.toOwnedSlice(ctx.a)) else Value.nil;
        return rt.commandResult(ctx, child.id, exit_code, signal, stdout, stderr, format);
    }
};

const batch_children = 128;

/// One `poll(2)` over every open stream of `children` and their exit
/// status, waiting up to `timeout_ms` (0 or less: do not wait). Several
/// children advance together, where one poll per child would wait 25 ms
/// for each (plans/fibers-async.md R.2, change 3). Stdin is not written
/// here; a child's own `step` does that. A failure servicing any child is
/// the caller's.
pub fn pollMany(children: []const *Child, ctx: *Context, timeout_ms: i32) Failure!void {
    return pollChildren(children, ctx, timeout_ms, false);
}

/// `pollMany` for children that belong to different waiters: a failure
/// servicing one stops that child and is recorded on it (`Child.fault`).
/// Cancellation and a failure of `poll` itself still reach the caller.
pub fn pollManyIsolated(children: []const *Child, ctx: *Context, timeout_ms: i32) Failure!void {
    return pollChildren(children, ctx, timeout_ms, true);
}

fn serviceFailed(child: *Child, ctx: *Context, err: Failure, isolate: bool) Failure!void {
    if (!isolate or err == error.Cancelled) return err;
    try child.abandon(ctx, if (err == error.OutOfMemory) "out of memory" else ctx.message);
}

fn pollChildren(children: []const *Child, ctx: *Context, timeout_ms: i32, isolate: bool) Failure!void {
    var cursor: usize = 0;
    var first = true;
    while (cursor < children.len) {
        var watched: [batch_children * 2]posix.pollfd = undefined;
        var owners: [batch_children * 2]struct { child: *Child, index: usize } = undefined;
        var count: usize = 0;
        var batched: usize = 0;
        while (cursor < children.len and batched < batch_children) : (cursor += 1) {
            batched += 1;
            const child = children[cursor];
            if (child.fault != null) continue;
            checkProgress(ctx, child.deadline) catch |err| {
                try serviceFailed(child, ctx, err, isolate);
                continue;
            };
            if (child.status == null) child.status = tryWait(ctx, &child.pid) catch |err| {
                try serviceFailed(child, ctx, err, isolate);
                continue;
            };
            for (1..3) |index| {
                if (child.fds[index] < 0) continue;
                watched[count] = .{ .fd = child.fds[index], .events = posix.POLL.IN, .revents = 0 };
                owners[count] = .{ .child = child, .index = index };
                count += 1;
            }
        }
        const wait: i32 = if (first) timeout_ms else 0;
        if (count == 0) {
            if (wait > 0) _ = posix.poll(&.{}, wait) catch return ctx.fail("could not poll command streams");
        } else {
            _ = posix.poll(watched[0..count], wait) catch return ctx.fail("could not poll command streams");
            for (watched[0..count], owners[0..count]) |fd, owner| {
                if (fd.revents == 0 or owner.child.fault != null) continue;
                _ = owner.child.drain(ctx, owner.index, fd.revents, null) catch |err|
                    try serviceFailed(owner.child, ctx, err, isolate);
            }
        }
        first = false;
    }
}

extern "c" fn sigpending(set: *std.c.sigset_t) c_int;
extern "c" fn sigtimedwait(set: *const std.c.sigset_t, info: ?*std.c.siginfo_t, timeout: *const std.c.timespec) c_int;

fn writePipe(ctx: *Context, fd: *Fd, bytes: []const u8) Failure!usize {
    // Block SIGPIPE on this thread for the write without changing the child's signal disposition.
    var set: std.c.sigset_t = undefined;
    var previous: std.c.sigset_t = undefined;
    _ = std.c.sigemptyset(&set);
    _ = std.c.sigaddset(&set, .PIPE);
    if (std.c.pthread_sigmask(posix.SIG.BLOCK, &set, &previous) != 0) return ctx.fail("could not block SIGPIPE");
    defer _ = std.c.pthread_sigmask(posix.SIG.SETMASK, &previous, &set);
    var pending: std.c.sigset_t = undefined;
    if (sigpending(&pending) != 0) return ctx.fail("could not check pending signals");
    const amount = std.c.write(fd.*, bytes.ptr, bytes.len);
    if (amount >= 0) return @intCast(amount);
    return switch (posix.errno(amount)) {
        .AGAIN, .INTR => 0,
        .PIPE => blk: {
            if (std.c.sigismember(&pending, .PIPE) == 0) {
                const timeout: std.c.timespec = .{ .sec = 0, .nsec = 0 };
                while (sigtimedwait(&set, null, &timeout) < 0 and std.c._errno().* == @backingInt(posix.E.INTR)) {}
            }
            closeFd(fd);
            break :blk 0;
        },
        else => ctx.fail("could not write command stdin"),
    };
}

fn nonblocking(ctx: *Context, fd: Fd) Failure!void {
    const flags = std.c.fcntl(fd, posix.F.GETFL);
    const flag: c_int = 1 << @bitOffsetOf(std.c.O, "NONBLOCK");
    if (flags < 0 or std.c.fcntl(fd, posix.F.SETFL, flags | flag) < 0) return ctx.fail("could not set command pipe nonblocking");
}

pub fn start(ctx: *Context, scratch: std.mem.Allocator, argv: [:null]const ?[*:0]const u8, env: [:null]const ?[*:0]const u8, path: ?[]const u8, cwd: ?[:0]const u8, streams: [3]Stream, limit: usize, deadline: ?i64) Failure!Child {
    const paths = try executablePaths(scratch, argv[0].?, path);
    var report = try Pipe.open(ctx);
    defer report.close();
    var pipes: [3]Pipe = @splat(.{});
    defer for (&pipes) |*pipe| pipe.close();
    var borrowed: [3]Fd = @splat(-1);
    defer for (&borrowed) |*fd| closeFd(fd);
    var dev_null: Fd = -1;
    defer closeFd(&dev_null);
    var redirect: [3]Fd = @splat(-1);

    for (streams, 0..) |configured, index| {
        const stream: Stream = if (configured == .default) if (ctx.ui == null) .inherit else .discard else configured;
        switch (stream) {
            .inherit => {
                if (index != 0) ctx.spoke = true;
                if (ctx.ui != null and isatty(@intCast(index)) != 0) return ctx.fail("terminal streams belong to the TUI");
            },
            .discard => {
                if (dev_null == -1) {
                    dev_null = std.c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
                    if (dev_null < 0) return ctx.fail("could not open the null stream");
                    try promote(ctx, &dev_null);
                }
                redirect[index] = dev_null;
            },
            .pipe, .capture => {
                pipes[index] = try Pipe.open(ctx);
                redirect[index] = if (index == 0) pipes[index].reader else pipes[index].writer;
                try nonblocking(ctx, if (index == 0) pipes[index].writer else pipes[index].reader);
            },
            .file => |value| {
                const fd = value.object.payload.file.fd;
                if (fd < 0) return ctx.fail("cannot redirect to a closed file");
                if (ctx.ui != null and isatty(fd) != 0) return ctx.fail("terminal streams belong to the TUI");
                if (fd < 3) borrowed[index] = try duplicate(ctx, fd);
                redirect[index] = if (fd < 3) borrowed[index] else fd;
            },
            .default => unreachable,
        }
    }
    try checkProgress(ctx, deadline);
    const started = std.c.fork();
    if (started < 0) return ctx.fail("could not start command");
    if (started == 0) execChild(report.writer, redirect, cwd, paths, argv.ptr, env.ptr);

    var pid = started;
    errdefer _ = stop(scratch, &pid);
    closeFd(&report.writer);
    closeFd(&pipes[0].reader);
    for (pipes[1..]) |*pipe| closeFd(&pipe.writer);
    closeFd(&dev_null);
    for (&borrowed) |*fd| closeFd(fd);
    try checkLaunch(ctx, report.reader, deadline);

    const child: Child = .{
        .id = started,
        .pid = pid,
        .fds = .{ pipes[0].writer, pipes[1].reader, pipes[2].reader },
        .captured = .{ streams[1] == .capture, streams[2] == .capture },
        .limit = limit,
        .deadline = deadline,
    };
    pipes[0].writer = -1;
    for (pipes[1..]) |*pipe| pipe.reader = -1;
    return child;
}
