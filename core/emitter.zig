const std = @import("std");
const front = @import("frontend.zig");
const syntax = @import("syntax.zig");
const binder = @import("binder.zig");
const bareName = syntax.bareName;
const Local = binder.Local;
const tableEntry = binder.tableEntry;
const namedArg = binder.namedArg;
const Node = front.Node;
const Kind = front.Kind;
const Allocator = std.mem.Allocator;

fn uses(body: []const u8, name: []const u8) bool {
    var in_string = false;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (in_string) {
            if (body[i] == '\\') {
                i += 1;
                continue;
            }
            if (body[i] == '"') in_string = false;
            continue;
        }
        if (body[i] == '"') {
            in_string = true;
            continue;
        }
        if (body[i] != name[0] or i + name.len > body.len or !std.mem.eql(u8, body[i .. i + name.len], name)) continue;
        const before = i == 0 or !(std.ascii.isAlphanumeric(body[i - 1]) or body[i - 1] == '_' or body[i - 1] == '.');
        const end = i + name.len;
        const after = end == body.len or !(std.ascii.isAlphanumeric(body[end]) or body[end] == '_');
        if (before and after) return true;
    }
    return false;
}

const Buffer = struct {
    a: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn append(b: *Buffer, bytes: []const u8) front.Error!void {
        try b.bytes.appendSlice(b.a, bytes);
    }

    fn print(b: *Buffer, comptime fmt: []const u8, args: anytype) front.Error!void {
        var writer: std.Io.Writer.Allocating = .fromArrayList(b.a, &b.bytes);
        defer b.bytes = writer.toArrayList();
        writer.writer.print(fmt, args) catch return error.OutOfMemory;
    }

    fn string(b: *Buffer, bytes: []const u8) front.Error!void {
        try b.append("\"");
        for (bytes) |char| {
            if (char >= 32 and char < 127 and char != '"' and char != '\\')
                try b.bytes.append(b.a, char)
            else
                try b.print("\\x{x:0>2}", .{char});
        }
        try b.append("\"");
    }
};

