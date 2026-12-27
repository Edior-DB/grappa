const std = @import("std");

extern "c" fn pipe(fds: *[2]c_int) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
extern "c" fn close(fd: c_int) c_int;

const Env = struct { number: i64 };
const Closure = struct {
    env: *Env,
    code: *const fn (*Env, i64) i64,

    fn call(self: Closure, input: i64) i64 {
        return self.code(self.env, input);
    }
};

fn add(env: *Env, input: i64) i64 {
    env.number += input;
    return env.number;
}

// Native function and shared capture cell in the proposed emitted-code form.
fn compiledProgram() [3]i64 {
    var env: Env = .{ .number = 7 };
    const closure: Closure = .{ .env = &env, .code = add };
    return .{ closure.call(2), closure.call(3), env.number };
}

fn threadCount() usize {
    const fd = open("/proc/self/status", 0);
    std.debug.assert(fd >= 0);
    defer _ = close(fd);
    var bytes: [8192]u8 = undefined;
    const length = read(fd, &bytes, bytes.len);
    std.debug.assert(length > 0);
    var lines = std.mem.splitScalar(u8, bytes[0..@intCast(length)], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Threads:")) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, line["Threads:".len..], " \t"), 10) catch unreachable;
    }
    unreachable;
}

fn send(fd: c_int, message: u8) void {
    const size = write(fd, &.{message}, 1);
    std.debug.assert(size == 1);
}

fn receive(fd: c_int) u8 {
    var byte: [1]u8 = undefined;
    const size = read(fd, &byte, 1);
    std.debug.assert(size == 1);
    return byte[0];
}

fn dataLoop(input: c_int, output: c_int, ui_id: std.Thread.Id) void {
    std.debug.assert(std.Thread.getCurrentId() != ui_id);
    const start = receive(input);
    std.debug.assert(start == 1);
    const result = compiledProgram();
    std.debug.assert(std.meta.eql(result, .{ 9, 12, 12 }));
    send(output, @intCast(result[2]));
    const stop = receive(input);
    std.debug.assert(stop == 0);
}

pub fn main() !void {
    const single = threadCount();
    std.debug.assert(single == 1);
    const headless = compiledProgram();
    std.debug.assert(std.meta.eql(headless, .{ 9, 12, 12 }));

    var events: [2]c_int = undefined;
    var updates: [2]c_int = undefined;
    if (pipe(&events) != 0) return error.PipeFailed;
    defer {
        _ = close(events[0]);
        _ = close(events[1]);
    }
    if (pipe(&updates) != 0) return error.PipeFailed;
    defer {
        _ = close(updates[0]);
        _ = close(updates[1]);
    }
    const data = try std.Thread.spawn(.{}, dataLoop, .{ events[0], updates[1], std.Thread.getCurrentId() });
    send(events[1], 1);
    const result = receive(updates[0]);
    std.debug.assert(result == 12);
    const active = threadCount();
    std.debug.assert(active == 2);
    send(events[1], 0);
    data.join();
    const stopped = threadCount();
    std.debug.assert(stopped == 1);
    std.debug.print("closure=({d}, {d}, {d}) headless={d} active={d} stopped={d} roundTrip=true\n", .{ headless[0], headless[1], headless[2], single, active, stopped });
}
