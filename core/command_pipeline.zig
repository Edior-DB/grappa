const std = @import("std");
const rt = @import("runtime.zig");
const cli = @import("cli.zig");
const git_status = @import("git_status.zig");
const pipeline = @import("pipeline.zig");
const Context = rt.Context;
const Value = rt.Value;
const Failure = rt.Failure;

const Encoder = enum { lines, jsonLines };
const Decoder = union(enum) { lines: usize, git: git_status.Decoder };

pub fn create(ctx: *Context, receiver: Value, command: Value, input: Value, stdin: Value, stdout: Value, require_success: bool) Failure!Value {
    const spec = &command.object.payload.command;
    const program = rt.text(spec.program).?;
    const decoder: Decoder = if (stdout == .nil) switch (spec.format orelse return ctx.fail("CLI pipe requires stdout=\"lines\" for a raw command")) {
        .git_status_v1 => .{ .git = .{ .program = program, .limit = spec.settings.capture_limit } },
    } else if (spec.format == null and rt.equal(stdout, .{ .string = "lines" }))
        .{ .lines = 0 }
    else
        return ctx.fail("CLI pipe expects stdout=\"lines\" for a raw command or the adapter's negotiated format");
    if (spec.settings.streams[1] != .default and spec.settings.streams[1] != .capture)
        return ctx.fail("CLI pipe requires stdout for decoding");

    const encoder = if (stdin == .nil) null else input_encoder: {
        const name = rt.text(stdin) orelse return ctx.fail("CLI pipe stdin must be lines or jsonLines");
        break :input_encoder std.meta.stringToEnum(Encoder, name) orelse return ctx.fail("CLI pipe stdin must be lines or jsonLines");
    };
    if ((encoder == null) != (input == .nil)) return ctx.fail("CLI pipe requires input and a stdin encoder together");
    if (encoder != null and (spec.settings.streams[0] == .file or spec.settings.streams[0] == .inherit))
        return ctx.fail("CLI pipe cannot encode input into a redirected stdin");

    const source = try ctx.a.create(Source);
    errdefer ctx.a.destroy(source);
    source.* = .{
        .receiver = receiver,
        .command = command,
        .upstream = if (encoder != null) try pipeline.asCursor(ctx, input) else .nil,
        .encoder = encoder,
        .decoder = decoder,
        .require_success = require_success,
    };
    return pipeline.command(ctx, source);
}

