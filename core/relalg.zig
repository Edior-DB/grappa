// Relational operations exposed by the relalg mixin.
const std = @import("std");
const rt = @import("runtime.zig");
const mixins = @import("mixin.zig");
const Value = rt.Value;
const Context = rt.Context;
const Failure = rt.Failure;
const Allocator = std.mem.Allocator;

pub const Operation = enum { select, filter, rename, join, leftjoin, cross, union_, intersect, difference, distinct, count, sum };

const methods = std.StaticStringMap(Operation).initComptime(.{
    .{ "select", .select },       .{ "project", .select },        .{ "filter", .filter },
    .{ "where", .filter },        .{ "rename", .rename },         .{ "join", .join },
    .{ "leftjoin", .leftjoin },   .{ "cross", .cross },           .{ "union", .union_ },
    .{ "intersect", .intersect }, .{ "difference", .difference }, .{ "distinct", .distinct },
    .{ "count", .count },         .{ "sum", .sum },
});

/// The message names of the operations.
pub fn operationNames() []const []const u8 {
    return methods.keys();
}

pub fn canExtend(ctx: *Context, value: Value) bool {
    if (rt.is(value, .collection)) return true;
    if (rt.is(value, .instance)) return !rt.equal(value, ctx.lobby);
    if (!rt.is(value, .class) or value.object.payload.class.is_meta or rt.isMixin(value)) return false;
    for (ctx.kinds) |builtin| if (rt.equal(value, builtin)) return false;
    return true;
}

pub fn extend(ctx: *Context, value: Value, args: []const rt.Argument) Failure!Value {
    if (args.len != 1 or args[0].name != null or !rt.is(args[0].value, .relational_mixin))
        return ctx.fail("extend expects a mixin");
    if (!canExtend(ctx, value)) return ctx.fail("relalg requires a record, a tuple of records, or a record declaration");
    if (!value.object.relational) try checkMixins(ctx, value);
    if (!rt.is(value, .class)) {
        var arena = std.heap.ArenaAllocator.init(ctx.a);
        defer arena.deinit();
        var roots: rt.Roots = .{ .values = &.{value} };
        roots.push(ctx);
        defer roots.pop(ctx);
        _ = try readRelation(ctx, arena.allocator(), value);
    }
    value.object.relational = true;
    return value;
}

/// A relational operation must not take over a message that a mixin of the
/// class chain answers, unless that mixin's `overrides` names it.
fn checkMixins(ctx: *Context, value: Value) Failure!void {
    const start = if (rt.is(value, .instance)) value.object.payload.instance.type else value;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(ctx.a);
    for (methods.keys()) |name| {
        if (takesFromMixin(start, name)) try names.append(ctx.a, name);
    }
    if (names.items.len == 0) return;
    std.mem.sort([]const u8, names.items, {}, mixins.lessThan);
    return mixins.refuse(ctx, "relalg", "collides with", names.items);
}

/// Whether what answers `name` on the chain of `start` is a mixin that does not
/// override it. The order is that of `rt.chainMethod`.
fn takesFromMixin(start: Value, name: []const u8) bool {
    var current = start;
    while (rt.is(current, .class)) : (current = current.object.payload.class.parent) {
        const info = &current.object.payload.class;
        if (info.members.contains(name)) return false;
        var index = info.mixins.items.len;
        while (index > 0) {
            index -= 1;
            const mixin = &info.mixins.items[index].object.payload.class;
            if (!mixin.members.contains(name)) continue;
            for (mixin.overrides) |item| if (std.mem.eql(u8, rt.text(item).?, name)) return false;
            return true;
        }
    }
    return false;
}

pub fn method(value: Value, name: []const u8) ?Operation {
    if (!(rt.is(value, .collection) or rt.is(value, .instance)) or !value.object.relational) return null;
    return methods.get(name);
}

const Relation = struct {
    rows: []const Value,
    // A raw empty tuple has no schema, while an empty derived relation can have columns.
    columns: ?[]const Value,
};

fn tuple(value: Value) ?[]const Value {
    if (!rt.is(value, .collection) or value.object.payload.collection.table) return null;
    return value.object.payload.collection.items.items;
}

fn isRecord(ctx: *Context, value: Value) bool {
    if (rt.is(value, .collection)) return value.object.payload.collection.table;
    return rt.is(value, .instance) and !rt.equal(value, ctx.lobby);
}

fn field(row: Value, key: Value) ?Value {
    if (rt.is(row, .instance)) return row.object.payload.instance.fields.get(rt.text(key).?);
    for (row.object.payload.collection.entries.items) |entry| {
        if (rt.equal(entry.key, key)) return entry.value;
    }
    return null;
}

