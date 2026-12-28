//! The host side of `run-native`: the table a loaded program calls.
const std = @import("std");
const core = @import("runtime.zig");
const cli = @import("cli.zig");
const api = @import("host_api.zig");

const own = struct {
    fn makeClosure(ctx: *core.Context, body: core.ExternBody, env: *core.Env, params: []const core.Parameter) core.Failure!core.Value {
        return core.makeClosure(ctx, .{ .external = body }, env, params);
    }
    fn runBare(ctx: *core.Context, body: core.ExternBody, path: []const u8, meta: core.UnitMeta) core.Failure!core.Value {
        return core.runBare(ctx, .{ .external = body }, path, meta);
    }
    fn runCup(ctx: *core.Context, body: core.ExternBody, path: []const u8, meta: core.UnitMeta) core.Failure!core.Value {
        return core.runCup(ctx, .{ .external = body }, path, meta);
    }
    fn recover(ctx: *core.Context, code: c_int) core.Failure!core.Value {
        // Cancellation and lack of memory never get here.
        return core.recover(ctx, if (code == core.status(error.Io)) error.Io else error.Runtime);
    }
    fn panic(message: []const u8, address: ?usize) void {
        std.debug.defaultPanic(message, address);
    }
};

fn entryFor(comptime op: api.Op) api.Entry {
    const target = switch (op) {
        .makeClosure, .runBare, .runCup, .recover, .panic => @field(own, @tagName(op)),
        .step => core.pipeline.step,
        .pollMany, .stopStarted => @field(cli, @tagName(op)),
        else => @field(core, @tagName(op)),
    };
    return &struct {
        fn run(raw: *const anyopaque, result: *anyopaque) callconv(.c) c_int {
            const args: *const api.Args(op) = @ptrCast(@alignCast(raw));
            const out: *api.Payload(op) = @ptrCast(@alignCast(result));
            if (@typeInfo(api.Result(op)) == .error_union) {
                out.* = @call(.auto, target, args.*) catch |err| return core.status(err);
            } else out.* = @call(.auto, target, args.*);
            return 0;
        }
    }.run;
}

pub const table: api.Table = blk: {
    var entries: api.Table = undefined;
    for (std.enums.values(api.Op)) |op| entries[@backingInt(op)] = entryFor(op);
    break :blk entries;
};

/// Check a program against this runtime, give it the table and return its
/// static cups. `null` means the diagnostic has been written; no program code
/// has run.
pub fn attach(a: std.mem.Allocator, program: *const api.Program) !?[]const core.StaticCup {
    const own_compiler = @import("builtin").zig_version_string;
    // Value types have no stable layout from one compiler to the next.
    if (program.abi != core.abi_token or program.layout != api.layout or !std.mem.eql(u8, std.mem.span(program.compiler), own_compiler)) {
        std.debug.print("grappa: the compiled program does not match this runtime (compiled by Zig {s}, grappa by Zig {s}); set GRAPPA_ZIG to the Zig that built grappa\n", .{ program.compiler, own_compiler });
        return null;
    }
    program.bind(&table);
    const cups = try a.alloc(core.StaticCup, program.cup_count);
    for (cups, program.cups[0..program.cup_count]) |*cup, given| cup.* = .{ .name = given.name[0..given.name_len], .external = given.register };
    return cups;
}
