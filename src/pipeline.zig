const std = @import("std");
const rt = @import("runtime.zig");
const directory = @import("directory.zig");
const command_pipeline = @import("command_pipeline.zig");
const Value = rt.Value;
const Context = rt.Context;
const Failure = rt.Failure;
const Allocator = std.mem.Allocator;

pub const Stage = enum {
    where,
    map,
    flatmap,
    take,
    collect,
    count,

    pub fn isSink(stage: Stage) bool {
        return stage == .collect or stage == .count;
    }
};

pub const Site = struct {
    line: usize,
    column: usize,
    source: ?[]const u8,

    fn capture(ctx: *Context) Site {
        return .{ .line = ctx.line, .column = ctx.column, .source = ctx.source };
    }

    pub fn restore(site: Site, ctx: *Context) void {
        ctx.line = site.line;
        ctx.column = site.column;
        ctx.source = site.source;
    }
};

const Transform = struct { stage: Stage, upstream: Value, block: Value, child: Value = .nil };
const Take = struct { upstream: Value, remaining: usize };

/// The lazy `Process all` source (shell-objects.md §8.3): a transient /proc
/// listing held as sorted pids, snapshotted one per pull. No /proc handle is
/// retained between pulls.
pub const Processes = struct { pids: ?[]i64 = null, index: usize = 0 };

/// The borrowing line/row adapter (shell-objects.md §9): one string, one
/// decoded JSON value, or one CSV row table per line over a borrowed parent
/// byte source. The cursor owns only its read-ahead buffer; the parent keeps
/// its handle, and EOF never closes a borrowed File.
pub const Lines = struct {
    source: Value,
    json: bool,
    csv: bool = false,
    buffer: std.ArrayList(u8) = .empty,
    start: usize = 0,
    eof: bool = false,
    line: usize = 0,
    /// CSV only: the first row's field strings, which name the columns.
    header: ?[]Value = null,
};

/// The shared line bound: the same 8 MiB a command pipeline's default
/// captureLimit gives a decoded stdout line (shell-objects.md §9.3).
const line_limit: usize = 8 * 1024 * 1024;

