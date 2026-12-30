//! Single source of truth for every binding decision (see plans/binding.md).
//!
//! The binder consumes a parsed unit plus its unit kind and produces the
//! decision maps both backends consume: `(*Node) → Local` for every name
//! resolved lexically, per-function slot counts and parameter metadata, and
//! the top-level local name table and export list of loaded units. Backends
//! make no binding judgments of their own; in particular the uppercase-initial
//! target classification lives here and nowhere else.

const std = @import("std");
const front = @import("frontend.zig");
const syntax = @import("syntax.zig");

const Allocator = std.mem.Allocator;
const Node = front.Node;

/// How a compilation unit binds names (plans/binding.md §2 and §6).
pub const UnitKind = enum {
    /// Main file / `-e`: classic source-order binding.
    program,
    /// `load "x"`: classic source-order binding in a fresh frame.
    bare_load,
    /// `"<src>" eval`: classic source-order binding, no caller locals.
    eval,
    /// `load "x" as y`: every scope pre-registers its assignment targets.
    /// A program with a top-level `export` does the same (plans/binding.md §2).
    cup,
    /// One entry of an interactive session: classic source-order binding in a
    /// root scope that already holds the names of the earlier entries.
    session,

    pub fn prebinds(kind: UnitKind) bool {
        return kind == .cup;
    }
};

/// A resolved binding: lexical distance to the owning scope and the slot
/// index within that scope's frame.
pub const Local = struct {
    depth: usize,
    index: usize,
};

/// Per-function binding result: the body node, its parameters in signature
/// order, the number of slots the scope needs (parameters first, then
/// bindings in registration order), and whether the function is a class
/// constructor (its result is discarded at runtime).
pub const FunctionInfo = struct {
    body: *Node,
    params: []const syntax.Parameter,
    slots: usize,
    constructor: bool,
};

/// The binding decisions for one compilation unit.
pub const BoundUnit = struct {
    path: []const u8,
    kind: UnitKind,
    root: FunctionInfo,
    /// Decisions for every name node resolved lexically (reads and write
    /// targets), keyed by node.
    locals: std.AutoHashMapUnmanaged(*const Node, Local) = .empty,
    /// Per-function results, keyed by the closure/constructor node.
    functions: std.AutoHashMapUnmanaged(*const Node, FunctionInfo) = .empty,
    /// Top-level local name -> slot index (populated for `.cup` and
    /// `.bare_load` units, empty otherwise).
    top_locals: std.StringHashMapUnmanaged(usize) = .empty,
    /// Names listed by the unit's top-level `export` statements, unioned in
    /// first-appearance order; null when the unit has no `export`.
    exports: ?[]const []const u8 = null,
    /// Every scope pre-registers its assignment targets: a cup, or a program
    /// with a top-level `export`.
    prebinds: bool,
    /// Bare reads of `Main`, turned into a constant once the whole unit is
    /// bound, unless the unit assigns `Main` itself.
    main_reads: std.ArrayList(*Node) = .empty,
    assigns_main: bool = false,
    /// A session entry assigns the session's `it`.
    assigns_it: bool = false,

    pub fn deinit(unit: *BoundUnit, a: Allocator) void {
        unit.locals.deinit(a);
        unit.functions.deinit(a);
        unit.top_locals.deinit(a);
        unit.main_reads.deinit(a);
        if (unit.exports) |names| a.free(names);
    }
};

/// What check mode recorded for a module it already bound: the unit kind of
/// its first literal load (plans/binding.md §8) and the names it exports.
pub const CheckedModule = struct { kind: UnitKind, exports: []const []const u8 };

/// The name of the receiver inside a method.
pub const self_name = "self";

/// What only `grappa check` reports: `recv message name` with a local `name`,
/// where `message(name)` was most likely meant, or, when `unanswered`, a
/// message `name` that nothing defines.
pub const Warning = struct {
    path: []const u8,
    loc: front.Location,
    name: []const u8,
    message: []const u8 = "",
    /// The receiver of the command words this was read from, if any.
    command: ?*const Node,
    unanswered: bool = false,
    /// Sent with no receiver, to a literal or to `self`, so never to a CLI.
    never_cli: bool = false,
    /// The known name closest to an unanswered one.
    near: ?[]const u8 = null,
};

/// State for validating literal `eval`/`load` sub-units in check mode. It
/// carries the loader used to resolve `load` arguments plus the recursion
/// guards (eval depth, active module stack, already-checked modules).
pub const LiteralChecker = struct {
    loader: front.Loader,
    /// Whether a name is a runtime builtin, which is never reported.
    builtin: *const fn ([]const u8) bool = noBuiltin,
    eval_depth: usize = 0,
    active_modules: [32][]const u8 = undefined,
    module_depth: usize = 0,
    checked_modules: std.StringHashMapUnmanaged(CheckedModule) = .empty,
    // Candidate warnings, and what every checked unit says about names, so
    // that `warnings` can drop the doubtful ones once all units are bound.
    candidates: std.ArrayList(Warning) = .empty,
    /// Names defined as fields or methods.
    members: std.StringHashMapUnmanaged(void) = .empty,
    /// Methods defined with parameters.
    methods: std.StringHashMapUnmanaged(void) = .empty,
    /// Names assigned from `shell`, `CLI` or another of these.
    clis: std.StringHashMapUnmanaged(void) = .empty,
    /// The names every program starts with. Without them nothing is called
    /// unanswered.
    predefined: ?[]const []const []const u8 = null,
    /// Every name the checked units assign, take as a parameter, `def`, list in
    /// a mixin's `requires` or load as.
    assigned: std.StringHashMapUnmanaged(void) = .empty,
    /// The words of the Zig sources of the loaded cups. Any may be a name the
    /// cup defines, so none is reported, and none is suggested.
    heard: std.StringHashMapUnmanaged(void) = .empty,
    /// Some definitions cannot be seen, so no name can be called unanswered.
    blind: bool = false,
    /// Some unit mentions `shell`, `CLI` or `systemCLI`.
    mentions_cli: bool = false,

    /// The warnings to report, in the order the source was bound. A local is
    /// reported only after a message known to take an argument. Words after a
    /// CLI receiver are program arguments, and the binder cannot know which
    /// receivers are CLIs, so command words also need a receiver that does not
    /// come from `shell` or `CLI`, and where a unit mentions a CLI an
    /// unanswered name is reported only if it cannot be sent to one.
    pub fn warnings(checker: *const LiteralChecker, a: Allocator) Allocator.Error![]const Warning {
        var known: std.StringHashMapUnmanaged(void) = .empty;
        defer known.deinit(a);
        // A `doesNotUnderstand` may answer any name.
        const judging = checker.predefined != null and !checker.blind and !checker.assigned.contains("doesNotUnderstand");
        if (judging) {
            for (checker.predefined.?) |names| for (names) |name| try known.put(a, name, {});
            var it = checker.assigned.keyIterator();
            while (it.next()) |name| try known.put(a, name.*, {});
            try known.put(a, self_name, {});
            try known.put(a, "Main", {});
        }
        // Command words are read twice, which can note one place twice.
        const Place = struct { name: usize, line: usize, column: usize };
        var reported: std.AutoHashMapUnmanaged(Place, void) = .empty;
        defer reported.deinit(a);
        var kept: std.ArrayList(Warning) = .empty;
        for (checker.candidates.items) |item| {
            if (item.unanswered) {
                if (!judging or known.contains(item.name) or checker.heard.contains(item.name)) continue;
                // Words after a literal are messages, whatever else the program runs.
                const never_cli = if (item.command) |receiver| isLiteral(receiver) else item.never_cli;
                if (checker.mentions_cli and !never_cli) continue;
                const place: Place = .{ .name = @intFromPtr(item.name.ptr), .line = item.loc.line, .column = item.loc.column };
                if ((try reported.getOrPut(a, place)).found_existing) continue;
                var warning = item;
                warning.near = try nearest(a, item.name, &known);
                try kept.append(a, warning);
                continue;
            }
            if (checker.members.contains(item.name)) continue;
            if (!argument_builtins.has(item.message) and !checker.methods.contains(item.message)) continue;
            if (item.command) |receiver| if (checker.isCli(receiver)) continue;
            try kept.append(a, item);
        }
        return kept.toOwnedSlice(a);
    }

    /// Whether any step of a receiver chain is `shell`, `CLI` or a name
    /// assigned from one of them.
    fn isCli(checker: *const LiteralChecker, node: *const Node) bool {
        var cursor = node;
        while (true) switch (cursor.data) {
            .name => |msg| {
                if (std.mem.eql(u8, msg.name, "shell") or std.mem.eql(u8, msg.name, "CLI") or checker.clis.contains(msg.name)) return true;
                cursor = msg.receiver orelse return false;
            },
            .invoke => |item| cursor = item.callee,
            .command_send => |item| cursor = item.receiver,
            else => return false,
        };
    }

    fn noBuiltin(_: []const u8) bool {
        return false;
    }

    pub fn isLoading(checker: *const LiteralChecker, path: []const u8) bool {
        for (checker.active_modules[0..checker.module_depth]) |active| {
            if (std.mem.eql(u8, path, active)) return true;
        }
        return false;
    }
};

fn isLiteral(node: *const Node) bool {
    return switch (node.data) {
        .string, .integer, .decimal, .tuple => true,
        else => false,
    };
}

/// The known name closest to `name`: at most one edit away from a name of up
/// to four bytes and two from a longer one, the first by bytes among equals.
fn nearest(a: Allocator, name: []const u8, known: *const std.StringHashMapUnmanaged(void)) Allocator.Error!?[]const u8 {
    const limit: usize = if (name.len <= 4) 1 else 2;
    var best: ?[]const u8 = null;
    var best_distance = limit + 1;
    var it = known.keyIterator();
    while (it.next()) |entry| {
        const other = entry.*;
        if (@max(name.len, other.len) - @min(name.len, other.len) > limit) continue;
        const distance = try editDistance(a, name, other);
        if (distance > best_distance or distance > limit) continue;
        if (distance == best_distance and std.mem.order(u8, other, best.?) != .lt) continue;
        best = other;
        best_distance = distance;
    }
    return best;
}

