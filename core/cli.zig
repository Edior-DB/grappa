const std = @import("std");
const builtin = @import("builtin");
const rt = @import("runtime.zig");
const os = @import("cli_linux.zig");
const git_status = @import("git_status.zig");
const command_pipeline = @import("command_pipeline.zig");
const Context = rt.Context;
const Value = rt.Value;
const Failure = rt.Failure;
const eql = std.mem.eql;
pub const Child = os.Child;

pub const Backend = enum {
    linux_v1,

    fn version(backend: Backend) i64 {
        return switch (backend) {
            .linux_v1 => 1,
        };
    }

    fn osName(backend: Backend) []const u8 {
        return switch (backend) {
            .linux_v1 => "linux",
        };
    }
};

pub fn systemBackend() ?Backend {
    return if (builtin.os.tag == .linux) .linux_v1 else null;
}

pub const Client = struct {
    requested_version: i64 = 1,
    backend: ?Backend = null,
    settings: Settings = .{},
    bash: BashContext = .{},
    streaming: bool = false,

    pub fn get(client: Client, name: []const u8) Value {
        if (eql(u8, name, "version")) return .{ .integer = client.requested_version };
        if (eql(u8, name, "os")) {
            if (client.backend) |backend| return .{ .string = backend.osName() };
        }
        return .nil;
    }
};

pub const Stream = union(enum) { default, inherit, discard, capture, pipe, file: Value };

pub const Format = enum {
    git_status_v1,

    pub fn name(format: Format) []const u8 {
        return switch (format) {
            .git_status_v1 => "git-status-v1-z",
        };
    }
};

const Override = struct { name: Value, value: Value };

// Receiver-scoped Bash state. `cd`, `export`, `unset`, and `source` on a CLI
// receiver persist here so later commands on the same receiver see the new
// working directory and environment. The Grappa process's own working
// directory and environment stay untouched. Environment overrides reuse the
// Settings convention: a `nil` value removes the variable.
pub const BashContext = struct {
    cwd: Value = .nil,
    environment: []Override = &.{},

    pub fn engaged(context: BashContext) bool {
        return context.cwd != .nil or context.environment.len != 0;
    }

    pub fn trace(context: BashContext, ctx: *Context) void {
        ctx.mark(context.cwd);
        for (context.environment) |item| {
            ctx.mark(item.name);
            ctx.mark(item.value);
        }
    }

    pub fn release(context: BashContext, a: std.mem.Allocator) void {
        a.free(context.environment);
    }
};

pub const Settings = struct {
    cwd: Value = .nil,
    environment: []Override = &.{},
    streams: [3]Stream = @splat(.default),
    capture_limit: usize = 8 * 1024 * 1024,

    pub fn trace(settings: Settings, ctx: *Context) void {
        ctx.mark(settings.cwd);
        for (settings.environment) |item| {
            ctx.mark(item.name);
            ctx.mark(item.value);
        }
        for (settings.streams) |stream| {
            if (stream == .file) ctx.mark(stream.file);
        }
    }

    pub fn release(settings: Settings, a: std.mem.Allocator) void {
        a.free(settings.environment);
    }
};

pub const Command = struct {
    program: Value,
    args: []Value = &.{},
    settings: Settings = .{},
    format: ?Format = null,

    pub fn get(command: Command, name: []const u8) Value {
        if (eql(u8, name, "program")) return command.program;
        if (eql(u8, name, "cwd")) return command.settings.cwd;
        if (eql(u8, name, "format")) return if (command.format) |format| .{ .string = format.name() } else .nil;
        return .nil;
    }

    pub fn trace(command: Command, ctx: *Context) void {
        ctx.mark(command.program);
        for (command.args) |value| ctx.mark(value);
        command.settings.trace(ctx);
    }

    pub fn release(command: Command, a: std.mem.Allocator) void {
        a.free(command.args);
        command.settings.release(a);
    }

    pub fn argv(command: Command, ctx: *Context) Failure!Value {
        const result = try rt.list(ctx);
        for (command.args) |value| try rt.push(ctx, result, value);
        return result;
    }
};

