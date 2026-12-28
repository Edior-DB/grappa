//! The interactive session: reads entries, runs each in one growing scope and
//! shows its value or its error. It is the body of an ordinary runtime run.

const std = @import("std");
const front = @import("frontend.zig");
const interpreter = @import("interpreter.zig");
const rt = @import("runtime.zig");
const terminal = @import("terminal.zig");
const editor = @import("line_editor.zig");
const show = @import("show.zig");

const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);
const Value = rt.Value;

extern "c" fn isatty(fd: c_int) c_int;

const Mode = enum {
    /// A terminal, with the line editor.
    edit,
    /// A terminal that takes no escape codes.
    dumb,
    /// Not a terminal: entries in, results out.
    plain,
};

const commands = [_][]const u8{ ":clear", ":help", ":names", ":quit" };

const help =
    \\  :help    this text
    \\  :names   what this session has defined
    \\  :clear   clear the screen
    \\  :quit    leave, as Ctrl-D on an empty line does
    \\
    \\  An entry with an open block, bracket or string goes on to the next line.
    \\  `it` is the last value shown. Ctrl-C drops an entry, or stops a running one.
    \\  Tab completes, Up and Down recall, Alt-Enter adds a line.
    \\
;

const Repl = struct {
    a: Allocator,
    state: *interpreter.State,
    version: []const u8,
    mode: Mode,
    color: bool,
    ctx: *rt.Context = undefined,
    env: *rt.Env = undefined,
    session: interpreter.Session = .{},
    /// The globals a session starts with, which `:names` leaves out.
    builtins: std.StringHashMapUnmanaged(void) = .empty,
    /// The session scope and the value being shown.
    kept: [2]Value = @splat(.nil),
    /// What lasts no longer than one entry.
    scratch: std.heap.ArenaAllocator = .init(std.heap.c_allocator),
    number: usize = 0,
    failed: bool = false,

    // ---- What the line editor asks ----

    /// Whether more text could complete `text`: the parser decides.
    pub fn incomplete(repl: *Repl, text: []const u8) bool {
        const a = repl.scratch.allocator();
        // With its line ended, only what stays open reaches the end.
        const source = std.mem.concat(a, u8, &.{ text, "\n" }) catch return false;
        var diagnostic: front.Diagnostic = .{};
        _ = front.parse(a, source, &diagnostic) catch return diagnostic.incomplete;
        return false;
    }

    /// The colour of each byte of an entry, by the language's own lexer.
    pub fn highlight(_: *Repl, text: []const u8, classes: []u8) void {
        @memset(classes, @backingInt(editor.Class.plain));
        if (text.len != 0 and text[0] == ':' and command(text) != null) return @memset(classes, @backingInt(editor.Class.keyword));
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var end = text.len;
        var diagnostic: front.Diagnostic = .{};
        const tokens = front.tokenize(a, text, &diagnostic) catch blk: {
            // Colour what comes before the part that does not lex yet.
            end = offset(text, diagnostic.loc.line, diagnostic.loc.column);
            if (end < text.len and (text[end] == '"' or text[end] == '\'')) @memset(classes[end..], @backingInt(editor.Class.string));
            break :blk front.tokenize(a, text[0..end], &diagnostic) catch return;
        };
        var done: usize = 0;
        for (tokens) |token| {
            comment(text[0..token.start], classes, done);
            done = token.end;
            const class: editor.Class = switch (token.kind) {
                .string => .string,
                .integer, .decimal, .nil, .yes, .no => .number,
                .logical_and, .logical_or, .not, .catch_op => if (std.ascii.isAlphabetic(token.text[0])) .keyword else .plain,
                .identifier => if (keyword(token.text)) .keyword else if (std.ascii.isUpper(token.text[0])) .global else .plain,
                else => .plain,
            };
            @memset(classes[token.start..token.end], @backingInt(class));
        }
    }

    fn keyword(word: []const u8) bool {
        for ([_][]const u8{ "load", "export", "as", "if", "else", "elsif", "while", "loop", "return", "break", "continue", "Class", "self" }) |known| {
            if (std.mem.eql(u8, word, known)) return true;
        }
        return false;
    }

    /// A `#` between two tokens starts a comment that runs to its line's end.
    fn comment(before: []const u8, classes: []u8, from: usize) void {
        var i = from;
        while (std.mem.indexOfScalarPos(u8, before, i, '#')) |start| {
            i = std.mem.indexOfScalarPos(u8, before, start, '\n') orelse before.len;
            @memset(classes[start..i], @backingInt(editor.Class.comment));
        }
    }

    pub fn complete(repl: *Repl, word: []const u8) ![]const []const u8 {
        const a = repl.scratch.allocator();
        var found: std.ArrayList([]const u8) = .empty;
        const add = struct {
            fn add(list: *std.ArrayList([]const u8), gpa: Allocator, start: []const u8, name: []const u8) !void {
                if (std.mem.startsWith(u8, name, start)) try list.append(gpa, name);
            }
        }.add;
        if (word[0] == ':') {
            for (commands) |name| try add(&found, a, word, name);
        } else {
            for (repl.session.names.items) |name| try add(&found, a, word, name);
            var globals = repl.ctx.program_map.keyIterator();
            while (globals.next()) |name| try add(&found, a, word, name.*);
            for (rt.builtinNames()) |name| try add(&found, a, word, name);
        }
        std.mem.sort([]const u8, found.items, {}, lessText);
        var kept: usize = 0;
        for (found.items) |name| {
            if (kept != 0 and std.mem.eql(u8, found.items[kept - 1], name)) continue;
            found.items[kept] = name;
            kept += 1;
        }
        return found.items[0..kept];
    }

    // ---- Output ----

    fn out(_: *Repl, bytes: []const u8) rt.Failure!void {
        try terminal.writeAll(1, bytes);
    }

    fn styled(repl: *Repl, sgr: []const u8, text: []const u8) rt.Failure!void {
        if (repl.color) try repl.out(sgr);
        try repl.out(text);
        if (repl.color) try repl.out("\x1b[0m");
    }

    fn columns(repl: *Repl) usize {
        return if (repl.mode == .plain) 80 else editor.size().columns;
    }

    /// Start a new line if what ran left the cursor within one: a mark and
    /// enough spaces to wrap from anywhere but the first column, then erased.
    fn freshLine(repl: *Repl) rt.Failure!void {
        if (repl.mode != .edit) return;
        try repl.styled("\x1b[2m", "\u{23ce}");
        var spaces: Bytes = .empty;
        try spaces.appendNTimes(repl.scratch.allocator(), ' ', repl.columns() - 1);
        try repl.out(spaces.items);
        try repl.out("\r\x1b[K");
    }

    /// One line of red under the entry, with a caret when the error is in it,
    /// and otherwise where it is.
    fn report(repl: *Repl, name: []const u8, text: []const u8, source: []const u8, line: usize, column: usize, message: []const u8) rt.Failure!void {
        repl.failed = true;
        const a = repl.scratch.allocator();
        const place = try std.fmt.allocPrint(a, "{s}:{d}:{d}:", .{ source, line, column });
        if (repl.mode == .plain) {
            try terminal.writeAll(2, try std.fmt.allocPrint(a, "{s} {s}\n", .{ place, message }));
            return;
        }
        const here = std.mem.eql(u8, source, name);
        if (here) {
            const at = offset(text, line, column);
            const start = editor.lineStart(text, at);
            const full = text[start..editor.lineEnd(text, at)];
            const room = repl.columns() -| 3;
            var before = editor.width(text[start..at]);
            const last = editor.lineEnd(text, at) == text.len;
            // Under the entry itself only if the caret lands below its place.
            if (!last or editor.width(full) > room or repl.ctx.spoke) {
                var from: usize = 0;
                while (before > room * 2 / 3 and from < at - start) {
                    const g = editor.glyph(full[from..]);
                    before -= g.width;
                    from += g.len;
                }
                var clean: Bytes = .empty;
                var i = from;
                while (i < full.len) {
                    const g = editor.glyph(full[i..]);
                    try editor.appendGlyph(a, &clean, full[i..], g);
                    i += g.len;
                }
                try repl.out("  ");
                const excerpt = try std.mem.concat(a, u8, &.{ if (from != 0) "\u{2026}" else "", clean.items });
                if (from != 0) before += 1;
                try repl.styled("\x1b[2m", try show.cut(a, excerpt, room));
                try repl.out("\n");
            }
            var spaces: Bytes = .empty;
            try spaces.appendNTimes(a, ' ', before + 2);
            try repl.out(spaces.items);
            try repl.styled("\x1b[31m", "^");
            try repl.out("\n  ");
        } else {
            // A file below the current folder is named from there.
            const near = try repl.nearby(place);
            try repl.out("  ");
            try repl.styled("\x1b[2m", near);
            // The message goes below when both do not fit on one line.
            const fits = editor.width(near) + editor.width(message) + 3 < repl.columns();
            try repl.out(if (fits) " " else "\n  ");
        }
        try repl.styled("\x1b[31m", message);
        try repl.out("\n");
    }

    fn nearby(_: *Repl, path: []const u8) rt.Failure![]const u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const folder = std.mem.span(@as([*:0]const u8, @ptrCast(std.c.getcwd(&buffer, buffer.len) orelse return path)));
        if (folder.len > 1 and path.len > folder.len and path[folder.len] == '/' and std.mem.startsWith(u8, path, folder)) return path[folder.len + 1 ..];
        return path;
    }

    fn result(repl: *Repl, value: Value, seconds: ?f64) rt.Failure!void {
        const a = repl.scratch.allocator();
        var took = if (seconds) |s| try std.fmt.allocPrint(a, "{d:.1} s", .{s}) else null;
        const silent = value == .nil or (value == .string and value.string.ptr == @as([*]const u8, &rt.said));
        if (!silent) {
            const lines = try show.Printer.show(a, repl.ctx, value, .{ .columns = @max(20, repl.columns()) - 2, .color = repl.color });
            for (lines, 0..) |line, i| {
                if (i == 0) try repl.styled("\x1b[2m", "= ") else try repl.out("  ");
                try repl.out(line);
                if (lines.len == 1) if (took) |note| {
                    // Beside the value if it has room there.
                    if (editor.visible(line) + note.len + 4 < repl.columns()) {
                        try repl.out("  ");
                        try repl.styled("\x1b[2m", note);
                        took = null;
                    }
                };
                try repl.out("\n");
            }
        }
        if (took) |note| {
            try repl.out("  ");
            try repl.styled("\x1b[2m", note);
            try repl.out("\n");
        }
    }

    // ---- Running ----

    fn evaluate(repl: *Repl, text: []const u8) rt.Failure!void {
        const ctx = repl.ctx;
        repl.number += 1;
        // Closures keep both for as long as the session lasts.
        const name = try std.fmt.allocPrint(repl.a, "entry {d}", .{repl.number});
        const source = try repl.a.dupe(u8, text);
        ctx.spoke = false;
        var diagnostic: front.Diagnostic = .{};
        const code = blk: {
            const tree = front.parse(repl.a, source, &diagnostic) catch |err| break :blk err;
            break :blk repl.state.prepareEntry(&repl.session, name, tree, &diagnostic);
        } catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return repl.report(name, source, diagnostic.source orelse name, diagnostic.loc.line, diagnostic.loc.column, diagnostic.message);
        };
        ctx.site(1, 1, name);
        editor.interrupted.store(false, .monotonic);
        const started = now();
        const outcome = interpreter.runEntry(ctx, repl.env, &repl.session, code);
        const elapsed = now() - started;
        const stopped = editor.interrupted.swap(false, .monotonic);
        if (repl.mode != .plain) editor.settle();
        try repl.freshLine();
        defer {
            ctx.message = "";
            ctx.raise_value = .nil;
            ctx.raising = false;
            repl.kept[1] = .nil;
        }
        const value = outcome catch |err| {
            if (stopped) {
                repl.failed = true;
                try repl.out("  ");
                try repl.styled("\x1b[2m", "interrupted");
                return repl.out("\n");
            }
            const message = if (ctx.message.len != 0) ctx.message else @errorName(err);
            return repl.report(name, source, ctx.source orelse name, ctx.line, ctx.column, message);
        };
        repl.kept[1] = value;
        const silent = value == .nil or (value == .string and value.string.ptr == @as([*]const u8, &rt.said));
        // `it` has the first slot, until the user takes the name.
        if (!silent and !repl.session.assigns_it) repl.env.values[0] = value;
        try repl.result(value, if (elapsed > 1) elapsed else null);
    }

    fn names(repl: *Repl) rt.Failure!void {
        const a = repl.scratch.allocator();
        const Named = struct {
            name: []const u8,
            value: Value,
            fn less(_: void, x: @This(), y: @This()) bool {
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        };
        var found: std.ArrayList(Named) = .empty;
        for (repl.session.names.items, 0..) |name, slot| {
            if (slot == 0 and !repl.session.assigns_it) continue;
            // An entry that bound but never ran has no slot yet.
            try found.append(a, .{ .name = name, .value = if (slot < repl.env.values.len) repl.env.values[slot] else .nil });
        }
        var globals = repl.ctx.program_map.iterator();
        while (globals.next()) |entry| {
            if (repl.builtins.contains(entry.key_ptr.*)) continue;
            try found.append(a, .{ .name = entry.key_ptr.*, .value = entry.value_ptr.* });
        }
        if (found.items.len == 0) {
            try repl.out("  ");
            try repl.styled("\x1b[2m", "nothing defined yet");
            return repl.out("\n");
        }
        std.mem.sort(Named, found.items, {}, Named.less);
        var widest: usize = 0;
        for (found.items) |item| widest = @max(widest, editor.width(item.name));
        widest = @min(widest, 24);
        for (found.items) |item| {
            const name = try show.cut(a, item.name, widest);
            try repl.out("  ");
            try repl.out(name);
            var spaces: Bytes = .empty;
            try spaces.appendNTimes(a, ' ', widest - editor.width(name) + 2);
            try repl.out(spaces.items);
            try repl.out(try show.Printer.short(a, repl.ctx, item.value, .{ .columns = repl.columns() -| (widest + 5), .color = repl.color }));
            try repl.out("\n");
        }
    }

    /// Answers whether the session goes on.
    fn enter(repl: *Repl, text: []const u8) rt.Failure!bool {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) return true;
        const word = command(text) orelse {
            try repl.evaluate(text);
            return true;
        };
        if (std.mem.eql(u8, word, ":quit")) return false;
        if (std.mem.eql(u8, word, ":help")) {
            try repl.out(help);
        } else if (std.mem.eql(u8, word, ":names")) {
            try repl.names();
        } else if (std.mem.eql(u8, word, ":clear")) {
            if (repl.mode == .edit) try repl.out("\x1b[H\x1b[2J");
        } else {
            repl.failed = true;
            try repl.out("  ");
            try repl.styled("\x1b[31m", "unknown command; :help lists them");
            try repl.out("\n");
        }
        return true;
    }

    // ---- Reading without the editor ----

    /// The next line of the input, or null at its end. Under `dumb` the
    /// terminal edits it, and Ctrl-C answers `error.Cancelled`.
    fn readLine(repl: *Repl) rt.Failure!?[]const u8 {
        const a = repl.scratch.allocator();
        if (repl.mode == .plain) return terminal.readLine(a) catch return null;
        var line: Bytes = .empty;
        while (true) {
            if (editor.interrupted.swap(false, .monotonic)) return error.Cancelled;
            var watched = [_]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
            if ((std.posix.poll(&watched, 100) catch return null) == 0) continue;
            var byte: [1]u8 = undefined;
            const count = std.c.read(0, &byte, 1);
            if (count == 0 and line.items.len == 0) return null;
            if (count != 1) continue;
            try line.append(a, byte[0]);
            if (byte[0] == '\n') return line.items;
        }
    }

    fn readPlain(repl: *Repl) rt.Failure!?[]const u8 {
        const a = repl.scratch.allocator();
        var entry: Bytes = .empty;
        while (true) {
            if (repl.mode == .dumb) try repl.out(if (entry.items.len == 0) "\u{203a} " else "\u{b7} ");
            const line = (repl.readLine() catch |err| {
                if (err != error.Cancelled) return err;
                try repl.out("\n");
                entry.clearRetainingCapacity();
                continue;
            }) orelse return if (entry.items.len == 0) null else entry.items;
            try entry.appendSlice(a, line);
            const text = std.mem.trimEnd(u8, entry.items, "\r\n");
            if (command(text) != null or !repl.incomplete(text)) return text;
        }
    }

    fn loop(repl: *Repl) rt.Failure!void {
        var history: editor.History = .{ .a = repl.a };
        // The history rewrites itself: an arena would keep every version.
        if (repl.mode == .edit) history = editor.History.open(std.heap.c_allocator);
        var line: editor.Editor = .{ .a = std.heap.c_allocator, .history = &history, .color = repl.color };
        if (repl.mode != .plain) {
            const banner = try std.fmt.allocPrint(repl.a, "Grappa {s} \u{b7} :help for help, Ctrl-D to leave", .{repl.version});
            try repl.styled("\x1b[2m", try show.cut(repl.a, banner, repl.columns() - 1));
            try repl.out("\n\n");
        }
        while (true) {
            _ = repl.scratch.reset(.retain_capacity);
            var text: []const u8 = undefined;
            if (repl.mode == .edit) {
                switch (line.read(repl) catch return error.Io) {
                    .eof => return,
                    .cancelled => continue,
                    .submit => {},
                }
                text = line.text.items;
                history.add(text) catch {};
            } else text = (try repl.readPlain()) orelse return;
            if (!try repl.enter(text)) return;
        }
    }
};