/// Insertions, deletions, replacements and swaps of neighbouring bytes, each
/// costing one.
fn editDistance(a: Allocator, x: []const u8, y: []const u8) Allocator.Error!usize {
    const width = y.len + 1;
    const table = try a.alloc(usize, (x.len + 1) * width);
    defer a.free(table);
    for (0..x.len + 1) |i| for (0..width) |j| {
        table[i * width + j] = if (i == 0) j else if (j == 0) i else blk: {
            const replaced = table[(i - 1) * width + j - 1] + @intFromBool(x[i - 1] != y[j - 1]);
            var cost = @min(replaced, table[(i - 1) * width + j] + 1, table[i * width + j - 1] + 1);
            if (i > 1 and j > 1 and x[i - 1] == y[j - 2] and x[i - 2] == y[j - 1])
                cost = @min(cost, table[(i - 2) * width + j - 2] + 1);
            break :blk cost;
        };
    };
    return table[table.len - 1];
}

const argument_builtins = std.StaticStringMap(void).initComptime(.{
    .{"at"},     .{"put"},     .{"push"},   .{"append"}, .{"remove"}, .{"delete"},
    .{"slice"},  .{"join"},    .{"each"},   .{"map"},    .{"filter"}, .{"is"},
    .{"kind?"},  .{"isa?"},    .{"def"},    .{"on"},     .{"step"},   .{"to"},
    .{"extend"}, .{"write"},   .{"encode"}, .{"decode"}, .{"pipe"},   .{"raise"},
    .{"open"},   .{"resolve"}, .{"pour"},
});

/// Bind one compilation unit: walk the AST, record every binding decision
/// into the returned `BoundUnit`, and report binding diagnostics through
/// `diagnostic` (message plus the unit path as source).
pub fn bind(
    a: Allocator,
    path: []const u8,
    tree: *Node,
    kind: UnitKind,
    diagnostic: *front.Diagnostic,
    literal_checker: ?*LiteralChecker,
) front.Error!BoundUnit {
    var unit: BoundUnit = .{ .path = path, .kind = kind, .root = undefined, .prebinds = kind.prebinds() };
    errdefer unit.deinit(a);
    if (kind == .program) {
        // A throwaway pre-binding walk of the top-level scope finds `export`.
        var probe: Binder = .{ .a = a, .path = path, .kind = kind, .checker = null, .unit = &unit, .parent = null, .diagnostic = diagnostic };
        defer probe.locals.deinit(a);
        try probe.prebind(tree);
        unit.prebinds = probe.exporting;
    }
    unit.root = try bindScope(a, path, kind, literal_checker, &unit, null, tree, &.{}, false, &.{}, diagnostic);
    // `Main` is a constant of the unit kind: true only for the unit that was
    // run directly. Rewriting the node leaves both backends unchanged.
    if (!unit.assigns_main) for (unit.main_reads.items) |node| {
        node.data = .{ .boolean = kind == .program };
    };
    return unit;
}

/// Bind one session entry. `names` are the root scope's names in slot order;
/// the new table comes back in `top_locals`, only if the entry binds.
pub fn bindEntry(
    a: Allocator,
    path: []const u8,
    tree: *Node,
    names: []const []const u8,
    assigns_main: bool,
    diagnostic: *front.Diagnostic,
) front.Error!BoundUnit {
    var unit: BoundUnit = .{ .path = path, .kind = .session, .root = undefined, .prebinds = false, .assigns_main = assigns_main };
    errdefer unit.deinit(a);
    unit.root = try bindScope(a, path, .session, null, &unit, null, tree, &.{}, false, names, diagnostic);
    if (!unit.assigns_main) for (unit.main_reads.items) |node| {
        node.data = .{ .boolean = true };
    };
    return unit;
}

/// Bind one scope: parameters first in signature order, then (for
/// pre-binding units) a pure pre-binding walk that registers every assignment target
/// the scope would create, then the classic walk in source order. When the
/// root scope finishes, its name table is copied into `unit.top_locals`
/// for unit kinds that retain it.
fn bindScope(
    a: Allocator,
    path: []const u8,
    kind: UnitKind,
    literal_checker: ?*LiteralChecker,
    unit: *BoundUnit,
    parent: ?*Binder,
    body: *Node,
    params: []const syntax.Parameter,
    constructor: bool,
    seed: []const []const u8,
    diagnostic: *front.Diagnostic,
) front.Error!FunctionInfo {
    var binder: Binder = .{
        .a = a,
        .path = path,
        .kind = kind,
        .checker = literal_checker,
        .unit = unit,
        .parent = parent,
        .diagnostic = diagnostic,
    };
    defer binder.locals.deinit(a);
    for (seed, 0..) |name, i| try binder.locals.put(a, name, i);
    for (params, 0..) |param, i| {
        if (Binder.isMain(param.name)) unit.assigns_main = true;
        try binder.locals.put(a, param.name, i);
    }
    if (unit.prebinds) try binder.prebind(body);
    try binder.visit(body);
    if (parent == null) switch (kind) {
        .cup, .bare_load, .session => {
            var it = binder.locals.iterator();
            while (it.next()) |entry| try unit.top_locals.put(a, entry.key_ptr.*, entry.value_ptr.*);
        },
        .program, .eval => {},
    };
    return .{ .body = body, .params = params, .slots = binder.locals.count(), .constructor = constructor };
}

