// Dynamic values for the native backend. Generated functions register their root frames.
const std = @import("std");
/// Set in a program that runs inside `grappa`, with `grappa` as its runtime.
const hosted = @hasDecl(@import("root"), "grappa_hosted");
const terminal = @import("terminal.zig");
const relalg = @import("relalg.zig");
const cli = @import("cli.zig");
const mixins = @import("mixin.zig");
const command_pool = @import("command_pool.zig");
const git_status = @import("git_status.zig");
const directory = @import("directory.zig");
const pathmod = @import("path.zig");
pub const process = @import("process.zig");
pub const pipeline = @import("pipeline.zig");
pub const cup_library = @import("cup_library.zig");
pub const loadLibrary = cup_library.load;
const Allocator = std.mem.Allocator;
const List = std.ArrayList;
const eql = std.mem.eql;
extern "c" fn close(fd: std.posix.fd_t) c_int;
extern "c" fn getcwd(buffer: [*]u8, size: usize) ?[*:0]u8;

pub const Failure = Allocator.Error || error{ Runtime, Cancelled, Io };
pub const Body = *const fn (*Context, ?*Env, Value, []const Value) Failure!Value;

/// Export a Zig cup's `grappa_cup_abi` and `grappa_cup_init`, which `cup`
/// declares, unless the root links cups in: two of them would collide.
pub fn exportCup(comptime cup: type) void {
    if (@hasDecl(@import("root"), "grappa_links_cups")) return;
    @export(&cup.grappa_cup_abi, .{ .name = "grappa_cup_abi" });
    @export(&cup.grappa_cup_init, .{ .name = "grappa_cup_init" });
}

/// The ABI token a compiled cup exports from `grappa_cup_abi`. It hashes the
/// embedded runtime sources and the Zig version, so a host and a cup compute
/// the same value iff their sources and toolchain match; the loader checks it
/// before running any cup code.
pub const abi_token: c_int = @bitCast(computeAbiToken());

fn computeAbiToken() u32 {
    // Hashing the full embedded module set is a few hundred thousand comptime
    // steps, well past the default branch quota.
    @setEvalBranchQuota(1 << 21);
    var hash = std.hash.Wyhash.init(0);
    // The module list is exactly the one `core/main.zig` copies beside generated
    // programs (and cups' temp dirs), so a cup embedding that set hashes
    // identical bytes.
    inline for (.{
        "runtime.zig",
        "host_api.zig",
        "host.zig",
        "cup_library.zig",
        "terminal.zig",
        "ncurses.zig",
        "relalg.zig",
        "mixin.zig",
        "pipeline.zig",
        "directory.zig",
        "cli.zig",
        "cli_linux.zig",
        "git_status.zig",
        "command_pipeline.zig",
        "path.zig",
        "process.zig",
        "command_pool.zig",
    }) |module| hash.update(@embedFile(module));
    hash.update(@import("builtin").zig_version_string);
    return @truncate(hash.final());
}

/// A compiled-cup callback. Zig error unions must not cross the `dlopen`
/// boundary (error tags are assigned per compilation unit), so the result
/// goes through `out` and failures through the `status` enum, with the
/// diagnostic left in `ctx.message`.
pub const ExternBody = *const fn (*Context, ?*Env, *const Value, [*]const Value, usize, *Value) callconv(.c) c_int;

/// Translate a failure into the C-ABI status enum shared with compiled cups:
/// 0 ok, 1 Runtime, 2 Cancelled, 3 Io, 4 OutOfMemory.
pub fn status(err: Failure) c_int {
    return switch (err) {
        error.Runtime => 1,
        error.Cancelled => 2,
        error.Io => 3,
        error.OutOfMemory => 4,
    };
}

/// One statically linked extension: `register` runs under a fresh cup scope
/// (the cup is the active home, exactly like a compiled cup's init).
pub const StaticCup = struct {
    name: []const u8,
    register: ?*const fn (*Context) Failure!void = null,
    /// The same registration for an extension that is in a library of its own,
    /// where no Zig error value may cross.
    external: ?*const fn (*Context) callconv(.c) c_int = null,
};

pub const Code = union(enum) {
    native: Body,
    interpreted: struct {
        function: *const anyopaque,
        evaluate: *const fn (*const anyopaque, *Context, ?*Env, Value, []const Value) Failure!Value,
    },
    external: ExternBody,

    pub fn run(code: Code, ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
        return switch (code) {
            // A program inside `grappa` has only `.external` code.
            .native => |body| if (hosted) unreachable else body(ctx, parent, self, args),
            .interpreted => |body| if (hosted) unreachable else body.evaluate(body.function, ctx, parent, self, args),
            .external => |body| {
                // The result is only reachable through `out` while the callback
                // runs, so root the slot itself for the whole call. `call`
                // already roots the callable and receiver, and callers root
                // their arguments.
                var out = [_]Value{.nil};
                var rooted: Roots = .{ .values = &out };
                rooted.push(ctx);
                defer rooted.pop(ctx);
                // A failing callback sets `ctx.message` through `ctx.fail`;
                // keep any diagnostic it supplied.
                try ctx.fromStatus(body(ctx, parent, &self, args.ptr, args.len, &out[0]));
                return out[0];
            },
        };
    }
};
pub const SourceActions = struct {
    state: *anyopaque,
    eval: *const fn (*anyopaque, *Context, []const u8) Failure!Value,
    load: *const fn (*anyopaque, *Context, []const u8) Failure!Value,
};
pub const Argument = struct { value: Value, name: ?[]const u8 = null };
pub const Parameter = struct { name: []const u8, optional: bool, default: Value, type_name: []const u8 };
pub const Value = union(enum) {
    nil,
    boolean: bool,
    integer: i64,
    decimal: f64,
    string: []const u8,
    object: *Object,
};

const Kind = enum { Nil, Boolean, Number, Integer, Double, String, Tuple, Table, Function, Object, VTable, Lick, Bytes, File, TUI, Mixin, Cursor, Directory, FileInfo, CLI, Command, CommandResult, CommandStream, CommandAdapter, Error, Path, Process, Class, ProcessPool };
/// The globals a program starts with besides the kinds: `putStart` takes only
/// these, and `grappa check` knows their names.
const StartName = enum { Lobby, NilKind, CommandInvocation, CommandPool, TUI, relalg, gitStatus, systemCLI, shell, ARGV, Env };
const Entry = struct { key: Value, value: Value };
const Collection = struct {
    table: bool = false,
    items: List(Value) = .empty,
    entries: List(Entry) = .empty,
    relation_columns: ?[]Value = null,
};
const Klass = struct {
    name: []const u8 = "",
    parent: Value = .nil,
    constructor: Value = .nil,
    meta: Value = .nil,
    is_meta: bool = false,
    members: std.StringHashMapUnmanaged(Value) = .empty,
    owned_names: List([]u8) = .empty,
    /// Mixins applied by `extend`, oldest first (plans/mixins.md).
    mixins: List(Value) = .empty,
    /// Non-null marks this object as a mixin.
    requires: ?[]Value = null,
    /// The messages a mixin may take over from a class that extends with it.
    overrides: []Value = &.{},
    /// The classes that took this mixin, for checking later definitions.
    takers: List(Value) = .empty,
    /// On a built-in kind: the cup that added each message. Keys are those of `members`.
    owners: std.StringHashMapUnmanaged(*Object) = .empty,
};
/// An extension's own state carried by an instance (plans/fibers-async.md R.7).
/// It is not a field, so a script can neither read nor set it. The collector
/// calls `mark` when it traces the instance and `destroy` exactly once, when it
/// sweeps it or at `Context` teardown. Both may live in a compiled cup.
pub const Native = struct {
    ptr: *anyopaque,
    mark: *const fn (*Context, *anyopaque) callconv(.c) void,
    destroy: *const fn (*Context, *anyopaque) callconv(.c) void,
};
const Instance = struct { type: Value, fields: std.StringHashMapUnmanaged(Value) = .empty, native: ?Native = null };
const Closure = struct { code: Code, parent: *Env, params: []Parameter };
const Lick = struct { name: Value, attributes: Value, inner: Value };
const File = struct {
    fd: std.posix.fd_t,
    path: Value,

    fn release(f: *File) void {
        if (f.fd < 0) return;
        _ = close(f.fd);
        f.fd = -1;
    }
};
// A live OS-process reference (shell-objects.md §8): the pid plus the start
// identity captured by the first successful `snapshot`, for PID-reuse checks.
// A controlled process (plans/process-unification.md) also carries the CLI
// invocation that started it; an observed one leaves that part null.
const Process = struct { pid: i64, start: ?i64, controlled: ?*cli.Invocation = null };

pub const Object = struct {
    next: ?*Object = null,
    work: ?*Object = null,
    marked: bool = false,
    relational: bool = false,
    payload: Payload,

    pub const Payload = union(enum) {
        env: Env,
        text: []u8,
        bytes: []u8,
        file: File,
        directory: Value,
        path: Value,
        process: Process,
        cursor: pipeline.Cursor,
        collection: Collection,
        closure: Closure,
        class: Klass,
        instance: Instance,
        lick: Lick,
        bound: struct { receiver: Value, callable: Value },
        tui,
        relational_mixin,
        cli: cli.Client,
        cli_mixin: cli.Backend,
        command: cli.Command,
        pool: *command_pool.Pool,
        command_stream: cli.Endpoint,
        command_adapter: cli.Format,
        cup: Cup,
    };
};

pub const Env = struct {
    owner: *Object,
    parent: ?*Env,
    values: []Value,
    /// The cup whose globals map is the home of this scope chain (plans/binding.md
    /// §7); null for scopes defined in the program, a bare load, or an eval.
    home: ?*Object = null,

    fn at(e: *Env, depth: usize) *Env {
        var env = e;
        for (0..depth) |_| env = env.parent.?;
        return env;
    }

    pub fn get(e: *Env, depth: usize, index: usize) Value {
        return e.at(depth).values[index];
    }

    pub fn set(e: *Env, depth: usize, index: usize, value: Value) void {
        e.at(depth).values[index] = value;
    }
};

pub const Roots = struct {
    values: []const Value = &.{},
    arguments: []const Argument = &.{},
    parameters: []const Parameter = &.{},
    next: ?*Roots = null,
    link: *?*Roots = undefined, // what points to this node, once pushed

    pub fn push(root: *Roots, ctx: *Context) void {
        root.next = ctx.roots;
        root.link = &ctx.roots;
        if (root.next) |below| below.link = &root.next;
        ctx.roots = root;
    }

    /// Removes `root` from the chain, wherever it sits: a parked fiber's roots
    /// stay linked while the evaluation that started them unwinds past them
    /// (plans/fibers-async.md R.2, change 2).
    pub fn pop(root: *Roots, _: *Context) void {
        std.debug.assert(root.link.* == root); // else a programming error
        root.link.* = root.next;
        if (root.next) |below| below.link = root.link;
    }
};

pub const Frame = struct {
    env: *Env,
    self: Value,
    temps: []const Value,
    next: ?*Frame = null,
    link: *?*Frame = undefined, // what points to this frame, once pushed

    pub fn prepare(ctx: *Context, parent: ?*Env, self: Value, locals: usize, temps: []Value) Failure!Frame {
        const a = ctx.ownAllocator();
        const values = try a.alloc(Value, locals);
        errdefer a.free(values);
        @memset(values, .nil);
        const owner = try ctx.object(.{ .env = undefined });
        // A nested scope inherits its parent's home; a root scope takes the home
        // that is active right now (the unit being loaded, or the caller's home
        // for an eval). The first root frame prepared after a unit loader starts
        // is that unit's frame: it is recorded one-shot, so a nested eval's root
        // frame is never mistaken for the unit's own.
        const home = if (parent) |scope| scope.home else ctx.home;
        owner.payload.env = .{ .owner = owner, .parent = parent, .values = values, .home = home };
        if (parent == null) if (ctx.recording) |record| {
            record.root = &owner.payload.env;
            ctx.recording = null;
        };
        return .{ .env = &owner.payload.env, .self = self, .temps = temps };
    }

    pub fn push(frame: *Frame, ctx: *Context) void {
        frame.next = ctx.frames;
        frame.link = &ctx.frames;
        if (frame.next) |below| below.link = &frame.next;
        ctx.frames = frame;
    }

    /// Removes `frame` from the chain, wherever it sits, as `Roots.pop` does.
    pub fn pop(frame: *Frame, _: *Context) void {
        std.debug.assert(frame.link.* == frame); // else a programming error
        frame.link.* = frame.next;
        if (frame.next) |below| below.link = frame.link;
    }
};

const Map = std.StringHashMapUnmanaged(Value);
/// What belongs to one evaluation and not to the whole program: a scheduler
/// that switches stacks saves and restores it as one value
/// (`Context.saveEvaluation`). Each field is the `Context` field of the same
/// name, so new per-evaluation state only has to be listed here.
pub const Evaluation = struct {
    evaluation: u64,
    globals: *Map,
    home: ?*Object,
    depth: usize,
    pull_depth: usize,
    expression_depth: usize,
    eval_depth: usize,
    line: usize,
    column: usize,
    source: ?[]const u8,
    recording: ?*Module,
    loading: [32][]const u8,
    load_depth: usize,

    /// The start of an evaluation on a stack of its own: the same globals,
    /// home and source site, nothing nested and no module loading.
    pub fn fresh(from: Evaluation) Evaluation {
        var result = from;
        result.depth = 0;
        result.pull_depth = 0;
        result.expression_depth = 0;
        result.eval_depth = 0;
        result.recording = null;
        result.load_depth = 0;
        return result;
    }
};
/// The active globals state: which cup is active and the map it makes active.
const Home = struct { cup: ?*Object, map: *Map };

pub const Context = struct {
    a: Allocator,
    objects: ?*Object = null,
    frames: ?*Frame = null,
    roots: ?*Roots = null,
    pending: ?*Object = null,
    count: usize = 0,
    threshold: usize = 512,
    /// Collect at every checkpoint (`GRAPPA_GC_STRESS=1`), so that a value
    /// somebody forgot to root fails at once and not once in a while.
    stress: bool = false,
    depth: usize = 0,
    pull_depth: usize = 0,
    /// Which evaluation is running: 0 is the script's own, and a scheduler
    /// numbers the others. A process remembers the one that started it.
    evaluation: u64 = 0,
    /// The interpreter's nesting counters.
    expression_depth: usize = 0,
    eval_depth: usize = 0,
    /// The ACTIVE globals map (plans/binding.md §7): the program map, or a cup's
    /// map while that cup's code executes. `init` points it at `program_map`;
    /// only `enterHome`/`leaveHome` repoint it.
    globals: *std.StringHashMapUnmanaged(Value) = undefined,
    program_map: std.StringHashMapUnmanaged(Value) = .empty,
    /// The cup whose map is active; null while the program map is active.
    home: ?*Object = null,
    /// The unit whose top-level frame the next root frame belongs to.
    recording: ?*Module = null,
    loading: [32][]const u8 = undefined,
    load_depth: usize = 0,
    /// The paths any evaluation is loading right now; the keys are the
    /// loaders' own. `loading` is the current evaluation's part of it.
    in_flight: std.StringHashMapUnmanaged(void) = .empty,
    /// Installed by a cup that runs several evaluations: return once the other
    /// one may have finished loading the path. A C-ABI status, like a callback.
    load_wait: ?*const fn (*Context, [*]const u8, usize) callconv(.c) c_int = null,
    /// Installed by a cup that owes the script work: called once after the
    /// main body has returned, outside a TUI session, with the script's path
    /// (the site of a diagnostic that has no other). A C-ABI status.
    at_end: ?*const fn (*Context, [*]const u8, usize) callconv(.c) c_int = null,
    /// The status of a run that did not fail itself; `at_end` may set it.
    exit_status: u8 = 0,
    /// Startup snapshot of the program map that seeds every fresh cup map.
    seed: ?*std.StringHashMapUnmanaged(Value) = null,
    modules: std.StringHashMapUnmanaged(Value) = .empty,
    records: std.StringHashMapUnmanaged(*Module) = .empty,
    cups: std.StringHashMapUnmanaged(Value) = .empty,
    /// Statically linked extensions registered by the generated executable;
    /// set once before the body runs, not GC data.
    static_cups: ?[]const StaticCup = null,
    kinds: [std.meta.fieldNames(Kind).len]Value = @splat(.nil),
    lobby: Value = .nil,
    ui: ?*terminal.Session = null,
    /// Set by an interactive session's Ctrl-C; the next checkpoint unwinds.
    interrupt: ?*const std.atomic.Value(bool) = null,
    /// Set when an evaluation writes to the terminal or echoes a line typed to
    /// it; a session then does not draw an error's caret right under its entry.
    spoke: bool = false,
    on_key: Value = .nil,
    source_actions: ?SourceActions = null,
    environment: std.process.Environ = .empty,
    line: usize = 1,
    column: usize = 1,
    source: ?[]const u8 = null,
    message: []const u8 = "",
    message_buffer: [256]u8 = undefined,
    raise_value: Value = .nil,
    raising: bool = false,
    /// The collector, reached through a pointer so that a program running
    /// inside `grappa` does not compile it in.
    collector: *const fn (*Context) callconv(.c) void = undefined,

    pub fn site(ctx: *Context, line: usize, column: usize, source: []const u8) void {
        ctx.line = line;
        ctx.column = column;
        ctx.source = source;
    }

    pub fn fail(ctx: *Context, message: []const u8) Failure {
        ctx.message = message;
        return error.Runtime;
    }

    pub fn failFmt(ctx: *Context, comptime template: []const u8, args: anytype) Failure {
        return ctx.fail(std.fmt.bufPrint(&ctx.message_buffer, template, args) catch "runtime diagnostic exceeded its buffer");
    }

    pub fn checkpoint(ctx: *Context) Failure!void {
        if (ctx.ui) |ui| if (ui.cancelled()) return error.Cancelled;
        if (ctx.interrupt) |flag| if (flag.load(.monotonic)) return error.Cancelled;
        if (ctx.count >= ctx.threshold) ctx.collector(ctx);
    }

    /// Make `cup`'s map active (the program map when null) and return the
    /// previous state, to be handed back to `leaveHome` on every exit path.
    fn enterHome(ctx: *Context, cup: ?*Object) Home {
        const previous = Home{ .cup = ctx.home, .map = ctx.globals };
        ctx.home = cup;
        ctx.globals = if (cup) |owner| owner.payload.cup.map else &ctx.program_map;
        return previous;
    }

    fn leaveHome(ctx: *Context, previous: Home) void {
        ctx.home = previous.cup;
        ctx.globals = previous.map;
    }

    /// Freeze the seed that every fresh cup map is cloned from. Runs once,
    /// after `ARGV`/`Env` are installed and before the main body, so cups see
    /// the builtin objects and never an importer user global. Without it the
    /// program map is cloned as it stands when the first cup loads.
    fn snapshot(ctx: *Context) Failure!void {
        const seed = try ctx.a.create(Map);
        errdefer ctx.a.destroy(seed);
        seed.* = try ctx.program_map.clone(ctx.a);
        ctx.seed = seed;
    }

    pub fn saveEvaluation(ctx: *const Context) Evaluation {
        var result: Evaluation = undefined;
        inline for (comptime std.meta.fieldNames(Evaluation)) |name| @field(result, name) = @field(ctx, name);
        return result;
    }

    pub fn restoreEvaluation(ctx: *Context, saved: Evaluation) void {
        inline for (comptime std.meta.fieldNames(Evaluation)) |name| @field(ctx, name) = @field(saved, name);
    }

    /// Wait while another evaluation is loading `path`; the caller then looks
    /// in the cache again, and loads the path itself if that load failed. A
    /// path on this evaluation's own stack is left for the cycle check.
    pub fn awaitLoad(ctx: *Context, path: []const u8) Failure!void {
        const wait = ctx.load_wait orelse return;
        while (ctx.in_flight.contains(path) and !ctx.isLoading(path)) try ctx.fromStatus(wait(ctx, path.ptr, path.len));
    }

    /// The error behind a callback's C-ABI status; the diagnostic it supplied
    /// stays in `message`.
    pub fn fromStatus(ctx: *Context, code: c_int) Failure!void {
        return switch (code) {
            0 => {},
            1 => error.Runtime,
            2 => error.Cancelled,
            3 => error.Io,
            4 => error.OutOfMemory,
            else => ctx.failFmt("compiled cup callback failed with status {d}", .{code}),
        };
    }

    pub fn isLoading(ctx: *Context, path: []const u8) bool {
        for (ctx.loading[0..ctx.load_depth]) |active| if (eql(u8, path, active)) return true;
        return false;
    }

    /// `ctx.a` for code that a program may compile. An allocator's functions
    /// have no C form, so a program inside `grappa` calls its own copy, which
    /// is the same libc heap.
    pub inline fn ownAllocator(ctx: *const Context) Allocator {
        return if (hosted) std.heap.c_allocator else ctx.a;
    }

    pub fn object(ctx: *Context, payload: Object.Payload) Failure!*Object {
        // `grappa` could not call such a closure: its errors are numbered in
        // another compilation.
        if (hosted and payload == .closure and payload.closure.code != .external) @panic("a closure made under run-native must use an .external body");
        const result = try ctx.ownAllocator().create(Object);
        result.* = .{ .payload = payload, .next = ctx.objects };
        ctx.objects = result;
        ctx.count += 1;
        return result;
    }

    fn enumNames(comptime E: type) [std.meta.fieldNames(E).len][]const u8 {
        var out: [std.meta.fieldNames(E).len][]const u8 = undefined;
        for (std.meta.fieldNames(E), &out) |name, *slot| slot.* = name;
        return out;
    }

    const kind_names = enumNames(Kind);
    const start_names = enumNames(StartName);

    /// Every name that a program can use without defining it: the builtins,
    /// the relational operations, the kinds and the other starting globals.
    /// Here, not at the top level, where `run-native` would need its own.
    pub fn predefinedNames() [4][]const []const u8 {
        return .{ builtinNames(), relalg.operationNames(), &kind_names, &start_names };
    }

    fn putStart(ctx: *Context, name: StartName, value: Value) Failure!void {
        try ctx.globals.put(ctx.a, @tagName(name), value);
    }

    fn init(ctx: *Context) Failure!void {
        ctx.globals = &ctx.program_map;
        ctx.collector = &collectEntry;
        for (std.meta.fieldNames(Kind), 0..) |name, index| {
            const object_type = try ctx.object(.{ .class = .{ .name = name } });
            ctx.kinds[index] = .{ .object = object_type };
            try ctx.globals.put(ctx.a, name, .{ .object = object_type });
        }
        for (&ctx.kinds, 0..) |*kind, index| {
            if (index != @backingInt(Kind.Object)) kind.object.payload.class.parent = ctx.kinds[@backingInt(Kind.Object)];
        }
        ctx.kinds[@backingInt(Kind.Integer)].object.payload.class.parent = ctx.kinds[@backingInt(Kind.Number)];
        ctx.kinds[@backingInt(Kind.Double)].object.payload.class.parent = ctx.kinds[@backingInt(Kind.Number)];
        ctx.kinds[@backingInt(Kind.Table)].object.payload.class.parent = ctx.kinds[@backingInt(Kind.Tuple)];
        ctx.kinds[@backingInt(Kind.Class)].object.payload.class.parent = ctx.kinds[@backingInt(Kind.VTable)];
        ctx.lobby = .{ .object = try ctx.object(.{ .instance = .{ .type = ctx.kinds[@backingInt(Kind.Object)] } }) };
        try ctx.putStart(.Lobby, ctx.lobby);
        try ctx.putStart(.NilKind, ctx.kinds[@backingInt(Kind.Nil)]);
        // `CommandInvocation` is the controlled `Process` (plans/process-unification.md §2).
        try ctx.putStart(.CommandInvocation, ctx.kinds[@backingInt(Kind.Process)]);
        // `CommandPool` is the pool of controlled `Process` values (plans/process-unification.md §2).
        try ctx.putStart(.CommandPool, ctx.kinds[@backingInt(Kind.ProcessPool)]);
        try ctx.putStart(.TUI, .{ .object = try ctx.object(.tui) });
        try ctx.putStart(.relalg, .{ .object = try ctx.object(.relational_mixin) });
        try ctx.putStart(.gitStatus, .{ .object = try ctx.object(.{ .command_adapter = .git_status_v1 }) });
        if (cli.systemBackend()) |backend| {
            try ctx.putStart(.systemCLI, .{ .object = try ctx.object(.{ .cli_mixin = backend }) });
            try ctx.putStart(.shell, .{ .object = try ctx.object(.{ .cli = .{ .backend = backend } }) });
        }
    }

    pub fn mark(ctx: *Context, value: Value) void {
        if (value != .object or value.object.marked) return;
        value.object.marked = true;
        value.object.work = ctx.pending;
        ctx.pending = value.object;
    }

    fn markMap(ctx: *Context, map: *const std.StringHashMapUnmanaged(Value)) void {
        var it = map.valueIterator();
        while (it.next()) |item| ctx.mark(item.*);
    }

    fn collectEntry(ctx: *Context) callconv(.c) void {
        ctx.collect();
    }

    fn collect(ctx: *Context) void {
        ctx.mark(ctx.lobby);
        // The active home need not be reachable yet: while a unit loads, its
        // cup is rooted by the loader, but marking it here keeps `ctx.home`
        // valid through any collection an `init` triggers.
        if (ctx.home) |home| ctx.mark(.{ .object = home });
        ctx.mark(ctx.on_key);
        ctx.mark(ctx.raise_value);
        for (ctx.kinds) |kind| ctx.mark(kind);
        ctx.markMap(&ctx.program_map);
        ctx.markMap(ctx.globals);
        ctx.markMap(&ctx.modules);
        ctx.markMap(&ctx.cups);
        if (ctx.seed) |seed| ctx.markMap(seed);
        // Module records keep every loaded unit's result and top-level frame
        // alive, whether or not a cup object exists yet.
        var records = ctx.records.valueIterator();
        while (records.next()) |record| {
            ctx.mark(record.*.result);
            if (record.*.root) |root| ctx.mark(.{ .object = root.owner });
        }
        var current = ctx.frames;
        while (current) |frame| : (current = frame.next) {
            ctx.mark(.{ .object = frame.env.owner });
            ctx.mark(frame.self);
            for (frame.temps) |temp| ctx.mark(temp);
        }
        var roots = ctx.roots;
        while (roots) |root| : (roots = root.next) {
            for (root.values) |value| ctx.mark(value);
            for (root.arguments) |argument| ctx.mark(argument.value);
            for (root.parameters) |parameter| ctx.mark(parameter.default);
        }
        while (ctx.pending) |item| {
            ctx.pending = item.work;
            switch (item.payload) {
                .env => |env| {
                    if (env.parent) |parent| ctx.mark(.{ .object = parent.owner });
                    if (env.home) |home| ctx.mark(.{ .object = home });
                    for (env.values) |value| ctx.mark(value);
                },
                .cup => |cup| {
                    ctx.markMap(cup.map);
                    if (cup.root) |root| ctx.mark(.{ .object = root.owner });
                },
                .collection => |collection| {
                    for (collection.items.items) |value| ctx.mark(value);
                    if (collection.relation_columns) |columns| for (columns) |column| ctx.mark(column);
                    for (collection.entries.items) |entry_| {
                        ctx.mark(entry_.key);
                        ctx.mark(entry_.value);
                    }
                },
                .closure => |cl| {
                    ctx.mark(.{ .object = cl.parent.owner });
                    for (cl.params) |param| ctx.mark(param.default);
                },
                .class => |*k| {
                    ctx.mark(k.parent);
                    ctx.mark(k.constructor);
                    ctx.mark(k.meta);
                    ctx.markMap(&k.members);
                    for (k.mixins.items) |item_| ctx.mark(item_);
                    if (k.requires) |names| for (names) |name| ctx.mark(name);
                    for (k.overrides) |name| ctx.mark(name);
                    for (k.takers.items) |item_| ctx.mark(item_);
                    var owners = k.owners.valueIterator();
                    while (owners.next()) |owner| ctx.mark(.{ .object = owner.* });
                },
                .instance => |*instance| {
                    if (instance.native) |native| native.mark(ctx, native.ptr);
                    ctx.mark(instance.type);
                    ctx.markMap(&instance.fields);
                },
                .lick => |item_| {
                    ctx.mark(item_.name);
                    ctx.mark(item_.attributes);
                    ctx.mark(item_.inner);
                },
                .bound => |item_| {
                    ctx.mark(item_.receiver);
                    ctx.mark(item_.callable);
                },
                .file => |file| ctx.mark(file.path),
                .directory => |path| ctx.mark(path),
                .path => |path| ctx.mark(path),
                .cursor => |*cursor| cursor.trace(ctx),
                .command => |command| command.trace(ctx),
                .process => |state| if (state.controlled) |controlled| controlled.trace(ctx),
                .pool => |pool| for (pool.slots.items) |slot| ctx.mark(slot.invocation),
                .command_stream => |endpoint| ctx.mark(endpoint.invocation),
                .cli => |client| {
                    client.settings.trace(ctx);
                    client.bash.trace(ctx);
                },
                .text, .bytes, .tui, .relational_mixin, .cli_mixin, .command_adapter => {},
            }
        }
        var next = &ctx.objects;
        while (next.*) |item| {
            if (item.marked) {
                item.marked = false;
                next = &item.next;
            } else {
                next.* = item.next;
                ctx.destroy(item);
                ctx.count -= 1;
            }
        }
        ctx.threshold = if (ctx.stress) 0 else @max(512, ctx.count *| 2);
    }

    fn destroy(ctx: *Context, item: *Object) void {
        switch (item.payload) {
            .env => |env| ctx.a.free(env.values),
            .text, .bytes => |bytes| ctx.a.free(bytes),
            .file => |*file| file.release(),
            .cursor => |*cursor| cursor.destroy(ctx.a),
            .command => |command| command.release(ctx.a),
            .pool => |pool| {
                pool.deinit(ctx);
                ctx.a.destroy(pool);
            },
            .cli => |client| {
                client.settings.release(ctx.a);
                client.bash.release(ctx.a);
            },
            .collection => |*collection| {
                collection.items.deinit(ctx.a);
                collection.entries.deinit(ctx.a);
                if (collection.relation_columns) |columns| ctx.a.free(columns);
            },
            .closure => |cl| ctx.a.free(cl.params),
            .class => |*k| {
                k.members.deinit(ctx.a);
                for (k.owned_names.items) |name| ctx.a.free(name);
                k.owned_names.deinit(ctx.a);
                k.mixins.deinit(ctx.a);
                k.owners.deinit(ctx.a);
                if (k.requires) |names| ctx.a.free(names);
                ctx.a.free(k.overrides);
                k.takers.deinit(ctx.a);
            },
            .instance => |*inst| {
                if (inst.native) |native| native.destroy(ctx, native.ptr);
                inst.fields.deinit(ctx.a);
            },
            // A cup owns its globals map unless it wraps a bare load, in which
            // case the map is the program map. Export names and the local table
            // are owned by the module record and released with it; an export
            // list installed by `cupRestrictExports` is owned by the cup.
            .cup => |cup| {
                if (cup.map != &ctx.program_map) {
                    cup.map.deinit(ctx.a);
                    ctx.a.destroy(cup.map);
                }
                if (cup.owned_exports) |names| {
                    for (names) |name| ctx.a.free(name);
                    ctx.a.free(names);
                }
                if (cup.owned_locals) |table| {
                    for (table) |local| ctx.a.free(local.name);
                    ctx.a.free(table);
                }
            },
            .tui, .lick, .bound, .relational_mixin, .directory, .path, .cli_mixin, .command_stream, .command_adapter => {},
            .process => |state| if (state.controlled) |controlled| {
                controlled.release(ctx.a);
                ctx.a.destroy(controlled);
            },
        }
        ctx.a.destroy(item);
    }

    fn deinit(ctx: *Context) void {
        ctx.program_map.deinit(ctx.a);
        ctx.in_flight.deinit(ctx.a);
        ctx.modules.deinit(ctx.a);
        ctx.cups.deinit(ctx.a);
        // Objects go before the records: a cup releases its own map and only
        // borrows the names its record owns.
        while (ctx.objects) |item| {
            ctx.objects = item.next;
            ctx.destroy(item);
        }
        var records = ctx.records.valueIterator();
        while (records.next()) |record| record.*.release(ctx.a);
        ctx.records.deinit(ctx.a);
        if (ctx.seed) |seed| {
            seed.deinit(ctx.a);
            ctx.a.destroy(seed);
        }
    }
};