fn byName(_: void, left: Value, right: Value) bool {
    return std.mem.order(u8, rt.text(left).?, rt.text(right).?) == .lt;
}

fn recordColumns(ctx: *Context, a: Allocator, row: Value) Failure![]const Value {
    if (!isRecord(ctx, row)) return ctx.fail("relalg rows must be named tables or record instances");
    if (rt.is(row, .instance)) {
        const fields = &row.object.payload.instance.fields;
        const columns = try a.alloc(Value, fields.count());
        var names = fields.keyIterator();
        for (columns) |*column| column.* = .{ .string = names.next().?.* };
        std.mem.sort(Value, columns, {}, byName);
        return columns;
    }
    const entries = row.object.payload.collection.entries.items;
    const columns = try a.alloc(Value, entries.len);
    for (columns, entries) |*column, entry| {
        if (rt.text(entry.key) == null) return ctx.fail("relalg column names must be strings");
        column.* = entry.key;
    }
    return columns;
}

fn readRelation(ctx: *Context, a: Allocator, value: Value) Failure!Relation {
    if (tuple(value)) |items| {
        const rows = try a.dupe(Value, items);
        const schema = value.object.payload.collection.relation_columns;
        const columns = if (schema) |known| try a.dupe(Value, known) else if (rows.len > 0) try recordColumns(ctx, a, rows[0]) else null;
        if (columns) |known| {
            for (rows) |row| {
                try ctx.checkpoint();
                if (!isRecord(ctx, row)) return ctx.fail("relalg rows must be named tables or record instances");
                const count = if (rt.is(row, .instance))
                    row.object.payload.instance.fields.count()
                else
                    row.object.payload.collection.entries.items.len;
                if (count != known.len) return ctx.fail("relalg rows must expose the same columns");
                for (known) |key| {
                    if (field(row, key) == null) return ctx.fail("relalg rows must expose the same columns");
                }
            }
        }
        return .{ .rows = rows, .columns = columns };
    }
    return .{ .rows = try a.dupe(Value, &.{value}), .columns = try recordColumns(ctx, a, value) };
}

fn contains(columns: []const Value, name: Value) bool {
    for (columns) |column| if (rt.equal(column, name)) return true;
    return false;
}

fn requireColumn(ctx: *Context, columns: ?[]const Value, name: Value) Failure!void {
    if (rt.text(name) == null) return ctx.fail("relalg column names must be strings");
    if (columns) |known| {
        if (!contains(known, name)) return ctx.fail("unknown relational column");
    }
}

fn resultRelation(ctx: *Context, columns: ?[]const Value) Failure!Value {
    const result = try rt.list(ctx);
    result.object.relational = true;
    if (columns) |names| result.object.payload.collection.relation_columns = try ctx.a.dupe(Value, names);
    return result;
}

fn record(ctx: *Context) Failure!Value {
    const row = try rt.list(ctx);
    row.object.payload.collection.table = true;
    return row;
}

fn setField(ctx: *Context, row: Value, name: Value, value: Value) Failure!void {
    try rt.put(ctx, row, name, value, true);
}

fn checkArgs(ctx: *Context, args: []const rt.Argument, minimum: usize, maximum: usize) Failure!void {
    if (args.len < minimum or args.len > maximum) return ctx.fail("wrong number of relational arguments");
}

pub fn apply(ctx: *Context, value: Value, op: Operation, args: []const rt.Argument) Failure!Value {
    var arena = std.heap.ArenaAllocator.init(ctx.a);
    defer arena.deinit();
    const a = arena.allocator();
    var roots: rt.Roots = .{ .values = &.{value}, .arguments = args };
    roots.push(ctx);
    defer roots.pop(ctx);
    for (args) |arg| {
        if (arg.name != null) return ctx.fail("relational methods take positional arguments");
    }
    const left = try readRelation(ctx, a, value);
    return switch (op) {
        .select => project(ctx, a, left, args),
        .filter => filter(ctx, left, args),
        .rename => rename(ctx, a, left, args),
        .join, .leftjoin, .cross => join(ctx, a, left, op, args),
        .union_, .intersect, .difference, .distinct => setOperation(ctx, a, left, op, args),
        .count, .sum => aggregate(ctx, a, left, op, args),
    };
}

fn project(ctx: *Context, a: Allocator, input: Relation, args: []const rt.Argument) Failure!Value {
    const requested = if (args.len == 1) tuple(args[0].value) else null;
    const columns = try a.alloc(Value, if (requested) |items| items.len else args.len);
    if (columns.len == 0) return ctx.fail("select expects at least one column");
    for (columns, 0..) |*column, i| {
        column.* = if (requested) |items| items[i] else args[i].value;
        try requireColumn(ctx, input.columns, column.*);
        if (contains(columns[0..i], column.*)) return ctx.fail("duplicate projected column");
    }
    return copyRecords(ctx, input, columns, columns);
}

