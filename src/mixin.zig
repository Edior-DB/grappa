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

/// `Mixin(requires=(...))`. The mixin keeps a private copy of the names, so
/// later changes to the caller's tuple have no effect.
pub fn create(ctx: *Context, args: []const rt.Argument) Failure!Value {
    if (args.len > 1 or (args.len == 1 and args[0].name != null and !std.mem.eql(u8, args[0].name.?, "requires")))
        return ctx.fail("Mixin accepts only requires");
    var names: []const Value = &.{};
    if (args.len == 1 and args[0].value != .nil) {
        const given = args[0].value;
        const refused = "Mixin requires expects a tuple of message names";
        if (!rt.is(given, .collection) or given.object.payload.collection.table) return ctx.fail(refused);
        names = given.object.payload.collection.items.items;
        for (names) |name| {
            const word = rt.text(name) orelse return ctx.fail(refused);
            if (word.len == 0) return ctx.fail(refused);
        }
    }
    const copy = try ctx.a.dupe(Value, names);
    errdefer ctx.a.free(copy);
    return .{ .object = try ctx.object(.{ .class = .{ .requires = copy } }) };
}

/// Add `mixin` to a class once every required name is answered; a refused
/// `extend` leaves the class unchanged.
fn apply(ctx: *Context, recv: Value, mixin: Value) Failure!Value {
    if (!extendable(ctx, recv)) return ctx.fail("a mixin extends a class");
    const klass = &recv.object.payload.class;
    for (klass.mixins.items) |applied| if (applied.object == mixin.object) return recv;

    // What instances of the class answer is asked of one, never of
    // `hasMessage`: that would also count globals.
    const probe: Value = .{ .object = try ctx.object(.{ .instance = .{ .type = recv } }) };
    var current = recv;
    while (rt.is(current, .class)) : (current = current.object.payload.class.parent) {
        if (current.object.relational) probe.object.relational = true;
    }

    const spec = &mixin.object.payload.class;
    var out = std.Io.Writer.fixed(&ctx.message_buffer);
    var missing = false;
    var truncated = false;
    for (spec.requires.?) |required| {
        const name = rt.text(required).?;
        if (rt.chainMethod(recv, name, mixin.object) != null or relalg.method(probe, name) != null or
            rt.supportsName(ctx, probe, name)) continue;
        if (missing)
            out.writeAll(", ") catch {
                truncated = true;
            }
        else
            out.print("{s} requires: ", .{if (spec.name.len == 0) "mixin" else spec.name}) catch {
                truncated = true;
            };
        missing = true;
        out.writeAll(name) catch {
            truncated = true;
        };
    }
    if (missing) {
        if (truncated) {
            var end = ctx.message_buffer.len - 3;
            while (ctx.message_buffer[end] & 0xC0 == 0x80) end -= 1;
            @memcpy(ctx.message_buffer[end..][0..3], "...");
            return ctx.fail(ctx.message_buffer[0 .. end + 3]);
        }
        return ctx.fail(out.buffered());
    }
    try klass.mixins.append(ctx.a, mixin);
    return recv;
}

/// A class made with `Class`: not a mixin, a metaclass or a built-in kind.
fn extendable(ctx: *Context, value: Value) bool {
    if (!rt.is(value, .class)) return false;
    const info = &value.object.payload.class;
    if (info.is_meta or info.requires != null) return false;
    for (ctx.kinds) |builtin| if (rt.equal(value, builtin)) return false;
    return true;
}