pub fn transfer() bool {
    return true;
}
pub fn discard(_: Value) void {}

// ---- Cups: runtime contract (plans/cups.md, plans/binding.md §7-8, plans/message-resolution.md step 3b) ----
//
// A cup is an ordinary object (`kind` is `Object`, it renders as `<cup>`) that
// carries a unit's globals map, its top-level frame env, and the binder's
// top-level local table. Back ends never build one: `runCup` and `wrapCup` are
// the only producers, and every load is keyed by the RESOLVED source path.
//
// `runBare(ctx, body, path, meta)` is the classic bare load (`load "x"`). The
// unit's top level runs in a fresh root frame with the lobby as `self` and the
// PROGRAM map active, even when the load was triggered from inside cup code,
// so uppercase assignments merge into the program lobby exactly as before.
// The path runs once; later calls return the cached result without running
// `body`. A path that was first loaded `as` a cup returns that cup unit's
// result and merges nothing. `body` is a `Code`: a native body for compiled
// literal loads, an interpreted unit for the interpreter's loader.
//
// `runCup(ctx, body, path, meta)` runs the unit as a cup and returns
// `.{ .object = cup }`. The top level runs with a fresh map seeded from the
// program's startup globals (builtin objects, the shared `shell` and `Lobby`,
// `ARGV`, `Env`; no importer user globals) active, so uppercase assignments
// become cup globals. Repeated calls return the same object. If the path
// already ran bare it does not run `body`: the cup wraps that execution
// instead (first-load rule, binding.md §8), exactly as `wrapCup` would.
//
// `wrapCup(ctx, path, meta)` is that wrap for a loader with no body to run:
// the path must already be loaded. The cup's map IS the program map (with no
// export list its view is the whole program map at send time - a documented
// wart of the mixed order), its root env is the one the bare load recorded,
// and an explicit export list filters the view. The export list recorded by
// the bare load itself wins over one passed here.
//
// `isLoaded(ctx, path)` reports whether the path produced a result in either
// form. A unit that is still loading, or whose load failed, is not loaded:
// a failed load caches nothing and may be retried.
//
// `loadCompiledCup(ctx, path)` is the third producer (after `runCup` and
// `wrapCup`): it loads an ELF shared object built by `grappa build-cup` or a
// hand-written Zig extension. The object must export exactly two symbols:
// `grappa_cup_abi` returning `abi_token` (checked before any cup code runs,
// with a diagnostic naming both tokens) and `grappa_cup_init` returning the
// C-ABI status enum. Init runs with the fresh cup as the active home and the
// cup's map active, so `rt.define` lands in the cup map and
// `cupRestrictExports` sees the cup; the loader caches by resolved path and
// NEVER calls `dlclose`, because function pointers stored in live closures
// must stay valid for the life of the process. Nothing is cached on failure.
//
// `UnitMeta` is copied (owned) by the runtime: pass the binder's
// `top_locals` as `locals` for BOTH bare and cup loads when the file may be
// loaded `as` later, and the names of its top-level `export` statement as
// `exports` (null when there is none). `exports == null` means default-all:
// every cup global is exported, top-level locals are not.
//
// Invariants the back end can rely on:
// - The active globals map (`ctx.globals`) follows the executing closure's
//   defining unit: `rt.call` swaps it on closure entry and restores it on
//   every exit path (error, Cancelled, OutOfMemory; Return/Break/Continue
//   never cross a `Body` boundary), and the unit helpers do the same for a
//   unit's top-level run. An `eval` keeps the caller's active map.
// - A root frame takes the home that is active when it is prepared, and the
//   first root frame prepared after a unit helper starts is recorded as that
//   unit's root frame (one-shot), so a nested `eval` is never misattributed.
// - Sends to a cup are export-filtered, except from the cup's own executing
//   closures, and never fall back to the program globals.
// - Bare-load merges are classic and unchanged; cup globals never merge.
// - `body` must begin with `rt.Frame.prepare(ctx, parent, ...)` (generated
//   and interpreted unit functions already do).

/// One exported top-level binding: the binder's `top_locals` entry.
pub const CupLocal = struct { name: []const u8, slot: usize };
/// What a loader knows about a unit beyond its body.
pub const UnitMeta = struct {
    /// Names listed by `export` statements in the unit; null when there are none.
    exports: ?[]const []const u8 = null,
    /// The binder's top-level local table (`top_locals`: name -> slot).
    locals: []const CupLocal = &.{},
};
pub const Cup = struct {
    map: *Map,
    root: ?*Env,
    /// null = default-all (cup globals only).
    exports: ?[]const []const u8,
    locals: []const CupLocal,
    /// An export list installed by `cupRestrictExports` rather than borrowed
    /// from the module record; the cup owns and frees it.
    owned_exports: ?[]const []const u8 = null,
    /// A local table installed by `cupSetLocals` rather than borrowed from
    /// the module record; the cup owns and frees it.
    owned_locals: ?[]const CupLocal = null,
};

/// One loaded unit, keyed by resolved path in `Context.records`. It owns the
/// path key shared by the `records`, `modules` and `cups` tables plus the
/// export names and local table that cups borrow, and it keeps the unit's
/// result and top-level frame alive for the life of the process.
const Module = struct {
    path: []const u8 = "",
    result: Value = .nil,
    root: ?*Env = null,
    exports: ?[]const []const u8 = null,
    locals: []const CupLocal = &.{},
    cup: ?*Object = null,

    fn release(record: *Module, a: Allocator) void {
        a.free(record.path);
        if (record.exports) |names| {
            for (names) |name| a.free(name);
            a.free(names);
        }
        for (record.locals) |local| a.free(local.name);
        a.free(record.locals);
        a.destroy(record);
    }
};

fn ownNames(ctx: *Context, names: []const []const u8) Failure![]const []const u8 {
    const owned = try ctx.a.alloc([]const u8, names.len);
    errdefer ctx.a.free(owned);
    var count: usize = 0;
    errdefer {
        for (owned[0..count]) |name| ctx.a.free(name);
    }
    for (owned, names) |*slot, name| {
        slot.* = try ctx.a.dupe(u8, name);
        count += 1;
    }
    return owned;
}

fn ownLocals(ctx: *Context, locals: []const CupLocal) Failure![]CupLocal {
    const owned = try ctx.a.alloc(CupLocal, locals.len);
    errdefer ctx.a.free(owned);
    var count: usize = 0;
    errdefer {
        for (owned[0..count]) |local| ctx.a.free(local.name);
    }
    for (owned, locals) |*slot, local| {
        slot.* = .{ .name = try ctx.a.dupe(u8, local.name), .slot = local.slot };
        count += 1;
    }
    return owned;
}

/// A fresh cup map: the startup seed, and not one importer user global.
fn cupMap(ctx: *Context) Failure!*Map {
    const map = try ctx.a.create(Map);
    errdefer ctx.a.destroy(map);
    map.* = try (ctx.seed orelse &ctx.program_map).clone(ctx.a);
    return map;
}

/// The record of a path that already produced a result. A bare load that
/// bypassed `runBare` (a loader caching into `ctx.modules` itself) gets its
/// record here, with no root frame.
fn loadedRecord(ctx: *Context, path: []const u8) Failure!*Module {
    if (ctx.records.get(path)) |record| return record;
    const result = ctx.modules.get(path) orelse return ctx.fail("source is not loaded");
    const record = try ctx.a.create(Module);
    errdefer ctx.a.destroy(record);
    record.* = .{ .result = result };
    record.path = try ctx.a.dupe(u8, path);
    errdefer ctx.a.free(record.path);
    try ctx.records.put(ctx.a, record.path, record);
    return record;
}

/// The shared body of `runBare` and `runCup`: guard, record, swap, run, cache.
fn runUnit(ctx: *Context, body: Code, path: []const u8, meta: UnitMeta, as_cup: bool) Failure!Value {
    // Same checks, wording and order as the interpreter's loader.
    if (ctx.load_depth == ctx.loading.len) return ctx.fail("source load nesting is too deep");
    if (ctx.isLoading(path) or ctx.in_flight.contains(path)) return ctx.fail("cyclic source load");

    const record = try ctx.a.create(Module);
    errdefer record.release(ctx.a);
    // `create` leaves the struct undefined: zero it so an unwritten field
    // (e.g. `cup` on a bare load) is a benign default, never garbage.
    record.* = .{};
    record.path = try ctx.a.dupe(u8, path);
    record.exports = if (meta.exports) |names| try ownNames(ctx, names) else null;
    record.locals = try ownLocals(ctx, meta.locals);

    // The cup object owns its map from the first moment: if the load fails it
    // is unreachable garbage and the sweeper releases the map with it. (Only
    // the names are the record's; nothing reads them after a failure.)
    const map: ?*Map = if (as_cup) try cupMap(ctx) else null;
    const cup: ?*Object = if (map) |fresh| try ctx.object(.{ .cup = .{
        .map = fresh,
        .root = null,
        .exports = record.exports,
        .locals = record.locals,
    } }) else null;

    // Nothing is cached until the body has returned, so until then the cup
    // being built and the result are rooted by hand.
    var kept = [_]Value{ if (cup) |owner| Value{ .object = owner } else .nil, .nil };
    var roots: Roots = .{ .values = &kept };
    roots.push(ctx);
    defer roots.pop(ctx);

    try ctx.in_flight.put(ctx.a, record.path, {});
    defer _ = ctx.in_flight.remove(record.path);
    ctx.loading[ctx.load_depth] = record.path;
    ctx.load_depth += 1;
    defer ctx.load_depth -= 1;

    const home = ctx.enterHome(cup);
    defer ctx.leaveHome(home);
    errdefer if (cup) |owner| mixins.retract(ctx, owner);
    const outer = ctx.recording;
    ctx.recording = record;
    defer ctx.recording = outer;

    kept[1] = try body.run(ctx, null, ctx.lobby, &.{});
    record.result = kept[1];
    try ctx.records.put(ctx.a, record.path, record);
    errdefer _ = ctx.records.remove(record.path);
    try ctx.modules.put(ctx.a, record.path, kept[1]);
    errdefer _ = ctx.modules.remove(record.path);
    if (cup) |owner| {
        // The unit's root frame was recorded by its first `Frame.prepare`.
        owner.payload.cup.root = record.root;
        try ctx.cups.put(ctx.a, record.path, kept[0]);
        record.cup = owner;
        return kept[0];
    }
    return kept[1];
}

pub fn runBare(ctx: *Context, body: Code, path: []const u8, meta: UnitMeta) Failure!Value {
    try ctx.awaitLoad(path);
    if (ctx.records.get(path)) |record| return record.result;
    if (ctx.modules.get(path)) |result| return result;
    return runUnit(ctx, body, path, meta, false);
}

pub fn runCup(ctx: *Context, body: Code, path: []const u8, meta: UnitMeta) Failure!Value {
    try ctx.awaitLoad(path);
    if (ctx.records.get(path)) |record| if (record.cup) |owner| return .{ .object = owner };
    if (ctx.cups.get(path)) |cup| return cup;
    // First-load rule: a path that already ran bare is wrapped, never re-run.
    if (ctx.records.contains(path) or ctx.modules.contains(path)) return wrapCup(ctx, path, meta);
    return runUnit(ctx, body, path, meta, true);
}

pub fn wrapCup(ctx: *Context, path: []const u8, meta: UnitMeta) Failure!Value {
    if (ctx.cups.get(path)) |cup| return cup;
    const record = try loadedRecord(ctx, path);
    if (record.cup) |owner| return .{ .object = owner };
    // The bare load's own export statement wins over one passed later.
    if (record.exports == null) record.exports = if (meta.exports) |names| try ownNames(ctx, names) else null;
    if (record.locals.len == 0) record.locals = try ownLocals(ctx, meta.locals);
    const cup: Value = .{ .object = try ctx.object(.{ .cup = .{
        .map = &ctx.program_map,
        .root = record.root,
        .exports = record.exports,
        .locals = record.locals,
    } }) };
    var kept = [_]Value{cup};
    var roots: Roots = .{ .values = &kept };
    roots.push(ctx);
    defer roots.pop(ctx);
    try ctx.cups.put(ctx.a, record.path, cup);
    record.cup = cup.object;
    return cup;
}

pub fn isLoaded(ctx: *Context, path: []const u8) bool {
    return ctx.records.contains(path) or ctx.modules.contains(path) or ctx.cups.contains(path);
}

// ---- Compiled cups: blessed helpers and the dlopen loader ----

/// Allocate a bare env for state an extension captures (its `locals` slots are
/// nil). Home inheritance matches `Frame.prepare`: a nested env takes its
/// parent's home, and a root env takes the home active right now (the cup
/// whose `init` is running, or null).
pub fn makeEnv(ctx: *Context, parent: ?*Env, locals: usize) Failure!*Env {
    const values = try ctx.a.alloc(Value, locals);
    errdefer ctx.a.free(values);
    @memset(values, .nil);
    const owner = try ctx.object(.{ .env = undefined });
    const home = if (parent) |scope| scope.home else ctx.home;
    owner.payload.env = .{ .owner = owner, .parent = parent, .values = values, .home = home };
    return &owner.payload.env;
}

/// Bounds-checked positional accessor for callbacks, which receive already
/// bound positional arguments.
pub fn argValue(args: []const Value, index: usize, default: Value) Value {
    return if (index < args.len) args[index] else default;
}

/// Declare the initializing cup's top-level local table (the compiled-cup
/// equivalent of the `locals` half of a source cup's `UnitMeta`). Only valid
/// while that cup's `init` runs: `ctx.home` names it. The names are copied and
/// owned by the cup; the last call wins. Together with `cupRestrictExports`
/// this is how a generated init transfers everything the binder knew about
/// the unit into the cup the loader built.
pub fn cupSetLocals(ctx: *Context, locals: []const CupLocal) Failure!void {
    const cup = ctx.home orelse return ctx.fail("local table requires an initializing cup");
    if (!is(.{ .object = cup }, .cup)) return ctx.fail("local table requires an initializing cup");
    const view = &cup.payload.cup;
    const owned = try ownLocals(ctx, locals);
    if (view.owned_locals) |previous| {
        for (previous) |local| ctx.a.free(local.name);
        ctx.a.free(previous);
    }
    view.owned_locals = owned;
    view.locals = owned;
}

/// Restrict the exporting cup's view to exactly `names` (the compiled-cup
/// equivalent of a source cup's `export A, B`). Only valid while that cup's
/// `init` runs: the loader makes the cup the active home, so `ctx.home` names
/// it. Names are copied and owned by the cup; the last call wins. The GC marks
/// `ctx.home` directly (see `collect`), so the cup is safe here even before it
/// is cached.
pub fn cupRestrictExports(ctx: *Context, names: []const []const u8) Failure!void {
    const cup = ctx.home orelse return ctx.fail("export restriction requires an initializing cup");
    if (!is(.{ .object = cup }, .cup)) return ctx.fail("export restriction requires an initializing cup");
    const view = &cup.payload.cup;
    const owned = try ownNames(ctx, names);
    if (view.owned_exports) |previous| {
        for (previous) |name| ctx.a.free(name);
        ctx.a.free(previous);
    }
    view.owned_exports = owned;
    view.exports = owned;
}

