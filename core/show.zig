//! Values as a session shows them, to be read: quoted strings, collections
//! broken over lines when they do not fit, and rows of a relation as a table.
//! `-I` and `say` keep the runtime's own text.

const std = @import("std");
const rt = @import("runtime.zig");
const editor = @import("line_editor.zig");

const Allocator = std.mem.Allocator;
const Value = rt.Value;
const Bytes = std.ArrayList(u8);

pub const Options = struct {
    /// The columns a line may take.
    columns: usize = 78,
    color: bool = false,
};

/// How many members of a collection, and rows of a table, are shown.
const max_items = 20;
/// How many lines a value may take.
const max_lines = 24;
const max_depth = 6;
/// How many values are looked at in all: nesting multiplies `max_items`.
const max_nodes = 2000;

const Style = enum {
    plain,
    string,
    number,
    boolean,
    nil,
    object,
    dim,
    header,

    fn sgr(style: Style) []const u8 {
        return switch (style) {
            .plain => "",
            .string => "\x1b[32m",
            .number => "\x1b[36m",
            .boolean => "\x1b[33m",
            .nil, .dim => "\x1b[2m",
            .object => "\x1b[34m",
            .header => "\x1b[1m",
        };
    }
};

/// A value laid out as a tree: a leaf has text, a group has members.
const Node = struct {
    key: []const u8 = "",
    text: []const u8 = "",
    style: Style = .plain,
    close: []const u8 = "",
    members: []Node = &.{},
    hidden: usize = 0,
    group: bool = false,
};

