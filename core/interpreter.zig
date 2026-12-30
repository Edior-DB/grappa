const std = @import("std");
const front = @import("frontend.zig");
const syntax = @import("syntax.zig");
const rt = @import("runtime.zig");
const binder = @import("binder.zig");

const Node = front.Node;
const Value = rt.Value;
const Flow = rt.Failure || error{ Return, Break, Continue };
const Local = binder.Local;
const tableEntry = binder.tableEntry;
const namedArg = binder.namedArg;

pub const State = struct {
    a: std.mem.Allocator,
    loader: front.Loader,
    check_literals: bool = false,
    /// What check mode has to say about a source that binds.
    warnings: []const binder.Warning = &.{},
    eval_cache: std.StringHashMapUnmanaged(rt.Code) = .empty,
    module_aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The source cups of the home and the installed ones loaded so far, by path.
    cup_sources: std.StringHashMapUnmanaged(void) = .empty,

    pub fn prepare(s: *State, path: []const u8, tree: *Node, diagnostic: *front.Diagnostic) front.Error!rt.Code {
        return s.prepareKind(path, tree, .program, diagnostic);
    }

    fn prepareKind(s: *State, path: []const u8, tree: *Node, kind: binder.UnitKind, diagnostic: *front.Diagnostic) front.Error!rt.Code {
        const predefined = rt.Context.predefinedNames();
        var checker: binder.LiteralChecker = .{ .loader = s.loader, .builtin = rt.isBuiltinName, .predefined = &predefined };
        const unit = try s.a.create(Unit);
        unit.* = .{ .state = s, .bound = try binder.bind(s.a, path, tree, kind, diagnostic, if (s.check_literals) &checker else null) };
        if (s.check_literals) s.warnings = try checker.warnings(s.a);
        return s.build(unit);
    }

    /// Bind one entry of a session against the names of the earlier ones. The
    /// session changes only if the entry binds. `path` and the tree's source
    /// must live as long as the state: closures keep both.
    pub fn prepareEntry(s: *State, session: *Session, path: []const u8, tree: *Node, diagnostic: *front.Diagnostic) front.Error!rt.Code {
        const unit = try s.a.create(Unit);
        unit.* = .{ .state = s, .bound = try binder.bindEntry(s.a, path, tree, session.names.items, session.assigns_main, diagnostic) };
        const code = try s.build(unit);
        const known = session.names.items.len;
        try session.names.resize(s.a, unit.bound.top_locals.count());
        var it = unit.bound.top_locals.iterator();
        while (it.next()) |entry| if (entry.value_ptr.* >= known) {
            session.names.items[entry.value_ptr.*] = entry.key_ptr.*;
        };
        session.assigns_main = unit.bound.assigns_main;
        session.assigns_it = session.assigns_it or unit.bound.assigns_it;
        return code;
    }

    fn build(s: *State, unit: *Unit) std.mem.Allocator.Error!rt.Code {
        var it = unit.bound.functions.iterator();
        while (it.next()) |entry| {
            const function = try s.a.create(Function);
            function.* = .{ .unit = unit, .info = entry.value_ptr.* };
            try unit.functions.put(s.a, entry.key_ptr.*, function);
        }
        const root = try s.a.create(Function);
        root.* = .{ .unit = unit, .info = unit.bound.root };
        return root.code();
    }

    pub fn actions(s: *State) rt.SourceActions {
        return .{ .state = s, .eval = evalSource, .load = loadSource };
    }

    fn read(s: *State, a: std.mem.Allocator, origin: []const u8, name: []const u8) front.Error!?front.Source {
        return s.loader.load(s.loader.context, a, origin, name);
    }

    fn prepareSource(s: *State, source: front.Source, kind: binder.UnitKind, diagnostic: *front.Diagnostic) front.Error!rt.Code {
        const tree = front.parse(s.a, source.text, diagnostic) catch |err| {
            diagnostic.source = source.path;
            return err;
        };
        return s.prepareKind(source.path, tree, kind, diagnostic);
    }

    fn evalPath(s: *State, origin: []const u8) std.mem.Allocator.Error![]const u8 {
        return std.mem.concat(s.a, u8, &.{ origin, " (eval)" });
    }

    fn evalSource(opaque_state: *anyopaque, ctx: *rt.Context, source: []const u8) rt.Failure!Value {
        const s: *State = @ptrCast(@alignCast(opaque_state));
        if (ctx.eval_depth == 32) return ctx.fail("eval nesting is too deep");
        ctx.eval_depth += 1;
        defer ctx.eval_depth -= 1;
        const origin = ctx.source orelse "<eval>";
        // The origin also determines where relative loads inside eval resolve.
        const key = try std.mem.concat(ctx.a, u8, &.{ origin, "\x00", source });
        defer ctx.a.free(key);
        const code = s.eval_cache.get(key) orelse blk: {
            const stable = try s.a.dupe(u8, key);
            var diagnostic: front.Diagnostic = .{};
            const body = s.prepareSource(.{ .path = try s.evalPath(origin), .text = stable[origin.len + 1 ..] }, .eval, &diagnostic) catch |err|
                return sourceError(ctx, diagnostic, err);
            try s.eval_cache.put(s.a, stable, body);
            break :blk body;
        };
        return code.run(ctx, null, ctx.lobby, &.{});
    }

    fn loadSource(opaque_state: *anyopaque, ctx: *rt.Context, name: []const u8) rt.Failure!Value {
        const s: *State = @ptrCast(@alignCast(opaque_state));
        var scratch = std.heap.ArenaAllocator.init(ctx.a);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        const origin = ctx.source orelse "<load>";
        const alias = try std.mem.concat(temporary, u8, &.{ origin, "\x00", name });
        if (s.module_aliases.get(alias)) |path| {
            // A compiled cup, or one of the home or installed, is merged by every bare
            // load; any other source keeps the kind of its first load.
            if (s.cup_sources.contains(path) or std.mem.endsWith(u8, path, ".cup")) {
                if (ctx.cups.get(path)) |cup| {
                    try rt.mergeCup(ctx, cup);
                    return cup;
                }
            } else if (ctx.modules.get(path)) |result| return result;
        }
        if (try s.compiledCup(temporary, ctx, origin, name, alias)) |loaded| {
            // A bare load of a compiled cup keeps the classic merge-into-lobby
            // behavior (BOOK.md §17); `loadCup`, the aliased form, merges nothing.
            try rt.mergeCup(ctx, loaded);
            return loaded;
        }
        const source = (s.read(temporary, origin, name) catch |err|
            return sourceError(ctx, .{}, err)) orelse return s.notFound(temporary, ctx, origin, name);
        if (source.cup) {
            const cup = try s.sourceCup(temporary, ctx, source, alias);
            try rt.mergeCup(ctx, cup);
            return cup;
        }
        try ctx.awaitLoad(source.path);
        if (rt.isLoaded(ctx, source.path)) {
            const cached = ctx.modules.get(source.path) orelse return ctx.fail("source is not loaded");
            try s.module_aliases.put(s.a, try s.a.dupe(u8, alias), try s.a.dupe(u8, source.path));
            return cached;
        }
        if (ctx.load_depth == ctx.loading.len) return ctx.fail("source load nesting is too deep");
        if (ctx.isLoading(source.path)) return ctx.fail("cyclic source load");

        const path = try s.a.dupe(u8, source.path);
        const contents = try s.a.dupe(u8, source.text);
        var diagnostic: front.Diagnostic = .{};
        const code = s.prepareSource(.{ .path = path, .text = contents }, .bare_load, &diagnostic) catch |err|
            return sourceError(ctx, diagnostic, err);
        const result = try rt.runBare(ctx, code, path, try unitMeta(temporary, boundUnitOf(code)));
        try s.module_aliases.put(s.a, try s.a.dupe(u8, alias), path);
        return result;
    }

    /// `load "x" as y`: the cup loader. Resolution, guards and diagnostics
    /// match the bare loader; the unit binds and runs as a cup through
    /// `rt.runCup`, so the first load of a path decides its unit kind for the
    /// whole process (plans/binding.md §8).
    fn loadCup(s: *State, ctx: *rt.Context, name: []const u8) rt.Failure!Value {
        var scratch = std.heap.ArenaAllocator.init(ctx.a);
        defer scratch.deinit();
        const temporary = scratch.allocator();
        const origin = ctx.source orelse "<load>";
        const alias = try std.mem.concat(temporary, u8, &.{ origin, "\x00", name });
        if (s.module_aliases.get(alias)) |path| {
            if (rt.isLoaded(ctx, path)) return rt.wrapCup(ctx, path, .{});
        }
        if (try s.compiledCup(temporary, ctx, origin, name, alias)) |loaded| return loaded;
        const source = (s.read(temporary, origin, name) catch |err|
            return sourceError(ctx, .{}, err)) orelse return s.notFound(temporary, ctx, origin, name);
        return s.sourceCup(temporary, ctx, source, alias);
    }

    fn notFound(s: *State, temporary: std.mem.Allocator, ctx: *rt.Context, origin: []const u8, name: []const u8) rt.Failure {
        if (s.loader.missing) |missing| {
            const reason = missing(s.loader.context, temporary, origin, name) catch |err|
                return sourceError(ctx, .{}, err);
            if (reason) |message| return ctx.failFmt("{s}", .{message});
        }
        return ctx.fail("could not load Grappa source");
    }

    /// Run the source as a cup, or answer with the one its path already has.
    fn sourceCup(s: *State, temporary: std.mem.Allocator, ctx: *rt.Context, source: front.Source, alias: []const u8) rt.Failure!Value {
        if (source.cup) try s.cup_sources.put(s.a, try s.a.dupe(u8, source.path), {});
        try ctx.awaitLoad(source.path);
        if (rt.isLoaded(ctx, source.path)) {
            try s.module_aliases.put(s.a, try s.a.dupe(u8, alias), try s.a.dupe(u8, source.path));
            return rt.wrapCup(ctx, source.path, .{});
        }
        if (ctx.load_depth == ctx.loading.len) return ctx.fail("source load nesting is too deep");
        if (ctx.isLoading(source.path)) return ctx.fail("cyclic source load");

        const path = try s.a.dupe(u8, source.path);
        const contents = try s.a.dupe(u8, source.text);
        var diagnostic: front.Diagnostic = .{};
        const code = s.prepareSource(.{ .path = path, .text = contents }, .cup, &diagnostic) catch |err|
            return sourceError(ctx, diagnostic, err);
        const cup = try rt.runCup(ctx, code, path, try unitMeta(temporary, boundUnitOf(code)));
        try s.module_aliases.put(s.a, try s.a.dupe(u8, alias), path);
        return cup;
    }

    /// Resolve and load a compiled cup for `name` when the loader supports
    /// cups. Both bare and `as` loads yield the cup object.
    fn compiledCup(s: *State, temporary: std.mem.Allocator, ctx: *rt.Context, origin: []const u8, name: []const u8, alias: []const u8) rt.Failure!?Value {
        const cup = s.loader.cup orelse return null;
        const resolved = (cup(s.loader.context, temporary, origin, name) catch |err|
            return sourceError(ctx, .{}, err)) orelse return null;
        const path = try s.a.dupe(u8, resolved);
        try s.module_aliases.put(s.a, try s.a.dupe(u8, alias), path);
        return try rt.loadCompiledCup(ctx, path);
    }
};

