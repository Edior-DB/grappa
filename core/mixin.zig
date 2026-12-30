// `extend` and user mixins (plans/mixins.md).
const std = @import("std");
const rt = @import("runtime.zig");
const relalg = @import("relalg.zig");
const cli = @import("cli.zig");
const Value = rt.Value;
const Context = rt.Context;
const Failure = rt.Failure;

pub fn extend(ctx: *Context, recv: Value, args: []const rt.Argument) Failure!Value {
    if (rt.is(recv, .cli) or (args.len == 1 and rt.is(args[0].value, .cli_mixin)))
        return cli.extend(ctx, recv, args);
    if (args.len == 1 and args[0].name == null and rt.isMixin(args[0].value))
        return apply(ctx, recv, args[0].value);
    return relalg.extend(ctx, recv, args);
}

/// `Mixin(requires=(...), overrides=(...))`. The mixin keeps private copies of
/// the names, so later changes to the caller's tuples have no effect.
pub fn create(ctx: *Context, args: []const rt.Argument) Failure!Value {
    var requires: ?[]const Value = null;
    var overrides: ?[]const Value = null;
    for (args, 0..) |arg, index| {
        const key = arg.name orelse if (index == 0) "requires" else "";
        if (std.mem.eql(u8, key, "requires")) {
            if (requires != null) return ctx.fail("duplicate argument");
            requires = try messageNames(ctx, arg.value, "Mixin requires expects a tuple of message names");
        } else if (std.mem.eql(u8, key, "overrides")) {
            if (overrides != null) return ctx.fail("duplicate argument");
            overrides = try messageNames(ctx, arg.value, "Mixin overrides expects a tuple of message names");
        } else return ctx.fail("Mixin accepts only requires and overrides");
    }
    const required = try ctx.a.dupe(Value, requires orelse &.{});
    errdefer ctx.a.free(required);
    const overridden = try ctx.a.dupe(Value, overrides orelse &.{});
    errdefer ctx.a.free(overridden);
    return .{ .object = try ctx.object(.{ .class = .{ .requires = required, .overrides = overridden } }) };
}

/// The items of a tuple of non-empty strings; `nil` is none.
fn messageNames(ctx: *Context, given: Value, refused: []const u8) Failure![]const Value {
    if (given == .nil) return &.{};
    if (!rt.is(given, .collection) or given.object.payload.collection.table) return ctx.fail(refused);
    const names = given.object.payload.collection.items.items;
    for (names) |name| {
        const word = rt.text(name) orelse return ctx.fail(refused);
        if (word.len == 0) return ctx.fail(refused);
    }
    return names;
}

/// Add `mixin` to a class once every required name is answered and none of its
/// messages collides; a refused `extend` leaves both unchanged.
fn apply(ctx: *Context, recv: Value, mixin: Value) Failure!Value {
    if (!extendable(ctx, recv)) return ctx.fail("a mixin extends a class");
    const klass = &recv.object.payload.class;
    for (klass.mixins.items) |applied| if (applied.object == mixin.object) return recv;

    const probe = try probeOf(ctx, recv);
    const spec = &mixin.object.payload.class;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(ctx.a);
    for (spec.requires.?) |required| {
        const name = rt.text(required).?;
        if (rt.chainMethod(recv, name, mixin.object) != null or answersItself(ctx, probe, name)) continue;
        try names.append(ctx.a, name);
    }
    if (names.items.len > 0) return refuse(ctx, spec.name, "requires", names.items);

    var members = spec.members.keyIterator();
    while (members.next()) |name| {
        if (collides(ctx, recv, probe, mixin, name.*)) try names.append(ctx.a, name.*);
    }
    if (names.items.len > 0) {
        std.mem.sort([]const u8, names.items, {}, lessThan);
        return refuse(ctx, spec.name, "collides with", names.items);
    }

    try klass.mixins.ensureUnusedCapacity(ctx.a, 1);
    try spec.takers.ensureUnusedCapacity(ctx.a, 1);
    klass.mixins.appendAssumeCapacity(mixin);
    spec.takers.appendAssumeCapacity(recv);
    return recv;
}

/// Before `name` is stored in `target`: a cup must not replace a message of a
/// built-in kind, and a message new to a mixin must not collide in any class
/// that took it.
pub fn checkDefinition(ctx: *Context, target: Value, name: []const u8) Failure!void {
    if (ctx.home) |cup| try checkKind(ctx, cup, target, name);
    const spec = &target.object.payload.class;
    if (spec.takers.items.len == 0 or spec.members.contains(name)) return;
    for (spec.takers.items) |taker| {
        const probe = try probeOf(ctx, taker);
        if (collides(ctx, taker, probe, target, name))
            return refuse(ctx, spec.name, "collides with", &.{name});
    }
}

pub const BuiltinKind = struct { name: []const u8, meta: bool };

/// The built-in kind that `target` is, or is the metaclass of; else null.
pub fn builtinKind(ctx: *Context, target: Value) ?BuiltinKind {
    if (!rt.is(target, .class)) return null;
    for (ctx.kinds) |kind| {
        if (rt.equal(target, kind)) return .{ .name = kindName(kind), .meta = false };
    }
    for (ctx.kinds) |kind| {
        if (rt.equal(target, kind.object.payload.class.meta)) return .{ .name = kindName(kind), .meta = true };
    }
    return null;
}