const Binder = struct {
    a: Allocator,
    path: []const u8,
    kind: UnitKind,
    checker: ?*LiteralChecker,
    parent: ?*Binder,
    unit: *BoundUnit,
    diagnostic: *front.Diagnostic,
    locals: std.StringHashMapUnmanaged(usize) = .empty,
    loops: usize = 0,
    /// Set by `prebind` when the scope holds an `export` statement.
    exporting: bool = false,
    /// While visiting the message reading of command words: the receiver of
    /// the outermost words, and the node that `.command_receiver` stands for.
    command: ?*const Node = null,
    slot: ?*const Node = null,
    depth: usize = 0,

    fn fail(b: *Binder, node: *Node, message: []const u8) front.Error {
        b.diagnostic.* = .{ .loc = node.loc, .message = message, .source = b.path };
        return error.Syntax;
    }

    fn resolve(b: *Binder, name: []const u8) ?Local {
        var scope: ?*Binder = b;
        var depth: usize = 0;
        while (scope) |current| : ({
            scope = current.parent;
            depth += 1;
        }) {
            if (current.locals.get(name)) |index| return .{ .depth = depth, .index = index };
        }
        return null;
    }

    fn scopeAt(b: *Binder, depth: usize) *Binder {
        var scope = b;
        for (0..depth) |_| scope = scope.parent.?;
        return scope;
    }

    fn visit(b: *Binder, node: *Node) front.Error!void {
        if (b.depth == 512) return b.fail(node, "expression nesting is too deep");
        b.depth += 1;
        defer b.depth -= 1;
        switch (node.data) {
            .nil, .boolean, .integer, .decimal, .string => {},
            .sequence => |nodes| for (nodes) |item| try b.visit(item),
            .tuple, .licks => |nodes| for (nodes) |item| {
                if (tableEntry(item)) |entry| {
                    if (syntax.bareName(entry.target) == null) try b.visit(entry.target);
                    try b.visit(entry.value);
                } else try b.visit(item);
            },
            .lick => |item| {
                try b.visit(item.name);
                if (item.attributes) |attrs| try b.visit(attrs);
                if (item.inner) |inner| try b.visit(inner);
            },
            .name => |msg| {
                if (msg.receiver) |recv| try b.visit(recv);
                const local = if (msg.receiver == null and !msg.path) b.resolve(msg.name) else null;
                if (local) |binding| try b.unit.locals.put(b.a, node, binding);
                // Before the arguments, so that warnings keep source order.
                if (b.checker) |checker| try b.noteName(checker, node, msg, local != null);
                if (msg.args) |args| try b.arguments(args);
                if (syntax.bareName(node)) |name| if (isMain(name)) try b.unit.main_reads.append(b.a, node);
                if (b.checker) |checker| try b.noteMessage(checker, node, msg);
                if (local == null) if (b.checker) |checker| try b.checkLiteral(checker, node, msg);
            },
            .command_send => |item| {
                try b.visit(item.receiver);
                if (item.ordinary) |ordinary| {
                    const command = b.command;
                    const slot = b.slot;
                    b.command = command orelse item.receiver;
                    b.slot = item.receiver;
                    defer {
                        b.command = command;
                        b.slot = slot;
                    }
                    try b.visit(ordinary);
                }
            },
            .command_receiver => {},
            .index => |item| {
                try b.visit(item.receiver);
                try b.visit(item.key);
            },
            .invoke => |item| {
                try b.visit(item.callee);
                try b.arguments(item.args);
            },
            .unary => |item| try b.visit(syntax.operatorOperand(item.operand)),
            .binary => |item| {
                if (item.op == .logical_and or item.op == .logical_or) {
                    try b.visit(item.a);
                    try b.visit(item.b);
                } else {
                    try b.visit(syntax.operatorOperand(item.a));
                    try b.visit(syntax.operatorOperand(item.b));
                }
            },
            .catch_expr => |item| {
                try b.visit(syntax.operatorOperand(item.operand));
                try b.visit(syntax.operatorOperand(item.handler));
            },
            .pipeline => |item| {
                try b.visit(item.source);
                for (item.stages) |stage| if (stage.argument) |arg| try b.visit(arg);
            },
            .assign => |item| {
                try b.target(item.target, true);
                try b.visit(item.value);
                if (b.checker) |checker| try b.noteAssignment(checker, item.target, item.value);
            },
            .increment => |item| {
                try b.target(item.target, false);
                if (b.checker) |checker| if (item.target.data == .name) try checker.assigned.put(b.a, item.target.data.name.name, {});
            },
            .function => try b.closure(node, false),
            .class => |item| {
                if (item.parent) |parent| try b.visit(parent);
                if (item.constructor) |ctor| try b.closure(ctor, true);
            },
            .conditional => |item| {
                if (item.initial) |initial| try b.visit(initial);
                try b.visit(item.condition);
                try b.visit(item.yes);
                if (item.no) |otherwise| try b.visit(otherwise);
            },
            .loop => |item| {
                if (item.condition) |cond| try b.visit(cond);
                b.loops += 1;
                defer b.loops -= 1;
                try b.visit(item.body);
            },
            .return_ => |item| try b.visit(item),
            .break_, .continue_ => if (b.loops == 0) return b.fail(node, "loop control outside a loop"),
            .load_as => |item| {
                // The alias binds like a bare assignment target and the
                // decision hangs on this node; the path literal is checked
                // like a bare `load`, binding the sub-unit as a cup.
                try b.targetName(node, item.alias, true);
                if (b.checker) |checker| try checker.assigned.put(b.a, item.alias, {});
                if (b.checker) |checker| try b.checkLoad(checker, node, item.path.data.string, .cup);
            },
            .@"export" => |names| {
                switch (b.kind) {
                    .eval => return b.fail(node, "export is only valid in a loaded file/cup"),
                    // A program publishes nothing, so its list is inert.
                    .program, .bare_load, .cup, .session => {},
                }
                if (b.parent != null) return b.fail(node, "export must be a top-level statement");
                try recordExports(b.unit, b.a, names);
            },
        }
    }

    /// Add an `export` list to the unit's exports: a union that keeps
    /// first-appearance order and owns its storage (`deinit` frees it).
    fn recordExports(unit: *BoundUnit, a: Allocator, names: []const []const u8) Allocator.Error!void {
        var merged: std.ArrayList([]const u8) = .empty;
        for (unit.exports orelse &.{}) |name| try merged.append(a, name);
        for (names) |name| {
            var known = false;
            for (merged.items) |existing| if (std.mem.eql(u8, existing, name)) {
                known = true;
                break;
            };
            if (!known) try merged.append(a, name);
        }
        const exports = try merged.toOwnedSlice(a);
        if (unit.exports) |previous| a.free(previous);
        unit.exports = exports;
    }

    /// Record what a name says about CLIs, about definitions that check cannot
    /// see and about mixin requirements, and the name itself as a message that
    /// may be unanswered. A `local` name is none.
    fn noteName(b: *Binder, checker: *LiteralChecker, node: *Node, msg: Node.Message, local: bool) Allocator.Error!void {
        for ([_][]const u8{ "shell", "CLI", "systemCLI" }) |name| {
            if (std.mem.eql(u8, msg.name, name)) checker.mentions_cli = true;
        }
        if (local) return;
        if (msg.args) |args| {
            const literal = args.len == 1 and args[0].data == .string;
            // Only the bare `load` of a literal is followed.
            if (std.mem.eql(u8, msg.name, "load") and !(msg.receiver == null and literal)) checker.blind = true;
            if (std.mem.eql(u8, msg.name, "def") and args.len != 0 and args[0].data != .string) checker.blind = true;
            if (std.mem.eql(u8, msg.name, "Mixin")) try b.noteRequires(checker, args);
        }
        // Only `"source" eval` is followed.
        if (std.mem.eql(u8, msg.name, "eval")) {
            const given = if (msg.args) |args| args.len != 0 else false;
            if (given or (msg.receiver != null and msg.receiver.?.data != .string)) checker.blind = true;
        }
        if (msg.path or msg.query or isMain(msg.name)) return;
        const never_cli = if (msg.receiver) |receiver| isLiteral(receiver) or switch (receiver.data) {
            .name => |from| from.receiver == null and from.args == null and !from.path and std.mem.eql(u8, from.name, self_name),
            else => false,
        } else true;
        try checker.candidates.append(b.a, .{ .path = b.path, .loc = node.loc, .name = msg.name, .command = b.command, .unanswered = true, .never_cli = never_cli });
    }

    /// The literal names of `Mixin(requires=(...))` or `Mixin((...))`.
    fn noteRequires(b: *Binder, checker: *LiteralChecker, args: []const *Node) Allocator.Error!void {
        for (args, 0..) |arg, i| {
            const value = if (namedArg(arg)) |assign| blk: {
                const key = syntax.bareName(assign.target) orelse continue;
                if (!std.mem.eql(u8, key, "requires")) continue;
                break :blk assign.value;
            } else if (i == 0) arg else continue;
            switch (value.data) {
                .string => |name| try checker.assigned.put(b.a, name, {}),
                .tuple => |items| for (items) |item| {
                    if (item.data == .string) try checker.assigned.put(b.a, item.data.string, {});
                },
                else => {},
            }
        }
    }

    /// Record `a message name` with a local `name` as a candidate warning,
    /// and `def("name", …)` as a member definition.
    fn noteMessage(b: *Binder, checker: *LiteralChecker, node: *Node, msg: Node.Message) Allocator.Error!void {
        if (std.mem.eql(u8, msg.name, "def")) if (msg.args) |args| {
            if (args.len != 0 and args[0].data == .string) {
                try checker.members.put(b.a, args[0].data.string, {});
                try checker.assigned.put(b.a, args[0].data.string, {});
            }
        };
        var receiver: *const Node = msg.receiver orelse return;
        if (receiver.data == .command_receiver) receiver = b.slot orelse return;
        if (msg.args != null or msg.path or msg.query or receiver.data != .name) return;
        const previous = receiver.data.name;
        if (previous.receiver == null or previous.args != null or previous.path or previous.query) return;
        if (b.resolve(msg.name) == null or checker.builtin(msg.name)) return;
        try checker.candidates.append(b.a, .{ .path = b.path, .loc = node.loc, .name = msg.name, .message = previous.name, .command = b.command });
    }

    /// Record the member a target defines, or that the name now holds a CLI.
    fn noteAssignment(b: *Binder, checker: *LiteralChecker, dest: *const Node, value: *const Node) Allocator.Error!void {
        if (dest.data != .name) return;
        const msg = dest.data.name;
        if (checker.isCli(value)) try checker.clis.put(b.a, msg.name, {});
        try checker.assigned.put(b.a, msg.name, {});
        if (msg.receiver == null and !msg.path) return;
        try checker.members.put(b.a, msg.name, {});
        if (value.data == .function and value.data.function.params.len != 0) try checker.methods.put(b.a, msg.name, {});
    }

    fn arguments(b: *Binder, nodes: []*Node) front.Error!void {
        for (nodes) |node| {
            if (namedArg(node)) |assign| {
                if (syntax.bareName(assign.target) == null) return b.fail(node, "expected a named argument");
                try b.visit(assign.value);
            } else try b.visit(node);
        }
    }

    fn isMain(name: []const u8) bool {
        return std.mem.eql(u8, name, "Main");
    }

    fn isGlobalName(name: []const u8) bool {
        return name.len != 0 and std.ascii.isUpper(name[0]);
    }

    /// The single classification of assignment targets (plans/binding.md §3):
    /// an existing binding in any enclosing scope wins, uppercase-initial
    /// names are globals, and lowercase names are created only in a create
    /// context with no key (an increment or indexed write to an unbound
    /// lowercase name is a bind-time diagnostic).
    fn target(b: *Binder, node: *Node, create: bool) front.Error!void {
        switch (node.data) {
            .name => |msg| {
                if (msg.receiver) |receiver| {
                    try b.visit(receiver);
                } else if (!msg.path) try b.targetName(node, msg.name, create and msg.args == null);
                if (!msg.path) if (msg.args) |args| {
                    if (args.len != 1) return b.fail(node, "indexed assignment requires one key");
                    try b.visit(args[0]);
                };
            },
            .index => |item| {
                try b.visit(item.receiver);
                try b.visit(item.key);
            },
            .invoke => |item| {
                if (item.args.len != 1) return b.fail(node, "indexed assignment requires one key");
                try b.visit(item.callee);
                try b.visit(item.args[0]);
            },
            else => return b.fail(node, "invalid assignment target"),
        }
    }

    /// The classification of one bare name used as a create target, shared
    /// by assignment targets and the `load "x" as y` alias: an existing
    /// binding in the scope chain wins, uppercase-initial names are globals,
    /// and a lowercase name takes a new slot in the current scope.
    fn targetName(b: *Binder, node: *Node, name: []const u8, create: bool) front.Error!void {
        if (isMain(name)) b.unit.assigns_main = true;
        if (b.resolve(name)) |local| {
            if (b.unit.kind == .session and std.mem.eql(u8, name, "it") and b.scopeAt(local.depth).parent == null) b.unit.assigns_it = true;
            try b.unit.locals.put(b.a, node, local);
        } else if (!isGlobalName(name)) {
            if (!create) return b.fail(node, "unknown assignment target");
            const index = b.locals.count();
            try b.locals.put(b.a, name, index);
            try b.unit.locals.put(b.a, node, .{ .depth = 0, .index = index });
        }
    }

    fn closure(b: *Binder, node: *Node, constructor: bool) front.Error!void {
        const item = node.data.function;
        const params = try syntax.signature(b.a, b.path, b.diagnostic, item.params);
        if (b.checker) |checker| for (params) |param| try checker.assigned.put(b.a, param.name, {});
        const info = try bindScope(b.a, b.path, b.kind, b.checker, b.unit, b, item.body, params, constructor, &.{}, b.diagnostic);
        for (params) |param| if (param.default) |default| try b.visit(default);
        try b.unit.functions.put(b.a, node, info);
    }

    fn checkLiteral(b: *Binder, checker: *LiteralChecker, node: *Node, msg: Node.Message) front.Error!void {
        if (msg.path or msg.query) return;
        if (msg.receiver) |receiver| {
            if (receiver.data != .string or !std.mem.eql(u8, msg.name, "eval") or (msg.args != null and msg.args.?.len != 0)) return;
            if (checker.eval_depth == 32) return b.fail(node, "literal eval nesting is too deep");
            checker.eval_depth += 1;
            defer checker.eval_depth -= 1;
            const eval_path = try std.mem.concat(b.a, u8, &.{ b.path, " (eval)" });
            const tree = front.parse(b.a, receiver.data.string, b.diagnostic) catch |err| {
                b.diagnostic.source = eval_path;
                return err;
            };
            var sub = try bind(b.a, eval_path, tree, .eval, b.diagnostic, checker);
            sub.deinit(b.a);
        } else if (std.mem.eql(u8, msg.name, "load")) {
            const args = msg.args orelse return;
            if (args.len != 1 or args[0].data != .string) return;
            try b.checkLoad(checker, node, args[0].data.string, .bare_load);
        }
    }

    /// Validate a literal load in check mode: resolve the path relative to
    /// this unit, guard against cycles and runaway nesting, and bind the
    /// loaded source as its own unit of `kind` (a bare load is classic, a
    /// `load "x" as y` sub-unit is a cup). A module is bound once.
    fn checkLoad(b: *Binder, checker: *LiteralChecker, node: *Node, name: []const u8, kind: UnitKind) front.Error!void {
        var behind: ?front.Source = null;
        if (checker.loader.cup) |cup| {
            if (try cup(checker.loader.context, b.a, b.path, name)) |cup_path| {
                if (checker.checked_modules.contains(cup_path)) return;
                behind = try b.lookBehind(checker, name, cup_path);
                if (behind) |source| {
                    // A source that leads back to its own library is no cycle
                    // of the program's.
                    if (checker.isLoading(source.path) or std.mem.eql(u8, source.path, b.path)) return;
                } else {
                    // A compiled cup is opaque: record it as checked with no
                    // exports, since there is no source to bind-validate.
                    const exports = try b.a.dupe([]const u8, &.{});
                    try checker.checked_modules.put(b.a, cup_path, .{ .kind = kind, .exports = exports });
                    return;
                }
            }
        }
        const source = behind orelse (try checker.loader.load(checker.loader.context, b.a, b.path, name)) orelse {
            // A Zig cup has words only, never a source to bind.
            _ = try b.lookBehind(checker, name, null);
            return;
        };
        if (checker.checked_modules.contains(source.path)) return;
        if (checker.isLoading(source.path)) return b.fail(node, "cyclic literal load");
        if (checker.module_depth == checker.active_modules.len) return b.fail(node, "literal load nesting is too deep");
        const noted = checker.candidates.items.len;
        b.checkSource(checker, source, kind) catch |err| {
            // The program runs the library, so a broken source behind it is
            // no error of the program's: its names just cannot be seen.
            if (behind == null or err != error.Syntax) return err;
            b.diagnostic.* = .{};
            checker.candidates.shrinkRetainingCapacity(noted);
            checker.blind = true;
            try checker.checked_modules.put(b.a, source.path, .{ .kind = .cup, .exports = try b.a.dupe([]const u8, &.{}) });
        };
    }

    /// Bind a loaded source as a unit of its own.
    fn checkSource(b: *Binder, checker: *LiteralChecker, source: front.Source, kind: UnitKind) front.Error!void {
        checker.active_modules[checker.module_depth] = source.path;
        checker.module_depth += 1;
        defer checker.module_depth -= 1;
        const tree = front.parse(b.a, source.text, b.diagnostic) catch |err| {
            b.diagnostic.source = source.path;
            return err;
        };
        const unit_kind: UnitKind = if (source.cup) .cup else kind;
        var sub = try bind(b.a, source.path, tree, unit_kind, b.diagnostic, checker);
        defer sub.deinit(b.a);
        // The export names are slices of the module source; only the list itself is the sub-unit's.
        const exports = try b.a.dupe([]const u8, sub.exports orelse &.{});
        try checker.checked_modules.put(b.a, source.path, .{ .kind = unit_kind, .exports = exports });
    }

    /// The Grappa source of a cup that `load` does not read, if there is one.
    /// Otherwise the words of its Zig sources are heard, or, with none to
    /// read, the run is blind.
    fn lookBehind(b: *Binder, checker: *LiteralChecker, name: []const u8, cup_path: ?[]const u8) front.Error!?front.Source {
        const behind = checker.loader.behind orelse {
            checker.blind = true;
            return null;
        };
        switch (try behind(checker.loader.context, b.a, b.path, name, cup_path)) {
            .unseen => checker.blind = true,
            .grappa => |source| return source,
            .zig => |texts| for (texts) |text| try hear(b.a, checker, text),
        }
        return null;
    }

    /// Every run of ASCII letters, digits and `_` that starts with no digit.
    fn hear(a: Allocator, checker: *LiteralChecker, text: []const u8) Allocator.Error!void {
        var start: usize = 0;
        for (0..text.len + 1) |i| {
            if (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) continue;
            if (i > start and !std.ascii.isDigit(text[start])) try checker.heard.put(a, text[start..i], {});
            start = i + 1;
        }
    }

    // Cup pre-binding: a pure collection walk that registers every
    // assignment target the scope would create, in AST order, so binding is
    // order-independent within a cup scope. It descends into everything
    // except nested function bodies and class constructors (each nested
    // scope runs its own pre-binding when bound) and never diagnoses: the
    // classic walk that follows reports the same errors unchanged.

    fn prebind(b: *Binder, node: *Node) front.Error!void {
        if (b.depth == 512) return b.fail(node, "expression nesting is too deep");
        b.depth += 1;
        defer b.depth -= 1;
        switch (node.data) {
            .nil, .boolean, .integer, .decimal, .string, .command_receiver => {},
            .@"export" => b.exporting = true,
            .sequence => |nodes| for (nodes) |item| try b.prebind(item),
            .tuple, .licks => |nodes| for (nodes) |item| {
                if (tableEntry(item)) |entry| {
                    if (syntax.bareName(entry.target) == null) try b.prebind(entry.target);
                    try b.prebind(entry.value);
                } else try b.prebind(item);
            },
            .lick => |item| {
                try b.prebind(item.name);
                if (item.attributes) |attrs| try b.prebind(attrs);
                if (item.inner) |inner| try b.prebind(inner);
            },
            .name => |msg| {
                if (msg.receiver) |recv| try b.prebind(recv);
                if (msg.args) |args| try b.prebindArguments(args);
            },
            .command_send => |item| {
                try b.prebind(item.receiver);
                if (item.ordinary) |ordinary| try b.prebind(ordinary);
            },
            .index => |item| {
                try b.prebind(item.receiver);
                try b.prebind(item.key);
            },
            .invoke => |item| {
                try b.prebind(item.callee);
                try b.prebindArguments(item.args);
            },
            .unary => |item| try b.prebind(syntax.operatorOperand(item.operand)),
            .binary => |item| {
                if (item.op == .logical_and or item.op == .logical_or) {
                    try b.prebind(item.a);
                    try b.prebind(item.b);
                } else {
                    try b.prebind(syntax.operatorOperand(item.a));
                    try b.prebind(syntax.operatorOperand(item.b));
                }
            },
            .catch_expr => |item| {
                try b.prebind(syntax.operatorOperand(item.operand));
                try b.prebind(syntax.operatorOperand(item.handler));
            },
            .pipeline => |item| {
                try b.prebind(item.source);
                for (item.stages) |stage| if (stage.argument) |arg| try b.prebind(arg);
            },
            .assign => |item| {
                try b.prebindTarget(item.target, true);
                try b.prebind(item.value);
            },
            .increment => |item| try b.prebindTarget(item.target, false),
            .function => {},
            .class => |item| if (item.parent) |parent| try b.prebind(parent),
            .conditional => |item| {
                if (item.initial) |initial| try b.prebind(initial);
                try b.prebind(item.condition);
                try b.prebind(item.yes);
                if (item.no) |otherwise| try b.prebind(otherwise);
            },
            .loop => |item| {
                if (item.condition) |cond| try b.prebind(cond);
                try b.prebind(item.body);
            },
            .return_ => |inner| try b.prebind(inner),
            .break_, .continue_ => {},
            // The alias is a create target of this scope; the path literal
            // holds nothing to collect.
            .load_as => |item| try b.prebindName(item.alias),
        }
    }

    fn prebindArguments(b: *Binder, nodes: []*Node) front.Error!void {
        for (nodes) |node| {
            if (namedArg(node)) |assign| try b.prebind(assign.value) else try b.prebind(node);
        }
    }

    fn prebindTarget(b: *Binder, node: *Node, create: bool) front.Error!void {
        switch (node.data) {
            .name => |msg| {
                if (msg.receiver) |receiver| try b.prebind(receiver);
                if (create and msg.receiver == null and !msg.path and msg.args == null) try b.prebindName(msg.name);
                if (!msg.path) if (msg.args) |args| for (args) |key| try b.prebind(key);
            },
            .index => |item| {
                try b.prebind(item.receiver);
                try b.prebind(item.key);
            },
            .invoke => |item| {
                try b.prebind(item.callee);
                for (item.args) |key| try b.prebind(key);
            },
            else => {},
        }
    }

    /// Register a name the scope will create unless a binding already
    /// covers it or it is a global.
    fn prebindName(b: *Binder, name: []const u8) front.Error!void {
        if (b.resolve(name) == null and !isGlobalName(name)) {
            const index = b.locals.count();
            try b.locals.put(b.a, name, index);
        }
    }
};