fn sourceError(ctx: *rt.Context, diagnostic: front.Diagnostic, err: front.Error) rt.Failure {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (diagnostic.source) |path| ctx.site(diagnostic.loc.line, diagnostic.loc.column, path);
    return ctx.fail(if (diagnostic.message.len == 0) "invalid Grappa source" else diagnostic.message);
}

/// The `BoundUnit` a prepared `Code` carries: its root function's unit.
fn boundUnitOf(code: rt.Code) *const binder.BoundUnit {
    const function: *const Function = @ptrCast(@alignCast(code.interpreted.function));
    return &function.unit.bound;
}

/// What the runtime loaders need to know about a bound unit beyond its body:
/// the names its top-level `export` statements publish (null = default-all)
/// and its top-level local table, so a later `load … as` of the same path can
/// honor both (plans/binding.md §8). The runtime copies what it keeps.
fn unitMeta(a: std.mem.Allocator, bound: *const binder.BoundUnit) std.mem.Allocator.Error!rt.UnitMeta {
    var locals: std.ArrayList(rt.CupLocal) = .empty;
    defer locals.deinit(a);
    var it = bound.top_locals.iterator();
    while (it.next()) |entry| try locals.append(a, .{ .name = entry.key_ptr.*, .slot = entry.value_ptr.* });
    return .{ .exports = bound.exports, .locals = try locals.toOwnedSlice(a) };
}