fn command(text: []const u8) ?[]const u8 {
    const word = std.mem.trimEnd(u8, text, " \t\r\n");
    if (word.len < 2 or word[0] != ':') return null;
    for (word[1..]) |c| if (!std.ascii.isLower(c)) return null;
    return word;
}

/// The byte at a 1-based line and byte column.
fn offset(text: []const u8, line: usize, column: usize) usize {
    var start: usize = 0;
    for (1..@max(line, 1)) |_| {
        start = (std.mem.indexOfScalarPos(u8, text, start, '\n') orelse return text.len) + 1;
    }
    return @min(text.len, start + (column -| 1));
}

fn lessText(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn now() f64 {
    var time: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &time);
    return @as(f64, @floatFromInt(time.sec)) + @as(f64, @floatFromInt(time.nsec)) / 1e9;
}

/// The runtime calls a body with no data of the caller's.
var current: *Repl = undefined;

fn body(ctx: *rt.Context, _: ?*rt.Env, _: Value, _: []const Value) rt.Failure!Value {
    const repl = current;
    repl.ctx = ctx;
    repl.env = try rt.makeEnv(ctx, null, 1);
    repl.kept[0] = .{ .object = repl.env.owner };
    var roots: rt.Roots = .{ .values = &repl.kept };
    roots.push(ctx);
    defer roots.pop(ctx);
    try repl.session.names.append(repl.state.a, "it");
    var globals = ctx.program_map.keyIterator();
    while (globals.next()) |name| try repl.builtins.put(repl.a, name.*, {});
    if (repl.mode != .plain) {
        editor.install(repl.color, repl.mode == .edit);
        ctx.interrupt = &editor.interrupted;
    }
    defer {
        if (repl.mode != .plain) editor.restore();
        // Leaving does not wait for unfinished tasks.
        ctx.at_end = null;
    }
    try repl.loop();
    return .nil;
}

pub fn run(a: Allocator, state: *interpreter.State, version: []const u8, environment: std.process.Environ) u8 {
    const term = std.c.getenv("TERM");
    const dumb = term != null and std.mem.eql(u8, std.mem.span(term.?), "dumb");
    const terminals = isatty(0) != 0 and isatty(1) != 0;
    const no_color = std.c.getenv("NO_COLOR");
    const mode: Mode = if (!terminals) .plain else if (dumb) .dumb else .edit;
    var repl: Repl = .{
        .a = a,
        .state = state,
        .version = version,
        .mode = mode,
        .color = mode == .edit and (no_color == null or std.mem.span(no_color.?).len == 0),
    };
    defer repl.scratch.deinit();
    editor.useUtf8();
    current = &repl;
    const status = rt.run(.{ .native = body }, "repl", &.{}, environment, false, false, state.actions());
    // A script fed in reports that something in it failed.
    return if (status == 0 and mode == .plain and repl.failed) 1 else status;
}