pub const Assignment = @FieldType(@FieldType(Node, "data"), "assign");

pub fn tableEntry(node: *Node) ?Assignment {
    if (node.data != .assign) return null;
    const assign = node.data.assign;
    return if (assign.op == .assign or assign.op == .default) assign else null;
}

pub fn namedArg(node: *Node) ?Assignment {
    return if (node.data == .assign and node.data.assign.op == .assign) node.data.assign else null;
}

const testing = std.testing;

fn bindText(
    a: Allocator,
    source: []const u8,
    kind: UnitKind,
    diagnostic: *front.Diagnostic,
) front.Error!BoundUnit {
    const tree = try front.parse(a, source, diagnostic);
    return bind(a, "test.pn", tree, kind, diagnostic, null);
}

fn bindChecked(
    a: Allocator,
    source: []const u8,
    kind: UnitKind,
    diagnostic: *front.Diagnostic,
    checker: *LiteralChecker,
) front.Error!BoundUnit {
    const tree = try front.parse(a, source, diagnostic);
    return bind(a, "test.pn", tree, kind, diagnostic, checker);
}

/// True when `part` points into `whole`: the parser hands out slices of the
/// source rather than copies.
fn isSliceOf(part: []const u8, whole: []const u8) bool {
    const offset = @intFromPtr(part.ptr) -% @intFromPtr(whole.ptr);
    return offset <= whole.len and offset + part.len <= whole.len;
}