/// Load a compiled cup: an ELF shared object exporting `grappa_cup_abi`
/// (checked against `abi_token` before any cup code runs) and
/// `grappa_cup_init`. The loader caches by resolved path like `runCup`, runs
/// `init` with the fresh cup as the active home, and never `dlclose`s: native
/// function pointers stored in live closures must stay valid for the process.
pub fn loadCompiledCup(ctx: *Context, path: []const u8) Failure!Value {
    try ctx.awaitLoad(path);
    if (ctx.cups.get(path)) |cup| return cup;
    if (ctx.records.get(path)) |record| if (record.cup) |owner| return .{ .object = owner };
    if (ctx.load_depth == ctx.loading.len) return ctx.fail("source load nesting is too deep");
    if (ctx.isLoading(path) or ctx.in_flight.contains(path)) return ctx.fail("cyclic source load");

    try cup_library.check(ctx, path, null);
    const terminated = try ctx.a.dupeSentinel(u8, path, 0);
    defer ctx.a.free(terminated);
    // RTLD_LOCAL is the implicit zero of `RTLD`; RTLD_NOW resolves eagerly.
    // A failed open holds nothing, and a successful one is deliberately never
    // closed: its function pointers live in closures until the process exits.
    const handle = std.c.dlopen(terminated.ptr, .{ .NOW = true }) orelse {
        const detail = std.c.dlerror();
        return ctx.failFmt("could not load compiled cup '{s}': {s}", .{
            path,
            if (detail) |message| std.mem.span(message) else "unknown dynamic loader error",
        });
    };
    // A `build-cup --shared` cup gets this runtime's table first.
    _ = cup_library.bind(handle);
    const abi_symbol = std.c.dlsym(handle, "grappa_cup_abi") orelse
        return ctx.failFmt("cup '{s}' does not export grappa_cup_abi", .{path});
    const abi_function: *const fn () callconv(.c) c_int = @ptrCast(@alignCast(abi_symbol));
    const token = abi_function();
    if (token != abi_token) return ctx.failFmt(
        "cup '{s}' was built for a different Grappa ABI (expected {x}, got {x}); rebuild it with this Grappa version",
        .{ path, @as(u32, @bitCast(abi_token)), @as(u32, @bitCast(token)) },
    );
    const init_symbol = std.c.dlsym(handle, "grappa_cup_init") orelse
        return ctx.failFmt("cup '{s}' does not export grappa_cup_init", .{path});
    const init_function: *const fn (*Context) callconv(.c) c_int = @ptrCast(@alignCast(init_symbol));

    const record = try ctx.a.create(Module);
    errdefer record.release(ctx.a);
    // `create` leaves the struct undefined; zero it before writing fields.
    record.* = .{};
    record.path = try ctx.a.dupe(u8, path);
    // The cup object owns its fresh map from the first moment: a failed `init`
    // leaves it as unreachable garbage that the sweeper releases.
    const cup: *Object = try ctx.object(.{ .cup = .{
        .map = try cupMap(ctx),
        .root = null,
        .exports = null,
        .locals = &.{},
    } });

    // Nothing is cached until `init` returns, so root the cup and its result.
    var kept = [_]Value{ .{ .object = cup }, .nil };
    var roots: Roots = .{ .values = &kept };
    roots.push(ctx);
    defer roots.pop(ctx);

    try ctx.in_flight.put(ctx.a, record.path, {});
    defer _ = ctx.in_flight.remove(record.path);
    ctx.loading[ctx.load_depth] = record.path;
    ctx.load_depth += 1;
    defer ctx.load_depth -= 1;

    const home = ctx.enterHome(cup);
    defer ctx.leaveHome(home);
    errdefer mixins.retract(ctx, cup);
    const outer = ctx.recording;
    ctx.recording = record;
    defer ctx.recording = outer;

    if (init_function(ctx) != 0) {
        // `init` runs the cup's own code and reports failure through
        // `ctx.fail`; keep its diagnostic when it set one.
        return ctx.fail(if (ctx.message.len != 0) ctx.message else "compiled cup init failed");
    }
    cup.payload.cup.root = record.root;
    kept[1] = .{ .object = cup };
    record.result = kept[1];
    record.cup = cup;
    try ctx.records.put(ctx.a, record.path, record);
    errdefer _ = ctx.records.remove(record.path);
    try ctx.modules.put(ctx.a, record.path, kept[1]);
    errdefer _ = ctx.modules.remove(record.path);
    try ctx.cups.put(ctx.a, record.path, kept[0]);
    errdefer _ = ctx.cups.remove(record.path);
    return .{ .object = cup };
}

/// Load a statically linked extension from `ctx.static_cups`, cached in
/// `ctx.cups`/`ctx.records` under the registry name (bare words; file cups are
/// keyed by resolved paths, so the two namespaces cannot collide). Mirrors the
/// compiled-cup loader's cup setup: fresh seeded map, cup as active home,
/// `register` runs under a fresh cup scope, nothing is cached on failure.
pub fn loadStaticCup(ctx: *Context, name: []const u8) Failure!Value {
    try ctx.awaitLoad(name);
    if (ctx.cups.get(name)) |cup| return cup;
    if (ctx.records.get(name)) |record| if (record.cup) |owner| return .{ .object = owner };
    const registry = ctx.static_cups orelse return ctx.failFmt("static cup '{s}' is not registered", .{name});
    var found: ?StaticCup = null;
    for (registry) |cup_entry| {
        if (eql(u8, cup_entry.name, name)) {
            found = cup_entry;
            break;
        }
    }
    const extension = found orelse return ctx.failFmt("static cup '{s}' is not registered", .{name});
    if (ctx.load_depth == ctx.loading.len) return ctx.fail("source load nesting is too deep");
    if (ctx.isLoading(name) or ctx.in_flight.contains(name)) return ctx.fail("cyclic source load");

    const record = try ctx.a.create(Module);
    errdefer record.release(ctx.a);
    record.* = .{};
    record.path = try ctx.a.dupe(u8, name);
    // The cup object owns its fresh map from the first moment: a failed
    // `register` leaves it as unreachable garbage that the sweeper releases.
    const cup: *Object = try ctx.object(.{ .cup = .{
        .map = try cupMap(ctx),
        .root = null,
        .exports = null,
        .locals = &.{},
    } });

    // Nothing is cached until `register` returns, so root the cup and result.
    var kept = [_]Value{ .{ .object = cup }, .nil };
    var roots: Roots = .{ .values = &kept };
    roots.push(ctx);
    defer roots.pop(ctx);

    try ctx.in_flight.put(ctx.a, record.path, {});
    defer _ = ctx.in_flight.remove(record.path);
    ctx.loading[ctx.load_depth] = record.path;
    ctx.load_depth += 1;
    defer ctx.load_depth -= 1;

    const home = ctx.enterHome(cup);
    defer ctx.leaveHome(home);
    errdefer mixins.retract(ctx, cup);
    const outer = ctx.recording;
    ctx.recording = record;
    defer ctx.recording = outer;

    if (extension.external) |register| try ctx.fromStatus(register(ctx)) else try extension.register.?(ctx);
    cup.payload.cup.root = record.root;
    kept[1] = .{ .object = cup };
    record.result = kept[1];
    record.cup = cup;
    try ctx.records.put(ctx.a, record.path, record);
    errdefer _ = ctx.records.remove(record.path);
    try ctx.modules.put(ctx.a, record.path, kept[1]);
    errdefer _ = ctx.modules.remove(record.path);
    try ctx.cups.put(ctx.a, record.path, kept[0]);
    errdefer _ = ctx.cups.remove(record.path);
    return .{ .object = cup };
}

/// The classic merge of a bare `load` for a compiled or static cup:
/// every name a send to the cup answers goes into the program map,
/// overwriting as a bare source load would. An aliased load
/// (`load "x" as y`) must not call this.
pub fn mergeCup(ctx: *Context, cup: Value) Failure!void {
    if (!is(cup, .cup)) return ctx.fail("bare load merge requires a cup value");
    const view = &cup.object.payload.cup;
    // A `wrapCup` cup shares the program map: its globals are the lobby's own
    // names already, and merging a map into itself while iterating it is wrong.
    if (view.map == &ctx.program_map) return;
    const seed = ctx.seed orelse &ctx.program_map;
    var it = view.map.iterator();
    while (it.next()) |item| {
        const name = item.key_ptr.*;
        // The same export filter step 3b (`cupValue`) applies to a send:
        // without a list every cup global answers, with one only listed names.
        if (view.exports) |names| {
            var listed = false;
            for (names) |exported| if (eql(u8, exported, name)) {
                listed = true;
                break;
            };
            if (!listed) continue;
        }
        // A name the cup merely inherited from the startup seed (the builtins,
        // `ARGV`, `Env`) is not one it publishes: a program that redefined it
        // before the load keeps its own definition, because the clone still
        // holds the seed's value bit for bit.
        if (seed.get(name)) |inherited| if (std.meta.eql(inherited, item.value_ptr.*)) continue;
        try ctx.program_map.put(ctx.a, name, item.value_ptr.*);
    }
}

pub fn truth(value: Value) bool {
    return switch (value) {
        .nil => false,
        .boolean => |boolean| boolean,
        else => true,
    };
}

pub fn list(ctx: *Context) Failure!Value {
    return .{ .object = try ctx.object(.{ .collection = .{} }) };
}

pub fn lick(ctx: *Context, name: Value, attributes: Value, inner: Value) Failure!Value {
    return .{ .object = try ctx.object(.{ .lick = .{ .name = name, .attributes = attributes, .inner = inner } }) };
}

pub fn closure(ctx: *Context, body: Body, env: *Env, params: []const Parameter) Failure!Value {
    return makeClosure(ctx, .{ .native = body }, env, params);
}

pub fn makeClosure(ctx: *Context, code: Code, env: *Env, params: []const Parameter) Failure!Value {
    const owned = try ctx.a.dupe(Parameter, params);
    errdefer ctx.a.free(owned);
    return .{ .object = try ctx.object(.{ .closure = .{ .code = code, .parent = env, .params = owned } }) };
}

pub fn class(ctx: *Context, parent: Value, constructor: Value) Failure!Value {
    if (isMixin(parent)) return ctx.fail("a mixin cannot be a parent class");
    // A parentless class takes the `Class` kind's own object, so the
    // identifier `Class` and `Class …` yield the same class and
    // `x is(Class)` compares like with like.
    if (!is(parent, .class) and constructor == .nil) return ctx.kinds[@backingInt(Kind.Class)];
    const base = if (is(parent, .class)) parent else ctx.kinds[@backingInt(Kind.Object)];
    return .{ .object = try ctx.object(.{ .class = .{ .parent = base, .constructor = constructor } }) };
}

pub fn is(value: Value, comptime tag: std.meta.Tag(Object.Payload)) bool {
    return value == .object and value.object.payload == tag;
}

pub fn isMixin(value: Value) bool {
    return is(value, .class) and value.object.payload.class.requires != null;
}

pub fn text(value: Value) ?[]const u8 {
    if (value == .string) return value.string;
    if (is(value, .text)) return value.object.payload.text;
    return null;
}

/// The bytes of any path-typed argument: a string, a text object, or a
/// `Path` value (shell-objects.md §1, §4.4).
pub fn pathText(value: Value) ?[]const u8 {
    if (text(value)) |bytes| return bytes;
    if (is(value, .path)) return text(value.object.payload.path);
    return null;
}

fn ownText(ctx: *Context, bytes: []u8) Failure!Value {
    errdefer ctx.a.free(bytes);
    return .{ .object = try ctx.object(.{ .text = bytes }) };
}

pub fn copyText(ctx: *Context, value: []const u8) Failure!Value {
    return ownText(ctx, try ctx.a.dupe(u8, value));
}

pub fn copyBytes(ctx: *Context, value: []const u8) Failure!Value {
    return ownBytes(ctx, try ctx.a.dupe(u8, value));
}

pub fn ownBytes(ctx: *Context, bytes: []u8) Failure!Value {
    errdefer ctx.a.free(bytes);
    return .{ .object = try ctx.object(.{ .bytes = bytes }) };
}

fn kindOf(value: Value) Kind {
    return switch (value) {
        .nil => .Nil,
        .boolean => .Boolean,
        .integer => .Integer,
        .decimal => .Double,
        .string => .String,
        .object => |object| switch (object.payload) {
            .text => .String,
            .bytes => .Bytes,
            .file => .File,
            .directory => .Directory,
            .path => .Path,
            .process => .Process,
            .cursor => .Cursor,
            .collection => |c| if (c.table) .Table else .Tuple,
            .closure, .bound => .Function,
            .class => |k| if (k.requires == null) .Class else .Mixin,
            .instance, .cup => .Object,
            .lick => .Lick,
            .tui => .TUI,
            .relational_mixin, .cli_mixin => .Mixin,
            .cli => .CLI,
            .command => .Command,
            .pool => .ProcessPool,
            .command_stream => .CommandStream,
            .command_adapter => .CommandAdapter,
            .env => unreachable,
        },
    };
}

fn kindValue(ctx: *Context, value: Value) Value {
    if (is(value, .instance)) return value.object.payload.instance.type;
    return ctx.kinds[@backingInt(kindOf(value))];
}

fn typeName(ctx: *Context, value: Value) []const u8 {
    const kind = kindValue(ctx, value);
    return if (kind.object.payload.class.name.len == 0) "Object" else kind.object.payload.class.name;
}

pub fn define(ctx: *Context, target: Value, name: []const u8, value: Value) Failure!void {
    if (is(target, .instance) and target.object == ctx.lobby.object) {
        if (is(value, .class) and value.object.payload.class.name.len == 0) value.object.payload.class.name = name;
        return ctx.globals.put(ctx.a, name, value);
    }
    if (!is(target, .class)) return ctx.fail("method definitions require a class");
    try mixins.checkDefinition(ctx, target, name);
    const type_ = &target.object.payload.class;
    const owner = try ownerSlot(ctx, target);
    try type_.members.put(ctx.a, name, value);
    setOwner(type_, name, owner);
}

/// The cup to record as the author of a message about to be stored in `target`,
/// with room for it; null for the program and for other classes.
fn ownerSlot(ctx: *Context, target: Value) Failure!?*Object {
    const cup = ctx.home orelse return null;
    if (mixins.builtinKind(ctx, target) == null) return null;
    try target.object.payload.class.owners.ensureUnusedCapacity(ctx.a, 1);
    return cup;
}

/// After `name` is stored: it is now `owner`'s, or the program's.
fn setOwner(type_: *Klass, name: []const u8, owner: ?*Object) void {
    if (owner) |cup| {
        type_.owners.putAssumeCapacity(type_.members.getKey(name).?, cup);
    } else _ = type_.owners.remove(name);
}

/// Install a method on a class, copying the name so a computed key cannot
/// dangle once the caller frees it.
pub fn installMethod(ctx: *Context, target: Value, name: []const u8, method: Value) Failure!Value {
    try mixins.checkDefinition(ctx, target, name);
    const type_ = &target.object.payload.class;
    const owner = try ownerSlot(ctx, target);
    if (type_.members.getPtr(name)) |entry_| {
        entry_.* = method;
    } else {
        const owned = try ctx.a.dupe(u8, name);
        errdefer ctx.a.free(owned);
        try type_.owned_names.append(ctx.a, owned);
        errdefer _ = type_.owned_names.pop();
        try type_.members.put(ctx.a, owned, method);
    }
    setOwner(type_, name, owner);
    return method;
}

pub fn getPath(value: Value, name: []const u8) Value {
    if (is(value, .cli)) return value.object.payload.cli.get(name);
    if (is(value, .command)) return value.object.payload.command.get(name);
    if (is(value, .command_adapter) and eql(u8, name, "format")) return .{ .string = value.object.payload.command_adapter.name() };
    if (is(value, .cursor) and eql(u8, name, "result")) return pipeline.commandResult(value);
    if (is(value, .process)) {
        const state = value.object.payload.process;
        if (eql(u8, name, "pid")) return .{ .integer = state.pid };
        if (eql(u8, name, "start")) return if (state.start) |start| .{ .integer = start } else .nil;
        if (state.controlled) |controlled| return controlled.get(name);
    }
    if (!is(value, .instance)) return .nil;
    return value.object.payload.instance.fields.get(name) orelse .nil;
}

/// The native part of an instance, or null.
pub fn nativeOf(value: Value) ?Native {
    return if (is(value, .instance)) value.object.payload.instance.native else null;
}

/// Hand `native` to an instance, which owns it from here on. When this fails
/// nothing was taken over and the state is still the caller's.
pub fn setNative(ctx: *Context, value: Value, native: Native) Failure!void {
    if (!is(value, .instance)) return ctx.fail("native state requires an object");
    if (value.object.payload.instance.native != null) return ctx.fail("object already has native state");
    value.object.payload.instance.native = native;
}

pub fn setPath(ctx: *Context, value: Value, name: []const u8, field: Value) Failure!void {
    if (!is(value, .instance)) return ctx.fail("path assignment requires an object");
    try value.object.payload.instance.fields.put(ctx.a, name, field);
}

pub fn fileInfo(ctx: *Context, parent: []const u8, name: []const u8, kind: ?[]const u8, size: ?i64, modified: ?i64) Failure!Value {
    const record: Value = .{ .object = try ctx.object(.{ .instance = .{ .type = ctx.kinds[@backingInt(Kind.FileInfo)] } }) };
    try setPath(ctx, record, "name", try ownText(ctx, try ctx.a.dupe(u8, name)));
    try setPath(ctx, record, "path", try ownText(ctx, try std.fs.path.join(ctx.a, &.{ parent, name })));
    try setPath(ctx, record, "kind", if (kind) |k| .{ .string = k } else .nil);
    try setPath(ctx, record, "size", if (size) |n| .{ .integer = n } else .nil);
    try setPath(ctx, record, "modified", if (modified) |n| .{ .integer = n } else .nil);
    return record;
}

/// Constructors keep a string or text argument as given (preserved) and copy
/// the bytes of a `Path` argument, so the constructed object stays independent
/// of the given Path value (shell-objects.md §4.1).
fn coercePathValue(ctx: *Context, value: Value) Failure!Value {
    if (is(value, .path)) return copyText(ctx, text(value.object.payload.path).?);
    return value;
}

/// A `Path` value taking ownership of freshly allocated bytes.
fn pathValue(ctx: *Context, bytes: []u8) Failure!Value {
    errdefer ctx.a.free(bytes);
    return .{ .object = try ctx.object(.{ .path = try ownText(ctx, bytes) }) };
}

/// A `Process` value for a pid (shell-objects.md §8.1): the lazy observation
/// payload, no I/O, valid for a dead pid. Used by the `Process` constructor
/// and by a live controlled `Process`'s `/process` field.
pub fn processValue(ctx: *Context, pid: i64) Failure!Value {
    return .{ .object = try ctx.object(.{ .process = .{ .pid = pid, .start = null } }) };
}

/// One process snapshot as a named table (shell-objects.md §8.2): a plain
/// record, so a collected tuple of them can `extend relalg`.
pub fn processTable(ctx: *Context, snapshot: process.Snapshot) Failure!Value {
    const table: Value = .{ .object = try ctx.object(.{ .collection = .{ .table = true } }) };
    var kept = [_]Value{table};
    var roots: Roots = .{ .values = &kept };
    roots.push(ctx);
    defer roots.pop(ctx);
    defer ctx.a.free(snapshot.name);
    defer ctx.a.free(snapshot.state);
    try put(ctx, table, .{ .string = "pid" }, .{ .integer = snapshot.pid }, true);
    try put(ctx, table, .{ .string = "name" }, try copyText(ctx, snapshot.name), true);
    try put(ctx, table, .{ .string = "state" }, try copyText(ctx, snapshot.state), true);
    try put(ctx, table, .{ .string = "parent" }, .{ .integer = snapshot.parent }, true);
    try put(ctx, table, .{ .string = "start" }, .{ .integer = snapshot.start }, true);
    return table;
}

/// A table-view event as the handler's argument: `(select=n)` or
/// `(activate=n)` (plans/tui-views.md §4).
fn eventTable(ctx: *Context, name: []const u8, index: usize) Failure!Value {
    const table: Value = .{ .object = try ctx.object(.{ .collection = .{ .table = true } }) };
    try put(ctx, table, .{ .string = name }, intValue(index), true);
    return table;
}

