//! What a program imports as `runtime.zig` when it runs inside `grappa`
//! (`run-native`): the same names. Types and functions without state are the
//! runtime's own, compiled in; everything else goes through the host's table.
const std = @import("std");
const core = @import("host/runtime.zig");
const host_cli = @import("host/cli.zig");
const api = @import("host/host_api.zig");

pub const cup_library = core.cup_library;
pub const Library = cup_library.Library;
pub const Context = core.Context;
pub const Env = core.Env;
pub const Frame = core.Frame;
pub const Value = core.Value;
pub const Failure = core.Failure;
pub const Body = core.Body;
pub const ExternBody = core.ExternBody;
pub const Argument = core.Argument;
pub const Parameter = core.Parameter;
pub const UnitMeta = core.UnitMeta;
pub const CupLocal = core.CupLocal;
pub const Cup = core.Cup;
pub const Op = core.Op;
pub const Object = core.Object;
pub const Native = core.Native;
pub const Code = core.Code;
pub const SourceActions = core.SourceActions;
pub const StaticCup = core.StaticCup;
pub const Evaluation = core.Evaluation;
pub const Roots = core.Roots;
pub const process = core.process;
pub const status = core.status;
pub const exportCup = core.exportCup;
pub const truth = core.truth;
pub const transfer = core.transfer;
pub const discard = core.discard;
pub const is = core.is;
pub const isMixin = core.isMixin;
pub const text = core.text;
pub const pathText = core.pathText;
pub const argValue = core.argValue;
pub const nativeOf = core.nativeOf;
/// The host's token, which it writes beside this file: computing it here
/// would cost seconds of compile time.
pub const abi_token: c_int = @import("token.zig").value;
pub const arity = core.arity;
pub const cliValue = core.cliValue;
pub const equal = core.equal;
pub const chainMethod = core.chainMethod;
pub const isBuiltinName = core.isBuiltinName;
pub const fileFlags = core.fileFlags;
pub const Program = api.Program;
pub const StaticCupEntry = api.StaticCup;
pub const layout = api.layout;
/// The stages of a pipeline run in the host.
pub const pipeline = struct {
    pub const Stage = core.pipeline.Stage;
    pub const Site = core.pipeline.Site;
    pub const Processes = core.pipeline.Processes;
    pub const Lines = core.pipeline.Lines;
    pub const Cursor = core.pipeline.Cursor;
    pub inline fn step(ctx: *Context, input: Value, stage: Stage, argument: Value) Failure!Value {
        return forward(.step, .{ ctx, input, stage, argument });
    }
};

var table: *const api.Table = undefined;

pub fn bind(entries: *const api.Table) callconv(.c) void {
    table = entries;
}

/// A call into the host. An error comes back as a status, and is raised again
/// here as this program's own error value.
pub inline fn forward(comptime op: api.Op, args: api.Args(op)) api.Result(op) {
    @setEvalBranchQuota(1 << 24);
    var out: api.Payload(op) = undefined;
    const code = table[@backingInt(op)](@ptrCast(&args), @ptrCast(&out));
    if (@typeInfo(api.Result(op)) == .error_union) {
        const ctx: *Context = args[if (@TypeOf(args[0]) == *Context) 0 else 1];
        if (code != 0) try ctx.fromStatus(code);
    }
    return out;
}

fn panicked(message: []const u8, address: ?usize) noreturn {
    forward(.panic, .{ message, address orelse @returnAddress() });
    unreachable;
}
pub const panic = std.debug.FullPanic(panicked);

/// The C form of a generated function.
pub fn external(comptime body: Body) ExternBody {
    return &struct {
        fn run(ctx: *Context, parent: ?*Env, self: *const Value, args: [*]const Value, count: usize, out: *Value) callconv(.c) c_int {
            out.* = body(ctx, parent, self.*, args[0..count]) catch |err| return core.status(err);
            return 0;
        }
    }.run;
}

/// The table's form of an `--ext` extension's registration.
pub fn staticCup(comptime name: []const u8, comptime register: fn (*Context) Failure!void) api.StaticCup {
    return .{ .name = name.ptr, .name_len = name.len, .register = &struct {
        fn run(ctx: *Context) callconv(.c) c_int {
            register(ctx) catch |err| return core.status(err);
            return 0;
        }
    }.run };
}