test "classic: forward reference is a dynamic send, later assignment registers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "getter = (): later.\nlater = 5", .program, &diagnostic);
    const getter_body = unit.root.body.data.sequence[0].data.assign.value.data.function.body;
    const later_read = getter_body.data.sequence[0];
    try testing.expectEqualStrings("later", later_read.data.name.name);
    try testing.expect(unit.locals.get(later_read) == null);

    // The later assignment still creates the binding in the top scope.
    const later_assign = unit.root.body.data.sequence[1];
    try testing.expectEqual(Local{ .depth = 0, .index = 1 }, unit.locals.get(later_assign.data.assign.target).?);
    try testing.expectEqual(@as(usize, 2), unit.root.slots);
}

test "classic: self recursion resolves to the assignment target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "fact = (n): fact(n - 1).", .program, &diagnostic);
    const fn_node = unit.root.body.data.sequence[0].data.assign.value;
    const call = fn_node.data.function.body.data.sequence[0];
    try testing.expectEqualStrings("fact", call.data.name.name);
    // `fact` is registered in the top scope before the closure is bound, so
    // the recursive call resolves one scope out.
    try testing.expectEqual(Local{ .depth = 1, .index = 0 }, unit.locals.get(call).?);

    const info = unit.functions.get(fn_node).?;
    // Only the parameter occupies a slot in the closure's own scope; `fact`
    // lives in the top scope.
    try testing.expectEqual(@as(usize, 1), info.slots);
    try testing.expect(!info.constructor);
    try testing.expectEqualStrings("n", info.params[0].name);
}

test "classic: uppercase assignment defines no local" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "Answer = 42", .program, &diagnostic);
    try testing.expectEqual(@as(usize, 0), unit.root.slots);
    try testing.expectEqual(@as(usize, 0), unit.locals.count());
    try testing.expectEqual(@as(usize, 0), unit.top_locals.count());
}

test "classic: parameter shadows an uppercase global" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "F = (X): X = 2.", .program, &diagnostic);
    // `F` is uppercase (a global), so the top scope has no slots at all.
    try testing.expectEqual(@as(usize, 0), unit.root.slots);
    const inner = unit.root.body.data.sequence[0].data.assign.value.data.function.body.data.sequence[0];
    try testing.expectEqualStrings("X", inner.data.assign.target.data.name.name);
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, unit.locals.get(inner.data.assign.target).?);
}

test "classic: unbound increment, loop control, and target diagnostics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    try testing.expectError(error.Syntax, bindText(a, "x++", .program, &diagnostic));
    try testing.expectEqualStrings("unknown assignment target", diagnostic.message);
    try testing.expectEqualStrings("test.pn", diagnostic.source.?);

    diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(a, "break", .program, &diagnostic));
    try testing.expectEqualStrings("loop control outside a loop", diagnostic.message);

    diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(a, "continue", .program, &diagnostic));
    try testing.expectEqualStrings("loop control outside a loop", diagnostic.message);

    diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(a, "t(0) = 2", .program, &diagnostic));
    try testing.expectEqualStrings("unknown assignment target", diagnostic.message);

    diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(a, "T = 1\nT(0, 1) = 2", .program, &diagnostic));
    try testing.expectEqualStrings("indexed assignment requires one key", diagnostic.message);

    diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(a, "1 = 2", .program, &diagnostic));
    try testing.expectEqualStrings("invalid assignment target", diagnostic.message);

    diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(a, "foo(1 = 2)", .program, &diagnostic));
    try testing.expectEqualStrings("expected a named argument", diagnostic.message);

    // Inside a loop the controls are fine.
    diagnostic = .{};
    _ = try bindText(a, "while 1: break.", .program, &diagnostic);
}

test "classic: a later definition does not resolve in an earlier closure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "Mean = (values): sum(values) / (values length).\nsum = (values): values.", .program, &diagnostic);
    const mean_body = unit.root.body.data.sequence[0].data.assign.value.data.function.body;
    const sum_call = mean_body.data.sequence[0].data.binary.a;
    try testing.expect(unit.locals.get(sum_call) == null);
}

test "cup: pre-binding resolves later and mutually recursive definitions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "Mean = (values): sum(values) / (values length).\nsum = (values): values.", .cup, &diagnostic);
    const mean_body = unit.root.body.data.sequence[0].data.assign.value.data.function.body;
    const sum_call = mean_body.data.sequence[0].data.binary.a;
    try testing.expectEqualStrings("sum", sum_call.data.name.name);
    try testing.expectEqual(Local{ .depth = 1, .index = 0 }, unit.locals.get(sum_call).?);
    try testing.expectEqual(@as(?usize, 0), unit.top_locals.get("sum"));
    // Uppercase names stay globals and are not top-level locals.
    try testing.expect(unit.top_locals.get("Mean") == null);
    try testing.expectEqual(@as(usize, 1), unit.top_locals.count());

    diagnostic = .{};
    var mutual = try bindText(a, "a = (): b().\nb = (): a().", .cup, &diagnostic);
    const b_call = mutual.root.body.data.sequence[0].data.assign.value.data.function.body.data.sequence[0];
    try testing.expectEqual(Local{ .depth = 1, .index = 1 }, mutual.locals.get(b_call).?);
    const a_call = mutual.root.body.data.sequence[1].data.assign.value.data.function.body.data.sequence[0];
    try testing.expectEqual(Local{ .depth = 1, .index = 0 }, mutual.locals.get(a_call).?);
    try testing.expectEqual(@as(?usize, 0), mutual.top_locals.get("a"));
    try testing.expectEqual(@as(?usize, 1), mutual.top_locals.get("b"));
}

test "cup: nested function scopes do not leak into top_locals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "f = (): inner = 1.", .cup, &diagnostic);
    try testing.expectEqual(@as(usize, 1), unit.top_locals.count());
    try testing.expect(unit.top_locals.get("inner") == null);
    try testing.expectEqual(@as(?usize, 0), unit.top_locals.get("f"));

    // The inner binding lives in the closure's own scope.
    const fn_node = unit.root.body.data.sequence[0].data.assign.value;
    try testing.expectEqual(@as(usize, 1), unit.functions.get(fn_node).?.slots);
    const inner_assign = fn_node.data.function.body.data.sequence[0];
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, unit.locals.get(inner_assign.data.assign.target).?);
}

test "cup: table entries and named arguments create no bindings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "(a=1, b=2)\nfoo(bar=1)", .cup, &diagnostic);
    try testing.expectEqual(@as(usize, 0), unit.root.slots);
    try testing.expectEqual(@as(usize, 0), unit.locals.count());
    try testing.expectEqual(@as(usize, 0), unit.top_locals.count());
}

test "cup: unbound increment still fails" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    try testing.expectError(error.Syntax, bindText(a, "x++", .cup, &diagnostic));
    try testing.expectEqualStrings("unknown assignment target", diagnostic.message);
}

test "cup: top_locals slot matches the assignment target decision" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    var unit = try bindText(a, "ripen = (x): x.", .cup, &diagnostic);
    const target = unit.root.body.data.sequence[0].data.assign.target;
    const target_local = unit.locals.get(target).?;
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, target_local);
    try testing.expectEqual(@as(?usize, target_local.index), unit.top_locals.get("ripen"));
}

const StubLoader = struct {
    module: ?front.Source,

    fn load(opaque_self: *anyopaque, a: Allocator, origin: []const u8, name: []const u8) front.Error!?front.Source {
        const self: *StubLoader = @ptrCast(@alignCast(opaque_self));
        _ = a;
        _ = origin;
        _ = name;
        return self.module;
    }

    fn loader(self: *StubLoader) front.Loader {
        return .{ .context = self, .load = load };
    }
};

test "literal checker: eval binds a sub-unit and guards depth" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stub = StubLoader{ .module = null };
    var checker = LiteralChecker{ .loader = stub.loader() };
    var diagnostic: front.Diagnostic = .{};

    _ = try bindChecked(a, "\"fact(n)\" eval", .program, &diagnostic, &checker);

    checker.eval_depth = 32;
    diagnostic = .{};
    try testing.expectError(error.Syntax, bindChecked(a, "\"1\" eval", .program, &diagnostic, &checker));
    try testing.expectEqualStrings("literal eval nesting is too deep", diagnostic.message);
}