pub const Printer = struct {
    a: Allocator,
    ctx: *rt.Context,
    options: Options,
    lines: std.ArrayList([]const u8) = .empty,
    nodes: usize = 0,
    /// The collections being shown, to stop at a cycle.
    open: [max_depth + 1]*rt.Object = undefined,

    const Failure = rt.Failure;

    /// The lines of `value`, without indentation. Everything is in `a`, which
    /// should be an arena.
    pub fn show(a: Allocator, ctx: *rt.Context, value: Value, options: Options) Failure![]const []const u8 {
        var printer: Printer = .{ .a = a, .ctx = ctx, .options = options };
        if (try printer.relation(value)) return printer.lines.items;
        try printer.layout(try printer.node(value, 0), 0, "");
        const lines = &printer.lines;
        if (lines.items.len > max_lines) {
            const rest = lines.items.len - (max_lines - 1);
            lines.items.len = max_lines - 1;
            try lines.append(a, try printer.paint(try std.fmt.allocPrint(a, "\u{2026} {d} more lines", .{rest}), .dim));
        }
        return lines.items;
    }

    /// One line of at most `columns`, for a list of names.
    pub fn short(a: Allocator, ctx: *rt.Context, value: Value, options: Options) Failure![]const u8 {
        var printer: Printer = .{ .a = a, .ctx = ctx, .options = options };
        var out: Bytes = .empty;
        var room = options.columns;
        try printer.flat(&out, try printer.node(value, 0), &room);
        return out.items;
    }

    fn paint(p: *Printer, text: []const u8, style: Style) Allocator.Error![]const u8 {
        if (!p.options.color or style == .plain or text.len == 0) return text;
        return std.mem.concat(p.a, u8, &.{ style.sgr(), text, "\x1b[0m" });
    }

    fn leaf(p: *Printer, value: Value, style: Style) Failure!Node {
        const text = try rt.formatOwned(p.ctx, value);
        defer p.ctx.a.free(text);
        return .{ .text = try clean(p.a, text), .style = style };
    }

    fn node(p: *Printer, value: Value, depth: usize) Failure!Node {
        if (p.nodes == max_nodes) return .{ .text = "\u{2026}", .style = .dim };
        p.nodes += 1;
        if (value == .nil) return .{ .text = "nil", .style = .nil };
        if (value == .boolean) return p.leaf(value, .boolean);
        if (value == .integer or value == .decimal) return p.leaf(value, .number);
        const limit = p.options.columns *| max_lines;
        if (rt.text(value)) |bytes| {
            const quoted = try quote(p.a, bytes, limit);
            const kind = value == .object and value.object.payload == .bytes;
            return .{ .text = if (kind) try std.mem.concat(p.a, u8, &.{ "Bytes ", quoted }) else quoted, .style = .string };
        }
        const object = value.object;
        if (object.payload == .bytes) {
            return .{ .text = try std.mem.concat(p.a, u8, &.{ "Bytes ", try quote(p.a, object.payload.bytes, limit) }), .style = .string };
        }
        switch (object.payload) {
            .collection => |*contents| {
                for (p.open[0..depth]) |outer| if (outer == object) return .{ .text = "(\u{2026})", .style = .dim };
                if (depth == max_depth) return .{ .text = "(\u{2026})", .style = .dim };
                p.open[depth] = object;
                const count = if (contents.table) contents.entries.items.len else contents.items.items.len;
                const shown = @min(count, max_items);
                const members = try p.a.alloc(Node, shown);
                for (members, 0..) |*member, i| {
                    if (contents.table) {
                        const entry = contents.entries.items[i];
                        member.* = try p.node(entry.value, depth + 1);
                        member.key = try p.keyText(entry.key);
                    } else member.* = try p.node(contents.items.items[i], depth + 1);
                }
                return .{ .group = true, .text = "(", .close = ")", .members = members, .hidden = count - shown };
            },
            .instance => |*instance| {
                if (object == p.ctx.lobby.object) return .{ .text = "Lobby", .style = .object };
                const type_name = instance.type.object.payload.class.name;
                const name = if (type_name.len == 0) "Object" else type_name;
                const count = instance.fields.count();
                if (count == 0 or depth == max_depth or (depth != 0 and std.mem.indexOfScalar(*rt.Object, p.open[0..depth], object) != null))
                    return .{ .text = try std.mem.concat(p.a, u8, &.{ "<", name, ">" }), .style = .object };
                p.open[depth] = object;
                const names = try p.a.alloc([]const u8, count);
                var it = instance.fields.keyIterator();
                for (names) |*field| field.* = it.next().?.*;
                std.mem.sort([]const u8, names, {}, lessText);
                const members = try p.a.alloc(Node, @min(count, max_items));
                for (members, names[0..members.len]) |*member, field| {
                    member.* = try p.node(instance.fields.get(field).?, depth + 1);
                    member.key = try std.mem.concat(p.a, u8, &.{ field, "=" });
                }
                return .{ .group = true, .text = try std.mem.concat(p.a, u8, &.{ "<", name, " " }), .close = ">", .members = members, .hidden = count - members.len };
            },
            else => return p.leaf(value, .object),
        }
    }

    fn keyText(p: *Printer, key: Value) Failure![]const u8 {
        if (rt.text(key)) |bytes| {
            if (bare(bytes)) return std.mem.concat(p.a, u8, &.{ bytes, "=" });
            return std.mem.concat(p.a, u8, &.{ try quote(p.a, bytes, 40), "=" });
        }
        const made = try p.node(key, max_depth);
        return std.mem.concat(p.a, u8, &.{ made.text, "=" });
    }

    fn moreText(p: *Printer, hidden: usize) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(p.a, "\u{2026} {d} more", .{hidden});
    }

    /// The width of `node` on one line, or more than `room`.
    fn flatWidth(p: *Printer, item: Node, room: usize) usize {
        var total = editor.width(item.key) + editor.width(item.text);
        if (!item.group) return total;
        total += editor.width(item.close);
        for (item.members, 0..) |member, i| {
            if (total > room) return total;
            total += p.flatWidth(member, room - total) + @as(usize, if (i == 0) 0 else 2);
        }
        if (item.hidden != 0) total += 12;
        return total;
    }

    /// Write `item` on one line, cut with `…` where `room` ends.
    fn flat(p: *Printer, out: *Bytes, item: Node, room: *usize) Failure!void {
        if (room.* == 0) return;
        try p.piece(out, item.key, .plain, room);
        try p.piece(out, item.text, if (item.group) .plain else item.style, room);
        if (!item.group) return;
        for (item.members, 0..) |member, i| {
            if (i != 0) try p.piece(out, ", ", .plain, room);
            try p.flat(out, member, room);
        }
        if (item.hidden != 0) {
            if (item.members.len != 0) try p.piece(out, ", ", .plain, room);
            try p.piece(out, try p.moreText(item.hidden), .dim, room);
        }
        try p.piece(out, item.close, .plain, room);
    }

    fn piece(p: *Printer, out: *Bytes, text: []const u8, style: Style, room: *usize) Failure!void {
        if (room.* == 0 or text.len == 0) return;
        const used = editor.width(text);
        if (used < room.*) {
            room.* -= used;
            return out.appendSlice(p.a, try p.paint(text, style));
        }
        // More follows even when this piece just fits, so it ends in `…`.
        const kept = try cut(p.a, try std.mem.concat(p.a, u8, &.{ text, " " }), room.*);
        room.* = 0;
        try out.appendSlice(p.a, try p.paint(kept, style));
    }

    fn line(p: *Printer, indent: usize, parts: []const []const u8) Allocator.Error!void {
        var out: Bytes = .empty;
        try out.appendNTimes(p.a, ' ', indent);
        for (parts) |part| try out.appendSlice(p.a, part);
        try p.lines.append(p.a, out.items);
    }

    fn layout(p: *Printer, item: Node, indent: usize, trailing: []const u8) Failure!void {
        if (p.lines.items.len > max_lines * 4) return;
        const room = p.options.columns -| (indent + trailing.len);
        if (p.flatWidth(item, room) <= room) {
            var out: Bytes = .empty;
            var left: usize = std.math.maxInt(usize);
            try p.flat(&out, item, &left);
            return p.line(indent, &.{ out.items, trailing });
        }
        if (!item.group) return p.wrap(item, indent, trailing);
        try p.line(indent, &.{ item.key, std.mem.trimEnd(u8, item.text, " ") });
        const plain = for (item.members) |member| {
            if (member.group or member.key.len != 0) break false;
        } else true;
        if (plain) try p.fill(item, indent + 2) else {
            for (item.members, 0..) |member, i|
                try p.layout(member, indent + 2, if (i + 1 < item.members.len or item.hidden != 0) "," else "");
            if (item.hidden != 0) try p.line(indent + 2, &.{try p.paint(try p.moreText(item.hidden), .dim)});
        }
        try p.line(indent, &.{ item.close, trailing });
    }

    /// Short members of a plain list share lines.
    fn fill(p: *Printer, item: Node, indent: usize) Failure!void {
        const room = p.options.columns -| indent;
        var out: Bytes = .empty;
        var used: usize = 0;
        for (item.members, 0..) |member, i| {
            const comma: []const u8 = if (i + 1 < item.members.len or item.hidden != 0) "," else "";
            const wide = editor.width(member.text) + comma.len;
            if (used != 0 and used + 1 + wide > room) {
                try p.line(indent, &.{out.items});
                out = .empty;
                used = 0;
            }
            if (wide > room) {
                try p.wrap(member, indent, comma);
                continue;
            }
            if (used != 0) try out.append(p.a, ' ');
            try out.appendSlice(p.a, try p.paint(member.text, member.style));
            try out.appendSlice(p.a, comma);
            used += wide + @intFromBool(used != 0);
        }
        if (item.hidden != 0) {
            const more = try p.moreText(item.hidden);
            if (used != 0 and used + 1 + editor.width(more) > room) {
                try p.line(indent, &.{out.items});
                out = .empty;
                used = 0;
            }
            if (used != 0) try out.append(p.a, ' ');
            try out.appendSlice(p.a, try p.paint(more, .dim));
        }
        if (out.items.len != 0) try p.line(indent, &.{out.items});
    }

    /// A leaf wider than the line goes on over the next ones.
    fn wrap(p: *Printer, item: Node, indent: usize, trailing: []const u8) Failure!void {
        const room = @max(8, p.options.columns -| (indent + 1));
        const whole = try std.mem.concat(p.a, u8, &.{ item.key, item.text });
        var start: usize = 0;
        while (start < whole.len) {
            var end = start;
            var used: usize = 0;
            while (end < whole.len) {
                const g = editor.glyph(whole[end..]);
                if (used + g.width > room) break;
                used += g.width;
                end += g.len;
            }
            const last = end == whole.len;
            try p.line(indent, &.{ try p.paint(whole[start..end], item.style), if (last) trailing else "" });
            start = end;
            if (p.lines.items.len > max_lines * 4) break;
        }
    }

    // ---- Tables ----

    const Column = struct { name: []const u8, width: usize, numeric: bool = true };

    /// Text stands without quotes in a table: its column and colour set it off.
    fn cellNode(p: *Printer, value: Value) Failure!Node {
        const bytes = rt.text(value) orelse return p.node(value, 1);
        const odd = for (bytes) |byte| {
            if (byte < 0x20 or byte == 0x7f) break true;
        } else bytes.len == 0;
        if (odd or (value == .object and value.object.payload == .bytes)) return p.node(value, 1);
        const limit = p.options.columns *| 4;
        return .{ .text = try clean(p.a, bytes[0..@min(bytes.len, limit)]), .style = .string };
    }

    /// Draw a list of tables with the same keys. Answers whether `value` is one.
    fn relation(p: *Printer, value: Value) Failure!bool {
        if (!rt.is(value, .collection)) return false;
        const contents = &value.object.payload.collection;
        if (contents.table) return false;
        const rows = contents.items.items;
        var keys: std.ArrayList(Value) = .empty;
        if (rows.len == 0) {
            const columns = contents.relation_columns orelse return false;
            try keys.appendSlice(p.a, columns);
        } else {
            if (!rt.is(rows[0], .collection) or !rows[0].object.payload.collection.table) return false;
            for (rows[0].object.payload.collection.entries.items) |entry| try keys.append(p.a, entry.key);
            for (rows[1..]) |row| {
                if (!rt.is(row, .collection) or !row.object.payload.collection.table) return false;
                const entries = row.object.payload.collection.entries.items;
                if (entries.len != keys.items.len) return false;
                for (keys.items) |key| if (lookup(row, key) == null) return false;
            }
        }
        if (keys.items.len == 0) return false;
        const shown = @min(rows.len, max_items);
        const columns = try p.a.alloc(Column, keys.items.len);
        const cells = try p.a.alloc(Node, shown * keys.items.len);
        for (columns, keys.items, 0..) |*column, key, c| {
            const name = if (rt.text(key)) |bytes| try clean(p.a, bytes) else (try p.node(key, max_depth)).text;
            column.* = .{ .name = name, .width = editor.width(name) };
            var numbers: usize = 0;
            for (0..shown) |r| {
                const cell = &cells[r * columns.len + c];
                cell.* = try p.cellNode(lookup(rows[r], key).?);
                column.width = @max(column.width, p.flatWidth(cell.*, p.options.columns));
                if (cell.style == .number and !cell.group) numbers += 1 else if (cell.style != .nil) column.numeric = false;
            }
            column.width = @min(column.width, p.options.columns);
            if (numbers == 0) column.numeric = false;
        }
        const kept = fit(columns, p.options.columns);
        const dropped = kept < columns.len;
        var total: usize = if (dropped) 3 else 0;
        for (columns[0..kept], 0..) |column, c| total += column.width + @as(usize, if (c == 0) 0 else 2);

        var out: Bytes = .empty;
        for (columns[0..kept], 0..) |column, c| {
            if (c != 0) try out.appendSlice(p.a, "  ");
            const name = try cut(p.a, column.name, column.width);
            const pad = column.width - editor.width(name);
            if (column.numeric) try out.appendNTimes(p.a, ' ', pad);
            try out.appendSlice(p.a, try p.paint(name, .header));
            if (!column.numeric and (c + 1 < kept or dropped)) try out.appendNTimes(p.a, ' ', pad);
        }
        if (dropped) try out.appendSlice(p.a, try p.paint("  \u{2026}", .dim));
        try p.line(0, &.{out.items});
        var rule: Bytes = .empty;
        for (0..total) |_| try rule.appendSlice(p.a, "\u{2500}");
        try p.line(0, &.{try p.paint(rule.items, .dim)});
        for (0..shown) |r| {
            out = .empty;
            for (columns[0..kept], 0..) |column, c| {
                if (c != 0) try out.appendSlice(p.a, "  ");
                const cell = cells[r * columns.len + c];
                var text: Bytes = .empty;
                const wide = @min(p.flatWidth(cell, column.width), column.width);
                // `piece` cuts what reaches the end of its room.
                var room = column.width + 1;
                if (p.flatWidth(cell, column.width) > column.width) room = column.width;
                try p.flat(&text, cell, &room);
                if (column.numeric) try out.appendNTimes(p.a, ' ', column.width - wide);
                try out.appendSlice(p.a, text.items);
                if (!column.numeric and (c + 1 < kept or dropped)) try out.appendNTimes(p.a, ' ', column.width - wide);
            }
            if (dropped) try out.appendSlice(p.a, try p.paint("  \u{2026}", .dim));
            try p.line(0, &.{out.items});
        }
        if (rows.len > shown) try p.line(0, &.{try p.paint(try p.moreText(rows.len - shown), .dim)});
        return true;
    }
};