fn rename(ctx: *Context, a: Allocator, input: Relation, args: []const rt.Argument) Failure!Value {
    try checkArgs(ctx, args, 2, 2);
    const old = args[0].value;
    const new = args[1].value;
    try requireColumn(ctx, input.columns, old);
    try requireColumn(ctx, null, new);
    const source = input.columns orelse return resultRelation(ctx, null);
    if (!rt.equal(old, new) and contains(source, new)) return ctx.fail("renamed column already exists");
    const columns = try a.dupe(Value, source);
    for (columns) |*column| {
        if (rt.equal(column.*, old)) column.* = new;
    }
    return copyRecords(ctx, input, source, columns);
}

fn copyRecords(ctx: *Context, input: Relation, from: []const Value, to: []const Value) Failure!Value {
    const result = try resultRelation(ctx, to);
    var roots: rt.Roots = .{ .values = &.{result} };
    roots.push(ctx);
    defer roots.pop(ctx);
    for (input.rows) |row| {
        try ctx.checkpoint();
        const output = try record(ctx);
        for (from, to) |src, dest| try setField(ctx, output, dest, field(row, src).?);
        try rt.push(ctx, result, output);
    }
    return result;
}

fn filter(ctx: *Context, input: Relation, args: []const rt.Argument) Failure!Value {
    try checkArgs(ctx, args, 1, 1);
    const predicate = args[0].value;
    if (!rt.is(predicate, .closure) and !rt.is(predicate, .bound)) return ctx.fail("filter expects a predicate block");
    const count = rt.arity(predicate);
    if (count > 1) return ctx.fail("a relational predicate accepts one row");
    const result = try resultRelation(ctx, input.columns);
    var output: rt.Roots = .{ .values = &.{result} };
    output.push(ctx);
    defer output.pop(ctx);
    // The predicate may mutate the original tuple while this call is traversing its snapshot.
    var snapshot: rt.Roots = .{ .values = input.rows };
    snapshot.push(ctx);
    defer snapshot.pop(ctx);
    for (input.rows) |row| {
        try ctx.checkpoint();
        const argv = [_]rt.Argument{.{ .value = row }};
        const keep = try rt.call(ctx, predicate, ctx.lobby, argv[0..count]);
        if (rt.truth(keep)) try rt.push(ctx, result, row);
    }
    return result;
}

fn join(ctx: *Context, a: Allocator, left: Relation, op: Operation, args: []const rt.Argument) Failure!Value {
    const cross = op == .cross;
    try checkArgs(ctx, args, if (cross) 1 else 2, if (cross) 1 else 3);
    const right = try readRelation(ctx, a, args[0].value);
    const left_key = if (cross) .nil else args[1].value;
    const right_key = if (args.len == 3) args[2].value else left_key;
    if (!cross) {
        try requireColumn(ctx, left.columns, left_key);
        try requireColumn(ctx, right.columns, right_key);
    }
    const left_names = left.columns orelse &.{};
    const right_names = right.columns orelse &.{};
    var extra: std.ArrayList(Value) = .empty;
    for (right_names) |name| {
        if (contains(left_names, name)) {
            if (!cross and rt.equal(name, left_key) and rt.equal(name, right_key)) continue;
            return ctx.fail("relational join has duplicate column names; rename one column");
        }
        try extra.append(a, name);
    }
    const schema = try std.mem.concat(a, Value, &.{ left_names, extra.items });
    const result = try resultRelation(ctx, if (left.columns != null or right.columns != null) schema else null);
    var roots: rt.Roots = .{ .values = &.{result} };
    roots.push(ctx);
    defer roots.pop(ctx);

    for (left.rows) |row| {
        try ctx.checkpoint();
        var matched = false;
        const key = if (cross) .nil else field(row, left_key).?;
        for (right.rows) |other| {
            try ctx.checkpoint();
            if (!cross and (key == .nil or !rt.equal(key, field(other, right_key).?))) continue;
            matched = true;
            try appendJoined(ctx, result, row, other, left_names, extra.items);
        }
        if (op == .leftjoin and !matched) try appendJoined(ctx, result, row, null, left_names, extra.items);
    }
    return result;
}

fn appendJoined(ctx: *Context, result: Value, left: Value, right: ?Value, left_names: []const Value, extra: []const Value) Failure!void {
    const row = try record(ctx);
    for (left_names) |name| try setField(ctx, row, name, field(left, name).?);
    for (extra) |name| try setField(ctx, row, name, if (right) |other| field(other, name).? else .nil);
    try rt.push(ctx, result, row);
}