// Styled view models (plans/tui-views.md §3-§4). The data thread encodes a
// model into the record the UI thread decodes: a kind byte, for tables an i64
// initial cursor and a u32 header count, a u32 line count, then per line a u32
// span count and per span attrs, fg, bg, pad, a u32 length, and UTF-8 text.
// Lines that cannot fit the session's frame bound are dropped whole, so the
// record is always well formed. Mirrors terminal.Session's frame size.
const model_capacity: usize = 16384;
const style_bold: u8 = 1;
const style_dim: u8 = 2;
const style_underline: u8 = 4;
const style_reverse: u8 = 8;
const style_standout: u8 = 16;
const style_colors = [_][]const u8{ "default", "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };

const Style = struct { attrs: u8 = 0, fg: u8 = 0, bg: u8 = 0 };

fn styleToken(ctx: *Context, token: []const u8) Failure!u8 {
    for (style_colors, 0..) |name, index| if (eql(u8, token, name)) return @intCast(index);
    return ctx.failFmt("unknown style token '{s}'", .{token});
}

/// `style` is space-separated tokens: attributes, one foreground color, and
/// `on <color>` for the background. An unknown token, or a dangling `on`,
/// fails naming the token.
fn parseStyle(ctx: *Context, source: []const u8) Failure!Style {
    var style: Style = .{};
    var background = false;
    var tokens = std.mem.tokenizeScalar(u8, source, ' ');
    while (tokens.next()) |token| {
        if (background) {
            style.bg = try styleToken(ctx, token);
            background = false;
        } else if (eql(u8, token, "bold")) {
            style.attrs |= style_bold;
        } else if (eql(u8, token, "dim")) {
            style.attrs |= style_dim;
        } else if (eql(u8, token, "underline")) {
            style.attrs |= style_underline;
        } else if (eql(u8, token, "reverse")) {
            style.attrs |= style_reverse;
        } else if (eql(u8, token, "standout")) {
            style.attrs |= style_standout;
        } else if (eql(u8, token, "on")) {
            background = true;
        } else {
            style.fg = try styleToken(ctx, token);
        }
    }
    if (background) return ctx.failFmt("unknown style token '{s}'", .{"on"});
    return style;
}

const ModelWriter = struct {
    ctx: *Context,
    out: List(u8) = .empty,
    count_at: usize = 0,
    lines: u32 = 0,

    fn init(ctx: *Context, kind: u8, selected: i64, header: usize) Failure!ModelWriter {
        var writer: ModelWriter = .{ .ctx = ctx };
        errdefer writer.out.deinit(ctx.a);
        try writer.int(u8, kind);
        if (kind == 2) {
            try writer.int(i64, selected);
            try writer.int(u32, @intCast(header));
        }
        writer.count_at = writer.out.items.len;
        try writer.int(u32, 0);
        return writer;
    }

    fn int(writer: *ModelWriter, comptime T: type, value: T) Failure!void {
        try writer.out.appendSlice(writer.ctx.a, std.mem.asBytes(&value));
    }

    /// One span; false, with nothing appended, when it cannot fit.
    fn span(writer: *ModelWriter, body: []const u8, style: Style) Failure!bool {
        if (writer.out.items.len + 8 + body.len > model_capacity) return false;
        try writer.int(u8, style.attrs);
        try writer.int(u8, style.fg);
        try writer.int(u8, style.bg);
        try writer.int(u8, 0);
        try writer.int(u32, @intCast(body.len));
        try writer.out.appendSlice(writer.ctx.a, body);
        return true;
    }

    /// One line as a single styled span.
    fn textLine(writer: *ModelWriter, body: []const u8, style: Style) Failure!bool {
        const start = writer.out.items.len;
        try writer.int(u32, 0);
        if (!try writer.span(body, style)) {
            writer.out.items.len = start;
            return false;
        }
        std.mem.writeInt(u32, writer.out.items[start..][0..4], 1, .little);
        writer.lines += 1;
        return true;
    }

    /// One line from a Grappa value: a tuple is a sequence of spans, anything
    /// else is one span. False when the line cannot fit whole.
    fn line(writer: *ModelWriter, value: Value) Failure!bool {
        const start = writer.out.items.len;
        try writer.int(u32, 0);
        var spans: u32 = 0;
        if (is(value, .collection) and !value.object.payload.collection.table) {
            for (value.object.payload.collection.items.items) |item| {
                if (!try writer.valueSpan(item)) {
                    writer.out.items.len = start;
                    return false;
                }
                spans += 1;
            }
            if (spans == 0) {
                if (!try writer.span("", .{})) {
                    writer.out.items.len = start;
                    return false;
                }
                spans = 1;
            }
        } else {
            if (!try writer.valueSpan(value)) {
                writer.out.items.len = start;
                return false;
            }
            spans = 1;
        }
        std.mem.writeInt(u32, writer.out.items[start..][0..4], spans, .little);
        writer.lines += 1;
        return true;
    }

    /// A span is a string, a `(text=…, style=…)` table, or any other value
    /// rendered as `show` would render it.
    fn valueSpan(writer: *ModelWriter, value: Value) Failure!bool {
        var style: Style = .{};
        var body: []const u8 = "";
        var owned: ?[]u8 = null;
        defer if (owned) |bytes| writer.ctx.a.free(bytes);
        if (is(value, .collection) and value.object.payload.collection.table) {
            const content = try at(writer.ctx, value, .{ .string = "text" });
            body = text(content) orelse return writer.ctx.fail("TUI view span text must be a string");
            const declared = try at(writer.ctx, value, .{ .string = "style" });
            if (declared != .nil) {
                const name = text(declared) orelse return writer.ctx.fail("TUI view span style must be a string");
                style = try parseStyle(writer.ctx, name);
            }
        } else if (text(value)) |bytes| {
            body = bytes;
        } else {
            const rendered = try formatOwned(writer.ctx, value);
            owned = rendered;
            body = rendered;
        }
        return writer.span(body, style);
    }

    fn finish(writer: *ModelWriter) Failure![]u8 {
        std.mem.writeInt(u32, writer.out.items[writer.count_at..][0..4], writer.lines, .little);
        return writer.out.toOwnedSlice(writer.ctx.a);
    }
};

/// `TUI view(model)`: a tuple of lines, where a line is a string, a tuple of
/// spans, or a `(text=…, style=…)` table; any other model is one line.
fn encodeView(ctx: *Context, model: Value) Failure![]u8 {
    var writer = try ModelWriter.init(ctx, 1, 0, 0);
    errdefer writer.out.deinit(ctx.a);
    if (is(model, .collection) and !model.object.payload.collection.table) {
        for (model.object.payload.collection.items.items) |item| {
            if (!try writer.line(item)) break;
        }
    } else {
        _ = try writer.line(model);
    }
    return writer.finish();
}

extern "c" fn wcwidth(character: u32) c_int;

/// Display cells of UTF-8 text: wide characters count two, zero-width
/// combining marks count zero, and every control or invalid byte counts one
/// (the UI renders those as a space).
fn displayWidth(body: []const u8) usize {
    var width: usize = 0;
    var index: usize = 0;
    while (index < body.len) {
        const size = std.unicode.utf8ByteSequenceLength(body[index]) catch {
            width += 1;
            index += 1;
            continue;
        };
        if (index + size > body.len) {
            width += 1;
            break;
        }
        const codepoint = std.unicode.utf8Decode(body[index..][0..size]) catch {
            width += 1;
            index += 1;
            continue;
        };
        const cells = wcwidth(codepoint);
        width += if (cells > 0) @intCast(cells) else if (cells < 0) 1 else 0;
        index += size;
    }
    return width;
}

/// `TUI table(model)`: `(rows=…, columns=…, selected=n)` laid out as a bold
/// header line and one line per row, every column as wide as its widest cell
/// with two spaces between columns. The UI thread owns the cursor and the
/// reverse highlight (plans/tui-views.md §4).
fn tableView(ctx: *Context, model: Value) Failure!void {
    const ui = ctx.ui orelse return ctx.fail("TUI requires --tui");
    if (!is(model, .collection) or !model.object.payload.collection.table)
        return ctx.fail("TUI table requires a rows tuple");
    const rows_value = try at(ctx, model, .{ .string = "rows" });
    if (!is(rows_value, .collection) or rows_value.object.payload.collection.table)
        return ctx.fail("TUI table requires a rows tuple");
    const columns_value = try at(ctx, model, .{ .string = "columns" });
    var columns: []const Value = &.{};
    if (columns_value != .nil) {
        if (!is(columns_value, .collection) or columns_value.object.payload.collection.table)
            return ctx.fail("TUI table requires a columns tuple");
        columns = columns_value.object.payload.collection.items.items;
    }
    const selected_value = try at(ctx, model, .{ .string = "selected" });
    if (selected_value != .nil and selected_value != .integer) return ctx.fail("TUI table selected must be an integer");
    const rows = rows_value.object.payload.collection.items.items;

    // Render every cell once; a row that is not a tuple is one cell.
    var texts: List([]const u8) = .empty;
    defer {
        for (texts.items) |bytes| ctx.a.free(bytes);
        texts.deinit(ctx.a);
    }
    var row_lengths: List(usize) = .empty;
    defer row_lengths.deinit(ctx.a);
    var widths: List(usize) = .empty;
    defer widths.deinit(ctx.a);
    try widths.appendNTimes(ctx.a, 0, columns.len);
    for (rows) |row| {
        if (is(row, .collection) and !row.object.payload.collection.table) {
            try row_lengths.append(ctx.a, row.object.payload.collection.items.items.len);
            for (row.object.payload.collection.items.items, 0..) |cell, column| {
                const body = try formatOwned(ctx, cell);
                errdefer ctx.a.free(body);
                try texts.append(ctx.a, body);
                if (column >= widths.items.len) try widths.appendNTimes(ctx.a, 0, column + 1 - widths.items.len);
                widths.items[column] = @max(widths.items[column], displayWidth(body));
            }
        } else {
            const body = try formatOwned(ctx, row);
            errdefer ctx.a.free(body);
            try texts.append(ctx.a, body);
            try row_lengths.append(ctx.a, 1);
            if (widths.items.len == 0) try widths.append(ctx.a, 0);
            widths.items[0] = @max(widths.items[0], displayWidth(body));
        }
    }
    var header: List([]const u8) = .empty;
    defer {
        for (header.items) |bytes| ctx.a.free(bytes);
        header.deinit(ctx.a);
    }
    for (columns, 0..) |column, index| {
        const body = try formatOwned(ctx, column);
        errdefer ctx.a.free(body);
        try header.append(ctx.a, body);
        if (index >= widths.items.len) try widths.appendNTimes(ctx.a, 0, index + 1 - widths.items.len);
        widths.items[index] = @max(widths.items[index], displayWidth(body));
    }

    var selected: i64 = if (selected_value == .integer) selected_value.integer else 0;
    if (rows.len != 0) selected = @min(@max(selected, 0), @as(i64, @intCast(rows.len)) - 1);

    var writer = try ModelWriter.init(ctx, 2, selected, @intFromBool(header.items.len != 0));
    errdefer writer.out.deinit(ctx.a);
    var buffer: List(u8) = .empty;
    defer buffer.deinit(ctx.a);
    if (header.items.len != 0) {
        for (header.items, 0..) |body, index| {
            if (index != 0) try buffer.appendSlice(ctx.a, "  ");
            try buffer.appendSlice(ctx.a, body);
            try buffer.appendNTimes(ctx.a, ' ', widths.items[index] - displayWidth(body));
        }
        _ = try writer.textLine(buffer.items, .{ .attrs = style_bold });
    }
    var start: usize = 0;
    for (row_lengths.items) |count| {
        buffer.clearRetainingCapacity();
        for (0..count) |column| {
            const body = texts.items[start + column];
            if (column != 0) try buffer.appendSlice(ctx.a, "  ");
            try buffer.appendSlice(ctx.a, body);
            try buffer.appendNTimes(ctx.a, ' ', widths.items[column] - displayWidth(body));
        }
        start += count;
        if (!try writer.textLine(buffer.items, .{})) break;
    }
    const bytes = try writer.finish();
    defer ctx.a.free(bytes);
    ui.publishModel(bytes);
}

pub fn isCommandResult(ctx: *Context, value: Value) bool {
    return is(value, .instance) and equal(value.object.payload.instance.type, ctx.kinds[@backingInt(Kind.CommandResult)]);
}

pub fn commandResult(ctx: *Context, pid: std.posix.pid_t, exit_code: ?u8, signal: ?std.posix.SIG, stdout: Value, stderr: Value, output_format: ?cli.Format) Failure!Value {
    const result: Value = .{ .object = try ctx.object(.{ .instance = .{ .type = ctx.kinds[@backingInt(Kind.CommandResult)] } }) };
    try setPath(ctx, result, "pid", .{ .integer = pid });
    try setPath(ctx, result, "exitCode", if (exit_code) |code| .{ .integer = code } else .nil);
    try setPath(ctx, result, "signal", if (signal) |value| .{ .integer = @backingInt(value) } else .nil);
    try setPath(ctx, result, "stdout", stdout);
    try setPath(ctx, result, "stderr", stderr);
    if (output_format) |contract| try setPath(ctx, result, "format", .{ .string = contract.name() });
    return result;
}

// Builds the error record at a catch boundary. The caller guarantees that only
// Runtime, Io, and Raise failures reach here; Cancelled and OutOfMemory must
// keep travelling through catch unchanged.
pub fn recover(ctx: *Context, err: Failure) Failure!Value {
    const raised = ctx.raising;
    const value = ctx.raise_value;
    const message = ctx.message;
    const path = ctx.source orelse "";
    const line = ctx.line;
    const column = ctx.column;
    ctx.message = "";
    ctx.raise_value = .nil;
    ctx.raising = false;
    const record: Value = .{ .object = try ctx.object(.{ .instance = .{ .type = ctx.kinds[@backingInt(Kind.Error)] } }) };
    var kept = [_]Value{ record, value };
    var roots: Roots = .{ .values = &kept };
    roots.push(ctx);
    defer roots.pop(ctx);
    const kind_name = if (raised) "Raise" else switch (err) {
        error.Runtime => "Runtime",
        error.Io => "Io",
        else => unreachable,
    };
    try setPath(ctx, record, "kind", try copyText(ctx, kind_name));
    try setPath(ctx, record, "message", try copyText(ctx, message));
    try setPath(ctx, record, "path", try copyText(ctx, path));
    try setPath(ctx, record, "line", .{ .integer = @intCast(line) });
    try setPath(ctx, record, "column", .{ .integer = @intCast(column) });
    try setPath(ctx, record, "value", if (raised) value else .nil);
    try setPath(ctx, record, "cause", .nil);
    return record;
}

// Used by generated catch arms, where the caught error has not been filtered.
pub fn recoverHost(ctx: *Context, err: Failure) Failure!Value {
    if (err == error.Cancelled or err == error.OutOfMemory) return err;
    return recover(ctx, err);
}

pub fn equal(a: Value, b: Value) bool {
    // A `Path` is a value: equal when the byte sequences are equal and never
    // equal to a plain string (shell-objects.md §4.3).
    if (is(a, .path) or is(b, .path))
        return is(a, .path) and is(b, .path) and
            eql(u8, text(a.object.payload.path).?, text(b.object.payload.path).?);
    if (text(a)) |left| return if (text(b)) |right| eql(u8, left, right) else false;
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .nil => true,
        .boolean => a.boolean == b.boolean,
        .integer => a.integer == b.integer,
        .decimal => a.decimal == b.decimal,
        .object => a.object == b.object,
        .string => unreachable,
    };
}

fn normalizedIndex(value: Value, count: usize) ?usize {
    if (value != .integer) return null;
    const index = if (value.integer < 0) value.integer + @as(i64, @intCast(count)) else value.integer;
    if (index < 0 or index >= count) return null;
    return @intCast(index);
}

fn utfCount(bytes: []const u8) usize {
    var result: usize = 0;
    for (bytes) |byte| if (byte & 0xc0 != 0x80) {
        result += 1;
    };
    return result;
}

fn utfOffset(bytes: []const u8, offset: usize) usize {
    var left = offset;
    for (bytes, 0..) |byte, index| {
        if (byte & 0xc0 == 0x80) continue;
        if (left == 0) return index;
        left -= 1;
    }
    return bytes.len;
}

pub fn at(ctx: *Context, container: Value, key: Value) Failure!Value {
    if (is(container, .collection)) {
        const contents = &container.object.payload.collection;
        if (!contents.table) return if (normalizedIndex(key, contents.items.items.len)) |i| contents.items.items[i] else .nil;
        for (contents.entries.items) |entry_| if (equal(entry_.key, key)) return entry_.value;
    }
    // a3: `at` on a string answers nil for every index (classic); character
    // indexing survives only as call syntax, see characterAt.
    if (text(container) != null) return .nil;
    if (is(container, .bytes)) {
        const bytes = container.object.payload.bytes;
        const index = intArg(key, -1);
        if (index < 0 or index >= bytes.len) return .nil;
        const offset: usize = @intCast(index);
        return copyBytes(ctx, bytes[offset..][0..1]);
    }
    return .nil;
}

/// Character indexing for string call syntax (`s(i)`, compat-remediation a3):
/// negative indices count from the end; out-of-range and non-integer are nil.
/// Kept apart from `at`, which answers nil on strings.
fn characterAt(ctx: *Context, container: Value, key: Value) Failure!Value {
    const bytes = text(container) orelse return .nil;
    const index = normalizedIndex(key, utfCount(bytes)) orelse return .nil;
    const start = utfOffset(bytes, index);
    // Strings share an original buffer only when it is a static literal.
    return ownText(ctx, try ctx.a.dupe(u8, bytes[start..utfOffset(bytes, index + 1)]));
}

pub fn push(ctx: *Context, container: Value, value: Value) Failure!void {
    const contents = &container.object.payload.collection;
    if (!contents.table) return contents.items.append(ctx.a, value);
    var index = contents.entries.items.len;
    for (contents.entries.items) |entry_| {
        if (entry_.key == .integer and entry_.key.integer >= index) index = @intCast(entry_.key.integer +| 1);
    }
    try put(ctx, container, .{ .integer = @intCast(index) }, value, true);
}

pub fn put(ctx: *Context, container: Value, key: Value, value: Value, keyed: bool) Failure!void {
    if (!is(container, .collection)) return;
    const contents = &container.object.payload.collection;
    if (!contents.table and !keyed) {
        if (normalizedIndex(key, contents.items.items.len)) |index| {
            contents.items.items[index] = value;
            return;
        }
        if (key == .integer and key.integer == contents.items.items.len) return contents.items.append(ctx.a, value);
    }
    if (!contents.table) {
        try contents.entries.ensureTotalCapacity(ctx.a, contents.items.items.len + 1);
        for (contents.items.items, 0..) |item, index| contents.entries.appendAssumeCapacity(.{ .key = .{ .integer = @intCast(index) }, .value = item });
        contents.items.deinit(ctx.a);
        contents.items = .empty;
        contents.table = true;
    }
    for (contents.entries.items) |*entry_| if (equal(entry_.key, key)) {
        entry_.value = value;
        return;
    };
    try contents.entries.append(ctx.a, .{ .key = key, .value = value });
}

pub const Op = enum { plus, minus, star, slash, percent, power, not, bitnot, equal, unequal, lt, le, gt, ge, cmp, left, right, bit_or, caret, amp };

fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .decimal => |d| d,
        else => null,
    };
}

pub fn unary(ctx: *Context, op: Op, value: Value) Failure!Value {
    switch (op) {
        .not => return .{ .boolean = !truth(value) },
        .bitnot => return if (value == .integer) .{ .integer = ~value.integer } else if (value == .decimal) .{ .decimal = 0 } else ctx.fail("expected a number"),
        .plus => return binary(ctx, .plus, .{ .integer = 0 }, value),
        .minus => return binary(ctx, .minus, .{ .integer = 0 }, value),
        else => unreachable,
    }
}

pub fn binary(ctx: *Context, op: Op, a: Value, b: Value) Failure!Value {
    if (op == .equal or op == .unequal) return .{ .boolean = equal(a, b) == (op == .equal) };
    if (op == .plus) {
        if (text(a)) |left| if (text(b)) |right| {
            return ownText(ctx, try std.mem.concat(ctx.a, u8, &.{ left, right }));
        };
    }
    if (a == .integer and b == .integer) {
        const x = a.integer;
        const y = b.integer;
        switch (op) {
            .lt => return .{ .boolean = x < y },
            .le => return .{ .boolean = x <= y },
            .gt => return .{ .boolean = x > y },
            .ge => return .{ .boolean = x >= y },
            .cmp => return .{ .integer = y -% x },
            .slash, .percent => {
                if (y == 0) return ctx.fail("division by zero");
                if (x == std.math.minInt(i64) and y == -1) return if (op == .percent) .{ .integer = 0 } else .{ .decimal = -@as(f64, @floatFromInt(x)) };
                return .{ .integer = if (op == .slash) @divTrunc(x, y) else @rem(x, y) };
            },
            .left, .right => {
                if (y < 0 or y > 63) return ctx.fail("invalid shift count");
                const s: u6 = @intCast(y);
                return .{ .integer = if (op == .right) x >> s else x << s };
            },
            .bit_or => return .{ .integer = x | y },
            .caret => return .{ .integer = x ^ y },
            .amp => return .{ .integer = x & y },
            .plus, .minus, .star => {
                const result = switch (op) {
                    .plus => @addWithOverflow(x, y),
                    .minus => @subWithOverflow(x, y),
                    .star => @mulWithOverflow(x, y),
                    else => unreachable,
                };
                if (result[1] == 0 and result[0] >= -0x4000000000000000 and result[0] < 0x4000000000000000)
                    return .{ .integer = result[0] };
            },
            .power => if (y >= 0) {
                if (std.math.powi(i64, x, y)) |result| return .{ .integer = result } else |_| {}
            },
            else => unreachable,
        }
    }

    if (lookupMethod(ctx, a, switch (op) {
        .plus => "+",
        .minus => "-",
        .star => "*",
        .slash => "/",
        .percent => "%",
        .power => "**",
        else => "",
    })) |method| if (is(method, .closure)) return call(ctx, method, a, &.{.{ .value = b }});

    const x = number(a) orelse return ctx.fail("expected a number");
    const y = number(b) orelse return ctx.fail("expected a number");
    return switch (op) {
        .lt => .{ .boolean = x < y },
        .le => .{ .boolean = x <= y },
        .gt => .{ .boolean = x > y },
        .ge => .{ .boolean = x >= y },
        .plus => .{ .decimal = x + y },
        .minus => .{ .decimal = x - y },
        .star => .{ .decimal = x * y },
        .slash => .{ .decimal = x / y },
        .percent => .{ .decimal = if (y == 0) std.math.nan(f64) else @rem(x, y) },
        .power => .{ .decimal = std.math.pow(f64, x, y) },
        .cmp => .{ .decimal = y - x },
        .left, .right => .{ .decimal = 0 },
        else => ctx.fail("operation requires integers"),
    };
}

fn lookupMethod(ctx: *Context, receiver: Value, name: []const u8) ?Value {
    if (name.len == 0) return null;
    const current = if (is(receiver, .class)) blk: {
        const info = &receiver.object.payload.class;
        const fallback: Kind = if (info.requires == null) .VTable else .Mixin;
        break :blk if (info.meta != .nil) info.meta else ctx.kinds[@backingInt(fallback)];
    } else kindValue(ctx, receiver);
    return chainMethod(current, name, null);
}

/// The member `name` of a class chain: each class's own members, then its
/// mixins latest first, then its parent. `skip` leaves one mixin out.
pub fn chainMethod(start: Value, name: []const u8, skip: ?*Object) ?Value {
    var current = start;
    while (is(current, .class)) {
        const info = &current.object.payload.class;
        if (info.members.get(name)) |method| return method;
        var index = info.mixins.items.len;
        while (index > 0) {
            index -= 1;
            const mixin = info.mixins.items[index].object;
            if (mixin == skip) continue;
            if (mixin.payload.class.members.get(name)) |method| return method;
        }
        current = info.parent;
    }
    return null;
}

pub fn call(ctx: *Context, callable: Value, receiver: Value, arguments: []const Argument) Failure!Value {
    if (ctx.depth >= 512) return ctx.fail("call depth exceeded");
    ctx.depth += 1;
    defer ctx.depth -= 1;

    if (is(callable, .bound)) {
        const bound = callable.object.payload.bound;
        return call(ctx, bound.callable, bound.receiver, arguments);
    }
    if (is(callable, .class)) {
        if (isMixin(callable)) return ctx.fail("a mixin cannot be instantiated");
        if (equal(callable, ctx.kinds[@backingInt(Kind.Mixin)])) return mixins.create(ctx, arguments);
        if (equal(callable, ctx.kinds[@backingInt(Kind.File)])) return openFile(ctx, arguments);
        if (equal(callable, ctx.kinds[@backingInt(Kind.CLI)])) return cli.newClient(ctx, arguments);
        if (equal(callable, ctx.kinds[@backingInt(Kind.Command)])) return cli.newCommand(ctx, arguments);
        if (equal(callable, ctx.kinds[@backingInt(Kind.ProcessPool)])) {
            if (arguments.len > 1) return ctx.fail("ProcessPool takes at most one limit");
            const limit = intArg(arg(arguments, 0, "limit", .{ .integer = 1 }), 1);
            if (limit < 0) return ctx.fail("pool limit must be a count");
            const heap = try ctx.a.create(command_pool.Pool);
            heap.* = command_pool.Pool.init(@intCast(limit));
            return .{ .object = try ctx.object(.{ .pool = heap }) };
        }
        if (equal(callable, ctx.kinds[@backingInt(Kind.Directory)])) {
            if (arguments.len != 1) return ctx.fail("Directory expects one path");
            const path = arg(arguments, 0, "path", .nil);
            const name = pathText(path) orelse return ctx.fail("directory path must be a string");
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return ctx.fail("invalid directory path");
            return .{ .object = try ctx.object(.{ .directory = try coercePathValue(ctx, path) }) };
        }
        if (equal(callable, ctx.kinds[@backingInt(Kind.Path)])) {
            if (arguments.len != 1) return ctx.fail("Path expects one path");
            const given = arg(arguments, 0, "path", .nil);
            const name = pathText(given) orelse return ctx.fail("path must be a string");
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return ctx.fail("invalid path");
            return .{ .object = try ctx.object(.{ .path = try coercePathValue(ctx, given) }) };
        }
        if (equal(callable, ctx.kinds[@backingInt(Kind.Process)])) {
            if (arguments.len != 1) return ctx.fail("Process expects one pid");
            const pid = arg(arguments, 0, "pid", .nil);
            if (pid != .integer or pid.integer < 0) return ctx.fail("process pid must be a nonnegative integer");
            return try processValue(ctx, pid.integer);
        }
        const instance: Value = .{ .object = try ctx.object(.{ .instance = .{ .type = callable } }) };
        var roots: Roots = .{ .values = &.{instance} };
        roots.push(ctx);
        defer roots.pop(ctx);
        var current = callable;
        var constructor: Value = .nil;
        while (is(current, .class)) {
            const spec = &current.object.payload.class;
            if (current.object.relational) instance.object.relational = true;
            if (constructor == .nil) constructor = spec.constructor;
            current = spec.parent;
        }
        if (constructor != .nil) _ = try call(ctx, constructor, instance, arguments);
        return instance;
    }
    if (is(callable, .closure)) {
        const cl = &callable.object.payload.closure;
        if (arguments.len > cl.params.len) return ctx.fail("too many arguments");
        const values = try ctx.a.alloc(Value, cl.params.len);
        defer ctx.a.free(values);
        const filled = try ctx.a.alloc(bool, cl.params.len);
        defer ctx.a.free(filled);
        @memset(filled, false);

        var slot: usize = 0;
        for (arguments) |argument| {
            var index = slot;
            if (argument.name) |name| {
                index = for (cl.params, 0..) |param, i| {
                    if (eql(u8, name, param.name)) break i;
                } else return ctx.fail("unknown named argument");
            } else {
                while (index < filled.len and filled[index]) : (index += 1) {}
                slot = index + 1;
            }
            if (index >= filled.len or filled[index]) return ctx.fail("duplicate argument");
            filled[index] = true;
            values[index] = argument.value;
        }
        for (filled, cl.params, values) |supplied, param, *value| {
            if (!supplied) {
                if (arguments.len != 0 and !param.optional) return ctx.fail("missing required argument");
                value.* = param.default;
            }
        }
        var roots: Roots = .{ .values = &.{ callable, receiver } };
        roots.push(ctx);
        defer roots.pop(ctx);
        // Home-map rule (plans/binding.md §7): the active globals map follows
        // the executing closure's defining unit. Both interpreted and native
        // closures pass through here, and the defer restores the caller's map
        // on every exit path.
        const home = if (cl.parent.home != ctx.home) ctx.enterHome(cl.parent.home) else null;
        defer if (home) |previous| ctx.leaveHome(previous);
        return cl.code.run(ctx, cl.parent, receiver, values);
    }
    if ((is(callable, .collection) or is(callable, .bytes)) and arguments.len != 0)
        return at(ctx, callable, arguments[0].value);
    // String callables keep classic character indexing (a3); `at` answers nil.
    if (text(callable) != null and arguments.len != 0)
        return characterAt(ctx, callable, arguments[0].value);
    return callable;
}