pub const Invocation = struct {
    child: os.Child,
    streams: [3]Value = @splat(.nil),
    result: Value = .nil,
    /// The child's `Process` observation value (shell-objects.md §8), built
    /// at launch. A `snapshot` on it works while the child runs and fails
    /// `no such process` after reaping; the field itself is identity.
    process: Value = .nil,
    format: ?Format = null,
    /// The evaluation that started the child (`Context.evaluation`).
    starter: u64 = 0,

    pub fn get(invocation: *const Invocation, name: []const u8) Value {
        if (eql(u8, name, "pid")) return .{ .integer = invocation.child.id };
        if (eql(u8, name, "result")) return invocation.result;
        if (eql(u8, name, "process")) return invocation.process;
        const channel = std.meta.stringToEnum(os.Channel, name) orelse return .nil;
        return invocation.streams[@backingInt(channel)];
    }

    pub fn trace(invocation: *const Invocation, ctx: *Context) void {
        for (invocation.streams) |stream| ctx.mark(stream);
        ctx.mark(invocation.result);
        ctx.mark(invocation.process);
    }

    pub fn wait(invocation: *Invocation, ctx: *Context) Failure!Value {
        if (invocation.result == .nil) invocation.result = try invocation.child.wait(ctx, invocation.format);
        return invocation.result;
    }

    pub fn cancel(invocation: *Invocation, a: std.mem.Allocator) void {
        invocation.child.cancel(a);
    }

    /// Stop the child and free what the invocation owns, before it is freed.
    pub fn release(invocation: *Invocation, a: std.mem.Allocator) void {
        invocation.cancel(a);
        if (invocation.child.fault) |message| a.free(message);
    }
};

/// The controlled invocation behind a `Process` value, or null when the
/// value is not a controlled process.
pub fn controlled(value: rt.Value) ?*Invocation {
    if (!rt.is(value, .process)) return null;
    return value.object.payload.process.controlled;
}

/// True once the child is reaped and every output stream is closed, or it
/// was stopped on a failure, so `wait` answers without blocking.
pub fn finished(invocation: *const Invocation) bool {
    const child = &invocation.child;
    if (child.fault != null) return true;
    return child.status != null and child.fds[1] < 0 and child.fds[2] < 0;
}

/// Stop every child the evaluation `starter` started and that still runs. One
/// that has finished keeps its result and its unread output.
pub fn stopStarted(ctx: *Context, starter: u64) void {
    var next = ctx.objects;
    while (next) |object| : (next = object.next) {
        if (object.payload != .process) continue;
        const invocation = object.payload.process.controlled orelse continue;
        if (invocation.starter != starter or invocation.result != .nil or finished(invocation)) continue;
        invocation.cancel(ctx.a);
    }
}

/// Service every child in one poll(2) (`os.pollManyIsolated`): one child's
/// failure belongs to that process, not to whoever happens to be waiting.
pub fn pollMany(invocations: []const *Invocation, ctx: *Context, timeout_ms: i32) Failure!void {
    var start: usize = 0;
    var first = true;
    while (start < invocations.len) {
        var children: [128]*os.Child = undefined;
        var count: usize = 0;
        while (start < invocations.len and count < children.len) : (start += 1) {
            children[count] = &invocations[start].child;
            count += 1;
        }
        try os.pollManyIsolated(children[0..count], ctx, if (first) timeout_ms else 0);
        first = false;
    }
}

pub const Endpoint = struct {
    invocation: Value,
    channel: os.Channel,

    pub fn read(endpoint: Endpoint, ctx: *Context, count: Value) Failure!Value {
        if (endpoint.channel == .stdin) return ctx.fail("command stdin is write-only");
        const size = if (count == .integer) std.math.cast(usize, count.integer) else null;
        const n = size orelse return ctx.fail("command read size must be a nonnegative integer");
        if (n == 0) return .nil;
        return endpoint.child().read(ctx, endpoint.channel, n);
    }

    /// One read filling `out` for the borrowing line adapters
    /// (shell-objects.md §9): the same guards as `read` with no Bytes value.
    pub fn readInto(endpoint: Endpoint, ctx: *Context, out: []u8) rt.Failure!usize {
        if (endpoint.channel == .stdin) return ctx.fail("command stdin is write-only");
        if (out.len == 0) return 0;
        return endpoint.child().readInto(ctx, endpoint.channel, out);
    }

    pub fn write(endpoint: Endpoint, ctx: *Context, value: Value) Failure!Value {
        if (endpoint.channel != .stdin) return ctx.fail("command output is read-only");
        const bytes = rt.text(value) orelse if (rt.is(value, .bytes)) value.object.payload.bytes else return ctx.fail("command stdin expects a string or Bytes");
        const child_state = endpoint.child();
        if (child_state.fds[0] < 0) return ctx.fail("command stdin is closed");
        return .{ .integer = @intCast(try child_state.write(ctx, bytes)) };
    }

    pub fn close(endpoint: Endpoint, a: std.mem.Allocator) void {
        endpoint.child().closeStream(a, endpoint.channel);
    }

    fn child(endpoint: Endpoint) *os.Child {
        return &endpoint.invocation.object.payload.process.controlled.?.child;
    }
};