/// Code is taken at compile time, to make a Zig function a C one.
fn crossing(comptime code: Code) ExternBody {
    return switch (code) {
        .external => |body| body,
        .native => |body| external(body),
        .interpreted => @compileError("interpreted code cannot be made under run-native"),
    };
}

pub inline fn makeClosure(ctx: *Context, comptime code: Code, env: *Env, params: []const Parameter) Failure!Value {
    return forward(.makeClosure, .{ ctx, crossing(code), env, params });
}
pub inline fn closure(ctx: *Context, comptime body: Body, env: *Env, params: []const Parameter) Failure!Value {
    return forward(.makeClosure, .{ ctx, external(body), env, params });
}
pub inline fn runBare(ctx: *Context, comptime code: Code, path: []const u8, meta: UnitMeta) Failure!Value {
    return forward(.runBare, .{ ctx, crossing(code), path, meta });
}
pub inline fn runCup(ctx: *Context, comptime code: Code, path: []const u8, meta: UnitMeta) Failure!Value {
    return forward(.runCup, .{ ctx, crossing(code), path, meta });
}
pub inline fn recover(ctx: *Context, err: Failure) Failure!Value {
    return forward(.recover, .{ ctx, core.status(err) });
}
pub inline fn recoverHost(ctx: *Context, err: Failure) Failure!Value {
    if (err == error.Cancelled or err == error.OutOfMemory) return err;
    return recover(ctx, err);
}
pub inline fn list(ctx: *Context) Failure!Value {
    return forward(.list, .{ ctx });
}
pub inline fn lick(ctx: *Context, name: Value, attributes: Value, inner: Value) Failure!Value {
    return forward(.lick, .{ ctx, name, attributes, inner });
}
pub inline fn put(ctx: *Context, container: Value, key: Value, value: Value, keyed: bool) Failure!void {
    return forward(.put, .{ ctx, container, key, value, keyed });
}
pub inline fn push(ctx: *Context, container: Value, value: Value) Failure!void {
    return forward(.push, .{ ctx, container, value });
}
pub inline fn at(ctx: *Context, container: Value, key: Value) Failure!Value {
    return forward(.at, .{ ctx, container, key });
}
pub inline fn call(ctx: *Context, callable: Value, receiver: Value, arguments: []const Argument) Failure!Value {
    return forward(.call, .{ ctx, callable, receiver, arguments });
}
pub inline fn unary(ctx: *Context, op: Op, value: Value) Failure!Value {
    return forward(.unary, .{ ctx, op, value });
}
pub inline fn binary(ctx: *Context, op: Op, a: Value, b: Value) Failure!Value {
    return forward(.binary, .{ ctx, op, a, b });
}
pub inline fn send(ctx: *Context, recv: Value, name: []const u8, args: ?[]const Argument) Failure!Value {
    return forward(.send, .{ ctx, recv, name, args });
}
pub inline fn sendImplicit(ctx: *Context, self: Value, name: []const u8, args: ?[]const Argument) Failure!Value {
    return forward(.sendImplicit, .{ ctx, self, name, args });
}
pub inline fn sendCommandWords(ctx: *Context, recv: Value, program: []const u8, words: []const []const u8, forced: bool) Failure!Value {
    return forward(.sendCommandWords, .{ ctx, recv, program, words, forced });
}
pub inline fn globalCli(ctx: *Context, name: []const u8) ?Value {
    return forward(.globalCli, .{ ctx, name });
}
pub inline fn usesCommandFallback(ctx: *Context, recv: Value, selector: []const u8) bool {
    return forward(.usesCommandFallback, .{ ctx, recv, selector });
}
pub inline fn hasMessage(ctx: *Context, recv: Value, name: []const u8) bool {
    return forward(.hasMessage, .{ ctx, recv, name });
}
pub inline fn supportsName(ctx: *Context, receiver: Value, name: []const u8) bool {
    return forward(.supportsName, .{ ctx, receiver, name });
}
pub inline fn class(ctx: *Context, parent: Value, constructor: Value) Failure!Value {
    return forward(.class, .{ ctx, parent, constructor });
}
pub inline fn define(ctx: *Context, target: Value, name: []const u8, value: Value) Failure!void {
    return forward(.define, .{ ctx, target, name, value });
}
pub inline fn installMethod(ctx: *Context, target: Value, name: []const u8, method: Value) Failure!Value {
    return forward(.installMethod, .{ ctx, target, name, method });
}
pub inline fn setPath(ctx: *Context, value: Value, name: []const u8, field: Value) Failure!void {
    return forward(.setPath, .{ ctx, value, name, field });
}
pub inline fn getPath(value: Value, name: []const u8) Value {
    return forward(.getPath, .{ value, name });
}
pub inline fn loadCompiledCup(ctx: *Context, path: []const u8) Failure!Value {
    return forward(.loadCompiledCup, .{ ctx, path });
}
pub inline fn loadStaticCup(ctx: *Context, name: []const u8) Failure!Value {
    return forward(.loadStaticCup, .{ ctx, name });
}
pub inline fn loadLibrary(ctx: *Context, anchor: ?*const anyopaque, file: []const u8, key: []const u8, how: cup_library.How) Failure!Value {
    return forward(.loadLibrary, .{ ctx, anchor, file, key, how });
}
/// A `--shared` load: the library is looked for from the image this is in.
pub inline fn loadCup(ctx: *Context, file: []const u8, key: []const u8, how: cup_library.How) Failure!Value {
    const executable = @hasDecl(@import("root"), "grappa_executable");
    return loadLibrary(ctx, if (executable) null else @ptrCast(&table), file, key, how);
}
pub inline fn mergeCup(ctx: *Context, cup: Value) Failure!void {
    return forward(.mergeCup, .{ ctx, cup });
}
pub inline fn cupSetLocals(ctx: *Context, locals: []const CupLocal) Failure!void {
    return forward(.cupSetLocals, .{ ctx, locals });
}
pub inline fn cupRestrictExports(ctx: *Context, names: []const []const u8) Failure!void {
    return forward(.cupRestrictExports, .{ ctx, names });
}
pub inline fn wrapCup(ctx: *Context, path: []const u8, meta: UnitMeta) Failure!Value {
    return forward(.wrapCup, .{ ctx, path, meta });
}
pub inline fn isLoaded(ctx: *Context, path: []const u8) bool {
    return forward(.isLoaded, .{ ctx, path });
}
pub inline fn makeEnv(ctx: *Context, parent: ?*Env, locals: usize) Failure!*Env {
    return forward(.makeEnv, .{ ctx, parent, locals });
}
pub inline fn copyText(ctx: *Context, value: []const u8) Failure!Value {
    return forward(.copyText, .{ ctx, value });
}
pub inline fn copyBytes(ctx: *Context, value: []const u8) Failure!Value {
    return forward(.copyBytes, .{ ctx, value });
}
pub inline fn ownBytes(ctx: *Context, bytes: []u8) Failure!Value {
    return forward(.ownBytes, .{ ctx, bytes });
}
pub inline fn setNative(ctx: *Context, value: Value, native: Native) Failure!void {
    return forward(.setNative, .{ ctx, value, native });
}
pub inline fn fileInfo(ctx: *Context, parent: []const u8, name: []const u8, kind: ?[]const u8, size: ?i64, modified: ?i64) Failure!Value {
    return forward(.fileInfo, .{ ctx, parent, name, kind, size, modified });
}
pub inline fn processValue(ctx: *Context, pid: i64) Failure!Value {
    return forward(.processValue, .{ ctx, pid });
}
pub inline fn processTable(ctx: *Context, snapshot: process.Snapshot) Failure!Value {
    return forward(.processTable, .{ ctx, snapshot });
}
pub inline fn isCommandResult(ctx: *Context, value: Value) bool {
    return forward(.isCommandResult, .{ ctx, value });
}
pub inline fn commandResult(ctx: *Context, pid: std.posix.pid_t, exit_code: ?u8, signal: ?std.posix.SIG, stdout: Value, stderr: Value, output_format: ?host_cli.Format) Failure!Value {
    return forward(.commandResult, .{ ctx, pid, exit_code, signal, stdout, stderr, output_format });
}

fn unavailable(comptime name: []const u8) noreturn {
    @compileError("rt." ++ name ++ " is not available under run-native or --shared; use grappa build");
}
pub const entry = unavailable("entry");
pub const entryCode = unavailable("entryCode");
pub const entryStatic = unavailable("entryStatic");
pub const run = unavailable("run");
pub const runStatic = unavailable("runStatic");
pub const said = unavailable("said");
pub const builtinNames = unavailable("builtinNames");
pub const formatOwned = unavailable("formatOwned");

comptime {
    for (@typeInfo(core).@"struct".decl_names) |name| {
        if (!@hasDecl(@This(), name)) @compileError("hosted/runtime.zig lacks " ++ name);
    }
}
