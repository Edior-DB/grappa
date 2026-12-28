const std = @import("std");
const cli = @import("cli.zig");
const rt = @import("runtime.zig");
const Context = rt.Context;
const Value = rt.Value;
const Failure = rt.Failure;
const eql = std.mem.eql;
const format: cli.Format = .git_status_v1;

const Field = enum { directory, includeUntracked, paths, executable };

pub fn encode(ctx: *Context, record: Value) Failure!Value {
    var directory: Value = .nil;
    var include_untracked = true;
    var paths: []const Value = &.{};
    var executable: Value = .{ .string = "git" };
    if (record != .nil) {
        if (!rt.is(record, .collection)) return ctx.fail("gitStatus encode expects a named table");
        const collection = &record.object.payload.collection;
        if (!collection.table and collection.items.items.len != 0) return ctx.fail("gitStatus encode expects a named table");
        for (collection.entries.items) |entry| {
            const name = rt.text(entry.key) orelse return ctx.fail("Git status option names must be strings");
            const field = std.meta.stringToEnum(Field, name) orelse return ctx.failFmt("unknown Git status option '{s}'", .{name});
            const value = entry.value;
            if (value == .nil) continue;
            switch (field) {
                .directory => {
                    directory = if (rt.is(value, .directory))
                        value.object.payload.directory
                    else if (rt.is(value, .path))
                        value.object.payload.path
                    else
                        value;
                    if (rt.text(directory) == null) return ctx.fail("Git status directory must be a string, Path, or Directory");
                },
                .includeUntracked => {
                    if (value != .boolean) return ctx.fail("Git status includeUntracked must be Boolean");
                    include_untracked = value.boolean;
                },
                .paths => {
                    if (!rt.is(value, .collection) or value.object.payload.collection.table)
                        return ctx.fail("Git status paths must be a tuple of strings");
                    paths = value.object.payload.collection.items.items;
                },
                .executable => {
                    if (rt.text(value) == null) return ctx.fail("Git status executable must be a string");
                    executable = value;
                },
            }
        }
    }

    var args: std.ArrayList(Value) = .empty;
    defer args.deinit(ctx.a);
    try args.appendSlice(ctx.a, &.{
        .{ .string = "status" },
        .{ .string = "--porcelain=v1" },
        .{ .string = "-z" },
        .{ .string = if (include_untracked) "--untracked-files=all" else "--untracked-files=no" },
    });
    if (paths.len != 0) {
        try args.append(ctx.a, .{ .string = "--" });
        try args.appendSlice(ctx.a, paths);
    }
    return cli.createCommand(ctx, executable, args.items, .{
        .cwd = directory,
        .streams = .{ .discard, .capture, .capture },
    }, format);
}

pub fn checkVersion(ctx: *Context, result: Value) Failure!void {
    if (!rt.equal(rt.getPath(result, "exitCode"), .{ .integer = 0 })) return ctx.fail("Git version probe failed");
    const output = std.mem.trim(u8, rt.getPath(result, "stdout").object.payload.bytes, " \t\r\n");
    const prefix = "git version ";
    const incompatible = "Git status adapter requires Git 2.11 or later";
    if (!std.mem.startsWith(u8, output, prefix) or std.mem.indexOfAny(u8, output, "\r\n") != null) return ctx.fail(incompatible);
    var parts = std.mem.splitScalar(u8, output[prefix.len..], '.');
    const major = std.fmt.parseInt(u32, parts.first(), 10) catch return ctx.fail(incompatible);
    const minor = std.fmt.parseInt(u32, parts.next() orelse return ctx.fail(incompatible), 10) catch return ctx.fail(incompatible);
    const patch = parts.next() orelse return ctx.fail(incompatible);
    const digits = std.mem.indexOfNone(u8, patch, "0123456789") orelse patch.len;
    if (digits == 0 or major < 2 or (major == 2 and minor < 11)) return ctx.fail(incompatible);
}