/// Narrow the widest columns until they fit, then leave out the last ones.
/// Answers how many are kept.
fn fit(columns: anytype, available: usize) usize {
    const floor = 6;
    var kept = columns.len;
    while (true) {
        var total: usize = if (kept < columns.len) 3 else 0;
        var widest: usize = 0;
        for (columns[0..kept], 0..) |column, i| {
            total += column.width + @as(usize, if (i == 0) 0 else 2);
            if (column.width > columns[widest].width) widest = i;
        }
        if (total <= available) return kept;
        if (columns[widest].width > floor) columns[widest].width -= 1 else if (kept > 1) kept -= 1 else {
            columns[0].width = available -| 3;
            return kept;
        }
    }
}

fn lookup(row: Value, key: Value) ?Value {
    for (row.object.payload.collection.entries.items) |entry| if (rt.equal(entry.key, key)) return entry.value;
    return null;
}

fn lessText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn bare(text: []const u8) bool {
    if (text.len == 0 or std.ascii.isDigit(text[0])) return false;
    for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// `text` in at most `columns`, ending in `…` if it had to be cut.
pub fn cut(a: Allocator, text: []const u8, columns: usize) Allocator.Error![]const u8 {
    if (editor.width(text) <= columns) return text;
    var end: usize = 0;
    var used: usize = 0;
    while (end < text.len) {
        const g = editor.glyph(text[end..]);
        if (used + g.width + 1 > columns) break;
        used += g.width;
        end += g.len;
    }
    return std.mem.concat(a, u8, &.{ text[0..end], if (columns == 0) "" else "\u{2026}" });
}

/// Text of the runtime's own with nothing that could move the cursor.
fn clean(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var out: Bytes = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const g = editor.glyph(bytes[i..]);
        try editor.appendGlyph(a, &out, bytes[i..], g);
        i += g.len;
    }
    return out.items;
}