fn kindName(kind: Value) []const u8 {
    const name = kind.object.payload.class.name;
    return if (name.len == 0) "Object" else name;
}

/// Only `members` count, of the kind and its parents, unless `cup` put them there.
fn checkKind(ctx: *Context, cup: *rt.Object, target: Value, name: []const u8) Failure!void {
    const kind = builtinKind(ctx, target) orelse return;
    var current = target;
    while (rt.is(current, .class)) : (current = current.object.payload.class.parent) {
        const info = &current.object.payload.class;
        if (!info.members.contains(name) or info.owners.get(name) == cup) continue;
        return ctx.failFmt("{s} collides with: {s}{s} {s}", .{
            cupName(ctx, cup), kind.name, if (kind.meta) " meta" else "", name,
        });
    }
}

/// The file name of `cup` without folder and extensions.
pub fn cupName(ctx: *Context, cup: *rt.Object) []const u8 {
    var entries = ctx.cups.iterator();
    const path = while (entries.next()) |entry| {
        if (entry.value_ptr.*.object == cup) break entry.key_ptr.*;
    } else if (ctx.load_depth > 0) ctx.loading[ctx.load_depth - 1] else return "cup";
    const file = std.fs.path.basename(path);
    for ([_][]const u8{ ".bare.cup", ".cup", ".pn" }) |extension| {
        if (std.mem.endsWith(u8, file, extension)) return file[0 .. file.len - extension.len];
    }
    return file;
}

/// Take back every message `cup` put on a built-in kind, when its load fails.
pub fn retract(ctx: *Context, cup: *rt.Object) void {
    for (ctx.kinds) |kind| {
        retractFrom(kind, cup);
        const meta = kind.object.payload.class.meta;
        if (rt.is(meta, .class)) retractFrom(meta, cup);
    }
}

fn retractFrom(klass: Value, cup: *rt.Object) void {
    const info = &klass.object.payload.class;
    // One at a time: the map is not changed while it is iterated.
    while (true) {
        var entries = info.owners.iterator();
        const name = while (entries.next()) |entry| {
            if (entry.value_ptr.* == cup) break entry.key_ptr.*;
        } else return;
        _ = info.members.remove(name);
        _ = info.owners.remove(name);
    }
}

/// An instance of `klass`: what instances answer is asked of one, never of
/// `hasMessage`, which would also count globals.
fn probeOf(ctx: *Context, klass: Value) Failure!Value {
    const probe: Value = .{ .object = try ctx.object(.{ .instance = .{ .type = klass } }) };
    var current = klass;
    while (rt.is(current, .class)) : (current = current.object.payload.class.parent) {
        if (current.object.relational) probe.object.relational = true;
    }
    return probe;
}

/// Whether a relational operation or a builtin answers `name` on `probe`.
fn answersItself(ctx: *Context, probe: Value, name: []const u8) bool {
    return relalg.method(probe, name) != null or rt.supportsName(ctx, probe, name);
}

/// Whether `klass` cannot take the message `name` from `mixin`. Its own members
/// and earlier mixins always count; the rest only unless `mixin` overrides it.
fn collides(ctx: *Context, klass: Value, probe: Value, mixin: Value, name: []const u8) bool {
    const info = &klass.object.payload.class;
    if (info.members.contains(name)) return true;
    for (info.mixins.items) |applied| if (applied.object.payload.class.members.contains(name)) return true;
    for (mixin.object.payload.class.overrides) |item| if (std.mem.eql(u8, rt.text(item).?, name)) return false;
    // A parent may have taken the same mixin: that is no collision.
    return rt.chainMethod(info.parent, name, mixin.object) != null or answersItself(ctx, probe, name);
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Fail with `MIXIN WHAT: a, b`, cut with `...` when the buffer is full.
pub fn refuse(ctx: *Context, mixin: []const u8, what: []const u8, names: []const []const u8) Failure {
    var out = std.Io.Writer.fixed(&ctx.message_buffer);
    var truncated = false;
    out.print("{s} {s}: ", .{ if (mixin.len == 0) "mixin" else mixin, what }) catch {
        truncated = true;
    };
    for (names, 0..) |name, index| {
        if (index > 0) out.writeAll(", ") catch {
            truncated = true;
        };
        out.writeAll(name) catch {
            truncated = true;
        };
    }
    if (truncated) {
        var end = ctx.message_buffer.len - 3;
        while (ctx.message_buffer[end] & 0xC0 == 0x80) end -= 1;
        @memcpy(ctx.message_buffer[end..][0..3], "...");
        return ctx.fail(ctx.message_buffer[0 .. end + 3]);
    }
    return ctx.fail(out.buffered());
}

/// A class made with `Class`: not a mixin, a metaclass or a built-in kind.
fn extendable(ctx: *Context, value: Value) bool {
    if (!rt.is(value, .class)) return false;
    const info = &value.object.payload.class;
    if (info.is_meta or info.requires != null) return false;
    for (ctx.kinds) |builtin| if (rt.equal(value, builtin)) return false;
    return true;
}