test "literal checker: cyclic load and load depth" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stub = StubLoader{ .module = .{ .path = "m.pn", .text = "helper = 1" } };
    var checker = LiteralChecker{ .loader = stub.loader() };
    var diagnostic: front.Diagnostic = .{};

    checker.active_modules[0] = "m.pn";
    checker.module_depth = 1;
    try testing.expect(checker.isLoading("m.pn"));
    try testing.expect(!checker.isLoading("other.pn"));
    try testing.expectError(error.Syntax, bindChecked(a, "load \"m\"", .program, &diagnostic, &checker));
    try testing.expectEqualStrings("cyclic literal load", diagnostic.message);

    // Off the active stack the load binds fine and is remembered.
    checker = .{ .loader = stub.loader() };
    _ = try bindChecked(a, "load \"m\"", .program, &diagnostic, &checker);
    try testing.expect(checker.checked_modules.contains("m.pn"));
    try testing.expectEqual(@as(usize, 0), checker.module_depth);

    // A full module stack rejects an unchecked load.
    checker = .{ .loader = stub.loader() };
    stub.module = .{ .path = "deep.pn", .text = "helper = 1" };
    for (&checker.active_modules) |*slot| slot.* = "busy.pn";
    checker.module_depth = checker.active_modules.len;
    diagnostic = .{};
    try testing.expectError(error.Syntax, bindChecked(a, "load \"deep\"", .program, &diagnostic, &checker));
    try testing.expectEqualStrings("literal load nesting is too deep", diagnostic.message);
}

test "load-as: parses and binds the alias like a bare assignment target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    const source = "load \"stats\" as stats\nstats Mean((1, 2))";
    const unit = try bindText(a, source, .program, &diagnostic);
    const alias = unit.root.body.data.sequence[0];
    try testing.expect(alias.data == .load_as);
    try testing.expectEqualStrings("stats", alias.data.load_as.path.data.string);
    try testing.expectEqualStrings("stats", alias.data.load_as.alias);
    // The node sits on the `load` token, and the names are slices of the source.
    try testing.expectEqual(front.Location{ .line = 1, .column = 1 }, alias.loc);
    try testing.expect(isSliceOf(alias.data.load_as.alias, source));
    // A lowercase alias takes a slot in the current scope, exactly as
    // `stats = …` would, and the decision is keyed by the node itself.
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, unit.locals.get(alias).?);
    try testing.expectEqual(@as(usize, 1), unit.root.slots);
    // The later read resolves to that slot.
    const read = unit.root.body.data.sequence[1].data.name.receiver.?;
    try testing.expectEqualStrings("stats", read.data.name.name);
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, unit.locals.get(read).?);
}

test "load-as: the alias follows the assignment-target classification" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    // An uppercase alias is a global define: no local, no slot.
    const upper = try bindText(a, "load \"m\" as Y", .program, &diagnostic);
    try testing.expect(upper.locals.get(upper.root.body.data.sequence[0]) == null);
    try testing.expectEqual(@as(usize, 0), upper.root.slots);

    // An existing binding in the scope chain wins; the alias takes its slot.
    const outer = try bindText(a, "y = 1\nload \"m\" as y", .program, &diagnostic);
    const earlier = outer.root.body.data.sequence[0].data.assign.target;
    try testing.expectEqual(outer.locals.get(earlier).?, outer.locals.get(outer.root.body.data.sequence[1]).?);
    try testing.expectEqual(@as(usize, 1), outer.root.slots);
    const nested = try bindText(a, "y = 1\nf = (): load \"m\" as y.", .program, &diagnostic);
    const inner = nested.root.body.data.sequence[1].data.assign.value.data.function.body.data.sequence[0];
    try testing.expectEqual(Local{ .depth = 1, .index = 0 }, nested.locals.get(inner).?);
    // The closure allocates no slot of its own: the alias writes the outer one.
    try testing.expectEqual(@as(usize, 0), nested.functions.get(nested.root.body.data.sequence[1].data.assign.value).?.slots);

    // A parameter is a binding too, whatever its case.
    const param = try bindText(a, "F = (y): load \"m\" as y.", .program, &diagnostic);
    const body = param.root.body.data.sequence[0].data.assign.value.data.function.body;
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, param.locals.get(body.data.sequence[0]).?);
    try testing.expectEqual(@as(usize, 0), param.root.slots);
    const upper_param = try bindText(a, "F = (Y): load \"m\" as Y.", .program, &diagnostic);
    const upper_body = upper_param.root.body.data.sequence[0].data.assign.value.data.function.body;
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, upper_param.locals.get(upper_body.data.sequence[0]).?);
}

test "cup: pre-binding resolves a later lowercase alias" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    const unit = try bindText(a, "f = (): y.\nload \"m\" as y", .cup, &diagnostic);
    const read = unit.root.body.data.sequence[0].data.assign.value.data.function.body.data.sequence[0];
    try testing.expectEqualStrings("y", read.data.name.name);
    try testing.expectEqual(Local{ .depth = 1, .index = 1 }, unit.locals.get(read).?);
    // The alias itself is registered by the walk at its own node.
    try testing.expectEqual(Local{ .depth = 0, .index = 1 }, unit.locals.get(unit.root.body.data.sequence[1]).?);
    try testing.expectEqual(@as(?usize, 1), unit.top_locals.get("y"));

    // Classic units keep source order: the earlier read is a dynamic send.
    const classic = try bindText(a, "f = (): y.\nload \"m\" as y", .program, &diagnostic);
    const late = classic.root.body.data.sequence[0].data.assign.value.data.function.body.data.sequence[0];
    try testing.expect(classic.locals.get(late) == null);
    try testing.expectEqual(@as(usize, 0), classic.top_locals.count());
}

test "load-as: a top-level lowercase alias is a top-level local of loaded units" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    for ([_]UnitKind{ .cup, .bare_load }) |kind| {
        var unit = try bindText(a, "Mean = 1\nload \"m\" as orchard", kind, &diagnostic);
        const alias = unit.root.body.data.sequence[1];
        try testing.expectEqual(@as(usize, 1), unit.top_locals.count());
        try testing.expectEqual(unit.locals.get(alias).?.index, unit.top_locals.get("orchard").?);
    }
    // Program and eval units do not retain a name table.
    const program = try bindText(a, "load \"m\" as orchard", .program, &diagnostic);
    try testing.expectEqual(@as(usize, 0), program.top_locals.count());
}

test "export: a top-level statement of a loaded unit records its names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    const source = "export Mean, Spread\nMean = (values): sum(values) / (values length).\nsum = (values): values.";
    const unit = try bindText(a, source, .cup, &diagnostic);
    const list = unit.root.body.data.sequence[0];
    try testing.expect(list.data == .@"export");
    try testing.expectEqual(front.Location{ .line = 1, .column = 1 }, list.loc);
    try testing.expectEqual(@as(usize, 2), list.data.@"export".len);
    try testing.expectEqualStrings("Mean", list.data.@"export"[0]);
    try testing.expectEqualStrings("Spread", list.data.@"export"[1]);
    try testing.expect(isSliceOf(list.data.@"export"[0], source));
    try testing.expectEqual(@as(usize, 2), unit.exports.?.len);
    try testing.expectEqualStrings("Spread", unit.exports.?[1]);
    // The statement binds nothing of its own; the listed names bind as usual.
    try testing.expect(unit.locals.get(list) == null);
    try testing.expectEqual(@as(?usize, 0), unit.top_locals.get("sum"));

    const bare = try bindText(a, "export Mean", .bare_load, &diagnostic);
    try testing.expectEqualStrings("Mean", bare.exports.?[0]);
    const plain = try bindText(a, "Mean = 1", .cup, &diagnostic);
    try testing.expect(plain.exports == null);
}

test "export: several statements union in first-appearance order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    const unit = try bindText(a, "export Spread, Mean\nMean = 1\nexport Mean, sum\nexport sum", .bare_load, &diagnostic);
    try testing.expectEqual(@as(usize, 3), unit.exports.?.len);
    try testing.expectEqualStrings("Spread", unit.exports.?[0]);
    try testing.expectEqualStrings("Mean", unit.exports.?[1]);
    try testing.expectEqualStrings("sum", unit.exports.?[2]);
}

test "export: placement diagnostics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    for ([_]UnitKind{.eval}) |kind| {
        diagnostic = .{};
        try testing.expectError(error.Syntax, bindText(a, "Mean = 1\nexport Mean", kind, &diagnostic));
        try testing.expectEqualStrings("export is only valid in a loaded file/cup", diagnostic.message);
        try testing.expectEqualStrings("test.pn", diagnostic.source.?);
        try testing.expectEqual(front.Location{ .line = 2, .column = 1 }, diagnostic.loc);
    }
    // The unit kind is reported even inside a closure of an eval unit.
    diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(a, "f = (): export A.", .eval, &diagnostic));
    try testing.expectEqualStrings("export is only valid in a loaded file/cup", diagnostic.message);

    // Inside a closure of a loaded unit it is not a top-level statement.
    for ([_]UnitKind{ .program, .bare_load, .cup }) |kind| {
        diagnostic = .{};
        try testing.expectError(error.Syntax, bindText(a, "f = (): export A.", kind, &diagnostic));
        try testing.expectEqualStrings("export must be a top-level statement", diagnostic.message);
        try testing.expectEqual(front.Location{ .line = 1, .column = 9 }, diagnostic.loc);
        try testing.expectEqualStrings("test.pn", diagnostic.source.?);
        diagnostic = .{};
        try testing.expectError(error.Syntax, bindText(a, "F = class: export A.", kind, &diagnostic));
        try testing.expectEqualStrings("export must be a top-level statement", diagnostic.message);

        // Branches and loops of the top-level scope share that scope.
        diagnostic = .{};
        const branch = try bindText(a, "if (1): export A. else: nil.", kind, &diagnostic);
        try testing.expectEqualStrings("A", branch.exports.?[0]);
    }
}