/// What lasts between the entries of a session: the root scope's names, in
/// slot order. Their values are in one `rt.Env` that only grows.
pub const Session = struct {
    names: std.ArrayList([]const u8) = .empty,
    assigns_main: bool = false,
    assigns_it: bool = false,
};

/// Run a prepared entry in the session's scope. The scope grows first: nothing
/// is running between entries, so no slice of the old values is held.
pub fn runEntry(ctx: *rt.Context, env: *rt.Env, session: *const Session, code: rt.Code) rt.Failure!Value {
    const known = env.values.len;
    if (session.names.items.len > known) {
        env.values = try ctx.a.realloc(env.values, session.names.items.len);
        @memset(env.values[known..], .nil);
    }
    const function: *const Function = @ptrCast(@alignCast(code.interpreted.function));
    var frame: rt.Frame = .{ .env = env, .self = ctx.lobby, .temps = &.{} };
    frame.push(ctx);
    defer frame.pop(ctx);
    var evaluator: Evaluator = .{ .unit = function.unit, .ctx = ctx, .frame = &frame };
    return evaluator.expression(function.info.body) catch |err| switch (err) {
        error.Return => evaluator.return_value,
        error.Break, error.Continue => ctx.fail("loop control outside a loop"),
        else => |failure| return failure,
    };
}

