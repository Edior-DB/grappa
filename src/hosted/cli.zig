//! `cli.zig` as an extension sees it under `run-native`: the types are the
//! runtime's, and what starts or serves processes on the runtime's behalf is
//! the host's.
const host = @import("host/cli.zig");
const rt = @import("runtime.zig");

pub const Child = host.Child;
pub const Backend = host.Backend;
pub const Client = host.Client;
pub const Stream = host.Stream;
pub const Format = host.Format;
pub const BashContext = host.BashContext;
pub const Settings = host.Settings;
pub const Command = host.Command;
pub const Invocation = host.Invocation;
pub const Endpoint = host.Endpoint;
pub const systemBackend = host.systemBackend;
pub const controlled = host.controlled;
pub const finished = host.finished;

pub inline fn pollMany(invocations: []const *Invocation, ctx: *rt.Context, timeout_ms: i32) rt.Failure!void {
    return rt.forward(.pollMany, .{ invocations, ctx, timeout_ms });
}
pub inline fn stopStarted(ctx: *rt.Context, starter: u64) void {
    rt.forward(.stopStarted, .{ ctx, starter });
}

fn unavailable(comptime name: []const u8) noreturn {
    @compileError("cli." ++ name ++ " is not available to an extension under run-native or --shared; use grappa build");
}
pub const newClient = unavailable("newClient");
pub const extend = unavailable("extend");
pub const newCommand = unavailable("newCommand");
pub const createCommand = unavailable("createCommand");
pub const streaming = unavailable("streaming");
pub const launchCommand = unavailable("launchCommand");
pub const pipe = unavailable("pipe");
pub const startPipeline = unavailable("startPipeline");
pub const missing = unavailable("missing");
pub const runWords = unavailable("runWords");

comptime {
    for (@typeInfo(host).@"struct".decl_names) |name| {
        if (!@hasDecl(@This(), name)) @compileError("hosted/cli.zig lacks " ++ name);
    }
}