fn string(ctx: *Context, value: Value) Failure![]const u8 {
    const bytes = rt.text(value) orelse return ctx.fail("expected a command string");
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return ctx.fail("a command string cannot contain NUL");
    return bytes;
}

/// A working-directory setting accepts a string or a `Path` value
/// (shell-objects.md §4.4).
fn cwdString(ctx: *Context, value: Value) Failure![]const u8 {
    const bytes = rt.pathText(value) orelse return ctx.fail("working directory must be a string or Path");
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) return ctx.fail("a command string cannot contain NUL");
    return bytes;
}

fn bind(ctx: *Context, args: []const rt.Argument, comptime names: []const []const u8) Failure![names.len]Value {
    var values: [names.len]Value = @splat(.nil);
    var present: [names.len]bool = @splat(false);
    var next: usize = 0;
    for (args) |argument| {
        const index = if (argument.name) |name|
            for (names, 0..) |candidate, i| {
                if (eql(u8, name, candidate)) break i;
            } else return ctx.fail("unknown CLI argument name")
        else index: {
            while (next < names.len and present[next]) next += 1;
            break :index next;
        };
        if (index == names.len) return ctx.fail("too many CLI arguments");
        if (present[index]) return ctx.fail("duplicate CLI argument");
        values[index] = argument.value;
        present[index] = true;
    }
    return values;
}

pub fn newClient(ctx: *Context, args: []const rt.Argument) Failure!Value {
    const values = try bind(ctx, args, &.{ "version", "options" });
    var state: Client = .{};
    errdefer state.settings.release(ctx.a);
    if (values[0] != .nil) {
        if (values[0] != .integer or values[0].integer < 1) return ctx.fail("CLI version must be a positive integer");
        state.requested_version = values[0].integer;
    }
    if (values[1] != .nil) try options(ctx, &state.settings, values[1]);
    return .{ .object = try ctx.object(.{ .cli = state }) };
}

pub fn extend(ctx: *Context, receiver: Value, args: []const rt.Argument) Failure!Value {
    if (!rt.is(receiver, .cli)) return ctx.fail("a CLI backend extends a CLI object");
    if (args.len != 1 or args[0].name != null) return ctx.fail("extend expects a CLI backend mixin");
    if (args[0].value == .nil and systemBackend() == null) return ctx.fail("CLI has no backend for this OS");
    if (!rt.is(args[0].value, .cli_mixin)) return ctx.fail("extend expects a CLI backend mixin");
    const backend = args[0].value.object.payload.cli_mixin;
    const state = &receiver.object.payload.cli;
    if (state.requested_version != backend.version()) return ctx.fail("CLI backend does not support the requested interface version");
    if (state.backend) |pinned| {
        if (pinned != backend) return ctx.fail("CLI backend is already pinned");
    }
    state.backend = backend;
    return receiver;
}

pub fn newCommand(ctx: *Context, args: []const rt.Argument) Failure!Value {
    const values = try bind(ctx, args, &.{ "program", "argv", "options" });
    var arguments: []const Value = &.{};
    if (values[1] != .nil) {
        if (!rt.is(values[1], .collection) or values[1].object.payload.collection.table)
            return ctx.fail("command argv must be a tuple of strings");
        arguments = values[1].object.payload.collection.items.items;
    }
    var settings: Settings = .{};
    errdefer settings.release(ctx.a);
    if (values[2] != .nil) try options(ctx, &settings, values[2]);
    return createCommand(ctx, values[0], arguments, settings, null);
}

pub fn createCommand(ctx: *Context, program: Value, args: []const Value, settings: Settings, format: ?Format) Failure!Value {
    if ((try string(ctx, program)).len == 0) return ctx.fail("command program cannot be empty");
    if (settings.cwd != .nil and (try cwdString(ctx, settings.cwd)).len == 0) return ctx.fail("working directory cannot be empty");
    for (args) |value| _ = try string(ctx, value);
    const argv = try ctx.a.dupe(Value, args);
    errdefer ctx.a.free(argv);
    return .{ .object = try ctx.object(.{ .command = .{ .program = program, .args = argv, .settings = settings, .format = format } }) };
}