const Unit = struct {
    state: *State,
    bound: binder.BoundUnit,
    functions: std.AutoHashMapUnmanaged(*const Node, *const Function) = .empty,
};

const Function = struct {
    unit: *const Unit,
    info: binder.FunctionInfo,

    fn code(function: *const Function) rt.Code {
        return .{ .interpreted = .{ .function = function, .evaluate = runFunction } };
    }

    fn runFunction(opaque_function: *const anyopaque, ctx: *rt.Context, parent: ?*rt.Env, self: Value, args: []const Value) rt.Failure!Value {
        const function: *const Function = @ptrCast(@alignCast(opaque_function));
        var frame = try rt.Frame.prepare(ctx, parent, self, function.info.slots, &.{});
        frame.push(ctx);
        defer frame.pop(ctx);
        @memcpy(frame.env.values[0..args.len], args);
        var evaluator: Evaluator = .{ .unit = function.unit, .ctx = ctx, .frame = &frame };
        const value = evaluator.expression(function.info.body) catch |err| switch (err) {
            error.Return => evaluator.return_value,
            error.Break, error.Continue => return ctx.fail("loop control outside a loop"),
            else => |failure| return failure,
        };
        return if (function.info.constructor) self else value;
    }
};

const Target = union(enum) {
    local: Local,
    global: []const u8,
    member: []const u8,
    path: []const u8,
    index,
};