const Builtin = enum {
    print,
    say,
    string,
    number,
    integer,
    decimal,
    kind,
    length,
    at,
    put,
    push,
    pop,
    remove,
    delete,
    first,
    last,
    slice,
    reverse,
    join,
    clone,
    each,
    map,
    filter,
    sort,
    count,
    times,
    to,
    step,
    chr,
    ord,
    list,
    table,
    arity,
    minargs,
    name,
    data,
    attributes,
    inner,
    isa,
    integer_p,
    decimal_p,
    number_p,
    def,
    vtable,
    show,
    on,
    close,
    read,
    write,
    sqrt,
    abs,
    inspect,
    empty,
    keys,
    values,
    dynamic_eval,
    dynamic_load,
    continuation,
    width,
    height,
    licks,
    meta,
    extend,
    items,
    entries,
    run_command,
    start_command,
    pipe_command,
    stream_commands,
    wait_command,
    pool_spawn,
    pool_next,
    pool_drain,
    pool_running,
    cancel_command,
    command_argv,
    encode_command,
    decode_command,
    raise,
    parent,
    normalize,
    resolve,
    stat,
    open,
    snapshot,
    all,
    lines,
    json_lines,
    csv,
    view,
    cmp_op,
    pour,
};

const builtin_names = std.StaticStringMap(Builtin).initComptime(.{
    .{ "print", .print },           .{ "say", .say },               .{ "string", .string },             .{ "number", .number },
    .{ "integer", .integer },       .{ "double", .decimal },        .{ "decimal", .decimal },           .{ "kind", .kind },
    .{ "length", .length },         .{ "size", .length },           .{ "at", .at },                     .{ "put", .put },
    .{ "push", .push },             .{ "append", .push },           .{ "pop", .pop },                   .{ "remove", .remove },
    .{ "slice", .slice },           .{ "reverse", .reverse },       .{ "join", .join },                 .{ "clone", .clone },
    .{ "each", .each },             .{ "map", .map },               .{ "filter", .filter },             .{ "sort", .sort },
    .{ "count", .count },           .{ "times", .times },           .{ "to", .to },                     .{ "step", .step },
    .{ "chr", .chr },               .{ "ord", .ord },               .{ "list", .list },                 .{ "table", .table },
    .{ "arity", .arity },           .{ "minargs", .minargs },       .{ "name", .name },                 .{ "text", .data },
    .{ "data", .data },             .{ "attr", .attributes },       .{ "attributes", .attributes },     .{ "inner", .inner },
    .{ "is", .isa },                .{ "kind?", .isa },             .{ "vtable", .vtable },             .{ "show", .show },
    .{ "on", .on },                 .{ "close", .close },           .{ "read", .read },                 .{ "sqrt", .sqrt },
    .{ "abs", .abs },               .{ "inspect", .inspect },       .{ "empty", .empty },               .{ "empty?", .empty },
    .{ "keys", .keys },             .{ "values", .values },         .{ "delete", .delete },             .{ "first", .first },
    .{ "last", .last },             .{ "ins_sort", .sort },         .{ "isa?", .isa },                  .{ "subclass?", .isa },
    .{ "def", .def },               .{ "integer?", .integer_p },    .{ "double?", .decimal_p },         .{ "number?", .number_p },
    .{ "eval", .dynamic_eval },     .{ "load", .dynamic_load },     .{ "here", .continuation },         .{ "width", .width },
    .{ "height", .height },         .{ "licks", .licks },           .{ "meta", .meta },                 .{ "write", .write },
    .{ "extend", .extend },         .{ "items", .items },           .{ "entries", .entries },           .{ "run", .run_command },
    .{ "argv", .command_argv },     .{ "start", .start_command },   .{ "streaming", .stream_commands }, .{ "wait", .wait_command },
    .{ "spawn", .pool_spawn },      .{ "next", .pool_next },        .{ "drain", .pool_drain },          .{ "running", .pool_running },
    .{ "cancel", .cancel_command }, .{ "encode", .encode_command }, .{ "decode", .decode_command },     .{ "pipe", .pipe_command },
    .{ "raise", .raise },           .{ "parent", .parent },         .{ "normalize", .normalize },       .{ "resolve", .resolve },
    .{ "stat", .stat },             .{ "open", .open },             .{ "snapshot", .snapshot },         .{ "all", .all },
    .{ "lines", .lines },           .{ "jsonLines", .json_lines },  .{ "view", .view },                 .{ "csv", .csv },
    .{ "cmp", .cmp_op },            .{ "pour", .pour },
});

pub fn isBuiltinName(name: []const u8) bool {
    return builtin_names.has(name);
}

fn supports(ctx: *Context, receiver: Value, op: Builtin) bool {
    const collection = is(receiver, .collection);
    const string = text(receiver) != null;
    const lobby = equal(receiver, ctx.lobby);
    return switch (op) {
        .print, .say, .string, .kind, .isa, .vtable, .inspect => true,
        .number, .integer, .decimal => string or number(receiver) != null or receiver == .boolean or receiver == .nil or lobby,
        .length, .at, .empty, .first, .last => collection or string or is(receiver, .bytes),
        .slice, .reverse => collection or string,
        .push, .put, .pop, .remove, .delete, .each, .map, .filter, .sort, .count, .keys, .values => collection,
        .join => collection or is(receiver, .path),
        .clone => collection or string,
        .integer_p, .decimal_p, .number_p => true,
        .def, .meta => is(receiver, .class),
        .raise => lobby,
        .times, .to, .step, .chr, .sqrt, .abs => number(receiver) != null,
        .ord, .pour => string,
        .list, .items => lobby,
        .table => lobby or is(receiver, .tui),
        .view => is(receiver, .tui),
        .entries => is(receiver, .directory),
        .run_command, .start_command, .pipe_command, .stream_commands => is(receiver, .cli),
        .wait_command, .cancel_command => is(receiver, .process),
        .pool_spawn => is(receiver, .pool) or
            (receiver == .object and receiver.object.payload == .instance and equal(receiver.object.payload.instance.type, ctx.kinds[@backingInt(Kind.ProcessPool)])),
        .pool_next, .pool_drain, .pool_running => is(receiver, .pool),
        .command_argv => is(receiver, .command),
        .encode_command, .decode_command => is(receiver, .command_adapter),
        .read => lobby or is(receiver, .file) or is(receiver, .command_stream),
        .write => is(receiver, .file) or is(receiver, .command_stream),
        .arity, .minargs => is(receiver, .closure),
        .name => is(receiver, .class) or is(receiver, .lick) or is(receiver, .path),
        .parent, .normalize, .resolve => is(receiver, .path),
        .stat, .open => is(receiver, .directory),
        .snapshot => is(receiver, .process),
        .all => equal(receiver, ctx.kinds[@backingInt(Kind.Process)]),
        .lines, .json_lines, .csv => is(receiver, .file) or is(receiver, .command_stream),
        .cmp_op => true,
        .data, .attributes, .inner, .licks => is(receiver, .lick),
        .show, .on, .width, .height => is(receiver, .tui),
        .close => is(receiver, .tui) or is(receiver, .file) or is(receiver, .cursor) or is(receiver, .process) or is(receiver, .command_stream),
        .dynamic_eval => string or lobby,
        .dynamic_load, .continuation => lobby,
        .extend => is(receiver, .cli) or relalg.canExtend(ctx, receiver),
    };
}

/// Whether `name` is a builtin that `receiver` itself supports.
pub fn supportsName(ctx: *Context, receiver: Value, name: []const u8) bool {
    return if (builtin_names.get(name)) |op| supports(ctx, receiver, op) else false;
}

/// The outcome of one winning step of message resolution
/// (plans/message-resolution.md §1).
const Resolution = union(enum) {
    /// Step 1: a relational algebra operation on an extended receiver.
    relalg: relalg.Operation,
    /// Step 2: a member of the receiver's class chain.
    method: Value,
    /// Steps 3a, 3b and 5: a value from a globals map (the lobby's active map,
    /// a cup's exports view, or the non-cup globals fallback).
    scope: Value,
    /// Step 4: a builtin plus the receiver it applies to (`recv` or the lobby).
    builtin: struct { op: Builtin, receiver: Value },
    /// Step 6: a CLI receiver treats the message as a shell command.
    cli,
    /// The receiver's `doesNotUnderstand`, which takes what it does not answer.
    unknown: Value,
    /// Step 7: nothing resolves, so a send fails, except to `nil`.
    none,
};

/// Step 3b: a cup's exports view. An exported uppercase name reads the cup map;
/// a listed lowercase name reads its live top-level slot through the root env.
/// With no export list every cup global is exported and no local is. From the
/// cup's own executing closures (the innermost active home, binding.md §7) the
/// filter is bypassed: the full cup map and the local table are visible.
fn cupValue(ctx: *Context, cup: *Object, name: []const u8) ?Value {
    const view = &cup.payload.cup;
    const internal = ctx.home == cup;
    const exported = if (view.exports) |names| (for (names) |item| {
        if (eql(u8, item, name)) break true;
    } else false) else false;
    if (view.map.get(name)) |value| if (internal or view.exports == null or exported) return value;
    if (!internal and !exported) return null;
    const root = view.root orelse return null;
    for (view.locals) |local| if (eql(u8, local.name, name)) return if (local.slot < root.values.len) root.values[local.slot] else null;
    return null;
}

/// The one resolution core (plans/message-resolution.md §4): both `send` and
/// `hasMessage` consume this and nothing else. `bare` is `args == null`, which
/// only the CLI receiver arms of the preserved decision tree depend on.
fn resolve(ctx: *Context, recv: Value, name: []const u8, bare: bool, implicit: bool) Resolution {
    const cup: ?*Object = if (is(recv, .cup)) recv.object else null;
    // 1. Relational algebra; on an instance, class methods come before it.
    if (!is(recv, .instance)) if (relalg.method(recv, name)) |operation| return .{ .relalg = operation };
    // 2. Method lookup.
    if (lookupMethod(ctx, recv, name)) |value| return .{ .method = value };
    if (relalg.method(recv, name)) |operation| return .{ .relalg = operation };
    // 3a. The lobby reads the active globals map.
    if (equal(recv, ctx.lobby)) if (ctx.globals.get(name)) |value| return .{ .scope = value };
    // 3b. A cup reads its exports view.
    if (cup) |object| if (cupValue(ctx, object, name)) |value| return .{ .scope = value };
    // 4. Builtin names, first those the receiver itself supports.
    const found = builtin_names.get(name);
    if (found) |op| if (supports(ctx, recv, op)) return .{ .builtin = .{ .op = op, .receiver = recv } };
    // The receiver's own hook comes before the lobby's builtins and globals.
    // A CLI takes unknown messages as commands; a cup and `nil` have no hook.
    // For a name written without a receiver, `self` stands in, and the hook
    // waits until nothing else answers: a method can still use a global.
    const hook = if (cup != null or recv == .nil or is(recv, .cli)) null else lookupMethod(ctx, recv, "doesNotUnderstand");
    if (!implicit) if (hook) |method| return .{ .unknown = method };
    if (found) |op| {
        // `extend` validates its receiver itself.
        if (op == .extend) return .{ .builtin = .{ .op = op, .receiver = recv } };
        // A send on a CLI receiver resolves through the shell command namespace
        // ahead of incidental lobby-only builtins and globals. Controls supported by
        // the receiver above keep their ordinary Grappa dispatch.
        if (is(recv, .cli) and !ctx.globals.contains(name)) return .cli;
        if (supports(ctx, ctx.lobby, op)) return .{ .builtin = .{ .op = op, .receiver = ctx.lobby } };
    }
    // Step 5 is closed to cups: a cup miss never observes lobby globals.
    if (cup != null) return .none;
    // 6. A bare word on a CLI receiver is a command candidate before step 5.
    if (is(recv, .cli) and bare) return .cli;
    // 5. Globals fallback for every other receiver.
    if (ctx.globals.get(name)) |value| return .{ .scope = value };
    if (is(recv, .cli)) return .cli;
    if (hook) |method| return .{ .unknown = method };
    // 7. Miss.
    return .none;
}

/// `recv ?name`: whether `send` would resolve steps 1-5 on a bare read. The
/// step 6 CLI-command interpretation, the `doesNotUnderstand` hook and the
/// step 7 miss are the only false answers (message-resolution.md §2).
pub fn hasMessage(ctx: *Context, recv: Value, name: []const u8) bool {
    return switch (resolve(ctx, recv, name, true, false)) {
        .relalg, .method, .scope, .builtin => true,
        .cli, .unknown, .none => false,
    };
}

// A bare send on a CLI receiver resolves through the shell command namespace
// ahead of incidental lobby-only builtins and globals. Controls the receiver
// supports keep their ordinary Grappa dispatch, as do `extend` and receiver
// methods/globals, so `c eval("echo hi")` and `shell read("-r", "x")` reach Bash.
// This is syntax-level command dispatch, not message resolution
// (message-resolution.md §3): it deliberately does not consult `hasMessage`,
// whose answers changed with that spec, so that lobby-only builtins (`read`,
// `eval`, `load`, ...) still dispatch as commands. It blocks the fallback on
// exactly steps 1-4 for the receiver plus the presence of a global.
pub fn usesCommandFallback(ctx: *Context, recv: Value, selector: []const u8) bool {
    if (!is(recv, .cli)) return false;
    if (relalg.method(recv, selector) != null) return false;
    if (lookupMethod(ctx, recv, selector) != null) return false;
    if (ctx.globals.contains(selector)) return false;
    if (builtin_names.get(selector)) |op| {
        if (op == .extend or supports(ctx, recv, op)) return false;
    }
    return true;
}

pub fn sendCommandWords(ctx: *Context, recv: Value, program: []const u8, words: []const []const u8, forced: bool) Failure!Value {
    return cli.runWords(ctx, recv, program, words, forced);
}

// A literal command word after a bare name can be probed without sending a message
// to that name: an ordinary Grappa send could invoke a builtin with no arguments.
pub fn globalCli(ctx: *Context, name: []const u8) ?Value {
    const value = ctx.globals.get(name) orelse return null;
    return if (is(value, .cli)) value else null;
}

pub fn cliValue(value: Value) ?Value {
    return if (is(value, .cli)) value else null;
}

/// Send `name` to `recv`, with `args` null for a bare read. Resolution lives
/// entirely in `resolve`; this only performs what the winning step asks for.
pub fn send(ctx: *Context, recv: Value, name: []const u8, args: ?[]const Argument) Failure!Value {
    return deliver(ctx, recv, name, args, false);
}

/// The same for a name written without a receiver, where `self` stands in.
pub fn sendImplicit(ctx: *Context, self: Value, name: []const u8, args: ?[]const Argument) Failure!Value {
    return deliver(ctx, self, name, args, true);
}

fn deliver(ctx: *Context, recv: Value, name: []const u8, args: ?[]const Argument, implicit: bool) Failure!Value {
    const actual = args orelse &.{};
    switch (resolve(ctx, recv, name, args == null, implicit)) {
        .relalg => |operation| return relalg.apply(ctx, recv, operation, actual),
        .method => |value| {
            if (is(value, .closure) and actual.len != 0 and arity(value) == 0) {
                const result = try call(ctx, value, recv, &.{});
                return call(ctx, result, recv, actual);
            }
            if (is(value, .closure) or actual.len != 0) return call(ctx, value, recv, actual);
            return value;
        },
        .scope => |value| return if (args != null) call(ctx, value, recv, actual) else value,
        .builtin => |found| return builtin(ctx, found.op, found.receiver, actual),
        .cli => return cli.missing(ctx, recv, name, actual),
        .unknown => |hook| return unknown(ctx, recv, hook, name, actual),
        .none => return if (recv == .nil) .nil else notUnderstood(ctx, recv, name),
    }
}

/// `WHO does not understand NAME`, an ordinary failure.
fn notUnderstood(ctx: *Context, recv: Value, name: []const u8) Failure {
    const who = if (equal(recv, ctx.lobby))
        "Lobby"
    else if (is(recv, .cup))
        mixins.cupName(ctx, recv.object)
    else if (is(recv, .class))
        (if (recv.object.payload.class.name.len == 0) "Object" else recv.object.payload.class.name)
    else
        typeName(ctx, recv);
    return ctx.failFmt("{s} does not understand {s}", .{ who, name });
}

/// `doesNotUnderstand(name, arguments)`: the arguments are a tuple, or a table
/// when they are all named.
fn unknown(ctx: *Context, recv: Value, hook: Value, name: []const u8, args: []const Argument) Failure!Value {
    var named: usize = 0;
    for (args, 0..) |item, i| {
        const key = item.name orelse continue;
        named += 1;
        for (args[0..i]) |earlier| {
            if (earlier.name) |other| if (eql(u8, other, key)) return ctx.fail("duplicate argument");
        }
    }
    if (named != 0 and named != args.len) return ctx.fail("doesNotUnderstand takes positional or named arguments, not both");

    var held = [_]Value{ recv, hook, .nil, .nil };
    var roots: Roots = .{ .values = &held, .arguments = args };
    roots.push(ctx);
    defer roots.pop(ctx);
    held[2] = try copyText(ctx, name);
    held[3] = try list(ctx);
    for (args) |item| {
        if (item.name) |key| {
            try put(ctx, held[3], try copyText(ctx, key), item.value, true);
        } else try push(ctx, held[3], item.value);
    }
    return call(ctx, hook, recv, &.{ .{ .value = held[2] }, .{ .value = held[3] } });
}

fn arg(args: []const Argument, index: usize, name: []const u8, default: Value) Value {
    for (args) |item| {
        if (item.name) |key| if (eql(u8, key, name)) return item.value;
    }
    return if (index < args.len and args[index].name == null) args[index].value else default;
}

fn intArg(value: Value, default: i64) i64 {
    return if (value == .integer) value.integer else default;
}

/// The shared File mode grammar (shell-objects.md §7.1): `r`, `w`, or `a`,
/// each with an optional trailing `+`. An unrecognized spelling yields null,
/// which the caller turns into the preserved silent-nil wart.
pub fn fileFlags(mode: []const u8, nonblocking: bool) ?std.c.O {
    if (mode.len == 0 or mode.len > 2 or (mode.len == 2 and mode[1] != '+')) return null;
    var flags: std.c.O = .{ .CLOEXEC = true, .NOCTTY = true, .NONBLOCK = nonblocking };
    flags.ACCMODE = if (mode.len == 2) .RDWR else if (mode[0] == 'r') .RDONLY else .WRONLY;
    switch (mode[0]) {
        'r' => {},
        'w' => {
            flags.CREAT = true;
            flags.TRUNC = true;
        },
        'a' => {
            flags.CREAT = true;
            flags.APPEND = true;
        },
        else => return null,
    }
    return flags;
}

/// A blocking read retries after a signal, so an interruptible evaluation
/// waits here for input, where a checkpoint can end it.
fn awaitInput(ctx: *Context, fd: std.posix.fd_t) Failure!void {
    if (ctx.interrupt == null) return;
    var watched = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    while ((std.posix.poll(&watched, 25) catch return) == 0) try ctx.checkpoint();
    try ctx.checkpoint();
}

fn openFile(ctx: *Context, args: []const Argument) Failure!Value {
    const name = arg(args, 0, "path", .nil);
    const path = pathText(name) orelse return ctx.fail("file path must be a string");
    if (std.mem.indexOfScalar(u8, path, 0) != null) return ctx.fail("invalid file path");
    const mode = text(arg(args, 1, "mode", .nil)) orelse return ctx.fail("file mode must be a string");
    const flags = fileFlags(mode, ctx.ui != null) orelse return .nil;
    const terminated = try ctx.a.dupeSentinel(u8, path, 0);
    defer ctx.a.free(terminated);
    const fd = std.c.open(terminated.ptr, flags, @as(c_uint, 0o755));
    if (fd < 0) return ctx.fail("could not open file");
    errdefer _ = close(fd);
    return .{ .object = try ctx.object(.{ .file = .{ .path = try coercePathValue(ctx, name), .fd = fd } }) };
}

fn readFile(ctx: *Context, file: File, count: i64) Failure!Value {
    if (file.fd < 0) return ctx.fail("file is closed");
    if (count < 0) return ctx.fail("negative file read size");
    if (count == 0) return .nil;
    const buffer = try ctx.a.alloc(u8, @intCast(count));
    defer ctx.a.free(buffer);
    try awaitInput(ctx, file.fd);
    const amount = std.posix.read(file.fd, buffer) catch return ctx.fail("could not read file");
    if (amount == 0) return .nil;
    return copyBytes(ctx, buffer[0..amount]);
}

fn writeFile(ctx: *Context, file: File, value: Value) Failure!Value {
    if (file.fd < 0) return ctx.fail("file is closed");
    if (value == .nil) return .nil;
    // Classic File write applies PN_NUM to the already tagged integer.
    const integer: i64 = if (value == .integer) (value.integer << 2) | 3 else 0;
    const decimal: f64 = if (value == .decimal) value.decimal else 0;
    const byte: u8 = @intFromBool(value == .boolean and value.boolean);
    const contents: []const u8 = text(value) orelse if (is(value, .bytes)) value.object.payload.bytes else switch (value) {
        .integer => std.mem.asBytes(&integer),
        .decimal => std.mem.asBytes(&decimal),
        .boolean => &.{byte},
        else => return ctx.fail("expected a file write value"),
    };
    terminal.writeAll(file.fd, contents) catch |err| {
        ctx.message = "could not write file";
        return err;
    };
    return intValue(contents.len);
}

fn length(value: Value) usize {
    if (text(value)) |bytes| return utfCount(bytes);
    if (is(value, .bytes)) return value.object.payload.bytes.len;
    if (is(value, .collection)) {
        const collection = &value.object.payload.collection;
        return if (collection.table) collection.entries.items.len else collection.items.items.len;
    }
    return 0;
}

fn intValue(v: anytype) Value {
    const value: i64 = @intCast(v);
    return .{ .integer = value };
}

/// The `cmp` spaceship: -1, 0, or 1. Signed, unlike `intValue`'s callers,
/// which are all counts.
fn spaceship(ordering: std.math.Order) Value {
    return .{ .integer = switch (ordering) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    } };
}

fn convert(ctx: *Context, value: Value, op: Builtin) Failure!Value {
    switch (value) {
        .nil => return if (op == .decimal) .{ .decimal = 0 } else .{ .integer = 0 },
        .decimal => |d| if (op == .integer) {
            if (!std.math.isFinite(d) or d >= @as(f64, @floatFromInt(@as(i128, 1) << 63)) or d < @as(f64, @floatFromInt(std.math.minInt(i64)))) return ctx.fail("integer is out of range");
            return .{ .integer = @intFromFloat(d) };
        } else return value,
        .integer => |i| return if (op == .decimal) .{ .decimal = @floatFromInt(i) } else value,
        .boolean => |b| return if (op == .decimal) .{ .decimal = if (b) 1 else 0 } else .{ .integer = if (b) 1 else 0 },
        else => {
            const bytes = text(value) orelse return .nil;
            const trimmed = std.mem.trim(u8, bytes, " \t\n\r");
            if (trimmed.len == 0) return if (op == .decimal) .{ .decimal = 0 } else .{ .integer = 0 };
            const digits = if (trimmed[0] == '-' or trimmed[0] == '+') trimmed[1..] else trimmed;
            if (op == .integer or (op == .number and digits.len < 10)) {
                if (std.fmt.parseInt(i64, trimmed, 10)) |i| return .{ .integer = i } else |_| {}
            }
            if (op != .integer) if (std.fmt.parseFloat(f64, trimmed)) |d| {
                return .{ .decimal = d };
            } else |_| {};
            return .nil;
        },
    }
}

fn sliceIndex(index: i64, len: usize) usize {
    const n: i64 = @intCast(len);
    return @intCast(std.math.clamp(if (index < 0) index + n else index, 0, n));
}

fn slice(ctx: *Context, value: Value, args: []const Argument) Failure!Value {
    const len = length(value);
    const start_value = arg(args, 0, "start", .{ .integer = 0 });
    const end_value = arg(args, 1, "end", .nil);
    const start = intArg(start_value, 0);
    const end = intArg(end_value, @intCast(len));
    const first = sliceIndex(start, len);
    if (text(value)) |bytes| {
        if (start_value == .nil) return value;
        const last = @max(first, sliceIndex(end, len));
        return ownText(ctx, try ctx.a.dupe(u8, bytes[utfOffset(bytes, first)..utfOffset(bytes, last)]));
    }
    const result = try list(ctx);
    const contents = &value.object.payload.collection;
    if (contents.table) {
        result.object.payload.collection.table = true;
        const keys = arg(args, 0, "keys", .nil);
        for (contents.entries.items) |entry_| {
            if (is(keys, .collection)) {
                const selected = for (keys.object.payload.collection.items.items) |key| {
                    if (equal(key, entry_.key)) break true;
                } else false;
                if (!selected) continue;
            }
            try put(ctx, result, entry_.key, entry_.value, true);
        }
    } else {
        const last = sliceIndex(end, len);
        const lower = if (end_value == .nil) first else @min(first, last);
        const upper = if (end_value == .nil) len else @min(len, @max(first, last) + 1);
        for (contents.items.items[lower..upper]) |item| try push(ctx, result, item);
    }
    return result;
}