const Option = enum { cwd, env, stdin, stdout, stderr, captureLimit };

fn options(ctx: *Context, settings: *Settings, value: Value) Failure!void {
    if (!rt.is(value, .collection) or !value.object.payload.collection.table)
        return ctx.fail("command options must be a table");
    for (value.object.payload.collection.entries.items) |entry| {
        const name = rt.text(entry.key) orelse return ctx.fail("command option name must be a string");
        const key = std.meta.stringToEnum(Option, name) orelse return ctx.fail("unknown command option");
        switch (key) {
            .cwd => {
                if (entry.value != .nil and (try cwdString(ctx, entry.value)).len == 0) return ctx.fail("working directory cannot be empty");
                settings.cwd = entry.value;
            },
            .env => settings.environment = try overrides(ctx, entry.value),
            .stdin, .stdout, .stderr => {
                const index: usize = switch (key) {
                    .stdin => 0,
                    .stdout => 1,
                    .stderr => 2,
                    else => unreachable,
                };
                settings.streams[index] = try streamOption(ctx, entry.value, index);
            },
            .captureLimit => {
                if (entry.value != .integer) return ctx.fail("captureLimit must be a nonnegative integer");
                settings.capture_limit = std.math.cast(usize, entry.value.integer) orelse
                    return ctx.fail("captureLimit must be a nonnegative integer");
            },
        }
    }
}

fn overrides(ctx: *Context, value: Value) Failure![]Override {
    if (value == .nil) return &.{};
    if (!rt.is(value, .collection) or !value.object.payload.collection.table)
        return ctx.fail("command env must be a table");
    const entries = value.object.payload.collection.entries.items;
    const result = try ctx.a.alloc(Override, entries.len);
    errdefer ctx.a.free(result);
    for (entries, result) |entry, *item| {
        const key = try string(ctx, entry.key);
        if (key.len == 0 or std.mem.indexOfScalar(u8, key, '=') != null)
            return ctx.fail("invalid environment variable name");
        if (entry.value != .nil) _ = try string(ctx, entry.value);
        item.* = .{ .name = entry.key, .value = entry.value };
    }
    return result;
}

fn streamOption(ctx: *Context, value: Value, index: usize) Failure!Stream {
    if (value == .nil) return .default;
    if (rt.is(value, .file)) return .{ .file = value };
    const name = rt.text(value) orelse return ctx.fail("command stream must be a File or a stream policy");
    if (eql(u8, name, "inherit")) return .inherit;
    if (eql(u8, name, "discard")) return .discard;
    if (eql(u8, name, "capture") and index != 0) return .capture;
    return ctx.fail("unsupported command stream policy");
}

pub fn streaming(ctx: *Context, receiver: Value) Failure!Value {
    var client = receiver.object.payload.cli;
    if (client.streaming) return receiver;
    client.streaming = true;
    client.settings.environment = try ctx.a.dupe(Override, client.settings.environment);
    errdefer client.settings.release(ctx.a);
    // Deep-copy the Bash context too, so state updates on the streaming copy
    // never mutate the original receiver's environment overrides.
    client.bash.environment = try ctx.a.dupe(Override, client.bash.environment);
    errdefer client.bash.release(ctx.a);
    return .{ .object = try ctx.object(.{ .cli = client }) };
}

pub fn launchCommand(ctx: *Context, receiver: Value, args: []const rt.Argument, stream: bool) Failure!Value {
    const values = try bind(ctx, args, &.{"command"});
    if (!rt.is(values[0], .command)) return ctx.fail(if (stream) "CLI start expects a Command" else "CLI run expects a Command");
    const spec = &values[0].object.payload.command;
    return launch(ctx, receiver, values[0], rt.text(spec.program).?, spec.args, spec.settings, true, stream, spec.format);
}

pub fn pipe(ctx: *Context, receiver: Value, args: []const rt.Argument) Failure!Value {
    const values = try bind(ctx, args, &.{ "command", "input", "stdin", "stdout", "requireSuccess" });
    if (!rt.is(values[0], .command)) return ctx.fail("CLI pipe expects a Command");
    if (values[4] != .nil and values[4] != .boolean) return ctx.fail("requireSuccess must be Boolean");
    return command_pipeline.create(ctx, receiver, values[0], values[1], values[2], values[3], values[4] != .boolean or values[4].boolean);
}

