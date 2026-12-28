// Counter — a hand-written Grappa extension cup (plans/extension-api.md §6-7).
//
// Registration uses the same runtime helpers generated code uses; defining
// only `Counter` means the default-all export view publishes exactly it.
//
// `make` compiles it into lib/, so that `load` finds it, and a standalone
// `build` links it from here. By hand, there are two more build routes:
//
// 1. Dynamic `.cup` loaded with dlopen. The cup is an ELF shared object
//    exporting two C-ABI symbols: `grappa_cup_abi` (the runtime ABI token)
//    and `grappa_cup_init` (which runs under the loader with the cup's fresh
//    map active); `rt.exportCup` exports them. Stage the runtime SDK
//    sources beside this file in a temp dir, then build the shared library
//    (note -dynamic):
//        mkdir build-counter
//        cp core/*.zig ext/counter.zig build-counter/
//        cd build-counter
//        zig build-lib counter.zig -dynamic -lc -lncursesw -ltinfo \
//          -O ReleaseSafe -femit-bin=counter.cup
//    Stage a copy of the current core/*.zig runtime sources: the cup embeds
//    its own runtime copy and must match the host's ABI token.
//
// 2. Static (--ext) linked into a generated executable. No shared object or
//    ABI token crossing: `grappa build driver.pn --ext counter.zig` copies
//    this file beside the generated program, emits `rt.loadStaticCup`, and
//    calls `grappa_ext_register` under a fresh cup scope (single runtime copy,
//    shared Failure!Value errors). Also valid with `run-native` and `emit`.
//
// In both routes registration defines only `Counter` (default-all exports).

const rt = @import("runtime.zig");

comptime {
    rt.exportCup(@This());
}

pub fn grappa_cup_abi() callconv(.c) c_int {
    return @bitCast(rt.abi_token);
}

pub fn grappa_cup_init(ctx: *rt.Context) callconv(.c) c_int {
    register(ctx) catch |err| return rt.status(err);
    return 0;
}

/// Static (--ext) entry point: plain Zig signature, no C-ABI shim on this path.
pub fn grappa_ext_register(ctx: *rt.Context) rt.Failure!void {
    return register(ctx);
}

fn register(ctx: *rt.Context) rt.Failure!void {
    const env = try rt.makeEnv(ctx, null, 0);
    const ctor = try rt.makeClosure(ctx, .{ .external = counterInit }, env, &.{
        .{ .name = "start", .optional = true, .default = .{ .integer = 0 }, .type_name = "" },
    });
    const counter = try rt.class(ctx, .nil, ctor);
    try rt.define(ctx, ctx.lobby, "Counter", counter);
    _ = try rt.installMethod(ctx, counter, "inc", try rt.makeClosure(ctx, .{ .external = incBody }, env, &.{}));
    _ = try rt.installMethod(ctx, counter, "get", try rt.makeClosure(ctx, .{ .external = getBody }, env, &.{}));
}

// Callbacks use the callconv(.c) status ABI: failures translate to the shared
// status enum via `rt.status`, and the result is written through `out`.
fn counterInit(ctx: *rt.Context, _: ?*rt.Env, self: *const rt.Value, args_ptr: [*]const rt.Value, args_len: usize, out: *rt.Value) callconv(.c) c_int {
    const start = rt.argValue(args_ptr[0..args_len], 0, .{ .integer = 0 });
    rt.setPath(ctx, self.*, "count", start) catch |err| return rt.status(err);
    out.* = self.*;
    return 0;
}

fn incBody(ctx: *rt.Context, _: ?*rt.Env, self: *const rt.Value, _: [*]const rt.Value, _: usize, out: *rt.Value) callconv(.c) c_int {
    const next = rt.binary(ctx, .plus, rt.getPath(self.*, "count"), .{ .integer = 1 }) catch |err| return rt.status(err);
    rt.setPath(ctx, self.*, "count", next) catch |err| return rt.status(err);
    out.* = next;
    return 0;
}

fn getBody(_: *rt.Context, _: ?*rt.Env, self: *const rt.Value, _: [*]const rt.Value, _: usize, out: *rt.Value) callconv(.c) c_int {
    out.* = rt.getPath(self.*, "count");
    return 0;
}