/// The pieces of a `pour` template, read left to right once: ordinary text,
/// and the names of its slots (`:name`, `:(name)`; `::` is one `:`).
const Slots = struct {
    template: []const u8,
    index: usize = 0,

    const Piece = union(enum) { text: []const u8, slot: []const u8 };

    fn next(slots: *Slots) ?Piece {
        const template = slots.template;
        const start = slots.index;
        if (start >= template.len) return null;
        if (template[start] != ':') {
            slots.index = std.mem.indexOfScalarPos(u8, template, start, ':') orelse template.len;
            return .{ .text = template[start..slots.index] };
        }
        var end = start + 1;
        if (end < template.len) switch (template[end]) {
            ':' => {
                slots.index = end + 1;
                return .{ .text = template[end .. end + 1] };
            },
            'a'...'z', 'A'...'Z', '_' => {
                while (end < template.len and (std.ascii.isAlphanumeric(template[end]) or template[end] == '_')) end += 1;
                slots.index = end;
                return .{ .slot = template[start + 1 .. end] };
            },
            '(' => {
                end += 1;
                const first = end;
                while (end < template.len) : (end += 1) switch (template[end]) {
                    'a'...'z', 'A'...'Z', '_', 0x80...0xff => {},
                    '0'...'9' => if (end == first) break,
                    else => break,
                };
                if (end > first and end < template.len and template[end] == ')') {
                    slots.index = end + 1;
                    return .{ .slot = template[first..end] };
                }
            },
            else => {},
        };
        slots.index = start + 1;
        return .{ .text = template[start .. start + 1] };
    }
};

/// The value `pour` has for `name`, in `source` (a table or an instance) or,
/// without one, among the named arguments. A present `nil` is a value.
fn pourValue(source: ?Value, args: []const Argument, name: []const u8) ?Value {
    const from = source orelse {
        for (args) |item| if (eql(u8, item.name.?, name)) return item.value;
        return null;
    };
    if (is(from, .collection)) {
        for (from.object.payload.collection.entries.items) |entry_| {
            if (text(entry_.key)) |key| if (eql(u8, key, name)) return entry_.value;
        }
        return null;
    }
    return from.object.payload.instance.fields.get(name);
}

/// `"Say :this" pour(this="hello")`: the text with each slot replaced by its
/// value as `value string` renders it. Poured text is not scanned again.
fn pour(ctx: *Context, recv: Value, args: []const Argument) Failure!Value {
    const template = text(recv).?;
    var source: ?Value = null;
    if (args.len == 1 and args[0].name == null) {
        const given = args[0].value;
        if ((is(given, .collection) and given.object.payload.collection.table) or
            (given == .object and given.object.payload == .instance)) source = given;
    }
    if (source == null) for (args) |item| {
        if (item.name == null) return ctx.fail("pour expects named values, or one table or object");
    };

    const missing = "pour: no value for :{s}";
    if (source == null) for (args, 0..) |item, i| {
        for (args[0..i]) |earlier| if (eql(u8, earlier.name.?, item.name.?)) return ctx.fail("duplicate argument");
    };
    var check: Slots = .{ .template = template };
    while (check.next()) |piece| switch (piece) {
        .text => {},
        .slot => |name| if (pourValue(source, args, name) == null) return ctx.failFmt(missing, .{name}),
    };
    if (source == null) for (args) |item| {
        var slots: Slots = .{ .template = template };
        while (slots.next()) |piece| {
            if (piece == .slot and eql(u8, piece.slot, item.name.?)) break;
        } else return ctx.failFmt("pour: no slot for {s}", .{item.name.?});
    };

    var writer: std.Io.Writer.Allocating = .init(ctx.a);
    defer writer.deinit();
    var roots: Roots = .{ .values = &.{recv}, .arguments = args };
    roots.push(ctx);
    defer roots.pop(ctx);
    var slots: Slots = .{ .template = template };
    while (slots.next()) |piece| switch (piece) {
        .text => |bytes| writer.writer.writeAll(bytes) catch return error.OutOfMemory,
        .slot => |name| {
            // An earlier `string` method may have changed the table.
            const value = pourValue(source, args, name) orelse return ctx.failFmt(missing, .{name});
            const answer = try send(ctx, value, "string", &.{});
            if (text(answer)) |bytes|
                writer.writer.writeAll(bytes) catch return error.OutOfMemory
            else
                format(&writer.writer, answer, ctx, 0, false) catch return error.OutOfMemory;
        },
    };
    return ownText(ctx, try writer.toOwnedSlice());
}

fn walkCollection(ctx: *Context, value: Value, block: Value, op: Builtin) Failure!Value {
    if (!is(block, .closure) and !is(block, .bound)) return ctx.fail("expected a block");
    const result = if (op == .each) value else try list(ctx);
    var roots: Roots = .{ .values = &.{ value, block, result } };
    roots.push(ctx);
    defer roots.pop(ctx);
    const contents = &value.object.payload.collection;
    if (contents.table) {
        if (op == .filter) result.object.payload.collection.table = true;
        const entries = try ctx.a.dupe(Entry, contents.entries.items);
        defer ctx.a.free(entries);
        const keep = try ctx.a.alloc(Value, entries.len * 2);
        defer ctx.a.free(keep);
        for (entries, 0..) |entry_, i| {
            keep[2 * i] = entry_.key;
            keep[2 * i + 1] = entry_.value;
        }
        var snapshot: Roots = .{ .values = keep };
        snapshot.push(ctx);
        defer snapshot.pop(ctx);
        for (entries) |entry_| {
            try ctx.checkpoint();
            var argv = [_]Argument{ .{ .value = entry_.key }, .{ .value = entry_.value } };
            const count: usize = @min(2, arity(block));
            const returned = try call(ctx, block, ctx.lobby, argv[0..count]);
            if (op == .map) try push(ctx, result, returned);
            if (op == .filter and truth(returned)) try put(ctx, result, entry_.key, entry_.value, true);
        }
    } else {
        const items = try ctx.a.dupe(Value, contents.items.items);
        defer ctx.a.free(items);
        var snapshot: Roots = .{ .values = items };
        snapshot.push(ctx);
        defer snapshot.pop(ctx);
        for (items, 0..) |item, i| {
            try ctx.checkpoint();
            var argv = [_]Argument{ .{ .value = item }, .{ .value = intValue(i) } };
            const returned = try call(ctx, block, ctx.lobby, argv[0..@min(arity(block), 2)]);
            if (op == .map) try push(ctx, result, returned);
            if (op == .filter and truth(returned)) try push(ctx, result, item);
        }
    }
    return result;
}

pub fn arity(block: Value) usize {
    if (is(block, .closure)) return block.object.payload.closure.params.len;
    if (is(block, .bound)) return arity(block.object.payload.bound.callable);
    return 0;
}

fn order(_: void, a: Value, b: Value) bool {
    if (number(a)) |x| if (number(b)) |y| return x < y;
    if (text(a)) |x| if (text(b)) |y| return std.mem.order(u8, x, y) == .lt;
    return @backingInt(kindOf(a)) < @backingInt(kindOf(b));
}

/// Its address tells the empty string that `say` and `print` answer from one
/// a script wrote, so that a session does not show it.
pub var said = [_]u8{0};

pub fn builtinNames() []const []const u8 {
    return builtin_names.keys();
}

pub fn formatOwned(ctx: *Context, value: Value) Failure![]u8 {
    var writer: std.Io.Writer.Allocating = .init(ctx.a);
    defer writer.deinit();
    format(&writer.writer, value, ctx, 0, false) catch return error.OutOfMemory;
    return try writer.toOwnedSlice();
}

fn formatPrint(w: *std.Io.Writer, ctx: *Context, value: Value, depth: usize) std.Io.Writer.Error!void {
    if (depth < 32 and is(value, .collection) and !value.object.payload.collection.table) {
        for (value.object.payload.collection.items.items) |item| try formatPrint(w, ctx, item, depth + 1);
    } else {
        try format(w, value, ctx, depth, false);
    }
}

fn format(w: *std.Io.Writer, value: Value, ctx: *Context, depth: usize, truth_name: bool) std.Io.Writer.Error!void {
    if (depth >= 32) return w.writeAll("...");
    switch (value) {
        .nil => try w.writeAll("nil"),
        .boolean => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |i| try w.print("{d}", .{i}),
        .decimal => |d| {
            // Grappa uses a fixed decimal rendering with one digit retained after the point.
            var buffer: [1024]u8 = undefined;
            const rendered = std.fmt.bufPrint(&buffer, "{d:.16}", .{d}) catch return w.print("{e}", .{d});
            if (std.mem.indexOfScalar(u8, rendered, '.')) |point| {
                var end = rendered.len;
                while (end > point + 2 and rendered[end - 1] == '0') end -= 1;
                try w.writeAll(rendered[0..end]);
            } else {
                try w.writeAll(rendered);
                if (std.math.isFinite(d)) try w.writeAll(".0");
            }
        },
        .string => |bytes| try w.writeAll(bytes),
        .object => |object| switch (object.payload) {
            .text, .bytes => |bytes| try w.writeAll(bytes),
            .file => |file| if (file.fd < 0)
                try w.writeAll("<closed file>")
            else
                try w.print("<file {s} fd: {d}>", .{ text(file.path).?, file.fd }),
            .directory => |path| try w.print("<directory {s}>", .{text(path).?}),
            .path => |path| try w.writeAll(text(path).?),
            .process => |state| try w.print("<process {d}>", .{state.pid}),
            .cursor => |cursor| try w.writeAll(if (cursor.closed) "<closed cursor>" else "<cursor>"),
            .collection => |contents| {
                const bracketed = !contents.table and contents.items.items.len != 0 and for (contents.items.items) |item| {
                    if (!is(item, .lick)) break false;
                } else true;
                try w.writeByte(if (bracketed) '[' else '(');
                if (!contents.table) {
                    for (contents.items.items, 0..) |item, index| {
                        if (index != 0) try w.writeAll(", ");
                        try format(w, item, ctx, depth + 1, false);
                    }
                } else for (contents.entries.items, 0..) |item, index| {
                    if (index != 0) try w.writeAll(", ");
                    try format(w, item.key, ctx, depth + 1, false);
                    try w.writeByte('=');
                    try format(w, item.value, ctx, depth + 1, false);
                }
                try w.writeByte(if (bracketed) ']' else ')');
            },
            .closure => |cl| {
                try w.writeAll("function(");
                var optional = false;
                for (cl.params, 0..) |param, index| {
                    if (index != 0) {
                        try w.writeByte(if (!optional and param.optional and param.type_name.len != 0) '|' else ',');
                    }
                    optional = param.optional;
                    try w.writeAll(param.name);
                    if (param.type_name.len != 0) {
                        try w.writeByte('=');
                        try w.writeAll(param.type_name);
                    } else if (param.optional and param.default != .nil) {
                        try w.writeAll(":=");
                        try format(w, param.default, ctx, depth + 1, false);
                    }
                }
                try w.writeByte(')');
            },
            .class => |type_| try w.writeAll(if (type_.name.len == 0) "Object" else type_.name),
            .instance => {
                if (object == ctx.lobby.object) try w.writeAll("Lobby") else if (truth_name) try w.writeAll(typeName(ctx, value)) else try w.print("<{s}>", .{typeName(ctx, value)});
            },
            .lick => |inner| {
                try format(w, inner.name, ctx, depth + 1, false);
                if (inner.inner != .nil) {
                    try w.writeByte(' ');
                    try format(w, inner.inner, ctx, depth + 1, false);
                }
                if (inner.attributes != .nil) {
                    try w.writeByte(' ');
                    try format(w, inner.attributes, ctx, depth + 1, false);
                }
            },
            .bound => |bound| try format(w, bound.callable, ctx, depth + 1, false),
            .tui => try w.writeAll("TUI"),
            .relational_mixin => try w.writeAll("relalg"),
            .cli_mixin => try w.writeAll("systemCLI"),
            .cli => try w.writeAll("<CLI>"),
            .pool => |pool| try w.print("<process pool {d}>", .{pool.runningConst()}),
            .command_stream => |endpoint| try w.print("<command {s}>", .{@tagName(endpoint.channel)}),
            .command => |command| try w.print("<command {s}>", .{text(command.program).?}),
            .command_adapter => |adapter| try w.print("<command adapter {s}>", .{adapter.name()}),
            .cup => try w.writeAll("<cup>"),
            .env => unreachable,
        },
    }
}

/// `ProcessPool(n)` makes a pool of at most `n` running children;
/// `pool spawn(invocation)` answers whether it was accepted, and a full pool
/// leaves the invocation to the caller.
fn poolSpawn(ctx: *Context, recv: Value, args: []const Argument) Failure!Value {
    if (equal(recv, ctx.kinds[@backingInt(Kind.ProcessPool)])) {
        const limit = intArg(arg(args, 0, "limit", .{ .integer = 1 }), 1);
        if (limit < 0) return ctx.fail("pool limit must be a count");
        const heap = try ctx.a.create(command_pool.Pool);
        heap.* = command_pool.Pool.init(@intCast(limit));
        return .{ .object = try ctx.object(.{ .pool = heap }) };
    }
    if (!is(recv, .pool)) return ctx.fail("spawn expects a process pool");
    const accepted = try recv.object.payload.pool.add(ctx, arg(args, 0, "invocation", .nil));
    return .{ .boolean = accepted };
}