fn sameColumns(ctx: *Context, lhs: ?[]const Value, rhs: ?[]const Value) Failure!?[]const Value {
    const left = lhs orelse return rhs;
    const right = rhs orelse return left;
    if (left.len == right.len) {
        for (left) |name| {
            if (!contains(right, name)) break;
        } else return left;
    }
    return ctx.fail("relational set operations require matching columns");
}

fn containsRow(ctx: *Context, rows: []const Value, row: Value, columns: []const Value) Failure!bool {
    for (rows, 0..) |other, i| {
        if (i % 128 == 0) try ctx.checkpoint();
        for (columns) |name| {
            if (!rt.equal(field(row, name).?, field(other, name).?)) break;
        } else return true;
    }
    return false;
}

fn setOperation(ctx: *Context, a: Allocator, left: Relation, op: Operation, args: []const rt.Argument) Failure!Value {
    const expected: usize = if (op == .distinct) 0 else 1;
    try checkArgs(ctx, args, expected, expected);
    const right = if (op == .distinct) Relation{ .rows = &.{}, .columns = null } else try readRelation(ctx, a, args[0].value);
    const schema = try sameColumns(ctx, left.columns, right.columns);
    const result = try resultRelation(ctx, schema);
    var roots: rt.Roots = .{ .values = &.{result} };
    roots.push(ctx);
    defer roots.pop(ctx);
    const columns = schema orelse &.{};
    for (left.rows) |row| {
        try ctx.checkpoint();
        if (op == .intersect or op == .difference) {
            const in_right = try containsRow(ctx, right.rows, row, columns);
            if (in_right != (op == .intersect)) continue;
        }
        if (!try containsRow(ctx, tuple(result).?, row, columns)) try rt.push(ctx, result, row);
    }
    if (op == .union_) for (right.rows) |row| {
        try ctx.checkpoint();
        if (!try containsRow(ctx, tuple(result).?, row, columns)) try rt.push(ctx, result, row);
    };
    return result;
}

const zero: Value = .{ .integer = 0 };
const one: Value = .{ .integer = 1 };

fn addNumber(ctx: *Context, total: Value, value: Value) Failure!Value {
    if (value != .integer and value != .decimal) return ctx.fail("sum requires numeric field values");
    return rt.binary(ctx, .plus, total, value);
}

fn aggregate(ctx: *Context, a: Allocator, input: Relation, op: Operation, args: []const rt.Argument) Failure!Value {
    const sum = op == .sum;
    const required: usize = if (sum) 1 else 0;
    try checkArgs(ctx, args, required, required + 2);
    if (args.len == required) {
        if (!sum) return .{ .integer = @intCast(input.rows.len) };
        const column = args[0].value;
        try requireColumn(ctx, input.columns, column);
        var total = zero;
        for (input.rows) |row| {
            try ctx.checkpoint();
            total = try addNumber(ctx, total, field(row, column).?);
        }
        return total;
    }

    const key = args[0].value;
    const measure = if (sum) args[1].value else .nil;
    const result_name = if (args.len == required + 2) args[args.len - 1].value else Value{ .string = if (sum) "sum" else "count" };
    try requireColumn(ctx, input.columns, key);
    if (sum) try requireColumn(ctx, input.columns, measure);
    try requireColumn(ctx, null, result_name);
    if (rt.equal(key, result_name)) return ctx.fail("aggregate result name duplicates the group column");
    const Group = struct { key: Value, total: Value = zero };
    var groups: std.ArrayList(Group) = .empty;
    for (input.rows) |row| {
        try ctx.checkpoint();
        const value = field(row, key).?;
        const index = for (groups.items, 0..) |group, i| {
            if (i % 128 == 0) try ctx.checkpoint();
            if (rt.equal(group.key, value)) break i;
        } else new: {
            try groups.append(a, .{ .key = value });
            break :new groups.items.len - 1;
        };
        const group = &groups.items[index];
        group.total = try addNumber(ctx, group.total, if (sum) field(row, measure).? else one);
    }
    const result = try resultRelation(ctx, &.{ key, result_name });
    var roots: rt.Roots = .{ .values = &.{result} };
    roots.push(ctx);
    defer roots.pop(ctx);
    for (groups.items) |group| {
        try ctx.checkpoint();
        const row = try record(ctx);
        try setField(ctx, row, key, group.key);
        try setField(ctx, row, result_name, group.total);
        try rt.push(ctx, result, row);
    }
    return result;
}