pub fn startPipeline(ctx: *Context, receiver: Value, command: Value, feed_input: bool) Failure!Child {
    const spec = &command.object.payload.command;
    var settings = spec.settings;
    if (feed_input) {
        settings.streams[0] = .pipe;
    } else if (settings.streams[0] == .default) {
        settings.streams[0] = .discard;
    }
    settings.streams[1] = .pipe;
    if (settings.streams[2] == .default) settings.streams[2] = .capture;
    return spawn(ctx, receiver, command, rt.text(spec.program).?, spec.args, settings, true, spec.format);
}

// Bash builtins have no executable to find with PATH. Run them inside Bash so their
// argument handling, exit status, and input follow Bash's own rules.
const bash_builtins = std.StaticStringMap(void).initComptime(.{
    .{ "true", {} },     .{ "false", {} },   .{ ":", {} },       .{ "[", {} },
    .{ "test", {} },     .{ "printf", {} },  .{ "echo", {} },    .{ "read", {} },
    .{ "cd", {} },       .{ "pwd", {} },     .{ "export", {} },  .{ "unset", {} },
    .{ "source", {} },   .{ "eval", {} },    .{ "exec", {} },    .{ "exit", {} },
    .{ "type", {} },     .{ "command", {} }, .{ "builtin", {} }, .{ "shift", {} },
    .{ "set", {} },      .{ "umask", {} },   .{ "let", {} },     .{ "hash", {} },
    .{ "getopts", {} },  .{ "pushd", {} },   .{ "popd", {} },    .{ "dirs", {} },
    .{ "kill", {} },     .{ "wait", {} },    .{ "trap", {} },    .{ "shopt", {} },
    .{ "alias", {} },    .{ "unalias", {} }, .{ "declare", {} }, .{ "local", {} },
    .{ "readonly", {} }, .{ "times", {} },   .{ "history", {} }, .{ "fc", {} },
    .{ "jobs", {} },     .{ "bg", {} },      .{ "fg", {} },      .{ "disown", {} },
    .{ "help", {} },     .{ "caller", {} },  .{ "mapfile", {} }, .{ "readarray", {} },
    .{ "enable", {} },
});

const Dispatch = struct { program: []const u8, args: []const Value };

// `cd`, `export`, `unset`, and `source` update the receiver's Bash context from
// the probe's captured bytes instead of a plain rewrite; `read` exports what it
// read the same way, and `exit` ends the context; see probeState.
const state_builtins = std.StaticStringMap(void).initComptime(.{
    .{ "cd", {} },   .{ "export", {} }, .{ "unset", {} }, .{ "source", {} },
    .{ "read", {} }, .{ "exit", {} },
});

// `read`'s probe runs `read` with the exact argv the script gave (options
// included), then exports every variable the call created — found by diffing
// Bash's variable list around it, so option arguments never pass for names —
// before reporting state. A variable `read` overwrote that was already
// exported keeps flowing through the env capture.
const read_probe = "before=\"$(compgen -v | sort)\"; read \"$@\" && { for v in $(comm -13 <(printf '%s\\n' \"$before\") <(compgen -v | sort)); do export -- \"$v\"; done; unset before; }";

// Bash receiver context (cwd/env persistence) extends here; see plans/cli.md.
// The original argv is kept as positional parameters so Bash sees the exact words
// the script supplied, including empty strings and punctuation. While a receiver's
// context holds state, every bare command runs under Bash's execution rules so
// functions and builtins defined by `source` resolve consistently; signals then
// surface as Bash's 128+signal exit codes.
//
// The program name is passed as `$1` and the arguments as `$2..`; the constant
// script then invokes `"$1" "${@:2}"`. No word is ever spliced into shell source,
// so paths with spaces work and metacharacters cannot inject commands. `$0` is the
// program name too, so Bash error messages name the command the caller wrote.
fn resolveDispatch(a: std.mem.Allocator, context: BashContext, program: []const u8, args: []const Value) std.mem.Allocator.Error!Dispatch {
    if (bash_builtins.get(program) == null and !context.engaged()) return .{ .program = program, .args = args };
    const rewritten = try a.alloc(Value, args.len + 4);
    rewritten[0] = .{ .string = "-c" };
    rewritten[1] = .{ .string = "\"$1\" \"${@:2}\"" };
    rewritten[2] = .{ .string = program };
    rewritten[3] = .{ .string = program };
    @memcpy(rewritten[4..], args);
    return .{ .program = "bash", .args = rewritten };
}