test "export: a program unit accepts it and then pre-binds its scopes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    const source = "f = (): helper(1).\nhelper = (x): x.";
    const classic = try bindText(a, source, .program, &diagnostic);
    try testing.expect(!classic.prebinds);
    try testing.expectEqual(@as(usize, 3), classic.locals.count());
    const exporting = try bindText(a, "export f\n" ++ source, .program, &diagnostic);
    try testing.expect(exporting.prebinds);
    // The call to the later helper inside `f` is now lexical.
    try testing.expectEqual(@as(usize, 4), exporting.locals.count());
    try testing.expectEqual(@as(usize, 0), exporting.top_locals.count());
}

test "Main: a constant of the unit kind unless the unit assigns it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    for ([_]UnitKind{ .program, .bare_load, .cup, .eval }) |kind| {
        const unit = try bindText(a, "Main\nf = (): Main.\nMain(1)\nx Main", kind, &diagnostic);
        const statements = unit.root.body.data.sequence;
        try testing.expectEqual(kind == .program, statements[0].data.boolean);
        const inner = statements[1].data.assign.value.data.function.body;
        const read = if (inner.data == .sequence) inner.data.sequence[0] else inner;
        try testing.expectEqual(kind == .program, read.data.boolean);
        try testing.expect(statements[2].data == .name);
        try testing.expect(statements[3].data == .name);
    }
    for ([_][]const u8{
        "Main\nMain = 1",
        "Main\nMain := 1",
        "Main\nf = (): Main = 1.",
        "Main\nMain ++",
        "Main\nf = (Main): 1.",
        "Main\nC = class (Main): 1.",
        "Main\nload \"x\" as Main",
    }) |source| {
        const unit = try bindText(a, source, .program, &diagnostic);
        try testing.expect(unit.root.body.data.sequence[0].data == .name);
    }
}

test "warnings: a local used as an argument of the preceding message" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};
    var stub = StubLoader{ .module = null };
    var checker: LiteralChecker = .{ .loader = stub.loader() };

    const source =
        \\a = 1
        \\k = 2
        \\a at k
        \\tools = CLI()
        \\tools push k
        \\shell at k
        \\a remote k
        \\if a has k: 1.
        \\if a at k: 1.
        \\a at /k
        \\a at k say
        \\shell at k say
        \\git log k say
    ;
    _ = try bindChecked(a, source, .program, &diagnostic, &checker);
    const found = try checker.warnings(a);
    try testing.expectEqual(@as(usize, 3), found.len);
    try testing.expectEqualStrings("at", found[2].message);
    try testing.expectEqual(front.Location{ .line = 11, .column = 6 }, found[2].loc);
    try testing.expectEqualStrings("at", found[0].message);
    try testing.expectEqual(front.Location{ .line = 3, .column = 6 }, found[0].loc);
    try testing.expectEqual(front.Location{ .line = 9, .column = 9 }, found[1].loc);
}

test "export: the list ends at its last complete name" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    // A name that starts a statement of its own ends the list at the comma.
    const statements = try bindText(a, "export a, b, c = 1", .cup, &diagnostic);
    try testing.expectEqual(@as(usize, 2), statements.root.body.data.sequence.len);
    try testing.expectEqual(@as(usize, 2), statements.root.body.data.sequence[0].data.@"export".len);
    try testing.expectEqualStrings("c", statements.root.body.data.sequence[1].data.assign.target.data.name.name);
    // So does a trailing comma, before a newline or at the end of input.
    for ([_][]const u8{ "export a,\nb = 1", "export a,\n42", "export a,", "export a, 42" }) |source| {
        const trailing = try bindText(a, source, .cup, &diagnostic);
        try testing.expectEqual(@as(usize, 1), trailing.exports.?.len);
        try testing.expectEqualStrings("a", trailing.exports.?[0]);
    }
    // Newlines do not separate names, but a wrapped list continues after a comma.
    const wrapped = try bindText(a, "export a,\n  b\nc = 1", .cup, &diagnostic);
    try testing.expectEqual(@as(usize, 2), wrapped.exports.?.len);
    try testing.expectEqualStrings("b", wrapped.exports.?[1]);

    // Malformed lists are parse errors on the offending token.
    for ([_]struct { source: []const u8, message: []const u8, column: usize }{
        .{ .source = "export a b", .message = "export expects a comma-separated list of names", .column = 10 },
        .{ .source = "export a(x)", .message = "export expects a comma-separated list of names", .column = 9 },
        .{ .source = "export a?", .message = "export expects a comma-separated list of names", .column = 8 },
        .{ .source = "export a say \"hi\"", .message = "export expects a comma-separated list of names", .column = 10 },
    }) |row| {
        diagnostic = .{};
        try testing.expectError(error.Syntax, front.parse(a, row.source, &diagnostic));
        try testing.expectEqualStrings(row.message, diagnostic.message);
        try testing.expectEqual(front.Location{ .line = 1, .column = row.column }, diagnostic.loc);
    }
}

test "literal checker: load-as binds the sub-unit as a cup with its exports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var stub = StubLoader{ .module = .{ .path = "m.pn", .text = "export Fruit, ripen\nFruit = 1\nripen = 2" } };
    var checker = LiteralChecker{ .loader = stub.loader() };
    var diagnostic: front.Diagnostic = .{};

    const unit = try bindChecked(a, "load \"m\" as orchard", .program, &diagnostic, &checker);
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, unit.locals.get(unit.root.body.data.sequence[0]).?);
    const module = checker.checked_modules.get("m.pn").?;
    try testing.expectEqual(UnitKind.cup, module.kind);
    try testing.expectEqual(@as(usize, 2), module.exports.len);
    try testing.expectEqualStrings("Fruit", module.exports[0]);
    try testing.expectEqualStrings("ripen", module.exports[1]);
    try testing.expectEqual(@as(usize, 0), checker.module_depth);

    // A bare load of the same module is the classic unit, and whichever form
    // is checked first decides the kind for the process.
    checker = .{ .loader = stub.loader() };
    _ = try bindChecked(a, "load \"m\"\nload \"m\" as orchard", .program, &diagnostic, &checker);
    try testing.expectEqual(UnitKind.bare_load, checker.checked_modules.get("m.pn").?.kind);
}

test "literal checker: cyclic and nested load-as guards" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    // m.pn loads itself as a cup: the inner load finds m.pn on the stack.
    var stub = StubLoader{ .module = .{ .path = "m.pn", .text = "load \"m\" as again" } };
    var checker = LiteralChecker{ .loader = stub.loader() };
    try testing.expectError(error.Syntax, bindChecked(a, "load \"m\" as orchard", .program, &diagnostic, &checker));
    try testing.expectEqualStrings("cyclic literal load", diagnostic.message);
    try testing.expectEqualStrings("m.pn", diagnostic.source.?);
    try testing.expectEqual(@as(usize, 0), checker.module_depth);
    // A failed load is not remembered, so it can be retried.
    try testing.expect(!checker.checked_modules.contains("m.pn"));

    // A bare load inside the loaded cup sees the same cycle.
    stub = .{ .module = .{ .path = "m.pn", .text = "load \"m\"" } };
    checker = .{ .loader = stub.loader() };
    diagnostic = .{};
    try testing.expectError(error.Syntax, bindChecked(a, "load \"m\" as orchard", .program, &diagnostic, &checker));
    try testing.expectEqualStrings("cyclic literal load", diagnostic.message);

    // A full module stack rejects an unchecked load-as.
    stub = .{ .module = .{ .path = "deep.pn", .text = "helper = 1" } };
    checker = .{ .loader = stub.loader() };
    for (&checker.active_modules) |*slot| slot.* = "busy.pn";
    checker.module_depth = checker.active_modules.len;
    diagnostic = .{};
    try testing.expectError(error.Syntax, bindChecked(a, "load \"deep\" as orchard", .program, &diagnostic, &checker));
    try testing.expectEqualStrings("literal load nesting is too deep", diagnostic.message);
    // A missing module is not an error in check mode.
    stub.module = null;
    _ = try bindChecked(a, "load \"missing\" as orchard", .program, &diagnostic, &checker);
}

test "cups syntax: `as` and `export` stay ordinary names away from the new forms" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    // `obj as` is a message named `as`.
    const sent = try bindText(a, "obj as", .program, &diagnostic);
    const message = sent.root.body.data.sequence[0];
    try testing.expect(message.data == .name);
    try testing.expectEqualStrings("as", message.data.name.name);
    try testing.expectEqualStrings("obj", message.data.name.receiver.?.data.name.name);
    try testing.expectEqual(@as(usize, 0), sent.locals.count());

    // `as = 1` defines a local named `as`.
    const assigned = try bindText(a, "as = 1", .program, &diagnostic);
    const target = assigned.root.body.data.sequence[0].data.assign.target;
    try testing.expectEqualStrings("as", target.data.name.name);
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, assigned.locals.get(target).?);

    // `obj export`, `x export` and `export = 1` never open an export list.
    for ([_][]const u8{ "obj export", "x export" }) |source| {
        const chained = try bindText(a, source, .program, &diagnostic);
        const chained_message = chained.root.body.data.sequence[0];
        try testing.expect(chained_message.data == .name);
        try testing.expectEqualStrings("export", chained_message.data.name.name);
    }
    const defined = try bindText(a, "export = 1", .program, &diagnostic);
    const name = defined.root.body.data.sequence[0].data.assign.target;
    try testing.expectEqualStrings("export", name.data.name.name);
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, defined.locals.get(name).?);
    // Nor does `export` before anything but a name.
    for ([_][]const u8{ "export", "export nil", "export \"a\"", "obj load \"m\" as y", "x load \"m\" as y" }) |source| {
        const ordinary = try bindText(a, source, .program, &diagnostic);
        try testing.expect(ordinary.exports == null);
        try testing.expect(ordinary.root.body.data.sequence[0].data != .load_as);
    }
}