fn builtin(ctx: *Context, op: Builtin, recv: Value, args: []const Argument) Failure!Value {
    const input = arg(args, 0, "value", .nil);
    switch (op) {
        .extend => return mixins.extend(ctx, recv, args),
        .run_command, .start_command => return cli.launchCommand(ctx, recv, args, op == .start_command),
        .pipe_command => return cli.pipe(ctx, recv, args),
        .stream_commands => {
            if (args.len != 0) return ctx.fail("streaming takes no arguments");
            return cli.streaming(ctx, recv);
        },
        .wait_command => {
            if (args.len != 0) return ctx.fail("command wait takes no arguments");
            const controlled = recv.object.payload.process.controlled orelse return ctx.fail("process is not controlled");
            return controlled.wait(ctx);
        },
        .pool_spawn => return poolSpawn(ctx, recv, args),
        .pool_next => {
            if (!is(recv, .pool)) return ctx.fail("next expects a process pool");
            const timeout = arg(args, 0, "timeout", .nil);
            if (timeout == .nil) return recv.object.payload.pool.next(ctx);
            if (timeout != .integer or timeout.integer < 0) return ctx.fail("pool next timeout must be a count of milliseconds");
            return recv.object.payload.pool.waitFor(ctx, @intCast(timeout.integer));
        },
        .pool_drain => {
            if (args.len != 0) return ctx.fail("pool drain takes no arguments");
            if (!is(recv, .pool)) return ctx.fail("drain expects a process pool");
            return recv.object.payload.pool.drain(ctx);
        },
        .pool_running => {
            if (args.len != 0) return ctx.fail("pool running takes no arguments");
            if (!is(recv, .pool)) return ctx.fail("running expects a process pool");
            return intValue(recv.object.payload.pool.running());
        },
        .cancel_command => {
            if (args.len != 0) return ctx.fail("command cancel takes no arguments");
            const controlled = recv.object.payload.process.controlled orelse return ctx.fail("process is not controlled");
            controlled.cancel(ctx.a);
            return .nil;
        },
        .command_argv => {
            if (args.len != 0) return ctx.fail("command argv takes no arguments");
            return recv.object.payload.command.argv(ctx);
        },
        .encode_command => {
            if (args.len > 1 or (args.len == 1 and args[0].name != null)) return ctx.fail("adapter encode accepts one table");
            return switch (recv.object.payload.command_adapter) {
                .git_status_v1 => git_status.encode(ctx, input),
            };
        },
        .decode_command => {
            if (args.len != 1 or args[0].name != null) return ctx.fail("adapter decode expects one positional input");
            return switch (recv.object.payload.command_adapter) {
                .git_status_v1 => git_status.decode(ctx, input),
            };
        },
        .items => {
            if (args.len != 1) return ctx.fail("items expects one tuple");
            return pipeline.items(ctx, arg(args, 0, "values", .nil));
        },
        .entries => {
            if (args.len != 0) return ctx.fail("entries takes no arguments");
            return pipeline.entries(ctx, recv.object.payload.directory);
        },
        .parent => {
            if (args.len != 0) return ctx.fail("parent takes no arguments");
            const parent = pathmod.dirname(ctx.a, text(recv.object.payload.path).?) catch return error.OutOfMemory;
            return pathValue(ctx, parent);
        },
        .normalize => {
            if (args.len != 0) return ctx.fail("normalize takes no arguments");
            const normalized = pathmod.normalize(ctx.a, text(recv.object.payload.path).?) catch return error.OutOfMemory;
            return pathValue(ctx, normalized);
        },
        .resolve => {
            if (args.len > 1) return ctx.fail("resolve expects a string or Path");
            var cwd_buffer: [4096]u8 = undefined;
            var base: []const u8 = span: {
                const cwd = getcwd(&cwd_buffer, cwd_buffer.len) orelse return ctx.fail("could not get the working directory");
                break :span std.mem.span(cwd);
            };
            if (args.len == 1) {
                const given = arg(args, 0, "base", .nil);
                if (given != .nil) {
                    base = pathText(given) orelse return ctx.fail("resolve expects a string or Path");
                    if (base.len == 0 or std.mem.indexOfScalar(u8, base, 0) != null) return ctx.fail("invalid path");
                }
            }
            const resolved = pathmod.resolve(ctx.a, base, text(recv.object.payload.path).?) catch return error.OutOfMemory;
            return pathValue(ctx, resolved);
        },
        .stat => {
            if (args.len != 1) return ctx.fail("stat expects one name");
            const given = arg(args, 0, "name", .nil);
            const bytes = pathText(given) orelse return ctx.fail("directory entry name must be a string");
            if (bytes.len == 0 or std.mem.indexOfScalar(u8, bytes, 0) != null) return ctx.fail("invalid directory entry name");
            return directory.statEntry(ctx, text(recv.object.payload.directory).?, bytes);
        },
        .open => {
            if (args.len != 2) return ctx.fail("open expects a name and a mode");
            const given = arg(args, 0, "name", .nil);
            const bytes = pathText(given) orelse return ctx.fail("directory entry name must be a string");
            if (bytes.len == 0 or std.mem.indexOfScalar(u8, bytes, 0) != null) return ctx.fail("invalid directory entry name");
            const mode = text(arg(args, 1, "mode", .nil)) orelse return ctx.fail("file mode must be a string");
            const flags = fileFlags(mode, ctx.ui != null) orelse return .nil;
            const directory_path = text(recv.object.payload.directory).?;
            const fd = try directory.openEntry(ctx, directory_path, bytes, flags);
            errdefer _ = close(fd);
            const joined = try std.fs.path.join(ctx.a, &.{ directory_path, bytes });
            errdefer ctx.a.free(joined);
            return .{ .object = try ctx.object(.{ .file = .{ .path = try ownText(ctx, joined), .fd = fd } }) };
        },
        .snapshot => {
            if (args.len != 0) return ctx.fail("snapshot takes no arguments");
            // A controlled process whose child has been reaped answers `no
            // such process`, as an observed one does (plans/process-unification.md §1).
            const payload = &recv.object.payload.process;
            if (payload.controlled) |controlled| if (controlled.child.status != null) return ctx.fail("no such process");
            const snapshot = process.readStat(ctx.a, payload.pid) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return ctx.fail("no such process"),
            };
            if (payload.start) |start| {
                if (start != snapshot.start) {
                    ctx.a.free(snapshot.name);
                    ctx.a.free(snapshot.state);
                    return ctx.fail("process pid was reused");
                }
            }
            payload.start = snapshot.start;
            return processTable(ctx, snapshot);
        },
        .all => {
            if (args.len != 0) return ctx.fail("all takes no arguments");
            return pipeline.processes(ctx);
        },
        .lines, .json_lines, .csv => {
            if (args.len != 0) return ctx.fail(if (op == .lines) "lines takes no arguments" else if (op == .csv) "csv takes no arguments" else "jsonLines takes no arguments");
            if (is(recv, .command_stream) and recv.object.payload.command_stream.channel == .stdin)
                return ctx.fail("command stdin is write-only");
            if (op == .csv) return pipeline.csv(ctx, recv);
            return pipeline.lines(ctx, recv, op == .json_lines);
        },
        .print, .say, .inspect, .string => {
            if (op == .print and is(recv, .file)) {
                const displayed = arg(args, 0, "obj", .nil);
                const rendered = try formatOwned(ctx, displayed);
                defer ctx.a.free(rendered);
                _ = try writeFile(ctx, recv.object.payload.file, .{ .string = rendered });
                return .{ .string = said[0..0] };
            }
            const displayed = if (equal(recv, ctx.lobby) and args.len > 0) input else recv;
            if (op == .string and text(displayed) != null) return displayed;
            var writer: std.Io.Writer.Allocating = .init(ctx.a);
            defer writer.deinit();
            if (op == .print) {
                formatPrint(&writer.writer, ctx, displayed, 0) catch return error.OutOfMemory;
            } else {
                format(&writer.writer, displayed, ctx, 0, false) catch return error.OutOfMemory;
            }
            if (op == .string) return ownText(ctx, try writer.toOwnedSlice());
            const bytes = writer.written();
            ctx.spoke = true;
            if (ctx.ui) |session| {
                session.publish(bytes);
            } else {
                try terminal.writeAll(1, bytes);
                if (op != .print) try terminal.writeAll(1, "\n");
            }
            return .{ .string = said[0..0] };
        },
        .number, .integer, .decimal => return convert(ctx, if (equal(recv, ctx.lobby)) input else recv, op),
        .kind => return if (number(recv) != null) ctx.kinds[@backingInt(Kind.Number)] else kindValue(ctx, recv),
        .cmp_op => {
            // The classic spaceship (plans/compat-remediation.md a5): -1, 0, or
            // 1 for two numbers or two strings. Two nils answer nil and two
            // booleans 0, as classic does. `<=>` keeps its difference semantics,
            // and mixed integers and decimals compare numerically rather than
            // by classic's tagged-bit accident.
            if (text(recv)) |left| {
                if (text(input)) |right| return spaceship(std.mem.order(u8, left, right));
            }
            if (number(recv)) |left| {
                if (number(input)) |right| return spaceship(std.math.order(left, right));
            }
            if (recv == .nil and input == .nil) return .nil;
            if (recv == .boolean and input == .boolean) return spaceship(.eq);
            return ctx.fail("cmp expects two numbers or two strings");
        },
        .vtable => return kindValue(ctx, recv),
        .integer_p => return .{ .boolean = recv == .integer },
        .decimal_p => return .{ .boolean = recv == .decimal },
        .number_p => return .{ .boolean = number(recv) != null },
        .def => {
            const name = text(arg(args, 0, "name", .nil)) orelse return ctx.fail("method name must be a string");
            // A method name from a computed string must remain live with the class.
            return installMethod(ctx, recv, name, arg(args, 1, "method", .nil));
        },
        .isa => {
            // A class object is an instance of the `Class` kind, whose parent
            // is `VTable`, so `Pair is(Class)` and `Pair is(VTable)` both
            // answer true, as classic's metaclass does.
            var current = if (is(recv, .class) and !isMixin(recv)) ctx.kinds[@backingInt(Kind.Class)] else kindValue(ctx, recv);
            while (is(current, .class)) {
                if (equal(current, input)) return .{ .boolean = true };
                for (current.object.payload.class.mixins.items) |mixin| if (equal(mixin, input)) return .{ .boolean = true };
                current = current.object.payload.class.parent;
            }
            return .{ .boolean = false };
        },
        .length, .count => return intValue(length(recv)),
        .empty => return .{ .boolean = length(recv) == 0 },
        .at => return at(ctx, recv, arg(args, 0, if (is(recv, .collection) and recv.object.payload.collection.table) "key" else "index", .nil)),
        .first, .last => return at(ctx, recv, .{ .integer = if (op == .first) 0 else -1 }),
        .put => {
            const key = arg(args, 0, if (recv.object.payload.collection.table) "key" else "index", .nil);
            try put(ctx, recv, key, arg(args, 1, "value", .nil), false);
            return recv;
        },
        .push => {
            try push(ctx, recv, input);
            return recv;
        },
        .pop => {
            const cc = &recv.object.payload.collection;
            return if (cc.table) .nil else cc.items.pop() orelse .nil;
        },
        .remove, .delete => {
            const target = if (op == .remove and !recv.object.payload.collection.table) try slice(ctx, recv, &.{}) else recv;
            const cc = &target.object.payload.collection;
            const key = arg(args, 0, if (cc.table) "key" else "index", .nil);
            if (cc.table) {
                for (cc.entries.items, 0..) |entry_, i| {
                    if (equal(entry_.key, key)) {
                        _ = cc.entries.orderedRemove(i);
                        break;
                    }
                }
            } else if (normalizedIndex(key, cc.items.items.len)) |i| {
                _ = cc.items.orderedRemove(i);
            } else {
                for (cc.items.items, 0..) |item, i| {
                    if (equal(item, key)) {
                        _ = cc.items.orderedRemove(i);
                        break;
                    }
                }
            }
            // a4: table delete mutates and answers nil (classic); remove and
            // tuple delete keep answering the (trimmed) receiver.
            return if (cc.table and op == .delete) .nil else target;
        },
        .slice => return slice(ctx, recv, args),
        .pour => return pour(ctx, recv, args),
        .reverse => {
            if (text(recv)) |bytes| {
                const out = try ctx.a.alloc(u8, bytes.len);
                var start: usize = 0;
                var end: usize = bytes.len;
                while (start < bytes.len) {
                    var next = start + 1;
                    while (next < bytes.len and bytes[next] & 0xc0 == 0x80) : (next += 1) {}
                    end -= next - start;
                    @memcpy(out[end .. end + next - start], bytes[start..next]);
                    start = next;
                }
                return ownText(ctx, out);
            }
            const result = try slice(ctx, recv, &.{});
            const cc = &result.object.payload.collection;
            if (cc.table) std.mem.reverse(Entry, cc.entries.items) else std.mem.reverse(Value, cc.items.items);
            return result;
        },
        .join => {
            if (is(recv, .path)) {
                if (args.len != 1) return ctx.fail("join expects one path");
                const other = arg(args, 0, "other", .nil);
                const bytes = pathText(other) orelse return ctx.fail("join expects a string or Path");
                if (bytes.len == 0 or std.mem.indexOfScalar(u8, bytes, 0) != null) return ctx.fail("invalid path");
                const joined = pathmod.join(ctx.a, text(recv.object.payload.path).?, bytes) catch return error.OutOfMemory;
                return pathValue(ctx, joined);
            }
            const sep = text(arg(args, 0, "sep", .{ .string = "" })) orelse "";
            var writer: std.Io.Writer.Allocating = .init(ctx.a);
            defer writer.deinit();
            const cc = &recv.object.payload.collection;
            for (0..length(recv)) |i| {
                if (i != 0) writer.writer.writeAll(sep) catch return error.OutOfMemory;
                format(&writer.writer, if (cc.table) cc.entries.items[i].value else cc.items.items[i], ctx, 0, false) catch return error.OutOfMemory;
            }
            return ownText(ctx, try writer.toOwnedSlice());
        },
        .clone => return slice(ctx, recv, &.{}),
        .each, .map, .filter => return walkCollection(ctx, recv, arg(args, 0, "block", .nil), op),
        .sort => {
            // Classic rejects any comparator but a boolean (its `sort(1)` even
            // crashes); the absent, nil, true, and false cases keep sorting.
            if (input != .nil and input != .boolean) return ctx.fail("sort: invalid cmp type");
            const result = try slice(ctx, recv, &.{});
            const cc = &result.object.payload.collection;
            if (!cc.table) {
                std.mem.sort(Value, cc.items.items, {}, order);
                if (input == .boolean and !input.boolean) std.mem.reverse(Value, cc.items.items);
            }
            return result;
        },
        .keys, .values => {
            const result = try list(ctx);
            const cc = &recv.object.payload.collection;
            for (0..length(recv)) |i| {
                try push(ctx, result, if (cc.table)
                    if (op == .keys) cc.entries.items[i].key else cc.entries.items[i].value
                else if (op == .keys) intValue(i) else cc.items.items[i]);
            }
            return result;
        },
        .list, .table => {
            if (op == .table and is(recv, .tui)) {
                try tableView(ctx, arg(args, 0, "model", .nil));
                return recv;
            }
            const result = try list(ctx);
            const cc = &result.object.payload.collection;
            cc.table = op == .table;
            if (op == .list) {
                const count = intArg(arg(args, 0, "size", .nil), 0);
                if (count < 0) return ctx.fail("negative list size");
                try cc.items.resize(ctx.a, @intCast(count));
                @memset(cc.items.items, .nil);
            }
            return result;
        },
        .times, .to, .step => {
            const first = if (op == .times) 0 else intArg(recv, 0);
            const limit = if (op == .times) intArg(recv, 0) else intArg(arg(args, 0, "end", .nil), 0);
            const block = arg(args, switch (op) {
                .times => 0,
                .step => 2,
                else => 1,
            }, "block", .nil);
            const advance = if (op == .step) intArg(arg(args, 1, "step", .nil), 1) else if (op == .to and limit < first) @as(i64, -1) else 1;
            if (advance == 0) return ctx.fail("zero iteration step");
            var index = first;
            var count: i64 = 0;
            while (if (op == .times) index < limit else if (advance > 0) index <= limit else index >= limit) {
                try ctx.checkpoint();
                const values = [_]Argument{.{ .value = .{ .integer = index } }};
                _ = try call(ctx, block, ctx.lobby, values[0..@min(arity(block), 1)]);
                count +|= 1;
                const next = @addWithOverflow(index, advance);
                if (next[1] != 0) break;
                index = next[0];
            }
            if (op == .step) {
                const next = @as(i128, first) + @as(i128, advance) * count;
                const distance = @abs(next - limit);
                return .{ .integer = @intCast(@min(@divTrunc(distance, @abs(@as(i128, advance))), std.math.maxInt(i64))) };
            }
            return .{ .integer = count };
        },
        .chr => {
            const i = intArg(recv, -1);
            if (i < 0 or i > 0x10ffff) return ctx.fail("invalid Unicode scalar");
            var bytes: [4]u8 = undefined;
            const count = std.unicode.utf8Encode(@intCast(i), &bytes) catch return ctx.fail("invalid Unicode scalar");
            return ownText(ctx, try ctx.a.dupe(u8, bytes[0..count]));
        },
        .ord => {
            const bytes = text(recv).?;
            const index = intArg(arg(args, 0, "index", .nil), 0);
            if (index < 0) return .nil;
            const offset = utfOffset(bytes, @intCast(index));
            if (offset >= bytes.len) return .nil;
            const count = std.unicode.utf8ByteSequenceLength(bytes[offset]) catch return .nil;
            const cp = if (count <= bytes.len - offset) std.unicode.utf8Decode(bytes[offset..][0..count]) catch return .nil else return .nil;
            return .{ .integer = cp };
        },
        .arity, .minargs => {
            const params = recv.object.payload.closure.params;
            if (op == .arity) return intValue(params.len);
            var count: usize = 0;
            for (params) |param| if (!param.optional) {
                count += 1;
            };
            return intValue(count);
        },
        .name => {
            if (is(recv, .path)) return copyText(ctx, pathmod.basename(text(recv.object.payload.path).?));
            return if (is(recv, .class)) .{ .string = recv.object.payload.class.name } else recv.object.payload.lick.name;
        },
        .meta => {
            const info = &recv.object.payload.class;
            if (info.is_meta) return .nil;
            if (info.meta == .nil) {
                info.meta = .{ .object = try ctx.object(.{ .class = .{
                    .name = "<metaclass>",
                    .parent = ctx.kinds[@backingInt(if (info.requires == null) Kind.VTable else Kind.Mixin)],
                    .is_meta = true,
                } }) };
            }
            return info.meta;
        },
        .data => return if (text(recv.object.payload.lick.inner) != null) recv.object.payload.lick.inner else .nil,
        .licks => return if (is(recv.object.payload.lick.inner, .collection)) recv.object.payload.lick.inner else .nil,
        .inner => return recv.object.payload.lick.inner,
        .attributes => return recv.object.payload.lick.attributes,
        .sqrt => return .{ .decimal = @sqrt(number(recv).?) },
        .abs => return if (recv == .integer and recv.integer != std.math.minInt(i64))
            .{ .integer = @intCast(@abs(recv.integer)) }
        else
            .{ .decimal = @abs(number(recv).?) },
        .read => {
            if (is(recv, .command_stream)) return recv.object.payload.command_stream.read(ctx, arg(args, 0, "n", .{ .integer = 8192 }));
            if (is(recv, .file)) return readFile(ctx, recv.object.payload.file, intArg(arg(args, 0, "n", .nil), 0));
            if (ctx.ui != null) return ctx.fail("terminal input belongs to TUI");
            try awaitInput(ctx, 0);
            ctx.spoke = true;
            const line = terminal.readLine(ctx.a) catch |err| {
                if (err == error.Io) ctx.message = "could not read input";
                return err;
            } orelse return .nil;
            return ownText(ctx, line);
        },
        .write => {
            const value = arg(args, 0, "str", .nil);
            if (is(recv, .command_stream)) return recv.object.payload.command_stream.write(ctx, value);
            return writeFile(ctx, recv.object.payload.file, value);
        },
        .show => {
            const ui = ctx.ui orelse return ctx.fail("TUI requires --tui");
            const bytes = try formatOwned(ctx, input);
            defer ctx.a.free(bytes);
            ui.publish(bytes);
            return recv;
        },
        .view => {
            const ui = ctx.ui orelse return ctx.fail("TUI requires --tui");
            const model = try encodeView(ctx, arg(args, 0, "model", .nil));
            defer ctx.a.free(model);
            ui.publishModel(model);
            return recv;
        },
        .on => {
            if (ctx.ui == null) return ctx.fail("TUI requires --tui");
            const handler = arg(args, if (text(input) != null) 1 else 0, "handler", .nil);
            if (!is(handler, .closure)) return ctx.fail("TUI on requires a callback");
            ctx.on_key = handler;
            return recv;
        },
        .close => {
            if (is(recv, .command_stream)) {
                recv.object.payload.command_stream.close(ctx.a);
                return .nil;
            }
            if (is(recv, .process)) {
                const controlled = recv.object.payload.process.controlled orelse return ctx.fail("process is not controlled");
                controlled.cancel(ctx.a);
                return .nil;
            }
            if (is(recv, .cursor)) {
                pipeline.close(ctx, recv);
                return .nil;
            }
            if (is(recv, .file)) {
                recv.object.payload.file.release();
                return .nil;
            }
            const ui = ctx.ui orelse return ctx.fail("TUI requires --tui");
            ui.stop();
            return recv;
        },
        .dynamic_eval => {
            const actions = ctx.source_actions orelse return ctx.fail("generated executables only support literal string eval");
            const source = text(if (equal(recv, ctx.lobby)) input else recv) orelse return ctx.fail("eval expects a source string");
            return actions.eval(actions.state, ctx, source);
        },
        .dynamic_load => {
            const actions = ctx.source_actions orelse return ctx.fail("runtime source and extension loading are unavailable");
            const name = text(input) orelse return ctx.fail("load expects a source path");
            return actions.load(actions.state, ctx, name);
        },
        .raise => {
            ctx.raise_value = input;
            ctx.raising = true;
            return ctx.fail(text(input) orelse "raised");
        },
        .continuation => return ctx.fail("continuations are unavailable"),
        .width, .height => {
            const ui = ctx.ui orelse return ctx.fail("TUI requires --tui");
            return intValue((if (op == .width) &ui.columns else &ui.rows).load(.monotonic));
        },
    }
}

const Job = struct {
    body: Code,
    arguments: []const [:0]const u8,
    environment: std.process.Environ,
    source: []const u8,
    inspect_result: bool,
    source_actions: ?SourceActions = null,
    static_cups: ?[]const StaticCup = null,
    status: u8 = 0,
    diagnostic: [1024]u8 = undefined,
    diagnostic_size: usize = 0,

    fn perform(opaque_job: *anyopaque, session: ?*terminal.Session) void {
        const job: *Job = @ptrCast(@alignCast(opaque_job));
        var ctx: Context = .{ .a = std.heap.c_allocator, .ui = session, .source_actions = job.source_actions, .static_cups = job.static_cups, .environment = job.environment };
        defer ctx.deinit();
        job.execute(&ctx) catch |err| {
            if (err == error.Cancelled) return;
            job.status = 1;
            const message = std.fmt.bufPrint(&job.diagnostic, "{s}:{d}:{d}: {s}\n", .{ ctx.source orelse job.source, ctx.line, ctx.column, if (ctx.message.len != 0) ctx.message else @errorName(err) }) catch "Grappa runtime error\n";
            if (message.ptr != job.diagnostic[0..].ptr) @memcpy(job.diagnostic[0..message.len], message);
            job.diagnostic_size = message.len;
        };
    }

    fn execute(job: *Job, ctx: *Context) Failure!void {
        try ctx.init();
        const argv = try list(ctx);
        for (job.arguments) |item| try push(ctx, argv, .{ .string = item });
        try ctx.putStart(.ARGV, argv);
        const env = try list(ctx);
        env.object.payload.collection.table = true;
        for (job.environment.block.view().slice) |variable| {
            const bytes = std.mem.span(variable);
            const separator = std.mem.indexOfScalar(u8, bytes, '=') orelse continue;
            if (eql(u8, bytes, "GRAPPA_GC_STRESS=1")) {
                ctx.stress = true;
                ctx.threshold = 0;
            }
            try put(ctx, env, .{ .string = bytes[0..separator] }, .{ .string = bytes[separator + 1 ..] }, true);
        }
        try ctx.putStart(.Env, env);
        try ctx.snapshot();
        const result = try job.body.run(ctx, null, ctx.lobby, &.{});
        var kept = [_]Value{result};
        var roots: Roots = .{ .values = &kept };
        roots.push(ctx);
        defer roots.pop(ctx);
        if (ctx.ui == null) if (ctx.at_end) |finish| {
            try ctx.fromStatus(finish(ctx, job.source.ptr, job.source.len));
            job.status = ctx.exit_status;
        };
        if (job.inspect_result) {
            const bytes = try formatOwned(ctx, result);
            defer ctx.a.free(bytes);
            if (ctx.ui) |session| session.publish(bytes) else {
                try terminal.writeAll(1, bytes);
                try terminal.writeAll(1, "\n");
            }
        }
        if (ctx.ui) |session| {
            if (ctx.on_key != .nil or session.hasFrame()) {
                while (!session.cancelled()) {
                    const event = session.wait() orelse continue;
                    if (ctx.on_key != .nil) {
                        const value: Value = switch (event) {
                            .key => |key| try ownText(ctx, try ctx.a.dupe(u8, key.slice())),
                            .select => |index| try eventTable(ctx, "select", index),
                            .activate => |index| try eventTable(ctx, "activate", index),
                        };
                        const argv_ = [_]Argument{.{ .value = value }};
                        _ = try call(ctx, ctx.on_key, ctx.lobby, argv_[0..@min(arity(ctx.on_key), 1)]);
                    }
                }
            }
        }
    }
};

pub fn entry(init: std.process.Init.Minimal, body: Body, source: []const u8) u8 {
    return entryCode(init, .{ .native = body }, source, null);
}

pub fn entryStatic(init: std.process.Init.Minimal, body: Body, source: []const u8, statics: []const StaticCup) u8 {
    return entryCode(init, .{ .native = body }, source, statics);
}

/// What a compiled program does with its command line.
pub fn entryCode(init: std.process.Init.Minimal, body: Code, source: []const u8, statics: ?[]const StaticCup) u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const args = init.args.toSlice(arena.allocator()) catch return 1;
    var tui = false;
    var inspect_result = false;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        if (eql(u8, args[index], "--tui")) tui = true else if (eql(u8, args[index], "-I") or eql(u8, args[index], "--inspect")) inspect_result = true else if (eql(u8, args[index], "--")) {
            index += 1;
            break;
        } else break;
    }
    return runStatic(body, source, args[index..], init.environ, inspect_result, tui, null, statics);
}

pub fn run(body: Code, source: []const u8, args: []const [:0]const u8, environment: std.process.Environ, inspect: bool, tui: bool, actions: ?SourceActions) u8 {
    return runStatic(body, source, args, environment, inspect, tui, actions, null);
}

/// `run` with the program's static cups.
pub fn runStatic(body: Code, source: []const u8, args: []const [:0]const u8, environment: std.process.Environ, inspect: bool, tui: bool, actions: ?SourceActions, statics: ?[]const StaticCup) u8 {
    var job: Job = .{ .body = body, .source = source, .inspect_result = inspect, .arguments = args, .environment = environment, .source_actions = actions, .static_cups = statics };
    if (tui) {
        terminal.run(&job, Job.perform) catch |err| {
            if (err == error.Interrupted) return 130;
            std.debug.print("Grappa TUI: {s}\n", .{@errorName(err)});
            return 1;
        };
    } else Job.perform(&job, null);
    terminal.writeAll(2, job.diagnostic[0..job.diagnostic_size]) catch {};
    return job.status;
}

// ---- Tests (message-resolution.md §5, binding.md §7-8) ----

const testing = std.testing;

fn meanBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = parent;
    _ = args;
    // Runs with the cup as `self`: the private global is reachable through the
    // home map even though a send from outside the cup would be filtered.
    return send(ctx, self, "Hidden", null);
}

fn boomBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = parent;
    _ = self;
    _ = args;
    return ctx.fail("boom");
}

fn cupBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = args;
    var temps: [0]Value = undefined;
    var frame = try Frame.prepare(ctx, parent, self, 2, &temps);
    frame.push(ctx);
    defer frame.pop(ctx);
    try define(ctx, ctx.lobby, "Mean", try closure(ctx, meanBody, frame.env, &.{}));
    try define(ctx, ctx.lobby, "Hidden", .{ .integer = 7 });
    try define(ctx, ctx.lobby, "Boom", try closure(ctx, boomBody, frame.env, &.{}));
    // A top-level local the export list does not name.
    frame.env.values[1] = .{ .integer = 99 };
    return .{ .integer = 3 };
}

fn liveBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = args;
    var temps: [0]Value = undefined;
    var frame = try Frame.prepare(ctx, parent, self, 2, &temps);
    frame.push(ctx);
    defer frame.pop(ctx);
    frame.env.values[1] = .{ .integer = 99 };
    return .nil;
}

fn defaultBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = args;
    var temps: [0]Value = undefined;
    var frame = try Frame.prepare(ctx, parent, self, 2, &temps);
    frame.push(ctx);
    defer frame.pop(ctx);
    try define(ctx, ctx.lobby, "Hidden", .{ .integer = 7 });
    frame.env.values[1] = .{ .integer = 99 };
    return .nil;
}

fn bareBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = args;
    var temps: [0]Value = undefined;
    var frame = try Frame.prepare(ctx, parent, self, 1, &temps);
    frame.push(ctx);
    defer frame.pop(ctx);
    try define(ctx, ctx.lobby, "Pub", .{ .integer = 1 });
    try define(ctx, ctx.lobby, "Priv", .{ .integer = 2 });
    return .nil;
}

test "query and send agree on globals and misses" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    defer ctx.deinit();
    try define(&ctx, ctx.lobby, "Answer", .{ .integer = 42 });
    try testing.expect(hasMessage(&ctx, .{ .integer = 5 }, "Answer"));
    try testing.expectEqual(@as(Value, .{ .integer = 42 }), try send(&ctx, .{ .integer = 5 }, "Answer", null));
    try testing.expect(hasMessage(&ctx, ctx.lobby, "Answer"));
    try testing.expect(hasMessage(&ctx, .{ .integer = 5 }, "extend"));
    try testing.expect(!hasMessage(&ctx, .{ .integer = 5 }, "Nosuch"));
    try testing.expectError(error.Runtime, send(&ctx, .{ .integer = 5 }, "Nosuch", null));
    try testing.expectEqualStrings("Integer does not understand Nosuch", ctx.message);
    try testing.expectError(error.Runtime, send(&ctx, .{ .integer = 5 }, "Nosuch", &.{}));
    try testing.expectEqualStrings("Integer does not understand Nosuch", ctx.message);
}

test "cup exports are filtered and private names fail" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    const cup = try runCup(&ctx, .{ .native = cupBody }, "stats.pn", .{
        .exports = &.{ "Mean", "Boom" },
        .locals = &.{.{ .name = "counter", .slot = 1 }},
    });
    try testing.expect(is(cup, .cup));
    // An exported closure runs with the cup as `self` and reads a private
    // global through the home map.
    try testing.expectEqual(@as(Value, .{ .integer = 7 }), try send(&ctx, cup, "Mean", &.{}));
    // A same-named program global must not leak through the cup.
    try define(&ctx, ctx.lobby, "Hidden", .{ .integer = 999 });
    try testing.expectError(error.Runtime, send(&ctx, cup, "Hidden", null));
    try testing.expectEqualStrings("stats does not understand Hidden", ctx.message);
    // An unlisted top-level local stays private from the outside.
    try testing.expectError(error.Runtime, send(&ctx, cup, "counter", null));
    try testing.expectEqualStrings("stats does not understand counter", ctx.message);
    // Queries mirror sends.
    try testing.expect(hasMessage(&ctx, cup, "Mean"));
    try testing.expect(!hasMessage(&ctx, cup, "Hidden"));
    try testing.expect(!hasMessage(&ctx, cup, "counter"));
    try testing.expect(hasMessage(&ctx, cup, "kind"));
}

test "cup exported locals read their live slot" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    const cup = try runCup(&ctx, .{ .native = liveBody }, "live.pn", .{
        .exports = &.{"counter"},
        .locals = &.{.{ .name = "counter", .slot = 1 }},
    });
    try testing.expectEqual(@as(Value, .{ .integer = 99 }), try send(&ctx, cup, "counter", null));
    cup.object.payload.cup.root.?.values[1] = .{ .integer = 5 };
    try testing.expectEqual(@as(Value, .{ .integer = 5 }), try send(&ctx, cup, "counter", null));
}

test "cup default-all exports cup globals only" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    const cup = try runCup(&ctx, .{ .native = defaultBody }, "default.pn", .{
        .locals = &.{.{ .name = "counter", .slot = 1 }},
    });
    try testing.expectEqual(@as(Value, .{ .integer = 7 }), try send(&ctx, cup, "Hidden", null));
    try testing.expectError(error.Runtime, send(&ctx, cup, "counter", null));
    try testing.expectEqualStrings("default does not understand counter", ctx.message);
    try testing.expect(!hasMessage(&ctx, cup, "counter"));
}

test "load-once identity and the first-load rule" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    _ = try runBare(&ctx, .{ .native = bareBody }, "mod.pn", .{});
    const cup = try wrapCup(&ctx, "mod.pn", .{ .exports = &.{"Pub"} });
    try testing.expect(is(cup, .cup));
    try testing.expectEqual(@as(Value, .{ .integer = 1 }), try send(&ctx, cup, "Pub", null));
    try testing.expectError(error.Runtime, send(&ctx, cup, "Priv", null));
    try testing.expectEqualStrings("mod does not understand Priv", ctx.message);
    try testing.expectEqual(@as(Value, cup), try wrapCup(&ctx, "mod.pn", .{}));
    // Cup first, then bare: the bare load returns the cup unit's result and
    // cup globals never merge into the program map.
    const first = try runCup(&ctx, .{ .native = cupBody }, "stats.pn", .{ .exports = &.{"Mean"} });
    const second = try runCup(&ctx, .{ .native = cupBody }, "stats.pn", .{ .exports = &.{"Mean"} });
    try testing.expect(first.object == second.object);
    try testing.expectEqual(@as(Value, .{ .integer = 3 }), try runBare(&ctx, .{ .native = cupBody }, "stats.pn", .{}));
    try testing.expectError(error.Runtime, send(&ctx, ctx.lobby, "Hidden", null));
    try testing.expectEqualStrings("Lobby does not understand Hidden", ctx.message);
}