pub const Cursor = struct {
    state: State,
    site: Site,
    closed: bool = false,
    active: bool = false,
    close_next: ?*Cursor = null,

    const State = union(enum) {
        single: Value,
        tuple: struct { items: []Value, index: usize = 0 },
        transform: Transform,
        take: Take,
        entries: directory.Entries,
        processes: Processes,
        lines: Lines,
        command: *command_pipeline.Source,
    };

    pub fn trace(cursor: *Cursor, ctx: *Context) void {
        if (cursor.state == .command) ctx.mark(cursor.state.command.result);
        if (cursor.closed) return;
        switch (cursor.state) {
            .single => |value| ctx.mark(value),
            .tuple => |tuple| for (tuple.items[tuple.index..]) |value| ctx.mark(value),
            .transform => |transform| {
                ctx.mark(transform.upstream);
                ctx.mark(transform.block);
                ctx.mark(transform.child);
            },
            .take => |take| ctx.mark(take.upstream),
            .entries => |source| ctx.mark(source.path),
            .processes => {},
            .lines => |source| {
                ctx.mark(source.source);
                if (source.header) |names| for (names) |name| ctx.mark(name);
            },
            .command => |source| source.trace(ctx),
        }
    }

    // A GC sweep releases only resources owned directly by this cursor.
    pub fn release(cursor: *Cursor, a: Allocator) void {
        switch (cursor.state) {
            .tuple => |*tuple| {
                a.free(tuple.items);
                tuple.* = .{ .items = &.{} };
            },
            .entries => |*source| source.close(),
            .processes => |*source| {
                if (source.pids) |pids| a.free(pids);
                source.pids = null;
            },
            .lines => |*source| {
                // Close discards the read-ahead and leaves the borrowed
                // parent handle to its owner (§9.2).
                source.buffer.deinit(a);
                source.buffer = .empty;
                source.start = 0;
                if (source.header) |names| a.free(names);
                source.header = null;
            },
            .command => |source| source.release(a),
            else => {},
        }
    }

    pub fn destroy(cursor: *Cursor, a: Allocator) void {
        cursor.release(a);
        if (cursor.state == .command) a.destroy(cursor.state.command);
    }

    fn poll(cursor: *Cursor, ctx: *Context) Failure!?Value {
        switch (cursor.state) {
            .single => |value| {
                cursor.closed = true;
                return value;
            },
            .tuple => |*tuple| {
                if (tuple.index == tuple.items.len) return null;
                const value = tuple.items[tuple.index];
                tuple.index += 1;
                return value;
            },
            .entries => |*source| return source.next(ctx),
            .processes => |*source| {
                if (source.pids == null) {
                    source.pids = rt.process.listPids(ctx.a) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return ctx.fail("could not list processes"),
                    };
                }
                const pids = source.pids.?;
                while (source.index < pids.len) {
                    const pid = pids[source.index];
                    source.index += 1;
                    const snapshot = rt.process.readStat(ctx.a, pid) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        // Vanished between listing and pull: skip silently (§8.3).
                        else => continue,
                    };
                    return try rt.processTable(ctx, snapshot);
                }
                return null;
            },
            .lines => |*source| return linesNext(ctx, source),
            .command => |source| return source.next(ctx, cursor.site),
            .take => |*take| {
                if (take.remaining == 0) return null;
                const value = (try pull(ctx, take.upstream)) orelse return null;
                if (cursor.closed) return null;
                take.remaining -= 1;
                if (take.remaining == 0) close(ctx, take.upstream);
                return value;
            },
            .transform => |*transform| return cursor.transformNext(ctx, transform),
        }
    }

    fn transformNext(cursor: *Cursor, ctx: *Context, transform: *Transform) Failure!?Value {
        var item: Value = .nil;
        var root: rt.Roots = .{ .values = (&item)[0..1] };
        root.push(ctx);
        defer root.pop(ctx);
        while (!cursor.closed) {
            if (transform.child != .nil) {
                if (try pull(ctx, transform.child)) |child_item| return if (cursor.closed) null else child_item;
                transform.child = .nil;
                if (cursor.closed) return null;
            }
            item = (try pull(ctx, transform.upstream)) orelse return null;
            if (cursor.closed) return null;
            cursor.site.restore(ctx);
            const args = [_]rt.Argument{.{ .value = item }};
            const result = try rt.call(ctx, transform.block, ctx.lobby, args[0..@min(rt.arity(transform.block), 1)]);
            if (cursor.closed) {
                if (transform.stage == .flatmap) close(ctx, result);
                return null;
            }
            switch (transform.stage) {
                .map => return result,
                .where => if (rt.truth(result)) return item,
                .flatmap => {
                    if (!rt.is(result, .cursor)) {
                        cursor.site.restore(ctx);
                        return ctx.fail("flatmap must return a cursor; use items() to expand a tuple");
                    }
                    transform.child = result;
                },
                else => unreachable,
            }
        }
        return null;
    }
};

pub fn items(ctx: *Context, value: Value) Failure!Value {
    if (!rt.is(value, .collection) or value.object.payload.collection.table)
        return ctx.fail("items expects a tuple");
    const snapshot = try ctx.a.dupe(Value, value.object.payload.collection.items.items);
    errdefer ctx.a.free(snapshot);
    return create(ctx, .{ .tuple = .{ .items = snapshot } });
}

pub fn entries(ctx: *Context, path: Value) Failure!Value {
    return create(ctx, .{ .entries = .{ .path = path } });
}

pub fn processes(ctx: *Context) Failure!Value {
    return create(ctx, .{ .processes = .{} });
}

pub fn lines(ctx: *Context, source: Value, json: bool) Failure!Value {
    return create(ctx, .{ .lines = .{ .source = source, .json = json } });
}

pub fn csv(ctx: *Context, source: Value) Failure!Value {
    return create(ctx, .{ .lines = .{ .source = source, .json = false, .csv = true } });
}

/// One incremental read from a borrowed parent byte source (§9.1): the same
/// guards and diagnostics as `File read` and `CommandStream read`, filling
/// the caller's buffer; zero means end of stream.
fn readParent(ctx: *Context, source: Value, out: []u8) Failure!usize {
    if (rt.is(source, .command_stream)) return source.object.payload.command_stream.readInto(ctx, out);
    if (rt.is(source, .file)) {
        const file = source.object.payload.file;
        if (file.fd < 0) return ctx.fail("file is closed");
        return std.posix.read(file.fd, out) catch return ctx.fail("could not read file");
    }
    return ctx.fail("lines expects a File or command stream");
}