test "cups syntax: plain load still parses and checks as a bare load" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    // Unchanged: a quoted command word on the bare `load` receiver whose
    // ordinary parse is the literal `load` message.
    const unit = try bindText(a, "load \"x\"", .program, &diagnostic);
    const send = unit.root.body.data.sequence[0];
    try testing.expect(send.data == .command_send);
    try testing.expectEqualStrings("x", send.data.command_send.selector);
    try testing.expect(send.data.command_send.forced);
    try testing.expectEqualStrings("load", send.data.command_send.cli_name.?);
    const receiver = send.data.command_send.receiver;
    try testing.expectEqualStrings("load", receiver.data.name.name);
    try testing.expect(receiver.data.name.args == null);
    const load = send.data.command_send.ordinary.?;
    try testing.expect(load.data == .name);
    try testing.expect(load.data.name.receiver == null);
    try testing.expectEqualStrings("load", load.data.name.name);
    try testing.expectEqual(@as(usize, 1), load.data.name.args.?.len);
    try testing.expectEqualStrings("x", load.data.name.args.?[0].data.string);
    // The ordinary copy drops the command probe's literal position.
    try testing.expect(load.data.name.argument_start == null);
    try testing.expectEqual(@as(?usize, 2), load.data.name.argument_end);
    try testing.expectEqual(@as(usize, 0), unit.locals.count());

    var stub = StubLoader{ .module = .{ .path = "x.pn", .text = "helper = 1\nexport helper" } };
    var checker = LiteralChecker{ .loader = stub.loader() };
    _ = try bindChecked(a, "load \"x\"", .program, &diagnostic, &checker);
    try testing.expectEqual(UnitKind.bare_load, checker.checked_modules.get("x.pn").?.kind);
    try testing.expectEqualStrings("helper", checker.checked_modules.get("x.pn").?.exports[0]);
}

test "cups syntax: `load … as` rejects non-literal `load` spellings before `as`" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    // The diagnostic sits on the `as` token.
    for ([_]struct { source: []const u8, column: usize }{
        .{ .source = "load(\"m\") as y", .column = 11 },
        .{ .source = "load(name) as y", .column = 12 },
        .{ .source = "load as y", .column = 6 },
    }) |row| {
        diagnostic = .{};
        try testing.expectError(error.Syntax, front.parse(a, row.source, &diagnostic));
        try testing.expectEqualStrings("load as requires a literal path", diagnostic.message);
        try testing.expectEqual(front.Location{ .line = 1, .column = row.column }, diagnostic.loc);
    }
    // The same for `as` deeper in a chain or a command that starts with `load`.
    for ([_]struct { source: []const u8, column: usize }{
        .{ .source = "load name as y", .column = 11 },
        .{ .source = "load name(x) as y", .column = 14 },
        .{ .source = "load name(x)as y", .column = 13 },
        .{ .source = "load \"m\" foo as y", .column = 14 },
        .{ .source = "load \"m\" foo(x) as y", .column = 17 },
    }) |row| {
        diagnostic = .{};
        try testing.expectError(error.Syntax, front.parse(a, row.source, &diagnostic));
        try testing.expectEqualStrings("load as requires a literal path", diagnostic.message);
        try testing.expectEqual(front.Location{ .line = 1, .column = row.column }, diagnostic.loc);
    }
    // `as` without a name after it is not the form.
    diagnostic = .{};
    _ = try front.parse(a, "load \"m\" as", &diagnostic);
    _ = try front.parse(a, "load \"m\" as \"y\"", &diagnostic);
    // A name with a trailing `?` is a query, not a binding.
    diagnostic = .{};
    try testing.expectError(error.Syntax, front.parse(a, "load \"m\" as y?", &diagnostic));
    try testing.expectEqualStrings("load as requires a name", diagnostic.message);
    try testing.expectEqual(front.Location{ .line = 1, .column = 13 }, diagnostic.loc);

    // Whitespace around the words does not matter.
    for ([_][]const u8{ "load\"m\"as y", "load \"m\"as y", "load\"m\" as y" }) |source| {
        const spaced = try bindText(a, source, .program, &diagnostic);
        try testing.expectEqualStrings("y", spaced.root.body.data.sequence[0].data.load_as.alias);
    }
    // The alias cannot be assigned through.
    diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(a, "load \"m\" as y = 1", .program, &diagnostic));
    try testing.expectEqualStrings("invalid assignment target", diagnostic.message);
}

test "async syntax: a bare name after `async` and `await` is the argument" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostic: front.Diagnostic = .{};

    // `job = async work` is an `async` send whose one argument is the name.
    const started = try bindText(a, "job = async work", .program, &diagnostic);
    try testing.expectEqual(@as(usize, 1), started.root.body.data.sequence.len);
    const statement = started.root.body.data.sequence[0];
    try testing.expect(statement.data == .assign);
    try testing.expectEqualStrings("job", statement.data.assign.target.data.name.name);
    const call = statement.data.assign.value;
    try testing.expect(call.data == .name);
    try testing.expectEqualStrings("async", call.data.name.name);
    try testing.expect(call.data.name.receiver == null);
    const args = call.data.name.args.?;
    try testing.expectEqual(@as(usize, 1), args.len);
    try testing.expect(args[0].data == .name);
    try testing.expectEqualStrings("work", args[0].data.name.name);

    // `result = await job` resolves the bare name like any other argument.
    const awaited = try bindText(a, "job = 1\nresult = await job", .program, &diagnostic);
    const second = awaited.root.body.data.sequence[1];
    try testing.expect(second.data == .assign);
    const await_call = second.data.assign.value;
    try testing.expect(await_call.data == .name);
    try testing.expectEqualStrings("await", await_call.data.name.name);
    try testing.expectEqual(@as(usize, 1), await_call.data.name.args.?.len);
    const awaited_job = await_call.data.name.args.?[0];
    try testing.expectEqualStrings("job", awaited_job.data.name.name);
    try testing.expectEqual(Local{ .depth = 0, .index = 0 }, awaited.locals.get(awaited_job).?);

    // The parenthesised spelling gives the same shape.
    const wrapped = try bindText(a, "await(job)", .program, &diagnostic);
    const wrapped_call = wrapped.root.body.data.sequence[0];
    try testing.expect(wrapped_call.data == .name);
    try testing.expectEqualStrings("await", wrapped_call.data.name.name);
    try testing.expect(wrapped_call.data.name.receiver == null);
    try testing.expectEqual(@as(usize, 1), wrapped_call.data.name.args.?.len);
    try testing.expectEqualStrings("job", wrapped_call.data.name.args.?[0].data.name.name);

    // A parenthesised list is untouched by the new form.
    for ([_][]const u8{ "await (a, b)", "await(a, b)" }) |source| {
        const unit = try bindText(a, source, .program, &diagnostic);
        const node = unit.root.body.data.sequence[0];
        try testing.expect(node.data == .name);
        try testing.expectEqualStrings("await", node.data.name.name);
        try testing.expectEqual(@as(usize, 2), node.data.name.args.?.len);
        try testing.expectEqualStrings("a", node.data.name.args.?[0].data.name.name);
        try testing.expectEqualStrings("b", node.data.name.args.?[1].data.name.name);
    }

    // Away from the new form both words stay ordinary names. Two spaced
    // words after a receiver still go through the command probe, exactly
    // as before this change: the statement is a `.command_send` of `x`
    // with selector `await`, and its ordinary parse is the message chain
    // `job` of `await` with no arguments.
    const chained = try bindText(a, "x await job", .program, &diagnostic);
    const send = chained.root.body.data.sequence[0];
    try testing.expect(send.data == .command_send);
    try testing.expectEqualStrings("await", send.data.command_send.selector);
    try testing.expectEqualStrings("x", send.data.command_send.receiver.data.name.name);
    const ordinary = send.data.command_send.ordinary.?;
    try testing.expect(ordinary.data == .name);
    try testing.expectEqualStrings("job", ordinary.data.name.name);
    const await_word = ordinary.data.name.receiver.?;
    try testing.expect(await_word.data == .name);
    try testing.expect(await_word.data.name.args == null);
    try testing.expectEqualStrings("await", await_word.data.name.name);
    try testing.expect(await_word.data.name.receiver.?.data == .command_receiver);

    const borrowed = try bindText(a, "obj async", .program, &diagnostic);
    const async_word = borrowed.root.body.data.sequence[0];
    try testing.expect(async_word.data == .name);
    try testing.expectEqualStrings("async", async_word.data.name.name);
    try testing.expect(async_word.data.name.args == null);
    try testing.expectEqualStrings("obj", async_word.data.name.receiver.?.data.name.name);

    const alone = try bindText(a, "await", .program, &diagnostic);
    const bare = alone.root.body.data.sequence[0];
    try testing.expect(bare.data == .name);
    try testing.expectEqualStrings("await", bare.data.name.name);
    try testing.expect(bare.data.name.receiver == null);
    try testing.expect(bare.data.name.args == null);

    for ([_][]const u8{ "await = 1", "async = 1" }) |source| {
        const defined = try bindText(a, source, .program, &diagnostic);
        const target = defined.root.body.data.sequence[0].data.assign.target;
        try testing.expect(target.data == .name);
        try testing.expectEqual(Local{ .depth = 0, .index = 0 }, defined.locals.get(target).?);
    }
}

test "an escaped line break in a string counts as a line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var diagnostic: front.Diagnostic = .{};
    try testing.expectError(error.Syntax, bindText(arena.allocator(), "x = \"a\\\nb\"\n(1 +)", .program, &diagnostic));
    try testing.expectEqual(front.Location{ .line = 3, .column = 6 }, diagnostic.loc);
}