fn isStaticName(statics: []const []const u8, name: []const u8) bool {
    for (statics) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

/// Keeps `rt.exportCup` from exporting in a program that links cups in.
const links_cups = "pub const grappa_links_cups = true;\n";

/// A Zig extension linked into a generated program.
pub const Extension = struct { name: []const u8, source: []const u8 };

/// Emit a standalone program. `statics` are the `--ext` names, imported as
/// `ext_0.zig` and on; the Zig cups of the home and the installed ones that
/// the program loads are collected in `linked`, and imported under the numbers that follow.
pub fn generate(a: Allocator, tree: *Node, path: []const u8, diagnostic: *front.Diagnostic, loader: front.Loader, statics: []const []const u8, linked: *std.ArrayList(Extension)) front.Error![]const u8 {
    var program: Program = .{ .a = a, .out = .{ .a = a }, .diagnostic = diagnostic, .loader = loader, .path = path, .statics = statics, .linked = linked };
    try program.out.append("const std = @import(\"std\");\nconst rt = @import(\"runtime.zig\");\n");
    for (statics, 0..) |_, index| {
        try program.out.print("const ext_{d} = @import(\"ext_{d}.zig\");\n", .{ index, index });
    }
    const root_unit = try binder.bind(a, path, tree, .program, diagnostic, null);
    const entry = try program.function(&root_unit, root_unit.root);
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(a, statics);
    for (linked.items, statics.len..) |extension, index| {
        try program.out.print("const ext_{d} = @import(\"ext_{d}.zig\");\n", .{ index, index });
        try names.append(a, extension.name);
    }
    if (names.items.len != 0) try program.out.append(links_cups);
    if (names.items.len == 0) {
        try program.out.print("pub fn main(init: std.process.Init.Minimal) u8 {{ return rt.entry(init, fn_{d}, ", .{entry});
        try program.out.string(path);
        try program.out.append("); }\n");
    } else {
        try program.out.print("pub fn main(init: std.process.Init.Minimal) u8 {{ return rt.entryStatic(init, fn_{d}, ", .{entry});
        try program.out.string(path);
        try program.out.append(", &.{ ");
        for (names.items, 0..) |name, index| {
            try program.out.append(".{ .name = ");
            try program.out.string(name);
            try program.out.print(", .register = ext_{d}.grappa_ext_register }}, ", .{index});
        }
        try program.out.append("}); }\n");
    }
    return program.out.bytes.items;
}

/// Emit a program for `run-native`: a library that the running `grappa` loads
/// and is the runtime of.
pub fn generateHosted(a: Allocator, tree: *Node, path: []const u8, diagnostic: *front.Diagnostic, loader: front.Loader, statics: []const []const u8) front.Error![]const u8 {
    var program: Program = .{ .a = a, .out = .{ .a = a }, .diagnostic = diagnostic, .loader = loader, .path = path, .statics = statics };
    try program.out.append("const std = @import(\"std\");\nconst rt = @import(\"runtime.zig\");\npub const panic = rt.panic;\npub const grappa_hosted = true;\n");
    for (statics, 0..) |_, index| {
        try program.out.print("const ext_{d} = @import(\"ext_{d}.zig\");\n", .{ index, index });
    }
    if (statics.len != 0) try program.out.append(links_cups);
    const root_unit = try binder.bind(a, path, tree, .program, diagnostic, null);
    const entry = try program.function(&root_unit, root_unit.root);
    try program.out.append("const grappa_cups = [_]rt.StaticCupEntry{\n");
    for (statics, 0..) |name, index| {
        try program.out.append("rt.staticCup(");
        try program.out.string(name);
        try program.out.print(", ext_{d}.grappa_ext_register),\n", .{index});
    }
    try program.out.append("};\nconst grappa_source = ");
    try program.out.string(path);
    try program.out.print(
        ";\nconst grappa_value: rt.Program = .{{ .abi = rt.abi_token, .compiler = @import(\"builtin\").zig_version_string, .layout = rt.layout, .bind = rt.bind, .body = rt.external(fn_{d}), .source = grappa_source, .source_len = grappa_source.len, .cups = &grappa_cups, .cup_count = grappa_cups.len }};\n" ++
            "export fn grappa_program() *const rt.Program {{\nreturn &grappa_value;\n}}\n",
        .{entry},
    );
    return program.out.bytes.items;
}

/// One source cup of a `--shared` build, to be compiled into a library.
pub const Unit = struct {
    file: []const u8,
    source: []const u8,
    bare: bool,
    /// The Wyhash of the source's bytes.
    hash: u64,
    text: []const u8 = "",
    deps: []const []const u8 = &.{},
};

/// What `--shared` builds besides the root: a unit for every source cup, and
/// the compiled cups found on disk.
pub const Shared = struct {
    units: std.ArrayList(Unit) = .empty,
    prebuilt: std.ArrayList([]const u8) = .empty,
    /// The files the unit now being emitted loads.
    deps: std.ArrayList([]const u8) = .empty,
    /// Source path to library file; the first load's kind holds, as elsewhere.
    files: std.StringHashMapUnmanaged([]const u8) = .empty,
};

const shared_header = "const std = @import(\"std\");\nconst rt = @import(\"runtime.zig\");\npub const panic = rt.panic;\npub const grappa_hosted = true;\n";

fn writeLibrary(program: *Program, body: []const u8, meta: []const u8, register: []const u8) front.Error!void {
    try program.out.print(
        "const grappa_meta: rt.UnitMeta = {s};\n" ++
            "const grappa_value: rt.Library = .{{ .abi = rt.abi_token, .compiler = @import(\"builtin\").zig_version_string, .layout = rt.layout, .bind = rt.bind, .body = {s}, .meta = &grappa_meta, .register = {s} }};\n" ++
            "export fn grappa_library() *const rt.Library {{\nreturn &grappa_value;\n}}\n",
        .{ meta, body, register },
    );
}

/// The library root for an extension's source, imported as `ext_{index}.zig`:
/// an `--ext` one registers itself, a `build-cup` one has its own exports.
pub fn generateExtension(a: Allocator, index: usize, name: []const u8, compiled: bool) front.Error![]const u8 {
    var program: Program = .{ .a = a, .out = .{ .a = a }, .diagnostic = undefined, .loader = undefined, .path = "" };
    try program.out.append(shared_header);
    try program.out.print("const ext = @import(\"ext_{d}.zig\");\n", .{index});
    if (compiled) {
        try program.out.append("comptime { _ = &ext.grappa_cup_abi; _ = &ext.grappa_cup_init; }\n");
        try writeLibrary(&program, "null", ".{}", "null");
    } else {
        try program.out.append("const registered = rt.staticCup(");
        try program.out.string(name);
        try program.out.append(", ext.grappa_ext_register);\n");
        try writeLibrary(&program, "null", ".{}", "registered.register");
    }
    return program.out.bytes.items;
}

/// Emit the root of `build --shared` (a C `main` over `libgrappa.so`) or of
/// `build-cup --shared` (a cup any runtime can load), collecting in `shared`
/// what the root loads.
pub fn generateShared(a: Allocator, tree: *Node, path: []const u8, diagnostic: *front.Diagnostic, loader: front.Loader, statics: []const []const u8, cup: bool, shared: *Shared) front.Error![]const u8 {
    var program: Program = .{ .a = a, .out = .{ .a = a }, .diagnostic = diagnostic, .loader = loader, .path = path, .statics = statics, .shared = shared };
    try program.out.append(shared_header);
    const root_unit = try binder.bind(a, path, tree, if (cup) .cup else .program, diagnostic, null);
    const entry = try program.function(&root_unit, root_unit.root);
    if (cup) {
        try program.cupExports(&root_unit, entry);
        try writeLibrary(&program, "null", ".{}", "null");
    } else {
        try program.out.append("pub const grappa_executable = true;\nconst grappa_source = ");
        try program.out.string(path);
        try program.out.print(
            ";\nconst grappa_value: rt.Program = .{{ .abi = rt.abi_token, .compiler = @import(\"builtin\").zig_version_string, .layout = rt.layout, .bind = rt.bind, .body = rt.external(fn_{d}), .source = grappa_source, .source_len = grappa_source.len, .cups = &.{{}}, .cup_count = 0 }};\n",
            .{entry},
        );
        try program.out.append(
            \\extern fn grappa_main(*const rt.Program, c_int, [*][*:0]u8, [*:null]?[*:0]u8) c_int;
            \\export fn main(argc: c_int, argv: [*][*:0]u8, envp: [*:null]?[*:0]u8) c_int {
            \\    return grappa_main(&grappa_value, argc, argv, envp);
            \\}
            \\
        );
    }
    return program.out.bytes.items;
}

/// Emit a compiled cup: the same function shapes as `generate` with the root
/// unit bound as a cup, plus the two C-ABI exports the loader requires.
pub fn generateCup(a: Allocator, tree: *Node, path: []const u8, diagnostic: *front.Diagnostic, loader: front.Loader) front.Error![]const u8 {
    var program: Program = .{ .a = a, .out = .{ .a = a }, .diagnostic = diagnostic, .loader = loader, .path = path };
    try program.out.append("const std = @import(\"std\");\nconst rt = @import(\"runtime.zig\");\n");
    const root_unit = try binder.bind(a, path, tree, .cup, diagnostic, null);
    const entry = try program.function(&root_unit, root_unit.root);
    try program.cupExports(&root_unit, entry);
    return program.out.bytes.items;
}

const Program = struct {
    a: Allocator,
    out: Buffer,
    diagnostic: *front.Diagnostic,
    loader: front.Loader,
    path: []const u8,
    statics: []const []const u8 = &.{},
    shared: ?*Shared = null,
    linked: ?*std.ArrayList(Extension) = null,
    modules: std.StringHashMapUnmanaged(usize) = .empty,
    metas: std.StringHashMapUnmanaged([]const u8) = .empty,
    functions: usize = 0,
    eval_depth: usize = 0,
    module_depth: usize = 0,

    /// The exports the compiled-cup loader requires.
    fn cupExports(p: *Program, root_unit: *const binder.BoundUnit, entry: usize) front.Error!void {
        try p.out.append("pub export fn grappa_cup_abi() c_int { return @bitCast(rt.abi_token); }\n");
        try p.out.append("pub export fn grappa_cup_init(ctx: *rt.Context) c_int {\n");
        try p.out.append("    cupInit(ctx) catch |err| return rt.status(err);\n");
        try p.out.append("    return 0;\n");
        try p.out.append("}\n");
        try p.out.append("fn cupInit(ctx: *rt.Context) rt.Failure!void {\n");
        if (root_unit.top_locals.count() != 0) {
            try p.out.append("    try rt.cupSetLocals(ctx, ");
            try p.writeLocals(&p.out, root_unit);
            try p.out.append(");\n");
        }
        try p.out.print("    const result = try fn_{d}(ctx, null, ctx.lobby, &.{{}});\n", .{entry});
        try p.out.append("    rt.discard(result);\n");
        if (root_unit.exports) |names| {
            try p.out.append("    try rt.cupRestrictExports(ctx, ");
            try p.writeNames(&p.out, names);
            try p.out.append(");\n");
        }
        try p.out.append("}\n");
    }

    fn fail(p: *Program, node: *Node, message: []const u8) front.Error {
        p.diagnostic.* = .{ .loc = node.loc, .message = message, .source = p.path };
        return error.Syntax;
    }

    fn function(p: *Program, unit: *const binder.BoundUnit, info: binder.FunctionInfo) front.Error!usize {
        const id = p.functions;
        p.functions += 1;
        var f: Function = .{ .program = p, .out = .{ .a = p.a }, .unit = unit };
        for (info.params, 0..) |_, i| {
            try f.out.print("frame.env.values[{d}] = args[{d}];\n", .{ i, i });
        }
        const result = try f.expression(info.body);
        if (info.constructor) {
            try f.out.print("rt.discard(r[{d}]);\nreturn frame.self;\n", .{result});
        } else try f.out.print("return r[{d}];\n", .{result});

        try p.out.print(
            "fn fn_{d}(ctx: *rt.Context, parent: ?*rt.Env, self: rt.Value, args: []const rt.Value) rt.Failure!rt.Value {{\n" ++
                "var r: [{d}]rt.Value = @splat(.nil);\n" ++
                "var frame = try rt.Frame.prepare(ctx, parent, self, {d}, &r);\n" ++
                "frame.push(ctx); defer frame.pop(ctx);\n",
            .{ id, f.temps, info.slots },
        );
        if (info.params.len == 0 and !uses(f.out.bytes.items, "args")) try p.out.append("_ = args;\n");
        try p.out.append(f.out.bytes.items);
        try p.out.append("}\n");
        return id;
    }

    // A catch operand is emitted into its own function so its `try` failures
    // land in the catch arm instead of escaping the surrounding function.
    fn catchOperand(p: *Program, body: []const u8, extra_parameters: []const u8) front.Error!usize {
        const id = p.functions;
        p.functions += 1;
        try p.out.print("fn fn_{d}(ctx: *rt.Context, frame: *rt.Frame, self: rt.Value, args: []const rt.Value, r: []rt.Value{s}) rt.Failure!rt.Value {{\n", .{ id, extra_parameters });
        if (!uses(body, "ctx")) try p.out.append("_ = ctx;\n");
        if (!uses(body, "frame")) try p.out.append("_ = frame;\n");
        if (!uses(body, "self")) try p.out.append("_ = self;\n");
        if (!uses(body, "args")) try p.out.append("_ = args;\n");
        if (!uses(body, "r")) try p.out.append("_ = r;\n");
        try p.out.append(body);
        try p.out.append("}\n");
        return id;
    }

    fn module(p: *Program, src: front.Source, node: *Node, kind: binder.UnitKind) front.Error!ModuleRef {
        if (p.modules.get(src.path)) |id| {
            if (id == std.math.maxInt(usize)) return p.fail(node, "cyclic literal load");
            return .{ .id = id, .meta = p.metas.get(src.path) orelse ".{}" };
        }
        if (p.module_depth == 32) return p.fail(node, "literal load nesting is too deep");
        p.module_depth += 1;
        defer p.module_depth -= 1;
        try p.modules.put(p.a, src.path, std.math.maxInt(usize));
        const previous = p.path;
        p.path = src.path;
        defer p.path = previous;
        const tree = front.parse(p.a, src.text, p.diagnostic) catch |err| {
            p.diagnostic.source = src.path;
            return err;
        };
        const sub_unit = try binder.bind(p.a, src.path, tree, kind, p.diagnostic, null);
        // Under `--shared` the unit's functions go to a text of its own.
        const outer_out = p.out;
        const outer_functions = p.functions;
        var outer_deps: std.ArrayList([]const u8) = .empty;
        if (p.shared) |shared| {
            p.out = .{ .a = p.a };
            p.functions = 0;
            outer_deps = shared.deps;
            shared.deps = .empty;
            try p.out.append(shared_header);
        }
        const id = try p.function(&sub_unit, sub_unit.root);
        const meta = try p.unitMeta(&sub_unit);
        if (p.shared) |shared| {
            const file = try std.fmt.allocPrint(p.a, "{s}{s}.cup", .{ std.fs.path.stem(src.path), if (kind == .bare_load) ".bare" else "" });
            try writeLibrary(p, try std.fmt.allocPrint(p.a, "rt.external(fn_{d})", .{id}), meta, "null");
            try shared.units.append(p.a, .{ .file = file, .source = src.path, .bare = kind == .bare_load, .hash = std.hash.Wyhash.hash(0, src.text), .text = p.out.bytes.items, .deps = shared.deps.items });
            try shared.files.put(p.a, src.path, file);
            p.out = outer_out;
            p.functions = outer_functions;
            shared.deps = outer_deps;
        }
        try p.modules.put(p.a, src.path, id);
        try p.metas.put(p.a, src.path, meta);
        return .{ .id = id, .meta = meta };
    }

    /// The `rt.UnitMeta` literal for a bound unit — its export list and its
    /// top-level local table — as generated Zig source.
    fn unitMeta(p: *Program, bound: *const binder.BoundUnit) front.Error![]const u8 {
        var out: Buffer = .{ .a = p.a };
        try out.append(".{ ");
        if (bound.exports) |names| {
            try out.append(".exports = ");
            try p.writeNames(&out, names);
            try out.append(", ");
        }
        if (bound.top_locals.count() != 0) {
            try out.append(".locals = ");
            try p.writeLocals(&out, bound);
            try out.append(", ");
        }
        try out.append("}");
        return out.bytes.items;
    }

    /// A `&.{ "name", ... }` literal for an export list.
    fn writeNames(p: *Program, out: *Buffer, names: []const []const u8) front.Error!void {
        _ = p;
        try out.append("&.{ ");
        for (names) |name| {
            try out.string(name);
            try out.append(", ");
        }
        try out.append("}");
    }

    /// A `&.{ .{ .name = "x", .slot = N }, ... }` literal for a top-level
    /// local table (`rt.CupLocal`).
    fn writeLocals(p: *Program, out: *Buffer, bound: *const binder.BoundUnit) front.Error!void {
        _ = p;
        try out.append("&.{ ");
        var it = bound.top_locals.iterator();
        while (it.next()) |entry| {
            try out.append(".{ .name = ");
            try out.string(entry.key_ptr.*);
            try out.print(", .slot = {d} }}, ", .{entry.value_ptr.*});
        }
        try out.append("}");
    }
};

/// One compiled literal-load unit: its generated function and the meta
/// literal its `rt.runBare`/`rt.runCup` call carries.
const ModuleRef = struct { id: usize, meta: []const u8 };

const FlowNames = struct { returned: []const u8, value: []const u8, broke: []const u8, continued: []const u8 };
const Target = union(enum) {
    local: Local,
    global: []const u8,
    member: struct { receiver: usize, name: []const u8 },
    path: struct { receiver: ?usize, name: []const u8 },
    index: struct { receiver: usize, key: usize },
};

const Function = struct {
    program: *Program,
    unit: *const binder.BoundUnit,
    out: Buffer,
    temps: usize = 0,
    loops: usize = 0,
    expression_depth: usize = 0,
    command_receiver: ?usize = null,
    catch_flow: ?FlowNames = null,
    operand_loops: usize = 0,
    flow_return_used: bool = false,
    flow_break_used: bool = false,
    flow_continue_used: bool = false,
    frame_pointer: bool = false,

    fn temp(f: *Function) usize {
        defer f.temps += 1;
        return f.temps;
    }

    fn site(f: *Function, node: *Node) front.Error!void {
        try f.location(node.loc);
    }

    fn location(f: *Function, loc: front.Location) front.Error!void {
        try f.out.print("ctx.site({d}, {d}, ", .{ loc.line, loc.column });
        try f.out.string(f.program.path);
        try f.out.append(");\n");
    }

    fn selfReg(f: *Function) front.Error!usize {
        const result = f.temp();
        try f.out.print("r[{d}] = frame.self;\n", .{result});
        return result;
    }

    fn expression(f: *Function, node: *Node) front.Error!usize {
        if (f.expression_depth == 512) return f.program.fail(node, "expression nesting is too deep");
        f.expression_depth += 1;
        defer f.expression_depth -= 1;
        const out = &f.out;
        const result = f.temp();
        switch (node.data) {
            .nil => try out.print("r[{d}] = .nil;\n", .{result}),
            .boolean => |value| try out.print("r[{d}] = .{{ .boolean = {} }};\n", .{ result, value }),
            .integer => |value| try out.print("r[{d}] = .{{ .integer = {d} }};\n", .{ result, value }),
            .decimal => |value| try out.print("r[{d}] = .{{ .decimal = {e} }};\n", .{ result, value }),
            .string => |value| {
                try out.print("r[{d}] = .{{ .string = ", .{result});
                try out.string(value);
                try out.append(" };\n");
            },
            .sequence => |nodes| {
                try out.print("r[{d}] = .nil;\n", .{result});
                for (nodes) |child| {
                    try f.site(child);
                    try out.append("try ctx.checkpoint();\n");
                    const start = f.temps;
                    const source = try f.expression(child);
                    try out.print("r[{d}] = r[{d}];\n@memset(r[{d}..{d}], .nil);\n", .{ result, source, start, f.temps });
                }
            },
            .tuple, .licks => |nodes| {
                try f.site(node);
                try out.print("r[{d}] = try rt.list(ctx);\n", .{result});
                for (nodes) |child| {
                    if (tableEntry(child)) |entry| {
                        const key_node = entry.target;
                        const key = if (bareName(key_node)) |name| try f.literalString(name) else try f.expression(key_node);
                        const value = try f.expression(entry.value);
                        try f.site(child);
                        try out.print("try rt.put(ctx, r[{d}], r[{d}], r[{d}], true);\n", .{ result, key, value });
                    } else {
                        const value = try f.expression(child);
                        try out.print("try rt.push(ctx, r[{d}], r[{d}]);\n", .{ result, value });
                    }
                }
            },
            .lick => |lick| {
                const name = try f.expression(lick.name);
                const attrs = if (lick.attributes) |attr| try f.expression(attr) else null;
                const inner = if (lick.inner) |item| try f.expression(item) else null;
                try out.print("r[{d}] = try rt.lick(ctx, r[{d}], ", .{ result, name });
                try f.valueRef(attrs);
                try out.append(", ");
                try f.valueRef(inner);
                try out.append(");\n");
            },
            .name => |msg| try f.message(node, msg, result),
            .command_receiver => try out.print("r[{d}] = r[{d}];\n", .{ result, f.command_receiver.? }),
            .command_send => |item| {
                var words: Buffer = .{ .a = f.program.a };
                try words.append(", &.{");
                for (item.arguments) |argument| {
                    try words.string(argument);
                    try words.append(",");
                }
                try words.append("}, ");
                try words.append(if (item.forced) "true" else "false");
                try words.append(")");
                const receiver: usize = if (item.cli_name) |name| probe: {
                    const slot = f.temp();
                    // Mirrors the interpreter's probeCli: a lexical binding shadows the
                    // global CLI and is never replaced by a lobby fallback. The binder
                    // visited `item.receiver`, so its decision holds the exact binding;
                    // `name` itself only feeds the global-CLI fallback.
                    if (f.unit.locals.get(item.receiver)) |local| {
                        try out.print("r[{d}] = rt.cliValue(frame.env.get({d}, {d})) orelse .nil;\n", .{ slot, local.depth, local.index });
                    } else {
                        try out.print("r[{d}] = rt.globalCli(ctx, ", .{slot});
                        try out.string(name);
                        try out.append(") orelse .nil;\n");
                    }
                    break :probe slot;
                } else try f.expression(item.receiver);
                try f.site(node);
                if (item.cli_name != null) {
                    try out.print("if (r[{d}] != .nil) {{\n", .{receiver});
                } else if (item.forced) {
                    try out.print("if (rt.is(r[{d}], .cli)) {{\n", .{receiver});
                } else {
                    try out.print("if (rt.usesCommandFallback(ctx, r[{d}], ", .{receiver});
                    try out.string(item.selector);
                    try out.print(")) {{\n", .{});
                }
                try out.print("r[{d}] = try rt.sendCommandWords(ctx, r[{d}], ", .{ result, receiver });
                try out.string(item.program);
                try out.append(words.bytes.items);
                try out.append(";\n} else {\n");
                if (item.ordinary) |ordinary| {
                    const previous = f.command_receiver;
                    f.command_receiver = receiver;
                    defer f.command_receiver = previous;
                    const value = try f.expression(ordinary);
                    try out.print("r[{d}] = r[{d}];\n", .{ result, value });
                } else {
                    try out.append(if (item.forced)
                        "return ctx.fail(\"a quoted command name requires a CLI receiver\");\n"
                    else
                        "return ctx.fail(\"shell arguments require an unknown command message on a CLI receiver\");\n");
                }
                try out.append("}\n");
            },
            .index => |index| {
                const receiver = try f.expression(index.receiver);
                const key = try f.expression(index.key);
                try f.site(node);
                try out.print("r[{d}] = try rt.at(ctx, r[{d}], r[{d}]);\n", .{ result, receiver, key });
            },
            .invoke => |invoke| {
                const callee = try f.expression(invoke.callee);
                const values = try f.arguments(invoke.args);
                try f.site(node);
                try out.print("r[{d}] = try rt.call(ctx, r[{d}], frame.self, ", .{ result, callee });
                try f.argList(values);
                try out.append(");\n");
            },
            .unary => |unary| {
                const value = try f.operatorOperand(unary.operand);
                try f.site(node);
                try out.print("r[{d}] = try rt.unary(ctx, .{s}, r[{d}]);\n", .{ result, @tagName(unary.op), value });
            },
            .binary => |binary| {
                const left = if (binary.op == .logical_and or binary.op == .logical_or)
                    try f.expression(binary.a)
                else
                    try f.operatorOperand(binary.a);
                if (binary.op == .logical_and or binary.op == .logical_or) {
                    try out.print("r[{d}] = r[{d}];\nif ({s}rt.truth(r[{d}])) {{\n", .{ result, left, if (binary.op == .logical_or) "!" else "", left });
                    const right = try f.expression(binary.b);
                    try out.print("r[{d}] = r[{d}];\n}}\n", .{ result, right });
                } else {
                    const right = try f.operatorOperand(binary.b);
                    try f.site(node);
                    try out.print("r[{d}] = try rt.binary(ctx, .{s}, r[{d}], r[{d}]);\n", .{ result, @tagName(binary.op), left, right });
                }
            },
            .catch_expr => |item| {
                const id = f.temp();
                const returned = try std.fmt.allocPrint(f.program.a, "catch_return_{d}", .{id});
                const flow_value = try std.fmt.allocPrint(f.program.a, "catch_value_{d}", .{id});
                const broke = try std.fmt.allocPrint(f.program.a, "catch_break_{d}", .{id});
                const continued = try std.fmt.allocPrint(f.program.a, "catch_continue_{d}", .{id});
                const error_name = try std.fmt.allocPrint(f.program.a, "err_{d}", .{id});
                const count_name = try std.fmt.allocPrint(f.program.a, "count_{d}", .{id});
                const args_name = try std.fmt.allocPrint(f.program.a, "catch_args_{d}", .{id});
                const arm_name = try std.fmt.allocPrint(f.program.a, "catch_arm_{d}", .{id});
                const helper_flow: FlowNames = .{ .returned = "flow_return.*", .value = "flow_value.*", .broke = "flow_break.*", .continued = "flow_continue.*" };
                const saved_out = f.out;
                const saved_flow = f.catch_flow;
                const saved_operand_loops = f.operand_loops;
                const saved_frame_pointer = f.frame_pointer;
                const saved_return = f.flow_return_used;
                const saved_break = f.flow_break_used;
                const saved_continue = f.flow_continue_used;
                var operand_out: Buffer = .{ .a = f.program.a };
                f.out = operand_out;
                f.catch_flow = helper_flow;
                f.operand_loops = 0;
                f.frame_pointer = true;
                f.flow_return_used = false;
                f.flow_break_used = false;
                f.flow_continue_used = false;
                const operand = try f.expression(syntax.operatorOperand(item.operand));
                try f.out.print("return r[{d}];\n", .{operand});
                operand_out = f.out;
                f.out = saved_out;
                f.catch_flow = saved_flow;
                f.operand_loops = saved_operand_loops;
                f.frame_pointer = saved_frame_pointer;
                const used_return = f.flow_return_used;
                const used_break = f.flow_break_used;
                const used_continue = f.flow_continue_used;
                f.flow_return_used = saved_return;
                f.flow_break_used = saved_break;
                f.flow_continue_used = saved_continue;
                var extra_params: Buffer = .{ .a = f.program.a };
                var extra_args: Buffer = .{ .a = f.program.a };
                if (used_return) {
                    try extra_params.append(", flow_return: *bool, flow_value: *rt.Value");
                    try extra_args.print(", &{s}, &{s}", .{ returned, flow_value });
                }
                if (used_break) {
                    try extra_params.append(", flow_break: *bool");
                    try extra_args.print(", &{s}", .{broke});
                }
                if (used_continue) {
                    try extra_params.append(", flow_continue: *bool");
                    try extra_args.print(", &{s}", .{continued});
                }
                const helper = try f.program.catchOperand(operand_out.bytes.items, extra_params.bytes.items);
                if (used_return) try out.print("var {s} = false;\nvar {s}: rt.Value = .nil;\n", .{ returned, flow_value });
                if (used_break) try out.print("var {s} = false;\n", .{broke});
                if (used_continue) try out.print("var {s} = false;\n", .{continued});
                try out.print("r[{d}] = fn_{d}(ctx, {s}, self, args, {s}{s}) catch |{s}| {s}: {{\n", .{ result, helper, if (f.frame_pointer) "frame" else "&frame", if (f.frame_pointer) "r" else "&r", extra_args.bytes.items, error_name, arm_name });
                try out.print("if ({s} == error.Cancelled or {s} == error.OutOfMemory) return {s};\n", .{ error_name, error_name, error_name });
                const record = f.temp();
                try out.print("r[{d}] = try rt.recoverHost(ctx, {s});\n", .{ record, error_name });
                const handler = try f.expression(syntax.operatorOperand(item.handler));
                try out.print("if (rt.is(r[{d}], .closure)) {{\n", .{handler});
                try out.print("const {s} = @min(rt.arity(r[{d}]), 1);\n", .{ count_name, handler });
                try out.print("var {s} = [_]rt.Argument{{ .{{ .value = r[{d}] }} }};\n", .{ args_name, record });
                try out.print("r[{d}] = try rt.call(ctx, r[{d}], frame.self, {s}[0..{s}]);\n", .{ result, handler, args_name, count_name });
                try out.append("} else {\n");
                try out.print("r[{d}] = r[{d}];\n", .{ result, handler });
                try out.append("}\n");
                try out.print("break :{s} r[{d}];\n", .{ arm_name, result });
                try out.append("};\n");
                if (used_return) {
                    // Inside an enclosing catch operand the helper's return must
                    // propagate outward instead of leaving the operand early.
                    if (f.catch_flow) |outer| {
                        f.flow_return_used = true;
                        try out.print("if ({s} and rt.transfer()) {{ {s} = true; {s} = {s}; return .nil; }}\n", .{ returned, outer.returned, outer.value, flow_value });
                    } else {
                        try out.print("if ({s} and rt.transfer()) {{ r[{d}] = {s}; return r[{d}]; }}\n", .{ returned, result, flow_value, result });
                    }
                }
                if (used_break and f.loops != 0) {
                    // A loop outside the catch cannot be left from the helper, so a
                    // break in the operand travels through the enclosing flow flags.
                    const outer = if (f.operand_loops == 0) f.catch_flow else null;
                    if (outer) |flow| {
                        f.flow_break_used = true;
                        try out.print("if ({s} and rt.transfer()) {{ {s} = true; return .nil; }}\n", .{ broke, flow.broke });
                    } else {
                        try out.print("if ({s} and rt.transfer()) break;\n", .{broke});
                    }
                }
                if (used_continue and f.loops != 0) {
                    const outer = if (f.operand_loops == 0) f.catch_flow else null;
                    if (outer) |flow| {
                        f.flow_continue_used = true;
                        try out.print("if ({s} and rt.transfer()) {{ {s} = true; return .nil; }}\n", .{ continued, flow.continued });
                    } else {
                        try out.print("if ({s} and rt.transfer()) continue;\n", .{continued});
                    }
                }
            },
            .pipeline => |pipe| {
                const source = try f.expression(pipe.source);
                try out.print("r[{d}] = r[{d}];\n", .{ result, source });
                for (pipe.stages) |stage| {
                    const arg = if (stage.argument) |node_arg| try f.expression(node_arg) else null;
                    try f.location(stage.loc);
                    try out.print("r[{d}] = try rt.pipeline.step(ctx, r[{d}], .{s}, ", .{ result, result, @tagName(stage.op) });
                    try f.valueRef(arg);
                    try out.append(");\n");
                }
            },
            .assign => |assign| {
                const dest = try f.target(assign.target);
                const old = if (assign.op != .assign and assign.op != .default) try f.readTarget(dest) else null;
                var value = try f.expression(assign.value);
                if (old) |left| {
                    const updated = f.temp();
                    const op: Kind = switch (assign.op) {
                        .add_assign => .plus,
                        .sub_assign => .minus,
                        .mul_assign => .star,
                        .div_assign => .slash,
                        .rem_assign => .percent,
                        else => unreachable,
                    };
                    try f.site(node);
                    try out.print("r[{d}] = try rt.binary(ctx, .{s}, r[{d}], r[{d}]);\n", .{ updated, @tagName(op), left, value });
                    value = updated;
                }
                try f.site(node);
                try f.writeTarget(dest, value);
                try out.print("r[{d}] = r[{d}];\n", .{ result, value });
            },
            .increment => |inc| {
                const dest = try f.target(inc.target);
                const old = try f.readTarget(dest);
                const updated = f.temp();
                try f.site(node);
                try out.print("r[{d}] = try rt.binary(ctx, .plus, r[{d}], .{{ .integer = {d} }});\n", .{ updated, old, inc.amount });
                try f.writeTarget(dest, updated);
                try out.print("r[{d}] = r[{d}];\n", .{ result, if (inc.prefix) updated else old });
            },
            .function => try f.emitClosure(node, result, false),
            .class => |class| {
                const parent = if (class.parent) |item| try f.expression(item) else null;
                const ctor = if (class.constructor) |item| blk: {
                    const reg = f.temp();
                    try f.emitClosure(item, reg, true);
                    break :blk reg;
                } else null;
                try f.site(node);
                try out.print("r[{d}] = try rt.class(ctx, ", .{result});
                try f.valueRef(parent);
                try out.append(", ");
                try f.valueRef(ctor);
                try out.append(");\n");
            },
            .conditional => |branch| {
                const initial = if (branch.initial) |prefix| try f.expression(prefix) else null;
                try out.print("r[{d}] = ", .{result});
                try f.valueRef(initial);
                try out.append(";\n");
                const cond = try f.expression(branch.condition);
                try out.print("if (rt.truth(r[{d}])) {{\n", .{cond});
                const yes = try f.expression(branch.yes);
                try out.print("r[{d}] = r[{d}];\n}}", .{ result, yes });
                if (branch.no) |otherwise| {
                    try out.append(" else {\n");
                    const no = try f.expression(otherwise);
                    try out.print("r[{d}] = r[{d}];\n}}", .{ result, no });
                }
                try out.append("\n");
            },
            .loop => |loop| {
                try out.print("r[{d}] = .nil;\nwhile (rt.transfer()) {{\n", .{result});
                try f.site(node);
                try out.append("try ctx.checkpoint();\n");
                if (loop.condition) |condition| {
                    const cond = try f.expression(condition);
                    try out.print("if (!rt.truth(r[{d}])) break;\n", .{cond});
                }
                f.loops += 1;
                defer f.loops -= 1;
                if (f.catch_flow != null) {
                    f.operand_loops += 1;
                    defer f.operand_loops -= 1;
                }
                const body = try f.expression(loop.body);
                try out.print("r[{d}] = r[{d}];\n}}\n", .{ result, body });
            },
            .return_ => |value| {
                const ret = try f.expression(value);
                if (f.catch_flow) |flow| {
                    f.flow_return_used = true;
                    try out.print("if (rt.transfer()) {{ {s} = true; {s} = r[{d}]; return .nil; }}\n", .{ flow.returned, flow.value, ret });
                } else {
                    try out.print("if (rt.transfer()) return r[{d}];\n", .{ret});
                }
                try out.print("r[{d}] = .nil;\n", .{result});
            },
            .break_, .continue_ => {
                if (f.loops == 0) return f.program.fail(node, "loop control outside a loop");
                var deferred = false;
                if (f.catch_flow) |flow| if (f.operand_loops == 0) {
                    const is_break = node.data == .break_;
                    const flag = if (is_break) flow.broke else flow.continued;
                    if (is_break) f.flow_break_used = true else f.flow_continue_used = true;
                    // Returning keeps later operand statements from running after the jump.
                    try out.print("if (rt.transfer()) {{ {s} = true; return .nil; }}\n", .{flag});
                    deferred = true;
                };
                if (!deferred) try out.print("if (rt.transfer()) {s};\n", .{if (node.data == .break_) "break" else "continue"});
                try out.print("r[{d}] = .nil;\n", .{result});
            },
            .load_as => |item| {
                const loader = f.program.loader;
                if (item.path.data == .string and isStaticName(f.program.statics, item.path.data.string)) {
                    // Static registry wins over every file-based resolution.
                    try f.site(node);
                    try f.staticLoad(result, item.path.data.string);
                } else if (blk: {
                    const path = if (loader.cup) |cup|
                        try cup(loader.context, f.program.a, f.program.path, item.path.data.string)
                    else
                        null;
                    break :blk path;
                }) |path| {
                    try f.site(node);
                    try f.compiledLoad(result, path);
                } else if (try loader.load(loader.context, f.program.a, f.program.path, item.path.data.string)) |source| {
                    const module = try f.program.module(source, node, .cup);
                    try f.site(node);
                    try f.sourceLoad(result, source, module, "cup");
                } else if (!try f.homeLoad(node, result, item.path.data.string)) {
                    // An unresolved literal path behaves like a bare load the
                    // compiler cannot embed: the runtime `load` send produces
                    // the diagnostic instead of silently binding nil.
                    const path = try f.literalString(item.path.data.string);
                    try f.site(node);
                    try f.out.print("r[{d}] = try rt.send(ctx, ctx.lobby, \"load\", &.{{ .{{ .value = r[{d}] }} }});\n", .{ result, path });
                }
                // The alias stores the cup exactly like an assignment target
                // (the binder's classification hangs on this node).
                const dest: Target = if (f.unit.locals.get(node)) |local|
                    .{ .local = local }
                else
                    .{ .global = item.alias };
                try f.writeTarget(dest, result);
            },
            .@"export" => try out.print("r[{d}] = .nil;\n", .{result}),
        }
        return result;
    }

    /// The load of a name that no file answers: a Zig cup of the home or an
    /// installed one, linked in like an `--ext` one, or the reason it cannot
    /// be loaded.
    fn homeLoad(f: *Function, node: *Node, result: usize, name: []const u8) front.Error!bool {
        const loader = f.program.loader;
        if (f.program.linked) |linked| if (loader.ext) |ext| if (try ext(loader.context, f.program.a, f.program.path, name)) |source| {
            for (linked.items) |other| {
                if (!std.mem.eql(u8, other.name, name)) continue;
                if (!std.mem.eql(u8, other.source, source.text))
                    return f.program.fail(node, try std.fmt.allocPrint(f.program.a, "this program has two cups named {s}; rename one of them", .{name}));
                break;
            } else try linked.append(f.program.a, .{ .name = name, .source = source.text });
            try f.site(node);
            try f.staticLoad(result, name);
            return true;
        };
        if (loader.missing) |missing| if (try missing(loader.context, f.program.a, f.program.path, name)) |reason|
            return f.program.fail(node, reason);
        return false;
    }

    /// `--shared`: the load of the library `file`.
    fn sharedLoad(f: *Function, result: usize, file: []const u8, key: []const u8, how: []const u8) front.Error!void {
        const dep = if (std.mem.eql(u8, how, "compiled")) try std.mem.concat(f.program.a, u8, &.{ "/", file }) else file;
        try f.program.shared.?.deps.append(f.program.a, dep);
        try f.out.print("r[{d}] = try rt.loadCup(ctx, ", .{result});
        try f.out.string(file);
        try f.out.append(", ");
        try f.out.string(key);
        try f.out.print(", .{s});\n", .{how});
    }

    fn staticLoad(f: *Function, result: usize, name: []const u8) front.Error!void {
        if (f.program.shared != null)
            return f.sharedLoad(result, try std.mem.concat(f.program.a, u8, &.{ name, ".cup" }), name, "extension");
        try f.out.print("r[{d}] = try rt.loadStaticCup(ctx, ", .{result});
        try f.out.string(name);
        try f.out.append(");\n");
    }

    fn compiledLoad(f: *Function, result: usize, path: []const u8) front.Error!void {
        if (f.program.shared) |shared| {
            try shared.prebuilt.append(f.program.a, path);
            return f.sharedLoad(result, std.fs.path.basename(path), "", "compiled");
        }
        try f.out.print("r[{d}] = try rt.loadCompiledCup(ctx, ", .{result});
        try f.out.string(path);
        try f.out.append(");\n");
    }

    /// The load of a source unit, `bare` or `as` by the site.
    fn sourceLoad(f: *Function, result: usize, source: front.Source, module: ModuleRef, how: []const u8) front.Error!void {
        if (f.program.shared) |shared| return f.sharedLoad(result, shared.files.get(source.path).?, source.path, how);
        try f.out.print("r[{d}] = try rt.run{s}(ctx, .{{ .native = fn_{d} }}, ", .{ result, if (std.mem.eql(u8, how, "bare")) "Bare" else "Cup", module.id });
        try f.out.string(source.path);
        try f.out.append(", ");
        try f.out.append(module.meta);
        try f.out.append(");\n");
    }

    fn operatorOperand(f: *Function, node: *Node) front.Error!usize {
        return f.expression(syntax.operatorOperand(node));
    }

    fn emitClosure(f: *Function, node: *Node, result: usize, constructor: bool) front.Error!void {
        // The binder already resolved this closure's signature, body, slots,
        // and constructor flag; the emitter makes no binding decisions.
        _ = constructor;
        const info = f.unit.functions.get(node).?;
        const id = try f.program.function(f.unit, info);
        const defaults = try f.program.a.alloc(?usize, info.params.len);
        for (info.params, defaults) |param, *reg| {
            reg.* = if (param.default) |value| try f.expression(value) else null;
        }
        try f.site(node);
        try f.out.print("r[{d}] = try rt.closure(ctx, fn_{d}, frame.env, &.{{", .{ result, id });
        for (info.params, defaults) |param, default| {
            try f.out.append(".{ .name = ");
            try f.out.string(param.name);
            try f.out.print(", .optional = {}, .default = ", .{param.optional});
            if (default) |reg| try f.valueRef(reg) else {
                const type_name = param.type_name orelse "";
                if (std.mem.eql(u8, type_name, "N") or std.mem.eql(u8, type_name, "I"))
                    try f.out.append(".{ .integer = 0 }")
                else if (std.mem.eql(u8, type_name, "S"))
                    try f.out.append(".{ .string = \"\" }")
                else
                    try f.out.append(".nil");
            }
            try f.out.append(", .type_name = ");
            try f.out.string(param.type_name orelse "");
            try f.out.append(" },");
        }
        try f.out.append("});\n");
    }

    fn literalString(f: *Function, text: []const u8) front.Error!usize {
        const result = f.temp();
        try f.out.print("r[{d}] = .{{ .string = ", .{result});
        try f.out.string(text);
        try f.out.append(" };\n");
        return result;
    }

    fn valueRef(f: *Function, reg: ?usize) front.Error!void {
        if (reg) |value| try f.out.print("r[{d}]", .{value}) else try f.out.append(".nil");
    }

    const Argument = struct { reg: usize, name: ?[]const u8 };

    fn arguments(f: *Function, nodes: []*Node) front.Error![]Argument {
        const list = try f.program.a.alloc(Argument, nodes.len);
        for (nodes, list) |node, *arg| {
            if (namedArg(node)) |assign| {
                arg.* = .{ .name = bareName(assign.target) orelse return f.program.fail(node, "expected a named argument"), .reg = try f.expression(assign.value) };
            } else arg.* = .{ .reg = try f.expression(node), .name = null };
        }
        return list;
    }

    fn argList(f: *Function, args: []const Argument) front.Error!void {
        try f.out.append("&.{");
        for (args) |arg| {
            try f.out.print(".{{ .value = r[{d}]", .{arg.reg});
            if (arg.name) |name| {
                try f.out.append(", .name = ");
                try f.out.string(name);
            }
            try f.out.append(" },");
        }
        try f.out.append("}");
    }

    fn message(f: *Function, node: *Node, msg: Node.Message, result: usize) front.Error!void {
        if (msg.receiver == null and !msg.path and !msg.query and
            std.mem.eql(u8, msg.name, "load") and f.unit.locals.get(node) == null)
        {
            if (msg.args) |args| if (args.len == 1 and args[0].data == .string) {
                if (isStaticName(f.program.statics, args[0].data.string)) {
                    // Static registry wins over every file-based resolution.
                    try f.site(node);
                    try f.staticLoad(result, args[0].data.string);
                    // A bare load keeps the classic merge-into-lobby behavior
                    // (BOOK.md §17); the `load ... as` form above merges nothing.
                    try f.out.print("try rt.mergeCup(ctx, r[{d}]);\n", .{result});
                    return;
                }
                const loader = f.program.loader;
                if (loader.cup) |cup| {
                    if (try cup(loader.context, f.program.a, f.program.path, args[0].data.string)) |path| {
                        try f.site(node);
                        try f.compiledLoad(result, path);
                        try f.out.print("try rt.mergeCup(ctx, r[{d}]);\n", .{result});
                        return;
                    }
                }
                if (try loader.load(loader.context, f.program.a, f.program.path, args[0].data.string)) |source| {
                    const module = try f.program.module(source, node, if (source.cup) .cup else .bare_load);
                    try f.site(node);
                    try f.sourceLoad(result, source, module, if (source.cup) "cup" else "bare");
                    if (source.cup) try f.out.print("try rt.mergeCup(ctx, r[{d}]);\n", .{result});
                    return;
                }
                if (try f.homeLoad(node, result, args[0].data.string)) {
                    try f.out.print("try rt.mergeCup(ctx, r[{d}]);\n", .{result});
                    return;
                }
            };
        }
        if (msg.receiver) |source| {
            if (source.data == .string and std.mem.eql(u8, msg.name, "eval") and !msg.path and !msg.query and
                (msg.args == null or msg.args.?.len == 0))
            {
                // Literal eval has a complete source body at compile time.
                if (f.program.eval_depth == 32) return f.program.fail(node, "literal eval nesting is too deep");
                f.program.eval_depth += 1;
                defer f.program.eval_depth -= 1;
                const tree = front.parse(f.program.a, source.data.string, f.program.diagnostic) catch |err| {
                    if (err == error.Syntax) f.program.diagnostic.loc = node.loc;
                    return err;
                };
                // The unit path stays the caller's path: literal eval reports
                // binding errors against the enclosing source, as before.
                const eval_unit = try binder.bind(f.program.a, f.program.path, tree, .eval, f.program.diagnostic, null);
                const id = try f.program.function(&eval_unit, eval_unit.root);
                try f.site(node);
                try f.out.print("r[{d}] = try fn_{d}(ctx, null, ctx.lobby, &.{{}});\n", .{ result, id });
                return;
            }
        }
        const receiver = if (msg.receiver) |recv| try f.expression(recv) else try f.selfReg();
        if (msg.path) {
            try f.out.print("r[{d}] = rt.getPath(r[{d}], ", .{ result, receiver });
            try f.out.string(msg.name);
            try f.out.append(");\n");
            if (msg.query) try f.out.print("r[{d}] = .{{ .boolean = rt.truth(r[{d}]) }};\n", .{ result, result });
            return;
        }
        if (msg.receiver == null and std.mem.eql(u8, msg.name, "self") and msg.args == null) {
            try f.out.print("r[{d}] = frame.self;\n", .{result});
            return;
        }
        if (msg.receiver == null) {
            if (f.unit.locals.get(node)) |local| {
                try f.out.print("r[{d}] = frame.env.get({d}, {d});\n", .{ result, local.depth, local.index });
                if (msg.args) |nodes| {
                    const values = try f.arguments(nodes);
                    try f.site(node);
                    try f.out.print("r[{d}] = try rt.call(ctx, r[{d}], frame.self, ", .{ result, result });
                    try f.argList(values);
                    try f.out.append(");\n");
                }
                if (msg.query and msg.args == null) try f.out.print("r[{d}] = .{{ .boolean = rt.truth(r[{d}]) }};\n", .{ result, result });
                return;
            }
        }

        try f.site(node);
        if (msg.query) {
            if (msg.args == null) try f.out.print("r[{d}] = .{{ .boolean = rt.hasMessage(ctx, r[{d}], ", .{ result, receiver }) else try f.out.print("r[{d}] = .nil;\nif (rt.hasMessage(ctx, r[{d}], ", .{ result, receiver });
            try f.out.string(msg.name);
            if (msg.args == null) {
                try f.out.append(") };\n");
                return;
            }
            try f.out.append(")) {\n");
        }
        const args = if (msg.args) |nodes| try f.arguments(nodes) else &.{};
        try f.site(node);
        try f.out.print("r[{d}] = try rt.{s}(ctx, r[{d}], ", .{ result, if (msg.receiver == null) "sendImplicit" else "send", receiver });
        try f.out.string(msg.name);
        try f.out.append(", ");
        if (msg.args != null) try f.argList(args) else try f.out.append("null");
        try f.out.append(");\n");
        if (msg.query) try f.out.append("}\n");
    }

    fn target(f: *Function, node: *Node) front.Error!Target {
        // The binder already validated every assignment and increment target,
        // including the uppercase-initial classification, so this only lowers
        // the shape the binder accepted.
        switch (node.data) {
            .name => |msg| {
                if (msg.path) return .{ .path = .{ .receiver = if (msg.receiver) |recv| try f.expression(recv) else null, .name = msg.name } };
                const basic: Target = if (msg.receiver) |recv|
                    .{ .member = .{ .receiver = try f.expression(recv), .name = msg.name } }
                else if (f.unit.locals.get(node)) |local|
                    .{ .local = local }
                else
                    .{ .global = msg.name };
                if (msg.args) |args| {
                    if (args.len != 1) return f.program.fail(node, "indexed assignment requires one key");
                    const recv = try f.readTarget(basic);
                    const key = try f.expression(args[0]);
                    return .{ .index = .{ .receiver = recv, .key = key } };
                }
                return basic;
            },
            .index => |index| {
                const receiver = try f.expression(index.receiver);
                const key = try f.expression(index.key);
                return .{ .index = .{ .receiver = receiver, .key = key } };
            },
            .invoke => |invoke| {
                if (invoke.args.len != 1) return f.program.fail(node, "indexed assignment requires one key");
                const receiver = try f.expression(invoke.callee);
                const key = try f.expression(invoke.args[0]);
                return .{ .index = .{ .receiver = receiver, .key = key } };
            },
            else => return f.program.fail(node, "invalid assignment target"),
        }
    }

    fn readTarget(f: *Function, dest: Target) front.Error!usize {
        const result = f.temp();
        switch (dest) {
            .local => |local| try f.out.print("r[{d}] = frame.env.get({d}, {d});\n", .{ result, local.depth, local.index }),
            .global => |name| {
                try f.out.print("r[{d}] = try rt.send(ctx, ctx.lobby, ", .{result});
                try f.out.string(name);
                try f.out.append(", null);\n");
            },
            .member => |member| {
                try f.out.print("r[{d}] = try rt.send(ctx, r[{d}], ", .{ result, member.receiver });
                try f.out.string(member.name);
                try f.out.append(", null);\n");
            },
            .path => |path| {
                try f.out.print("r[{d}] = rt.getPath(", .{result});
                if (path.receiver) |reg| try f.valueRef(reg) else try f.out.append("frame.self");
                try f.out.append(", ");
                try f.out.string(path.name);
                try f.out.append(");\n");
            },
            .index => |index| try f.out.print("r[{d}] = try rt.at(ctx, r[{d}], r[{d}]);\n", .{ result, index.receiver, index.key }),
        }
        return result;
    }

    fn writeTarget(f: *Function, dest: Target, value: usize) front.Error!void {
        switch (dest) {
            .local => |local| try f.out.print("frame.env.set({d}, {d}, r[{d}]);\n", .{ local.depth, local.index, value }),
            .global => |name| {
                try f.out.append("try rt.define(ctx, ctx.lobby, ");
                try f.out.string(name);
                try f.out.print(", r[{d}]);\n", .{value});
            },
            .member => |member| {
                try f.out.print("try rt.define(ctx, r[{d}], ", .{member.receiver});
                try f.out.string(member.name);
                try f.out.print(", r[{d}]);\n", .{value});
            },
            .path => |path| {
                try f.out.append("try rt.setPath(ctx, ");
                if (path.receiver) |reg| try f.valueRef(reg) else try f.out.append("frame.self");
                try f.out.append(", ");
                try f.out.string(path.name);
                try f.out.print(", r[{d}]);\n", .{value});
            },
            .index => |index| try f.out.print("try rt.put(ctx, r[{d}], r[{d}], r[{d}], false);\n", .{ index.receiver, index.key, value }),
        }
    }
};