test "cup home map survives error exits and collection" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    const cup = try runCup(&ctx, .{ .native = cupBody }, "stats.pn", .{
        .exports = &.{ "Mean", "Boom" },
        .locals = &.{.{ .name = "counter", .slot = 1 }},
    });
    try testing.expectError(error.Runtime, send(&ctx, cup, "Boom", &.{}));
    try testing.expect(ctx.home == null);
    try testing.expect(ctx.globals == &ctx.program_map);
    try define(&ctx, ctx.lobby, "After", .{ .integer = 11 });
    try testing.expectEqual(@as(Value, .{ .integer = 11 }), try send(&ctx, ctx.lobby, "After", null));
    for (0..5) |_| ctx.collect();
    try testing.expectEqual(@as(Value, .{ .integer = 7 }), try send(&ctx, cup, "Mean", &.{}));
    try testing.expectEqual(@as(Value, .{ .integer = 99 }), cup.object.payload.cup.root.?.values[1]);
}

// ---- Tests: compiled-cup plumbing (plans/extension-api.md §2-5) ----

var external_parent: ?*Env = null;
var external_self: Value = .nil;
var external_arguments: [4]Value = @splat(.nil);
var external_count: usize = 0;
var external_failure: c_int = 0;
var restricted_env_home: ?*Object = null;

fn externalEcho(_: *Context, parent: ?*Env, self: *const Value, args: [*]const Value, count: usize, out: *Value) callconv(.c) c_int {
    external_parent = parent;
    external_self = self.*;
    external_count = count;
    for (0..@min(count, external_arguments.len)) |index| external_arguments[index] = args[index];
    out.* = .{ .integer = 7 };
    return 0;
}

fn externalFail(_: *Context, _: ?*Env, _: *const Value, _: [*]const Value, _: usize, _: *Value) callconv(.c) c_int {
    return external_failure;
}

fn externalReport(ctx: *Context, _: ?*Env, _: *const Value, _: [*]const Value, _: usize, _: *Value) callconv(.c) c_int {
    // A failing callback reports through `ctx.fail` before its status code.
    return switch (ctx.fail("bang")) {
        else => 1,
    };
}

fn capturedBody(_: *Context, parent: ?*Env, _: Value, _: []const Value) Failure!Value {
    return parent.?.values[0];
}

fn sevenBody(_: *Context, _: ?*Env, _: Value, _: []const Value) Failure!Value {
    return .{ .integer = 7 };
}

fn restrictBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = args;
    var temps: [0]Value = undefined;
    var frame = try Frame.prepare(ctx, parent, self, 0, &temps);
    frame.push(ctx);
    defer frame.pop(ctx);
    restricted_env_home = (try makeEnv(ctx, null, 0)).home;
    try define(ctx, ctx.lobby, "Kept", .{ .integer = 1 });
    try define(ctx, ctx.lobby, "Dropped", .{ .integer = 2 });
    // Last call wins, replacing the first owned list.
    try cupRestrictExports(ctx, &.{"Dropped"});
    try cupRestrictExports(ctx, &.{"Kept"});
    return .nil;
}

test "the ABI token is comptime stable and nonzero" {
    const first = computeAbiToken();
    try testing.expectEqual(first, computeAbiToken());
    // The comptime constant and a fresh runtime evaluation agree.
    try testing.expectEqual(@as(u32, @bitCast(abi_token)), first);
    try testing.expect(first != 0);
    try testing.expect(abi_token != 0);
}

test "compiled cup bodies round trip through call" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    defer ctx.deinit();
    const env = try makeEnv(&ctx, null, 0);
    const params = [_]Parameter{
        .{ .name = "a", .optional = true, .default = .nil, .type_name = "" },
        .{ .name = "b", .optional = true, .default = .nil, .type_name = "" },
    };
    const method = try makeClosure(&ctx, .{ .external = externalEcho }, env, &params);
    const arguments = [_]Argument{
        .{ .value = .{ .integer = 3 } },
        .{ .value = .{ .string = "two" } },
    };
    const result = try call(&ctx, method, .{ .integer = 42 }, &arguments);
    try testing.expectEqual(@as(Value, .{ .integer = 7 }), result);
    try testing.expect(external_parent == env);
    try testing.expectEqual(@as(Value, .{ .integer = 42 }), external_self);
    try testing.expectEqual(@as(usize, 2), external_count);
    try testing.expectEqual(@as(Value, .{ .integer = 3 }), external_arguments[0]);
    try testing.expectEqual(@as(Value, .{ .string = "two" }), external_arguments[1]);
}

test "compiled cup statuses surface as runtime errors" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    defer ctx.deinit();
    const env = try makeEnv(&ctx, null, 0);
    const callable = try makeClosure(&ctx, .{ .external = externalFail }, env, &.{});
    // Status 1 keeps the diagnostic the callback left in ctx.message.
    ctx.message = "cup detail";
    external_failure = 1;
    try testing.expectError(error.Runtime, call(&ctx, callable, .nil, &.{}));
    try testing.expectEqualStrings("cup detail", ctx.message);
    const reporting = try makeClosure(&ctx, .{ .external = externalReport }, env, &.{});
    try testing.expectError(error.Runtime, call(&ctx, reporting, .nil, &.{}));
    try testing.expectEqualStrings("bang", ctx.message);
    external_failure = 2;
    try testing.expectError(error.Cancelled, call(&ctx, callable, .nil, &.{}));
    external_failure = 3;
    try testing.expectError(error.Io, call(&ctx, callable, .nil, &.{}));
    external_failure = 4;
    try testing.expectError(error.OutOfMemory, call(&ctx, callable, .nil, &.{}));
    external_failure = 9;
    try testing.expectError(error.Runtime, call(&ctx, callable, .nil, &.{}));
    try testing.expect(std.mem.indexOf(u8, ctx.message, "status 9") != null);
}

test "status maps every failure code" {
    try testing.expectEqual(@as(c_int, 1), status(error.Runtime));
    try testing.expectEqual(@as(c_int, 2), status(error.Cancelled));
    try testing.expectEqual(@as(c_int, 3), status(error.Io));
    try testing.expectEqual(@as(c_int, 4), status(error.OutOfMemory));
}

test "makeEnv inherits home and keeps captured state alive" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    const root = try makeEnv(&ctx, null, 2);
    try testing.expect(root.parent == null);
    try testing.expect(root.home == null);
    root.values[0] = try copyText(&ctx, "held");
    const child = try makeEnv(&ctx, root, 1);
    try testing.expect(child.parent == root);
    try testing.expect(child.home == root.home);
    const captured = try makeClosure(&ctx, .{ .native = capturedBody }, root, &.{});
    try define(&ctx, ctx.lobby, "captured", captured);
    for (0..5) |_| ctx.collect();
    try testing.expectEqualStrings("held", text(root.values[0]).?);
    try testing.expectEqualStrings("held", text(try call(&ctx, captured, .nil, &.{})).?);
}

test "argValue is bounds checked" {
    const arguments = [_]Value{ .{ .integer = 1 }, .{ .string = "two" } };
    try testing.expectEqual(@as(Value, .{ .integer = 1 }), argValue(&arguments, 0, .nil));
    try testing.expectEqual(@as(Value, .{ .string = "two" }), argValue(&arguments, 1, .nil));
    try testing.expectEqual(@as(Value, .{ .integer = 9 }), argValue(&arguments, 5, .{ .integer = 9 }));
    try testing.expectEqual(Value.nil, argValue(&.{}, 0, .nil));
}

test "cupRestrictExports narrows a cup's view" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    // Outside an initializing cup there is no home to restrict.
    try testing.expectError(error.Runtime, cupRestrictExports(&ctx, &.{"Kept"}));
    try testing.expectEqualStrings("export restriction requires an initializing cup", ctx.message);
    const cup = try runCup(&ctx, .{ .native = restrictBody }, "restrict.pn", .{});
    try testing.expectEqual(@as(Value, .{ .integer = 1 }), try send(&ctx, cup, "Kept", null));
    try testing.expectError(error.Runtime, send(&ctx, cup, "Dropped", null));
    try testing.expectEqualStrings("restrict does not understand Dropped", ctx.message);
    try testing.expect(!hasMessage(&ctx, cup, "Dropped"));
    // A root env captured during init takes the cup as its home.
    try testing.expect(restricted_env_home != null);
    try testing.expect(restricted_env_home.? == cup.object);
}

test "installMethod dups a non-static name" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    defer ctx.deinit();
    const cls = try class(&ctx, .nil, .nil);
    const name = try std.fmt.allocPrint(ctx.a, "greet-{d}", .{7});
    const method = try makeClosure(&ctx, .{ .native = sevenBody }, try makeEnv(&ctx, null, 0), &.{});
    _ = try installMethod(&ctx, cls, name, method);
    // The class owns a copy, so the caller's key may die immediately.
    ctx.a.free(name);
    const instance = try call(&ctx, cls, .nil, &.{});
    try testing.expect(lookupMethod(&ctx, instance, "greet-7") != null);
    try testing.expectEqual(@as(Value, .{ .integer = 7 }), try send(&ctx, instance, "greet-7", &.{}));
}

test "loadCompiledCup reports dynamic loader failures" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    defer ctx.deinit();

    // A missing path: the diagnostic carries dlerror's own wording.
    const missing: [:0]const u8 = "/tmp/opencode/potion-cc1-no-such-cup/absent.cup";
    try testing.expect(std.c.dlopen(missing, .{ .NOW = true }) == null);
    const missing_detail = std.c.dlerror();
    const missing_text = if (missing_detail) |detail| try testing.allocator.dupe(u8, std.mem.span(detail)) else try testing.allocator.dupe(u8, "");
    defer testing.allocator.free(missing_text);
    try testing.expectError(error.Runtime, loadCompiledCup(&ctx, missing));
    try testing.expect(std.mem.startsWith(u8, ctx.message, "could not load compiled cup"));
    try testing.expect(std.mem.indexOf(u8, ctx.message, missing_text) != null);

    // A file that is not a shared object fails the same way.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fake.cup", .data = "not an elf\n" });
    const fake = try tmp.dir.realPathFileAlloc(testing.io, "fake.cup", testing.allocator);
    defer testing.allocator.free(fake);
    try testing.expect(std.c.dlopen(fake.ptr, .{ .NOW = true }) == null);
    const fake_detail = std.c.dlerror();
    const fake_text = if (fake_detail) |detail| try testing.allocator.dupe(u8, std.mem.span(detail)) else try testing.allocator.dupe(u8, "");
    defer testing.allocator.free(fake_text);
    try testing.expectError(error.Runtime, loadCompiledCup(&ctx, fake));
    try testing.expect(std.mem.indexOf(u8, ctx.message, "could not load compiled cup") != null);
    try testing.expect(std.mem.indexOf(u8, ctx.message, fake_text) != null);
}

// ---- Tests: statically linked extensions (plans/extension-api.md §7) ----

var static_env_home: ?*Object = null;

fn staticRegister(ctx: *Context) Failure!void {
    static_env_home = (try makeEnv(ctx, null, 0)).home;
    try define(ctx, ctx.lobby, "StaticValue", .{ .integer = 7 });
    try define(ctx, ctx.lobby, "HiddenStatic", .{ .integer = 8 });
    try cupRestrictExports(ctx, &.{"StaticValue"});
}

fn staticBoom(ctx: *Context) Failure!void {
    return ctx.fail("boom");
}

test "loadStaticCup registers, caches, restricts, and fails cleanly" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    const statics = [_]StaticCup{
        .{ .name = "counter", .register = staticRegister },
        .{ .name = "broken", .register = staticBoom },
    };
    ctx.static_cups = &statics;
    const first = try loadStaticCup(&ctx, "counter");
    try testing.expect(is(first, .cup));
    // The registered global resolves through the cup object, filtered by the
    // export restriction the register fn installed.
    try testing.expectEqual(@as(Value, .{ .integer = 7 }), try send(&ctx, first, "StaticValue", null));
    try testing.expectError(error.Runtime, send(&ctx, first, "HiddenStatic", null));
    try testing.expectEqualStrings("counter does not understand HiddenStatic", ctx.message);
    try testing.expect(!hasMessage(&ctx, first, "HiddenStatic"));
    try testing.expect(static_env_home != null);
    try testing.expect(static_env_home.? == first.object);
    // A second load returns the same cup object without re-registering.
    const second = try loadStaticCup(&ctx, "counter");
    try testing.expectEqual(first.object, second.object);
    try testing.expect(ctx.home == null);
    try testing.expect(ctx.globals == &ctx.program_map);
    for (0..5) |_| ctx.collect();
    try testing.expectEqual(@as(Value, .{ .integer = 7 }), try send(&ctx, first, "StaticValue", null));
    // A failing register propagates its diagnostic and caches nothing.
    try testing.expectError(error.Runtime, loadStaticCup(&ctx, "broken"));
    try testing.expectEqualStrings("boom", ctx.message);
    try testing.expect(!ctx.records.contains("broken"));
    try testing.expect(!ctx.modules.contains("broken"));
    try testing.expect(!ctx.cups.contains("broken"));
    try testing.expect(ctx.home == null);
    // An unregistered name is a defensive diagnostic.
    try testing.expectError(error.Runtime, loadStaticCup(&ctx, "missing"));
    try testing.expectEqualStrings("static cup 'missing' is not registered", ctx.message);
}

test "loadStaticCup without a registry reports the missing name" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    defer ctx.deinit();
    try testing.expectError(error.Runtime, loadStaticCup(&ctx, "x"));
    try testing.expectEqualStrings("static cup 'x' is not registered", ctx.message);
}

test "frames and roots unlink anywhere on the chain" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    defer ctx.deinit();
    // Roots: a node below the top is unlinked where it is.
    var a: Roots = .{ .values = &.{.{ .integer = 1 }} };
    var b: Roots = .{ .values = &.{.{ .integer = 2 }} };
    var c: Roots = .{ .values = &.{.{ .integer = 3 }} };
    a.push(&ctx);
    b.push(&ctx);
    c.push(&ctx);
    c.pop(&ctx);
    a.pop(&ctx);
    try testing.expect(ctx.roots == &b);
    try testing.expect(b.next == null);
    b.pop(&ctx);
    try testing.expect(ctx.roots == null);
    // Frames: a parked frame stays linked and keeps its values marked while
    // the evaluation that started it unwinds past it.
    ctx.collect();
    var outer = try Frame.prepare(&ctx, null, .nil, 0, &.{});
    outer.push(&ctx);
    var temps = [_]Value{.nil};
    var parked = try Frame.prepare(&ctx, outer.env, .nil, 1, &temps);
    parked.push(&ctx);
    parked.env.values[0] = .{ .object = try ctx.object(.{ .instance = .{ .type = ctx.kinds[@backingInt(Kind.Object)] } }) };
    const before = ctx.count;
    const held = parked.env.values[0].object;
    outer.pop(&ctx);
    try testing.expect(ctx.frames == &parked);
    try testing.expect(parked.next == null);
    ctx.collect();
    try testing.expectEqual(before, ctx.count);
    try testing.expect(parked.env.values[0] == .object);
    try testing.expect(parked.env.values[0].object == held);
    try testing.expect(parked.env.values[0].object.payload == .instance);
    parked.pop(&ctx);
    try testing.expect(ctx.frames == null);
}

const NativeProbe = struct {
    held: Value = .nil,
    destroyed: usize = 0,

    fn mark(ctx: *Context, ptr: *anyopaque) callconv(.c) void {
        const probe: *NativeProbe = @ptrCast(@alignCast(ptr));
        ctx.mark(probe.held);
    }

    fn destroy(_: *Context, ptr: *anyopaque) callconv(.c) void {
        const probe: *NativeProbe = @ptrCast(@alignCast(ptr));
        probe.destroyed += 1;
    }
};

test "an instance's native part marks while it lives and is destroyed once" {
    var ctx = Context{ .a = testing.allocator };
    try ctx.init();
    var swept: NativeProbe = .{};
    var kept: NativeProbe = .{};
    {
        defer ctx.deinit();
        var roots_values = [_]Value{ .nil, .nil };
        var roots: Roots = .{ .values = &roots_values };
        roots.push(&ctx);
        defer roots.pop(&ctx);
        const object_class = ctx.kinds[@backingInt(Kind.Object)];
        for ([_]*NativeProbe{ &swept, &kept }, &roots_values) |probe, *slot| {
            slot.* = .{ .object = try ctx.object(.{ .instance = .{ .type = object_class } }) };
            probe.held = try copyText(&ctx, "held");
            try setNative(&ctx, slot.*, .{ .ptr = probe, .mark = NativeProbe.mark, .destroy = NativeProbe.destroy });
        }
        try testing.expectError(error.Runtime, setNative(&ctx, roots_values[0], nativeOf(roots_values[0]).?));
        ctx.collect();
        try testing.expectEqualStrings("held", text(swept.held).?);
        try testing.expectEqual(@as(usize, 0), swept.destroyed);
        roots_values[0] = .nil;
        const before = ctx.count;
        ctx.collect();
        // The instance and the text only its native part reached.
        try testing.expectEqual(before - 2, ctx.count);
        try testing.expectEqual(@as(usize, 1), swept.destroyed);
        ctx.collect();
        try testing.expectEqual(@as(usize, 1), swept.destroyed);
        try testing.expectEqual(@as(usize, 0), kept.destroyed);
    }
    try testing.expectEqual(@as(usize, 1), swept.destroyed);
    try testing.expectEqual(@as(usize, 1), kept.destroyed);
}

test "stress mode collects at every checkpoint" {
    var ctx: Context = .{ .a = testing.allocator };
    try ctx.init();
    defer ctx.deinit();
    ctx.collect();
    const before = ctx.count;
    _ = try list(&ctx);
    try ctx.checkpoint();
    try testing.expectEqual(before + 1, ctx.count);
    ctx.stress = true;
    ctx.collect();
    _ = try list(&ctx);
    try ctx.checkpoint();
    try testing.expectEqual(before, ctx.count);
}

test "pollMany batches by children, not by descriptors" {
    // The batch bound once counted descriptors (`count / 2`), so a mix of
    // two-stream and one-stream children could write past the 256-entry
    // arrays: 127 children with two streams, one with a single stream, then
    // one more with two reach index 256.
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    defer ctx.deinit();
    var first: [2]std.posix.fd_t = undefined;
    var second: [2]std.posix.fd_t = undefined;
    try testing.expect(std.c.pipe2(&first, .{ .CLOEXEC = true }) == 0);
    defer _ = std.c.close(first[0]);
    defer _ = std.c.close(first[1]);
    try testing.expect(std.c.pipe2(&second, .{ .CLOEXEC = true }) == 0);
    defer _ = std.c.close(second[0]);
    defer _ = std.c.close(second[1]);

    const children = @import("cli_linux.zig");
    var reaped: [129]children.Child = undefined;
    var pointers: [129]*children.Child = undefined;
    for (&reaped, &pointers, 0..) |*child, *pointer, index| {
        const two_streams = index != 127;
        child.* = .{
            .id = @intCast(index),
            .pid = -1,
            .status = 0,
            .fds = .{ -1, first[0], if (two_streams) second[0] else -1 },
            .captured = .{ false, false },
            .limit = 0,
            .deadline = null,
        };
        pointer.* = child;
    }
    try children.pollMany(&pointers, &ctx, 0);
}

test "a swept process releases its child and its pool never reads it" {
    var ctx: Context = .{ .a = testing.allocator };
    try ctx.init();
    defer ctx.deinit();
    var pipe: [2]std.posix.fd_t = undefined;
    try testing.expect(std.c.pipe2(&pipe, .{ .CLOEXEC = true }) == 0);
    defer _ = std.c.close(pipe[1]);
    // A controlled process without a launch: an already reaped child that
    // still holds one open stream.
    const invocation = try ctx.a.create(cli.Invocation);
    invocation.* = .{ .child = .{
        .id = 0,
        .pid = -1,
        .status = 0,
        .fds = .{ -1, pipe[0], -1 },
        .captured = .{ false, false },
        .limit = 0,
        .deadline = null,
    } };
    const process_ = try ctx.object(.{ .process = .{ .pid = 0, .start = null, .controlled = invocation } });
    // Nothing roots either object, so one sweep drops the pool and its member.
    const heap = try ctx.a.create(command_pool.Pool);
    heap.* = command_pool.Pool.init(1);
    const pool = try ctx.object(.{ .pool = heap });
    try testing.expect(try pool.payload.pool.add(&ctx, .{ .object = process_ }));
    ctx.collect();
    try testing.expectEqual(@as(c_int, -1), std.c.fcntl(pipe[0], std.c.F.GETFD));
}

fn mergePubBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = args;
    var temps: [0]Value = undefined;
    var frame = try Frame.prepare(ctx, parent, self, 0, &temps);
    frame.push(ctx);
    defer frame.pop(ctx);
    try define(ctx, ctx.lobby, "Pub", .{ .integer = 1 });
    try define(ctx, ctx.lobby, "Priv", .{ .integer = 2 });
    return .nil;
}

fn mergeDefaultBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = args;
    var temps: [0]Value = undefined;
    var frame = try Frame.prepare(ctx, parent, self, 0, &temps);
    frame.push(ctx);
    defer frame.pop(ctx);
    try define(ctx, ctx.lobby, "Seen", .{ .integer = 7 });
    return .nil;
}

test "mergeCup publishes what a send to the cup answers" {
    var ctx: Context = .{ .a = std.heap.c_allocator };
    try ctx.init();
    try ctx.snapshot();
    defer ctx.deinit();
    // Redefine a seed name before the merge. `say` shadows the builtin as a
    // program global, and `shell` names a startup object the cup map inherited
    // from the snapshot: neither may a bare cup load clobber.
    try define(&ctx, ctx.lobby, "say", .{ .integer = 5 });
    try define(&ctx, ctx.lobby, "shell", .{ .integer = 6 });

    // A cup with an export list: only the listed name merges, the private one
    // fails, and the lobby had neither name before the merge.
    const listed = try runCup(&ctx, .{ .native = mergePubBody }, "listed.pn", .{ .exports = &.{"Pub"} });
    try testing.expect(!hasMessage(&ctx, ctx.lobby, "Pub"));
    try testing.expect(!hasMessage(&ctx, ctx.lobby, "Priv"));
    try mergeCup(&ctx, listed);
    try testing.expect(hasMessage(&ctx, ctx.lobby, "Pub"));
    try testing.expectEqual(@as(Value, .{ .integer = 1 }), try send(&ctx, ctx.lobby, "Pub", null));
    try testing.expect(!hasMessage(&ctx, ctx.lobby, "Priv"));
    try testing.expectError(error.Runtime, send(&ctx, ctx.lobby, "Priv", null));
    try testing.expectEqualStrings("Lobby does not understand Priv", ctx.message);

    // A cup without an export list: default-all publishes its cup globals.
    const every = try runCup(&ctx, .{ .native = mergeDefaultBody }, "every.pn", .{});
    try testing.expect(!hasMessage(&ctx, ctx.lobby, "Seen"));
    try mergeCup(&ctx, every);
    try testing.expect(hasMessage(&ctx, ctx.lobby, "Seen"));
    try testing.expectEqual(@as(Value, .{ .integer = 7 }), try send(&ctx, ctx.lobby, "Seen", null));

    // The names the cups inherited from the seed merged nothing: the lobby's
    // own redefinitions of `say` and `shell` survive both merges.
    try testing.expectEqual(@as(Value, .{ .integer = 5 }), try send(&ctx, ctx.lobby, "say", null));
    try testing.expectEqual(@as(Value, .{ .integer = 6 }), try send(&ctx, ctx.lobby, "shell", null));
}

var at_end_calls: usize = 0;

fn countingAtEnd(ctx: *Context, path: [*]const u8, len: usize) callconv(.c) c_int {
    at_end_calls += 1;
    ctx.exit_status = if (eql(u8, path[0..len], "end.pn")) 3 else 4;
    return 0;
}

fn atEndBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = parent;
    _ = self;
    _ = args;
    ctx.at_end = countingAtEnd;
    return .nil;
}

fn failingAtEndBody(ctx: *Context, parent: ?*Env, self: Value, args: []const Value) Failure!Value {
    _ = try atEndBody(ctx, parent, self, args);
    return ctx.fail("boom");
}

test "at_end runs once after a body that returned, and not after one that failed" {
    var job: Job = .{ .body = .{ .native = atEndBody }, .source = "end.pn", .inspect_result = false, .arguments = &.{}, .environment = .empty };
    Job.perform(&job, null);
    try testing.expectEqual(@as(usize, 1), at_end_calls);
    try testing.expectEqual(@as(u8, 3), job.status);
    job = .{ .body = .{ .native = failingAtEndBody }, .source = "end.pn", .inspect_result = false, .arguments = &.{}, .environment = .empty };
    Job.perform(&job, null);
    try testing.expectEqual(@as(usize, 1), at_end_calls);
    try testing.expectEqual(@as(u8, 1), job.status);
}