fn linesNext(ctx: *Context, source: *Lines) Failure!?Value {
    if (source.csv) return csvNext(ctx, source);
    while (true) {
        const pending = source.buffer.items[source.start..];
        if (std.mem.indexOfScalar(u8, pending, '\n')) |newline| {
            var end = newline;
            if (end > 0 and pending[end - 1] == '\r') end -= 1;
            const item = try emitLine(ctx, source, pending[0..end]);
            source.start += newline + 1;
            return item;
        }
        if (source.eof) {
            if (pending.len == 0) return null;
            var end = pending.len;
            if (pending[end - 1] == '\r') end -= 1;
            const item = try emitLine(ctx, source, pending[0..end]);
            source.start = source.buffer.items.len;
            return item;
        }
        if (pending.len > line_limit) return ctx.fail("line exceeds the byte stream buffer limit");
        try refill(ctx, source);
    }
}

/// One read-ahead refill from the borrowed parent (§9.2): pending bytes are
/// compacted to the buffer's front and one chunk is read; zero means EOF.
fn refill(ctx: *Context, source: *Lines) Failure!void {
    if (source.start != 0) {
        const rest = source.buffer.items[source.start..];
        std.mem.copyForwards(u8, source.buffer.items, rest);
        source.buffer.items.len = rest.len;
        source.start = 0;
    }
    var chunk: [4096]u8 = undefined;
    const amount = try readParent(ctx, source.source, &chunk);
    if (amount == 0) {
        source.eof = true;
    } else {
        source.buffer.appendSlice(ctx.a, chunk[0..amount]) catch return error.OutOfMemory;
    }
}

/// One CSV row scanned from `pending` (§9.5): a comma-separated RFC 4180
/// subset where a leading `"` quotes a field, `""` inside it is one literal
/// quote, and embedded commas and line breaks are data. Fields are copied
/// text values; `row_len` is the consumed length including the terminator,
/// and `need_data` (null) means the buffer ended before the row did while
/// more input may still arrive.
const CsvScan = struct {
    fields: []Value = &.{},
    row_len: usize = 0,
    lfs: usize = 0,
    terminated: bool = false,
    eof_end: bool = false,
};

fn csvScan(ctx: *Context, pending: []const u8, eof: bool, base_line: usize) Failure!?CsvScan {
    var fields: std.ArrayList(Value) = .empty;
    errdefer fields.deinit(ctx.a);
    var unescaped: std.ArrayList(u8) = .empty;
    defer unescaped.deinit(ctx.a);
    var lfs: usize = 0;
    var pos: usize = 0;
    var scan = CsvScan{};
    while (true) {
        var field: []const u8 = &.{};
        var quoted = false;
        if (pos < pending.len and pending[pos] == '"') {
            quoted = true;
            pos += 1;
            unescaped.clearRetainingCapacity();
            var segment = pos;
            while (true) {
                if (pos == pending.len) {
                    if (eof) return ctx.failFmt("malformed CSV at line {d}", .{base_line + lfs + 1});
                    fields.deinit(ctx.a);
                    return null;
                }
                if (pending[pos] == '"') {
                    if (pos + 1 < pending.len and pending[pos + 1] == '"') {
                        // `""` inside a quoted field is one literal quote.
                        unescaped.appendSlice(ctx.a, pending[segment..pos]) catch return error.OutOfMemory;
                        unescaped.append(ctx.a, '"') catch return error.OutOfMemory;
                        pos += 2;
                        segment = pos;
                        continue;
                    }
                    unescaped.appendSlice(ctx.a, pending[segment..pos]) catch return error.OutOfMemory;
                    pos += 1;
                    break;
                }
                // A line break inside a quoted field is data.
                if (pending[pos] == '\n') lfs += 1;
                pos += 1;
            }
            field = unescaped.items;
        } else {
            const field_start = pos;
            while (pos < pending.len and pending[pos] != ',' and pending[pos] != '\n') pos += 1;
            field = pending[field_start..pos];
        }
        var last = false;
        if (quoted) {
            // Bytes between the closing quote and the row delimiter are
            // ignored, so a quoted field ends at the quote.
            while (true) {
                if (pos == pending.len) {
                    if (!eof) {
                        fields.deinit(ctx.a);
                        return null;
                    }
                    last = true;
                    scan.eof_end = true;
                    break;
                }
                if (pending[pos] == ',') {
                    pos += 1;
                    break;
                }
                if (pending[pos] == '\n') {
                    pos += 1;
                    lfs += 1;
                    scan.terminated = true;
                    last = true;
                    break;
                }
                pos += 1;
            }
        } else if (pos == pending.len) {
            if (!eof) {
                fields.deinit(ctx.a);
                return null;
            }
            last = true;
            scan.eof_end = true;
        } else if (pending[pos] == ',') {
            pos += 1;
        } else {
            pos += 1;
            lfs += 1;
            scan.terminated = true;
            last = true;
        }
        // One trailing CR before the row end is dropped, as in `lines`
        // (CRLF); a quoted field's bytes stay verbatim.
        if (last and !quoted and field.len > 0 and field[field.len - 1] == '\r') field = field[0 .. field.len - 1];
        fields.append(ctx.a, try rt.copyText(ctx, field)) catch return error.OutOfMemory;
        if (last) {
            scan.fields = try fields.toOwnedSlice(ctx.a);
            scan.row_len = pos;
            scan.lfs = lfs;
            return scan;
        }
    }
}