pub const Decoder = struct {
    offset: usize = 0,
    scanned: usize = 0,
    first_end: ?usize = null,
    program: ?[]const u8 = null,
    limit: usize = std.math.maxInt(usize),

    pub const Record = struct { value: Value, consumed: usize };

    // Each refill retains the unconsumed bytes at the front of the slice.
    pub fn next(decoder: *Decoder, ctx: *Context, bytes: []const u8, eof: bool) Failure!?Record {
        if (bytes.len == 0) return null;
        const first_end = decoder.first_end orelse first: {
            const end = (try decoder.fieldEnd(ctx, bytes, eof, 0, "missing NUL terminator for path")) orelse return null;
            const head = bytes[0..end];
            if (head.len < 4 or head[2] != ' ' or !validStatus(head[0..2]))
                return decoder.invalid(ctx, 0, "invalid status or missing path");
            if (std.mem.indexOfAny(u8, head[0..2], "RC") == null) return try decoder.row(ctx, head, null, end + 1);
            decoder.first_end = end;
            break :first end;
        };
        const previous = first_end + 1;
        const end = (try decoder.fieldEnd(ctx, bytes, eof, previous, "missing NUL-terminated previous path")) orelse return null;
        if (end == previous) return decoder.invalid(ctx, previous, "empty previous path");
        return try decoder.row(ctx, bytes[0..first_end], bytes[previous..end], end + 1);
    }

    fn fieldEnd(decoder: *Decoder, ctx: *Context, bytes: []const u8, eof: bool, field_start: usize, reason: []const u8) Failure!?usize {
        if (std.mem.indexOfScalarPos(u8, bytes, decoder.scanned, 0)) |end| {
            decoder.scanned = end + 1;
            return end;
        }
        decoder.scanned = bytes.len;
        if (bytes.len > decoder.limit) return decoder.invalid(ctx, 0, "record exceeds the command buffer limit");
        if (eof) return decoder.invalid(ctx, field_start, reason);
        return null;
    }

    fn row(decoder: *Decoder, ctx: *Context, head: []const u8, previous: ?[]const u8, consumed: usize) Failure!Record {
        if (consumed > decoder.limit) return decoder.invalid(ctx, 0, "record exceeds the command buffer limit");
        const value = try rt.list(ctx);
        try rt.put(ctx, value, .{ .string = "path" }, try rt.copyText(ctx, head[3..]), true);
        try rt.put(ctx, value, .{ .string = "previousPath" }, if (previous) |path| try rt.copyText(ctx, path) else .nil, true);
        try rt.put(ctx, value, .{ .string = "indexStatus" }, try rt.copyText(ctx, head[0..1]), true);
        try rt.put(ctx, value, .{ .string = "worktreeStatus" }, try rt.copyText(ctx, head[1..2]), true);
        decoder.offset += consumed;
        decoder.scanned = 0;
        decoder.first_end = null;
        return .{ .value = value, .consumed = consumed };
    }

    fn invalid(decoder: Decoder, ctx: *Context, offset: usize, reason: []const u8) Failure {
        const absolute = decoder.offset + offset;
        if (decoder.program) |program| return ctx.failFmt("malformed Git status stdout from '{s}' at byte {d}: {s}", .{ program, absolute, reason });
        return ctx.failFmt("malformed Git status output at byte {d}: {s}", .{ absolute, reason });
    }
};

fn validStatus(xy: []const u8) bool {
    if (eql(u8, xy, "??") or eql(u8, xy, "!!")) return true;
    if (std.mem.indexOfScalar(u8, xy, 'U') != null) {
        return std.StaticStringMap(void).initComptime(.{ .{"AU"}, .{"UA"}, .{"DU"}, .{"UD"}, .{"UU"} }).has(xy);
    }
    const codes = " MTADRC";
    return !eql(u8, xy, "  ") and std.mem.indexOfScalar(u8, codes, xy[0]) != null and std.mem.indexOfScalar(u8, codes, xy[1]) != null;
}

pub fn decode(ctx: *Context, input: Value) Failure!Value {
    const data = if (rt.isCommandResult(ctx, input)) result: {
        if (!rt.equal(rt.getPath(input, "format"), .{ .string = format.name() }))
            return ctx.fail("gitStatus decode expects a result from a Git status command");
        if (!rt.equal(rt.getPath(input, "exitCode"), .{ .integer = 0 }))
            return ctx.fail("Git status did not succeed. Inspect the result's stderr");
        break :result rt.getPath(input, "stdout");
    } else input;
    if (!rt.is(data, .bytes)) return ctx.fail("gitStatus decode expects Bytes or a Git status command result");
    var bytes: []const u8 = data.object.payload.bytes;
    var decoder: Decoder = .{};
    const rows = try rt.list(ctx);
    var roots: rt.Roots = .{ .values = &.{ data, rows } };
    roots.push(ctx);
    defer roots.pop(ctx);
    while (bytes.len > 0) {
        try ctx.checkpoint();
        const record = (try decoder.next(ctx, bytes, true)).?;
        try rt.push(ctx, rows, record.value);
        bytes = bytes[record.consumed..];
    }
    return rows;
}