pub fn missing(ctx: *Context, receiver: Value, program: []const u8, args: []const rt.Argument) Failure!Value {
    if (!rt.is(receiver, .cli)) return ctx.fail("a CLI receiver is required to run a command");
    var scratch = std.heap.ArenaAllocator.init(ctx.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    const values = try a.alloc(Value, args.len);
    for (values, args) |*value, argument| {
        if (argument.name != null) return ctx.fail("command messages take positional strings");
        value.* = argument.value;
    }
    const client = &receiver.object.payload.cli;
    if (state_builtins.get(program) != null) return probeState(ctx, receiver, client, program, values);
    const dispatch = try resolveDispatch(a, client.bash, program, values);
    return launch(ctx, receiver, receiver, dispatch.program, dispatch.args, client.settings, false, client.streaming, null);
}

pub fn runWords(ctx: *Context, receiver: Value, program: []const u8, words: []const []const u8, forced: bool) Failure!Value {
    if (!rt.is(receiver, .cli)) return ctx.fail("a CLI receiver is required to run a command");
    _ = forced;
    var scratch = std.heap.ArenaAllocator.init(ctx.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    const values = try a.alloc(Value, words.len);
    for (values, words) |*value, word| value.* = .{ .string = word };
    const client = &receiver.object.payload.cli;
    if (state_builtins.get(program) != null) return probeState(ctx, receiver, client, program, values);
    const dispatch = try resolveDispatch(a, client.bash, program, values);
    return launch(ctx, receiver, receiver, dispatch.program, dispatch.args, client.settings, false, client.streaming, null);
}

// State-updating builtins run as bounded capture probes through Bash and then
// update the receiver's context from the captured bytes, so `cd`, `export`,
// `unset`, `source`, and `read` persist for later commands on the same receiver.
// `read` consumes the receiver's own stdin and exports what it read; the others
// discard stdin. The probe always completes and returns a CommandResult,
// including on a streaming receiver; its stderr carries Bash's own error
// message on failure. `exit` ends the context instead: it runs as a plain
// command, returns its status, and clears the receiver's Bash state.
fn probeState(ctx: *Context, receiver: Value, client: *Client, program: []const u8, args: []const Value) Failure!Value {
    var scratch = std.heap.ArenaAllocator.init(ctx.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    if (eql(u8, program, "exit")) {
        const dispatch = try resolveDispatch(a, client.bash, program, args);
        const result = try launch(ctx, receiver, receiver, dispatch.program, dispatch.args, client.settings, false, client.streaming, null);
        const previous = client.bash.environment;
        client.bash.cwd = .nil;
        client.bash.environment = &.{};
        ctx.a.free(previous);
        return result;
    }
    const script = if (eql(u8, program, "read"))
        try std.fmt.allocPrint(a, "{s} && printf '\\0GRAPPA_BASH_CTX_PWD=%s\\0' \"$PWD\" && command -p env -0", .{read_probe})
    else
        try std.fmt.allocPrint(a, "{s} \"$@\" && printf '\\0GRAPPA_BASH_CTX_PWD=%s\\0' \"$PWD\" && command -p env -0", .{program});

    const probe_args = try a.alloc(Value, args.len + 3);
    probe_args[0] = .{ .string = "-c" };
    probe_args[1] = .{ .string = script };
    probe_args[2] = .{ .string = program };
    @memcpy(probe_args[3..], args);

    var settings = client.settings;
    // `read` consumes the receiver's own stdin; the other probes discard it.
    settings.streams = .{ if (eql(u8, program, "read")) settings.streams[0] else .discard, .capture, .capture };
    var child = try spawn(ctx, receiver, receiver, "bash", probe_args, settings, false, null);
    defer child.cancel(ctx.a);
    const probe = try child.wait(ctx, null);
    const code = rt.getPath(probe, "exitCode");
    if (code != .integer or code.integer != 0) return probe;
    const stdout = rt.getPath(probe, "stdout");
    if (!rt.is(stdout, .bytes)) return probe;

    var roots: rt.Roots = .{ .values = &.{probe} };
    roots.push(ctx);
    defer roots.pop(ctx);
    const captured = stdout.object.payload.bytes;

    const marker = "GRAPPA_BASH_CTX_PWD=";
    var cursor: usize = 0;
    var marker_offset: ?usize = null;
    var marker_end: usize = 0;
    while (cursor < captured.len) {
        const end = std.mem.indexOfScalarPos(u8, captured, cursor, 0) orelse captured.len;
        if (std.mem.startsWith(u8, captured[cursor..end], marker)) {
            marker_offset = cursor;
            marker_end = end;
        }
        if (end == captured.len) break;
        cursor = end + 1;
    }
    const start = marker_offset orelse return probe;
    try updateContext(ctx, client, captured[start + marker.len .. marker_end], captured[@min(marker_end + 1, captured.len)..]);

    // The probe injects a NUL before the marker so it stays its own record even
    // when the builtin prints without a trailing NUL; strip it from user stdout.
    const clean_end = if (start > 0 and captured[start - 1] == 0) start - 1 else start;
    const clean = try rt.copyBytes(ctx, captured[0..clean_end]);
    const pid = rt.getPath(probe, "pid");
    return rt.commandResult(ctx, @intCast(pid.integer), 0, null, clean, rt.getPath(probe, "stderr"), null);
}

// Recompute the receiver's environment overrides as the delta between the
// captured `env -0` records and the effective base environment: the Grappa
// process environ overlaid with the receiver's initial options, exactly like
// spawn's first two layers. Entries that differ or are absent from the base
// become value overrides, and base names missing from the capture become
// removals. This makes `export`, `unset`, and `source` work uniformly and keeps
// stale entries from accumulating, including names that came from
// `CLI(options=(env=...))` and were later unset.
fn updateContext(ctx: *Context, client: *Client, cwd: []const u8, env_records: []const u8) Failure!void {
    var scratch = std.heap.ArenaAllocator.init(ctx.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    var capture = std.StringHashMap([]const u8).init(a);
    var cursor: usize = 0;
    while (cursor < env_records.len) {
        const end = std.mem.indexOfScalarPos(u8, env_records, cursor, 0) orelse env_records.len;
        const record = env_records[cursor..end];
        if (std.mem.indexOfScalar(u8, record, '=')) |separator| {
            if (separator != 0) try capture.put(record[0..separator], record[separator + 1 ..]);
        }
        if (end == env_records.len) break;
        cursor = end + 1;
    }

    const Delta = struct { name: []const u8, value: ?[]const u8 };
    var delta: std.ArrayList(Delta) = .empty;
    var base = std.StringHashMap([]const u8).init(a);
    for (ctx.environment.block.view().slice) |entry| {
        const bytes = std.mem.span(entry);
        const separator = std.mem.indexOfScalar(u8, bytes, '=') orelse continue;
        if (separator == 0) continue;
        try base.put(bytes[0..separator], bytes[separator + 1 ..]);
    }
    for (client.settings.environment) |item| {
        const name = rt.text(item.name) orelse continue;
        if (item.value == .nil) {
            _ = base.remove(name);
        } else try base.put(name, rt.text(item.value) orelse continue);
    }
    var known = base.iterator();
    while (known.next()) |record| {
        const value = capture.get(record.key_ptr.*);
        if (value == null or !eql(u8, value.?, record.value_ptr.*))
            try delta.append(a, .{ .name = record.key_ptr.*, .value = value });
    }
    var fresh_names = capture.iterator();
    while (fresh_names.next()) |record| {
        if (base.get(record.key_ptr.*) == null)
            try delta.append(a, .{ .name = record.key_ptr.*, .value = record.value_ptr.* });
    }

    const fresh = try ctx.a.alloc(Override, delta.items.len);
    errdefer ctx.a.free(fresh);
    var guarded: std.ArrayList(Value) = .empty;
    defer guarded.deinit(ctx.a);
    var roots: rt.Roots = .{};
    roots.push(ctx);
    defer roots.pop(ctx);
    for (delta.items, fresh) |item, *slot| {
        const name = try rt.copyText(ctx, item.name);
        try guarded.append(ctx.a, name);
        roots.values = guarded.items;
        const value: Value = if (item.value) |bytes| lifted: {
            const text = try rt.copyText(ctx, bytes);
            try guarded.append(ctx.a, text);
            roots.values = guarded.items;
            break :lifted text;
        } else .nil;
        slot.* = .{ .name = name, .value = value };
    }
    const updated_cwd: Value = if (cwd.len == 0) client.bash.cwd else moved: {
        const text = try rt.copyText(ctx, cwd);
        try guarded.append(ctx.a, text);
        roots.values = guarded.items;
        break :moved text;
    };
    const previous = client.bash.environment;
    client.bash.environment = fresh;
    client.bash.cwd = updated_cwd;
    ctx.a.free(previous);
}

// Environment precedence: process environ, then the receiver's initial options,
// then the receiver's mutable Bash state (`export`/`unset`/`source` override the
// initial options), then a Command's own per-command options when one is launched.
// Working directory precedence: per-command cwd, then the receiver's Bash cwd,
// then the receiver's initial cwd, else inherit.
fn spawn(ctx: *Context, receiver: Value, owner: Value, program: []const u8, args: []const Value, settings: Settings, command_settings: bool, format: ?Format) Failure!Child {
    const backend = receiver.object.payload.cli.backend orelse return ctx.fail("extend the CLI object with systemCLI before running a command");
    var roots: rt.Roots = .{ .values = &.{owner} };
    roots.push(ctx);
    defer roots.pop(ctx);

    var scratch = std.heap.ArenaAllocator.init(ctx.a);
    defer scratch.deinit();
    const a = scratch.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.putPosixBlock(ctx.environment.block.view());
    const client_state = receiver.object.payload.cli;
    for (client_state.settings.environment) |item| {
        const name = rt.text(item.name).?;
        if (item.value == .nil) {
            _ = env.swapRemove(name);
        } else try env.put(name, rt.text(item.value).?);
    }
    for (client_state.bash.environment) |item| {
        const name = rt.text(item.name).?;
        if (item.value == .nil) {
            _ = env.swapRemove(name);
        } else try env.put(name, rt.text(item.value).?);
    }
    if (command_settings) for (settings.environment) |item| {
        const name = rt.text(item.name).?;
        if (item.value == .nil) {
            _ = env.swapRemove(name);
        } else try env.put(name, rt.text(item.value).?);
    };

    const args_z = try a.allocSentinel(?[*:0]const u8, args.len + 1, null);
    args_z[0] = try a.dupeSentinel(u8, program, 0);
    for (args, args_z[1..]) |value, *dest| dest.* = try a.dupeSentinel(u8, try string(ctx, value), 0);
    const env_z = try env.createPosixBlock(a, .{});
    const effective_cwd = if (command_settings and settings.cwd != .nil) settings.cwd else if (client_state.bash.cwd != .nil) client_state.bash.cwd else client_state.settings.cwd;
    const cwd = if (rt.pathText(effective_cwd)) |path| try a.dupeSentinel(u8, path, 0) else null;

    if (format) |contract| switch (contract) {
        .git_status_v1 => {
            const probe_args = [_:null]?[*:0]const u8{ args_z[0], "--version" };
            const probe_streams: [3]Stream = .{ .discard, .capture, .capture };
            var probe = switch (backend) {
                .linux_v1 => try os.start(ctx, a, &probe_args, env_z.slice, env.get("PATH"), cwd, probe_streams, 4096, try os.probeDeadline(ctx)),
            };
            defer probe.cancel(ctx.a);
            try git_status.checkVersion(ctx, try probe.wait(ctx, null));
        },
    };

    return switch (backend) {
        .linux_v1 => os.start(ctx, a, args_z, env_z.slice, env.get("PATH"), cwd, settings.streams, settings.capture_limit, null),
    };
}

fn launch(ctx: *Context, receiver: Value, owner: Value, program: []const u8, args: []const Value, settings: Settings, command_settings: bool, stream: bool, format: ?Format) Failure!Value {
    var configured = settings;
    if (stream) for (&configured.streams) |*policy| {
        if (policy.* == .default) policy.* = .pipe;
    };
    var child = try spawn(ctx, receiver, owner, program, args, configured, command_settings, format);
    if (!stream) {
        defer child.cancel(ctx.a);
        return child.wait(ctx, format);
    }

    const invocation_state = ctx.a.create(Invocation) catch |err| {
        child.cancel(ctx.a);
        return err;
    };
    invocation_state.* = .{ .child = child, .format = format, .starter = ctx.evaluation };
    const object = ctx.object(.{ .process = .{ .pid = invocation_state.child.id, .start = null, .controlled = invocation_state } }) catch |err| {
        invocation_state.cancel(ctx.a);
        ctx.a.destroy(invocation_state);
        return err;
    };
    const value: Value = .{ .object = object };
    const invocation = invocation_state;
    errdefer invocation.cancel(ctx.a);
    invocation.process = value;
    for (configured.streams, &invocation.streams, 0..) |policy, *endpoint, index| {
        if (policy == .pipe) endpoint.* = .{ .object = try ctx.object(.{ .command_stream = .{
            .invocation = value,
            .channel = @fromBackingInt(@intCast(index)),
        } }) };
    }
    return value;
}