pub const Source = struct {
    receiver: Value,
    command: Value,
    upstream: Value,
    encoder: ?Encoder,
    decoder: Decoder,
    require_success: bool,
    child: ?cli.Child = null,
    closed: bool = false,
    result: Value = .nil,
    output: std.ArrayList(u8) = .empty,
    output_start: usize = 0,
    output_offset: usize = 0,
    input_bytes: []u8 = &.{},
    input_start: usize = 0,
    input_row: usize = 0,
    input_ready: bool = false,

    pub fn trace(source: *const Source, ctx: *Context) void {
        ctx.mark(source.receiver);
        ctx.mark(source.command);
        ctx.mark(source.upstream);
    }

    pub fn release(source: *Source, a: std.mem.Allocator) void {
        if (source.closed) return;
        source.closed = true;
        if (source.child) |*child| child.cancel(a);
        source.child = null;
        source.output.deinit(a);
        source.output = .empty;
        source.clearInput(a);
    }

    fn clearInput(source: *Source, a: std.mem.Allocator) void {
        a.free(source.input_bytes);
        source.input_bytes = &.{};
        source.input_start = 0;
    }

    pub fn next(source: *Source, ctx: *Context, site: pipeline.Site) Failure!?Value {
        if (source.child == null) source.child = try cli.startPipeline(ctx, source.receiver, source.command, source.encoder != null);
        const child = &source.child.?;
        var chunk: [8192]u8 = undefined;
        while (!source.closed) {
            if (try source.decode(ctx, !child.stdoutOpen())) |item| return item;
            if (!child.stdinOpen()) {
                pipeline.close(ctx, source.upstream);
                source.upstream = .nil;
                if (!child.stdoutOpen()) return source.finish(ctx, child);
            } else if (source.input_ready) {
                const item = try pipeline.pull(ctx, source.upstream);
                if (source.closed) return null;
                site.restore(ctx);
                if (item) |value| {
                    source.input_row += 1;
                    source.input_bytes = try source.encode(ctx, value);
                } else {
                    child.closeStream(ctx.a, .stdin);
                }
            }
            // Yield the current batch before pulling again, while retaining stdin readiness across pulls.
            const progress = try child.exchange(ctx, source.input_bytes[source.input_start..], &chunk);
            source.input_ready = progress.input_ready;
            source.input_start += progress.sent;
            if (source.input_start == source.input_bytes.len) source.clearInput(ctx.a);
            if (progress.received > 0) try source.appendOutput(ctx.a, chunk[0..progress.received]);
        }
        return null;
    }

    fn appendOutput(source: *Source, a: std.mem.Allocator, chunk: []const u8) !void {
        if (source.output_start != 0) {
            const pending = source.output.items[source.output_start..];
            std.mem.copyForwards(u8, source.output.items, pending);
            source.output.items.len = pending.len;
            source.output_start = 0;
        }
        try source.output.appendSlice(a, chunk);
    }

    fn decode(source: *Source, ctx: *Context, eof: bool) Failure!?Value {
        const pending = source.output.items[source.output_start..];
        if (pending.len == 0) return null;
        const record: git_status.Decoder.Record = switch (source.decoder) {
            .git => |*decoder| (try decoder.next(ctx, pending, eof)) orelse return null,
            .lines => |*scanned| line: {
                const newline = std.mem.indexOfScalarPos(u8, pending, scanned.*, '\n');
                const length = newline orelse pending.len;
                if (length > source.command.object.payload.command.settings.capture_limit)
                    return ctx.failFmt("stdout line from '{s}' at byte {d} exceeds the command buffer limit", .{ source.program(), source.output_offset });
                if (newline == null and !eof) {
                    scanned.* = pending.len;
                    return null;
                }
                scanned.* = 0;
                const end = if (newline != null and length > 0 and pending[length - 1] == '\r') length - 1 else length;
                break :line .{ .value = try rt.copyText(ctx, pending[0..end]), .consumed = if (newline != null) length + 1 else length };
            },
        };
        source.output_start += record.consumed;
        source.output_offset += record.consumed;
        return record.value;
    }

    fn finish(source: *Source, ctx: *Context, child: *cli.Child) Failure!?Value {
        source.result = try child.wait(ctx, source.command.object.payload.command.format);
        if (source.require_success) {
            const exit_code = rt.getPath(source.result, "exitCode");
            if (exit_code == .integer and exit_code.integer != 0)
                return ctx.failFmt("command '{s}' exited with status {d}", .{ source.program(), exit_code.integer });
            const signal = rt.getPath(source.result, "signal");
            if (signal == .integer) return ctx.failFmt("command '{s}' terminated by signal {d}", .{ source.program(), signal.integer });
        }
        return null;
    }

    fn program(source: *const Source) []const u8 {
        return rt.text(source.command.object.payload.command.program).?;
    }

    fn encode(source: *const Source, ctx: *Context, value: Value) Failure![]u8 {
        var out: std.Io.Writer.Allocating = .init(ctx.a);
        defer out.deinit();
        switch (source.encoder.?) {
            .lines => {
                const line = rt.text(value) orelse return source.inputError(ctx, "lines requires a string");
                if (std.mem.indexOfScalar(u8, line, '\n') != null) return source.inputError(ctx, "lines requires a string without LF");
                out.writer.writeAll(line) catch return error.OutOfMemory;
            },
            .jsonLines => {
                var json: std.json.Stringify = .{ .writer = &out.writer };
                source.writeJson(ctx, &json, value, 0) catch |err| return switch (err) {
                    error.WriteFailed => error.OutOfMemory,
                    else => |failure| failure,
                };
            },
        }
        out.writer.writeByte('\n') catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    fn inputError(source: *const Source, ctx: *Context, message: []const u8) Failure {
        return ctx.failFmt("stdin item {d} for '{s}': {s}", .{ source.input_row, source.program(), message });
    }

    fn writeJson(source: *const Source, ctx: *Context, json: *std.json.Stringify, value: Value, depth: usize) (Failure || std.Io.Writer.Error)!void {
        if (depth >= 128) return source.inputError(ctx, "JSON nesting is too deep or cyclic");
        if (rt.text(value)) |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return source.inputError(ctx, "JSON strings must be valid UTF-8");
            return json.write(text);
        }
        switch (value) {
            .nil => try json.write(@as(?u8, null)),
            .boolean => |boolean| try json.write(boolean),
            .integer => |integer| try json.write(integer),
            .decimal => |decimal| {
                if (!std.math.isFinite(decimal)) return source.inputError(ctx, "JSON numbers must be finite");
                try json.write(decimal);
            },
            .string => unreachable,
            .object => |object| switch (object.payload) {
                .collection => |collection| {
                    if (collection.table) {
                        try json.beginObject();
                        for (collection.entries.items) |entry| {
                            const key = rt.text(entry.key) orelse return source.inputError(ctx, "JSON object keys must be strings");
                            try source.jsonField(ctx, json, key, entry.value, depth);
                        }
                        try json.endObject();
                    } else {
                        try json.beginArray();
                        for (collection.items.items) |item| try source.writeJson(ctx, json, item, depth + 1);
                        try json.endArray();
                    }
                },
                .instance => |instance| {
                    try json.beginObject();
                    var fields = instance.fields.iterator();
                    while (fields.next()) |entry| try source.jsonField(ctx, json, entry.key_ptr.*, entry.value_ptr.*, depth);
                    try json.endObject();
                },
                else => return source.inputError(ctx, "cannot encode this object as JSON"),
            },
        }
    }

    fn jsonField(source: *const Source, ctx: *Context, json: *std.json.Stringify, key: []const u8, value: Value, depth: usize) (Failure || std.Io.Writer.Error)!void {
        if (!std.unicode.utf8ValidateSlice(key)) return source.inputError(ctx, "JSON object keys must be valid UTF-8");
        try json.objectField(key);
        try source.writeJson(ctx, json, value, depth + 1);
    }
};