/// A string as a literal, up to about `limit` bytes of it.
pub fn quote(a: Allocator, bytes: []const u8, limit: usize) Allocator.Error![]const u8 {
    var out: Bytes = .empty;
    try out.append(a, '"');
    var i: usize = 0;
    while (i < bytes.len) {
        if (i >= limit) {
            try out.print(a, "\"\u{2026} {d} more bytes", .{bytes.len - i});
            return out.items;
        }
        const byte = bytes[i];
        const g = editor.glyph(bytes[i..]);
        switch (byte) {
            '"', '\\' => try out.appendSlice(a, &.{ '\\', byte }),
            '\n' => try out.appendSlice(a, "\\n"),
            '\r' => try out.appendSlice(a, "\\r"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => if (g.printable)
                try out.appendSlice(a, bytes[i..][0..g.len])
            else if (byte < 0x80)
                try out.print(a, "\\u{x:0>4}", .{byte})
            else if (g.len > 1)
                try out.print(a, "\\U{{{x}}}", .{std.unicode.utf8Decode(bytes[i..][0..g.len]) catch 0})
            else
                try out.print(a, "\\x{x:0>2}", .{byte}),
        }
        i += g.len;
    }
    try out.append(a, '"');
    return out.items;
}

const testing = std.testing;

test "strings are quoted, escaped and bounded" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    editor.useUtf8();
    try testing.expectEqualStrings("\"a\\\"b\\n\\u001b\u{e9}\\xff\"", try quote(a, "a\"b\n\x1b\u{e9}\xff", 100));
    try testing.expectEqualStrings("\"abc\"\u{2026} 3 more bytes", try quote(a, "abcdef", 3));
}

test "cut counts columns and columns shrink before they are dropped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    editor.useUtf8();
    try testing.expectEqualStrings("\u{4e2d}\u{2026}", try cut(arena.allocator(), "\u{4e2d}\u{6587}\u{5b57}", 4));
    var two = [_]struct { width: usize }{ .{ .width = 30 }, .{ .width = 10 } };
    try testing.expectEqual(@as(usize, 2), fit(&two, 30));
    try testing.expectEqual(@as(usize, 18), two[0].width);
    var many: [10]struct { width: usize } = @splat(.{ .width = 9 });
    try testing.expect(fit(&many, 30) < 10);
}