/// One CSV row with read-ahead refills (§9.5): the scan restarts from the
/// row start after each refill, so only completed rows advance the buffer;
/// `source.line` counts committed line breaks, header included as line 1.
fn csvRow(ctx: *Context, source: *Lines) Failure!?CsvScan {
    while (true) {
        if (source.start == source.buffer.items.len and source.eof) return null;
        const scan = (try csvScan(ctx, source.buffer.items[source.start..], source.eof, source.line)) orelse {
            if (source.buffer.items.len - source.start > line_limit)
                return ctx.fail("line exceeds the byte stream buffer limit");
            try refill(ctx, source);
            continue;
        };
        source.start += scan.row_len;
        source.line += scan.lfs;
        return scan;
    }
}

/// One CSV row as a value (§9.5): the first row is the header, whose field
/// strings name the columns (an empty name fails `malformed CSV header`);
/// later rows become named tables, a shorter row filling missing columns
/// with nil and extra fields ignored. Empty input emits nothing.
fn csvNext(ctx: *Context, source: *Lines) Failure!?Value {
    if (source.header == null) {
        const header = (try csvRow(ctx, source)) orelse return null;
        for (header.fields) |name| {
            const bytes = rt.text(name) orelse unreachable;
            if (bytes.len == 0) {
                ctx.a.free(header.fields);
                return ctx.fail("malformed CSV header");
            }
        }
        source.header = header.fields;
    }
    const row = (try csvRow(ctx, source)) orelse return null;
    defer ctx.a.free(row.fields);
    const table: Value = .{ .object = try ctx.object(.{ .collection = .{ .table = true } }) };
    for (source.header.?, 0..) |name, index| {
        const item = if (index < row.fields.len) row.fields[index] else .nil;
        try rt.put(ctx, table, name, item, true);
    }
    return table;
}

fn emitLine(ctx: *Context, source: *Lines, line: []const u8) Failure!Value {
    if (!source.json) return rt.copyText(ctx, line);
    source.line += 1;
    return jsonDecode(ctx, source.line, line);
}

fn malformedJson(ctx: *Context, line_no: usize) Failure {
    return ctx.failFmt("invalid JSON in jsonLines at line {d}", .{line_no});
}

/// One `jsonLines` line to a value (§9.4): the JSON grammar the command
/// pipeline's `jsonLines` encoder writes, decoded with the same limits.
fn jsonDecode(ctx: *Context, line_no: usize, line: []const u8) Failure!Value {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.a, line, .{}) catch
        return malformedJson(ctx, line_no);
    defer parsed.deinit();
    return jsonValue(ctx, parsed.value, 0, line_no);
}

fn jsonValue(ctx: *Context, value: std.json.Value, depth: usize, line_no: usize) Failure!Value {
    if (depth >= 128) return malformedJson(ctx, line_no);
    switch (value) {
        .null => return .nil,
        .bool => |boolean| return .{ .boolean = boolean },
        .integer => |integer| return .{ .integer = integer },
        .float => |float| return .{ .decimal = float },
        .number_string => |digits| {
            if (std.fmt.parseInt(i64, digits, 10)) |integer| return .{ .integer = integer } else |_| {}
            if (std.fmt.parseFloat(f64, digits)) |decimal| return .{ .decimal = decimal } else |_| {}
            return malformedJson(ctx, line_no);
        },
        .string => |string| return rt.copyText(ctx, string),
        .array => |elements| {
            const result = try rt.list(ctx);
            var roots = rt.Roots{ .values = &.{result} };
            roots.push(ctx);
            defer roots.pop(ctx);
            for (elements.items) |item| try rt.push(ctx, result, try jsonValue(ctx, item, depth + 1, line_no));
            return result;
        },
        .object => |object| {
            const result: Value = .{ .object = try ctx.object(.{ .collection = .{ .table = true } }) };
            var kept = [_]Value{ result, .nil };
            var roots = rt.Roots{ .values = &kept };
            roots.push(ctx);
            defer roots.pop(ctx);
            var it = object.iterator();
            while (it.next()) |entry| {
                kept[1] = try rt.copyText(ctx, entry.key_ptr.*);
                try rt.put(ctx, result, kept[1], try jsonValue(ctx, entry.value_ptr.*, depth + 1, line_no), true);
            }
            return result;
        },
    }
}

