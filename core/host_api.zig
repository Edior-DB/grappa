//! The interface between `grappa` and a program it loads (`run-native`). Both
//! sides compile this file and take the value types from `runtime.zig`; the
//! program analyzes only the types and the few inline helpers, so it does not
//! compile the runtime.
//!
//! The two sides number Zig error values separately, so only C functions and
//! plain data cross: the checks at the end of this file enforce it.
const std = @import("std");
const core = @import("runtime.zig");
const cli = @import("cli.zig");
const terminal = @import("terminal.zig");

/// The calls a program makes into its host. Each is a function of
/// `runtime.zig` or `cli.zig` with its signature, except those in `Signature`.
pub const Op = enum {
    // generated code
    list, lick, put, push, at, call, unary, binary, send, sendImplicit, sendCommandWords,
    globalCli, usesCommandFallback, hasMessage, class, makeClosure, define,
    setPath, getPath, runBare, runCup, loadCompiledCup, loadStaticCup, mergeCup,
    recover, step, panic, loadLibrary,
    // extensions
    makeEnv, installMethod, cupSetLocals, cupRestrictExports, wrapCup, isLoaded,
    copyText, copyBytes, ownBytes, setNative, supportsName, fileInfo,
    processValue, processTable, isCommandResult, commandResult, pollMany,
    stopStarted,
};

/// Signatures that differ from the runtime's own: a `Code`, which may hold a
/// Zig function, becomes a C one, and an error becomes its status.
const own = struct {
    fn makeClosure(_: *core.Context, _: core.ExternBody, _: *core.Env, _: []const core.Parameter) core.Failure!core.Value {
        unreachable;
    }
    fn runUnit(_: *core.Context, _: core.ExternBody, _: []const u8, _: core.UnitMeta) core.Failure!core.Value {
        unreachable;
    }
    fn recover(_: *core.Context, _: c_int) core.Failure!core.Value {
        unreachable;
    }
    fn panic(_: []const u8, _: ?usize) void {}
};

pub fn Signature(comptime op: Op) type {
    @setEvalBranchQuota(1 << 24);
    return switch (op) {
        .makeClosure => @TypeOf(own.makeClosure),
        .runBare, .runCup => @TypeOf(own.runUnit),
        .recover => @TypeOf(own.recover),
        .panic => @TypeOf(own.panic),
        .step => @TypeOf(core.pipeline.step),
        .pollMany => @TypeOf(cli.pollMany),
        .stopStarted => @TypeOf(cli.stopStarted),
        else => @TypeOf(@field(core, @tagName(op))),
    };
}
pub fn Args(comptime op: Op) type {
    @setEvalBranchQuota(1 << 24);
    return std.meta.ArgsTuple(Signature(op));
}
pub fn Result(comptime op: Op) type {
    @setEvalBranchQuota(1 << 24);
    return @typeInfo(Signature(op)).@"fn".return_type.?;
}
pub fn Payload(comptime op: Op) type {
    @setEvalBranchQuota(1 << 24);
    return switch (@typeInfo(Result(op))) {
        .error_union => |info| info.payload,
        else => Result(op),
    };
}

/// One entry: `args` points to `Args(op)`, `out` to `Payload(op)`; the result
/// is the status enum of `runtime.status`.
pub const Entry = *const fn (args: *const anyopaque, out: *anyopaque) callconv(.c) c_int;
pub const Table = [@typeInfo(Op).@"enum".field_names.len]Entry;

/// An `--ext` extension, which is compiled into the program.
pub const StaticCup = extern struct {
    name: [*]const u8,
    name_len: usize,
    register: *const fn (*core.Context) callconv(.c) c_int,
};

/// What a program hands to its host. `abi` and `compiler` come first and are
/// read before anything else.
pub const Program = extern struct {
    abi: c_int,
    compiler: [*:0]const u8,
    layout: u64,
    bind: *const fn (*const Table) callconv(.c) void,
    body: core.ExternBody,
    source: [*]const u8,
    source_len: usize,
    cups: [*]const StaticCup,
    cup_count: usize,
};

/// A digest of the memory layout both sides rely on.
pub const layout: u64 = blk: {
    @setEvalBranchQuota(1 << 20);
    var hash: u64 = @backingInt(@import("builtin").mode);
    for (.{ core.Value, core.Object, core.Object.Payload, core.Env, core.Frame, core.Context, core.Argument, core.Parameter, core.Roots, core.UnitMeta, core.CupLocal, core.Evaluation, core.Native, cli.Invocation, terminal.Session }) |T| {
        hash = (hash *% 1099511628211) ^ @sizeOf(T);
        hash = (hash *% 1099511628211) ^ @alignOf(T);
        if (@typeInfo(T) == .@"struct") for (@typeInfo(T).@"struct".field_names) |name| {
            hash = (hash *% 1099511628211) ^ @offsetOf(T, name);
        };
    }
    break :blk hash;
};

/// Reject a type through which a Zig error or a Zig-convention function could
/// pass from one side to the other. `skip` lists types not looked into.
fn crossable(comptime T: type, comptime skip: []const type, comptime seen: *[]const type) void {
    for (skip ++ seen.*) |known| if (T == known) return;
    seen.* = seen.* ++ .{T};
    switch (@typeInfo(T)) {
        .error_set, .error_union, .@"fn" => @compileError("may not cross between grappa and a program: " ++ @typeName(T)),
        .pointer => |info| switch (@typeInfo(info.child)) {
            .@"fn" => |function| {
                if (std.meta.activeTag(function.attrs.@"callconv") != std.meta.activeTag(@typeInfo(fn () callconv(.c) void).@"fn".attrs.@"callconv"))
                    @compileError("a function crossing between grappa and a program must be callconv(.c): " ++ @typeName(T));
                for (function.param_types) |param| crossable(param.?, skip, seen);
                crossable(function.return_type.?, skip, seen);
            },
            else => crossable(info.child, skip, seen),
        },
        .optional => |info| crossable(info.child, skip, seen),
        .array => |info| crossable(info.child, skip, seen),
        .@"struct" => |info| for (info.field_types) |Field| crossable(Field, skip, seen),
        .@"union" => |info| for (info.field_types) |Field| crossable(Field, skip, seen),
        else => {},
    }
}

comptime {
    @setEvalBranchQuota(1 << 24);
    // Objects both sides reach through a pointer are checked once, below.
    const heap = [_]type{ core.Context, core.Object, core.Env, cli.Invocation };
    var seen: []const type = &.{};
    for (std.enums.values(Op)) |op| {
        for (@typeInfo(Signature(op)).@"fn".param_types) |Param| crossable(Param.?, &heap, &seen);
        crossable(Payload(op), &heap, &seen);
    }
    crossable(Program, &heap, &seen);
    // What the heap holds. The exceptions are never used in a loaded program:
    // there is no interpreter (`SourceActions`, `interpreted` code), its code
    // is all `.external`, its static cups are all `.external`, and only the
    // host runs a terminal session. `Allocator` returns no errors, and compiled
    // cups already call the host's.
    const unused = [_]type{
        std.mem.Allocator,
        core.SourceActions,
        @FieldType(core.Code, "native"),
        @FieldType(core.Code, "interpreted"),
        @FieldType(core.StaticCup, "register"),
        @FieldType(terminal.Session, "callback"),
    };
    var reached: []const type = &.{};
    for (.{ core.Context, core.Object, core.Env, cli.Invocation }) |T| {
        for (@typeInfo(T).@"struct".field_types) |Field| crossable(Field, &unused, &reached);
    }
}