const Call = union(enum) { value: Value, message: []const u8, own: []const u8 };

const Evaluator = struct {
    unit: *const Unit,
    ctx: *rt.Context,
    frame: *rt.Frame,
    return_value: Value = .nil,
    command_receiver: Value = .nil,

    fn site(e: *Evaluator, node: *Node) void {
        e.ctx.site(node.loc.line, node.loc.column, e.unit.bound.path);
    }

    fn probeCli(e: *Evaluator, node: *Node, name: []const u8) ?Value {
        // A lexical binding shadows the global CLI entirely: a local that is not
        // a CLI must not fall through to the lobby (it is an ordinary receiver).
        if (e.unit.bound.locals.get(node)) |local| {
            const value = e.frame.env.get(local.depth, local.index);
            return if (rt.is(value, .cli)) value else null;
        }
        return rt.globalCli(e.ctx, name);
    }

    fn expression(e: *Evaluator, node: *Node) Flow!Value {
        const ctx = e.ctx;
        if (ctx.expression_depth == 2048) {
            e.site(node);
            return ctx.fail("expression evaluation depth exceeded");
        }
        ctx.expression_depth += 1;
        defer ctx.expression_depth -= 1;
        // A subexpression can run a closure and reach a GC checkpoint.
        var temp: [3]Value = @splat(.nil);
        var roots: rt.Roots = .{ .values = &temp };
        roots.push(ctx);
        defer roots.pop(ctx);
        return switch (node.data) {
            .nil => .nil,
            .boolean => |value| .{ .boolean = value },
            .integer => |value| .{ .integer = value },
            .decimal => |value| .{ .decimal = value },
            .string => |value| .{ .string = value },
            .sequence => |nodes| blk: {
                for (nodes) |item| {
                    e.site(item);
                    try ctx.checkpoint();
                    temp[0] = try e.expression(item);
                }
                break :blk temp[0];
            },
            .tuple, .licks => |nodes| blk: {
                e.site(node);
                temp[0] = try rt.list(ctx);
                for (nodes) |item| {
                    if (tableEntry(item)) |entry| {
                        temp[1] = if (syntax.bareName(entry.target)) |name| .{ .string = name } else try e.expression(entry.target);
                        temp[2] = try e.expression(entry.value);
                        e.site(item);
                        try rt.put(ctx, temp[0], temp[1], temp[2], true);
                    } else try rt.push(ctx, temp[0], try e.expression(item));
                    temp[1] = .nil;
                    temp[2] = .nil;
                }
                break :blk temp[0];
            },
            .lick => |item| blk: {
                temp[0] = try e.expression(item.name);
                if (item.attributes) |attrs| temp[1] = try e.expression(attrs);
                if (item.inner) |inner| temp[2] = try e.expression(inner);
                e.site(node);
                break :blk try rt.lick(ctx, temp[0], temp[1], temp[2]);
            },
            .name => |msg| try e.message(node, msg, &temp),
            .command_receiver => e.command_receiver,
            .command_send => |item| blk: {
                if (item.cli_name) |name| {
                    e.site(node);
                    if (e.probeCli(item.receiver, name)) |receiver|
                        break :blk try rt.sendCommandWords(ctx, receiver, item.program, item.arguments, item.forced);
                    const ordinary = item.ordinary orelse return ctx.fail(if (item.forced)
                        "a quoted command name requires a CLI receiver"
                    else
                        "shell arguments require an unknown command message on a CLI receiver");
                    break :blk try e.expression(ordinary);
                }
                temp[0] = try e.expression(item.receiver);
                e.site(node);
                if (item.forced) {
                    if (rt.is(temp[0], .cli))
                        break :blk try rt.sendCommandWords(ctx, temp[0], item.program, item.arguments, true);
                    if (item.ordinary == null) return ctx.fail("a quoted command name requires a CLI receiver");
                } else if (rt.usesCommandFallback(ctx, temp[0], item.selector)) {
                    break :blk try rt.sendCommandWords(ctx, temp[0], item.program, item.arguments, false);
                }
                const ordinary = item.ordinary orelse return ctx.fail("shell arguments require an unknown command message on a CLI receiver");
                const previous = e.command_receiver;
                e.command_receiver = temp[0];
                defer e.command_receiver = previous;
                break :blk try e.expression(ordinary);
            },
            .index => |item| blk: {
                temp[0] = try e.expression(item.receiver);
                temp[1] = try e.expression(item.key);
                e.site(node);
                break :blk try rt.at(ctx, temp[0], temp[1]);
            },
            .invoke => |item| blk: {
                temp[0] = try e.expression(item.callee);
                break :blk try e.invoke(node, e.frame.self, .{ .value = temp[0] }, item.args);
            },
            .unary => |item| blk: {
                temp[0] = try e.expression(syntax.operatorOperand(item.operand));
                e.site(node);
                break :blk try rt.unary(ctx, runtimeOp(item.op), temp[0]);
            },
            .binary => |item| blk: {
                if (item.op == .logical_and or item.op == .logical_or) {
                    temp[0] = try e.expression(syntax.operatorOperand(item.a));
                    if (rt.truth(temp[0]) == (item.op == .logical_and)) break :blk try e.expression(syntax.operatorOperand(item.b));
                    break :blk temp[0];
                }
                temp[0] = try e.expression(syntax.operatorOperand(item.a));
                temp[1] = try e.expression(syntax.operatorOperand(item.b));
                e.site(node);
                break :blk try rt.binary(ctx, runtimeOp(item.op), temp[0], temp[1]);
            },
            .catch_expr => |item| blk: {
                temp[0] = e.expression(syntax.operatorOperand(item.operand)) catch |err| switch (err) {
                    error.Cancelled, error.OutOfMemory, error.Return, error.Break, error.Continue => |flow| return flow,
                    else => |failure| recovered: {
                        temp[1] = try rt.recover(ctx, failure);
                        const handler = try e.expression(syntax.operatorOperand(item.handler));
                        temp[2] = handler;
                        if (rt.is(handler, .closure)) {
                            var arguments = [_]rt.Argument{.{ .value = temp[1] }};
                            break :recovered try rt.call(ctx, handler, e.frame.self, arguments[0..@min(rt.arity(handler), 1)]);
                        }
                        break :recovered handler;
                    },
                };
                break :blk temp[0];
            },
            .pipeline => |item| blk: {
                temp[0] = try e.expression(item.source);
                for (item.stages) |stage| {
                    temp[1] = if (stage.argument) |arg| try e.expression(arg) else .nil;
                    ctx.site(stage.loc.line, stage.loc.column, e.unit.bound.path);
                    temp[0] = try rt.pipeline.step(ctx, temp[0], stage.op, temp[1]);
                }
                break :blk temp[0];
            },
            .assign => |item| blk: {
                const dest = try e.target(item.target, temp[0..2]);
                const compound = item.op != .assign and item.op != .default;
                if (compound) temp[2] = try e.readTarget(dest, temp[0..2]);
                var value = try e.expression(item.value);
                e.site(node);
                if (compound) value = try rt.binary(ctx, compoundOperator(item.op), temp[2], value);
                try e.writeTarget(dest, temp[0..2], value);
                break :blk value;
            },
            .increment => |item| blk: {
                const dest = try e.target(item.target, temp[0..2]);
                temp[2] = try e.readTarget(dest, temp[0..2]);
                e.site(node);
                const value = try rt.binary(ctx, .plus, temp[2], .{ .integer = item.amount });
                try e.writeTarget(dest, temp[0..2], value);
                break :blk if (item.prefix) value else temp[2];
            },
            .function => try e.closure(node),
            .class => |item| blk: {
                if (item.parent) |parent| temp[0] = try e.expression(parent);
                if (item.constructor) |ctor| temp[1] = try e.closure(ctor);
                e.site(node);
                break :blk try rt.class(ctx, temp[0], temp[1]);
            },
            .conditional => |item| blk: {
                if (item.initial) |initial| temp[0] = try e.expression(initial);
                if (rt.truth(try e.expression(item.condition))) break :blk try e.expression(item.yes);
                if (item.no) |otherwise| break :blk try e.expression(otherwise);
                break :blk temp[0];
            },
            .loop => |item| blk: {
                while (true) {
                    e.site(node);
                    try ctx.checkpoint();
                    if (item.condition) |condition| {
                        if (!rt.truth(try e.expression(condition))) break;
                    }
                    temp[0] = e.expression(item.body) catch |err| switch (err) {
                        error.Break => break,
                        error.Continue => continue,
                        else => |failure| return failure,
                    };
                }
                break :blk temp[0];
            },
            .return_ => |item| blk: {
                e.return_value = try e.expression(item);
                break :blk error.Return;
            },
            .break_ => error.Break,
            .continue_ => error.Continue,
            .load_as => |item| blk: {
                const cup = try e.unit.state.loadCup(e.ctx, item.path.data.string);
                e.site(node);
                if (e.unit.bound.locals.get(node)) |local| {
                    e.frame.env.set(local.depth, local.index, cup);
                } else try rt.define(e.ctx, e.ctx.lobby, item.alias, cup);
                break :blk cup;
            },
            // The binder already collected the export list; the statement
            // itself evaluates to nothing.
            .@"export" => .nil,
        };
    }

    fn closure(e: *Evaluator, node: *Node) Flow!Value {
        const function = e.unit.functions.get(node).?;
        const params = try e.ctx.a.alloc(rt.Parameter, function.info.params.len);
        defer e.ctx.a.free(params);
        var roots: rt.Roots = .{};
        roots.push(e.ctx);
        defer roots.pop(e.ctx);
        for (function.info.params, params, 0..) |param, *value, i| {
            const type_name = param.type_name orelse "";
            value.* = .{
                .name = param.name,
                .optional = param.optional,
                .type_name = type_name,
                .default = if (param.default) |default| try e.expression(default) else typedDefault(type_name),
            };
            roots.parameters = params[0 .. i + 1];
        }
        e.site(node);
        return rt.makeClosure(e.ctx, function.code(), e.frame.env, params);
    }

    fn message(e: *Evaluator, node: *Node, msg: Node.Message, temp: *[3]Value) Flow!Value {
        temp[0] = if (msg.receiver) |recv| try e.expression(recv) else e.frame.self;
        if (msg.path) {
            const value = rt.getPath(temp[0], msg.name);
            return if (msg.query) .{ .boolean = rt.truth(value) } else value;
        }
        if (msg.receiver == null and msg.args == null and std.mem.eql(u8, msg.name, binder.self_name)) return e.frame.self;
        if (e.unit.bound.locals.get(node)) |local| {
            temp[1] = e.frame.env.get(local.depth, local.index);
            if (msg.args) |args| return e.invoke(node, temp[0], .{ .value = temp[1] }, args);
            return if (msg.query) .{ .boolean = rt.truth(temp[1]) } else temp[1];
        }
        e.site(node);
        if (msg.query) {
            const found = rt.hasMessage(e.ctx, temp[0], msg.name);
            if (msg.args == null) return .{ .boolean = found };
            if (!found) return .nil;
        }
        const implicit = msg.receiver == null;
        if (msg.args) |args| return e.invoke(node, temp[0], if (implicit) .{ .own = msg.name } else .{ .message = msg.name }, args);
        return if (implicit) rt.sendImplicit(e.ctx, temp[0], msg.name, null) else rt.send(e.ctx, temp[0], msg.name, null);
    }

    fn invoke(e: *Evaluator, node: *Node, receiver: Value, call: Call, nodes: []*Node) Flow!Value {
        const args = try e.ctx.a.alloc(rt.Argument, nodes.len);
        defer e.ctx.a.free(args);
        var roots: rt.Roots = .{};
        roots.push(e.ctx);
        defer roots.pop(e.ctx);
        for (nodes, args, 0..) |item, *arg, i| {
            arg.* = if (namedArg(item)) |named|
                .{ .name = syntax.bareName(named.target).?, .value = try e.expression(named.value) }
            else
                .{ .value = try e.expression(item) };
            roots.arguments = args[0 .. i + 1];
        }
        e.site(node);
        return switch (call) {
            .value => |value| rt.call(e.ctx, value, receiver, args),
            .message => |name| rt.send(e.ctx, receiver, name, args),
            .own => |name| rt.sendImplicit(e.ctx, receiver, name, args),
        };
    }

    fn target(e: *Evaluator, node: *Node, temp: *[2]Value) Flow!Target {
        return switch (node.data) {
            .name => |msg| blk: {
                const basic: Target = if (msg.path or msg.receiver != null) member: {
                    temp[0] = if (msg.receiver) |recv| try e.expression(recv) else e.frame.self;
                    break :member if (msg.path) .{ .path = msg.name } else .{ .member = msg.name };
                } else if (e.unit.bound.locals.get(node)) |local|
                    .{ .local = local }
                else
                    .{ .global = msg.name };
                if (!msg.path) if (msg.args) |args| {
                    temp[0] = try e.readTarget(basic, temp);
                    temp[1] = try e.expression(args[0]);
                    break :blk .index;
                };
                break :blk basic;
            },
            .index => |item| blk: {
                temp[0] = try e.expression(item.receiver);
                temp[1] = try e.expression(item.key);
                break :blk .index;
            },
            .invoke => |item| blk: {
                temp[0] = try e.expression(item.callee);
                temp[1] = try e.expression(item.args[0]);
                break :blk .index;
            },
            else => unreachable,
        };
    }

    fn readTarget(e: *Evaluator, dest: Target, temp: *const [2]Value) rt.Failure!Value {
        return switch (dest) {
            .local => |local| e.frame.env.get(local.depth, local.index),
            .global => |name| rt.send(e.ctx, e.ctx.lobby, name, null),
            .member => |name| rt.send(e.ctx, temp[0], name, null),
            .path => |name| rt.getPath(temp[0], name),
            .index => rt.at(e.ctx, temp[0], temp[1]),
        };
    }

    fn writeTarget(e: *Evaluator, dest: Target, temp: *const [2]Value, value: Value) rt.Failure!void {
        switch (dest) {
            .local => |local| e.frame.env.set(local.depth, local.index, value),
            .global => |name| try rt.define(e.ctx, e.ctx.lobby, name, value),
            .member => |name| try rt.define(e.ctx, temp[0], name, value),
            .path => |name| try rt.setPath(e.ctx, temp[0], name, value),
            .index => try rt.put(e.ctx, temp[0], temp[1], value, false),
        }
    }
};

fn typedDefault(name: []const u8) Value {
    if (std.mem.eql(u8, name, "N") or std.mem.eql(u8, name, "I")) return .{ .integer = 0 };
    if (std.mem.eql(u8, name, "S")) return .{ .string = "" };
    return .nil;
}

fn runtimeOp(kind: front.Kind) rt.Op {
    return switch (kind) {
        inline .plus, .minus, .star, .slash, .percent, .power, .not, .bitnot, .equal, .unequal, .lt, .le, .gt, .ge, .cmp, .left, .right, .bit_or, .caret, .amp => |tag| @field(rt.Op, @tagName(tag)),
        else => unreachable,
    };
}

fn compoundOperator(kind: front.Kind) rt.Op {
    return switch (kind) {
        .add_assign => .plus,
        .sub_assign => .minus,
        .mul_assign => .star,
        .div_assign => .slash,
        .rem_assign => .percent,
        else => unreachable,
    };
}
