// Linux process observation over /proc (shell-objects.md §8). Self-contained.

const std = @import("std");
const linux = std.os.linux;

pub const Error = error{ NoProcess, NoProc, ParseStat, OutOfMemory };

/// One point-in-time /proc/<pid>/stat record. `name` and `state` are owned copies.
pub const Snapshot = struct {
    pid: i64,
    name: []u8,
    state: []u8,
    parent: i64,
    start: i64,
};

/// Parses one `pid (comm) state ppid ... starttime ...` line. comm is the bytes
/// between the first '(' and the last ')'; after that, remainder[0] is state
/// (field 3), remainder[1] ppid (field 4) and remainder[19] starttime (field 22).
pub fn parseStat(allocator: std.mem.Allocator, line: []const u8) Error!Snapshot {
    const open = std.mem.indexOfScalar(u8, line, '(') orelse return error.ParseStat;
    const close = std.mem.lastIndexOfScalar(u8, line, ')') orelse return error.ParseStat;
    if (close < open) return error.ParseStat;
    const pid = std.fmt.parseInt(i64, std.mem.trim(u8, line[0..open], " \t"), 10) catch
        return error.ParseStat;
    var it = std.mem.tokenizeAny(u8, line[close + 1 ..], " \t\r\n");
    var fields: [20][]const u8 = undefined;
    for (&fields) |*field| field.* = it.next() orelse return error.ParseStat;
    const parent = std.fmt.parseInt(i64, fields[1], 10) catch return error.ParseStat;
    const start = std.fmt.parseInt(i64, fields[19], 10) catch return error.ParseStat;
    const name = try allocator.dupe(u8, line[open + 1 .. close]);
    errdefer allocator.free(name);
    const state = try allocator.dupe(u8, fields[0]);
    return .{ .pid = pid, .name = name, .state = state, .parent = parent, .start = start };
}

/// Reads and parses /proc/<pid>/stat; every failure is `error.NoProcess`.
pub fn readStat(allocator: std.mem.Allocator, pid: i64) Error!Snapshot {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/stat", .{pid}) catch return error.NoProcess;
    var buf: [8192]u8 = undefined;
    const line = readFile(&buf, path) catch return error.NoProcess;
    var snapshot = parseStat(allocator, line) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoProcess,
    };
    snapshot.pid = pid;
    return snapshot;
}

/// Reads the whole file into `buf`, rejecting anything longer.
fn readFile(buf: []u8, path: []const u8) ![]const u8 {
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = std.posix.system.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = try std.posix.read(fd, buf[len..]);
        if (n == 0) break;
        len += n;
    }
    if (len == buf.len) return error.FileTooBig;
    return buf[0..len];
}

/// Lists numeric /proc entries as ascending pids; every failure is `error.NoProc`.
pub fn listPids(allocator: std.mem.Allocator) Error![]i64 {
    const pids = listPidsInner(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoProc,
    };
    std.mem.sort(i64, pids, {}, std.sort.asc(i64));
    return pids;
}

fn listPidsInner(allocator: std.mem.Allocator) ![]i64 {
    // Plain C-API enumeration, matching core/directory.zig: no std.Io, because
    // the runtime may never spawn threads (plans/tui.md: no new threads).
    const handle = std.c.opendir("/proc") orelse return error.NoProc;
    var open_dir = true;
    errdefer if (open_dir) {
        _ = std.c.closedir(handle);
    };
    var list: std.ArrayList(i64) = .empty;
    errdefer list.deinit(allocator);
    while (true) {
        std.c._errno().* = 0;
        const entry = std.c.readdir(handle) orelse {
            if (std.c._errno().* != 0) return error.NoProc;
            break;
        };
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
        if (!allDigits(name)) continue;
        const pid = std.fmt.parseInt(i64, name, 10) catch continue;
        if (pid < 0) continue;
        try list.append(allocator, pid);
    }
    _ = std.c.closedir(handle);
    open_dir = false;
    return list.toOwnedSlice(allocator);
}

fn allDigits(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (c < '0' or c > '9') return false;
    return true;
}

/// The start identity alone, for PID-reuse checks.
pub fn startIdentity(allocator: std.mem.Allocator, pid: i64) Error!i64 {
    const snapshot = try readStat(allocator, pid);
    defer allocator.free(snapshot.name);
    defer allocator.free(snapshot.state);
    return snapshot.start;
}

const testing = std.testing;

test "comm keeps spaces and nested parentheses" {
    const line = "1234 (my proc (1)) S 1 22 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 17500000 0";
    const snapshot = try parseStat(testing.allocator, line);
    defer testing.allocator.free(snapshot.name);
    defer testing.allocator.free(snapshot.state);
    try testing.expectEqualStrings("my proc (1)", snapshot.name);
    try testing.expectEqual(@as(i64, 1234), snapshot.pid);
    try testing.expectEqualStrings("S", snapshot.state);
    try testing.expectEqual(@as(i64, 1), snapshot.parent);
    try testing.expectEqual(@as(i64, 17500000), snapshot.start);
}

test "starttime is remainder[19], overall field 22" {
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const w = &writer;
    try w.print("4242 (sleep) S 4241", .{});
    var i: usize = 5;
    while (i <= 21) : (i += 1) try w.print(" {d}", .{i * 100});
    try w.print(" 777777 0 0", .{});
    const snapshot = try parseStat(testing.allocator, w.buffered());
    defer testing.allocator.free(snapshot.name);
    defer testing.allocator.free(snapshot.state);
    try testing.expectEqualStrings("sleep", snapshot.name);
    try testing.expectEqual(@as(i64, 4241), snapshot.parent);
    try testing.expectEqual(@as(i64, 777777), snapshot.start);
}

test "malformed lines are rejected" {
    try testing.expectError(error.ParseStat, parseStat(testing.allocator, "1234 no parens S 1"));
    try testing.expectError(error.ParseStat, parseStat(testing.allocator, "1234 (unclosed S 1"));
    try testing.expectError(error.ParseStat, parseStat(testing.allocator, "x (comm) S 1"));
    try testing.expectError(error.ParseStat, parseStat(testing.allocator, "1234 (comm) S"));
}

test "readStat of own pid" {
    const pid: i64 = @intCast(linux.getpid());
    const snapshot = try readStat(testing.allocator, pid);
    defer testing.allocator.free(snapshot.name);
    defer testing.allocator.free(snapshot.state);
    try testing.expectEqual(pid, snapshot.pid);
    try testing.expect(snapshot.state.len > 0);
    for (snapshot.state) |c| try testing.expect(c >= 0x20 and c < 0x7f);
    try testing.expect(snapshot.start > 0);
}

test "listPids is sorted and contains own pid" {
    const pids = try listPids(testing.allocator);
    defer testing.allocator.free(pids);
    for (pids[1..], pids[0 .. pids.len - 1]) |b, a| try testing.expect(a <= b);
    try testing.expect(std.mem.indexOfScalar(i64, pids, @intCast(linux.getpid())) != null);
}