pub fn command(ctx: *Context, state: *command_pipeline.Source) Failure!Value {
    return create(ctx, .{ .command = state });
}

pub fn asCursor(ctx: *Context, input: Value) Failure!Value {
    return if (rt.is(input, .cursor)) input else create(ctx, .{ .single = input });
}

pub fn commandResult(value: Value) Value {
    const state = value.object.payload.cursor.state;
    return if (state == .command) state.command.result else .nil;
}

fn create(ctx: *Context, state: Cursor.State) Failure!Value {
    return .{ .object = try ctx.object(.{ .cursor = .{ .state = state, .site = .capture(ctx) } }) };
}

fn enqueue(value: Value, pending: *?*Cursor) void {
    if (!rt.is(value, .cursor)) return;
    const cursor = &value.object.payload.cursor;
    if (cursor.closed) return;
    cursor.closed = true;
    cursor.close_next = pending.*;
    pending.* = cursor;
}

pub fn close(ctx: *Context, value: Value) void {
    var pending: ?*Cursor = null;
    enqueue(value, &pending);
    while (pending) |cursor| {
        pending = cursor.close_next;
        cursor.close_next = null;
        cursor.release(ctx.a);
        switch (cursor.state) {
            .transform => |transform| {
                enqueue(transform.upstream, &pending);
                enqueue(transform.child, &pending);
            },
            .take => |take| enqueue(take.upstream, &pending),
            .command => |source_state| enqueue(source_state.upstream, &pending),
            else => {},
        }
    }
}

pub fn pull(ctx: *Context, value: Value) Failure!?Value {
    const cursor = &value.object.payload.cursor;
    if (cursor.closed) return null;
    cursor.site.restore(ctx);
    if (cursor.active) return ctx.fail("a pipeline cannot pull its own active cursor");
    if (ctx.pull_depth == 512) return ctx.fail("pipeline pull depth exceeded");
    ctx.pull_depth += 1;
    defer ctx.pull_depth -= 1;
    cursor.active = true;
    defer cursor.active = false;
    errdefer close(ctx, value);
    try ctx.checkpoint();
    const item = try cursor.poll(ctx);
    if (item == null) close(ctx, value);
    return item;
}

pub fn step(ctx: *Context, input: Value, stage: Stage, argument: Value) Failure!Value {
    const upstream = try asCursor(ctx, input);
    if (stage.isSink()) return consume(ctx, upstream, stage);
    if (stage == .take) {
        if (argument != .integer or argument.integer < 0) return ctx.fail("take expects a nonnegative integer");
        const remaining = std.math.cast(usize, argument.integer) orelse return ctx.fail("take limit is too large");
        return create(ctx, .{ .take = .{ .upstream = upstream, .remaining = remaining } });
    }
    if ((!rt.is(argument, .closure) and !rt.is(argument, .bound)) or rt.arity(argument) > 1)
        return ctx.fail("pipeline stage expects a block accepting at most one object");
    return create(ctx, .{ .transform = .{ .stage = stage, .upstream = upstream, .block = argument } });
}

fn consume(ctx: *Context, cursor: Value, sink: Stage) Failure!Value {
    defer close(ctx, cursor);
    const result = if (sink == .collect) try rt.list(ctx) else .nil;
    var roots: rt.Roots = .{ .values = &.{ cursor, result } };
    roots.push(ctx);
    defer roots.pop(ctx);
    var count: i64 = 0;
    while (try pull(ctx, cursor)) |item| {
        if (sink == .collect) try rt.push(ctx, result, item) else count += 1;
    }
    return if (sink == .collect) result else .{ .integer = count };
}
